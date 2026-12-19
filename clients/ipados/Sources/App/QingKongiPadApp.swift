import Foundation
import SwiftUI
import UIKit
import AVFoundation
import Network

// MARK: - Display Mode & Connection Models

public enum RemoteDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case mirror = "mirror"
    case extended = "extended"
    case headlessPrimary = "headlessPrimary"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .mirror: return "镜像主屏"
        case .extended: return "扩展副屏"
        case .headlessPrimary: return "无头主屏"
        }
    }
}

public struct DiscoveredHost: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    public let port: UInt16
}

public enum ConnectionPhase: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(sessionId: UInt32)
    case failed(String)
}

// MARK: - Client ViewModel

@MainActor
public final class QingKongClientViewModel: ObservableObject {
    @Published public var uriInput: String = ""
    @Published public var manualHost: String = ""
    @Published public var manualPort: String = "8966"
    @Published public var pairingSecret: String = ""
    @Published public var displayMode: RemoteDisplayMode = .extended
    @Published public var interactionMode: TouchInteractionMode = .directTouch
    @Published public var targetFps: Int = 120
    @Published public var targetBitrateMbps: Int = 60
    @Published public var micEnabled: Bool = false
    @Published public var showHudOverlay: Bool = true
    @Published public var showQrScanner: Bool = false

    @Published public var connectionPhase: ConnectionPhase = .disconnected
    @Published public var discoveredHosts: [DiscoveredHost] = []
    @Published public var tofuChallenge: TofuChallenge?
    @Published public var statusMessage: String = "准备就绪"

    // Live Telemetry
    @Published public var renderFps: Double = 0
    @Published public var decodeLatencyMs: Double = 0
    @Published public var videoResolution: CGSize = CGSize(width: 2752, height: 2064)
    @Published public var stats: QkSessionStats?

    public let metalController = MetalDisplayController()
    public let decoder = VideoToolboxDecoder()
    public let audioBridge = AudioEngineBridge()

    private var coreSession: CoreSession?
    private var browser: NWBrowser?
    private var statsTimer: Timer?
    private var lastRxBytes: UInt64 = 0
    @Published public var rxMbps: Double = 0

    public init() {
        wirePipelines()
    }

