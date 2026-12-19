import Foundation
import CoreVideo
import CoreMedia
import VideoToolbox
import UIKit
import CQingKongCore

// Standalone @main test runner (CommandLineTools has no XCTest Swift module).

private final class TestBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
        exit(1)
    }
}

private func checkNear(_ a: Double, _ b: Double, eps: Double = 1e-4, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if abs(a - b) > eps {
        fputs("FAIL [\(file):\(line)]: \(message) (got \(a), expected \(b))\n", stderr)
        exit(1)
    }
}

// MARK: - Test 1: Pairing URI Parsing & Roundtrip

private func testPairingUriParsing() {
    let uri1 = PairingURI.parse("qingkong://pair?host=192.168.1.42&port=8966&secret=ABCD1234EFGH5678IJ90&fp=deadbeef1234&name=StudioMac&direct=1")
    check(uri1 != nil, "should parse qingkong://pair URI")
    check(uri1?.host == "192.168.1.42", "host mismatch")
    check(uri1?.port == 8966, "port mismatch")
    check(uri1?.secret == "ABCD1234EFGH5678IJ90", "secret mismatch")
    check(uri1?.fingerprint == "deadbeef1234", "fp mismatch")
    check(uri1?.hostName == "StudioMac", "name mismatch")
    check(uri1?.allowDirect == true, "direct flag mismatch")

    let roundtrip = uri1.flatMap { PairingURI.parse($0.toURIString()) }
    check(roundtrip == uri1, "PairingURI roundtrip mismatch")

    let uri2 = PairingURI.parse("qk://10.0.0.5:9000?s=MYSECRET&fingerprint=AABBCC")
    check(uri2?.host == "10.0.0.5" && uri2?.port == 9000 && uri2?.secret == "MYSECRET" && uri2?.fingerprint == "aabbcc", "qk:// URI parse failed")

    let uri3 = PairingURI.parse("172.16.0.9:7777")
    check(uri3?.host == "172.16.0.9" && uri3?.port == 7777, "bare host:port parse failed")

    // Mac Host NativeSession.makePairURI format (`ip`, `code`, `fp`, `direct`, `web`)
    let macHostURI = PairingURI.parse("qingkong://pair?ip=192.168.1.88&port=8966&fp=DEADBEEF12345678&direct=0&code=ABCDE12345FGHIJ67890&web=http%3A%2F%2F192.168.1.88%3A8966%2F%23ABCDE12345FGHIJ67890")
    check(macHostURI != nil, "should parse Mac Host makePairURI format")
    check(macHostURI?.host == "192.168.1.88", "Mac Host ip mismatch")
    check(macHostURI?.port == 8966, "Mac Host port mismatch")
    check(macHostURI?.fingerprint == "deadbeef12345678", "Mac Host fp mismatch")
    check(macHostURI?.allowDirect == false, "Mac Host direct mismatch")
    check(macHostURI?.secret == "ABCDE12345FGHIJ67890", "Mac Host code->secret mismatch")
    check(macHostURI?.webFallbackURL == "http://192.168.1.88:8966/#ABCDE12345FGHIJ67890", "Mac Host web fallback URL mismatch")

    // Rust PairingUri format (`ip`, `secret`, `fp`, `direct=1`)
    let rustHostURI = PairingURI.parse("qingkong://pair?ip=10.0.0.12&port=18966&fp=0123456789abcdef&secret=SECRET99&direct=1")
    check(rustHostURI?.host == "10.0.0.12" && rustHostURI?.port == 18966 && rustHostURI?.secret == "SECRET99" && rustHostURI?.allowDirect == true, "Rust PairingUri format mismatch")

    check(PairingURI.parse("") == nil, "empty URI must fail")
    check(PairingURI.parse("http://192.168.1.1:8966") == nil, "unsupported scheme must fail")
    check(PairingURI.parse("qingkong://pair?host=192.168.1.1&port=99999") == nil, "out-of-range port must fail")
    print("[PASS] testPairingUriParsing")
}

// MARK: - Test 2: QKTP 0x30 InputEvent Binary Encoding/Decoding

