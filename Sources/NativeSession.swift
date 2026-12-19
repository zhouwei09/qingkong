import Foundation
import OSLog

enum QktpChannel: UInt8 {
    case handshake = 0x01
    case keepalive = 0x02
    case videoSlice = 0x10
    case videoFecParity = 0x11
    case videoNack = 0x12
    case audioDownlink = 0x20
    case audioUplink = 0x21
    case inputEvent = 0x30
    case controlJson = 0x40
    case reliableAck = 0x41
    case detailPng = 0x50
    case fileTransfer = 0x60
}

private final class NativeSessionCallbackBox: @unchecked Sendable {
    weak var owner: NativeSession?
    init(_ owner: NativeSession) { self.owner = owner }
}

private func qkNativeOnEvent(
    ctx: UnsafeMutableRawPointer?,
    sessionID: UInt32,
    event: QkEventType,
    detailUTF8: UnsafePointer<CChar>?,
    value: UInt64
) {
    guard let ctx else { return }
    let box = Unmanaged<NativeSessionCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    let detail = detailUTF8.map { String(cString: $0) } ?? ""
    box.owner?.handleEvent(sessionID: sessionID, event: event, detail: detail, value: value)
}

private func qkNativeOnVideo(
    ctx: UnsafeMutableRawPointer?,
    sessionID: UInt32,
    codec: UInt8,
    isKey: Bool,
    ptsUs: UInt64,
    data: UnsafePointer<UInt8>?,
    len: Int
) {
    guard let ctx else { return }
    let box = Unmanaged<NativeSessionCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    let copy = (data != nil && len > 0) ? Data(bytes: data!, count: len) : Data()
    box.owner?.handleVideo(sessionID: sessionID, codec: codec, isKey: isKey, ptsUs: ptsUs, data: copy)
}

private func qkNativeOnAudio(
    ctx: UnsafeMutableRawPointer?,
    sessionID: UInt32,
    isUplinkMic: Bool,
    ptsUs: UInt64,
    interleavedPCM: UnsafePointer<Float>?,
    frames: Int
) {
    guard let ctx, let interleavedPCM, frames > 0 else { return }
    let box = Unmanaged<NativeSessionCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    box.owner?.handleAudio(sessionID: sessionID, isUplinkMic: isUplinkMic, ptsUs: ptsUs, pcm: interleavedPCM, frames: frames)
}

private func qkNativeOnControl(
    ctx: UnsafeMutableRawPointer?,
    sessionID: UInt32,
    channelType: UInt8,
    data: UnsafePointer<UInt8>?,
    len: Int
) {
    guard let ctx else { return }
    let box = Unmanaged<NativeSessionCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    let copy = (data != nil && len > 0) ? Data(bytes: data!, count: len) : Data()
    box.owner?.handleControl(sessionID: sessionID, channelType: channelType, data: copy)
}

final class NativeSession: @unchecked Sendable {
    private let logger = Logger(subsystem: "local.zhou.qingkong", category: "NativeSession")
    private let lock = NSLock()
    private var engine: OpaquePointer?
    private var callbackBoxRef: Unmanaged<NativeSessionCallbackBox>?

    private(set) var role: QkRole
    private(set) var boundPort: UInt16 = 0
    private(set) var fingerprint: String = ""
    private(set) var activeSessionID: UInt32 = 0
    var inboxDirectory: URL?

    var onConnected: ((UInt32, String) -> Void)?
    var onDisconnected: ((UInt32, String) -> Void)?
    var onPeerVerifyTOFU: ((UInt32, String) -> Void)?
    var onKeyframeRequested: ((UInt32) -> Void)?
    var onBitrateAdapt: ((UInt32, UInt64) -> Void)?
    var onError: ((UInt32, String) -> Void)?
    var onUplinkMicPCM: ((UInt32, UInt64, UnsafePointer<Float>, Int) -> Void)?
    var onInputPacket: ((UInt32, Data) -> Void)?
    var onControlJSON: ((UInt32, String, [String: Any]) -> Void)?
    var onFileReceived: ((UInt32, String) -> Void)?
    var onVideoReceived: ((UInt32, UInt8, Bool, UInt64, Data) -> Void)?

