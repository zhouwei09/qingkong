import AppKit
import CoreImage.CIFilterBuiltins
import CoreMedia
import IOKit.pwr_mgt
import OSLog
import SwiftUI
import SystemConfiguration

func localAddress() -> String? {
    var wiredNames = Set<String>(), wifiNames = Set<String>()
    if let list = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] {
        for iface in list {
            guard let bsd = SCNetworkInterfaceGetBSDName(iface) as String?, let kind = SCNetworkInterfaceGetInterfaceType(iface) else { continue }
            if kind == kSCNetworkInterfaceTypeEthernet { wiredNames.insert(bsd) }
            else if kind == kSCNetworkInterfaceTypeIEEE80211 { wifiNames.insert(bsd) }
        }
    }
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let first else { return nil }
    defer { freeifaddrs(first) }
    var best: (rank: Int, num: Int, ip: String)?
    var node: UnsafeMutablePointer<ifaddrs>? = first
    while let n = node {
        node = n.pointee.ifa_next
        let flags = Int32(n.pointee.ifa_flags)
        guard (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING), (flags & IFF_LOOPBACK) == 0 else { continue }
        guard let a = n.pointee.ifa_addr, a.pointee.sa_family == AF_INET else { continue }
        let name = String(cString: n.pointee.ifa_name)
        guard name.hasPrefix("en") else { continue }
        var buf = [CChar](repeating: 0, count: 64)
        guard getnameinfo(a, socklen_t(a.pointee.sa_len), &buf, 64, nil, 0, NI_NUMERICHOST) == 0 else { continue }
        let ip = String(cString: buf), v = ip.split(separator: ".").compactMap { Int($0) }
        guard v.count == 4 && (v[0] == 10 || (v[0] == 192 && v[1] == 168) || (v[0] == 172 && (16...31).contains(v[1]))) else { continue }
        let rank = wiredNames.contains(name) ? 0 : (wifiNames.contains(name) ? 1 : 2)
        let num = Int(name.dropFirst(2)) ?? 99
        if best == nil || (rank, num) < (best!.rank, best!.num) { best = (rank, num, ip) }
    }
    return best?.ip
}

func makeQR(_ url: String) -> NSImage? {
    let qr = CIFilter.qrCodeGenerator()
    qr.message = Data(url.utf8)
    qr.correctionLevel = "M"
    guard let img = qr.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
          let cg = CIContext().createCGImage(img, from: img.extent) else { return nil }
    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
}

final class InputRouter: @unchecked Sendable {
    static let shared = InputRouter()
    private let queue = DispatchQueue(label: "home.input", qos: .userInteractive)
    private let lock = NSLock()
    private let control = Control()
    private var activeID: Int64 = 0

    func activate(_ id: Int64) {
        lock.lock(); activeID = id; lock.unlock()
        resetControl()
    }

    func deactivate(_ id: Int64? = nil) {
        lock.lock()
        if id == nil || activeID == id { activeID = 0 }
        lock.unlock()
        resetControl()
    }

    private func resetControl() {
        queue.async { [weak self] in
            self?.control.release()
            self?.control.setDisplay(CGMainDisplayID())
            self?.control.invalidateDisplayCache()
        }
    }

    func setDisplay(_ id: CGDirectDisplayID) {
        queue.async { [weak self] in
            self?.control.setDisplay(id)
            self?.control.invalidateDisplayCache()
        }
    }

    func invalidateDisplayCache() {
        queue.async { [weak self] in self?.control.invalidateDisplayCache() }
    }

    func matches(_ id: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return activeID == id && id != 0
    }

    func dispatch(_ id: Int64, _ msg: [String: Any], _ kind: String) {
        if kind != "key" && kind != "text" && kind != "sys" { RemoteCursorGate.notePointerInput() }
        queue.async { [weak self] in
            if let self, self.matches(id) { self.control.handle(msg, kind) }
        }
    }

    func dispatchBinary(_ id: Int64, _ data: Data) {
        guard data.count >= 8 else { return }
        if data.first == 0x7B,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let kind = obj["t"] as? String {
            dispatch(id, obj, kind)
            return
        }
        let kind = data[data.startIndex + 1]
        if kind == 1 || kind == 2 || kind == 3 || kind == 4 || kind == 7 {
            RemoteCursorGate.notePointerInput()
        }
        queue.async { [weak self] in
            if let self, self.matches(id) { _ = self.control.handleBinaryInput(data) }
        }
    }
}

private let directInputKinds: Set<String> = ["move", "down", "up", "tap", "wheel", "key", "text", "sys"]

