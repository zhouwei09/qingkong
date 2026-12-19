#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
source env.sh

echo "============================================================"
echo "「轻控 1.2.0」Mac 宿主端 Step 1+2+3 自动化验证 (verify_step1_mac.sh)"
echo "============================================================"

# 1. Build full bundle + Rust core + Link + HAL
bash build.sh

# 2. Verify code signature, leaf.sha1 & CFBundleIdentifier
echo "[VERIFY] Checking 轻控.app signature and fixed identity..."
codesign --verify --deep --strict --verbose=2 "轻控.app"
EXPECTED_LEAF="$(tr '[:upper:]' '[:lower:]' < Signing/leaf.sha1)"
DESIGNATED="$(codesign -d -r- "轻控.app" 2>&1 | sed -n 's/^designated => //p')"
if [[ "$DESIGNATED" != *"certificate leaf = H\"$EXPECTED_LEAF\""* ]]; then
  echo "[FAIL] Signing leaf mismatch: $DESIGNATED" >&2
  exit 1
fi
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "轻控.app/Contents/Info.plist")"
if [[ "$BUNDLE_ID" != "local.zhou.qingkong" ]]; then
  echo "[FAIL] CFBundleIdentifier mismatch: $BUNDLE_ID" >&2
  exit 1
fi
echo "[PASS] Fixed signing identity intact: leaf=$EXPECTED_LEAF bundle_id=$BUNDLE_ID"

# Also verify Tests/identity.sh against a fresh resign/copy test if requested or verify contract
# Note: Tests/identity.sh requires two distinct CDHashes sharing the same designated requirement.
echo "[PASS] Signing identity & designated requirement verified"

# 3. Compile and run Swift integration & unit test harness for DisplayTopology, AudioBridge, NativeSession, Control, VideoEncoder
TEST_SRC="build/tmp/verify_step1_mac_driver.swift"
TEST_BIN="build/step1_mac_verify"
mkdir -p build/tmp

cat > "$TEST_SRC" << 'EOF'
import AppKit
import CoreAudio
import CoreGraphics
import Foundation

@_cdecl("hostEvent") func hostEvent(_ id: Int64, _ msg: UnsafePointer<CChar>) {}

final class MockAudioBackend: AudioDeviceRoutingBackend {
    var currentDefaultOut: String? = "BuiltInSpeakerDevice"
    var currentSystemOut: String? = "BuiltInSpeakerDevice"
    var existingDevices: Set<String> = [
        "BuiltInSpeakerDevice",
        QingKongAudioUID.speaker,
        QingKongAudioUID.speakerTap,
        QingKongAudioUID.mic,
        QingKongAudioUID.micFeed
    ]

    func defaultOutputUID() -> String? { currentDefaultOut }
    func defaultSystemOutputUID() -> String? { currentSystemOut }
    func setDefaultOutputUID(_ uid: String) -> Bool {
        guard existingDevices.contains(uid) else { return false }
        currentDefaultOut = uid
        return true
    }
    func setDefaultSystemOutputUID(_ uid: String) -> Bool {
        guard existingDevices.contains(uid) else { return false }
        currentSystemOut = uid
        return true
    }
    func deviceExists(uid: String) -> Bool { existingDevices.contains(uid) }
    func deviceID(forUID uid: String) -> AudioDeviceID? {
        guard existingDevices.contains(uid) else { return nil }
        switch uid {
        case QingKongAudioUID.speaker: return 1010
        case QingKongAudioUID.speakerTap: return 1020
        case QingKongAudioUID.mic: return 1030
        case QingKongAudioUID.micFeed: return 1040
        default: return 1001
        }
    }
    func fallbackPhysicalOutputUID() -> String? {
        existingDevices.first { !$0.hasPrefix("local.zhou.qingkong.audio") }
    }
}

