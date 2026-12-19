import Foundation
import CoreVideo
import CoreMedia
import VideoToolbox
import IOSurface
import Metal
import Darwin

// MARK: - Timing & Process Metrics

@inline(__always)
func nowNs() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
}

func currentProcessRSSMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return 0.0 }
    return Double(info.resident_size) / (1024.0 * 1024.0)
}

func currentProcessCPUTimeSec() -> Double {
    var ru = rusage()
    getrusage(RUSAGE_SELF, &ru)
    let u = Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1_000_000.0
    let s = Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1_000_000.0
    return u + s
}

// MARK: - Benchmark Config & Results

enum CodecKind: String {
    case hevc = "HEVC"
    case h264High = "H264_High"
    case h264Base = "H264_Base"

    var cmCodec: CMVideoCodecType {
        switch self {
        case .hevc: return kCMVideoCodecType_HEVC
        case .h264High, .h264Base: return kCMVideoCodecType_H264
        }
    }

    var profileLevel: CFString {
        switch self {
        case .hevc: return kVTProfileLevel_HEVC_Main_AutoLevel
        case .h264High: return kVTProfileLevel_H264_High_AutoLevel
        case .h264Base: return kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel
        }
    }
}

enum PixFmt: String {
    case nv12 = "420v"
    case bgra = "BGRA"

    var osType: OSType {
        switch self {
        case .nv12: return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case .bgra: return kCVPixelFormatType_32BGRA
        }
    }
}

struct BenchCase {
    let name: String
    let width: Int
    let height: Int
    let targetFPS: Int
    let codec: CodecKind
    let pixFmt: PixFmt
    let realTime: Bool
    let allowLowLatencyRC: Bool
    let prioritizeSpeed: Bool
    let maxFrameDelay: Int // -1 = unset
    let maxInFlight: Int
    let bitrateMbps: Int
    let burstFactor: Double // 0 = no DataRateLimits
    let paced: Bool
    let useMetalUpdate: Bool
    let durationSec: Double
}

struct BenchResult {
    let c: BenchCase
    let createStatus: OSStatus
    let propStatuses: [(String, OSStatus)]
    let submitted: Int
    let encoded: Int
    let droppedVT: Int
    let skippedInFlight: Int
    let elapsedSec: Double
    let achievedFPS: Double
    let outputMbps: Double
    let p50Ms: Double
    let p95Ms: Double
    let p99Ms: Double
    let maxMs: Double
    let cpuPct: Double
    let rssMB: Double
    let keyFrames: Int
}

// MARK: - Zero-CPU-Fill High-Entropy IOSurface Ring Pool

final class PreFilledSurfaceRing {
    let width: Int
    let height: Int
    let pixFmt: PixFmt
    let ringCount: Int
    let pool: CVPixelBufferPool
    private(set) var buffers: [CVPixelBuffer] = []

    // Optional Metal GPU incremental updater (zero CPU lock in loop)
    private let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private let pipeline: MTLComputePipelineState?
    private var texCache: CVMetalTextureCache?