    private func wirePipelines() {
        decoder.onDecodedFrame = { [weak self] pixelBuffer, ptsUs, decodeMs in
            self?.metalController.submitDecodedFrame(pixelBuffer, ptsUs: ptsUs, decodeMs: decodeMs)
        }
        decoder.onError = { [weak self] code, msg in
            Task { @MainActor [weak self] in
                self?.statusMessage = "解码异常 (\(code)): \(msg)"
            }
        }
        metalController.onMetricsUpdate = { [weak self] fps, decMs, res in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.renderFps = fps
                self.decodeLatencyMs = decMs
                self.videoResolution = res
            }
        }
    }

    // MARK: - LAN Bonjour Discovery (_qingkong._udp)

    public func startDiscovery() {
        stopDiscovery()
        let params = NWParameters.udp
        let b = NWBrowser(for: .bonjour(type: "_qingkong._udp", domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                var found: [DiscoveredHost] = []
                for res in results {
                    if case let .service(name, type, domain, _) = res.endpoint {
                        let id = "\(name).\(type)\(domain)"
                        found.append(DiscoveredHost(id: id, name: name, host: "\(name).local", port: 8966))
                    }
                }
                self.discoveredHosts = found
            }
        }
        b.start(queue: DispatchQueue.global(qos: .utility))
        browser = b
    }

    public func stopDiscovery() {
        browser?.cancel()
        browser = nil
    }

    // MARK: - Connection Lifecycle

    public func connectWithURIString(_ raw: String) {
        guard let parsed = PairingURI.parse(raw) else {
            connectionPhase = .failed("无效的配对 URI 格式")
            statusMessage = "请输入 qingkong://pair?... 或 host:port"
            return
        }
        manualHost = parsed.host
        manualPort = String(parsed.port)
        if !parsed.secret.isEmpty {
            pairingSecret = parsed.secret
        }
        connect(to: parsed)
    }

    public func connectManual() {
        let host = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, let port = UInt16(manualPort), port > 0 else {
            connectionPhase = .failed("主机地址或端口无效")
            return
        }
        let uri = PairingURI(
            host: host,
            port: port,
            secret: pairingSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        connect(to: uri)
    }

    public func connect(to uri: PairingURI) {
        disconnect()
        connectionPhase = .connecting
        statusMessage = "正在连接 \(uri.host):\(uri.port)..."

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("QingKongiPad", isDirectory: true)
        if let appSupport {
            try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        }

        let cfg = QkEngineConfig(
            udpPort: 0,
            fecParityPct: 15,
            enableNack: true,
            enableAsrc: true,
            targetAudioJitterMs: 24
        )
        let session = CoreSession(role: .client, identityDir: appSupport, config: cfg)
        self.coreSession = session

        session.onEvent = { [weak self] sid, ev, detail, _ in
            Task { @MainActor [weak self] in
                self?.handleCoreEvent(sessionId: sid, event: ev, detail: detail)
            }
        }
        session.onTofuVerify = { [weak self] challenge in
            Task { @MainActor [weak self] in
                self?.tofuChallenge = challenge
            }
        }
        session.onVideoFrame = { [weak self] _, codec, isKey, ptsUs, data in
            self?.decoder.decode(codec: codec, isKey: isKey, ptsUs: ptsUs, data: data)
        }
        session.onAudioPcm = { [weak self] _, isUplinkMic, _, pcm in
            guard !isUplinkMic else { return }
            self?.audioBridge.enqueueDownlinkPcm(pcm)
        }
        session.onControlPacket = { [weak self] _, ch, data in
            guard ch == QktpChannel.controlJson else { return }
            Task { @MainActor [weak self] in
                self?.handleControlJson(data)
            }
        }

        audioBridge.onUplinkMicPcm = { [weak session] pcm, frames, ptsUs in
            _ = session?.sendAudioPcm(
                isUplinkMic: true,
                ptsUs: ptsUs,
                interleavedStereoPcm: pcm,
                frames: frames
            )
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak session] in
            guard let session else { return }
            let sid = session.connect(uri: uri)
            Task { @MainActor [weak self] in
                guard let self, self.coreSession === session else { return }
                if let sid {
                    self.connectionPhase = .connected(sessionId: sid)
                    self.statusMessage = "已连接 \(uri.host):\(uri.port)"
                    _ = self.audioBridge.start(enableMicrophone: self.micEnabled)
                    self.sendNegotiatePlayback()
                    self.startStatsPolling()
                } else {
                    self.connectionPhase = .failed("握手超时或配对密钥不匹配")
                    self.statusMessage = "连接失败，请确认主机地址与配对码"
                }
            }
        }
    }

    public func disconnect() {
        stopStatsPolling()
        audioBridge.stop()
        decoder.invalidate()
        coreSession?.closeSession()
        coreSession?.destroy()
        coreSession = nil
        connectionPhase = .disconnected
        stats = nil
        rxMbps = 0
        lastRxBytes = 0
        statusMessage = "已断开连接"
    }

    public func confirmTofuChallenge(accept: Bool) {
        guard let ch = tofuChallenge else { return }
        tofuChallenge = nil
        if accept {
            coreSession?.acceptTofuFingerprint(
                sessionId: ch.sessionId,
                host: ch.host,
                fingerprintHex: ch.fingerprintHex
            )
            statusMessage = "已信任主机指纹 \(ch.fingerprintHex.prefix(12))..."
        } else {
            coreSession?.rejectTofuFingerprint(sessionId: ch.sessionId, host: ch.host)
            disconnect()
        }
    }

    public func setDisplayMode(_ mode: RemoteDisplayMode) {
        displayMode = mode
        sendNegotiatePlayback()
    }

    public func toggleMicrophone() {
        micEnabled.toggle()
        if case .connected = connectionPhase {
            audioBridge.stop()
            _ = audioBridge.start(enableMicrophone: micEnabled)
            audioBridge.setMicMuted(!micEnabled)
        }
    }

    public func sendInputEvent(_ payload: InputEventPayload) {
        _ = coreSession?.sendInputEvent(payload)
    }

    private func sendNegotiatePlayback() {
        guard let coreSession, coreSession.activeSessionId > 0 else { return }
        let screenBounds = UIScreen.main.bounds
        let scale = Int(max(1, min(2, UIScreen.main.scale.rounded())))
        let viewW = max(640, Int(screenBounds.width))
        let viewH = max(480, Int(screenBounds.height))

        _ = coreSession.sendControlJson([
            "t": "displayMode",
            "mode": displayMode.rawValue
        ])
        _ = coreSession.sendControlJson([
            "t": "play",
            "width": viewW * scale,
            "fps": targetFps,
            "bitrate": targetBitrateMbps,
            "fast": true,
            "native": displayMode != .mirror,
            "mode": displayMode.rawValue,
            "viewW": viewW,
            "viewH": viewH,
            "dpr": scale
        ])
    }

    private func handleCoreEvent(sessionId: UInt32, event: QkSessionEvent, detail: String) {
        switch event {
        case .connected:
            connectionPhase = .connected(sessionId: sessionId)
            statusMessage = "会话 #\(sessionId) 已建立"
        case .disconnected:
            if case .connected = connectionPhase {
                disconnect()
            }
        case .error:
            statusMessage = "会话错误: \(detail)"
        case .bitrateAdapt:
            statusMessage = "网络自适应码率调整"
        default:
            break
        }
    }

    private func handleControlJson(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = obj["t"] as? String else { return }
        if kind == "modeResult", let label = obj["label"] as? String, !label.isEmpty {
            statusMessage = "已切换显示模式: \(label)"
        }
    }

    private func startStatsPolling() {
        stopStatsPolling()
        lastRxBytes = 0
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let s = self.coreSession?.getStats() else { return }
                let delta = s.rxBytes >= self.lastRxBytes ? (s.rxBytes - self.lastRxBytes) : 0
                self.lastRxBytes = s.rxBytes
                self.rxMbps = Double(delta * 8) / (0.5 * 1_000_000.0)
                self.stats = s
            }
        }
    }

    private func stopStatsPolling() {
        statsTimer?.invalidate()
        statsTimer = nil
    }
}