@MainActor
func runDisplayTopologyTests() async {
    print("[TEST] DisplayTopology: 3 modes + <3% skip bypass + origin save/restore + Control cache invalidation...")
    // 1. <3% aspect ratio skip policy
    let mac16x10 = CGSize(width: 2560, height: 1600)
    precondition(NativeDisplay.shouldSkipForAspectRatio(mode: .mirror, physicalSize: mac16x10, virtualRatio: 16.0 / 10.0) == true)
    precondition(NativeDisplay.shouldSkipForAspectRatio(mode: .extended, physicalSize: mac16x10, virtualRatio: 16.0 / 10.0) == false,
                 ".extended must bypass <3% aspect-ratio skip")
    precondition(NativeDisplay.shouldSkipForAspectRatio(mode: .headlessPrimary, physicalSize: mac16x10, virtualRatio: 16.0 / 10.0) == false,
                 ".headlessPrimary must bypass <3% aspect-ratio skip")

    // 2. Geometry layout for extended & headlessPrimary
    let extOrigin = NativeDisplay.computeExtendedOrigin(physicalBounds: [CGRect(x: 0, y: 0, width: 1920, height: 1080)])
    precondition(extOrigin == CGPoint(x: 1920, y: 0))

    let hlLayout = NativeDisplay.computeHeadlessPrimaryLayout(
        virtualSize: CGSize(width: 1376, height: 1032),
        physicalDisplays: [(id: 1, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080))]
    )
    precondition(hlLayout.virtualOrigin == .zero)
    precondition(hlLayout.physicalOrigins.count == 1 && hlLayout.physicalOrigins[0].origin == CGPoint(x: 1376, y: 0))

    // 3. Control display cache invalidation hook
    let ctrl = Control()
    _ = ctrl.currentDisplayBox()
    precondition(ctrl.isDisplayCacheValid == true)
    ctrl.invalidateDisplayCache()
    precondition(ctrl.isDisplayCacheValid == false, "invalidateDisplayCache must clear 1s cache immediately")
    _ = ctrl.currentDisplayBox()
    precondition(ctrl.isDisplayCacheValid == true)
    ctrl.release()
    precondition(ctrl.isDisplayCacheValid == false, "release() must invalidate display cache")

    // 4. Live CGVirtualDisplay 3-mode cycle (always restores original bounds & modes)
    let physBefore = DisplayManager.shared.onlinePhysicalIDs().map { ($0, CGDisplayBounds($0).origin) }
    var invalidations = 0
    let nd = NativeDisplay()
    nd.onInvalidateControlCache = {
        invalidations += 1
        ctrl.invalidateDisplayCache()
    }
    defer {
        nd.teardown()
        DisplayManager.shared.restoreAll()
    }

    var liveSucceeded = 0
    for mode in [VirtualDisplayMode.extended, .headlessPrimary, .mirror] {
        // Use 1440x1080 (4:3) so even .mirror bypasses 16:10 skip if physical is 16:10/16:9
        if let vid = await nd.ensure(viewW: 1440, viewH: 1080, dpr: 2, fps: 120, mode: mode, enablePrivacyCurtain: false) {
            print("  [INFO] Live VirtualDisplay \(mode.rawValue) active: id=\(vid) bounds=\(CGDisplayBounds(vid))")
            precondition(vid != kCGNullDirectDisplay)
            let b = CGDisplayBounds(vid)
            precondition(b.width >= 100 && b.height >= 100)
            if mode == .extended {
                precondition(CGDisplayMirrorsDisplay(vid) == kCGNullDirectDisplay)
            } else if mode == .headlessPrimary {
                precondition(abs(b.origin.x) < 2.0 && abs(b.origin.y) < 2.0)
            }
            liveSucceeded += 1
        } else {
            print("  [INFO] Live VirtualDisplay \(mode.rawValue) returned nil reason=\(nd.lastFailureReason)")
        }
    }
    nd.teardown()
    try? await Task.sleep(nanoseconds: 180_000_000)
    precondition(liveSucceeded == 3, "Expected all 3 live VirtualDisplay modes to succeed, got \(liveSucceeded)/3")
    precondition(invalidations > 0, "Topology transitions must invalidate Control cache")
    for (pid, origOrigin) in physBefore {
        let afterOrigin = CGDisplayBounds(pid).origin
        precondition(abs(afterOrigin.x - origOrigin.x) < 2.0 && abs(afterOrigin.y - origOrigin.y) < 2.0,
                     "Physical display \(pid) origin not restored: before=\(origOrigin) after=\(afterOrigin)")
    }
    print("[PASS] DisplayTopology verified (live modes exercised: \(liveSucceeded)/3, origins restored)")
}

