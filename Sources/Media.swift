import Foundation
import AppKit
import ScreenCaptureKit
import VideoToolbox
import CoreGraphics
import AVFoundation
import CoreImage
import OSLog

struct Playback: Equatable {
    var width, fps, viewWidth, viewHeight, dpr, bitrateMbps: Int
    var lowLatency, native, uncapped4K: Bool
    var displayID: CGDirectDisplayID
    var interval: DispatchTimeInterval { .nanoseconds(Int((1_000_000_000.0 / Double(fps)).rounded())) }
    func withPhysicalDisplay(_ id: CGDirectDisplayID) -> Playback { var c = self; c.native = false; c.displayID = id; return c }
}
extension Playback {
    init(_ r: [String: Any]) {
        lowLatency = r["fast"] as? Bool ?? true; width = min(3840, max(1280, r["width"] as? Int ?? 2560)) / 2 * 2
        let rate = r["fps"] as? Int ?? 60; fps = [30, 60, 90, 100, 120].contains(rate) ? rate : 60
        native = r["native"] as? Bool ?? false
        uncapped4K = r["uncapped4K"] as? Bool ?? false
        viewWidth = max(0, min(4096, r["viewW"] as? Int ?? 0)); viewHeight = max(0, min(4096, r["viewH"] as? Int ?? 0))
        dpr = min(2, max(1, r["dpr"] as? Int ?? 2))
        let br = r["bitrate"] as? Int ?? 0; bitrateMbps = (4...120).contains(br) ? br : 0
        displayID = (r["display"] as? NSNumber).flatMap { CFGetTypeID($0) != CFBooleanGetTypeID() ? CGDirectDisplayID(max(0, $0.int64Value)) : nil } ?? kCGNullDirectDisplay
    }
}

struct DetailRequest {
    let sequence: Int32, rect: CGRect
    static let context = CIContext(options: [.cacheIntermediates: false])
    init?(_ m: [String: Any]) {
        guard let seq = m["seq"] as? Int32, seq > 0, let x = m["x"] as? Int, let y = m["y"] as? Int, let w = m["w"] as? Int, let h = m["h"] as? Int,
              (0...8192).contains(x), (0...8192).contains(y), (1...4096).contains(w), (1...4096).contains(h) else { return nil }
        sequence = seq; rect = CGRect(x: x, y: y, width: w, height: h)
    }
    func cropImage(from pixel: CVPixelBuffer) -> CGImage? {
        let image = CIImage(cvPixelBuffer: pixel)
        let crop = CGRect(x: rect.minX, y: image.extent.height - rect.maxY, width: rect.width, height: rect.height)
        guard image.extent.contains(crop) else { return nil }
        return Self.context.createCGImage(image.cropped(to: crop), from: crop)
    }
    func send(_ image: CIImage, to id: Int64, onPNG: ((Int32, Data) -> Void)? = nil) {
        let crop = CGRect(x: rect.minX, y: image.extent.height - rect.maxY, width: rect.width, height: rect.height)
        guard image.extent.contains(crop), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let png = Self.context.pngRepresentation(of: image.cropped(to: crop), format: .RGBA8, colorSpace: space), png.count <= 5 * 1024 * 1024 else { return }
        if let onPNG { onPNG(sequence, png); return }
        if id > 0 { png.withUnsafeBytes { SendDetail(id, sequence, UnsafeMutableRawPointer(mutating: $0.baseAddress), Int32($0.count)) } }
    }
    func sendCropped(_ cgImage: CGImage, to id: Int64, onPNG: ((Int32, Data) -> Void)? = nil) {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let png = Self.context.pngRepresentation(of: CIImage(cgImage: cgImage), format: .RGBA8, colorSpace: space), png.count <= 5 * 1024 * 1024 else { return }
        if let onPNG { onPNG(sequence, png); return }
        if id > 0 { png.withUnsafeBytes { SendDetail(id, sequence, UnsafeMutableRawPointer(mutating: $0.baseAddress), Int32($0.count)) } }
    }
}

enum VideoCodec: Int32 {
    case h264Baseline = 0, h264High = 1, hevc = 2
    var label: String { self == .hevc ? "H.265 (HEVC)" : (self == .h264High ? "H.264 High" : "H.264 Baseline") }
    var isHEVC: Bool { self == .hevc }
    var wireID: UInt8 { UInt8(rawValue) }
}

private final class AVCCSender {
    private let lock = NSLock(), hevc: Bool, codecByte: UInt8
    private var out = [UInt8](), contig = [UInt8]()
    var onFrame: ((_ codec: UInt8, _ isKey: Bool, _ ptsUs: UInt64, _ data: UnsafePointer<UInt8>, _ len: Int) -> Void)?
    init(codec: VideoCodec) { self.hevc = codec.isHEVC; self.codecByte = codec.wireID; out.reserveCapacity(512 * 1024) }
    @inline(__always) private func appendLengthPrefixed(_ ptr: UnsafePointer<UInt8>, _ len: Int) {
        var be = UInt32(len).bigEndian
        withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        out.append(contentsOf: UnsafeBufferPointer(start: ptr, count: len))
    }
    private func emit(_ ptr: UnsafePointer<UInt8>, _ count: Int, _ id: Int64, _ ts: Int64, _ isSync: Bool, _ mediaKind: Int32) {
        if id > 0 { SendMedia(id, UnsafeMutableRawPointer(mutating: ptr), Int32(count), ts, mediaKind) }
        onFrame?(codecByte, isSync, UInt64(max(0, ts)), ptr, count)
    }
    func send(_ sample: CMSampleBuffer, _ id: Int64, _ lowLatency: Bool) {
        guard let block = sample.dataBuffer, let fmt = sample.formatDescription else { return }
        let totalLen = CMBlockBufferGetDataLength(block); guard totalLen >= 5 else { return }
        let ts = CMTimeConvertScale(sample.presentationTimeStamp, timescale: 1_000_000, method: .default).value
        let isSync = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        let mediaKind: Int32 = isSync ? (lowLatency ? 4 : 3) : (lowLatency ? 2 : 1)

        var raw: UnsafeMutablePointer<Int8>?; var len = 0
        let isContig = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &len, totalLengthOut: nil, dataPointerOut: &raw) == noErr && raw != nil && len == totalLen
        // Zero-copy, lock-free fast path for 99.5% of frames (contiguous non-keyframe AVCC/HVCC P-frames).
        if !isSync && isContig, let raw {
            raw.withMemoryRebound(to: UInt8.self, capacity: totalLen) { u8 in
                emit(u8, totalLen, id, ts, false, mediaKind)
            }
            return
        }

