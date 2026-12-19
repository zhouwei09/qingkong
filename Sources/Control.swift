import AppKit

enum RemoteInput {
    static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }
    static func point(_ m: [String: Any], in box: CGRect) -> CGPoint? {
        guard let x = number(m["x"]), let y = number(m["y"]), (0...1).contains(x), (0...1).contains(y), box.width >= 1, box.height >= 1 else { return nil }
        return CGPoint(x: box.minX + x * (box.width - 1), y: box.minY + y * (box.height - 1))
    }
    static func wheel(_ value: Any?) -> Int32? { number(value).map { Int32(min(800, max(-800, $0.rounded()))) } }
    static func validFlags(_ m: [String: Any]) -> Bool {
        ["cmd", "shift", "ctrl", "alt", "right"].allSatisfy { m[$0] == nil || ((m[$0] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false) }
    }
}

final class Control {
    static let injectedEventTag: Int64 = 0x514B_494E
    private var pressed: CGMouseButton?, lastPoint = CGPoint.zero, lastTap = CGPoint.zero, lastClick = 0.0, clicks = 1
    private var lastMoveSeq: UInt32 = 0, hasMoveSeq = false
    private var targetDisplay = CGMainDisplayID(), cachedBounds = CGRect.zero, cachedBoundsAt = -Double.infinity
    private var cachedTrusted = false, cachedTrustedAt = -Double.infinity
    private let trustOverride: Bool?
    private let dryRunEvents: Bool
    private let doubleClickInterval = NSEvent.doubleClickInterval, source = CGEventSource(stateID: .hidSystemState)

    init(trustOverride: Bool? = nil, dryRunEvents: Bool = false) {
        self.trustOverride = trustOverride
        self.dryRunEvents = dryRunEvents
    }

    var targetDisplayID: CGDirectDisplayID { targetDisplay }
    var isDisplayCacheValid: Bool { cachedBoundsAt.isFinite }

    func setDisplay(_ id: CGDirectDisplayID) { targetDisplay = id == kCGNullDirectDisplay ? CGMainDisplayID() : id; invalidateDisplayCache() }
    func setTargetDisplay(_ id: CGDirectDisplayID) { setDisplay(id) }
    func invalidateDisplayCache() { cachedBoundsAt = -Double.infinity }
    private func isTrusted(_ now: TimeInterval) -> Bool {
        if let trustOverride { return trustOverride }
        if now - cachedTrustedAt < (cachedTrusted ? 1.0 : 0.25) { return cachedTrusted }
        cachedTrusted = AXIsProcessTrusted(); cachedTrustedAt = now; return cachedTrusted
    }
    private func displayBox(_ now: TimeInterval) -> CGRect {
        if now - cachedBoundsAt < 1.0 && cachedBounds.width >= 1 && cachedBounds.height >= 1 { return cachedBounds }
        var b = CGDisplayBounds(targetDisplay); if b.width < 1 || b.height < 1 { b = CGDisplayBounds(CGMainDisplayID()) }
        cachedBounds = b; cachedBoundsAt = now; return b
    }