private func testInputEventRoundtrip() {
    let cases: [(UInt32, InputEventPayload, Int)] = [
        (1, .mouseMove(x: 0.25, y: 0.75), 16),
        (2, .mouseButton(x: 0.5, y: 0.5, button: .right, down: true), 18),
        (3, .mouseWheel(x: 0.1, y: 0.9, dx: -120, dy: 240), 20),
        (4, .mouseRelative(dx: 15, dy: -22), 12),
        (5, .keyEvent(vkey: 0x41, scancode: 0x04, down: true, modifiers: 0x06, extended: true), 13),
        (6, .unicodeChar(utf16: 0x4E2D, down: true), 11),
        (7, .touchPoint(pointerId: 42, phase: .move, isStylus: false, pressurePerMille: 500, x: 0.3, y: 0.6, tiltX: 0, tiltY: 0), 26),
        (8, .touchPoint(pointerId: 99, phase: .down, isStylus: true, pressurePerMille: 875, x: 0.8, y: 0.2, tiltX: -18, tiltY: 24, azimuthDeg: 135, altitudeDeg: 60), 30),
    ]

    for (seq, payload, expectedLen) in cases {
        let encoded = InputEventCodec.encode(payload, seq: seq)
        check(encoded.count == expectedLen, "encoded length \(encoded.count) != expected \(expectedLen) for seq \(seq)")
        check(encoded[0] == InputPacket.wireVersion, "wire version byte must be 1")

        let decoded = InputEventCodec.decode(encoded)
        check(decoded != nil, "failed to decode seq \(seq)")
        check(decoded?.seq == seq, "decoded seq mismatch for \(seq)")
        check(decoded?.payload == payload, "decoded payload mismatch for seq \(seq)")
    }

    // Verify invalid truncated packet returns nil
    check(InputEventCodec.decode(Data([1, 1, 0])) == nil, "truncated packet must fail")
    print("[PASS] testInputEventRoundtrip")
}

// MARK: - Test 3: VideoToolboxDecoder NAL Parser & Real VTDecompressionSession

private func encodeTestFrame(codec: CMVideoCodecType, width: Int32, height: Int32) -> (sps: Data, pps: Data, vps: Data?, avccPacket: Data, annexBPacket: Data)? {
    var session: VTCompressionSession?
    let attrs: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferIOSurfacePropertiesKey: [:]
    ]
    let status = VTCompressionSessionCreate(
        allocator: kCFAllocatorDefault,
        width: width,
        height: height,
        codecType: codec,
        encoderSpecification: nil,
        imageBufferAttributes: attrs as CFDictionary,
        compressedDataAllocator: nil,
        outputCallback: nil,
        refcon: nil,
        compressionSessionOut: &session
    )
    guard status == noErr, let session else { return nil }
    defer { VTCompressionSessionInvalidate(session) }

    _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTCompressionSessionPrepareToEncodeFrames(session)

    var pb: CVPixelBuffer?
    let pbRc = CVPixelBufferCreate(kCFAllocatorDefault, Int(width), Int(height), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb)
    guard pbRc == kCVReturnSuccess, let pb else { return nil }

    let sema = DispatchSemaphore(value: 0)
    var capturedSample: CMSampleBuffer?
    let encRc = VTCompressionSessionEncodeFrame(
        session,
        imageBuffer: pb,
        presentationTimeStamp: CMTime(value: 1, timescale: 60),
        duration: CMTime(value: 1, timescale: 60),
        frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
        infoFlagsOut: nil
    ) { st, _, sb in
        if st == noErr { capturedSample = sb }
        sema.signal()
    }
    guard encRc == noErr else { return nil }
    _ = sema.wait(timeout: .now() + 5.0)
    guard let sample = capturedSample,
          let fmt = CMSampleBufferGetFormatDescription(sample),
          let block = CMSampleBufferGetDataBuffer(sample) else {
        return nil
    }

    let isHevc = (codec == kCMVideoCodecType_HEVC)
    var paramSets: [Data] = []
    let count = isHevc ? 3 : 2
    for i in 0..<count {
        var ptr: UnsafePointer<UInt8>?
        var len = 0
        let psRc = isHevc
            ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        guard psRc == noErr, let ptr, len > 0 else { return nil }
        paramSets.append(Data(bytes: ptr, count: len))
    }

    let totalLen = CMBlockBufferGetDataLength(block)
    var rawBuf = [UInt8](repeating: 0, count: totalLen)
    guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: totalLen, destination: &rawBuf) == kCMBlockBufferNoErr else {
        return nil
    }
    let sliceData = Data(rawBuf)
    let (_, sliceNals) = NalUnitParser.extractNals(from: sliceData)

    var allNals = paramSets
    allNals.append(contentsOf: sliceNals)

    let avccPacket = NalUnitParser.buildLengthPrefixedPayload(from: allNals)
    var annexBPacket = Data()
    for (idx, nal) in allNals.enumerated() {
        if idx % 2 == 0 {
            annexBPacket.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        } else {
            annexBPacket.append(contentsOf: [0x00, 0x00, 0x01])
        }
        annexBPacket.append(nal)
    }

    if isHevc {
        return (sps: paramSets[1], pps: paramSets[2], vps: paramSets[0], avccPacket: avccPacket, annexBPacket: annexBPacket)
    } else {
        return (sps: paramSets[0], pps: paramSets[1], vps: nil, avccPacket: avccPacket, annexBPacket: annexBPacket)
    }
}