// MARK: - QR Code Scanner Sheet (AVFoundation)

public struct QRScannerSheet: UIViewControllerRepresentable {
    public let onScanned: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    public init(onScanned: @escaping (String) -> Void) {
        self.onScanned = onScanned
    }

    public func makeUIViewController(context: Context) -> QRScannerViewController {
        let vc = QRScannerViewController()
        vc.onCodeDetected = { code in
            onScanned(code)
            dismiss()
        }
        return vc
    }

    public func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {}
}

public final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    public var onCodeDetected: ((String) -> Void)?
    private var captureSession: AVCaptureSession?
    private var previewLayer: AVCaptureVideoPreviewLayer?

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let session = AVCaptureSession()
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            showFallbackLabel("当前设备未检测到可用摄像头，请粘贴配对 URI。")
            return
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        if session.canAddOutput(output) {
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
            output.metadataObjectTypes = [.qr]
        }

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.frame = view.bounds
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        self.previewLayer = layer
        self.captureSession = session

        DispatchQueue.global(qos: .userInitiated).async {
            session.startRunning()
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        captureSession?.stopRunning()
    }

    public func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let str = obj.stringValue,
              !str.isEmpty else { return }
        captureSession?.stopRunning()
        onCodeDetected?(str)
    }

    private func showFallbackLabel(_ text: String) {
        let label = UILabel()
        label.text = text
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24)
        ])
    }
}

// MARK: - Root SwiftUI Views

public struct QingKongRootView: View {
    @StateObject private var vm = QingKongClientViewModel()

    public init() {}

    public var body: some View {
        Group {
            if case .connected = vm.connectionPhase {
                RemoteStreamStageView(vm: vm)
            } else {
                ConnectionLobbyView(vm: vm)
            }
        }
        .alert(item: Binding(
            get: { vm.tofuChallenge.map { IdentifiableTofu(challenge: $0) } },
            set: { if $0 == nil { vm.tofuChallenge = nil } }
        )) { item in
            Alert(
                title: Text("验证主机身份 (TOFU)"),
                message: Text("首次连接主机 \(item.challenge.host)\nSHA-256 指纹:\n\(item.challenge.fingerprintHex)"),
                primaryButton: .default(Text("信任并固定")) {
                    vm.confirmTofuChallenge(accept: true)
                },
                secondaryButton: .destructive(Text("拒绝断开")) {
                    vm.confirmTofuChallenge(accept: false)
                }
            )
        }
        .sheet(isPresented: $vm.showQrScanner) {
            QRScannerSheet { scanned in
                vm.uriInput = scanned
                vm.connectWithURIString(scanned)
            }
        }
        .onAppear { vm.startDiscovery() }
        .onDisappear { vm.stopDiscovery() }
    }
}

private struct IdentifiableTofu: Identifiable {
    let challenge: TofuChallenge
    var id: String { "\(challenge.sessionId)-\(challenge.fingerprintHex)" }
}

private struct ConnectionLobbyView: View {
    @ObservedObject var vm: QingKongClientViewModel