@_cdecl("hostEvent") func hostEvent(_ id: Int64, _ msg: UnsafePointer<CChar>) {
    let text = String(cString: msg)
    if text.hasPrefix("open ") { InputRouter.shared.activate(id) }
    else if text == "closed" { InputRouter.shared.deactivate(id) }
    else if text.first == "{" {
        guard let m = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let kind = m["t"] as? String else { return }
        if kind == "ping", let num = m["ms"] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            if InputRouter.shared.matches(id) { notifyPeer(id, "pong \(num.int64Value)") }
            return
        }
        if directInputKinds.contains(kind) {
            if InputRouter.shared.matches(id) { InputRouter.shared.dispatch(id, m, kind) }
            return
        }
        DispatchQueue.main.async { Host.shared.receiveControl(id, kind, m) }
        return
    }
    DispatchQueue.main.async { Host.shared.receive(id, text) }
}

@MainActor final class Host: ObservableObject {
    static let shared = Host()

    @Published var screen = false
    @Published var input = false
    @Published var running = false
    @Published var peer = ""
    @Published var problem = ""
    @Published var address = ""
    @Published var qr: NSImage?
    @Published var code = ""
    @Published var transfer = ""

    @Published var nativeAddress = ""
    @Published var nativePairURI = ""
    @Published var nativeQR: NSImage?
    @Published var nativeFingerprint = ""
    @Published var activeTransport = ""
    @Published var tofuStatus = ""

    @Published var virtualDisplayMode: VirtualDisplayMode = VirtualDisplayMode(
        wireValue: UserDefaults.standard.string(forKey: "qk.virtualDisplayMode")
    ) {
        didSet {
            UserDefaults.standard.set(virtualDisplayMode.rawValue, forKey: "qk.virtualDisplayMode")
            guard !suppressModeRestart else { return }
            explicitPhysicalDisplay = false
            if active != 0 || activeNativeSessionID != 0, let req = lastPlayback {
                let targetID = activeNativeSessionID != 0 ? -Int64(activeNativeSessionID) : active
                startCapture(targetID, req)
            }
        }
    }