private func testVideoToolboxDecoder() {
    // Synthetic Annex-B 3-byte & 4-byte start code parser check
    let fakeVps = Data([0x40, 0x01, 0x0C, 0x01])
    let fakeSps = Data([0x42, 0x01, 0x01, 0x01])
    let fakePps = Data([0x44, 0x01, 0xC1, 0x72])
    let fakeIdr = Data([0x26, 0x01, 0xAF, 0x09])

    var annexB = Data()
    annexB.append(contentsOf: [0, 0, 0, 1]); annexB.append(fakeVps)
    annexB.append(contentsOf: [0, 0, 1]); annexB.append(fakeSps)
    annexB.append(contentsOf: [0, 0, 0, 1]); annexB.append(fakePps)
    annexB.append(contentsOf: [0, 0, 1]); annexB.append(fakeIdr)

    let parsedHevc = NalUnitParser.parseAccessUnit(annexB, isHevc: true)
    check(parsedHevc.format == .annexB, "must detect Annex-B format")
    check(parsedHevc.vps == fakeVps, "HEVC VPS mismatch")
    check(parsedHevc.sps == fakeSps, "HEVC SPS mismatch")
    check(parsedHevc.pps == fakePps, "HEVC PPS mismatch")
    check(parsedHevc.sliceNals == [fakeIdr], "HEVC slice NAL mismatch")

    let avcc = NalUnitParser.buildLengthPrefixedPayload(from: [fakeVps, fakeSps, fakePps, fakeIdr])
    let parsedAvcc = NalUnitParser.parseAccessUnit(avcc, isHevc: true)
    check(parsedAvcc.format == .lengthPrefixed4, "must detect 4-byte AVCC/HVCC format")
    check(parsedAvcc.hasHevcParameterSets, "AVCC HEVC param sets missing")
    check(parsedAvcc.sliceNals == [fakeIdr], "AVCC slice NAL mismatch")

    // Real VideoToolbox HEVC + H.264 encode -> decode verification
    if let hevcFrame = encodeTestFrame(codec: kCMVideoCodecType_HEVC, width: 640, height: 360),
       let vps = hevcFrame.vps {
        let decoder = VideoToolboxDecoder()
        let sema = DispatchSemaphore(value: 0)
        let decodedInfo = TestBox<(Int, Int, OSType)>((0, 0, 0))
        decoder.onDecodedFrame = { pb, _, _ in
            decodedInfo.value = (
                CVPixelBufferGetWidth(pb),
                CVPixelBufferGetHeight(pb),
                CVPixelBufferGetPixelFormatType(pb)
            )
            sema.signal()
        }
        let cfgStatus = decoder.configureHevc(vps: vps, sps: hevcFrame.sps, pps: hevcFrame.pps)
        check(cfgStatus == noErr, "HEVC VTDecompressionSession init failed: \(cfgStatus)")
        check(decoder.hasActiveSession, "HEVC decoder session should be active")

        decoder.decode(codec: 2, isKey: true, ptsUs: 1000, data: hevcFrame.annexBPacket)
        let waitRc = sema.wait(timeout: .now() + 5.0)
        check(waitRc == .success, "HEVC VideoToolbox async decode timed out")
        let (gotWidth, gotHeight, gotPixFmt) = decodedInfo.value
        check(gotWidth == 640 && gotHeight == 360, "HEVC decoded dimensions mismatch: \(gotWidth)x\(gotHeight)")
        check(gotPixFmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, "HEVC output pixel format must be 420v")
        decoder.invalidateSync()
    }

    if let h264Frame = encodeTestFrame(codec: kCMVideoCodecType_H264, width: 640, height: 360) {
        let decoder = VideoToolboxDecoder()
        let sema = DispatchSemaphore(value: 0)
        let gotWidth = TestBox(0)
        decoder.onDecodedFrame = { pb, _, _ in
            gotWidth.value = CVPixelBufferGetWidth(pb)
            sema.signal()
        }
        let cfgStatus = decoder.configureH264(sps: h264Frame.sps, pps: h264Frame.pps)
        check(cfgStatus == noErr, "H264 VTDecompressionSession init failed: \(cfgStatus)")
        decoder.decode(codec: 1, isKey: true, ptsUs: 2000, data: h264Frame.avccPacket)
        check(sema.wait(timeout: .now() + 5.0) == .success, "H264 VideoToolbox async decode timed out")
        check(gotWidth.value == 640, "H264 decoded width mismatch")
        decoder.invalidateSync()
    }

    print("[PASS] testVideoToolboxDecoder")
}