    init?(
        role: QkRole = QK_ROLE_HOST,
        identityDirectory: URL? = nil,
        udpPort: UInt16 = 0,
        fecParityPct: UInt8 = 15,
        enableNack: Bool = true,
        enableAsrc: Bool = true,
        targetAudioJitterMs: UInt32 = 15
    ) {
        self.role = role
        let dirURL = identityDirectory ?? Self.defaultIdentityDirectory()
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let box = NativeSessionCallbackBox(self)
        let boxRef = Unmanaged.passRetained(box)
        var cfg = QkConfig(
            udp_port: udpPort,
            fec_parity_pct: fecParityPct,
            enable_nack: enableNack,
            enable_asrc: enableAsrc,
            target_audio_jitter_ms: targetAudioJitterMs
        )
        let cbs = QkCallbacks(
            ctx: boxRef.toOpaque(),
            on_event: qkNativeOnEvent,
            on_video: qkNativeOnVideo,
            on_audio: qkNativeOnAudio,
            on_control: qkNativeOnControl
        )
        guard let eng = dirURL.path.withCString({ ptr in
            qk_engine_create(role, ptr, &cfg, cbs)
        }) else {
            box.owner = nil
            boxRef.release()
            return nil
        }

        self.engine = eng
        self.callbackBoxRef = boxRef

        var fpBuf = [CChar](repeating: 0, count: 128)
        if qk_get_identity_fingerprint(eng, &fpBuf, fpBuf.count) == 0 {
            self.fingerprint = String(cString: fpBuf)
        }
    }

    deinit {
        destroy()
    }