    @Published var directConnect: Bool = (UserDefaults.standard.object(forKey: "directConnect") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(directConnect, forKey: "directConnect")
            syncHostOptions()
            if running { restartNativeHostOptions() }
        }
    }

    static func deviceName() -> String {
        if let local = Foundation.Host.current().localizedName, !local.isEmpty { return local }
        let n = ProcessInfo.processInfo.hostName
        return n.hasSuffix(".local") ? String(n.dropLast(6)) : (n.isEmpty ? "我的 Mac" : n)
    }

    func syncHostOptions() {
        if running { setHostOptions(Self.deviceName(), directConnect ? 1 : 0) }
    }

    let inbox = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("轻控收件箱", isDirectory: true)
    let audioBridge = AudioBridge.shared
    weak var window: NSWindow?

    private var active: Int64 = 0
    private var activeNativeSessionID: UInt32 = 0
    private var currentSessionSecret = ""
    private var nativeSession: NativeSession?
    private var media: DesktopStream?
    private var startTask: Task<Void, Never>?
    private var awake: NSObjectProtocol?
    private var displayWakeAssertion: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
    private var paused = false
    private var lockOnDisconnect = false
    private var explicitPhysicalDisplay = false
    private var suppressModeRestart = false
    private var lastPermissions: String?
    private var lastPlayback: Playback?
    private var ip = ""

    private let nativeDisplay = NativeDisplay()
    private let privacyCurtain = PrivacyCurtain()
    private let logger = Logger(subsystem: "local.zhou.qingkong", category: "Access")

    private init() {
        DisplayManager.shared.onTopologyChanged = {
            InputRouter.shared.invalidateDisplayCache()
        }
        nativeDisplay.onInvalidateControlCache = {
            InputRouter.shared.invalidateDisplayCache()
        }
        nativeDisplay.onPrivacyCurtainRequest = { [weak self] visible, excludedID in
            guard let self else { return }
            self.privacyCurtain.excludedDisplayID = excludedID
            self.privacyCurtain.setVisible(visible)
        }
        // Crash recovery: restore default output device if a prior run crashed while holding QingKong Virtual Speaker.
        audioBridge.restoreOriginalOutputIfNeeded()
    }

    func pickFile() {
        guard let window else { return }
        if active != 0 {
            let session = active
            let panel = NSOpenPanel()
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.beginSheetModal(for: window) { [weak self] res in
                guard let self, self.active == session, res == .OK, let url = panel.url else { return }
                self.transfer = offerFile(session, url.path) == 1 ? "正在发送 " + url.lastPathComponent : "文件通道忙，请稍后重试"
            }
        } else if activeNativeSessionID != 0, let nativeSession {
            let sid = activeNativeSessionID
            let panel = NSOpenPanel()
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.beginSheetModal(for: window) { [weak self] res in
                guard let self, self.activeNativeSessionID == sid, res == .OK, let url = panel.url else { return }
                let rc = nativeSession.sendFile(fileURL: url, to: sid)
                self.transfer = rc == 0 ? "已通过 QKTP 发送 " + url.lastPathComponent : "文件发送失败 (\(rc))"
            }
        }
    }

    func check() {
        let s = CGPreflightScreenCaptureAccess(), a = AXIsProcessTrusted(), state = "screen=\(s) input=\(a)"
        if state != lastPermissions { logger.notice("Permission check: \(state, privacy: .public)"); lastPermissions = state }
        if s != screen { screen = s }
        if a != input { input = a }
        apply(.check)
    }

    func apply(_ event: Availability.Event) {
        switch Availability.decide(event, sharing: running, allowed: screen && input, sameNetwork: !running || localAddress() == ip, paused: paused) {
        case .start: start()
        case .stop:
            stop()
            problem = event == .check ? "权限或网络已变更，请重新开启。" : "Mac 休眠后已停止共享。"
            window?.deminiaturize(nil)
        case .idle: break
        }
    }

    func ask(_ recording: Bool) {
        check(); guard !(recording ? screen : input) else { return }
        if recording ? CGRequestScreenCaptureAccess() : AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) {
            check(); return
        }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + (recording ? "ScreenCapture" : "Accessibility"))!)
    }

    func recheck() {
        check(); guard !running && !(screen && input) else { return }
        let cfg = NSWorkspace.OpenConfiguration(); cfg.createsNewApplicationInstance = true; cfg.activates = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { app, _ in
            DispatchQueue.main.async {
                if let app, app.processIdentifier != getpid() { NSApp.terminate(nil) }
                else { self.problem = "请按 ⌘Q 退出轻控，再从原位置打开。" }
            }
        }
    }

    func start() {
        guard !running, screen, input else { return }
        paused = true
        problem = ""
        guard let addr = localAddress() else {
            problem = "请先连上家里的 Wi-Fi 或有线网络。"
            return
        }
        let chars = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let key = String((0..<20).map { _ in chars.randomElement()! })
        guard startLink(addr, key) == 1 else {
            problem = "无法使用端口 8966，请检查是否已打开另一个轻控。"
            return
        }

        ip = addr
        currentSessionSecret = key
        address = "http://\(addr):8966"
        code = stride(from: 0, to: 20, by: 5).map { String(key.dropFirst($0).prefix(5)) }.joined(separator: " ")
        qr = makeQR("\(address)/#\(key)")
        startNativeHost(ip: addr, secret: key)
        running = true
        syncHostOptions()
        audioBridge.refreshDevices()
    }

    private func startNativeHost(ip: String, secret: String) {
        nativeSession?.destroy()
        let session = NativeSession(role: QK_ROLE_HOST)
        session?.inboxDirectory = inbox
        wireNativeCallbacks(session)
        if let session, let port = session.startHost(bindIP: ip, secret: secret, allowDirectConnect: directConnect) {
            nativeSession = session
            nativeFingerprint = session.fingerprint
            nativeAddress = "\(ip):\(port)"
            let uri = NativeSession.makePairURI(
                ip: ip,
                port: port,
                fingerprint: session.fingerprint,
                secret: secret,
                directConnect: directConnect,
                webFallbackURL: "\(address)/#\(secret)"
            )
            nativePairURI = uri
            nativeQR = makeQR(uri)
        } else {
            nativeSession = nil
            nativeAddress = ""
            nativePairURI = ""
            nativeQR = nil
        }
    }

    private func restartNativeHostOptions() {
        guard !ip.isEmpty, !currentSessionSecret.isEmpty else { return }
        startNativeHost(ip: ip, secret: currentSessionSecret)
    }

    private func wireNativeCallbacks(_ session: NativeSession?) {
        guard let session else { return }
        session.onConnected = { [weak self] sid, detail in
            DispatchQueue.main.async {
                guard let self, self.running else { return }
                let token = -Int64(sid)
                self.clearPeer(keeping: token)
                self.activeNativeSessionID = sid
                self.activeTransport = "原生 QKTP"
                InputRouter.shared.activate(token)
                self.transfer = ""
                self.peer = detail.isEmpty ? "原生客户端 #\(sid)" : "原生客户端 (\(detail.prefix(12)))"
                self.problem = ""
                self.wakeDisplayForSession()
                self.awake = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical],
                    reason: "原生客户端正在控制 Mac"
                )
                self.window?.miniaturize(nil)
                self.sendDisplays(token)
                // Start default high-refresh capture immediately; client may override with "play" JSON on 0x40.
                let defaultReq = Playback([
                    "width": 2752,
                    "fps": 120,
                    "fast": true,
                    "native": self.virtualDisplayMode != .mirror,
                    "viewW": 1376,
                    "viewH": 1032,
                    "dpr": 2
                ])
                self.startCapture(token, defaultReq)
            }
        }
        session.onDisconnected = { [weak self] sid, _ in
            DispatchQueue.main.async {
                guard let self, self.activeNativeSessionID == sid else { return }
                let lock = self.lockOnDisconnect
                self.clearPeer()
                if lock { Control.lockScreen() }
            }
        }
        session.onPeerVerifyTOFU = { [weak self] _, detail in
            DispatchQueue.main.async {
                self?.tofuStatus = "TOFU 已信任对端: \(detail.prefix(16))"
            }
        }
        session.onKeyframeRequested = { [weak self] sid in
            DispatchQueue.main.async {
                guard let self, self.activeNativeSessionID == sid else { return }
                self.media?.requestKeyFrame()
            }
        }
        session.onBitrateAdapt = { [weak self] sid, bps in
            DispatchQueue.main.async {
                guard let self, self.activeNativeSessionID == sid else { return }
                self.media?.setTargetBitrateBps(Int(bps))
            }
        }
        session.onError = { [weak self] _, detail in
            DispatchQueue.main.async {
                self?.problem = detail
            }
        }
        session.onInputPacket = { [weak self] sid, data in
            guard self != nil else { return }
            let token = -Int64(sid)
            if InputRouter.shared.matches(token) {
                InputRouter.shared.dispatchBinary(token, data)
            }
        }
        session.onUplinkMicPCM = { [weak self] sid, _, ptr, frames in
            guard let self, self.activeNativeSessionID == sid else { return }
            self.audioBridge.feedRemoteMicPCM(ptr, frameCount: frames)
        }
        session.onControlJSON = { [weak self] sid, kind, obj in
            DispatchQueue.main.async {
                self?.receiveControl(-Int64(sid), kind, obj)
            }
        }
        session.onFileReceived = { [weak self] sid, name in
            DispatchQueue.main.async {
                guard let self, self.activeNativeSessionID == sid else { return }
                self.transfer = "已接收 " + name
            }
        }
    }

    func stop() {
        paused = true
        running = false
        clearPeer()
        StopHost()
        nativeSession?.destroy()
        nativeSession = nil
        audioBridge.stopHALIO()
        audioBridge.restoreOriginalOutputIfNeeded()
        qr = nil
        nativeQR = nil
        code = ""
        address = ""
        nativeAddress = ""
        nativePairURI = ""
        currentSessionSecret = ""
        activeTransport = ""
        tofuStatus = ""
    }

    private func wakeDisplayForSession() {
        var id = displayWakeAssertion
        if IOPMAssertionDeclareUserActivity("轻控远程连接唤醒屏幕" as CFString, kIOPMUserActiveLocal, &id) == kIOReturnSuccess,
           id != IOPMAssertionID(kIOPMNullAssertionID) {
            displayWakeAssertion = id
        }
    }

    private func releaseDisplayWakeAssertion() {
        if displayWakeAssertion != IOPMAssertionID(kIOPMNullAssertionID) {
            IOPMAssertionRelease(displayWakeAssertion)
            displayWakeAssertion = IOPMAssertionID(kIOPMNullAssertionID)
        }
    }

    func clearPeer(keeping nextID: Int64 = 0) {
        startTask?.cancel()
        startTask = nil
        if let awake { ProcessInfo.processInfo.endActivity(awake); self.awake = nil }
        releaseDisplayWakeAssertion()
        media?.stop()
        media = nil

        audioBridge.stopHALIO()
        audioBridge.restoreOriginalOutputIfNeeded()

        if nextID == 0 { InputRouter.shared.deactivate() }
        else if active != 0 && active != nextID { InputRouter.shared.deactivate(active) }
        else if activeNativeSessionID != 0 && -Int64(activeNativeSessionID) != nextID {
            InputRouter.shared.deactivate(-Int64(activeNativeSessionID))
        }

        privacyCurtain.excludedDisplayID = kCGNullDirectDisplay
        privacyCurtain.hide()
        lockOnDisconnect = false
        nativeDisplay.teardown()
        DisplayManager.shared.restoreAll()
        InputRouter.shared.invalidateDisplayCache()

        active = 0
        activeNativeSessionID = 0
        explicitPhysicalDisplay = false
        peer = ""
        activeTransport = ""
        lastPlayback = nil
    }

    private func sendJSON(_ id: Int64, _ obj: [String: Any]) {
        if id > 0 {
            if let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) {
                notifyPeer(id, s)
            }
        } else if id < 0, let nativeSession {
            nativeSession.sendControlJSON(obj, to: UInt32(-id))
        }
    }

    private func sendPeerText(_ id: Int64, _ text: String) {
        if id > 0 {
            notifyPeer(id, text)
        } else if id < 0, let nativeSession {
            nativeSession.sendControlJSON(["t": "status", "msg": text], to: UInt32(-id))
        }
    }

    private func sendDisplays(_ id: Int64) {
        let reqID = lastPlayback?.displayID ?? kCGNullDirectDisplay
        sendJSON(id, [
            "t": "displays",
            "active": Int(reqID == kCGNullDirectDisplay ? CGMainDisplayID() : reqID),
            "virtualMode": virtualDisplayMode.rawValue,
            "items": DisplayManager.shared.describe(excluding: nativeDisplay.displayID, virtualMode: virtualDisplayMode)
        ])
    }

    private func startCapture(_ id: Int64, _ req: Playback) {
        lastPlayback = req
        startTask?.cancel()
        media?.stop()

        let capture = DesktopStream(id, settings: req)
        media = capture

        let isNativeQKTP = (id < 0)
        if isNativeQKTP, let nativeSession {
            let sid = UInt32(-id)
            capture.onEncodedFrame = { [weak nativeSession] codec, isKey, ptsUs, ptr, len in
                nativeSession?.sendVideo(sessionID: sid, codec: codec, isKey: isKey, ptsUs: ptsUs, data: ptr, len: len)
            }
            capture.onDetailPNG = { [weak nativeSession] seq, png in
                nativeSession?.sendDetailPNG(png, sequence: seq, to: sid)
            }
            capture.onDirtyDetail = { [weak nativeSession] seq in
                nativeSession?.sendControlJSON(["t": "dirty", "seq": seq], to: sid)
            }
            capture.onCursorUpdate = { [weak nativeSession] cursorMsg in
                nativeSession?.sendControlJSON(["t": "cursor", "raw": cursorMsg], to: sid)
            }
            capture.onCodecSelected = { [weak nativeSession] label in
                nativeSession?.sendControlJSON(["t": "codec", "label": label], to: sid)
            }
        }

        // Audio takeover: if HAL driver is installed, route Speaker Tap silently; otherwise smooth SCK fallback.
        audioBridge.refreshDevices()
        let useHALAudio = (audioBridge.mode == .halActive)
        var halStarted = false
        if useHALAudio {
            _ = audioBridge.takeOverDefaultOutput()
            let capturedNativeSession = nativeSession
            let capturedNativeSID: UInt32 = isNativeQKTP ? UInt32(-id) : 0
            halStarted = audioBridge.startHALIO { [weak capturedNativeSession, weak capture] pcmPtr, frames in
                if isNativeQKTP, let ns = capturedNativeSession, capturedNativeSID != 0 {
                    let ptsUs = UInt64(max(0, CMClockGetTime(CMClockGetHostTimeClock()).seconds * 1_000_000.0))
                    ns.sendAudioPCM(sessionID: capturedNativeSID, isUplinkMic: false, ptsUs: ptsUs, pcm: pcmPtr, frames: frames)
                } else {
                    capture?.pushExternalAudioPCM(pcmPtr, frames: frames)
                }
            }
        }
        if isNativeQKTP, let nativeSession, !halStarted {
            capture.onAudioPCM = { [weak nativeSession] ptsUs, ptr, frames in
                nativeSession?.sendAudioPCM(sessionID: UInt32(-id), isUplinkMic: false, ptsUs: ptsUs, pcm: ptr, frames: frames)
            }
        }

        let sckCapturesAudio = !halStarted

        capture.onDisplay = { [weak self, weak capture] dID, native in
            guard let self, let capture, self.media === capture else { return }
            if !native { self.nativeDisplay.teardown() }
            InputRouter.shared.setDisplay(dID)
            self.sendPeerText(id, native ? "native 1" : "native 0")
        }
        capture.failed = { [weak self, weak capture] p in
            guard let self, let capture, self.media === capture else { return }
            self.nativeDisplay.teardown()
            InputRouter.shared.setDisplay(CGMainDisplayID())
            self.problem = p
            self.sendPeerText(id, "failed")
            self.window?.deminiaturize(nil)
        }

        let topologyMode = virtualDisplayMode
        let wantVirtual = !explicitPhysicalDisplay && (req.native || topologyMode != .mirror) && req.viewWidth >= 320 && req.viewHeight >= 320
        startTask = Task { [weak self, weak capture] in
            guard let self, let capture, self.media === capture, !Task.isCancelled else { return }
            let target: CGDirectDisplayID?
            let isVirtual: Bool
            if wantVirtual {
                target = await self.nativeDisplay.ensure(
                    viewW: req.viewWidth,
                    viewH: req.viewHeight,
                    dpr: req.dpr,
                    fps: req.fps,
                    mode: topologyMode,
                    enablePrivacyCurtain: topologyMode == .headlessPrimary
                )
                isVirtual = target != nil
            } else {
                self.nativeDisplay.teardown()
                target = req.displayID == kCGNullDirectDisplay ? nil : req.displayID
                isVirtual = false
            }
            guard self.media === capture, !Task.isCancelled else {
                if self.active == 0 && self.activeNativeSessionID == 0 { self.nativeDisplay.teardown() }
                return
            }
            do {
                try await capture.start(
                    targetDisplayID: target,
                    isVirtual: isVirtual,
                    preferredCodec: isNativeQKTP ? .hevc : nil,
                    capturesAudio: sckCapturesAudio
                )
            } catch {
                capture.failed?("未能录制屏幕。请检查录屏权限并重新打开轻控。")
            }
        }
    }

    func receive(_ id: Int64, _ msg: String) {
        guard running else { return }
        if msg.hasPrefix("open ") {
            clearPeer(keeping: id)
            active = id
            activeTransport = "Safari 网页"
            InputRouter.shared.activate(id)
            transfer = ""
            setInbox(id, inbox.path)
            peer = String(msg.dropFirst(5))
            problem = ""
            wakeDisplayForSession()
            awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical], reason: "iPad 正在控制 Mac")
            window?.miniaturize(nil)
            sendDisplays(id)
            return
        }
        guard active == id else { return }
        if msg == "closed" {
            let lock = lockOnDisconnect
            clearPeer()
            if lock { Control.lockScreen() }
        } else if msg.hasPrefix("received ") {
            transfer = "已接收 " + String(msg.dropFirst(9))
        } else if let s = [
            "file-sent": "已发送，请在 iPad 上点保存",
            "file-cancelled": "iPad 已取消接收",
            "file-error": "传输失败，请检查文件大小与读取权限"
        ][msg] {
            transfer = s
        }
    }

    func receiveControl(_ id: Int64, _ kind: String, _ m: [String: Any]) {
        guard running, (id > 0 && active == id) || (id < 0 && activeNativeSessionID == UInt32(-id)) else { return }
        switch kind {
        case "play":
            let req = Playback(m)
            if req.native {
                explicitPhysicalDisplay = false
            } else if req.displayID != kCGNullDirectDisplay {
                explicitPhysicalDisplay = true
            }
            if let modeStr = m["virtualMode"] as? String {
                let parsed = VirtualDisplayMode(wireValue: modeStr)
                if parsed != virtualDisplayMode {
                    suppressModeRestart = true
                    virtualDisplayMode = parsed
                    suppressModeRestart = false
                }
            }
            if let media, let prev = lastPlayback, prev.width == req.width, prev.lowLatency == req.lowLatency,
               prev.displayID == req.displayID, prev.native == req.native, prev.uncapped4K == req.uncapped4K,
               (!req.native || (prev.viewWidth == req.viewWidth && prev.viewHeight == req.viewHeight && prev.dpr == req.dpr)) {
                lastPlayback = req
                if req.native && prev.fps != req.fps { nativeDisplay.updateFPS(req.fps) }
                media.updateRate(req)
                return
            }
            startCapture(id, req)
        case "virtualDisplayMode":
            if let modeStr = m["mode"] as? String {
                explicitPhysicalDisplay = false
                virtualDisplayMode = VirtualDisplayMode(wireValue: modeStr)
                sendDisplays(id)
            }
        case "detail": media?.detail(m)
        case "rate": if let rate = m["ratio"] as? Double { media?.adapt(rate) }
        case "displays": sendDisplays(id)
        case "setMode":
            let targetID = (m["display"] as? NSNumber).map { CGDirectDisplayID(max(0, $0.int64Value)) } ?? (lastPlayback?.displayID ?? kCGNullDirectDisplay)
            let isRestore = m["restore"] as? Bool == true
            let reqW = m["w"] as? Int
            let reqH = m["h"] as? Int
            let reqHiDPI = m["hidpi"] as? Bool ?? false
            let hadNative = nativeDisplay.displayID != kCGNullDirectDisplay
            if hadNative { nativeDisplay.teardown() }
            startTask?.cancel()
            startTask = Task { [weak self] in
                if hadNative { try? await Task.sleep(nanoseconds: 180_000_000) }
                guard let self, self.running, (self.active == id || self.activeNativeSessionID == UInt32(max(0, -id))), !Task.isCancelled else { return }
                let label = (reqW != nil && reqH != nil) ? "\(reqW!) × \(reqH!)\(reqHiDPI ? " (HiDPI)" : "")" : ""
                let ok = isRestore
                    ? DisplayManager.shared.restore(displayID: targetID)
                    : (reqW != nil && reqH != nil ? DisplayManager.shared.setMode(displayID: targetID, width: reqW!, height: reqH!, hidpi: reqHiDPI) : false)
                self.sendJSON(id, ["t": "modeResult", "ok": ok, "restore": isRestore, "label": isRestore ? "" : label])
                if ok {
                    self.explicitPhysicalDisplay = true
                    let updated = (self.lastPlayback ?? Playback([:])).withPhysicalDisplay(targetID)
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard self.running, (self.active == id || self.activeNativeSessionID == UInt32(max(0, -id))), !Task.isCancelled else { return }
                    self.sendDisplays(id)
                    self.startCapture(id, updated)
                } else {
                    self.sendDisplays(id)
                }
            }
        case "privacy":
            if let on = m["on"] as? Bool {
                privacyCurtain.excludedDisplayID = nativeDisplay.displayID
                privacyCurtain.onDismiss = { [weak self] in
                    if let self, (self.active == id || self.activeNativeSessionID == UInt32(max(0, -id))) {
                        self.sendPeerText(id, "privacy 0")
                    }
                }
                privacyCurtain.setVisible(on)
            }
        case "autoLock":
            if let on = m["on"] as? Bool { lockOnDisconnect = on }
        case "clipSet":
            if let text = m["text"] as? String {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(String(text.prefix(65536)), forType: .string)
                sendPeerText(id, "clip-ok")
            }
        case "clipGet":
            sendJSON(id, ["t": "clip", "text": String((NSPasteboard.general.string(forType: .string) ?? "").prefix(65536))])
        default:
            break
        }
    }
}

