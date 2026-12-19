import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

// MARK: - NAL Unit Parser (Annex-B & AVCC/HVCC)

public enum NalStreamFormat: Equatable, Sendable {
    case annexB
    case lengthPrefixed4
}

public struct ParsedVideoAccessUnit: Sendable {
    public let format: NalStreamFormat
    public let vps: Data?
    public let sps: Data?
    public let pps: Data?
    public let sliceNals: [Data]

    public var hasH264ParameterSets: Bool { sps != nil && pps != nil }
    public var hasHevcParameterSets: Bool { vps != nil && sps != nil && pps != nil }
}

public enum NalUnitParser {
    /// Detects whether a video access unit begins with an Annex-B start code (`00 00 01` or `00 00 00 01`)
    /// or uses 4-byte big-endian AVCC/HVCC length prefixes.
    public static func detectFormat(_ data: Data) -> NalStreamFormat {
        guard data.count >= 4 else { return .lengthPrefixed4 }
        return data.withUnsafeBytes { raw in
            if raw[0] == 0 && raw[1] == 0 && raw[2] == 1 {
                return .annexB
            }
            if raw[0] == 0 && raw[1] == 0 && raw[2] == 0 && raw[3] == 1 {
                return .annexB
            }
            // Check if valid 4-byte length prefix fits inside buffer
            let len = (Int(raw[0]) << 24) | (Int(raw[1]) << 16) | (Int(raw[2]) << 8) | Int(raw[3])
            if len > 0 && 4 + len <= raw.count {
                return .lengthPrefixed4
            }
            return .annexB
        }
    }

    /// Splits either Annex-B or 4-byte length-prefixed stream into raw NAL units (without start codes or length headers).
    public static func extractNals(from data: Data) -> (format: NalStreamFormat, nals: [Data]) {
        guard !data.isEmpty else { return (.annexB, []) }
        let fmt = detectFormat(data)
        switch fmt {
        case .annexB:
            return (.annexB, extractAnnexBNals(from: data))
        case .lengthPrefixed4:
            let avcc = extractLengthPrefixedNals(from: data)
            if !avcc.isEmpty {
                return (.lengthPrefixed4, avcc)
            }
            return (.annexB, extractAnnexBNals(from: data))
        }
    }

    public static func parseAccessUnit(_ data: Data, isHevc: Bool) -> ParsedVideoAccessUnit {
        let (fmt, nals) = extractNals(from: data)
        var vps: Data?
        var sps: Data?
        var pps: Data?
        var slices: [Data] = []
        slices.reserveCapacity(nals.count)

        for nal in nals where !nal.isEmpty {
            if isHevc {
                let nalType = (nal[nal.startIndex] >> 1) & 0x3F
                switch nalType {
                case 32: vps = nal
                case 33: sps = nal
                case 34: pps = nal
                case 35: continue // AUD
                default: slices.append(nal)
                }
            } else {
                let nalType = nal[nal.startIndex] & 0x1F
                switch nalType {
                case 7: sps = nal
                case 8: pps = nal
                case 9, 12: continue // AUD / filler
                default: slices.append(nal)
                }
            }
        }

        return ParsedVideoAccessUnit(
            format: fmt,
            vps: vps,
            sps: sps,
            pps: pps,
            sliceNals: slices
        )
    }