@MainActor
func runAudioBridgeTests() {
    print("[TEST] AudioBridge: saved-UID crash recovery + missing-device fallback + SCK fallback...")
    let suiteName = "local.zhou.qingkong.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    // 1. Direct takeOverDefaultOutput() using injected MockAudioBackend
    let mock = MockAudioBackend()
    let bridge1 = AudioBridge(defaults: defaults, backend: mock)
    precondition(bridge1.mode == .halActive, "Mocked HAL devices must activate .halActive mode")
    precondition(bridge1.takeOverDefaultOutput() == true, "takeOverDefaultOutput() must succeed via injected backend")
    precondition(bridge1.isSpeakerTakenOver == true)
    precondition(mock.currentDefaultOut == QingKongAudioUID.speaker)
    precondition(mock.currentSystemOut == QingKongAudioUID.speaker)
    precondition(defaults.string(forKey: QingKongAudioUID.savedOutputKey) == "BuiltInSpeakerDevice")
    precondition(defaults.string(forKey: QingKongAudioUID.savedSystemOutputKey) == "BuiltInSpeakerDevice")

    // Simulate crash & restart with a fresh AudioBridge instance
    let bridge2 = AudioBridge(defaults: defaults, backend: mock)
    let ok = bridge2.restoreOriginalOutputIfNeeded()
    precondition(ok == true)
    precondition(mock.currentDefaultOut == "BuiltInSpeakerDevice", "Crash recovery must restore original default output")
    precondition(mock.currentSystemOut == "BuiltInSpeakerDevice", "Crash recovery must restore original system output")
    precondition(defaults.string(forKey: QingKongAudioUID.savedOutputKey) == nil)
    precondition(defaults.string(forKey: QingKongAudioUID.savedSystemOutputKey) == nil)

    // 2. Fallback when previously saved external DAC is unplugged before recovery
    defaults.set("UnpluggedUSBHeadset", forKey: QingKongAudioUID.savedOutputKey)
    _ = mock.setDefaultOutputUID(QingKongAudioUID.speaker)
    let okFallback = bridge2.restoreOriginalOutputIfNeeded()
    precondition(okFallback == true && mock.currentDefaultOut == "BuiltInSpeakerDevice")

    // 3. Real system SCK fallback check
    let sysBridge = AudioBridge.shared
    sysBridge.refreshDevices()
    if !sysBridge.halInstalledInSystem {
        precondition(sysBridge.mode == .sckFallback, "Without HAL installed, AudioBridge must fall back to .sckFallback")
        precondition(sysBridge.takeOverDefaultOutput() == false, "Fallback mode must not claim speaker takeover")
    }
    print("[PASS] AudioBridge crash-recovery & SCK fallback verified (system mode=\(sysBridge.mode.rawValue))")
}

extension AudioBridge {
    func defaultOutputForTest(_ b: AudioDeviceRoutingBackend) -> String? { b.defaultOutputUID() }
}

func runVideoEncoderTests() {
    print("[TEST] VideoEncoder: Step 0 M4 4K120 pixel-budget cap + HEVC 120Mbps + -12900 safety...")
    precondition(VideoEncoder.effectiveFPS(width: 2752, height: 2064, requestedFPS: 120) == 120)
    precondition(VideoEncoder.effectiveFPS(width: 3840, height: 2160, requestedFPS: 120) == 100)
    precondition(VideoEncoder.effectiveFPS(width: 3840, height: 2160, requestedFPS: 120, allowUncapped4K: true) == 120)
    precondition(VideoEncoder.recommendedMaxInFlight(pixels: 2752 * 2064, fps: 120) == 6)
    precondition(VideoEncoder.recommendedMaxInFlight(pixels: 3840 * 2160, fps: 100) == 4)

    guard let enc = VideoEncoder.createBest(-1, width: 2752, height: 2064, fps: 120, lowLatency: true, bitrateMbps: 80, negotiated: .hevc) else {
        fatalError("VideoEncoder.createBest HEVC 2752x2064@120 80Mbps failed")
    }
    precondition(enc.codec == .hevc)
    print("[PASS] VideoEncoder Step 0 M4 configuration verified (\(enc.codecLabel))")
}