    static func defaultIdentityDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("local.zhou.qingkong/identity", isDirectory: true)
    }

    static func makePairURI(
        ip: String,
        port: UInt16,
        fingerprint: String,
        secret: String,
        directConnect: Bool,
        webFallbackURL: String? = nil
    ) -> String {
        var comps = URLComponents()
        comps.scheme = "qingkong"
        comps.host = "pair"
        var items = [
            URLQueryItem(name: "ip", value: ip),
            URLQueryItem(name: "port", value: String(port)),
            URLQueryItem(name: "fp", value: fingerprint),
            URLQueryItem(name: "direct", value: directConnect ? "1" : "0")
        ]
        if !directConnect && !secret.isEmpty {
            items.append(URLQueryItem(name: "code", value: secret))
        }
        if let webFallbackURL, !webFallbackURL.isEmpty {
            items.append(URLQueryItem(name: "web", value: webFallbackURL))
        }
        comps.queryItems = items
        return comps.string ?? "qingkong://pair?ip=\(ip)&port=\(port)&fp=\(fingerprint)"
    }

    func destroy() {
        lock.lock()
        let eng = engine
        let boxRef = callbackBoxRef
        engine = nil
        callbackBoxRef = nil
        activeSessionID = 0
        boundPort = 0
        lock.unlock()

        if let eng {
            qk_host_stop(eng)
            qk_engine_destroy(eng)
        }
        if let boxRef {
            boxRef.takeUnretainedValue().owner = nil
            boxRef.release()
        }
    }

    @discardableResult
    func startHost(bindIP: String = "0.0.0.0", secret: String, allowDirectConnect: Bool) -> UInt16? {
        lock.lock()
        guard let eng = engine else { lock.unlock(); return nil }
        lock.unlock()

        var outPort: UInt16 = 0
        let rc = bindIP.withCString { ipPtr in
            secret.withCString { secPtr in
                qk_host_start(eng, ipPtr, secPtr, allowDirectConnect, &outPort)
            }
        }
        guard rc == 0 else {
            logger.error("qk_host_start failed with rc=\(rc)")
            return nil
        }
        lock.lock()
        boundPort = outPort
        lock.unlock()
        logger.notice("QKTP native host listening on \(bindIP, privacy: .public):\(outPort) fp=\(self.fingerprint.prefix(12), privacy: .public)")
        return outPort
    }

    func stopHost() {
        lock.lock()
        let eng = engine
        activeSessionID = 0
        boundPort = 0
        lock.unlock()
        if let eng {
            qk_host_stop(eng)
        }
    }

    func connectClient(hostIP: String, port: UInt16, secret: String, expectedFingerprint: String? = nil) -> UInt32? {
        lock.lock()
        guard let eng = engine else { lock.unlock(); return nil }
        lock.unlock()

        var sid: UInt32 = 0
        let rc: Int32 = hostIP.withCString { ipPtr in
            secret.withCString { secPtr in
                if let fp = expectedFingerprint, !fp.isEmpty {
                    return fp.withCString { fpPtr in
                        qk_client_connect(eng, ipPtr, port, secPtr, fpPtr, &sid)
                    }
                } else {
                    return qk_client_connect(eng, ipPtr, port, secPtr, nil, &sid)
                }
            }
        }
        guard rc == 0 else { return nil }
        lock.lock()
        activeSessionID = sid
        lock.unlock()
        return sid
    }

    func closeSession(_ sessionID: UInt32) {
        lock.lock()
        let eng = engine
        if activeSessionID == sessionID { activeSessionID = 0 }
        lock.unlock()
        if let eng {
            qk_session_close(eng, sessionID)
        }
    }

    @discardableResult
    func sendVideo(
        sessionID: UInt32? = nil,
        codec: UInt8,
        isKey: Bool,
        ptsUs: UInt64,
        data: UnsafePointer<UInt8>,
        len: Int
    ) -> Int32 {
        lock.lock()
        guard let eng = engine else { lock.unlock(); return -1 }
        let sid = sessionID ?? activeSessionID
        lock.unlock()
        guard sid != 0 else { return -2 }
        return qk_send_video(eng, sid, codec, isKey, ptsUs, data, len)
    }

    @discardableResult
    func sendVideo(sessionID: UInt32? = nil, codec: UInt8, isKey: Bool, ptsUs: UInt64, data: Data) -> Int32 {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            return sendVideo(sessionID: sessionID, codec: codec, isKey: isKey, ptsUs: ptsUs, data: base, len: raw.count)
        }
    }

    @discardableResult
    func sendAudioPCM(
        sessionID: UInt32? = nil,
        isUplinkMic: Bool = false,
        ptsUs: UInt64,
        pcm: UnsafePointer<Float>,
        frames: Int
    ) -> Int32 {
        lock.lock()
        guard let eng = engine else { lock.unlock(); return -1 }
        let sid = sessionID ?? activeSessionID
        lock.unlock()
        guard sid != 0 else { return -2 }
        return qk_send_audio_pcm(eng, sid, isUplinkMic, ptsUs, pcm, frames)
    }

    @discardableResult
    func sendPacket(sessionID: UInt32? = nil, channel: QktpChannel, data: Data) -> Int32 {
        lock.lock()
        guard let eng = engine else { lock.unlock(); return -1 }
        let sid = sessionID ?? activeSessionID
        lock.unlock()
        guard sid != 0 else { return -2 }
        return data.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress
            return qk_send_packet(eng, sid, channel.rawValue, base, raw.count)
        }
    }

    @discardableResult
    func sendControlJSON(_ object: [String: Any], to sessionID: UInt32? = nil) -> Int32 {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return -1 }
        return sendPacket(sessionID: sessionID, channel: .controlJson, data: data)
    }

    @discardableResult
    func sendDetailPNG(_ pngData: Data, sequence: Int32, to sessionID: UInt32? = nil) -> Int32 {
        var payload = Data(capacity: 4 + pngData.count)
        var beSeq = UInt32(bitPattern: sequence).bigEndian
        withUnsafeBytes(of: &beSeq) { payload.append(contentsOf: $0) }
        payload.append(pngData)
        return sendPacket(sessionID: sessionID, channel: .detailPng, data: payload)
    }

    @discardableResult
    func sendFile(fileURL: URL, to sessionID: UInt32? = nil) -> Int32 {
        guard let fileData = try? Data(contentsOf: fileURL), fileData.count <= 256 * 1024 * 1024 else { return -1 }
        let header = "QKFILE\n\(fileURL.lastPathComponent)\n\(fileData.count)\n"
        var payload = Data(header.utf8)
        payload.append(fileData)
        return sendPacket(sessionID: sessionID, channel: .fileTransfer, data: payload)
    }

    func getStats(sessionID: UInt32? = nil) -> QkStats? {
        lock.lock()
        guard let eng = engine else { lock.unlock(); return nil }
        let sid = sessionID ?? activeSessionID
        lock.unlock()
        guard sid != 0 else { return nil }
        var stats = QkStats()
        return qk_get_stats(eng, sid, &stats) == 0 ? stats : nil
    }

    fileprivate func handleEvent(sessionID: UInt32, event: QkEventType, detail: String, value: UInt64) {
        switch event {
        case QK_EVENT_CONNECTED:
            lock.lock()
            activeSessionID = sessionID
            lock.unlock()
            onConnected?(sessionID, detail)
        case QK_EVENT_DISCONNECTED:
            lock.lock()
            if activeSessionID == sessionID { activeSessionID = 0 }
            lock.unlock()
            onDisconnected?(sessionID, detail)
        case QK_EVENT_PEER_VERIFY_TOFU:
            onPeerVerifyTOFU?(sessionID, detail)
        case QK_EVENT_KEYFRAME_REQUESTED:
            onKeyframeRequested?(sessionID)
        case QK_EVENT_BITRATE_ADAPT:
            onBitrateAdapt?(sessionID, value)
        case QK_EVENT_ERROR:
            onError?(sessionID, detail)
        default:
            break
        }
    }

    fileprivate func handleVideo(sessionID: UInt32, codec: UInt8, isKey: Bool, ptsUs: UInt64, data: Data) {
        onVideoReceived?(sessionID, codec, isKey, ptsUs, data)
    }

    fileprivate func handleAudio(sessionID: UInt32, isUplinkMic: Bool, ptsUs: UInt64, pcm: UnsafePointer<Float>, frames: Int) {
        if isUplinkMic {
            onUplinkMicPCM?(sessionID, ptsUs, pcm, frames)
        }
    }

    fileprivate func handleControl(sessionID: UInt32, channelType: UInt8, data: Data) {
        guard let ch = QktpChannel(rawValue: channelType) else { return }
        switch ch {
        case .inputEvent:
            onInputPacket?(sessionID, data)
        case .controlJson:
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let kind = obj["t"] as? String else { return }
            onControlJSON?(sessionID, kind, obj)
        case .fileTransfer:
            handleIncomingFileTransfer(sessionID: sessionID, data: data)
        default:
            break
        }
    }

    private func handleIncomingFileTransfer(sessionID: UInt32, data: Data) {
        guard let inbox = inboxDirectory else { return }
        let prefix = Data("QKFILE\n".utf8)
        guard data.starts(with: prefix) else { return }
        let rest = data.dropFirst(prefix.count)
        guard let nl1 = rest.firstIndex(of: 0x0A) else { return }
        let nameRaw = String(data: rest[..<nl1], encoding: .utf8) ?? "received.bin"
        let afterName = rest[rest.index(after: nl1)...]
        guard let nl2 = afterName.firstIndex(of: 0x0A),
              let declaredSize = Int(String(data: afterName[..<nl2], encoding: .utf8) ?? "") else { return }
        let body = Data(afterName[afterName.index(after: nl2)...])
        guard declaredSize >= 0 && body.count >= declaredSize else { return }
        let safeName = URL(fileURLWithPath: nameRaw).lastPathComponent
        guard !safeName.isEmpty, safeName != ".", safeName != ".." else { return }
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let dest = inbox.appendingPathComponent(safeName)
        do {
            try body.prefix(declaredSize).write(to: dest, options: .atomic)
            onFileReceived?(sessionID, safeName)
        } catch {
            logger.error("Failed to write received file \(safeName, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }
}