// MARK: - Test 4: AudioRingBuffer Wrap-Around, Underrun Zero-Fill & Overrun

private func testAudioRingBuffer() {
    let ring = AudioRingBuffer(capacityFrames: 16, channels: 2)

    // Push 10 frames (values 1..20)
    let batch1 = (0..<20).map { Float($0 + 1) }
    let pushed1 = ring.pushInterleaved(batch1)
    check(pushed1 == 10, "expected 10 frames pushed")
    check(ring.availableReadFrames == 10, "expected 10 readable frames")

    // Pop 6 frames (values 1..12)
    var out1 = [Float](repeating: -1, count: 12)
    let popped1 = out1.withUnsafeMutableBufferPointer { ring.popInterleaved(into: $0.baseAddress!, frames: 6) }
    check(popped1 == 6, "expected 6 frames popped")
    for i in 0..<12 {
        checkNear(Double(out1[i]), Double(i + 1), "batch1 pop mismatch at \(i)")
    }

    // Push 12 frames -> wraps around index 16! (free = 16 - 4 = 12)
    let batch2 = (0..<24).map { Float(100 + $0) }
    let pushed2 = ring.pushInterleaved(batch2)
    check(pushed2 == 12, "expected 12 frames pushed with wrap-around")
    check(ring.availableReadFrames == 16, "buffer should now be full (16 frames)")

    // Attempt overrun push -> should drop overflow cleanly without corrupting buffer
    let overflow = [Float](repeating: 999.0, count: 8)
    let pushedOverflow = ring.pushInterleaved(overflow)
    check(pushedOverflow == 0, "full buffer should accept 0 frames")
    check(ring.totalOverruns == 1, "overrun counter should increment")

    // Pop 4 remaining from batch1 (13..20) + 12 from batch2 (100..123) = 16 frames
    var out2 = [Float](repeating: -1, count: 32)
    let popped2 = out2.withUnsafeMutableBufferPointer { ring.popInterleaved(into: $0.baseAddress!, frames: 16) }
    check(popped2 == 16, "expected 16 frames popped across wrap-around")
    for i in 0..<8 {
        checkNear(Double(out2[i]), Double(13 + i), "wrapped tail batch1 mismatch at \(i)")
    }
    for i in 0..<24 {
        checkNear(Double(out2[8 + i]), Double(100 + i), "wrapped batch2 mismatch at \(i)")
    }

    // Pop from empty buffer -> zero-fill + underrun increment
    var outEmpty = [Float](repeating: 7.0, count: 8)
    let poppedEmpty = outEmpty.withUnsafeMutableBufferPointer { ring.popInterleaved(into: $0.baseAddress!, frames: 4) }
    check(poppedEmpty == 0, "empty pop count should be 0")
    check(ring.totalUnderruns == 1, "underrun count should be 1")
    for v in outEmpty {
        checkNear(Double(v), 0.0, "underrun remainder must be zero-filled")
    }

    // Test deinterleaved stereo pop
    _ = ring.pushInterleaved([1.0, 2.0, 3.0, 4.0])
    var left = [Float](repeating: -1, count: 4)
    var right = [Float](repeating: -1, count: 4)
    let dePop = left.withUnsafeMutableBufferPointer { lBuf in
        right.withUnsafeMutableBufferPointer { rBuf in
            ring.popDeinterleavedStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frames: 4)
        }
    }
    check(dePop == 2, "expected 2 frames popped deinterleaved")
    checkNear(Double(left[0]), 1.0, "L0")
    checkNear(Double(right[0]), 2.0, "R0")
    checkNear(Double(left[1]), 3.0, "L1")
    checkNear(Double(right[1]), 4.0, "R1")
    checkNear(Double(left[2]), 0.0, "L2 zero pad")
    checkNear(Double(right[3]), 0.0, "R3 zero pad")

    print("[PASS] testAudioRingBuffer")
}