        lock.lock(); defer { lock.unlock() }
        out.removeAll(keepingCapacity: true); if out.capacity < totalLen + 256 { out.reserveCapacity(totalLen + 256) }
        if isSync {
            for idx in 0...(hevc ? 2 : 1) {
                var ptr: UnsafePointer<UInt8>?; var plen = 0
                let st = hevc
                    ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: &ptr, parameterSetSizeOut: &plen, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: &ptr, parameterSetSizeOut: &plen, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                guard st == noErr, let ptr, plen > 0 else { return }
                appendLengthPrefixed(ptr, plen)
            }
        }
        let headerLen = out.count, isHEVC = hevc
        func appendFilteredAVCC(_ b: UnsafeRawBufferPointer) -> Bool {
            var off = 0, slices = 0
            while off + 4 <= b.count {
                let sz = Int(b.loadUnaligned(fromByteOffset: off, as: UInt32.self).bigEndian); off += 4
                guard sz > 0, off + sz <= b.count else { return false }
                let t = isHEVC ? ((b[off] >> 1) & 0x3F) : (b[off] & 0x1F)
                let skip = isHEVC ? (t == 32 || t == 33 || t == 34 || t == 35 || t == 38) : (t == 7 || t == 8 || t == 9 || t == 12)
                if !skip {
                    var be = UInt32(sz).bigEndian
                    withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
                    out.append(contentsOf: b[off..<(off + sz)])
                    slices += 1
                }
                off += sz
            }
            return slices > 0
        }
        let ok: Bool
        if isContig, let raw {
            ok = appendFilteredAVCC(UnsafeRawBufferPointer(start: raw, count: len))
        } else {
            if contig.count < totalLen { contig = [UInt8](repeating: 0, count: totalLen) }
            guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: totalLen, destination: &contig) == noErr else { return }
            ok = contig.withUnsafeBytes { appendFilteredAVCC(UnsafeRawBufferPointer(rebasing: $0.prefix(totalLen))) }
        }
        guard ok, out.count > headerLen else { return }
        out.withUnsafeBytes {
            if let base = $0.bindMemory(to: UInt8.self).baseAddress {
                emit(base, $0.count, id, ts, isSync, mediaKind)
            }
        }
    }
}

private final class VTEncoderBox {
    weak var encoder: VideoEncoder?
    init(_ encoder: VideoEncoder) { self.encoder = encoder }
    func detach() { encoder = nil }
}

private func qkVTOutputCallback(
    outputCallbackRefCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTEncodeInfoFlags,
    sampleBuffer: CMSampleBuffer?
) {
    guard let outputCallbackRefCon else { return }
    let box = Unmanaged<VTEncoderBox>.fromOpaque(outputCallbackRefCon).takeUnretainedValue()
    guard let enc = box.encoder else { return }
    let wantKey = (UInt(bitPattern: sourceFrameRefCon) & 1) != 0
    enc.handleEncodedOutput(status: status, flags: infoFlags, sample: sampleBuffer, wantKey: wantKey)
}

final class VideoEncoder {
    let id: Int64, codec: VideoCodec
    var codecLabel: String { codec.label }
    private var session: VTCompressionSession?, callbackBox: VTEncoderBox?, callbackBoxRef: Unmanaged<VTEncoderBox>?
    private var frameRate: Int, customMbps = 0, rateFraction = 1.0, settleActive = false
    private var appliedRate = 0, appliedLimitBytes = 0, appliedWindow = 0.0, appliedExpectedFPS = 0, appliedMaxDelay = -1, lastPTS = -Double.infinity
    private let inFlightLock = NSLock(), maxInFlight: Int, lowLatency: Bool, useLowLatencyRC: Bool, sender: AVCCSender, autoTarget: Int, pixels: Int
    private var inFlight = 0
    private let keyLock = NSLock()
    private var retryKeyFrame = false, nextKeyRetryAt = 0.0, forceImmediateKey = false
    private var effectiveTarget: Int { customMbps > 0 ? customMbps * 1_000_000 : autoTarget }

    var onEncodedFrame: ((_ codec: UInt8, _ isKey: Bool, _ ptsUs: UInt64, _ data: UnsafePointer<UInt8>, _ len: Int) -> Void)? {
        get { sender.onFrame }
        set { sender.onFrame = newValue }
    }

    private static let forceKeyFrameOptions: CFDictionary = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary

    /// Step 0 M4 VideoToolbox pixel-budget cap:
    /// <= 6.8 MPix (e.g. 2752x2064) runs full 120 FPS; full 3840x2160 (8.29 MPix) is capped to 100 FPS
    /// (below M4's ~108.5 FPS single-engine ceiling) unless uncapped4K is explicitly requested.
    static func effectiveFPS(width: Int, height: Int, requestedFPS: Int, allowUncapped4K: Bool = false) -> Int {
        let pixels = width * height
        if pixels > 6_800_000 && requestedFPS > 100 && !allowUncapped4K {
            return 100
        }
        return max(1, requestedFPS)
    }

    static func recommendedMaxInFlight(pixels: Int, fps: Int) -> Int {
        if pixels > 6_800_000 { return 4 }
        if fps >= 90 { return 6 }
        return pixels > 2560 * 1440 ? 4 : 3
    }