    init?(width: Int, height: Int, pixFmt: PixFmt, ringCount: Int = 8, enableMetal: Bool, realisticDesktop: Bool = false) {
        self.width = width
        self.height = height
        self.pixFmt = pixFmt
        self.ringCount = ringCount

        let poolAttrs: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: ringCount
        ]
        let pbAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixFmt.osType,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var createdPool: CVPixelBufferPool?
        let st = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, pbAttrs as CFDictionary, &createdPool)
        guard st == kCVReturnSuccess, let pool = createdPool else { return nil }
        self.pool = pool

        if enableMetal, let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue() {
            self.device = dev
            self.queue = q
            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
            self.texCache = cache

            let msl = """
            #include <metal_stdlib>
            using namespace metal;
            kernel void stamp_motion(texture2d<float, access::read_write> tex [[texture(0)]],
                                     constant uint4 &params [[buffer(0)]],
                                     uint2 gid [[thread_position_at_grid]]) {
                // params: x0, y0, w, h (moving 128x128 high-contrast tile)
                uint x = params.x + gid.x;
                uint y = params.y + gid.y;
                if (x >= tex.get_width() || y >= tex.get_height()) return;
                uint v = ((gid.x ^ gid.y ^ params.z) * 2654435761u) >> 24;
                float f = float(v) / 255.0;
                if (params.w == 1) {
                    tex.write(float4(f, f, f, 1.0), uint2(x, y));
                } else {
                    tex.write(float4(f, 1.0 - f, (gid.x & 15) / 15.0, 1.0), uint2(x, y));
                }
            }
            """
            // Fix Metal kernel attribute name (thread_position_in_grid)
            let fixedMsl = msl.replacingOccurrences(of: "thread_position_at_grid", with: "thread_position_in_grid")
            if let lib = try? dev.makeLibrary(source: fixedMsl, options: nil),
               let fn = lib.makeFunction(name: "stamp_motion"),
               let pso = try? dev.makeComputePipelineState(function: fn) {
                self.pipeline = pso
            } else {
                self.pipeline = nil
            }
        } else {
            self.device = nil
            self.queue = nil
            self.pipeline = nil
            self.texCache = nil
        }

        // Pre-fill all ring buffers ONCE during warm-up (never locked inside timed loop)
        buffers.reserveCapacity(ringCount)
        for idx in 0..<ringCount {
            var pb: CVPixelBuffer?
            let pst = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
            guard pst == kCVReturnSuccess, let pb else { return nil }
            Self.populateHighEntropyFrame(pb, frameSeed: idx, width: width, height: height, pixFmt: pixFmt, realisticDesktop: realisticDesktop)
            buffers.append(pb)
        }
    }

    private static func populateHighEntropyFrame(_ pb: CVPixelBuffer, frameSeed: Int, width: Int, height: Int, pixFmt: PixFmt, realisticDesktop: Bool) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        // Deterministic high-entropy desktop-like texture + moving blocks across ring indices.
        // In realisticDesktop mode, background stays coherent across frames while a 512x256 window moves.
        let bgSeed = realisticDesktop ? 0 : frameSeed
        let boxW = realisticDesktop ? 512 : 256
        let boxH = realisticDesktop ? 256 : 128
        let bandY = (frameSeed * (height / 8)) % max(1, height - boxH)
        let bandX = (frameSeed * 317) % max(1, width - boxW)

        switch pixFmt {
        case .nv12:
            if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
                let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
                let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
                for y in 0..<height {
                    let row = yPtr.advanced(by: y * yStride)
                    let inBandY = (y >= bandY && y < bandY + boxH)
                    let lineSeed = UInt32(truncatingIfNeeded: y) &* 2654435761 ^ (UInt32(truncatingIfNeeded: bgSeed) &* 0x9e3779b9)
                    // Desktop simulation: sharp horizontal text-like bars + 16x16 texture + moving box
                    var x = 0
                    while x < width {
                        let inBox = inBandY && (x >= bandX && x < bandX + boxW)
                        let blockVal: UInt8
                        if inBox {
                            let h = lineSeed ^ (UInt32(truncatingIfNeeded: (x - bandX) >> 2) &* 0x85ebca6b)
                            blockVal = UInt8(truncatingIfNeeded: (h >> 24) ^ UInt32(truncatingIfNeeded: (x - bandX) + (y - bandY) + frameSeed * 37))
                        } else if (y % 24) < 10 && ((x / 8 + y / 24) % 5 != 0) {
                            // Sharp text-like high-frequency vertical edges
                            let h = lineSeed ^ (UInt32(truncatingIfNeeded: x) &* 0x27d4eb2d)
                            blockVal = ((x + bgSeed) & 1 == 0) ? UInt8(30 + (h & 31)) : UInt8(210 + (h & 31))
                        } else {
                            // Smooth desktop gradient + subtle noise
                            let grad = (x * 180 / max(1, width) + y * 50 / max(1, height)) & 0xFF
                            let n = ((lineSeed ^ (UInt32(truncatingIfNeeded: x) &* 7919)) >> 27) & 0x1F
                            blockVal = UInt8(min(235, max(16, grad ^ Int(n))))
                        }
                        let span = min(4, width - x)
                        for k in 0..<span {
                            row[x + k] = blockVal &+ UInt8((k * 17) & 0x1F)
                        }
                        x += span
                    }
                }
            }
            if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
                let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
                let uvH = CVPixelBufferGetHeightOfPlane(pb, 1)
                let uvW = CVPixelBufferGetWidthOfPlane(pb, 1)
                let uvPtr = uvBase.assumingMemoryBound(to: UInt8.self)
                for y in 0..<uvH {
                    let row = uvPtr.advanced(by: y * uvStride)
                    let inBand = (y * 2 >= bandY && y * 2 < bandY + boxH)
                    for x in 0..<uvW {
                        let inBox = inBand && (x * 2 >= bandX && x * 2 < bandX + boxW)
                        let u = inBox ? UInt8((80 + x + frameSeed * 23) & 0xFF) : UInt8(96 + ((x * 64) / max(1, uvW)))
                        let v = inBox ? UInt8((180 - y + frameSeed * 19) & 0xFF) : UInt8(144 - ((y * 64) / max(1, uvH)))
                        row[x * 2] = u
                        row[x * 2 + 1] = v
                    }
                }
            }
        case .bgra:
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let stride = CVPixelBufferGetBytesPerRow(pb)
                let ptr = base.assumingMemoryBound(to: UInt32.self)
                let strideU32 = stride / 4
                for y in 0..<height {
                    let row = ptr.advanced(by: y * strideU32)
                    let inBandY = (y >= bandY && y < bandY + 128)
                    let lineSeed = (UInt32(truncatingIfNeeded: y) &* 2654435761) ^ (UInt32(truncatingIfNeeded: frameSeed) &* 0x9e3779b9)
                    for x in 0..<width {
                        let inBox = inBandY && (x >= bandX && x < bandX + 256)
                        let r: UInt32
                        let g: UInt32
                        let b: UInt32
                        if inBox {
                            let h = lineSeed ^ (UInt32(truncatingIfNeeded: x) &* 0x85ebca6b)
                            r = (h >> 24) & 0xFF
                            g = (h >> 16) & 0xFF
                            b = (h >> 8) & 0xFF
                        } else if (y % 24) < 10 {
                            let h = (lineSeed ^ (UInt32(truncatingIfNeeded: x) &* 0x27d4eb2d)) & 0xFF
                            r = h; g = 255 - h; b = (h ^ 0x55)
                        } else {
                            r = UInt32((x * 255) / max(1, width))
                            g = UInt32((y * 255) / max(1, height))
                            b = UInt32((x ^ y ^ (frameSeed * 31)) & 0xFF)
                        }
                        row[x] = (0xFF << 24) | (r << 16) | (g << 8) | b
                    }
                }
            }
        }
    }

    func gpuStampFrame(_ pb: CVPixelBuffer, frameIdx: Int) {
        guard let q = queue, let pso = pipeline, let cache = texCache else { return }
        let plane = 0
        let mtlFmt: MTLPixelFormat = (pixFmt == .nv12) ? .r8Unorm : .bgra8Unorm
        var cvTex: CVMetalTexture?
        let st = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, mtlFmt, width, height, plane, &cvTex)
        guard st == kCVReturnSuccess, let cvTex, let tex = CVMetalTextureGetTexture(cvTex) else { return }
        guard let cmd = q.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else { return }
        let tileW = 256
        let tileH = 128
        let x0 = UInt32((frameIdx * 47) % max(1, width - tileW))
        let y0 = UInt32((frameIdx * 29) % max(1, height - tileH))
        var params = SIMD4<UInt32>(x0, y0, UInt32(frameIdx), pixFmt == .nv12 ? 1 : 0)
        enc.setComputePipelineState(pso)
        enc.setTexture(tex, index: 0)
        enc.setBytes(&params, length: MemoryLayout<SIMD4<UInt32>>.size, index: 0)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: tileW, height: tileH, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
    }
}

