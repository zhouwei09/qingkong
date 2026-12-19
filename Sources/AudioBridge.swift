import AudioToolbox
import CoreAudio
import CoreFoundation
import Foundation
import OSLog
import Synchronization

enum AudioDriverMode: String, Sendable {
    case halActive = "HAL 虚拟声卡（本机静音不漏音）"
    case sckFallback = "ScreenCaptureKit 音频回退"
}

enum QingKongAudioUID {
    static let speaker = "local.zhou.qingkong.audio.speaker"
    static let speakerTap = "local.zhou.qingkong.audio.speaker.tap"
    static let mic = "local.zhou.qingkong.audio.mic"
    static let micFeed = "local.zhou.qingkong.audio.mic.feed"

    static let driverBundlePath = "/Library/Audio/Plug-Ins/HAL/QingKongAudio.driver"
    static let savedOutputKey = "qk.savedOutputDeviceUID"
    static let savedSystemOutputKey = "qk.savedSystemOutputDeviceUID"

    static let propStatus: AudioObjectPropertySelector = 0x716B5374 // 'qkSt'
    static let propAecConfig: AudioObjectPropertySelector = 0x716B4163 // 'qkAc'
}

protocol AudioDeviceRoutingBackend: AnyObject {
    func defaultOutputUID() -> String?
    func defaultSystemOutputUID() -> String?
    @discardableResult func setDefaultOutputUID(_ uid: String) -> Bool
    @discardableResult func setDefaultSystemOutputUID(_ uid: String) -> Bool
    func deviceExists(uid: String) -> Bool
    func deviceID(forUID uid: String) -> AudioDeviceID?
    func fallbackPhysicalOutputUID() -> String?
}