    init?(_ id: Int64, width: Int, height: Int, fps: Int = 60, lowLatency: Bool, bitrateMbps: Int = 0, codec: VideoCodec = .h264Baseline) {
        self.id = id; self.lowLatency = lowLatency; self.codec = codec; self.frameRate = max(1, fps); self.sender = AVCCSender(codec: codec); self.pixels = width * height
        // Step 0 finding: EnableLowLatencyRateControl on HEVC halves throughput & breaks PrioritizeEncodingSpeedOverQuality (-12900).
        self.useLowLatencyRC = lowLatency && !codec.isHEVC
        self.maxInFlight = Self.recommendedMaxInFlight(pixels: self.pixels, fps: self.frameRate)
        let rawAuto = lowLatency ? min(45_000_000, max(8_000_000, pixels * 5)) : min(65_000_000, max(12_000_000, pixels * 6))
        autoTarget = codec.isHEVC ? max(6_000_000, Int(Double(rawAuto) * 0.85)) : rawAuto
        customMbps = (4...120).contains(bitrateMbps) ? bitrateMbps : 0
        var flags: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
        if useLowLatencyRC { flags[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
        let imgAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        let box = VTEncoderBox(self)
        let boxRef = Unmanaged.passRetained(box)
        var created: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: codec.isHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                                                      encoderSpecification: flags as CFDictionary, imageBufferAttributes: imgAttrs as CFDictionary, compressedDataAllocator: nil,
                                                      outputCallback: qkVTOutputCallback, refcon: boxRef.toOpaque(), compressionSessionOut: &created)
        guard createStatus == noErr, let session = created else {
            box.detach(); boxRef.release(); return nil
        }
        self.session = session; self.callbackBox = box; self.callbackBoxRef = boxRef
        let profile: CFString = codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : (codec == .h264High ? kVTProfileLevel_H264_High_AutoLevel : kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel)
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true, kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2, kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2, kVTCompressionPropertyKey_ProfileLevel: profile,
            kVTCompressionPropertyKey_ExpectedFrameRate: frameRate, kVTCompressionPropertyKey_MaxKeyFrameInterval: frameRate * 180,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 180.0, kVTCompressionPropertyKey_AverageBitRate: effectiveTarget
        ]
        for (k, v) in props {
            let code = VTSessionSetProperty(session, key: k, value: v as CFTypeRef)
            #if BENCH
            if code != noErr { record(["error": "VTSessionSetProperty", "status": code, "key": k]) }
            #endif
            if code != noErr {
                VTCompressionSessionInvalidate(session); self.session = nil
                box.detach(); boxRef.release(); self.callbackBox = nil; self.callbackBoxRef = nil
                return nil
            }
        }
        appliedExpectedFPS = frameRate
        applyMaxFrameDelay()
        if !useLowLatencyRC {
            // PrioritizeEncodingSpeedOverQuality=true is mandatory for 120Hz HEVC on M4; ignore -12900 if unsupported.
            let spdCode = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
            if spdCode != noErr && spdCode != -12900 {
                #if BENCH
                record(["warning": "PrioritizeEncodingSpeedOverQuality", "status": spdCode])
                #endif
            }
        }
        _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: 51 as CFNumber)
        applyBitrate(force: true)
        guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
            VTCompressionSessionInvalidate(session); self.session = nil
            box.detach(); boxRef.release(); self.callbackBox = nil; self.callbackBoxRef = nil
            return nil
        }
    }
    static func createBest(_ id: Int64, width: Int, height: Int, fps: Int = 60, lowLatency: Bool, bitrateMbps: Int, negotiated: VideoCodec) -> VideoEncoder? {
        let make = { (ll: Bool, c: VideoCodec) in VideoEncoder(id, width: width, height: height, fps: fps, lowLatency: ll, bitrateMbps: bitrateMbps, codec: c) }
        if negotiated == .hevc { return make(lowLatency, .hevc) ?? make(false, .hevc) }
        return (negotiated == .h264High ? make(lowLatency, .h264High) : nil) ?? make(lowLatency, .h264Baseline) ?? make(false, .h264Baseline)
    }
    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
        callbackBox?.detach()
        callbackBoxRef?.release()
    }
    private func applyMaxFrameDelay() {
        // Step 0 finding: MaxFrameDelayCount returns -12900 on M4 HEVC; skip for HEVC and silently ignore -12900 otherwise.
        guard let session, !codec.isHEVC else { return }
        let delay = pixels > 2560 * 1440 ? (frameRate >= 90 ? 2 : 1) : (frameRate >= 90 ? 1 : 0)
        guard delay != appliedMaxDelay else { return }
        appliedMaxDelay = delay
        let st = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: delay as CFNumber)
        if st == -12900 { return }
    }
    private func applyExpectedFPS(_ targetFPS: Int) {
        guard let session, targetFPS != appliedExpectedFPS else { return }
        appliedExpectedFPS = targetFPS
        _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: targetFPS as CFNumber)
    }
    private func applyBitrate(force: Bool = false) {
        guard let session else { return }
        var rate = Int(Double(effectiveTarget) * min(1, max(0.22, rateFraction)))
        if settleActive && rate < effectiveTarget {
            let floorRate = pixels > 2560 * 1440 ? 8_000_000 : (pixels > 1920 * 1080 ? 5_000_000 : 3_500_000)
            rate = min(effectiveTarget, max(rate, floorRate))
        }
        applyExpectedFPS(frameRate)
        if force || appliedRate == 0 || abs(rate - appliedRate) * 20 >= appliedRate {
            appliedRate = rate
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: rate as CFNumber)
        }
        let window = (!useLowLatencyRC && pixels <= 2560 * 1440) ? 0.5 : 1.0
        let burst = useLowLatencyRC ? 1.8 : 1.9
        let limitBytes = max(60_000, Int(Double(rate) * burst * window / 8.0))
        if force || appliedWindow != window || appliedLimitBytes == 0 || abs(limitBytes - appliedLimitBytes) * 20 >= appliedLimitBytes {
            appliedLimitBytes = limitBytes; appliedWindow = window
            _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [limitBytes, window] as CFArray)
        }
    }
    func setFrameRate(_ fps: Int) {
        guard let session, fps != frameRate else { return }; frameRate = fps
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (fps * 180) as CFNumber)
        applyMaxFrameDelay()
        applyExpectedFPS(fps)
    }
    func setBitrate(_ mbps: Int) { let c = (4...120).contains(mbps) ? mbps : 0; if c != customMbps { customMbps = c; applyBitrate(force: true) } }
    func setTargetBitrateBps(_ bps: Int) {
        let mbps = min(120, max(4, (bps + 500_000) / 1_000_000))
        if mbps != customMbps { customMbps = mbps; applyBitrate(force: true) }
    }
    func requestKeyFrame() {
        keyLock.lock(); forceImmediateKey = true; keyLock.unlock()
    }
    func consumeForceKeyFrame() -> Bool {
        keyLock.lock(); defer { keyLock.unlock() }
        let flag = forceImmediateKey; forceImmediateKey = false; return flag
    }
    func setSettle(_ active: Bool) { if settleActive != active { settleActive = active; if rateFraction < 0.99 { applyBitrate() } } }
    func adjust(_ fraction: Double) { rateFraction = fraction; applyBitrate() }
    private func markKeyFrameRetry(at now: Double) {
        keyLock.lock(); retryKeyFrame = true; nextKeyRetryAt = max(nextKeyRetryAt, now + 0.18); keyLock.unlock()
    }
    private func takeKeyFrameRetry(at now: Double) -> Bool {
        keyLock.lock(); defer { keyLock.unlock() }
        guard retryKeyFrame && now >= nextKeyRetryAt else { return false }
        retryKeyFrame = false; return true
    }
    private func tryAcquireSlot() -> Bool {
        inFlightLock.lock(); defer { inFlightLock.unlock() }
        guard inFlight < maxInFlight else { return false }
        inFlight += 1; return true
    }
    private func releaseSlot() {
        inFlightLock.lock(); if inFlight > 0 { inFlight -= 1 }; inFlightLock.unlock()
    }
    fileprivate func handleEncodedOutput(status: OSStatus, flags: VTEncodeInfoFlags, sample: CMSampleBuffer?, wantKey: Bool) {
        releaseSlot()
        if status != noErr || flags.contains(.frameDropped) || sample == nil {
            if wantKey { markKeyFrameRetry(at: CMClockGetTime(CMClockGetHostTimeClock()).seconds) }
            return
        }
        if let sample {
            #if BENCH
            measures.sample(sample.presentationTimeStamp, sample.totalSampleSize)
            #endif
            sender.send(sample, id, lowLatency)
        }
    }
    private func encodeAcquired(_ session: VTCompressionSession, _ pixel: CVPixelBuffer, at ts: CMTime, force: Bool) -> Bool {
        let now = ts.seconds
        let wantKey = force || takeKeyFrameRetry(at: now)
        let minDelta = 1.0 / Double(frameRate)
        let maxDelta = settleActive ? max(minDelta, 0.25) : minDelta * 2.0
        let delta = (lastPTS.isFinite && now > lastPTS) ? min(max(now - lastPTS, minDelta), maxDelta) : minDelta
        if now > lastPTS { lastPTS = now }
        let dur = CMTime(seconds: delta, preferredTimescale: 90_000)
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixel, presentationTimeStamp: ts, duration: dur,
                                                     frameProperties: wantKey ? Self.forceKeyFrameOptions : nil,
                                                     sourceFrameRefcon: UnsafeMutableRawPointer(bitPattern: wantKey ? 1 : 0),
                                                     infoFlagsOut: nil)
        if status != noErr {
            if wantKey { markKeyFrameRetry(at: now) }
            releaseSlot()
        }
        return status == noErr
    }
    func encode(_ pixel: CVPixelBuffer, at ts: CMTime, force: Bool) -> Bool {
        guard let session, tryAcquireSlot() else { return false }
        return encodeAcquired(session, pixel, at: ts, force: force)
    }
    func encodeAsync(_ pixel: CVPixelBuffer, at ts: CMTime, force: Bool, settle: Bool, on queue: DispatchQueue) -> Bool {
        guard let session, tryAcquireSlot() else { return false }
        queue.async {
            self.setSettle(settle)
            _ = self.encodeAcquired(session, pixel, at: ts, force: force)
        }
        return true
    }
}