    private static let keys: [String: CGKeyCode] = [
        "Enter":36,"Escape":53,"Tab":48,"Backspace":51,"Delete":117,"Space":49,"ArrowLeft":123,"ArrowRight":124,"ArrowDown":125,"ArrowUp":126,
        "Home":115,"End":119,"PageUp":116,"PageDown":121,"KeyA":0,"KeyS":1,"KeyD":2,"KeyF":3,"KeyH":4,"KeyG":5,"KeyZ":6,"KeyX":7,"KeyC":8,"KeyV":9,
        "KeyB":11,"KeyQ":12,"KeyW":13,"KeyE":14,"KeyR":15,"KeyY":16,"KeyT":17,"KeyO":31,"KeyU":32,"KeyI":34,"KeyP":35,"KeyL":37,"KeyJ":38,"KeyK":40,
        "KeyN":45,"KeyM":46,"Digit1":18,"Digit2":19,"Digit3":20,"Digit4":21,"Digit5":23,"Digit6":22,"Digit7":26,"Digit8":28,"Digit9":25,"Digit0":29,
        "Minus":27,"Equal":24,"BracketLeft":33,"BracketRight":30,"Semicolon":41,"Quote":39,"Backquote":50,"Comma":43,"Period":47,"Slash":44,"Backslash":42,
        "F1":122,"F2":120,"F3":99,"F4":118,"F5":96,"F6":97,"F7":98,"F8":100,"F9":101,"F10":109,"F11":103,"F12":111
    ]
    private static let dockActions: [String: (CFString, CGKeyCode, CGEventFlags)] = [
        "desktop": ("com.apple.showdesktop.awake" as CFString, 103, []),
        "mission": ("com.apple.expose.awake" as CFString, 126, .maskControl),
        "appWindows": ("com.apple.expose.front.awake" as CFString, 125, .maskControl)
    ]
    private static let sysKeys: [String: (CGKeyCode, CGEventFlags)] = [
        "spotlight": (49, .maskCommand), "switcher": (48, .maskCommand), "spaceLeft": (123, .maskControl), "spaceRight": (124, .maskControl),
        "screenshot": (23, [.maskCommand, .maskShift]), "closeWin": (13, .maskCommand), "minWin": (46, .maskCommand), "hideApp": (4, .maskCommand),
        "quitApp": (12, .maskCommand), "newTab": (17, .maskCommand), "inputSource": (49, .maskControl), "forceQuit": (53, [.maskCommand, .maskAlternate])
    ]
    private static let mediaKeys: [String: Int32] = ["volUp": 0, "volDown": 1, "volMute": 7]

