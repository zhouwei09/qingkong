import Foundation
import CQingKongCore

// MARK: - QKTP Channel & Codec Constants

public enum QktpChannel {
    public static let handshake: UInt8 = 0x01
    public static let keepalive: UInt8 = 0x02
    public static let videoSlice: UInt8 = 0x10
    public static let videoFecParity: UInt8 = 0x11
    public static let videoNack: UInt8 = 0x12
    public static let audioDownlink: UInt8 = 0x20
    public static let audioUplink: UInt8 = 0x21
    public static let inputEvent: UInt8 = 0x30
    public static let controlJson: UInt8 = 0x40
    public static let reliableAck: UInt8 = 0x41
    public static let detailPng: UInt8 = 0x50
    public static let fileTransfer: UInt8 = 0x60
}

public enum QkVideoCodec: UInt8, Sendable {
    case h264 = 1
    case hevc = 2
}

public enum QkSessionRole: Int32, Sendable {
    case host = 1
    case client = 2
}

public enum QkSessionEvent: Int32, Sendable {
    case connected = 1
    case disconnected = 2
    case peerVerifyTofu = 3
    case keyframeRequested = 4
    case bitrateAdapt = 5
    case error = 6
}

public struct QkSessionStats: Equatable, Sendable {
    public let rttUs: UInt64
    public let lossPpm: UInt32
    public let fecRecovered: UInt32
    public let nackSent: UInt32
    public let asrcPpm: Int32
    public let txBytes: UInt64
    public let rxBytes: UInt64

    public var rttMs: Double { Double(rttUs) / 1000.0 }
    public var lossPercent: Double { Double(lossPpm) / 10_000.0 }
}

public struct QkEngineConfig: Sendable {
    public var udpPort: UInt16
    public var fecParityPct: UInt8
    public var enableNack: Bool
    public var enableAsrc: Bool
    public var targetAudioJitterMs: UInt32

    public init(
        udpPort: UInt16 = 0,
        fecParityPct: UInt8 = 15,
        enableNack: Bool = true,
        enableAsrc: Bool = true,
        targetAudioJitterMs: UInt32 = 24
    ) {
        self.udpPort = udpPort
        self.fecParityPct = fecParityPct
        self.enableNack = enableNack
        self.enableAsrc = enableAsrc
        self.targetAudioJitterMs = targetAudioJitterMs
    }

    var cValue: QkConfig {
        QkConfig(
            udp_port: udpPort,
            fec_parity_pct: fecParityPct,
            enable_nack: enableNack,
            enable_asrc: enableAsrc,
            target_audio_jitter_ms: targetAudioJitterMs
        )
    }
}

// MARK: - Pairing URI Parser

public struct PairingURI: Equatable, Sendable {
    public let host: String
    public let port: UInt16
    public let secret: String
    public let fingerprint: String
    public let hostName: String?
    public let allowDirect: Bool
    public let webFallbackURL: String?

    public init(
        host: String,
        port: UInt16,
        secret: String = "",
        fingerprint: String = "",
        hostName: String? = nil,
        allowDirect: Bool = false,
        webFallbackURL: String? = nil
    ) {
        self.host = host
        self.port = port
        self.secret = secret
        self.fingerprint = fingerprint
        self.hostName = hostName
        self.allowDirect = allowDirect
        self.webFallbackURL = webFallbackURL
    }

    /// Parses:
    /// - `qingkong://pair?ip=192.168.1.10&port=8966&fp=deadbeef...&direct=0&code=ABC...&web=...` (Mac Host / Rust format)
    /// - `qingkong://pair?host=192.168.1.10&port=8966&secret=ABC...&fp=deadbeef...&name=Mac&direct=1`
    /// - `qingkong://192.168.1.10:8966?secret=...&fp=...`
    /// - `qk://192.168.1.10:8966?secret=...&fp=...`
    /// - `192.168.1.10:8966` or `[::1]:8966`
    public static func parse(_ raw: String) -> PairingURI? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized: String
        if trimmed.contains("://") {
            normalized = trimmed
        } else {
            normalized = "qk://\(trimmed)"
        }

        guard let components = URLComponents(string: normalized),
              let scheme = components.scheme?.lowercased(),
              scheme == "qingkong" || scheme == "qk" else {
            return nil
        }

        var queryMap: [String: String] = [:]
        for item in components.queryItems ?? [] {
            if let value = item.value {
                queryMap[item.name.lowercased()] = value
            }
        }