private let accent = Color(red: 0.12, green: 0.33, blue: 0.96)

struct HostView: View {
    @ObservedObject var host: Host
    @ObservedObject private var audio = AudioBridge.shared
    @State private var manual = false
    @State private var showNativeChannel = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 53, height: 53)
                VStack(alignment: .leading, spacing: 2) {
                    Text("轻控").font(.system(size: 25, weight: .bold))
                    Text("v1.2.0 · QKTP + Safari").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 6) {
                    Circle().fill(host.running ? Color(red: 0.10, green: 0.72, blue: 0.48) : .gray).frame(width: 8, height: 8)
                    Text(host.running ? (host.peer.isEmpty ? "等待连接" : "已连接") : "未共享").font(.system(size: 13, weight: .medium))
                }.padding(.horizontal, 12).padding(.vertical, 7).background(.white, in: Capsule())
            }

            Spacer(minLength: 10)

            if !host.screen || !host.input {
                title(host.screen || host.input ? "还差一项权限" : "允许设备连接这台 Mac", "请在系统设置中开启下方未勾选的权限。")
                VStack(spacing: 0) {
                    row("rectangle.on.rectangle", "屏幕与系统音频录制", "在远端看画面、听声音", host.screen, true); Divider()
                    row("cursorarrow.click.2", "辅助功能", "用触摸/键鼠远程操作", host.input, false)
                }.padding(.horizontal, 19).background(.white, in: RoundedRectangle(cornerRadius: 22)).padding(.top, 22)
                HStack(spacing: 8) {
                    Text("已开启但没有更新？").foregroundStyle(.secondary)
                    Button("重新打开并检测") { host.recheck() }.controlSize(.regular)
                }.font(.system(size: 13)).padding(.top, 14)
            } else if !host.running {
                Image(systemName: "display.and.arrow.down").font(.system(size: 52)).foregroundStyle(accent).padding(.bottom, 20)
                title("共享已关闭", "开启后将同时监听原生 QKTP 与 Safari 网页。")
                Button("开启共享") { host.start() }.buttonStyle(.borderedProminent).controlSize(.large).padding(.top, 22)
            } else if !host.peer.isEmpty {
                Image(systemName: "ipad.landscape").font(.system(size: 60)).foregroundStyle(accent).padding(.bottom, 16)
                title("正在远控这台 Mac", host.peer + (host.activeTransport.isEmpty ? "" : " · \(host.activeTransport)"))
                HStack {
                    Button("发文件到对端") { host.pickFile() }.buttonStyle(.borderedProminent)
                    Button("打开收件箱") {
                        do {
                            try FileManager.default.createDirectory(at: host.inbox, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(host.inbox)
                        } catch {
                            host.transfer = "无法打开应用旁的轻控收件箱"
                        }
                    }
                }.controlSize(.large).padding(.top, 16)
                Text(host.transfer.isEmpty ? "单个文件最大 256 MB" : host.transfer).foregroundStyle(.secondary).lineLimit(2).padding(.top, 8)
            } else {
                Picker("连接通道", selection: $showNativeChannel) {
                    Text("Safari 网页 (8966)").tag(false)
                    Text("原生 QKTP (低延迟)").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 300)
                .padding(.bottom, 12)

                title(
                    manual ? (showNativeChannel ? "在原生客户端输入地址" : "在 Safari 中打开网址") : "用设备相机或轻控扫码",
                    showNativeChannel ? "4K120 HEVC · ChaCha20 · FEC/NACK" : "让 iPad 和 Mac 连上同一个家庭网络。"
                )

                Group {
                    if manual {
                        VStack(spacing: 12) {
                            Text(showNativeChannel ? (host.nativeAddress.isEmpty ? "未启动" : host.nativeAddress) : host.address)
                                .font(.system(size: 19, weight: .medium, design: .monospaced))
                                .textSelection(.enabled)
                            if showNativeChannel && !host.nativeFingerprint.isEmpty {
                                Text("指纹 \(host.nativeFingerprint.prefix(16))...")
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            if host.directConnect {
                                Text("已开启局域网免码直连").foregroundStyle(.secondary).font(.system(size: 13))
                            } else {
                                Divider().frame(width: 260)
                                Text("输入连接码").foregroundStyle(.secondary)
                                Text(host.code).font(.system(size: 18, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                            }
                        }.frame(width: 352, height: 220)
                    } else if let displayQR = (showNativeChannel ? (host.nativeQR ?? host.qr) : host.qr) {
                        Image(nsImage: displayQR).interpolation(.none).resizable().frame(width: 196, height: 196).padding(14)
                    }
                }
                .background(.white, in: RoundedRectangle(cornerRadius: 22))
                .shadow(color: .black.opacity(0.055), radius: 14, y: 6)
                .padding(.top, 14)

                Button(manual ? "返回扫码" : "无法扫码？手动连接") { manual.toggle() }
                    .buttonStyle(.plain)
                    .foregroundStyle(accent)
                    .padding(.top, 12)
            }

            Spacer(minLength: 10)

            if host.screen && host.input {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Text("副屏模式").font(.system(size: 12)).foregroundStyle(.secondary)
                        Picker("副屏模式", selection: $host.virtualDisplayMode) {
                            ForEach(VirtualDisplayMode.allCases, id: \.self) { m in
                                Text(m.title).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }

                    HStack(spacing: 6) {
                        Image(systemName: audio.mode == .halActive ? "speaker.wave.2.circle.fill" : "waveform.circle")
                            .foregroundStyle(audio.mode == .halActive ? .green : .orange)
                        Text(audio.mode == .halActive ? (audio.isSpeakerTakenOver ? "HAL 虚拟声卡接管中（本机静音）" : "HAL 虚拟声卡已就绪") : "未安装 HAL 驱动 · 使用 SCK 音频回退")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.white.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
                .padding(.bottom, 8)
            }

            if host.running && host.peer.isEmpty {
                Toggle("同局域网免连接码直连", isOn: $host.directConnect)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.system(size: 13))
                    .padding(.bottom, 6)
            }
            if !host.tofuStatus.isEmpty {
                Text(host.tofuStatus).font(.caption).foregroundStyle(.secondary).padding(.bottom, 4)
            }
            if !host.problem.isEmpty {
                Text(host.problem).font(.callout).foregroundStyle(.red).padding(.bottom, 6)
            }
            HStack {
                Label(host.running ? "仅限受信任的家庭网络" : "未传输画面或声音", systemImage: "lock.shield").foregroundStyle(.secondary)
                Spacer()
                if host.running {
                    Button("停止共享") { host.stop(); manual = false }.controlSize(.regular)
                }
            }.font(.system(size: 13))
        }
        .padding(.horizontal, 30)
        .padding(.top, 24)
        .padding(.bottom, 20)
        .frame(width: 500, height: 610)
        .background(Color(red: 0.95, green: 0.965, blue: 0.99))
        .tint(accent)
        .preferredColorScheme(.light)
    }

    func title(_ t: String, _ sub: String) -> some View {
        VStack(spacing: 7) {
            Text(t).font(.system(size: 24, weight: .semibold))
            Text(sub).foregroundStyle(.secondary).font(.system(size: 14))
        }
    }

    func row(_ icon: String, _ t: String, _ sub: String, _ on: Bool, _ rec: Bool) -> some View {
        HStack(spacing: 13) {
            Image(systemName: icon).font(.system(size: 21)).foregroundStyle(accent).frame(width: 32)
            VStack(alignment: .leading, spacing: 5) {
                Text(t).font(.system(size: 15, weight: .semibold))
                Text(sub).font(.system(size: 13)).foregroundStyle(.secondary)
            }
            Spacer()
            if on { Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green) }
            else { Button("去开启") { host.ask(rec) }.buttonStyle(.borderedProminent) }
        }.frame(height: 84)
    }
}

@main @MainActor final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    let host = Host.shared

    static func main() {
        let app = NSApplication.shared, d = App()
        app.delegate = d
        app.setActivationPolicy(.regular)
        withExtendedLifetime(d) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AudioBridge.shared.restoreOriginalOutputIfNeeded()
        let menu = NSMenu(), item = NSMenuItem(), sub = NSMenu()
        menu.addItem(item)
        sub.addItem(withTitle: "退出轻控", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = sub
        NSApp.mainMenu = menu

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 610),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "轻控"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: HostView(host: host).ignoresSafeArea())
        window.center()
        window.makeKeyAndOrderFront(nil)
        host.window = window
        NSApp.activate(ignoringOtherApps: true)

        let nc = NSWorkspace.shared.notificationCenter
        for (s, n) in [
            (#selector(sleeping), NSWorkspace.willSleepNotification),
            (#selector(woke), NSWorkspace.didWakeNotification),
            (#selector(sleeping), NSWorkspace.sessionDidResignActiveNotification)
        ] {
            nc.addObserver(self, selector: s, name: n, object: nil)
        }
        host.check()
        RunLoop.main.add(Timer(timeInterval: 1.5, repeats: true) { _ in
            Task { @MainActor in Host.shared.check() }
        }, forMode: .common)
    }

    func applicationDidBecomeActive(_ notification: Notification) { if window != nil { host.check() } }
    @objc func sleeping(_ note: Notification) { host.apply(.sleep) }
    @objc func woke(_ note: Notification) { host.apply(.wake) }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { host.stop() }
}