final class Stereo {
    private let id: Int64
    private var codec: OpaquePointer?, pending = [Float](), readIndex = 0, output = [UInt8](repeating: 0, count: 4000), silentFrames = 0
    private(set) var transmittedFrames = 0, suppressedFrames = 0
    init(_ id: Int64) { self.id = id; pending.reserveCapacity(8192); codec = opus_encoder_create(48000, 2, OPUS_APPLICATION_AUDIO, nil); if let codec { tuneOpus(codec) } }
    deinit { if let codec { opus_encoder_destroy(codec) } }
    func pushInterleavedPCM(_ samples: UnsafePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        pending.append(contentsOf: UnsafeBufferPointer(start: samples, count: frames * 2))
        guard let codec else { return }
        drainPending(codec: codec)
    }
    func push(_ samples: CMSampleBuffer) {
        guard let desc = samples.formatDescription, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
              asbd.mSampleRate == 48000, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32 else { return }
        try? samples.withAudioBufferList { list, _ in
            guard list.count > 0, let left = list[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            let frames = samples.numSamples
            if list.count == 1 && list[0].mNumberChannels == 2 { pending.append(contentsOf: UnsafeBufferPointer(start: left, count: frames * 2)) }
            else {
                let right = list.count > 1 ? list[1].mData?.assumingMemoryBound(to: Float.self) ?? left : left
                pending.reserveCapacity(pending.count + frames * 2)
                for i in 0..<frames { pending.append(left[i]); pending.append(right[i]) }
            }
        }
        guard let codec else { return }
        drainPending(codec: codec)
    }
    private func drainPending(codec: OpaquePointer) {
        while pending.count - readIndex >= 1920 {
            let n = pending.withUnsafeBufferPointer { opus_encode_float(codec, $0.baseAddress! + readIndex, 960, &output, 4000) }
            if n > 0 && n <= 2 { silentFrames += 1; suppressedFrames += 1; if id > 0 { SendMedia(id, nil, 0, 20000, 0) } }
            else if n == 3 && output[1] == 0xFF && output[2] == 0xFE {
                silentFrames += 1
                if silentFrames <= 2 { transmittedFrames += 1; if id > 0 { SendMedia(id, &output, n, 20000, 0) } } else { suppressedFrames += 1; if id > 0 { SendMedia(id, nil, 0, 20000, 0) } }
            } else if n > 2 { silentFrames = 0; transmittedFrames += 1; if id > 0 { SendMedia(id, &output, n, 20000, 0) } }
            readIndex += 1920
        }
        if readIndex == pending.count { pending.removeAll(keepingCapacity: true); readIndex = 0 }
        else if readIndex >= 3840 { pending.removeFirst(readIndex); readIndex = 0 }
    }
}

struct FramePacer {
    private var period: Double, next = 0.0, lastSent = -Double.infinity
    private(set) var fresh = false, force = false
    private var leadTol: Double { min(0.0025, max(0.001, period * 0.18)) }
    var nextFreshDeadline: Double { max(0, next - leadTol) }
    func keepaliveDeadline(from now: Double) -> Double { lastSent.isFinite ? max(now + 0.005, lastSent + 0.5) : now + 0.02 }
    init(fps: Int) { period = 1 / Double(fps) }
    mutating func changeRate(_ fps: Int) { period = 1 / Double(fps); next = 0 }
    mutating func capture() { fresh = true }
    mutating func due(_ now: Double, sync: Bool) -> Bool { force = force || sync; return force || (fresh && now + leadTol >= next) || now - lastSent >= 0.5 }
    mutating func submitted(_ now: Double) { if fresh { next = min(now + leadTol, max(now - 0.001, next)) + period }; lastSent = now; fresh = false; force = false }
    mutating func submit(_ pixel: CVPixelBuffer, to enc: VideoEncoder, at ts: CMTime) {
        let needSync = (enc.id > 0 && NeedSync(enc.id) != 0) || enc.consumeForceKeyFrame()
        guard due(ts.seconds, sync: needSync) else { return }
        if enc.encode(pixel, at: ts, force: force) { submitted(ts.seconds) }
    }
    mutating func submitAsync(_ pixel: CVPixelBuffer, to enc: VideoEncoder, at ts: CMTime, on queue: DispatchQueue) {
        let needSync = (enc.id > 0 && NeedSync(enc.id) != 0) || enc.consumeForceKeyFrame()
        guard due(ts.seconds, sync: needSync) else { return }
        if enc.encodeAsync(pixel, at: ts, force: force, settle: false, on: queue) { submitted(ts.seconds) }
    }
}

struct SettleScheduler {
    // Wait 280ms of quiet so typing (130-240ms inter-key) never triggers redundant settle passes, then refine in 2 steps.
    static let intervals: [Double] = [0.280, 0.140]
    private var step = 0, active = false
    private(set) var nextAt = 0.0
    var hasPending: Bool { active && step < Self.intervals.count }
    mutating func onMotion(at now: Double) { step = 0; active = true; nextAt = now + Self.intervals[0] }
    mutating func reset() { step = 0; active = false; nextAt = 0.0 }
    func due(at now: Double) -> Bool { active && step < Self.intervals.count && now >= nextAt }
    mutating func advance(at now: Double) {
        step += 1
        if step < Self.intervals.count { nextAt = now + Self.intervals[step] } else { active = false }
    }
}

enum RemoteCursorGate {
    private static let lock = NSLock()
    private static var lastInputAt = -Double.infinity
    static func notePointerInput() {
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        lock.lock(); lastInputAt = now; lock.unlock()
    }
    static func isRecentlyDriven(at now: Double, within window: Double = 0.16) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return now - lastInputAt < window
    }
}