        let resolvedHost: String
        let resolvedPort: UInt16

        if components.host?.lowercased() == "pair" {
            guard let h = (queryMap["ip"] ?? queryMap["host"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !h.isEmpty else {
                return nil
            }
            guard let portStr = queryMap["port"],
                  let pInt = Int(portStr),
                  (1...65535).contains(pInt) else {
                return nil
            }
            resolvedHost = h
            resolvedPort = UInt16(pInt)
        } else {
            guard let h = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !h.isEmpty else {
                return nil
            }
            if let pInt = components.port {
                guard (1...65535).contains(pInt) else { return nil }
                resolvedPort = UInt16(pInt)
            } else if let portStr = queryMap["port"],
                      let pInt = Int(portStr),
                      (1...65535).contains(pInt) {
                resolvedPort = UInt16(pInt)
            } else {
                return nil
            }
            resolvedHost = h
        }

        let secret = queryMap["code"] ?? queryMap["secret"] ?? queryMap["s"] ?? ""
        let fp = (queryMap["fp"] ?? queryMap["fingerprint"] ?? "").lowercased()
        let name = queryMap["name"]
        let directRaw = (queryMap["direct"] ?? "0").lowercased()
        let direct = directRaw == "1" || directRaw == "true" || directRaw == "yes"
        let web = queryMap["web"].flatMap { $0.isEmpty ? nil : $0 }

        return PairingURI(
            host: resolvedHost,
            port: resolvedPort,
            secret: secret,
            fingerprint: fp,
            hostName: name,
            allowDirect: direct,
            webFallbackURL: web
        )
    }

    public func toURIString() -> String {
        var components = URLComponents()
        components.scheme = "qingkong"
        components.host = "pair"
        var items = [
            URLQueryItem(name: "host", value: host),
            URLQueryItem(name: "port", value: String(port))
        ]
        if !secret.isEmpty {
            items.append(URLQueryItem(name: "secret", value: secret))
        }
        if !fingerprint.isEmpty {
            items.append(URLQueryItem(name: "fp", value: fingerprint))
        }
        if let hostName, !hostName.isEmpty {
            items.append(URLQueryItem(name: "name", value: hostName))
        }
        if allowDirect {
            items.append(URLQueryItem(name: "direct", value: "1"))
        }
        if let webFallbackURL, !webFallbackURL.isEmpty {
            items.append(URLQueryItem(name: "web", value: webFallbackURL))
        }
        components.queryItems = items
        return components.string ?? "qingkong://pair?host=\(host)&port=\(port)"
    }
}

// MARK: - TOFU Fingerprint Pinning Store

public final class TofuTrustStore: @unchecked Sendable {
    private let lock = NSLock()
    private let fileURL: URL?
    private var pins: [String: String] = [:] // host -> lowercase SHA-256 fingerprint hex

    public init(identityDir: URL? = nil) {
        if let identityDir {
            self.fileURL = identityDir.appendingPathComponent("ios_tofu_pins.json")
        } else {
            self.fileURL = nil
        }
        loadFromDisk()
    }

    public func expectedFingerprint(for host: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return pins[host.lowercased()]
    }

    public func pin(host: String, fingerprintHex: String) {
        let normHost = host.lowercased()
        let normFp = fingerprintHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normHost.isEmpty, !normFp.isEmpty else { return }
        lock.lock()
        pins[normHost] = normFp
        let snapshot = pins
        lock.unlock()
        saveToDisk(snapshot)
    }

    public func removePin(for host: String) {
        let normHost = host.lowercased()
        lock.lock()
        pins.removeValue(forKey: normHost)
        let snapshot = pins
        lock.unlock()
        saveToDisk(snapshot)
    }

    public func allPins() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return pins
    }