// MARK: - Benchmark Runner

private final class SessionCtx {
    let lock = NSLock()
    var inFlight = 0
    var encoded = 0
    var droppedVT = 0
    var keyFrames = 0
    var totalBytes: Int64 = 0
    var latenciesNs: [UInt64] = []
    var submitTimesNs: [Int: UInt64] = [:]
    var doneSem = DispatchSemaphore(value: 0)
    var expectedToWait = 0

    func reserveSubmit(seq: Int, maxInFlight: Int, tNs: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if inFlight >= maxInFlight { return false }
        inFlight += 1
        submitTimesNs[seq] = tNs
        return true
    }

    func onOutput(seq: Int, status: OSStatus, flags: VTEncodeInfoFlags, sample: CMSampleBuffer?) {
        let now = nowNs()
        var shouldSignal = false
        lock.lock()
        if inFlight > 0 { inFlight -= 1 }
        if let t0 = submitTimesNs.removeValue(forKey: seq), now >= t0 {
            latenciesNs.append(now - t0)
        }
        if status != noErr || flags.contains(.frameDropped) || sample == nil {
            droppedVT += 1
        } else if let sample {
            encoded += 1
            totalBytes += Int64(sample.totalSampleSize)
            let isSync = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?
                .first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
            if isSync { keyFrames += 1 }
        }
        if expectedToWait > 0 && inFlight == 0 {
            shouldSignal = true
        }
        lock.unlock()
        if shouldSignal { doneSem.signal() }
    }