@MainActor enum CursorShapeDetector {
    private static func hashCursor(_ cursor: NSCursor) -> UInt64? {
        var h: UInt64 = 0xcbf29ce484222325
        let p: UInt64 = 0x100000001b3
        @inline(__always) func mix64(_ v: UInt64) { var x = v.littleEndian; for _ in 0..<8 { h ^= UInt64(UInt8(truncatingIfNeeded: x)); h &*= p; x >>= 8 } }
        @inline(__always) func mixBytes(_ ptr: UnsafePointer<UInt8>, _ n: Int) {
            let raw = UnsafeRawPointer(ptr); var off = 0; let end = n & ~7
            while off < end { h ^= raw.loadUnaligned(fromByteOffset: off, as: UInt64.self).littleEndian; h &*= p; off &+= 8 }
            while off < n { h ^= UInt64(ptr[off]); h &*= p; off &+= 1 }
        }
        mix64((cursor.hotSpot.x + 0.0).bitPattern); mix64((cursor.hotSpot.y + 0.0).bitPattern)
        mix64((cursor.image.size.width + 0.0).bitPattern); mix64((cursor.image.size.height + 0.0).bitPattern)
        let reps = cursor.image.representations.compactMap { $0 as? NSBitmapImageRep }.filter { !$0.isPlanar && $0.bitmapData != nil && $0.pixelsWide > 0 && $0.pixelsHigh > 0 }
        if let rep = reps.min(by: { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }), let data = rep.bitmapData {
            mix64(UInt64(bitPattern: Int64(rep.pixelsWide))); mix64(UInt64(bitPattern: Int64(rep.pixelsHigh))); mix64(UInt64(bitPattern: Int64(rep.bitsPerPixel)))
            let rowBytes = min(rep.bytesPerRow, (rep.pixelsWide * rep.bitsPerPixel + 7) / 8)
            if rowBytes == rep.bytesPerRow { mixBytes(data, rowBytes * rep.pixelsHigh) }
            else { for row in 0..<rep.pixelsHigh { mixBytes(data.advanced(by: row * rep.bytesPerRow), rowBytes) } }
            return h
        }
        guard let tiff = cursor.image.tiffRepresentation, !tiff.isEmpty else { return nil }
        tiff.withUnsafeBytes { raw in if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) { mixBytes(base, raw.count) } }
        return h
    }
    private static let table: [UInt64: String] = {
        let pairs: [(NSCursor, String)] = [
            (.arrow, "default"), (.iBeam, "text"), (.iBeamCursorForVerticalLayout, "text"), (.pointingHand, "pointer"),
            (.openHand, "grab"), (.closedHand, "grabbing"), (.resizeLeftRight, "ew-resize"), (.resizeLeft, "ew-resize"),
            (.resizeRight, "ew-resize"), (.resizeUpDown, "ns-resize"), (.resizeUp, "ns-resize"), (.resizeDown, "ns-resize"),
            (.crosshair, "crosshair"), (.operationNotAllowed, "not-allowed")
        ]
        var map: [UInt64: String] = [:]; map.reserveCapacity(pairs.count)
        for (c, name) in pairs { if let k = hashCursor(c), map[k] == nil { map[k] = name } }
        return map
    }()
    private static var lastSeed: Int32 = -1
    private static var lastCursorShape = "default"
    static func current(seedHint: Int32 = -1) -> (shape: String, seed: Int32) {
        let seed = seedHint >= 0 ? seedHint : qkCurrentCursorSeed()
        if seed >= 0 && seed == lastSeed { return (lastCursorShape, seed) }
        guard let cur = NSCursor.currentSystem else { return ("default", seed) }
        let shape = hashCursor(cur).flatMap { table[$0] } ?? "default"
        if seed >= 0 { lastSeed = seed }
        lastCursorShape = shape
        return (shape, seed)
    }
}