    public static func buildLengthPrefixedPayload(from nals: [Data]) -> Data {
        var total = 0
        for n in nals { total += 4 + n.count }
        var out = Data(capacity: total)
        for nal in nals where !nal.isEmpty {
            var beLen = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &beLen) { out.append(contentsOf: $0) }
            out.append(nal)
        }
        return out
    }

    private static func extractAnnexBNals(from data: Data) -> [Data] {
        var result: [Data] = []
        data.withUnsafeBytes { raw in
            let count = raw.count
            var i = 0
            var nalStart = -1

            while i < count {
                var scLen = 0
                if i + 3 <= count && raw[i] == 0 && raw[i + 1] == 0 && raw[i + 2] == 1 {
                    scLen = 3
                } else if i + 4 <= count && raw[i] == 0 && raw[i + 1] == 0 && raw[i + 2] == 0 && raw[i + 3] == 1 {
                    scLen = 4
                }

                if scLen > 0 {
                    if nalStart >= 0 && i > nalStart {
                        result.append(data.subdata(in: nalStart..<i))
                    }
                    i += scLen
                    nalStart = i
                } else {
                    i += 1
                }
            }

            if nalStart >= 0 && nalStart < count {
                result.append(data.subdata(in: nalStart..<count))
            }
        }
        return result
    }

    private static func extractLengthPrefixedNals(from data: Data) -> [Data] {
        var result: [Data] = []
        data.withUnsafeBytes { raw in
            let count = raw.count
            var offset = 0
            while offset + 4 <= count {
                let len = (Int(raw[offset]) << 24)
                    | (Int(raw[offset + 1]) << 16)
                    | (Int(raw[offset + 2]) << 8)
                    | Int(raw[offset + 3])
                offset += 4
                guard len > 0, offset + len <= count else {
                    result.removeAll()
                    return
                }
                result.append(data.subdata(in: offset..<(offset + len)))
                offset += len
            }
            if offset != count {
                result.removeAll()
            }
        }
        return result
    }
}

// MARK: - Hardware VideoToolbox Decoder (420v Zero-Copy Metal Compatible)

public final class VideoToolboxDecoder: @unchecked Sendable {
    public typealias DecodedFrameHandler = @Sendable (CVPixelBuffer, UInt64, Double) -> Void
    public typealias DecodeErrorHandler = @Sendable (OSStatus, String) -> Void

    private let queue = DispatchQueue(label: "local.zhou.qingkong.vtdecode", qos: .userInteractive)
    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var activeCodec: UInt8 = 0
    private var cachedVps: Data?
    private var cachedSps: Data?
    private var cachedPps: Data?

    public var onDecodedFrame: DecodedFrameHandler?
    public var onError: DecodeErrorHandler?

    public private(set) var decodedFrameCount: UInt64 = 0
    public private(set) var lastDecodeLatencyMs: Double = 0

    public init() {}

    deinit {
        invalidateSync()
    }

    public var hasActiveSession: Bool {
        queue.sync { session != nil }
    }

    public var currentDimensions: CMVideoDimensions? {
        queue.sync {
            guard let desc = formatDescription else { return nil }
            return CMVideoFormatDescriptionGetDimensions(desc)
        }
    }

    /// Configures a VTDecompressionSession directly from H.264 SPS/PPS parameter sets.
    @discardableResult
    public func configureH264(sps: Data, pps: Data) -> OSStatus {
        queue.sync {
            configureH264Locked(sps: sps, pps: pps)
        }
    }

    /// Configures a VTDecompressionSession directly from HEVC VPS/SPS/PPS parameter sets.
    @discardableResult
    public func configureHevc(vps: Data, sps: Data, pps: Data) -> OSStatus {
        queue.sync {
            configureHevcLocked(vps: vps, sps: sps, pps: pps)
        }
    }

    /// Decodes an incoming QKTP access unit (Annex-B or 4-byte AVCC/HVCC).
    public func decode(codec: UInt8, isKey: Bool, ptsUs: UInt64, data: Data) {
        queue.async { [weak self] in
            self?.decodeLocked(codec: codec, isKey: isKey, ptsUs: ptsUs, data: data)
        }
    }

    public func invalidate() {
        queue.async { [weak self] in
            self?.teardownLocked()
        }
    }

    public func invalidateSync() {
        queue.sync {
            teardownLocked()
        }
    }

    // MARK: - Internal Serialized Decode Logic

