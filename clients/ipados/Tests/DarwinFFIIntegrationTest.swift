import Foundation
import CQingKongCore

private final class TestBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

private func assertTrue(_ cond: @autoclosure () -> Bool, _ msg: String) {
    if !cond() {
        fputs("FAIL (Darwin FFI): \(msg)\n", stderr)
        exit(1)
    }
}

@main
struct DarwinFFIIntegrationTest {
    static func main() {
        print("Running Darwin Real libqingkong_core.a Live UDP Loopback FFI Test...")

        let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("qk_darwin_ffi_\(UUID().uuidString)", isDirectory: true)
        let hostDir = tmpRoot.appendingPathComponent("host", isDirectory: true)
        let clientDir = tmpRoot.appendingPathComponent("client", isDirectory: true)
        try? FileManager.default.createDirectory(at: hostDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: clientDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let hostSession = CoreSession(role: .host, identityDir: hostDir)
        let clientSession = CoreSession(role: .client, identityDir: clientDir)
        assertTrue(hostSession.isValid && clientSession.isValid, "Failed to create real Rust QkEngine instances")

        let hostFp = hostSession.identityFingerprint()
        let clientFp = clientSession.identityFingerprint()
        assertTrue(hostFp.count == 64 && clientFp.count == 64, "Invalid Ed25519 identity fingerprints")

        let hostReceivedInputSema = DispatchSemaphore(value: 0)
        let hostReceivedControlSema = DispatchSemaphore(value: 0)
        let clientReceivedVideoSema = DispatchSemaphore(value: 0)
        let clientReceivedAudioSema = DispatchSemaphore(value: 0)

        let hostConnectedSid = TestBox<UInt32>(0)
        let hostConnectSema = DispatchSemaphore(value: 0)
        let receivedInputPacket = TestBox<InputPacket?>(nil)
        let receivedControlMode = TestBox<String?>(nil)
        let receivedVideoLen = TestBox<Int>(0)
        let receivedAudioFrames = TestBox<Int>(0)

        hostSession.onEvent = { sid, ev, _, _ in
            if ev == .connected {
                hostConnectedSid.value = sid
                hostConnectSema.signal()
            }
        }
        hostSession.onControlPacket = { _, ch, data in
            if ch == QktpChannel.inputEvent {
                receivedInputPacket.value = InputEventCodec.decode(data)
                hostReceivedInputSema.signal()
            } else if ch == QktpChannel.controlJson {
                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                receivedControlMode.value = obj?["mode"] as? String
                hostReceivedControlSema.signal()
            }
        }

        clientSession.onVideoFrame = { _, codec, isKey, _, data in
            if codec == QkVideoCodec.hevc.rawValue && isKey && !data.isEmpty {
                receivedVideoLen.value = data.count
                clientReceivedVideoSema.signal()
            }
        }
        clientSession.onAudioPcm = { _, isUplink, _, buf in
            if !isUplink && buf.count > 0 {
                receivedAudioFrames.value += buf.count / 2
                clientReceivedAudioSema.signal()
            }
        }

        let secret = "QINGKONG120SECRETKEY"
        guard let port = hostSession.hostStart(bindIP: "127.0.0.1", secret: secret, allowDirectConnect: false) else {
            assertTrue(false, "hostStart failed on 127.0.0.1")
            return
        }

        let uriString = "qingkong://pair?host=127.0.0.1&port=\(port)&secret=\(secret)&fp=\(hostFp)"
        guard let parsedUri = PairingURI.parse(uriString) else {
            assertTrue(false, "PairingURI.parse failed")
            return
        }

        guard let clientSid = clientSession.connect(uri: parsedUri), clientSid > 0 else {
            assertTrue(false, "clientSession.connect failed")
            return
        }
        assertTrue(hostConnectSema.wait(timeout: .now() + 3.0) == .success, "Host did not observe client connected event")

        // 1. Client -> Host QKTP 0x30 InputEvent (Apple Pencil)
        let pencilEvent: InputEventPayload = .touchPoint(
            pointerId: 7,
            phase: .move,
            isStylus: true,
            pressurePerMille: 740,
            x: 0.625,
            y: 0.375,
            tiltX: -12,
            tiltY: 18,
            azimuthDeg: 90,
            altitudeDeg: 70
        )
        assertTrue(clientSession.sendInputEvent(pencilEvent), "sendInputEvent failed")
        assertTrue(hostReceivedInputSema.wait(timeout: .now() + 3.0) == .success, "Host did not receive QKTP 0x30 InputEvent")
        assertTrue(receivedInputPacket.value?.payload == pencilEvent, "Decoded InputEvent on host did not match sent Pencil event")

        // 2. Client -> Host QKTP 0x40 ControlJson (Reliable ARQ)
        assertTrue(clientSession.sendControlJson(["t": "displayMode", "mode": "headlessPrimary"]), "sendControlJson failed")
        assertTrue(hostReceivedControlSema.wait(timeout: .now() + 3.0) == .success, "Host did not receive QKTP 0x40 ControlJson")
        assertTrue(receivedControlMode.value == "headlessPrimary", "ControlJson mode mismatch")

        // 3. Host -> Client QKTP 0x10 Video (4 KiB frame triggering multi-slice + FEC)
        let fakeKeyFrame = Data((0..<4096).map { UInt8($0 & 0xFF) })
        assertTrue(hostSession.sendVideo(sessionId: hostConnectedSid.value, codec: .hevc, isKey: true, ptsUs: 16_666, data: fakeKeyFrame), "sendVideo failed")
        assertTrue(clientReceivedVideoSema.wait(timeout: .now() + 3.0) == .success, "Client did not receive video frame")
        assertTrue(receivedVideoLen.value == 4096, "Reassembled video frame length mismatch: \(receivedVideoLen.value)")

        // 4. Host -> Client QKTP 0x20 Audio PCM (Opus 48kHz stereo encode -> decode across jitter buffer)
        let totalAudioFrames = 5000
        let tone = (0..<(totalAudioFrames * 2)).map { i -> Float in
            sinf(Float(i / 2) * 0.05) * 0.35
        }
        var offsetFrames = 0
        for chunk in [300, 700, 1000, 1500, 1500] {
            let ok = tone.withUnsafeBufferPointer { fullBuf in
                let ptr = fullBuf.baseAddress!.advanced(by: offsetFrames * 2)
                let slice = UnsafeBufferPointer(start: ptr, count: chunk * 2)
                let pts = UInt64(offsetFrames) * 1_000_000 / 48_000
                return hostSession.sendAudioPcm(sessionId: hostConnectedSid.value, isUplinkMic: false, ptsUs: pts, interleavedStereoPcm: slice, frames: chunk)
            }
            assertTrue(ok, "sendAudioPcm failed")
            offsetFrames += chunk
        }
        assertTrue(clientReceivedAudioSema.wait(timeout: .now() + 3.0) == .success, "Client did not receive decoded Opus PCM")
        assertTrue(receivedAudioFrames.value >= 960, "Decoded audio frame count too small: \(receivedAudioFrames.value)")

        // 5. Real stats check
        let stats = clientSession.getStats()
        assertTrue(stats != nil && (stats?.rxBytes ?? 0) > 4096 && (stats?.txBytes ?? 0) > 0, "Real stats check failed")

        clientSession.closeSession()
        hostSession.hostStop()
        clientSession.destroy()
        hostSession.destroy()

        print("DARWIN REAL LIBQINGKONG_CORE.A FFI LOOPBACK TEST PASSED (rxBytes=\(stats?.rxBytes ?? 0), txBytes=\(stats?.txBytes ?? 0))")
    }
}