final class DesktopStream: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    let id: Int64
    private let video = DispatchQueue(label: "home.frames", qos: .userInteractive), encodeQueue = DispatchQueue(label: "home.encode", qos: .userInteractive)
    private let audio = DispatchQueue(label: "home.sound", qos: .userInteractive)
    private let cursorQueue = DispatchQueue(label: "home.cursor", qos: .userInitiated)
    private let detailWork = DispatchQueue(label: "home.detail", qos: .utility), stereo: Stereo, detailSeqLock = NSLock(), shapeLock = NSLock()
    private var stream: SCStream?, streamCfg: SCStreamConfiguration?, encoder: VideoEncoder?, latest: CVPixelBuffer?, timer: DispatchSourceTimer?, cursorTimer: DispatchSourceTimer?
    private var lastDetail: Int32?, lastDetailRect: CGRect?, lastDetailFrameSize: CGSize?, latestDetailSeq: Int32 = 0
    private var lastCrop = 0.0, lastUpdate = 0.0, cursorChecked = 0.0, cursorSent = 0.0, cursorActiveUntil = 0.0, shapeChecked = 0.0, nextTimerAt = Double.infinity
    private var captureDisplayID = CGMainDisplayID(), cachedDisplayBounds = CGRect.zero, cachedBoundsAt = -Double.infinity
    private var pacer: FramePacer, settle = SettleScheduler(), cursorPoint: CGPoint?, activeFPS = 60, cursorIdle = false, videoStopped = false, cursorStopped = false
    private var cachedCursorShape = "default", cachedCursorSeed: Int32 = -1, lastSentShape = "default", shapeRefreshing = false
    @MainActor private var settings: Playback
    @MainActor private var stopped = false
    var failed: ((String) -> Void)?, onDisplay: ((CGDirectDisplayID, Bool) -> Void)?
    var onEncodedFrame: ((_ codec: UInt8, _ isKey: Bool, _ ptsUs: UInt64, _ data: UnsafePointer<UInt8>, _ len: Int) -> Void)?
    var onAudioPCM: ((_ ptsUs: UInt64, _ interleavedPCM: UnsafePointer<Float>, _ frames: Int) -> Void)?
    var onDetailPNG: ((_ sequence: Int32, _ pngData: Data) -> Void)?
    var onDirtyDetail: ((_ sequence: Int32) -> Void)?
    var onCodecSelected: ((String) -> Void)?
    var onCursorUpdate: ((String) -> Void)?
    private var interleavedAudioScratch = [Float]()

    @MainActor init(_ id: Int64, settings: Playback) { self.id = id; self.stereo = Stereo(id); self.settings = settings; self.activeFPS = settings.fps; self.pacer = FramePacer(fps: settings.fps) }
    static func captureFrameInterval(for fps: Int) -> CMTime { CMTime(value: 85, timescale: CMTimeScale(max(1, fps) * 100)) }
    static func parseDirtyRects(_ raw: Any?) -> [CGRect]? {
        guard let list = raw as? [Any] else { return nil }
        var rects: [CGRect] = []; rects.reserveCapacity(list.count)
        for item in list {
            if let d = item as? NSDictionary, let r = CGRect(dictionaryRepresentation: d as CFDictionary) { rects.append(r) }
            else if let v = item as? NSValue, !(v is NSNumber), String(cString: v.objCType).contains("Rect") { rects.append(v.rectValue) }
            else { return nil }
        }
        return rects
    }
    static func detailAffected(detailRect: CGRect, dirtyRects: [CGRect]?, frameSize: CGSize, contentScale: Double) -> Bool {
        guard let dirtyRects else { return true }
        let target = detailRect.insetBy(dx: -2, dy: -2), hasDownscale = contentScale > 0 && contentScale < 0.99, s = CGFloat(contentScale)
        let unscaled = hasDownscale && dirtyRects.contains { !$0.isNull && !$0.isEmpty && ($0.maxX > frameSize.width + 2 || $0.maxY > frameSize.height + 2) }
        return dirtyRects.contains { r in
            guard !r.isNull && !r.isEmpty else { return false }
            let sc = CGRect(x: r.minX * s, y: r.minY * s, width: r.width * s, height: r.height * s)
            return unscaled ? sc.intersects(target) : (r.intersects(target) || (hasDownscale && sc.intersects(target)))
        }
    }
    static func shouldIdle(now: Double, lastUpdate: Double, cursorActiveUntil: Double, cursorMoved: Bool, hasPendingFrame: Bool) -> Bool {
        !hasPendingFrame && !cursorMoved && (now - lastUpdate > 0.5) && (now >= cursorActiveUntil)
    }
    static func captureSize(contentRect: CGRect, pointPixelScale: CGFloat, displayWidth: Int, displayHeight: Int, maxWidth: Int) -> (Int, Int) {
        var w = max(320, min(3840, Int(contentRect.width * pointPixelScale), maxWidth) / 2 * 2)
        var h = max(240, Int((Double(w) * Double(displayHeight) / Double(max(1, displayWidth)) / 2).rounded()) * 2)
        // Cap total pixels to standard 4K (3840x2160 = 8,294,400 px) so 16:10 / 4:3 displays stay within HEVC Level 5.1 budget.
        let maxPixels = 3840 * 2160
        if w * h > maxPixels {
            let scale = sqrt(Double(maxPixels) / Double(w * h))
            w = max(320, Int(Double(w) * scale) / 2 * 2)
            h = max(240, Int(Double(h) * scale) / 2 * 2)
        }
        return (w, h)
    }
    func detail(_ m: [String: Any]) {
        guard let req = DetailRequest(m) else { return }
        detailSeqLock.lock(); latestDetailSeq = req.sequence; detailSeqLock.unlock()
        video.async { [weak self] in
            guard let self, let pixel = self.latest else { return }
            let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds, sz = CGSize(width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel))
            guard now - self.lastUpdate > 0.2, now - self.lastCrop > 0.2, req.rect.maxX <= sz.width, req.rect.maxY <= sz.height else { return }
            // Crop only the requested viewport into an independent CGImage so the 4K SCK IOSurface returns to the pool immediately.
            guard let cropped = req.cropImage(from: pixel) else { return }
            self.lastDetail = req.sequence; self.lastDetailRect = req.rect; self.lastDetailFrameSize = sz; self.lastCrop = now
            self.detailWork.async { [weak self, id = self.id] in
                guard let self else { return }
                self.detailSeqLock.lock(); let still = self.latestDetailSeq == req.sequence; self.detailSeqLock.unlock()
                if still { req.sendCropped(cropped, to: id, onPNG: self.onDetailPNG) }
            }
        }
    }
    func pushExternalAudioPCM(_ interleavedPCM: UnsafePointer<Float>, frames: Int) {
        guard frames > 0, id > 0 else { return }
        let owned = Array(UnsafeBufferPointer(start: interleavedPCM, count: frames * 2))
        audio.async { [weak self] in
            owned.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    self?.stereo.pushInterleavedPCM(base, frames: frames)
                }
            }
        }
    }
    func requestKeyFrame() {
        video.async { [weak self] in self?.encoder?.requestKeyFrame() }
    }
    func setTargetBitrateBps(_ bps: Int) {
        video.async { [weak self] in
            guard let self, let enc = self.encoder else { return }
            self.encodeQueue.async { enc.setTargetBitrateBps(bps) }
        }
    }
    func invalidateDisplayBoundsCache() {
        cursorQueue.async { [weak self] in self?.cachedBoundsAt = -Double.infinity }
    }
    private func armVideoTimer(now: Double, fromTick: Bool) {
        guard let timer, !videoStopped else { return }
        let dueAt: Double
        let leeway: DispatchTimeInterval
        if pacer.force {
            dueAt = now + 0.0025; leeway = .microseconds(300)
        } else if pacer.fresh {
            dueAt = max(now + 0.001, pacer.nextFreshDeadline); leeway = .microseconds(300)
        } else {
            let idle = Self.shouldIdle(now: now, lastUpdate: lastUpdate, cursorActiveUntil: 0, cursorMoved: false, hasPendingFrame: settle.hasPending)
            var next = min(pacer.keepaliveDeadline(from: now), idle ? now + 0.120 : now + 0.022)
            if settle.hasPending { next = min(next, max(now + 0.004, settle.nextAt)) }
            dueAt = next; leeway = idle ? .milliseconds(16) : .milliseconds(3)
        }
        if !fromTick && dueAt >= nextTimerAt - 0.0008 && nextTimerAt > now { return }
        nextTimerAt = dueAt
        timer.schedule(deadline: .now() + max(0.001, dueAt - now), repeating: .never, leeway: leeway)
    }
    private func setCursorIdle(_ idle: Bool) {
        guard let cursorTimer, cursorIdle != idle else { return }; cursorIdle = idle
        let iv: DispatchTimeInterval = idle ? .milliseconds(75) : .milliseconds(14)
        cursorTimer.schedule(deadline: .now() + iv, repeating: iv, leeway: idle ? .milliseconds(15) : .milliseconds(2))
    }
    @MainActor func start(targetDisplayID: CGDirectDisplayID? = nil, isVirtual: Bool = false, preferredCodec: VideoCodec? = nil, capturesAudio: Bool = true) async throws {
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        var picked: SCDisplay?; var usingNative = false
        if let targetID = targetDisplayID, targetID != kCGNullDirectDisplay {
            for _ in 0..<(isVirtual ? 15 : 3) {
                if stopped { return }
                if let f = content.displays.first(where: { $0.displayID == targetID }) { picked = f; usingNative = isVirtual; break }
                try? await Task.sleep(nanoseconds: 80_000_000)
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            }
        }
        guard !stopped, let display = picked ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { throw StreamFailure() }
        onDisplay?(display.displayID, usingNative)
        let filter = SCContentFilter(display: display, excludingApplications: content.applications.filter { $0.processID == getpid() }, exceptingWindows: [])
        let (w, h) = Self.captureSize(contentRect: filter.contentRect, pointPixelScale: CGFloat(filter.pointPixelScale), displayWidth: display.width, displayHeight: display.height, maxWidth: settings.width)
        let fps = VideoEncoder.effectiveFPS(width: w, height: h, requestedFPS: settings.fps, allowUncapped4K: settings.uncapped4K)
        let negotiatedCodec = preferredCodec ?? (id > 0 ? (VideoCodec(rawValue: peerVideoProfile(id)) ?? .h264Baseline) : .hevc)
        guard let enc = VideoEncoder.createBest(id, width: w, height: h, fps: fps, lowLatency: settings.lowLatency, bitrateMbps: settings.bitrateMbps, negotiated: negotiatedCodec) else { throw StreamFailure() }
        enc.onEncodedFrame = onEncodedFrame
        if id > 0 { notifyPeer(id, "codec \(enc.codecLabel)") }
        onCodecSelected?(enc.codecLabel)
        video.sync { activeFPS = fps; pacer.changeRate(fps); lastUpdate = CMClockGetTime(CMClockGetHostTimeClock()).seconds; encoder = enc }
        cursorQueue.sync { captureDisplayID = display.displayID; cachedBoundsAt = -Double.infinity }
        let cfg = SCStreamConfiguration(); cfg.width = w; cfg.height = h; cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2; cfg.colorSpaceName = CGColorSpace.sRGB; cfg.minimumFrameInterval = Self.captureFrameInterval(for: fps)
        cfg.queueDepth = fps >= 90 ? 12 : 10; cfg.showsCursor = false; cfg.capturesAudio = capturesAudio; cfg.sampleRate = 48000; cfg.channelCount = 2; cfg.excludesCurrentProcessAudio = true
        streamCfg = cfg; let s = SCStream(filter: filter, configuration: cfg, delegate: self); stream = s
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: video)
        if capturesAudio { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audio) }
        try await s.startCapture()
        guard !stopped else { try? await s.stopCapture(); return }
        video.async { [weak self] in
            guard let self, !self.videoStopped else { return }
            let clock = DispatchSource.makeTimerSource(queue: self.video)
            clock.setEventHandler { [weak self] in self?.tick() }
            self.timer = clock; self.nextTimerAt = .infinity
            self.armVideoTimer(now: CMClockGetTime(CMClockGetHostTimeClock()).seconds, fromTick: true)
            clock.resume()
        }
        cursorQueue.async { [weak self] in
            guard let self, !self.cursorStopped else { return }
            let ct = DispatchSource.makeTimerSource(queue: self.cursorQueue)
            ct.schedule(deadline: .now(), repeating: .milliseconds(14), leeway: .milliseconds(2))
            ct.setEventHandler { [weak self] in
                guard let self, !self.cursorStopped else { return }
                self.reportCursor(CMClockGetTime(CMClockGetHostTimeClock()).seconds)
            }
            self.cursorTimer = ct; self.cursorIdle = false; ct.resume()
        }
    }
    @MainActor func updateRate(_ change: Playback) {
        let fpsChanged = settings.fps != change.fps, brChanged = settings.bitrateMbps != change.bitrateMbps
        guard fpsChanged || brChanged else { return }; settings = change
        video.async { [weak self] in
            guard let self else { return }
            let enc = self.encoder
            if fpsChanged {
                self.activeFPS = change.fps; self.pacer.changeRate(change.fps)
                self.armVideoTimer(now: CMClockGetTime(CMClockGetHostTimeClock()).seconds, fromTick: false)
            }
            if let enc {
                self.encodeQueue.async {
                    if fpsChanged { enc.setFrameRate(change.fps) }
                    if brChanged { enc.setBitrate(change.bitrateMbps) }
                }
            }
        }
        if fpsChanged, let cfg = streamCfg, let s = stream { cfg.minimumFrameInterval = Self.captureFrameInterval(for: change.fps); cfg.queueDepth = change.fps >= 90 ? 12 : 10; s.updateConfiguration(cfg) { _ in } }
    }
    private func displayBounds(_ now: Double) -> CGRect {
        if now - cachedBoundsAt < 1.0 && cachedDisplayBounds.width > 1 && cachedDisplayBounds.height > 1 { return cachedDisplayBounds }
        var r = CGDisplayBounds(captureDisplayID); if r.width <= 1 || r.height <= 1 { r = CGDisplayBounds(CGMainDisplayID()) }
        cachedDisplayBounds = r; cachedBoundsAt = now; return r
    }
    private func currentCursorShape(_ now: Double, urgent: Bool) -> String {
        let seed = qkCurrentCursorSeed()
        shapeLock.lock()
        let cur = cachedCursorShape
        if seed >= 0 && seed == cachedCursorSeed {
            shapeLock.unlock()
            return cur
        }
        let shouldPoll = !shapeRefreshing && (urgent ? now - shapeChecked >= 0.030 : now - shapeChecked >= 0.12)
        if shouldPoll { shapeRefreshing = true; shapeChecked = now }
        shapeLock.unlock()
        if shouldPoll {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let res = CursorShapeDetector.current(seedHint: seed)
                self.shapeLock.lock(); self.cachedCursorShape = res.shape; self.cachedCursorSeed = res.seed; self.shapeRefreshing = false; self.shapeLock.unlock()
            }
        }
        return cur
    }
    @discardableResult private func reportCursor(_ now: Double) -> Bool {
        let active = now < cursorActiveUntil
        guard now - cursorChecked >= (active ? 0.012 : 0.025) else { return false }; cursorChecked = now
        guard let pt = CGEvent(source: nil)?.location else { return false }
        let moved = pt != cursorPoint
        let shape = currentCursorShape(now, urgent: moved || active)
        let shapeChanged = shape != lastSentShape
        if !moved && !shapeChanged && !active { setCursorIdle(true) }
        guard moved || shapeChanged || now - cursorSent >= 1 else { return false }
        if moved { cursorPoint = pt }
        if moved || shapeChanged { cursorActiveUntil = now + 0.5; setCursorIdle(false) }
        if moved && !shapeChanged && RemoteCursorGate.isRecentlyDriven(at: now) { return false }
        let rect = displayBounds(now); guard rect.contains(pt), rect.width > 1, rect.height > 1 else { return false }
        cursorSent = now; lastSentShape = shape
        let cursorMsg = String(format: "cursor %.4f %.4f ", (pt.x - rect.minX) / (rect.width - 1), (pt.y - rect.minY) / (rect.height - 1)) + shape
        if id > 0 { notifyPeer(id, cursorMsg) }
        onCursorUpdate?(cursorMsg)
        return moved || shapeChanged
    }
    private func tick() {
        let ts = CMClockGetTime(CMClockGetHostTimeClock()), now = ts.seconds
        guard let encoder else { armVideoTimer(now: now, fromTick: true); return }
        if let latest {
            let needSync = (encoder.id > 0 && NeedSync(encoder.id) != 0) || encoder.consumeForceKeyFrame()
            if pacer.due(now, sync: needSync) {
                if encoder.encodeAsync(latest, at: ts, force: pacer.force, settle: false, on: encodeQueue) { pacer.submitted(now) }
            } else if settle.due(at: now) {
                if encoder.encodeAsync(latest, at: ts, force: false, settle: true, on: encodeQueue) { settle.advance(at: now) }
            }
        }
        armVideoTimer(now: now, fromTick: true)
    }
    func adapt(_ ratio: Double) {
        video.async { [weak self] in
            guard let self, let enc = self.encoder else { return }
            self.encodeQueue.async { enc.adjust(ratio) }
        }
    }
    private func forwardAudioPCMToNative(_ samples: CMSampleBuffer) {
        guard let onAudioPCM,
              let desc = samples.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
              asbd.mSampleRate == 48000,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32 else { return }
        let ptsUs = UInt64(max(0, CMTimeConvertScale(samples.presentationTimeStamp, timescale: 1_000_000, method: .default).value))
        try? samples.withAudioBufferList { list, _ in
            guard list.count > 0, let left = list[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            let frames = samples.numSamples
            guard frames > 0 else { return }
            if list.count == 1 && list[0].mNumberChannels == 2 {
                onAudioPCM(ptsUs, left, frames)
            } else {
                let right = list.count > 1 ? (list[1].mData?.assumingMemoryBound(to: Float.self) ?? left) : left
                let needed = frames * 2
                if interleavedAudioScratch.count < needed {
                    interleavedAudioScratch = [Float](repeating: 0, count: needed)
                }
                for i in 0..<frames {
                    interleavedAudioScratch[i * 2] = left[i]
                    interleavedAudioScratch[i * 2 + 1] = right[i]
                }
                interleavedAudioScratch.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress { onAudioPCM(ptsUs, base, frames) }
                }
            }
        }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio {
            if id > 0 { stereo.push(sample) }
            if onAudioPCM != nil { forwardAudioPCMToNative(sample) }
            return
        }
        guard type == .screen, let buffer = sample.imageBuffer,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let status = info[.status] as? Int else { return }
        if status != SCFrameStatus.idle.rawValue, let seq = lastDetail {
            let dirty: Bool
            if status == SCFrameStatus.complete.rawValue, let rect = lastDetailRect {
                let sz = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
                dirty = (lastDetailFrameSize != nil && lastDetailFrameSize != sz) || Self.detailAffected(detailRect: rect, dirtyRects: Self.parseDirtyRects(info[.dirtyRects]), frameSize: sz, contentScale: info[.contentScale] as? Double ?? 1.0)
            } else { dirty = true }
            if dirty {
                lastDetail = nil; lastDetailRect = nil; lastDetailFrameSize = nil
                if id > 0 { notifyPeer(id, "dirty \(seq)") }
                onDirtyDetail?(seq)
            }
        }
        if status == SCFrameStatus.complete.rawValue || status == SCFrameStatus.started.rawValue {
            let ts = CMClockGetTime(CMClockGetHostTimeClock()), now = ts.seconds
            latest = buffer; lastUpdate = now; pacer.capture(); settle.onMotion(at: now)
            if let encoder { pacer.submitAsync(buffer, to: encoder, at: ts, on: encodeQueue) }
            armVideoTimer(now: now, fromTick: false)
        } else if status == SCFrameStatus.blank.rawValue || status == SCFrameStatus.suspended.rawValue { latest = nil; settle.reset() }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) { DispatchQueue.main.async { [weak self] in self?.failed?(error.localizedDescription) } }
    @MainActor func stop() {
        stopped = true; failed = nil; onDisplay = nil
        video.async { self.videoStopped = true; self.timer?.cancel(); self.timer = nil; self.encoder = nil; self.latest = nil; self.settle.reset(); self.lastDetail = nil; self.lastDetailRect = nil; self.lastDetailFrameSize = nil }
        cursorQueue.async { self.cursorStopped = true; self.cursorTimer?.cancel(); self.cursorTimer = nil }
        stream?.stopCapture(completionHandler: { _ in }); stream = nil
    }
}
struct StreamFailure: Error {}