    private func decodeLocked(codec: UInt8, isKey: Bool, ptsUs: UInt64, data: Data) {
        let isHevc = (codec == 2)
        if activeCodec != 0 && activeCodec != codec {
            teardownLocked()
        }
        activeCodec = codec

        let au = NalUnitParser.parseAccessUnit(data, isHevc: isHevc)
        if let vps = au.vps { cachedVps = vps }
        if let sps = au.sps { cachedSps = sps }
        if let pps = au.pps { cachedPps = pps }

        if isHevc {
            if let vps = cachedVps, let sps = cachedSps, let pps = cachedPps,
               au.vps != nil || au.sps != nil || au.pps != nil || session == nil {
                let st = configureHevcLocked(vps: vps, sps: sps, pps: pps)
                if st != noErr {
                    onError?(st, "HEVC VTDecompressionSession init failed (\(st))")
                    return
                }
            }
        } else {
            if let sps = cachedSps, let pps = cachedPps,
               au.sps != nil || au.pps != nil || session == nil {
                let st = configureH264Locked(sps: sps, pps: pps)
                if st != noErr {
                    onError?(st, "H264 VTDecompressionSession init failed (\(st))")
                    return
                }
            }
        }

        guard let session, let fmt = formatDescription, !au.sliceNals.isEmpty else {
            return
        }

        let avccPayload = NalUnitParser.buildLengthPrefixedPayload(from: au.sliceNals)
        guard !avccPayload.isEmpty else { return }

        var blockBuffer: CMBlockBuffer?
        let blockLen = avccPayload.count
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: blockLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: blockLen,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else {
            onError?(status, "CMBlockBufferCreateWithMemoryBlock failed (\(status))")
            return
        }

        status = avccPayload.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return OSStatus(-1) }
            return CMBlockBufferReplaceDataBytes(
                with: ptr,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: blockLen
            )
        }
        guard status == kCMBlockBufferNoErr else {
            onError?(status, "CMBlockBufferReplaceDataBytes failed (\(status))")
            return
        }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = blockLen
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 120),
            presentationTimeStamp: CMTime(value: Int64(ptsUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: fmt,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            onError?(status, "CMSampleBufferCreateReady failed (\(status))")
            return
        }

        let startNs = DispatchTime.now().uptimeNanoseconds
        let decodeFlags: VTDecodeFrameFlags = [
            ._EnableAsynchronousDecompression,
            ._1xRealTimePlayback
        ]
        var outFlags = VTDecodeInfoFlags()

        let box = DecodeFrameContext(decoder: self, ptsUs: ptsUs, startNs: startNs)
        let refcon = Unmanaged.passRetained(box).toOpaque()

        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: decodeFlags,
            frameRefcon: refcon,
            infoFlagsOut: &outFlags
        )

        if decodeStatus != noErr {
            Unmanaged<DecodeFrameContext>.fromOpaque(refcon).release()
            if isKey || decodeStatus == kVTInvalidSessionErr {
                teardownLocked()
            }
            onError?(decodeStatus, "VTDecompressionSessionDecodeFrame failed (\(decodeStatus))")
        }
    }

    private func configureH264Locked(sps: Data, pps: Data) -> OSStatus {
        var newDesc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return OSStatus(paramErr)
                }
                var ptrs: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                var sizes: [Int] = [sps.count, pps.count]
                return ptrs.withUnsafeMutableBufferPointer { ptrBuf in
                    sizes.withUnsafeMutableBufferPointer { sizeBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBuf.baseAddress!,
                            parameterSetSizes: sizeBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &newDesc
                        )
                    }
                }
            }
        }
        guard status == noErr, let newDesc else {
            return status == noErr ? OSStatus(paramErr) : status
        }
        activeCodec = 1
        cachedSps = sps
        cachedPps = pps
        return recreateSessionIfNeededLocked(newDescription: newDesc)
    }

    private func configureHevcLocked(vps: Data, sps: Data, pps: Data) -> OSStatus {
        var newDesc: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { vpsRaw in
            sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw in
                    guard let vpsBase = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return OSStatus(paramErr)
                    }
                    var ptrs: [UnsafePointer<UInt8>] = [vpsBase, spsBase, ppsBase]
                    var sizes: [Int] = [vps.count, sps.count, pps.count]
                    return ptrs.withUnsafeMutableBufferPointer { ptrBuf in
                        sizes.withUnsafeMutableBufferPointer { sizeBuf in
                            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: 3,
                                parameterSetPointers: ptrBuf.baseAddress!,
                                parameterSetSizes: sizeBuf.baseAddress!,
                                nalUnitHeaderLength: 4,
                                extensions: nil,
                                formatDescriptionOut: &newDesc
                            )
                        }
                    }
                }
            }
        }
        guard status == noErr, let newDesc else {
            return status == noErr ? OSStatus(paramErr) : status
        }
        activeCodec = 2
        cachedVps = vps
        cachedSps = sps
        cachedPps = pps
        return recreateSessionIfNeededLocked(newDescription: newDesc)
    }

    private func recreateSessionIfNeededLocked(newDescription: CMVideoFormatDescription) -> OSStatus {
        if let existingDesc = formatDescription,
           session != nil,
           CMFormatDescriptionEqual(existingDesc, otherFormatDescription: newDescription) {
            return noErr
        }

        if let oldSession = session {
            VTDecompressionSessionWaitForAsynchronousFrames(oldSession)
            VTDecompressionSessionInvalidate(oldSession)
            session = nil
        }
        formatDescription = newDescription

        let decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true
        ]
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]

        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: vtDecompressionOutputCallback,
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )

        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newDescription,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: &callbackRecord,
            decompressionSessionOut: &newSession
        )
        guard status == noErr, let newSession else {
            return status
        }

        _ = VTSessionSetProperty(
            newSession,
            key: kVTDecompressionPropertyKey_RealTime,
            value: kCFBooleanTrue
        )
        session = newSession
        return noErr
    }

    private func teardownLocked() {
        if let oldSession = session {
            VTDecompressionSessionWaitForAsynchronousFrames(oldSession)
            VTDecompressionSessionInvalidate(oldSession)
            session = nil
        }
        formatDescription = nil
        cachedVps = nil
        cachedSps = nil
        cachedPps = nil
    }

    fileprivate func handleDecodedOutput(
        status: OSStatus,
        infoFlags: VTDecodeInfoFlags,
        imageBuffer: CVImageBuffer?,
        ptsUs: UInt64,
        startNs: UInt64
    ) {
        if status != noErr {
            onError?(status, "Async VT decode callback error (\(status))")
            return
        }
        guard !infoFlags.contains(.frameDropped), let imageBuffer else {
            return
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
        decodedFrameCount &+= 1
        lastDecodeLatencyMs = elapsedMs
        onDecodedFrame?(imageBuffer, ptsUs, elapsedMs)
    }
}

private final class DecodeFrameContext {
    weak var decoder: VideoToolboxDecoder?
    let ptsUs: UInt64
    let startNs: UInt64

    init(decoder: VideoToolboxDecoder, ptsUs: UInt64, startNs: UInt64) {
        self.decoder = decoder
        self.ptsUs = ptsUs
        self.startNs = startNs
    }
}

private func vtDecompressionOutputCallback(
    decompressionOutputRefCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTDecodeInfoFlags,
    imageBuffer: CVImageBuffer?,
    presentationTimeStamp: CMTime,
    presentationDuration: CMTime
) {
    guard let sourceFrameRefCon else { return }
    let ctx = Unmanaged<DecodeFrameContext>.fromOpaque(sourceFrameRefCon).takeRetainedValue()
    ctx.decoder?.handleDecodedOutput(
        status: status,
        infoFlags: infoFlags,
        imageBuffer: imageBuffer,
        ptsUs: ctx.ptsUs,
        startNs: ctx.startNs
    )
}