// MARK: - Test 5: TouchPencilInputHandler & ViewportTransform Coordinate Normalization

private func testCoordinateNormalization() {
    // 16:9 video (1920x1080) inside 4:3 view (1200x900)
    // Aspect-fit rect: width=1200, height=675, y=(900-675)/2 = 112.5
    let t = ViewportTransform(
        zoomScale: 1.0,
        panOffset: .zero,
        viewSize: CGSize(width: 1200, height: 900),
        videoSize: CGSize(width: 1920, height: 1080)
    )
    let fit = t.baseAspectFitRect()
    checkNear(Double(fit.minX), 0.0, "fit minX")
    checkNear(Double(fit.minY), 112.5, "fit minY")
    checkNear(Double(fit.width), 1200.0, "fit width")
    checkNear(Double(fit.height), 675.0, "fit height")

    let topLeft = InputNormalizer.normalizePoint(CGPoint(x: 0, y: 112.5), transform: t)
    checkNear(Double(topLeft.x), 0.0, "top-left x")
    checkNear(Double(topLeft.y), 0.0, "top-left y")

    let center = InputNormalizer.normalizePoint(CGPoint(x: 600, y: 450), transform: t)
    checkNear(Double(center.x), 0.5, "center x")
    checkNear(Double(center.y), 0.5, "center y")

    let bottomRight = InputNormalizer.normalizePoint(CGPoint(x: 1200, y: 787.5), transform: t)
    checkNear(Double(bottomRight.x), 1.0, "bottom-right x")
    checkNear(Double(bottomRight.y), 1.0, "bottom-right y")

    // Out-of-bounds letterbox tap clamps cleanly to [0, 1]
    let above = InputNormalizer.normalizePoint(CGPoint(x: 600, y: 10), transform: t)
    checkNear(Double(above.y), 0.0, "clamped y above")

    // Zoom 2x centered -> view point (300, 450) should map to x=0.25
    var zoomed = t
    zoomed.zoomScale = 2.0
    zoomed.clampPan()
    let zLeft = InputNormalizer.normalizePoint(CGPoint(x: 0, y: 450), transform: zoomed)
    checkNear(Double(zLeft.x), 0.25, "zoomed 2x left edge x")

    // Stylus tilt & HID mapping checks
    let tilt = InputNormalizer.stylusTilt(altitudeRadians: .pi / 4.0, azimuthRadians: 0.0)
    check(tilt.tiltX == 45 && tilt.tiltY == 0 && tilt.altitudeDeg == 45, "stylus tilt mismatch")
    let vkA = InputNormalizer.hidKeyToVirtualKey(.keyboardA)
    check(vkA?.vkey == 0x41, "HID A should map to VK_A (0x41)")
    // Regression: Windows SendInput(KEYEVENTF_SCANCODE) expects PS/2 Set-1 scancodes, not USB HID Usage IDs
    check(vkA?.scancode == 0x1E, "HID A must emit PS/2 Set-1 scancode 0x1E (got 0x\(String(vkA?.scancode ?? 0, radix: 16)))")
    let vkZ = InputNormalizer.hidKeyToVirtualKey(.keyboardZ)
    check(vkZ?.vkey == 0x5A && vkZ?.scancode == 0x2C, "HID Z must emit VK_Z (0x5A) and Set-1 scancode 0x2C")
    let vk1 = InputNormalizer.hidKeyToVirtualKey(.keyboard1)
    check(vk1?.vkey == 0x31 && vk1?.scancode == 0x02, "HID 1 must emit VK_1 (0x31) and Set-1 scancode 0x02")
    let vk0 = InputNormalizer.hidKeyToVirtualKey(.keyboard0)
    check(vk0?.vkey == 0x30 && vk0?.scancode == 0x0B, "HID 0 must emit VK_0 (0x30) and Set-1 scancode 0x0B")
    let vkF1 = InputNormalizer.hidKeyToVirtualKey(.keyboardF1)
    check(vkF1?.vkey == 0x70 && vkF1?.scancode == 0x3B, "HID F1 must emit VK_F1 (0x70) and Set-1 scancode 0x3B")
    let vkF11 = InputNormalizer.hidKeyToVirtualKey(.keyboardF11)
    check(vkF11?.vkey == 0x7A && vkF11?.scancode == 0x57, "HID F11 must emit VK_F11 (0x7A) and Set-1 scancode 0x57")
    let vkF12 = InputNormalizer.hidKeyToVirtualKey(.keyboardF12)
    check(vkF12?.vkey == 0x7B && vkF12?.scancode == 0x58, "HID F12 must emit VK_F12 (0x7B) and Set-1 scancode 0x58")

    print("[PASS] testCoordinateNormalization")
}

