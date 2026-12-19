import Foundation
import AVFoundation
import CoreAudio
import Synchronization

// MARK: - Lock-Free SPSC Ring Buffer (48kHz Stereo Interleaved Float32)

public final class AudioRingBuffer: @unchecked Sendable {
    public let capacityFrames: Int
    public let channels: Int

    private let storage: UnsafeMutablePointer<Float>
    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)
    private let overrunCount = Atomic<UInt64>(0)
    private let underrunCount = Atomic<UInt64>(0)

    public init(capacityFrames: Int = 16384, channels: Int = 2) {
        let cap = max(2, capacityFrames)
        let ch = max(1, channels)
        self.capacityFrames = cap
        self.channels = ch
        self.storage = UnsafeMutablePointer<Float>.allocate(capacity: cap * ch)
        self.storage.initialize(repeating: 0, count: cap * ch)
    }

    deinit {
        storage.deinitialize(count: capacityFrames * channels)
        storage.deallocate()
    }

    public var availableReadFrames: Int {
        let w = writeIndex.load(ordering: .acquiring)
        let r = readIndex.load(ordering: .acquiring)
        return max(0, w &- r)
    }

    public var availableWriteFrames: Int {
        max(0, capacityFrames - availableReadFrames)
    }

    public var totalOverruns: UInt64 {
        overrunCount.load(ordering: .relaxed)
    }

    public var totalUnderruns: UInt64 {
        underrunCount.load(ordering: .relaxed)
    }

    /// Producer-only push of interleaved Float32 frames. Drops excess frames if full to preserve lock-free SPSC.
    @discardableResult
    public func pushInterleaved(_ samples: UnsafePointer<Float>, frames: Int) -> Int {
        guard frames > 0 else { return 0 }
        let w = writeIndex.load(ordering: .relaxed)
        let r = readIndex.load(ordering: .acquiring)
        let used = w &- r
        let free = max(0, capacityFrames - used)
        let toWrite = min(frames, free)

        if toWrite < frames {
            overrunCount.wrappingAdd(1, ordering: .relaxed)
        }
        guard toWrite > 0 else { return 0 }

        let startFrame = w % capacityFrames
        let firstFrames = min(toWrite, capacityFrames - startFrame)
        let secondFrames = toWrite - firstFrames

        storage.advanced(by: startFrame * channels)
            .update(from: samples, count: firstFrames * channels)

        if secondFrames > 0 {
            storage.update(from: samples.advanced(by: firstFrames * channels), count: secondFrames * channels)
        }

        writeIndex.store(w &+ toWrite, ordering: .releasing)
        return toWrite
    }

    @discardableResult
    public func pushInterleaved(_ array: [Float]) -> Int {
        let frames = array.count / channels
        guard frames > 0 else { return 0 }
        return array.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return 0 }
            return pushInterleaved(base, frames: frames)
        }
    }

    /// Consumer-only pop into interleaved Float32 destination. Zero-fills remainder on underrun.
    @discardableResult
    public func popInterleaved(into dest: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        guard frames > 0 else { return 0 }
        let r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)
        let avail = max(0, w &- r)
        let toRead = min(frames, avail)

        if toRead > 0 {
            let startFrame = r % capacityFrames
            let firstFrames = min(toRead, capacityFrames - startFrame)
            let secondFrames = toRead - firstFrames

            dest.update(from: storage.advanced(by: startFrame * channels), count: firstFrames * channels)
            if secondFrames > 0 {
                dest.advanced(by: firstFrames * channels)
                    .update(from: storage, count: secondFrames * channels)
            }
            readIndex.store(r &+ toRead, ordering: .releasing)
        }

        if toRead < frames {
            underrunCount.wrappingAdd(1, ordering: .relaxed)
            let remSamples = (frames - toRead) * channels
            dest.advanced(by: toRead * channels).initialize(repeating: 0, count: remSamples)
        }
        return toRead
    }

    /// Consumer-only pop directly into stereo non-interleaved Left/Right buffers (zero-copy for AVAudioSourceNode).
    @discardableResult
    public func popDeinterleavedStereo(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frames: Int
    ) -> Int {
        guard frames > 0, channels == 2 else { return 0 }
        let r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)
        let avail = max(0, w &- r)
        let toRead = min(frames, avail)

        if toRead > 0 {
            var pos = r % capacityFrames
            for i in 0..<toRead {
                let base = pos * 2
                left[i] = storage[base]
                right[i] = storage[base + 1]
                pos += 1
                if pos == capacityFrames { pos = 0 }
            }
            readIndex.store(r &+ toRead, ordering: .releasing)
        }

        if toRead < frames {
            underrunCount.wrappingAdd(1, ordering: .relaxed)
            for i in toRead..<frames {
                left[i] = 0
                right[i] = 0
            }
        }
        return toRead
    }

    public func reset() {
        writeIndex.store(0, ordering: .releasing)
        readIndex.store(0, ordering: .releasing)
    }
}

// MARK: - AVAudioEngine Low-Latency Bridge (48kHz Stereo Playback + Mic Tap)

public final class AudioEngineBridge: @unchecked Sendable {
    public static let sampleRate: Double = 48000.0
    public static let channels: AVAudioChannelCount = 2

    public let playbackRingBuffer: AudioRingBuffer
    private let stateLock = NSLock()
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var uplinkConverter: AVAudioConverter?
    private var isRunning = false
    private var micEnabled = false
    private var micMuted = true

    public var onUplinkMicPcm: (@Sendable (_ interleavedStereo: UnsafeBufferPointer<Float>, _ frames: Int, _ ptsUs: UInt64) -> Void)?