    private func loadFromDisk() {
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return
        }
        lock.lock()
        pins = decoded
        lock.unlock()
    }

    private func saveToDisk(_ snapshot: [String: String]) {
        guard let fileURL else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

// MARK: - QKTP 0x30 InputEvent Binary Serializer / Decoder

public enum InputEventKind: UInt8, Sendable {
    case mouseMove = 1
    case mouseButton = 2
    case mouseWheel = 3
    case mouseRelative = 4
    case keyEvent = 5
    case unicodeChar = 6
    case touchPoint = 7
}

public enum TouchPhaseCode: UInt8, Sendable {
    case down = 0
    case move = 1
    case up = 2
    case cancel = 3
}

public enum InputMouseButton: UInt8, Sendable {
    case left = 0
    case right = 1
    case middle = 2
}

public enum InputEventPayload: Equatable, Sendable {
    case mouseMove(x: Float, y: Float)
    case mouseButton(x: Float, y: Float, button: InputMouseButton, down: Bool)
    case mouseWheel(x: Float, y: Float, dx: Int16, dy: Int16)
    case mouseRelative(dx: Int16, dy: Int16)
    case keyEvent(vkey: UInt16, scancode: UInt8, down: Bool, modifiers: UInt8, extended: Bool)
    case unicodeChar(utf16: UInt16, down: Bool)
    case touchPoint(
        pointerId: UInt32,
        phase: TouchPhaseCode,
        isStylus: Bool,
        pressurePerMille: UInt16,
        x: Float,
        y: Float,
        tiltX: Int8,
        tiltY: Int8,
        azimuthDeg: Int16? = nil,
        altitudeDeg: Int16? = nil
    )
}

public struct InputPacket: Equatable, Sendable {
    public static let wireVersion: UInt8 = 1
    public static let flagExtendedKey: UInt16 = 0x0001
    public static let flagStylusAngles: UInt16 = 0x0002

    public let version: UInt8
    public let flags: UInt16
    public let seq: UInt32
    public let payload: InputEventPayload

    public init(version: UInt8 = Self.wireVersion, flags: UInt16 = 0, seq: UInt32, payload: InputEventPayload) {
        self.version = version
        self.flags = flags
        self.seq = seq
        self.payload = payload
    }
}

public enum InputEventCodec {
    public static func encode(_ payload: InputEventPayload, seq: UInt32) -> Data {
        var flags: UInt16 = 0
        var kind: InputEventKind
        switch payload {
        case .mouseMove:
            kind = .mouseMove
        case .mouseButton:
            kind = .mouseButton
        case .mouseWheel:
            kind = .mouseWheel
        case .mouseRelative:
            kind = .mouseRelative
        case .keyEvent(_, _, _, _, let extended):
            kind = .keyEvent
            if extended { flags |= InputPacket.flagExtendedKey }
        case .unicodeChar:
            kind = .unicodeChar
        case .touchPoint(_, _, _, _, _, _, _, _, let az, let alt):
            kind = .touchPoint
            if az != nil || alt != nil { flags |= InputPacket.flagStylusAngles }
        }

        var data = Data(capacity: 32)
        // 8-byte wire header: [ver: u8][kind: u8][flags: u16 BE][seq: u32 BE]
        data.append(InputPacket.wireVersion)
        data.append(kind.rawValue)
        appendUInt16BE(&data, flags)
        appendUInt32BE(&data, seq)

        switch payload {
        case .mouseMove(let x, let y):
            appendFloat32BE(&data, clamp01(x))
            appendFloat32BE(&data, clamp01(y))

        case .mouseButton(let x, let y, let button, let down):
            appendFloat32BE(&data, clamp01(x))
            appendFloat32BE(&data, clamp01(y))
            data.append(button.rawValue)
            data.append(down ? 1 : 0)

        case .mouseWheel(let x, let y, let dx, let dy):
            appendFloat32BE(&data, clamp01(x))
            appendFloat32BE(&data, clamp01(y))
            appendInt16BE(&data, dx)
            appendInt16BE(&data, dy)

        case .mouseRelative(let dx, let dy):
            appendInt16BE(&data, dx)
            appendInt16BE(&data, dy)

        case .keyEvent(let vkey, let scancode, let down, let modifiers, _):
            appendUInt16BE(&data, vkey)
            data.append(scancode)
            data.append(down ? 1 : 0)
            data.append(modifiers)

        case .unicodeChar(let utf16, let down):
            appendUInt16BE(&data, utf16)
            data.append(down ? 1 : 0)

        case .touchPoint(
            let pointerId,
            let phase,
            let isStylus,
            let pressurePerMille,
            let x,
            let y,
            let tiltX,
            let tiltY,
            let azimuthDeg,
            let altitudeDeg
        ):
            appendUInt32BE(&data, pointerId)
            data.append(phase.rawValue)
            data.append(isStylus ? 1 : 0)
            appendUInt16BE(&data, pressurePerMille)
            appendFloat32BE(&data, clamp01(x))
            appendFloat32BE(&data, clamp01(y))
            data.append(UInt8(bitPattern: tiltX))
            data.append(UInt8(bitPattern: tiltY))
            if azimuthDeg != nil || altitudeDeg != nil {
                appendInt16BE(&data, azimuthDeg ?? 0)
                appendInt16BE(&data, altitudeDeg ?? 90)
            }
        }

        return data
    }

    public static func decode(_ data: Data) -> InputPacket? {
        guard data.count >= 8 else { return nil }
        return data.withUnsafeBytes { raw in
            let ver = raw[0]
            guard ver == InputPacket.wireVersion else { return nil }
            guard let kind = InputEventKind(rawValue: raw[1]) else { return nil }
            let flags = readUInt16BE(raw, at: 2)
            let seq = readUInt32BE(raw, at: 4)
            let plen = raw.count - 8

            let payload: InputEventPayload
            switch kind {
            case .mouseMove:
                guard plen >= 8 else { return nil }
                payload = .mouseMove(
                    x: readFloat32BE(raw, at: 8),
                    y: readFloat32BE(raw, at: 12)
                )
            case .mouseButton:
                guard plen >= 10,
                      let btn = InputMouseButton(rawValue: raw[16]) else { return nil }
                payload = .mouseButton(
                    x: readFloat32BE(raw, at: 8),
                    y: readFloat32BE(raw, at: 12),
                    button: btn,
                    down: raw[17] != 0
                )
            case .mouseWheel:
                guard plen >= 12 else { return nil }
                payload = .mouseWheel(
                    x: readFloat32BE(raw, at: 8),
                    y: readFloat32BE(raw, at: 12),
                    dx: readInt16BE(raw, at: 16),
                    dy: readInt16BE(raw, at: 18)
                )
            case .mouseRelative:
                guard plen >= 4 else { return nil }
                payload = .mouseRelative(
                    dx: readInt16BE(raw, at: 8),
                    dy: readInt16BE(raw, at: 10)
                )
            case .keyEvent:
                guard plen >= 5 else { return nil }
                let vkey = readUInt16BE(raw, at: 8)
                let scancode = raw[10]
                let down = raw[11] != 0
                let mods = raw[12]
                let extended = (flags & InputPacket.flagExtendedKey) != 0 || (mods & 0x01) != 0
                payload = .keyEvent(
                    vkey: vkey,
                    scancode: scancode,
                    down: down,
                    modifiers: mods,
                    extended: extended
                )
            case .unicodeChar:
                guard plen >= 3 else { return nil }
                payload = .unicodeChar(
                    utf16: readUInt16BE(raw, at: 8),
                    down: raw[10] != 0
                )
            case .touchPoint:
                guard plen >= 18,
                      let phase = TouchPhaseCode(rawValue: raw[12]) else { return nil }
                let pid = readUInt32BE(raw, at: 8)
                let isStylus = raw[13] != 0
                let pressure = readUInt16BE(raw, at: 14)
                let x = readFloat32BE(raw, at: 16)
                let y = readFloat32BE(raw, at: 20)
                let tiltX = Int8(bitPattern: raw[24])
                let tiltY = Int8(bitPattern: raw[25])
                let az: Int16?
                let alt: Int16?
                if plen >= 22 && (flags & InputPacket.flagStylusAngles) != 0 {
                    az = readInt16BE(raw, at: 26)
                    alt = readInt16BE(raw, at: 28)
                } else {
                    az = nil
                    alt = nil
                }
                payload = .touchPoint(
                    pointerId: pid,
                    phase: phase,
                    isStylus: isStylus,
                    pressurePerMille: pressure,
                    x: x,
                    y: y,
                    tiltX: tiltX,
                    tiltY: tiltY,
                    azimuthDeg: az,
                    altitudeDeg: alt
                )
            }

            return InputPacket(version: ver, flags: flags, seq: seq, payload: payload)
        }
    }

    @inline(__always) private static func clamp01(_ v: Float) -> Float {
        v.isFinite ? min(1.0, max(0.0, v)) : 0.0
    }

    @inline(__always) private static func appendUInt16BE(_ data: inout Data, _ v: UInt16) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    @inline(__always) private static func appendInt16BE(_ data: inout Data, _ v: Int16) {
        appendUInt16BE(&data, UInt16(bitPattern: v))
    }

    @inline(__always) private static func appendUInt32BE(_ data: inout Data, _ v: UInt32) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    @inline(__always) private static func appendFloat32BE(_ data: inout Data, _ v: Float) {
        appendUInt32BE(&data, v.bitPattern)
    }

    @inline(__always) private static func readUInt16BE(_ buf: UnsafeRawBufferPointer, at offset: Int) -> UInt16 {
        (UInt16(buf[offset]) << 8) | UInt16(buf[offset + 1])
    }

    @inline(__always) private static func readInt16BE(_ buf: UnsafeRawBufferPointer, at offset: Int) -> Int16 {
        Int16(bitPattern: readUInt16BE(buf, at: offset))
    }

    @inline(__always) private static func readUInt32BE(_ buf: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        (UInt32(buf[offset]) << 24)
            | (UInt32(buf[offset + 1]) << 16)
            | (UInt32(buf[offset + 2]) << 8)
            | UInt32(buf[offset + 3])
    }

    @inline(__always) private static func readFloat32BE(_ buf: UnsafeRawBufferPointer, at offset: Int) -> Float {
        Float(bitPattern: readUInt32BE(buf, at: offset))
    }
}

// MARK: - CoreSession FFI Wrapper

public struct TofuChallenge: Equatable, Sendable {
    public let sessionId: UInt32
    public let host: String
    public let fingerprintHex: String
}

public final class CoreSession: @unchecked Sendable {
    public typealias EventHandler = @Sendable (UInt32, QkSessionEvent, String, UInt64) -> Void
    public typealias VideoHandler = @Sendable (UInt32, UInt8, Bool, UInt64, Data) -> Void
    public typealias AudioHandler = @Sendable (UInt32, Bool, UInt64, UnsafeBufferPointer<Float>) -> Void
    public typealias ControlHandler = @Sendable (UInt32, UInt8, Data) -> Void
    public typealias TofuVerifyHandler = @Sendable (TofuChallenge) -> Void

    private var engine: OpaquePointer?
    private let stateLock = NSLock()
    private var _activeSessionId: UInt32 = 0
    private var _currentPeerHost: String = ""
    private var _inputSeq: UInt32 = 1
    private var _destroyed = false

    public let role: QkSessionRole
    public let trustStore: TofuTrustStore

    public var onEvent: EventHandler?
    public var onVideoFrame: VideoHandler?
    public var onAudioPcm: AudioHandler?
    public var onControlPacket: ControlHandler?
    public var onTofuVerify: TofuVerifyHandler?

    public var isValid: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return engine != nil && !_destroyed
    }

    public var activeSessionId: UInt32 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _activeSessionId
    }

    public init(
        role: QkSessionRole = .client,
        identityDir: URL? = nil,
        config: QkEngineConfig = QkEngineConfig()
    ) {
        self.role = role
        self.trustStore = TofuTrustStore(identityDir: identityDir)

        var cCfg = config.cValue
        let ctxPtr = Unmanaged.passUnretained(self).toOpaque()
        let callbacks = QkCallbacks(
            ctx: ctxPtr,
            on_event: CoreSession.cOnEvent,
            on_video: CoreSession.cOnVideo,
            on_audio: CoreSession.cOnAudio,
            on_control: CoreSession.cOnControl
        )
        let dirPath = identityDir?.path ?? ""
        let cRole = QkRole(rawValue: UInt32(role.rawValue))
        self.engine = dirPath.withCString { cDir in
            qk_engine_create(cRole, cDir, &cCfg, callbacks)
        }
    }

    deinit {
        destroy()
    }

    public func destroy() {
        let eng: OpaquePointer?
        stateLock.lock()
        if _destroyed {
            stateLock.unlock()
            return
        }
        _destroyed = true
        eng = engine
        engine = nil
        _activeSessionId = 0
        stateLock.unlock()

        if let eng {
            qk_engine_destroy(eng)
        }
    }

    public func identityFingerprint() -> String {
        stateLock.lock()
        let eng = _destroyed ? nil : engine
        stateLock.unlock()
        guard let eng else { return "" }

        var buf = [CChar](repeating: 0, count: 128)
        let rc = qk_get_identity_fingerprint(eng, &buf, buf.count)
        guard rc == 0 else { return "" }
        return String(cString: buf)
    }

    @discardableResult
    public func hostStart(
        bindIP: String = "0.0.0.0",
        secret: String = "",
        allowDirectConnect: Bool = true
    ) -> UInt16? {
        stateLock.lock()
        let eng = _destroyed ? nil : engine
        stateLock.unlock()
        guard let eng else { return nil }

        var outPort: UInt16 = 0
        let rc = bindIP.withCString { cBind in
            secret.withCString { cSecret in
                qk_host_start(eng, cBind, cSecret, allowDirectConnect, &outPort)
            }
        }
        return rc == 0 ? outPort : nil
    }

    public func hostStop() {
        stateLock.lock()
        let eng = _destroyed ? nil : engine
        stateLock.unlock()
        guard let eng else { return }
        qk_host_stop(eng)
    }

    /// Connects to a peer host. Returns session ID (>0) on success, or nil on error.
    @discardableResult
    public func connect(uri: PairingURI) -> UInt32? {
        stateLock.lock()
        let eng = _destroyed ? nil : engine
        _currentPeerHost = uri.host
        stateLock.unlock()
        guard let eng else { return nil }

        let pinnedFp = trustStore.expectedFingerprint(for: uri.host) ?? ""
        let expectedFp = !uri.fingerprint.isEmpty ? uri.fingerprint : pinnedFp

        var sid: UInt32 = 0
        let rc: Int32 = uri.host.withCString { cHost in
            uri.secret.withCString { cSecret in
                expectedFp.withCString { cFp in
                    qk_client_connect(eng, cHost, uri.port, cSecret, cFp, &sid)
                }
            }
        }
        guard rc == 0 && sid > 0 else { return nil }

        stateLock.lock()
        _activeSessionId = sid
        stateLock.unlock()
        return sid
    }

    public func acceptTofuFingerprint(sessionId: UInt32, host: String, fingerprintHex: String) {
        trustStore.pin(host: host, fingerprintHex: fingerprintHex)
        // Confirm session remains open
        _ = sessionId
    }

    public func rejectTofuFingerprint(sessionId: UInt32, host: String) {
        trustStore.removePin(for: host)
        closeSession(sessionId)
    }

    public func closeSession(_ sessionId: UInt32? = nil) {
        stateLock.lock()
        let eng = _destroyed ? nil : engine
        let sid = sessionId ?? _activeSessionId
        if sid == _activeSessionId {
            _activeSessionId = 0
        }
        stateLock.unlock()
        guard let eng, sid > 0 else { return }
        qk_session_close(eng, sid)
    }

    @discardableResult
    public func sendVideo(
        sessionId: UInt32? = nil,
        codec: QkVideoCodec,
        isKey: Bool,
        ptsUs: UInt64,
        data: Data
    ) -> Bool {
        stateLock.lock()
        let eng = _destroyed ? nil : engine
        let sid = sessionId ?? _activeSessionId
        stateLock.unlock()
        guard let eng, sid > 0 else { return false }

        return data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self).baseAddress
            return qk_send_video(eng, sid, codec.rawValue, isKey, ptsUs, ptr, raw.count) == 0
        }
    }

    @discardableResult
    public func sendAudioPcm(
        sessionId: UInt32? = nil,
        isUplinkMic: Bool = true,
        ptsUs: UInt64,
        interleavedStereoPcm: UnsafeBufferPointer<Float>,
        frames: Int
    ) -> Bool {
        stateLock.lock()
        let eng = _destroyed ? nil : engine
        let sid = sessionId ?? _activeSessionId
        stateLock.unlock()
        guard let eng, sid > 0, let base = interleavedStereoPcm.baseAddress, frames > 0 else {
            return false
        }
        return qk_send_audio_pcm(eng, sid, isUplinkMic, ptsUs, base, frames) == 0
    }

    @discardableResult
    public func sendPacket(
        sessionId: UInt32? = nil,
        channelType: UInt8,
        data: Data
    ) -> Bool {
        stateLock.lock()
        let eng = _destroyed ? nil : engine
        let sid = sessionId ?? _activeSessionId
        stateLock.unlock()
        guard let eng, sid > 0 else { return false }

        return data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self).baseAddress
            return qk_send_packet(eng, sid, channelType, ptr, raw.count) == 0
        }
    }

    @discardableResult
    public func sendInputEvent(_ payload: InputEventPayload, sessionId: UInt32? = nil) -> Bool {
        stateLock.lock()
        let seq = _inputSeq
        _inputSeq &+= 1
        if _inputSeq == 0 { _inputSeq = 1 }
        stateLock.unlock()
        let bytes = InputEventCodec.encode(payload, seq: seq)
        return sendPacket(sessionId: sessionId, channelType: QktpChannel.inputEvent, data: bytes)
    }

    @discardableResult
    public func sendControlJson(_ jsonObject: [String: Any], sessionId: UInt32? = nil) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: jsonObject) else {
            return false
        }
        return sendPacket(sessionId: sessionId, channelType: QktpChannel.controlJson, data: data)
    }

    public func getStats(sessionId: UInt32? = nil) -> QkSessionStats? {
        stateLock.lock()
        let eng = _destroyed ? nil : engine
        let sid = sessionId ?? _activeSessionId
        stateLock.unlock()
        guard let eng, sid > 0 else { return nil }

        var rawStats = QkStats()
        let rc = qk_get_stats(eng, sid, &rawStats)
        guard rc == 0 else { return nil }
        return QkSessionStats(
            rttUs: rawStats.rtt_us,
            lossPpm: rawStats.loss_ppm,
            fecRecovered: rawStats.fec_recovered,
            nackSent: rawStats.nack_sent,
            asrcPpm: rawStats.asrc_ppm,
            txBytes: rawStats.tx_bytes,
            rxBytes: rawStats.rx_bytes
        )
    }

    // MARK: - C-ABI Trampolines

    private static let cOnEvent: QkEventCallback = { ctx, sessionId, eventRaw, detailPtr, value in
        guard let ctx else { return }
        let session = Unmanaged<CoreSession>.fromOpaque(ctx).takeUnretainedValue()
        let detail = detailPtr.map { String(cString: $0) } ?? ""
        let ev = QkSessionEvent(rawValue: Int32(bitPattern: eventRaw.rawValue)) ?? .error

        session.stateLock.lock()
        if session._destroyed {
            session.stateLock.unlock()
            return
        }
        if ev == .connected {
            session._activeSessionId = sessionId
        } else if ev == .disconnected && session._activeSessionId == sessionId {
            session._activeSessionId = 0
        }
        let host = session._currentPeerHost
        let eventCb = session.onEvent
        let tofuCb = session.onTofuVerify
        session.stateLock.unlock()

        if ev == .peerVerifyTofu && !detail.isEmpty {
            if let existing = session.trustStore.expectedFingerprint(for: host), existing == detail.lowercased() {
                // Already pinned to identical key
            } else {
                tofuCb?(TofuChallenge(sessionId: sessionId, host: host, fingerprintHex: detail))
            }
        }
        eventCb?(sessionId, ev, detail, value)
    }

    private static let cOnVideo: QkVideoFrameCallback = { ctx, sessionId, codec, isKey, ptsUs, dataPtr, len in
        guard let ctx else { return }
        let session = Unmanaged<CoreSession>.fromOpaque(ctx).takeUnretainedValue()
        session.stateLock.lock()
        let destroyed = session._destroyed
        let cb = session.onVideoFrame
        session.stateLock.unlock()
        guard !destroyed, let cb else { return }

        let copy: Data
        if let dataPtr, len > 0 {
            copy = Data(bytes: dataPtr, count: len)
        } else {
            copy = Data()
        }
        cb(sessionId, codec, isKey, ptsUs, copy)
    }

    private static let cOnAudio: QkAudioPcmCallback = { ctx, sessionId, isUplinkMic, ptsUs, pcmPtr, frames in
        guard let ctx else { return }
        let session = Unmanaged<CoreSession>.fromOpaque(ctx).takeUnretainedValue()
        session.stateLock.lock()
        let destroyed = session._destroyed
        let cb = session.onAudioPcm
        session.stateLock.unlock()
        guard !destroyed, let cb, let pcmPtr, frames > 0 else { return }

        let buf = UnsafeBufferPointer(start: pcmPtr, count: frames * 2)
        cb(sessionId, isUplinkMic, ptsUs, buf)
    }

    private static let cOnControl: QkControlCallback = { ctx, sessionId, channelType, dataPtr, len in
        guard let ctx else { return }
        let session = Unmanaged<CoreSession>.fromOpaque(ctx).takeUnretainedValue()
        session.stateLock.lock()
        let destroyed = session._destroyed
        let cb = session.onControlPacket
        session.stateLock.unlock()
        guard !destroyed, let cb else { return }

        let copy: Data
        if let dataPtr, len > 0 {
            copy = Data(bytes: dataPtr, count: len)
        } else {
            copy = Data()
        }
        cb(sessionId, channelType, copy)
    }
}