// MARK: - Test 6: CoreSession FFI Smoke Test & TOFU Pinning

private func testCoreSessionFfiSmoke() {
    let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qk_ipad_smoke_\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let session = CoreSession(role: .client, identityDir: tmpDir)
    check(session.isValid, "CoreSession engine creation failed")

    let fp = session.identityFingerprint()
    check(fp.count == 64, "identity fingerprint should be 64 hex chars, got '\(fp)'")

    let sawTofu = TestBox(false)
    let sawConnected = TestBox(false)
    session.onTofuVerify = { ch in
        sawTofu.value = true
        session.acceptTofuFingerprint(sessionId: ch.sessionId, host: ch.host, fingerprintHex: ch.fingerprintHex)
    }
    session.onEvent = { _, ev, _, _ in
        if ev == .connected { sawConnected.value = true }
    }

    let uri = PairingURI(host: "127.0.0.1", port: 8966, secret: "TESTSECRET1234567890")
    let sid = session.connect(uri: uri)
    check(sid != nil && sid! > 0, "CoreSession connect failed")
    check(sawTofu.value, "expected TOFU verification callback on first connect")
    check(sawConnected.value, "expected connected callback")
    check(session.trustStore.expectedFingerprint(for: "127.0.0.1") != nil, "TOFU fingerprint should be pinned")

    check(session.sendInputEvent(.mouseMove(x: 0.4, y: 0.6)), "sendInputEvent failed")
    check(session.sendControlJson(["t": "displayMode", "mode": "extended"]), "sendControlJson failed")

    let pcm = [Float](repeating: 0.1, count: 960 * 2)
    let sentAudio = pcm.withUnsafeBufferPointer { buf in
        session.sendAudioPcm(ptsUs: 20_000, interleavedStereoPcm: buf, frames: 960)
    }
    check(sentAudio, "sendAudioPcm failed")

    let stats = session.getStats()
    check(stats != nil && (stats?.txBytes ?? 0) > 0, "getStats should reflect txBytes > 0")

    session.closeSession()
    session.destroy()
    check(!session.isValid, "CoreSession should be invalid after destroy")

    print("[PASS] testCoreSessionFfiSmoke")
}

// MARK: - @main Entry

@main
struct iPadClientTestRunner {
    static func main() {
        print("Running QingKong iPadOS Client Unit & Catalyst Tests...")
        testPairingUriParsing()
        testInputEventRoundtrip()
        testVideoToolboxDecoder()
        testAudioRingBuffer()
        testCoordinateNormalization()
        testCoreSessionFfiSmoke()
        print("ALL IPADOS CATALYST TESTS PASSED")
    }
}