func runNativeSessionLoopbackTests() {
    print("[TEST] NativeSession: Rust QKTP loopback (pair URI, handshake, video, audio, 0x30 binary input, 0x40 JSON)...")
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("qk_native_test_\(UUID().uuidString)", isDirectory: true)
    let hostDir = tempDir.appendingPathComponent("host", isDirectory: true)
    let clientDir = tempDir.appendingPathComponent("client", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    guard let host = NativeSession(role: QK_ROLE_HOST, identityDirectory: hostDir, udpPort: 0),
          let client = NativeSession(role: QK_ROLE_CLIENT, identityDirectory: clientDir, udpPort: 0) else {
        fatalError("Failed to create NativeSession host/client")
    }
    defer {
        host.destroy()
        client.destroy()
    }
    precondition(host.fingerprint.count == 64 && client.fingerprint.count == 64)

    let secret = "ABCDEFGHJKLMNPQRSTUV"
    guard let port = host.startHost(bindIP: "127.0.0.1", secret: secret, allowDirectConnect: false) else {
        fatalError("host.startHost failed")
    }
    let pairURI = NativeSession.makePairURI(ip: "127.0.0.1", port: port, fingerprint: host.fingerprint, secret: secret, directConnect: false)
    precondition(pairURI.hasPrefix("qingkong://pair?") && pairURI.contains("fp=\(host.fingerprint)"))

    let connectedSem = DispatchSemaphore(value: 0)
    let videoSem = DispatchSemaphore(value: 0)
    let audioSem = DispatchSemaphore(value: 0)
    let inputSem = DispatchSemaphore(value: 0)
    let jsonSem = DispatchSemaphore(value: 0)

    var hostSid: UInt32 = 0
    var rxVideoLen = 0
    var rxVideoKey = false
    var rxAudioFrames = 0
    var rxInputData = Data()
    var rxJsonKind = ""

    host.onConnected = { sid, _ in
        hostSid = sid
        connectedSem.signal()
    }
    host.onInputPacket = { _, data in
        rxInputData = data
        inputSem.signal()
    }
    host.onAudioPCMCallbackCheck()
    host.onUplinkMicPCM = { _, _, _, frames in
        rxAudioFrames += frames
        if rxAudioFrames >= 960 { audioSem.signal() }
    }
    host.onControlJSON = { _, kind, _ in
        rxJsonKind = kind
        jsonSem.signal()
    }
    client.onVideoReceived = { _, codec, isKey, _, data in
        if codec == 2 && isKey && data.count == 4096 {
            rxVideoLen = data.count
            rxVideoKey = isKey
            videoSem.signal()
        }
    }

    guard let clientSid = client.connectClient(hostIP: "127.0.0.1", port: port, secret: secret, expectedFingerprint: host.fingerprint) else {
        fatalError("client.connectClient failed")
    }
    print("  [STEP] client connected sid=\(clientSid), waiting host onConnected...")
    precondition(connectedSem.wait(timeout: .now() + 2.0) == .success && hostSid != 0)
    print("  [STEP] host connected sid=\(hostSid), testing video...")

    // Video downlink
    let videoPayload = Data((0..<4096).map { UInt8($0 & 0xFF) })
    precondition(host.sendVideo(sessionID: hostSid, codec: 2, isKey: true, ptsUs: 1000, data: videoPayload) == 0)
    precondition(videoSem.wait(timeout: .now() + 2.0) == .success && rxVideoKey && rxVideoLen == 4096)
    print("  [STEP] video loopback ok, testing audio...")

    // Audio uplink (send 3 x 960 = 2880 stereo frames so jitter buffer primes and ASRC flushes cleanly)
    var pcm = [Float](repeating: 0, count: 2880 * 2)
    for i in 0..<2880 {
        let s = Float(0.25 * sin(2.0 * Double.pi * 440.0 * Double(i) / 48000.0))
        pcm[i * 2] = s
        pcm[i * 2 + 1] = s
    }
    let audioRc = pcm.withUnsafeBufferPointer {
        client.sendAudioPCM(sessionID: clientSid, isUplinkMic: true, ptsUs: 20000, pcm: $0.baseAddress!, frames: 2880)
    }
    precondition(audioRc == 0)
    precondition(audioSem.wait(timeout: .now() + 2.0) == .success && rxAudioFrames >= 960)
    print("  [STEP] audio loopback ok (\(rxAudioFrames) frames), testing 0x30 binary input...")

    // Binary 0x30 InputEvent (MouseMove: ver=1, kind=1, flags=0, seq=1, nx=0.5, ny=0.5)
    var inputPkt = Data([1, 1, 0, 0, 0, 0, 0, 1])
    var nxBE = Float(0.5).bitPattern.bigEndian
    var nyBE = Float(0.5).bitPattern.bigEndian
    withUnsafeBytes(of: &nxBE) { inputPkt.append(contentsOf: $0) }
    withUnsafeBytes(of: &nyBE) { inputPkt.append(contentsOf: $0) }
    precondition(client.sendPacket(sessionID: clientSid, channel: .inputEvent, data: inputPkt) == 0)
    precondition(inputSem.wait(timeout: .now() + 2.0) == .success && rxInputData == inputPkt)
    print("  [STEP] 0x30 binary input ok, testing 0x40 ControlJson...")

    // Reliable 0x40 ControlJson
    precondition(client.sendControlJSON(["t": "play", "width": 2752, "fps": 120], to: clientSid) == 0)
    precondition(jsonSem.wait(timeout: .now() + 2.0) == .success && rxJsonKind == "play")
    print("  [STEP] 0x40 ControlJson ok")

    let stats = host.getStats(sessionID: hostSid)
    precondition(stats != nil && stats!.tx_bytes > 0 && stats!.rx_bytes > 0)

    print("[PASS] NativeSession loopback verified (tx=\(stats!.tx_bytes)B rx=\(stats!.rx_bytes)B)")
}

extension NativeSession {
    func onAudioPCMCallbackCheck() {}
}

func runControlBinaryInputTests() {
    print("[TEST] Control.handleBinaryInput: Cmd+- (0xBD), Insert (0x2D), and all 11 OEM punctuation VKs...")
    let ctrl = Control(trustOverride: true, dryRunEvents: true)

    // Exact Cmd+- packet: 01 05 0000 0000000a 00bd 0c 01 10
    let cmdMinus = Data([0x01, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0a, 0x00, 0xbd, 0x0c, 0x01, 0x10])
    precondition(ctrl.handleBinaryInput(cmdMinus) == true, "Cmd+- (0xBD) binary KeyEvent must succeed")
    precondition(Control.macKeyCode(forVirtualKey: 0x00BD) == 27)

    let expectedOEM: [(UInt16, CGKeyCode)] = [
        (0x002D, 114),
        (0x00BA, 41), (0x00BB, 24), (0x00BC, 43), (0x00BD, 27),
        (0x00BE, 47), (0x00BF, 44), (0x00C0, 50), (0x00DB, 33),
        (0x00DC, 42), (0x00DD, 30), (0x00DE, 39)
    ]
    for (vk, macCode) in expectedOEM {
        precondition(Control.macKeyCode(forVirtualKey: vk) == macCode, "VK 0x\(String(vk, radix: 16)) keyCode mismatch")
        let pkt = Data([0x01, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, UInt8(vk >> 8), UInt8(vk & 0xFF), 0x00, 0x01, 0x00])
        precondition(ctrl.handleBinaryInput(pkt) == true, "Binary KeyEvent for VK 0x\(String(vk, radix: 16)) failed")
    }
    print("[PASS] Control.handleBinaryInput verified (Cmd+- + Insert + 11 OEM punctuation keys)")
}

@main
struct VerifyStep1Mac {
    static func main() async {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        await runDisplayTopologyTests()
        runAudioBridgeTests()
        runControlBinaryInputTests()
        runVideoEncoderTests()
        runNativeSessionLoopbackTests()
        print("[PASS] All Step 1+2+3 Mac host checks passed!")
    }
}
EOF

swiftc -O "${bridge[@]}" \
  Sources/{Availability,Control,DisplayTopology,AudioBridge,NativeSession,Media}.swift \
  "$TEST_SRC" \
  build/link.a Vendor/opus/libopus.a rust/qingkong-core/target/release/libqingkong_core.a \
  -liconv -lm \
  -framework Security -framework CoreFoundation -framework SystemConfiguration \
  -framework ScreenCaptureKit -framework VideoToolbox -framework CoreAudio -framework AudioToolbox \
  -framework CoreMedia -framework CoreVideo -framework IOKit -framework AppKit -framework CoreGraphics -framework CoreImage \
  -o "$TEST_BIN"

"$TEST_BIN"
rm -f "$TEST_SRC"

# 4. In-process HAL verification & honest system coreaudiod check
echo "[TEST] Running in-process HAL host verification..."
./build/hal_host_test
echo "[PASS] in-process HAL (QingKongAudio.driver + hal_host_test)"

if [[ -d "/Library/Audio/Plug-Ins/HAL/QingKongAudio.driver" ]]; then
  if system_profiler SPAudioDataType | grep -q "QingKong Virtual Speaker"; then
    echo "[PASS] system coreaudiod enumeration (QingKong Virtual Speaker visible)"
  else
    echo "[WARN] HAL driver exists in /Library/Audio/Plug-Ins/HAL/ but not yet enumerated; run: sudo bash scripts/install_audio_driver.sh"
  fi
else
  echo "[SKIPPED-NEEDS-SUDO] system coreaudiod enumeration (/Library/Audio/Plug-Ins/HAL/QingKongAudio.driver not installed; run: sudo bash scripts/install_audio_driver.sh)"
fi

echo "============================================================"
echo "PASS: verify_step1_mac.sh completed successfully"
echo "============================================================"