final class CoreAudioSystemBackend: AudioDeviceRoutingBackend {
    static func allDeviceIDs() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioDeviceID>.size) else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }

    static func stringProperty(_ obj: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &cfStr) == noErr,
              let val = cfStr?.takeRetainedValue() else { return nil }
        return val as String
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        for id in allDeviceIDs() {
            if stringProperty(id, selector: kAudioDevicePropertyDeviceUID) == uid {
                return id
            }
        }
        return nil
    }

    static func hasStreams(_ obj: AudioObjectID, scope: AudioObjectPropertyScope) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &size) == noErr && size > 0
    }

    private func defaultDeviceID(selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return devID
    }

    private func setDefaultDeviceID(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID = id
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, size, &devID) == noErr
    }

    func defaultOutputUID() -> String? {
        defaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)
            .flatMap { Self.stringProperty($0, selector: kAudioDevicePropertyDeviceUID) }
    }

    func defaultSystemOutputUID() -> String? {
        defaultDeviceID(selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
            .flatMap { Self.stringProperty($0, selector: kAudioDevicePropertyDeviceUID) }
    }

    func setDefaultOutputUID(_ uid: String) -> Bool {
        guard let id = Self.deviceID(forUID: uid) else { return false }
        return setDefaultDeviceID(id, selector: kAudioHardwarePropertyDefaultOutputDevice)
    }

    func setDefaultSystemOutputUID(_ uid: String) -> Bool {
        guard let id = Self.deviceID(forUID: uid) else { return false }
        return setDefaultDeviceID(id, selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
    }

    func deviceExists(uid: String) -> Bool {
        Self.deviceID(forUID: uid) != nil
    }

    func deviceID(forUID uid: String) -> AudioDeviceID? {
        Self.deviceID(forUID: uid)
    }

    func fallbackPhysicalOutputUID() -> String? {
        for id in Self.allDeviceIDs() {
            guard Self.hasStreams(id, scope: kAudioObjectPropertyScopeOutput),
                  let uid = Self.stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
                  !uid.hasPrefix("local.zhou.qingkong.audio") else { continue }
            return uid
        }
        return nil
    }
}

/// Lock-free single-producer single-consumer stereo Float32 ring buffer for RT CoreAudio feed.
final class LockFreeStereoRing: @unchecked Sendable {
    private let capacityFrames: Int
    private let mask: Int
    private let buffer: UnsafeMutablePointer<Float>
    private let writePos = Atomic<Int>(0)
    private let readPos = Atomic<Int>(0)

    init(capacityFramesPowerOfTwo: Int = 32768) {
        let cap = max(1024, capacityFramesPowerOfTwo)
        self.capacityFrames = cap
        self.mask = cap - 1
        self.buffer = UnsafeMutablePointer<Float>.allocate(capacity: cap * 2)
        self.buffer.initialize(repeating: 0, count: cap * 2)
    }

    deinit {
        buffer.deinitialize(count: capacityFrames * 2)
        buffer.deallocate()
    }

    func reset() {
        let w = writePos.load(ordering: .acquiring)
        readPos.store(w, ordering: .releasing)
    }

    func push(interleavedStereo samples: UnsafePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        let w = writePos.load(ordering: .relaxed)
        let r = readPos.load(ordering: .acquiring)
        let avail = capacityFrames - (w - r)
        let toWrite = min(frames, avail)
        guard toWrite > 0 else { return }

        let idx = w & mask
        let first = min(toWrite, capacityFrames - idx)
        buffer.advanced(by: idx * 2).update(from: samples, count: first * 2)
        if toWrite > first {
            buffer.update(from: samples.advanced(by: first * 2), count: (toWrite - first) * 2)
        }
        writePos.store(w &+ toWrite, ordering: .releasing)
    }

    func pop(into outStereo: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        let r = readPos.load(ordering: .relaxed)
        let w = writePos.load(ordering: .acquiring)
        let avail = w - r
        let toRead = min(frames, avail)
        if toRead > 0 {
            let idx = r & mask
            let first = min(toRead, capacityFrames - idx)
            outStereo.update(from: buffer.advanced(by: idx * 2), count: first * 2)
            if toRead > first {
                outStereo.advanced(by: first * 2).update(from: buffer, count: (toRead - first) * 2)
            }
            readPos.store(r &+ toRead, ordering: .releasing)
        }
        if toRead < frames {
            let rem = (frames - toRead) * 2
            outStereo.advanced(by: toRead * 2).initialize(repeating: 0, count: rem)
        }
    }

    func popAvailable(into outStereo: UnsafeMutablePointer<Float>, maxFrames: Int) -> Int {
        guard maxFrames > 0 else { return 0 }
        let r = readPos.load(ordering: .relaxed)
        let w = writePos.load(ordering: .acquiring)
        let avail = w - r
        let toRead = min(maxFrames, avail)
        guard toRead > 0 else { return 0 }
        let idx = r & mask
        let first = min(toRead, capacityFrames - idx)
        outStereo.update(from: buffer.advanced(by: idx * 2), count: first * 2)
        if toRead > first {
            outStereo.advanced(by: first * 2).update(from: buffer, count: (toRead - first) * 2)
        }
        readPos.store(r &+ toRead, ordering: .releasing)
        return toRead
    }
}

private final class AudioTapIOContext: @unchecked Sendable {
    var onPCM: ((UnsafePointer<Float>, Int) -> Void)?
    let speakerTapRing = LockFreeStereoRing(capacityFramesPowerOfTwo: 32768)
    let micFeedRing = LockFreeStereoRing(capacityFramesPowerOfTwo: 32768)
    var tapSource: DispatchSourceUserDataAdd?
}

private func qkSpeakerTapIOProc(
    inDevice: AudioObjectID,
    inNow: UnsafePointer<AudioTimeStamp>,
    inInputData: UnsafePointer<AudioBufferList>,
    inInputTime: UnsafePointer<AudioTimeStamp>,
    outOutputData: UnsafeMutablePointer<AudioBufferList>,
    inOutputTime: UnsafePointer<AudioTimeStamp>,
    inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inClientData else { return noErr }
    let ctx = Unmanaged<AudioTapIOContext>.fromOpaque(inClientData).takeUnretainedValue()
    let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
    guard let buf = abl.first, let mData = buf.mData, buf.mNumberChannels >= 2 else { return noErr }
    let frames = Int(buf.mDataByteSize) / (Int(buf.mNumberChannels) * MemoryLayout<Float>.size)
    guard frames > 0 else { return noErr }
    // RT-safe: only lock-free ring write + wait-free DispatchSource signal (no allocations, locks, or @MainActor access).
    ctx.speakerTapRing.push(interleavedStereo: mData.assumingMemoryBound(to: Float.self), frames: frames)
    ctx.tapSource?.add(data: 1)
    return noErr
}

private func qkMicFeedIOProc(
    inDevice: AudioObjectID,
    inNow: UnsafePointer<AudioTimeStamp>,
    inInputData: UnsafePointer<AudioBufferList>,
    inInputTime: UnsafePointer<AudioTimeStamp>,
    outOutputData: UnsafeMutablePointer<AudioBufferList>,
    inOutputTime: UnsafePointer<AudioTimeStamp>,
    inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inClientData else { return noErr }
    let ctx = Unmanaged<AudioTapIOContext>.fromOpaque(inClientData).takeUnretainedValue()
    let abl = UnsafeMutableAudioBufferListPointer(outOutputData)
    guard let buf = abl.first, let mData = buf.mData, buf.mNumberChannels >= 2 else { return noErr }
    let frames = Int(buf.mDataByteSize) / (Int(buf.mNumberChannels) * MemoryLayout<Float>.size)
    guard frames > 0 else { return noErr }
    ctx.micFeedRing.pop(into: mData.assumingMemoryBound(to: Float.self), frames: frames)
    return noErr
}

@MainActor final class AudioBridge: ObservableObject {
    static let shared = AudioBridge()

    private let logger = Logger(subsystem: "local.zhou.qingkong", category: "AudioBridge")
    private let defaults: UserDefaults
    private let backend: AudioDeviceRoutingBackend
    private nonisolated let ioContext = AudioTapIOContext()

    @Published private(set) var mode: AudioDriverMode = .sckFallback
    @Published private(set) var halInstalledInSystem = false
    @Published private(set) var devicesEnumerated = false
    @Published private(set) var isSpeakerTakenOver = false
    @Published private(set) var isIOActive = false

    private(set) var speakerDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private(set) var tapDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private(set) var micDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private(set) var feedDeviceID = AudioDeviceID(kAudioObjectUnknown)

    private var tapIOProcID: AudioDeviceIOProcID?
    private var feedIOProcID: AudioDeviceIOProcID?
    private let tapConsumerQueue = DispatchQueue(label: "home.hal.tap.consumer", qos: .userInteractive)
    private var tapScratch = [Float](repeating: 0, count: 4096 * 2)

    init(defaults: UserDefaults = .standard, backend: AudioDeviceRoutingBackend = CoreAudioSystemBackend()) {
        self.defaults = defaults
        self.backend = backend
        refreshDevices()
    }

    func refreshDevices() {
        halInstalledInSystem = FileManager.default.fileExists(atPath: QingKongAudioUID.driverBundlePath)
        speakerDeviceID = backend.deviceID(forUID: QingKongAudioUID.speaker) ?? AudioDeviceID(kAudioObjectUnknown)
        tapDeviceID = backend.deviceID(forUID: QingKongAudioUID.speakerTap) ?? AudioDeviceID(kAudioObjectUnknown)
        micDeviceID = backend.deviceID(forUID: QingKongAudioUID.mic) ?? AudioDeviceID(kAudioObjectUnknown)
        feedDeviceID = backend.deviceID(forUID: QingKongAudioUID.micFeed) ?? AudioDeviceID(kAudioObjectUnknown)

        let ready = speakerDeviceID != AudioDeviceID(kAudioObjectUnknown)
            && tapDeviceID != AudioDeviceID(kAudioObjectUnknown)
            && micDeviceID != AudioDeviceID(kAudioObjectUnknown)
            && feedDeviceID != AudioDeviceID(kAudioObjectUnknown)
        devicesEnumerated = ready
        mode = ready ? .halActive : .sckFallback
        isSpeakerTakenOver = (backend.defaultOutputUID() == QingKongAudioUID.speaker)
    }

    /// Saves the user's current default output + system output UIDs to UserDefaults and switches output to QingKong Virtual Speaker.
    @discardableResult
    func takeOverDefaultOutput() -> Bool {
        refreshDevices()
        guard mode == .halActive else {
            isSpeakerTakenOver = false
            return false
        }

        if let curOut = backend.defaultOutputUID(), curOut != QingKongAudioUID.speaker {
            defaults.set(curOut, forKey: QingKongAudioUID.savedOutputKey)
        }
        if let curSys = backend.defaultSystemOutputUID(), curSys != QingKongAudioUID.speaker {
            defaults.set(curSys, forKey: QingKongAudioUID.savedSystemOutputKey)
        }
        defaults.synchronize()

        let okOut = backend.setDefaultOutputUID(QingKongAudioUID.speaker)
        let okSys = backend.setDefaultSystemOutputUID(QingKongAudioUID.speaker)
        isSpeakerTakenOver = (backend.defaultOutputUID() == QingKongAudioUID.speaker)
        if !okOut {
            logger.error("Failed to switch default output to QingKong Virtual Speaker")
        } else {
            logger.notice("Audio output switched to QingKong Virtual Speaker (system=\(okSys))")
        }
        return okOut
    }

    /// Restores saved default output & system output UIDs on disconnect, StopHost, termination, or crash recovery on startup.
    @discardableResult
    func restoreOriginalOutputIfNeeded() -> Bool {
        let savedOut = defaults.string(forKey: QingKongAudioUID.savedOutputKey)
        let savedSys = defaults.string(forKey: QingKongAudioUID.savedSystemOutputKey)
        let curOut = backend.defaultOutputUID()
        let curSys = backend.defaultSystemOutputUID()

        let needsRestore = (savedOut != nil || savedSys != nil || curOut == QingKongAudioUID.speaker || curSys == QingKongAudioUID.speaker)
        guard needsRestore else {
            isSpeakerTakenOver = false
            return true
        }

        var restored = false
        if let savedOut, savedOut != QingKongAudioUID.speaker, backend.deviceExists(uid: savedOut) {
            restored = backend.setDefaultOutputUID(savedOut)
        } else if curOut == QingKongAudioUID.speaker, let fb = backend.fallbackPhysicalOutputUID() {
            restored = backend.setDefaultOutputUID(fb)
        }

        if let savedSys, savedSys != QingKongAudioUID.speaker, backend.deviceExists(uid: savedSys) {
            _ = backend.setDefaultSystemOutputUID(savedSys)
        } else if curSys == QingKongAudioUID.speaker, let fb = (savedOut.flatMap { backend.deviceExists(uid: $0) ? $0 : nil } ?? backend.fallbackPhysicalOutputUID()) {
            _ = backend.setDefaultSystemOutputUID(fb)
        }

        defaults.removeObject(forKey: QingKongAudioUID.savedOutputKey)
        defaults.removeObject(forKey: QingKongAudioUID.savedSystemOutputKey)
        defaults.synchronize()

        isSpeakerTakenOver = (backend.defaultOutputUID() == QingKongAudioUID.speaker)
        logger.notice("Audio output recovery executed (restored=\(restored), takenOver=\(self.isSpeakerTakenOver))")
        return !isSpeakerTakenOver
    }

    func startHALIO(onSpeakerTapPCM: @escaping (UnsafePointer<Float>, Int) -> Void) -> Bool {
        refreshDevices()
        guard mode == .halActive else { return false }
        stopHALIO()

        ioContext.onPCM = onSpeakerTapPCM
        ioContext.speakerTapRing.reset()
        ioContext.micFeedRing.reset()

        let src = DispatchSource.makeUserDataAddSource(queue: tapConsumerQueue)
        let ctx = ioContext
        var scratch = tapScratch
        src.setEventHandler {
            while true {
                let popped = scratch.withUnsafeMutableBufferPointer { buf -> Int in
                    guard let base = buf.baseAddress else { return 0 }
                    return ctx.speakerTapRing.popAvailable(into: base, maxFrames: 4096)
                }
                guard popped > 0 else { break }
                scratch.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        ctx.onPCM?(base, popped)
                    }
                }
            }
        }
        ioContext.tapSource = src
        src.resume()

        let ctxPtr = Unmanaged.passUnretained(ioContext).toOpaque()

        var tapProc: AudioDeviceIOProcID?
        let tapCreate = AudioDeviceCreateIOProcID(tapDeviceID, qkSpeakerTapIOProc, ctxPtr, &tapProc)
        guard tapCreate == noErr, let tapProc else {
            src.cancel()
            ioContext.tapSource = nil
            ioContext.onPCM = nil
            logger.error("AudioDeviceCreateIOProcID(tap) failed: \(tapCreate)")
            return false
        }
        tapIOProcID = tapProc
        let tapStart = AudioDeviceStart(tapDeviceID, tapProc)
        guard tapStart == noErr else {
            AudioDeviceDestroyIOProcID(tapDeviceID, tapProc)
            tapIOProcID = nil
            src.cancel()
            ioContext.tapSource = nil
            ioContext.onPCM = nil
            logger.error("AudioDeviceStart(tap) failed: \(tapStart)")
            return false
        }

        var feedProc: AudioDeviceIOProcID?
        let feedCreate = AudioDeviceCreateIOProcID(feedDeviceID, qkMicFeedIOProc, ctxPtr, &feedProc)
        if feedCreate == noErr, let feedProc {
            feedIOProcID = feedProc
            let feedStart = AudioDeviceStart(feedDeviceID, feedProc)
            if feedStart != noErr {
                AudioDeviceDestroyIOProcID(feedDeviceID, feedProc)
                feedIOProcID = nil
                logger.error("AudioDeviceStart(feed) failed: \(feedStart)")
            }
        }

        _ = setAECConfig(enabled: true, duckingDb: 18.0, threshold: 0.02, delayMinMs: 20, delayMaxMs: 200)
        isIOActive = true
        return true
    }

    func stopHALIO() {
        if let proc = tapIOProcID, tapDeviceID != AudioDeviceID(kAudioObjectUnknown) {
            AudioDeviceStop(tapDeviceID, proc)
            AudioDeviceDestroyIOProcID(tapDeviceID, proc)
        }
        tapIOProcID = nil

        if let proc = feedIOProcID, feedDeviceID != AudioDeviceID(kAudioObjectUnknown) {
            AudioDeviceStop(feedDeviceID, proc)
            AudioDeviceDestroyIOProcID(feedDeviceID, proc)
        }
        feedIOProcID = nil

        ioContext.tapSource?.cancel()
        ioContext.tapSource = nil
        tapConsumerQueue.sync {
            ioContext.onPCM = nil
            ioContext.speakerTapRing.reset()
        }
        ioContext.micFeedRing.reset()
        isIOActive = false
    }

    nonisolated func feedRemoteMicPCM(_ interleavedStereo: UnsafePointer<Float>, frameCount: Int) {
        ioContext.micFeedRing.push(interleavedStereo: interleavedStereo, frames: frameCount)
    }

    @discardableResult
    func setAECConfig(enabled: Bool, duckingDb: Float = 18.0, threshold: Float = 0.02, delayMinMs: Int32 = 20, delayMaxMs: Int32 = 200) -> Bool {
        guard micDeviceID != AudioDeviceID(kAudioObjectUnknown) else { return false }
        let dict: [String: Any] = [
            "aecEnabled": enabled,
            "duckingDb": duckingDb,
            "farEndEnergyThreshold": threshold,
            "delayMinMs": delayMinMs,
            "delayMaxMs": delayMaxMs
        ]
        let cfDict = dict as CFDictionary
        return withExtendedLifetime(cfDict) {
            var unmanaged: Unmanaged<CFPropertyList> = Unmanaged.passUnretained(cfDict)
            var addr = AudioObjectPropertyAddress(
                mSelector: QingKongAudioUID.propAecConfig,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let size = UInt32(MemoryLayout<Unmanaged<CFPropertyList>>.size)
            return withUnsafePointer(to: &unmanaged) { ptr in
                AudioObjectSetPropertyData(micDeviceID, &addr, 0, nil, size, ptr) == noErr
            }
        }
    }

    func readHALStatus() -> [String: Any]? {
        guard micDeviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: QingKongAudioUID.propStatus,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var plist: Unmanaged<CFPropertyList>?
        var size = UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size)
        guard AudioObjectGetPropertyData(micDeviceID, &addr, 0, nil, &size, &plist) == noErr,
              let retained = plist?.takeRetainedValue(),
              let dict = retained as? [String: Any] else { return nil }
        return dict
    }
}