    private func post(_ ev: CGEvent?) {
        ev?.setIntegerValueField(.eventSourceUserData, value: Self.injectedEventTag)
        if !dryRunEvents { ev?.post(tap: .cghidEventTap) }
    }
    private func mouse(_ type: CGEventType, _ p: CGPoint, _ b: CGMouseButton = .left) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: b) else { return }
        ev.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)); post(ev); lastPoint = p
    }
    private var activeTouchPointer: UInt32?

    func release() { mouseUp(); clicks = 1; lastClick = 0; lastMoveSeq = 0; hasMoveSeq = false; activeTouchPointer = nil; invalidateDisplayCache() }
    private func mouseUp() { if let pressed { mouse(pressed == .left ? .leftMouseUp : (pressed == .right ? .rightMouseUp : .otherMouseUp), lastPoint, pressed) }; pressed = nil }

    func currentDisplayBox() -> CGRect { displayBox(ProcessInfo.processInfo.systemUptime) }

    private static let vkToKeyCode: [UInt16: CGKeyCode] = [
        0x08: 51, 0x09: 48, 0x0D: 36, 0x1B: 53, 0x20: 49, 0x21: 116, 0x22: 121, 0x23: 119, 0x24: 115,
        0x25: 123, 0x26: 126, 0x27: 124, 0x28: 125, 0x2D: 114, 0x2E: 117,
        0x10: 56, 0x11: 59, 0x12: 58, 0x5B: 55, 0x5C: 55,
        0x30: 29, 0x31: 18, 0x32: 19, 0x33: 20, 0x34: 21, 0x35: 23, 0x36: 22, 0x37: 26, 0x38: 28, 0x39: 25,
        0x41: 0, 0x42: 11, 0x43: 8, 0x44: 2, 0x45: 14, 0x46: 3, 0x47: 5, 0x48: 4, 0x49: 34, 0x4A: 38,
        0x4B: 40, 0x4C: 37, 0x4D: 46, 0x4E: 45, 0x4F: 31, 0x50: 35, 0x51: 12, 0x52: 15, 0x53: 1, 0x54: 17,
        0x55: 32, 0x56: 9, 0x57: 13, 0x58: 7, 0x59: 16, 0x5A: 6,
        0x70: 122, 0x71: 120, 0x72: 99, 0x73: 118, 0x74: 96, 0x75: 97,
        0x76: 98, 0x77: 100, 0x78: 101, 0x79: 109, 0x7A: 103, 0x7B: 111,
        0xBA: 41, 0xBB: 24, 0xBC: 43, 0xBD: 27, 0xBE: 47, 0xBF: 44,
        0xC0: 50, 0xDB: 33, 0xDC: 42, 0xDD: 30, 0xDE: 39
    ]

    static func macKeyCode(forVirtualKey vkey: UInt16) -> CGKeyCode? {
        vkToKeyCode[vkey]
    }

    @discardableResult
    func handleBinaryInput(_ data: Data) -> Bool {
        guard data.count >= 8, data[data.startIndex] == 1 else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        guard isTrusted(now) else { return false }

        func u16(_ off: Int) -> UInt16 {
            let i = data.startIndex + off
            return (UInt16(data[i]) << 8) | UInt16(data[i + 1])
        }
        func i16(_ off: Int) -> Int16 { Int16(bitPattern: u16(off)) }
        func u32(_ off: Int) -> UInt32 {
            let i = data.startIndex + off
            return (UInt32(data[i]) << 24) | (UInt32(data[i + 1]) << 16) | (UInt32(data[i + 2]) << 8) | UInt32(data[i + 3])
        }
        func f32(_ off: Int) -> Double { Double(Float(bitPattern: u32(off))) }
        func mapPoint(_ nx: Double, _ ny: Double) -> CGPoint? {
            guard nx.isFinite, ny.isFinite, (0...1).contains(nx), (0...1).contains(ny) else { return nil }
            let box = displayBox(now)
            guard box.width >= 1, box.height >= 1 else { return nil }
            return CGPoint(x: box.minX + nx * (box.width - 1), y: box.minY + ny * (box.height - 1))
        }

        let kind = data[data.startIndex + 1]
        let seq = u32(4)
        switch kind {
        case 1: // MouseMove: [nx: f32][ny: f32]
            guard data.count >= 16, let p = mapPoint(f32(8), f32(12)) else { return false }
            if pressed == nil && hasMoveSeq && Int32(bitPattern: seq &- lastMoveSeq) <= 0 { return true }
            if !hasMoveSeq || Int32(bitPattern: seq &- lastMoveSeq) > 0 { lastMoveSeq = seq; hasMoveSeq = true }
            if let pressed {
                let dragType: CGEventType = pressed == .left ? .leftMouseDragged : (pressed == .right ? .rightMouseDragged : .otherMouseDragged)
                mouse(dragType, p, pressed)
            } else {
                mouse(.mouseMoved, p)
            }
            return true
        case 2: // MouseButton: [nx: f32][ny: f32][button: u8][down: u8]
            guard data.count >= 18, let p = mapPoint(f32(8), f32(12)) else { return false }
            let btnRaw = data[data.startIndex + 16]
            let down = data[data.startIndex + 17] != 0
            let btn: CGMouseButton = btnRaw == 1 ? .right : (btnRaw == 2 ? .center : .left)
            if down {
                mouseUp()
                clicks = (btn == .left && now - lastClick < doubleClickInterval && hypot(p.x - lastTap.x, p.y - lastTap.y) < 14) ? min(3, clicks + 1) : 1
                lastClick = btn == .left ? now : 0; lastTap = p; pressed = btn
                mouse(.mouseMoved, p)
                let downType: CGEventType = btn == .left ? .leftMouseDown : (btn == .right ? .rightMouseDown : .otherMouseDown)
                mouse(downType, p, btn)
            } else {
                let upType: CGEventType = btn == .left ? .leftMouseUp : (btn == .right ? .rightMouseUp : .otherMouseUp)
                mouse(upType, p, btn)
                if pressed == btn { pressed = nil }
            }
            return true
        case 3: // MouseWheel: [nx: f32][ny: f32][dx: i16][dy: i16]
            guard data.count >= 20, pressed == nil, let p = mapPoint(f32(8), f32(12)) else { return false }
            let dx = Int32(min(800, max(-800, Int(i16(16)))))
            let dy = Int32(min(800, max(-800, Int(i16(18)))))
            guard dx != 0 || dy != 0 else { return true }
            if hypot(p.x - lastPoint.x, p.y - lastPoint.y) >= 0.5 { mouse(.mouseMoved, p) }
            let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)
            e?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1); e?.location = p; post(e)
            return true
        case 4: // MouseRelative: [dx: i16][dy: i16]
            guard data.count >= 12 else { return false }
            let dx = Double(i16(8)), dy = Double(i16(10))
            let cur = CGEvent(source: nil)?.location ?? lastPoint
            let p = CGPoint(x: cur.x + dx, y: cur.y + dy)
            let evType: CGEventType = pressed == nil ? .mouseMoved : (pressed == .left ? .leftMouseDragged : .rightMouseDragged)
            mouse(evType, p, pressed ?? .left)
            return true
        case 5: // KeyEvent: [vkey: u16][scancode: u8][down: u8][mods: u8]
            guard data.count >= 13 else { return false }
            let vkey = u16(8)
            let down = data[data.startIndex + 11] != 0
            let mods = data[data.startIndex + 12]
            guard let code = Self.vkToKeyCode[vkey] else { return false }
            var flags: CGEventFlags = []
            if (mods & 0x02) != 0 { flags.insert(.maskShift) }
            if (mods & 0x04) != 0 { flags.insert(.maskControl) }
            if (mods & 0x08) != 0 { flags.insert(.maskAlternate) }
            if (mods & 0x10) != 0 { flags.insert(.maskCommand) }
            if let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) {
                e.flags = flags; post(e)
            }
            return true
        case 6: // UnicodeChar: [utf16: u16][down: u8]
            guard data.count >= 11 else { return false }
            var ch = u16(8)
            let down = data[data.startIndex + 10] != 0
            if let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) {
                e.flags = []; e.keyboardSetUnicodeString(stringLength: 1, unicodeString: &ch); post(e)
            }
            return true
        case 7: // TouchPoint: [pointer_id: u32][phase: u8][is_stylus: u8][pressure: u16][nx: f32][ny: f32]
            guard data.count >= 24, let p = mapPoint(f32(16), f32(20)) else { return false }
            let pid = u32(8), phase = data[data.startIndex + 12]
            if phase == 0 {
                if activeTouchPointer == nil {
                    activeTouchPointer = pid; mouseUp()
                    clicks = (now - lastClick < doubleClickInterval && hypot(p.x - lastTap.x, p.y - lastTap.y) < 14) ? min(3, clicks + 1) : 1
                    lastClick = now; lastTap = p; pressed = .left
                    mouse(.mouseMoved, p); mouse(.leftMouseDown, p, .left)
                }
            } else if phase == 1 {
                if activeTouchPointer == nil || activeTouchPointer == pid {
                    if activeTouchPointer == nil { activeTouchPointer = pid; pressed = .left }
                    mouse(.leftMouseDragged, p, .left)
                }
            } else if activeTouchPointer == pid || activeTouchPointer == nil {
                activeTouchPointer = nil
                mouse(.leftMouseUp, p, .left); pressed = nil
            }
            return true
        default:
            return false
        }
    }

    func handle(_ m: [String: Any], _ kind: String) {
        let now = ProcessInfo.processInfo.systemUptime
        guard isTrusted(now), RemoteInput.validFlags(m) else { if kind == "up" { release() }; return }
        if kind == "key" || kind == "text" { keyboard(m, kind); return }
        if kind == "sys", let a = m["action"] as? String { systemAction(a); return }
        guard let p = RemoteInput.point(m, in: displayBox(now)) else { if kind == "up" { release() }; return }
        if let rawSeq = RemoteInput.number(m["seq"]), rawSeq > 0 {
            let seq = UInt32(truncatingIfNeeded: Int64(rawSeq))
            if kind == "move" && pressed == nil && hasMoveSeq && Int32(bitPattern: seq &- lastMoveSeq) <= 0 { return }
            if !hasMoveSeq || Int32(bitPattern: seq &- lastMoveSeq) > 0 { lastMoveSeq = seq; hasMoveSeq = true }
        }
        switch kind {
        case "move", "up":
            if let pressed { mouse(pressed == .left ? .leftMouseDragged : .rightMouseDragged, p, pressed) } else if kind == "move" { mouse(.mouseMoved, p) }
            if kind == "up" { mouseUp() }
        case "down", "tap":
            mouseUp(); let right = m["right"] as? Bool == true
            clicks = !right && now - lastClick < doubleClickInterval && hypot(p.x - lastTap.x, p.y - lastTap.y) < 14 ? min(3, clicks + 1) : 1
            lastClick = right ? 0 : now; lastTap = p; pressed = right ? .right : .left
            mouse(.mouseMoved, p); mouse(right ? .rightMouseDown : .leftMouseDown, p, pressed!)
            if kind == "tap" { mouseUp() }
        case "wheel":
            guard pressed == nil, let dx = RemoteInput.wheel(m["dx"]), let dy = RemoteInput.wheel(m["dy"]), dx != 0 || dy != 0 else { return }
            if hypot(p.x - lastPoint.x, p.y - lastPoint.y) >= 0.5 { mouse(.mouseMoved, p) }
            let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)
            e?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1); e?.location = p; post(e)
        default: break
        }
    }

    private func keyboard(_ m: [String: Any], _ kind: String) {
        if kind == "key" {
            guard let code = Self.keys[m["code"] as? String ?? ""] else { return }
            var flags: CGEventFlags = []
            for (k, f) in [("cmd", CGEventFlags.maskCommand), ("shift", .maskShift), ("alt", .maskAlternate), ("ctrl", .maskControl)] where m[k] as? Bool == true { flags.insert(f) }
            tapKey(code, flags)
        } else if let text = m["text"] as? String {
            var chunk: [UInt16] = []
            func flush() {
                guard !chunk.isEmpty else { return }
                for down in [true, false] {
                    let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                    e?.flags = []; e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk); post(e)
                }
                chunk.removeAll()
            }
            for s in text.unicodeScalars.prefix(1024) { if chunk.count > 16 { flush() }; chunk.append(contentsOf: s.utf16) }
            flush()
        }
    }

    private static func loadSym<T>(_ paths: [String?], _ name: String, as type: T.Type) -> T? {
        paths.lazy.compactMap { dlopen($0, RTLD_LAZY).flatMap { dlsym($0, name) } }.first.map { unsafeBitCast($0, to: type) }
    }
    private typealias CoreDockFn = @convention(c) (CFString, UnsafeMutableRawPointer?) -> Int32
    private typealias LockScreenFn = @convention(c) () -> Void
    private static let coreDock = loadSym([nil, "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"], "CoreDockSendNotification", as: CoreDockFn.self)
    private static let sacLock = loadSym(["/System/Library/PrivateFrameworks/login.framework/Versions/A/login"], "SACLockScreenImmediate", as: LockScreenFn.self)

    static func lockScreen() {
        if let fn = sacLock { DispatchQueue.main.async { fn() }; return }
        guard AXIsProcessTrusted() else { return }
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] { let e = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: down); e?.flags = [.maskCommand, .maskControl]; e?.post(tap: .cghidEventTap) }
    }
    private func tapKey(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
        for down in [true, false] { let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down); e?.flags = flags; post(e) }
    }
    private func systemAction(_ a: String) {
        if a == "lock" { Self.lockScreen() }
        else if let (n, k, f) = Self.dockActions[a] { if Self.coreDock?(n, nil) != 0 { tapKey(k, f) } }
        else if let (k, f) = Self.sysKeys[a] { tapKey(k, f) }
        else if let mk = Self.mediaKeys[a] {
            DispatchQueue.main.async {
                for st in [0xA, 0xB] {
                    NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: .init(rawValue: UInt(st << 8)), timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: Int((mk << 16) | Int32(st << 8)), data2: -1)?.cgEvent?.post(tap: .cghidEventTap)
                }
            }
        }
    }
}