    var body: some View {
        NavigationStack {
            Form {
                Section("快速配对 (URI / 扫码)") {
                    HStack {
                        TextField("qingkong://pair?host=192.168.x.x&port=8966&secret=...", text: $vm.uriInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("扫码") { vm.showQrScanner = true }
                            .buttonStyle(.bordered)
                    }
                    Button("使用 URI 连接") {
                        vm.connectWithURIString(vm.uriInput)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(vm.uriInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                Section("局域网已发现主机") {
                    if vm.discoveredHosts.isEmpty {
                        Text("正在搜索同网段 _qingkong._udp 主机…")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(vm.discoveredHosts) { item in
                            Button {
                                vm.manualHost = item.host
                                vm.manualPort = String(item.port)
                                vm.connectManual()
                            } label: {
                                HStack {
                                    Label(item.name, systemImage: "desktopcomputer")
                                    Spacer()
                                    Text("\(item.host):\(item.port)")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section("手动连接与副屏模式") {
                    TextField("主机 IP（如 192.168.1.10）", text: $vm.manualHost)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                    TextField("UDP 端口", text: $vm.manualPort)
                        .keyboardType(.numberPad)
                    SecureField("20 位配对密钥（免码直连可留空）", text: $vm.pairingSecret)

                    Picker("副屏模式", selection: $vm.displayMode) {
                        ForEach(RemoteDisplayMode.allCases) { mode in
                            Text(mode.displayTitle).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("目标帧率", selection: $vm.targetFps) {
                        Text("60 Hz").tag(60)
                        Text("90 Hz").tag(90)
                        Text("120 Hz ProMotion").tag(120)
                    }

                    Button("立即连接") {
                        vm.connectManual()
                    }
                    .buttonStyle(.borderedProminent)
                }

                Section("状态") {
                    Text(vm.statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("轻控 1.2.0 · iPad 客户端")
        }
    }
}

private struct RemoteStreamStageView: View {
    @ObservedObject var vm: QingKongClientViewModel

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            MetalViewportView(controller: vm.metalController)
                .ignoresSafeArea()

            TouchPencilInputView(
                displayController: vm.metalController,
                interactionMode: vm.interactionMode,
                onInputEvent: { payload in
                    vm.sendInputEvent(payload)
                }
            )
            .ignoresSafeArea()

            VStack(alignment: .trailing, spacing: 8) {
                if vm.showHudOverlay {
                    HStack(spacing: 12) {
                        Text(String(format: "%.0f FPS", vm.renderFps))
                        Text(String(format: "解码 %.1f ms", vm.decodeLatencyMs))
                        if let s = vm.stats {
                            Text(String(format: "RTT %.1f ms", s.rttMs))
                            Text(String(format: "%.1f Mbps", vm.rxMbps))
                            Text("FEC \(s.fecRecovered)")
                            Text("ASRC \(s.asrcPpm)ppm")
                        }
                    }
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .foregroundStyle(.white)
                }

                HStack(spacing: 8) {
                    Menu {
                        Picker("副屏模式", selection: Binding(
                            get: { vm.displayMode },
                            set: { vm.setDisplayMode($0) }
                        )) {
                            ForEach(RemoteDisplayMode.allCases) { m in
                                Text(m.displayTitle).tag(m)
                            }
                        }
                        Divider()
                        Picker("触控模式", selection: $vm.interactionMode) {
                            Text("直触 / Apple Pencil").tag(TouchInteractionMode.directTouch)
                            Text("触控板光标").tag(TouchInteractionMode.trackpadCursor)
                        }
                        Divider()
                        Button("重置缩放") { vm.metalController.resetZoom() }
                        Button(vm.showHudOverlay ? "隐藏延迟浮窗" : "显示延迟浮窗") {
                            vm.showHudOverlay.toggle()
                        }
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .padding(8)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    Button {
                        vm.toggleMicrophone()
                    } label: {
                        Image(systemName: vm.micEnabled ? "mic.fill" : "mic.slash")
                            .padding(8)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    Button(role: .destructive) {
                        vm.disconnect()
                    } label: {
                        Image(systemName: "xmark")
                            .padding(8)
                            .background(.red.opacity(0.85), in: Circle())
                    }
                }
                .foregroundStyle(.white)
            }
            .padding(14)
        }
        .statusBarHidden(true)
    }
}

#if !QINGKONG_TEST_RUNNER
@main
struct QingKongiPadApp: App {
    var body: some Scene {
        WindowGroup {
            QingKongRootView()
        }
    }
}
#endif