    public init(ringCapacityFrames: Int = 16384) {
        self.playbackRingBuffer = AudioRingBuffer(capacityFrames: ringCapacityFrames, channels: 2)
    }

    deinit {
        stop()
    }

    public var running: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isRunning
    }

    public var isMicMuted: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return micMuted
    }

    public func setMicMuted(_ muted: Bool) {
        stateLock.lock()
        micMuted = muted
        stateLock.unlock()
    }

    /// Feeds decoded 48kHz stereo interleaved PCM from CoreSession (`onAudio`).
    public func enqueueDownlinkPcm(_ interleavedStereo: UnsafeBufferPointer<Float>) {
        guard let base = interleavedStereo.baseAddress, interleavedStereo.count >= 2 else { return }
        let frames = interleavedStereo.count / 2
        playbackRingBuffer.pushInterleaved(base, frames: frames)
    }

    @discardableResult
    public func start(enableMicrophone: Bool = false) -> Bool {
        stateLock.lock()
        if isRunning {
            micEnabled = enableMicrophone
            micMuted = !enableMicrophone
            stateLock.unlock()
            return true
        }
        stateLock.unlock()

        configureAudioSession(enableMicrophone: enableMicrophone)

        let audioEngine = AVAudioEngine()
        guard let renderFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: Self.channels,
            interleaved: false
        ) else {
            return false
        }

        let ring = self.playbackRingBuffer
        let srcNode = AVAudioSourceNode(format: renderFormat) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let frames = Int(frameCount)
            if abl.count >= 2,
               let lPtr = abl[0].mData?.assumingMemoryBound(to: Float.self),
               let rPtr = abl[1].mData?.assumingMemoryBound(to: Float.self) {
                ring.popDeinterleavedStereo(left: lPtr, right: rPtr, frames: frames)
                return noErr
            }
            if abl.count == 1,
               let ptr = abl[0].mData?.assumingMemoryBound(to: Float.self) {
                if abl[0].mNumberChannels == 2 {
                    ring.popInterleaved(into: ptr, frames: frames)
                } else {
                    ptr.initialize(repeating: 0, count: frames)
                }
            }
            return noErr
        }

        audioEngine.attach(srcNode)
        audioEngine.connect(srcNode, to: audioEngine.mainMixerNode, format: renderFormat)

        if enableMicrophone {
            installMicTap(on: audioEngine)
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
            stateLock.lock()
            self.engine = audioEngine
            self.sourceNode = srcNode
            self.micEnabled = enableMicrophone
            self.micMuted = !enableMicrophone
            self.isRunning = true
            stateLock.unlock()
            return true
        } catch {
            audioEngine.stop()
            return false
        }
    }

    public func stop() {
        stateLock.lock()
        let eng = engine
        let wasMic = micEnabled
        engine = nil
        sourceNode = nil
        uplinkConverter = nil
        isRunning = false
        micEnabled = false
        stateLock.unlock()

        if let eng {
            if wasMic {
                eng.inputNode.removeTap(onBus: 0)
            }
            eng.stop()
        }
        playbackRingBuffer.reset()
    }

    private func configureAudioSession(enableMicrophone: Bool) {
        let session = AVAudioSession.sharedInstance()
        do {
            let category: AVAudioSession.Category = enableMicrophone ? .playAndRecord : .playback
            let options: AVAudioSession.CategoryOptions = enableMicrophone
                ? [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]
                : [.mixWithOthers]
            try session.setCategory(category, mode: .gameChat, options: options)
            try session.setPreferredSampleRate(Self.sampleRate)
            try session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
        } catch {
            // Catalyst headless / restricted environments may not permit AVAudioSession reconfiguration
        }
    }

    private func installMicTap(on audioEngine: AVAudioEngine) {
        let inputNode = audioEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else { return }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: Self.channels,
            interleaved: true
        ) else { return }

        let converter = AVAudioConverter(from: hwFormat, to: targetFormat)
        stateLock.lock()
        self.uplinkConverter = converter
        stateLock.unlock()

        inputNode.installTap(onBus: 0, bufferSize: 960, format: hwFormat) { [weak self] buffer, when in
            guard let self else { return }
            self.stateLock.lock()
            let muted = self.micMuted
            let cb = self.onUplinkMicPcm
            let conv = self.uplinkConverter
            self.stateLock.unlock()

            guard !muted, let cb else { return }
            let ptsUs = UInt64(max(0.0, AVAudioTime.seconds(forHostTime: when.hostTime) * 1_000_000.0))

            if hwFormat.sampleRate == Self.sampleRate && hwFormat.channelCount == 2 && hwFormat.isInterleaved {
                if let chData = buffer.floatChannelData?[0] {
                    let frames = Int(buffer.frameLength)
                    cb(UnsafeBufferPointer(start: chData, count: frames * 2), frames, ptsUs)
                }
                return
            }

            guard let conv else { return }
            let ratio = Self.sampleRate / hwFormat.sampleRate
            let outCapacity = AVAudioFrameCount(max(64, Int((Double(buffer.frameLength) * ratio).rounded(.up)) + 32))
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

            var consumed = false
            var convErr: NSError?
            conv.convert(to: outBuf, error: &convErr) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }

            if convErr == nil, outBuf.frameLength > 0, let ptr = outBuf.floatChannelData?[0] {
                let frames = Int(outBuf.frameLength)
                cb(UnsafeBufferPointer(start: ptr, count: frames * 2), frames, ptsUs)
            }
        }
    }
}