    func cancelSubmit(seq: Int) {
        lock.lock()
        if inFlight > 0 { inFlight -= 1 }
        submitTimesNs.removeValue(forKey: seq)
        lock.unlock()
    }
}

private func vtOutputCB(
    outputCallbackRefCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTEncodeInfoFlags,
    sampleBuffer: CMSampleBuffer?
) {
    guard let outputCallbackRefCon else { return }
    let ctx = Unmanaged<SessionCtx>.fromOpaque(outputCallbackRefCon).takeUnretainedValue()
    let seq = Int(bitPattern: sourceFrameRefCon)
    ctx.onOutput(seq: seq, status: status, flags: infoFlags, sample: sampleBuffer)
}

func runOneCase(_ c: BenchCase, ring: PreFilledSurfaceRing) -> BenchResult {
    let ctx = SessionCtx()
    let ctxRef = Unmanaged.passRetained(ctx)

    var spec: [CFString: Any] = [
        kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
    ]
    if c.allowLowLatencyRC {
        spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
    }

    let imgAttrs: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: c.pixFmt.osType,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
    ]

    var sessionOpt: VTCompressionSession?
    let createSt = VTCompressionSessionCreate(
        allocator: kCFAllocatorDefault,
        width: Int32(c.width),
        height: Int32(c.height),
        codecType: c.codec.cmCodec,
        encoderSpecification: spec as CFDictionary,
        imageBufferAttributes: imgAttrs as CFDictionary,
        compressedDataAllocator: nil,
        outputCallback: vtOutputCB,
        refcon: ctxRef.toOpaque(),
        compressionSessionOut: &sessionOpt
    )

    guard createSt == noErr, let session = sessionOpt else {
        ctxRef.release()
        return BenchResult(
            c: c, createStatus: createSt, propStatuses: [],
            submitted: 0, encoded: 0, droppedVT: 0, skippedInFlight: 0,
            elapsedSec: 0, achievedFPS: 0, outputMbps: 0,
            p50Ms: 0, p95Ms: 0, p99Ms: 0, maxMs: 0,
            cpuPct: 0, rssMB: currentProcessRSSMB(), keyFrames: 0
        )
    }

    var propStatuses: [(String, OSStatus)] = []
    func setProp(_ name: String, _ key: CFString, _ val: CFTypeRef) {
        let st = VTSessionSetProperty(session, key: key, value: val)
        propStatuses.append((name, st))
    }

    setProp("RealTime", kVTCompressionPropertyKey_RealTime, c.realTime ? kCFBooleanTrue : kCFBooleanFalse)
    setProp("AllowFrameReordering", kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
    setProp("ProfileLevel", kVTCompressionPropertyKey_ProfileLevel, c.codec.profileLevel)
    setProp("ExpectedFrameRate", kVTCompressionPropertyKey_ExpectedFrameRate, c.targetFPS as CFNumber)
    setProp("MaxKeyFrameInterval", kVTCompressionPropertyKey_MaxKeyFrameInterval, (c.targetFPS * 10) as CFNumber)
    setProp("MaxKeyFrameIntervalDuration", kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 10.0 as CFNumber)
    setProp("ColorPrimaries", kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
    setProp("TransferFunction", kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
    setProp("YCbCrMatrix", kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
    setProp("PrioritizeEncodingSpeedOverQuality", kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, c.prioritizeSpeed ? kCFBooleanTrue : kCFBooleanFalse)
    if c.maxFrameDelay >= 0 {
        setProp("MaxFrameDelayCount", kVTCompressionPropertyKey_MaxFrameDelayCount, c.maxFrameDelay as CFNumber)
    }
    let bps = c.bitrateMbps * 1_000_000
    setProp("AverageBitRate", kVTCompressionPropertyKey_AverageBitRate, bps as CFNumber)
    if c.burstFactor > 0 {
        let win = 1.0
        let limitBytes = Int(Double(bps) * c.burstFactor * win / 8.0)
        setProp("DataRateLimits", kVTCompressionPropertyKey_DataRateLimits, [limitBytes, win] as CFArray)
    }
    setProp("MaxAllowedFrameQP", kVTCompressionPropertyKey_MaxAllowedFrameQP, 51 as CFNumber)

    _ = VTCompressionSessionPrepareToEncodeFrames(session)

    // Warm up 8 frames (outside timed loop)
    for i in 0..<8 {
        let pb = ring.buffers[i % ring.ringCount]
        let pts = CMTime(value: Int64(i), timescale: CMTimeScale(c.targetFPS))
        let dur = CMTime(value: 1, timescale: CMTimeScale(c.targetFPS))
        _ = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pb, presentationTimeStamp: pts, duration: dur,
            frameProperties: nil, sourceFrameRefcon: UnsafeMutableRawPointer(bitPattern: 10_000 + i), infoFlagsOut: nil
        )
    }
    VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    ctx.lock.lock()
    ctx.encoded = 0
    ctx.droppedVT = 0
    ctx.keyFrames = 0
    ctx.totalBytes = 0
    ctx.latenciesNs.removeAll(keepingCapacity: true)
    ctx.submitTimesNs.removeAll(keepingCapacity: true)
    ctx.inFlight = 0
    ctx.lock.unlock()

    // Timed encoding loop: ZERO CPU pixel fill!
    let targetFrames = max(30, Int((Double(c.targetFPS) * c.durationSec).rounded()))
    let intervalNs = UInt64(1_000_000_000.0 / Double(c.targetFPS))
    let dur = CMTime(value: 1, timescale: CMTimeScale(c.targetFPS))
    let forceKeyOpts: CFDictionary = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary

    let cpuStart = currentProcessCPUTimeSec()
    let tStartNs = nowNs()
    var submitted = 0
    var skipped = 0

    for idx in 0..<targetFrames {
        if c.paced && idx > 0 {
            let targetNs = tStartNs + UInt64(idx) * intervalNs
            let now = nowNs()
            if targetNs > now {
                let remNs = targetNs - now
                if remNs > 150_000 {
                    var ts = timespec(tv_sec: Int(remNs / 1_000_000_000), tv_nsec: Int(remNs % 1_000_000_000))
                    nanosleep(&ts, nil)
                }
            }
        } else if !c.paced {
            // Spin-wait lightly when maxInFlight is full so we measure raw encoder saturation throughput
            while true {
                ctx.lock.lock()
                let busy = ctx.inFlight >= c.maxInFlight
                ctx.lock.unlock()
                if !busy { break }
                var ts = timespec(tv_sec: 0, tv_nsec: 100_000)
                nanosleep(&ts, nil)
            }
        }

        let pb = ring.buffers[idx % ring.ringCount]
        if c.useMetalUpdate {
            ring.gpuStampFrame(pb, frameIdx: idx)
        }

        let seq = idx + 1
        let submitNs = nowNs()
        guard ctx.reserveSubmit(seq: seq, maxInFlight: c.maxInFlight, tNs: submitNs) else {
            skipped += 1
            continue
        }

        let pts = CMTime(value: Int64(100 + idx), timescale: CMTimeScale(c.targetFPS))
        let st = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pb,
            presentationTimeStamp: pts,
            duration: dur,
            frameProperties: (idx == 0) ? forceKeyOpts : nil,
            sourceFrameRefcon: UnsafeMutableRawPointer(bitPattern: seq),
            infoFlagsOut: nil
        )
        if st != noErr {
            ctx.cancelSubmit(seq: seq)
            skipped += 1
        } else {
            submitted += 1
        }
    }

    VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    let tEndNs = nowNs()
    let cpuEnd = currentProcessCPUTimeSec()

    VTCompressionSessionInvalidate(session)
    ctxRef.release()

    let elapsedSec = max(0.0001, Double(tEndNs - tStartNs) / 1_000_000_000.0)
    let cpuPct = ((cpuEnd - cpuStart) / elapsedSec) * 100.0
    let rssMB = currentProcessRSSMB()

    ctx.lock.lock()
    let encoded = ctx.encoded
    let droppedVT = ctx.droppedVT
    let keyFrames = ctx.keyFrames
    let totalBytes = ctx.totalBytes
    let lats = ctx.latenciesNs.sorted()
    ctx.lock.unlock()

    func pct(_ p: Double) -> Double {
        guard !lats.isEmpty else { return 0 }
        let idx = min(lats.count - 1, max(0, Int((Double(lats.count - 1) * p).rounded())))
        return Double(lats[idx]) / 1_000_000.0
    }

    let achievedFPS = Double(encoded) / elapsedSec
    let outputMbps = (Double(totalBytes) * 8.0 / elapsedSec) / 1_000_000.0

    return BenchResult(
        c: c, createStatus: createSt, propStatuses: propStatuses,
        submitted: submitted, encoded: encoded, droppedVT: droppedVT, skippedInFlight: skipped,
        elapsedSec: elapsedSec, achievedFPS: achievedFPS, outputMbps: outputMbps,
        p50Ms: pct(0.50), p95Ms: pct(0.95), p99Ms: pct(0.99), maxMs: pct(1.0),
        cpuPct: cpuPct, rssMB: rssMB, keyFrames: keyFrames
    )
}

func formatPropErrors(_ props: [(String, OSStatus)]) -> String {
    let errs = props.filter { $0.1 != noErr }.map { "\($0.0)=\($0.1)" }
    return errs.isEmpty ? "ALL_OK" : errs.joined(separator: ",")
}

func pad(_ s: String, _ w: Int) -> String {
    if s.count >= w { return s }
    return s + String(repeating: " ", count: w - s.count)
}

func printResultRow(_ r: BenchResult) {
    let props = formatPropErrors(r.propStatuses)
    let nums = String(
        format: "%4dx%-4d | %3d | RT=%d LLRC=%d Spd=%d Dly=%2d IF=%d | %3dM(%.1f) | %@ | FPS=%6.1f | Out=%6.2fM | P50=%5.2f P95=%5.2f P99=%5.2f Max=%5.2f | DropVT=%d SkipIF=%d | CPU=%5.1f%% RSS=%.1fMB",
        r.c.width, r.c.height, r.c.targetFPS,
        r.c.realTime ? 1 : 0, r.c.allowLowLatencyRC ? 1 : 0, r.c.prioritizeSpeed ? 1 : 0,
        r.c.maxFrameDelay, r.c.maxInFlight,
        r.c.bitrateMbps, r.c.burstFactor,
        r.c.paced ? "paced" : "unpac",
        r.achievedFPS, r.outputMbps,
        r.p50Ms, r.p95Ms, r.p99Ms, r.maxMs,
        r.droppedVT, r.skippedInFlight,
        r.cpuPct, r.rssMB
    )
    print("\(pad(r.c.name, 34)) | \(pad(r.c.codec.rawValue, 9)) | \(pad(r.c.pixFmt.rawValue, 4)) | \(nums) | \(props)")
    fflush(stdout)
}

// MARK: - Main Matrix

let dur = 1.25

func buildMatrix() -> [(String, Int, Int, PixFmt, Bool, Bool, [BenchCase])] {
    var groups: [(String, Int, Int, PixFmt, Bool, Bool, [BenchCase])] = []

    // Group 1: 3840x2160 420v (Primary 4K120 sweep)
    var g4k420: [BenchCase] = []
    g4k420.append(BenchCase(name: "4K60_HEVC_420v_base", width: 3840, height: 2160, targetFPS: 60, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 4, bitrateMbps: 45, burstFactor: 1.9, paced: true, useMetalUpdate: false, durationSec: dur))
    g4k420.append(BenchCase(name: "4K120_HEVC_420v_unpaced_ceil", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: false, useMetalUpdate: false, durationSec: dur))
    g4k420.append(BenchCase(name: "4K120_HEVC_420v_LLRC_on_unpac", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: true, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: false, useMetalUpdate: false, durationSec: dur))
    g4k420.append(BenchCase(name: "4K120_HEVC_420v_RT_off_unpac", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: false, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: false, useMetalUpdate: false, durationSec: dur))
    g4k420.append(BenchCase(name: "4K120_H264High_420v_unpac", width: 3840, height: 2160, targetFPS: 120, codec: .h264High, pixFmt: .nv12, realTime: true, allowLowLatencyRC: true, prioritizeSpeed: true, maxFrameDelay: 2, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: false, useMetalUpdate: false, durationSec: dur))
    g4k420.append(BenchCase(name: "4K120_H264Base_420v_unpac", width: 3840, height: 2160, targetFPS: 120, codec: .h264Base, pixFmt: .nv12, realTime: true, allowLowLatencyRC: true, prioritizeSpeed: true, maxFrameDelay: 2, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: false, useMetalUpdate: false, durationSec: dur))

    // Sweep MaxFrameDelayCount (0,1,2,4) & PrioritizeSpeed (true/false) & LLRC (true/false)
    for dly in [0, 1, 2, 4] {
        g4k420.append(BenchCase(name: "4K120_HEVC_dly\(dly)_IF6", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: dly, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: false, durationSec: dur))
    }
    g4k420.append(BenchCase(name: "4K120_HEVC_spd0_dlyunset", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: false, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: false, durationSec: dur))
    g4k420.append(BenchCase(name: "4K120_HEVC_LLRC1_paced", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: true, prioritizeSpeed: true, maxFrameDelay: 1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: false, durationSec: dur))
    g4k420.append(BenchCase(name: "4K120_HEVC_RT0_paced", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: false, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: false, durationSec: dur))

    // Sweep maxInFlight (4, 6, 8)
    for inf in [4, 6, 8] {
        g4k420.append(BenchCase(name: "4K120_HEVC_IF\(inf)_65M", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: inf, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: false, durationSec: dur))
    }

    // Sweep bitrates (25, 45, 65, 90, 120 Mbps) & burst (1.5x vs 2.0x)
    for br in [25, 45, 65, 90, 120] {
        let burst = (br >= 90) ? 2.0 : 1.8
        g4k420.append(BenchCase(name: "4K120_HEVC_\(br)M_b\(burst)", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: br, burstFactor: burst, paced: true, useMetalUpdate: false, durationSec: dur))
    }
    g4k420.append(BenchCase(name: "4K120_HEVC_65M_b1.5", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.5, paced: true, useMetalUpdate: false, durationSec: dur))
    g4k420.append(BenchCase(name: "4K120_H264High_65M_paced", width: 3840, height: 2160, targetFPS: 120, codec: .h264High, pixFmt: .nv12, realTime: true, allowLowLatencyRC: true, prioritizeSpeed: true, maxFrameDelay: 2, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: false, durationSec: dur))
    g4k420.append(BenchCase(name: "4K120_H264Base_65M_paced", width: 3840, height: 2160, targetFPS: 120, codec: .h264Base, pixFmt: .nv12, realTime: true, allowLowLatencyRC: true, prioritizeSpeed: true, maxFrameDelay: 2, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: false, durationSec: dur))
    g4k420.append(BenchCase(name: "4K120_H264High_LLRC0_unpac", width: 3840, height: 2160, targetFPS: 120, codec: .h264High, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: false, useMetalUpdate: false, durationSec: dur))
    g4k420.append(BenchCase(name: "4K120_H264Base_LLRC0_unpac", width: 3840, height: 2160, targetFPS: 120, codec: .h264Base, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: false, useMetalUpdate: false, durationSec: dur))
    g4k420.append(BenchCase(name: "4K120_HEVC_65M_noLimit", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 0.0, paced: true, useMetalUpdate: false, durationSec: dur))

    groups.append(("3840x2160_420v_FullChurn", 3840, 2160, .nv12, false, false, g4k420))

    // Group 1b: 3840x2160 420v Realistic Desktop Motion (coherent background + moving 512x256 window)
    let g4kDesktop: [BenchCase] = [
        BenchCase(name: "4K120_Desk_HEVC_unpaced", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: false, useMetalUpdate: false, durationSec: dur),
        BenchCase(name: "4K120_Desk_HEVC_IF6_65M", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: false, durationSec: dur),
        BenchCase(name: "4K120_Desk_HEVC_IF8_65M", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 8, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: false, durationSec: dur),
        BenchCase(name: "4K120_Desk_HEVC_90M_b2.0", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 8, bitrateMbps: 90, burstFactor: 2.0, paced: true, useMetalUpdate: false, durationSec: dur),
        BenchCase(name: "4K120_Desk_H264High_LLRC0", width: 3840, height: 2160, targetFPS: 120, codec: .h264High, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: false, durationSec: dur),
    ]
    groups.append(("3840x2160_420v_Desktop", 3840, 2160, .nv12, false, true, g4kDesktop))

    // Group 2: 3840x2160 BGRA (Format comparison + Metal GPU live-stamp verification)
    let g4kBGRA: [BenchCase] = [
        BenchCase(name: "4K120_HEVC_BGRA_65M_paced", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .bgra, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: false, durationSec: dur),
        BenchCase(name: "4K120_HEVC_BGRA_unpaced", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .bgra, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: false, useMetalUpdate: false, durationSec: dur),
        BenchCase(name: "4K120_HEVC_BGRA_MetalStamp", width: 3840, height: 2160, targetFPS: 120, codec: .hevc, pixFmt: .bgra, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: true, durationSec: dur),
    ]
    groups.append(("3840x2160_BGRA", 3840, 2160, .bgra, true, false, g4kBGRA))

    // Group 3: 2752x2064 (iPad Pro M4 13" native resolution) 420v
    var gIPad420: [BenchCase] = [
        BenchCase(name: "iPad60_HEVC_420v_base", width: 2752, height: 2064, targetFPS: 60, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 4, bitrateMbps: 45, burstFactor: 1.9, paced: true, useMetalUpdate: false, durationSec: dur),
        BenchCase(name: "iPad120_HEVC_420v_unpaced", width: 2752, height: 2064, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: false, useMetalUpdate: false, durationSec: dur),
        BenchCase(name: "iPad120_HEVC_LLRC1_unpac", width: 2752, height: 2064, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: true, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: false, useMetalUpdate: false, durationSec: dur),
        BenchCase(name: "iPad120_H264High_LLRC0_unpac", width: 2752, height: 2064, targetFPS: 120, codec: .h264High, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: false, useMetalUpdate: false, durationSec: dur),
    ]
    for dly in [0, 1, 2, 4] {
        gIPad420.append(BenchCase(name: "iPad120_HEVC_dly\(dly)_IF6", width: 2752, height: 2064, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: dly, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: false, durationSec: dur))
    }
    for inf in [4, 6, 8] {
        gIPad420.append(BenchCase(name: "iPad120_HEVC_IF\(inf)_65M", width: 2752, height: 2064, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: inf, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: false, durationSec: dur))
    }
    for br in [25, 45, 65, 90, 120] {
        let burst = (br >= 90) ? 2.0 : 1.8
        gIPad420.append(BenchCase(name: "iPad120_HEVC_\(br)M_b\(burst)", width: 2752, height: 2064, targetFPS: 120, codec: .hevc, pixFmt: .nv12, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: br, burstFactor: burst, paced: true, useMetalUpdate: false, durationSec: dur))
    }
    groups.append(("2752x2064_420v", 2752, 2064, .nv12, false, true, gIPad420))

    // Group 4: 2752x2064 BGRA
    let gIPadBGRA: [BenchCase] = [
        BenchCase(name: "iPad120_HEVC_BGRA_65M_paced", width: 2752, height: 2064, targetFPS: 120, codec: .hevc, pixFmt: .bgra, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: false, durationSec: dur),
        BenchCase(name: "iPad120_HEVC_BGRA_MetalStamp", width: 2752, height: 2064, targetFPS: 120, codec: .hevc, pixFmt: .bgra, realTime: true, allowLowLatencyRC: false, prioritizeSpeed: true, maxFrameDelay: -1, maxInFlight: 6, bitrateMbps: 65, burstFactor: 1.8, paced: true, useMetalUpdate: true, durationSec: dur),
    ]
    groups.append(("2752x2064_BGRA", 2752, 2064, .bgra, true, true, gIPadBGRA))

    return groups
}

print("=== QingKong 1.2.0 VideoToolbox 4K120 Zero-CPU-Fill Microbenchmark ===")
let metalDev = MTLCreateSystemDefaultDevice()
print("GPU: \(metalDev?.name ?? "Unknown"), CPU Cores: \(ProcessInfo.processInfo.processorCount)")
print("-----------------------------------------------------------------------------------------------------------------------------------------------------------")

for (label, w, h, fmt, needMetal, realisticDesktop, cases) in buildMatrix() {
    print("\n--- Ring Init: \(label) (\(w)x\(h) \(fmt.rawValue), Metal=\(needMetal), RealisticDesktop=\(realisticDesktop)) ---")
    guard let ring = PreFilledSurfaceRing(width: w, height: h, pixFmt: fmt, ringCount: 8, enableMetal: needMetal, realisticDesktop: realisticDesktop) else {
        print("ERROR: Failed to create CVPixelBufferPool for \(label)")
        continue
    }
    for c in cases {
        let r = runOneCase(c, ring: ring)
        if r.createStatus != noErr {
            print("\(c.name) | CREATE_FAILED status=\(r.createStatus)")
        } else {
            printResultRow(r)
        }
    }
}
print("\n=== Benchmark Complete ===")
