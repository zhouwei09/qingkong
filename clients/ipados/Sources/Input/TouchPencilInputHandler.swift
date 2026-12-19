import Foundation
import SwiftUI
import UIKit
import CoreHaptics

// MARK: - Input Mode & Pure Normalization Helpers

public enum TouchInteractionMode: String, CaseIterable, Sendable {
    case directTouch = "direct"
    case trackpadCursor = "cursor"
}

public enum InputNormalizer {
    /// Normalizes a view-space point using the current `ViewportTransform`.
    public static func normalizePoint(_ point: CGPoint, transform: ViewportTransform) -> (x: Float, y: Float) {
        let pt = transform.normalizedRemotePoint(from: point)
        return (Float(pt.x), Float(pt.y))
    }

    /// Converts UIKit `altitudeAngle` (radians, 0 = flat, pi/2 = perpendicular) and
    /// `azimuthAngle` (radians) into signed tiltX / tiltY degrees in [-90, 90] and integer degrees.
    public static func stylusTilt(
        altitudeRadians: CGFloat,
        azimuthRadians: CGFloat
    ) -> (tiltX: Int8, tiltY: Int8, azimuthDeg: Int16, altitudeDeg: Int16) {
        let clampedAlt = max(0.0, min(.pi * 0.5, altitudeRadians))
        let tiltAngleDeg = (Double.pi * 0.5 - Double(clampedAlt)) * (180.0 / Double.pi)
        let rawX = Int((tiltAngleDeg * cos(Double(azimuthRadians))).rounded())
        let rawY = Int((tiltAngleDeg * sin(Double(azimuthRadians))).rounded())
        let tx = Int8(max(-90, min(90, rawX)))
        let ty = Int8(max(-90, min(90, rawY)))
        let azDeg = Int16(max(-360, min(360, Int((Double(azimuthRadians) * 180.0 / Double.pi).rounded()))))
        let altDeg = Int16(max(0, min(90, Int((Double(clampedAlt) * 180.0 / Double.pi).rounded()))))
        return (tx, ty, azDeg, altDeg)
    }

    /// Normalizes Apple Pencil force into 1...1000 per-mille units.
    public static func stylusPressurePerMille(force: CGFloat, maximumForce: CGFloat) -> UInt16 {
        guard maximumForce > 0.001, force.isFinite else { return 500 }
        let ratio = max(0.0, min(1.0, force / maximumForce))
        return UInt16(max(1, min(1000, Int((ratio * 1000.0).rounded()))))
    }

    /// Maps UIKeyboardHIDUsage to cross-platform Virtual Key (Windows VK_* compatible) + extended flag.
    public static func hidKeyToVirtualKey(_ usage: UIKeyboardHIDUsage) -> (vkey: UInt16, scancode: UInt8, extended: Bool)? {
        switch usage {
        case .keyboardReturnOrEnter, .keypadEnter:
            return (0x0D, 0x1C, usage == .keypadEnter)
        case .keyboardEscape:
            return (0x1B, 0x01, false)
        case .keyboardDeleteOrBackspace:
            return (0x08, 0x0E, false)
        case .keyboardDeleteForward:
            return (0x2E, 0x53, true)
        case .keyboardTab:
            return (0x09, 0x0F, false)
        case .keyboardSpacebar:
            return (0x20, 0x39, false)
        case .keyboardLeftArrow:
            return (0x25, 0x4B, true)
        case .keyboardUpArrow:
            return (0x26, 0x48, true)
        case .keyboardRightArrow:
            return (0x27, 0x4D, true)
        case .keyboardDownArrow:
            return (0x28, 0x50, true)
        case .keyboardHome:
            return (0x24, 0x47, true)
        case .keyboardEnd:
            return (0x23, 0x4F, true)
        case .keyboardPageUp:
            return (0x21, 0x49, true)
        case .keyboardPageDown:
            return (0x22, 0x51, true)
        case .keyboardInsert:
            return (0x2D, 0x52, true)
        case .keyboardLeftShift, .keyboardRightShift:
            return (0x10, 0x2A, usage == .keyboardRightShift)
        case .keyboardLeftControl, .keyboardRightControl:
            return (0x11, 0x1D, usage == .keyboardRightControl)
        case .keyboardLeftAlt, .keyboardRightAlt:
            return (0x12, 0x38, usage == .keyboardRightAlt)
        case .keyboardLeftGUI, .keyboardRightGUI:
            return (0x5B, 0x5B, true)
        default:
            break
        }

        let raw = usage.rawValue
        // HID A..Z (0x04..0x1D) -> VK_A..VK_Z (0x41..0x5A) + PS/2 Set-1 Make Scancodes
        if raw >= UIKeyboardHIDUsage.keyboardA.rawValue && raw <= UIKeyboardHIDUsage.keyboardZ.rawValue {
            let offset = Int(raw - UIKeyboardHIDUsage.keyboardA.rawValue)
            let set1Letters: [UInt8] = [
                0x1E, 0x30, 0x2E, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, // A..I
                0x24, 0x25, 0x26, 0x32, 0x31, 0x18, 0x19, 0x10, 0x13, // J..R
                0x1F, 0x14, 0x16, 0x2F, 0x11, 0x2D, 0x15, 0x2C        // S..Z
            ]
            return (0x41 + UInt16(offset), set1Letters[offset], false)
        }
        // HID 1..9 (0x1E..0x26) -> VK_1..VK_9 (0x31..0x39), Set-1 0x02..0x0A
        if raw >= UIKeyboardHIDUsage.keyboard1.rawValue && raw <= UIKeyboardHIDUsage.keyboard9.rawValue {
            let offset = UInt16(raw - UIKeyboardHIDUsage.keyboard1.rawValue)
            return (0x31 + offset, UInt8(0x02 + offset), false)
        }
        // HID 0 (0x27) -> VK_0 (0x30), Set-1 0x0B
        if raw == UIKeyboardHIDUsage.keyboard0.rawValue {
            return (0x30, 0x0B, false)
        }
        // F1..F12 (0x3A..0x45) -> VK_F1..VK_F12 (0x70..0x7B), Set-1 F1..F10=0x3B..0x44, F11=0x57, F12=0x58
        if raw >= UIKeyboardHIDUsage.keyboardF1.rawValue && raw <= UIKeyboardHIDUsage.keyboardF12.rawValue {
            let offset = Int(raw - UIKeyboardHIDUsage.keyboardF1.rawValue)
            let set1Fn: [UInt8] = [
                0x3B, 0x3C, 0x3D, 0x3E, 0x3F, 0x40, 0x41, 0x42, 0x43, 0x44, 0x57, 0x58
            ]
            return (0x70 + UInt16(offset), set1Fn[offset], false)
        }

        switch usage {
        case .keyboardHyphen: return (0xBD, 0x0C, false)
        case .keyboardEqualSign: return (0xBB, 0x0D, false)
        case .keyboardOpenBracket: return (0xDB, 0x1A, false)
        case .keyboardCloseBracket: return (0xDD, 0x1B, false)
        case .keyboardBackslash: return (0xDC, 0x2B, false)
        case .keyboardSemicolon: return (0xBA, 0x27, false)
        case .keyboardQuote: return (0xDE, 0x28, false)
        case .keyboardGraveAccentAndTilde: return (0xC0, 0x29, false)
        case .keyboardComma: return (0xBC, 0x33, false)
        case .keyboardPeriod: return (0xBE, 0x34, false)
        case .keyboardSlash: return (0xBF, 0x35, false)
        default: return nil
        }
    }

    public static func modifierMask(from flags: UIKeyModifierFlags) -> UInt8 {
        var mask: UInt8 = 0
        if flags.contains(.shift) { mask |= 0x02 }
        if flags.contains(.control) { mask |= 0x04 }
        if flags.contains(.alternate) { mask |= 0x08 }
        if flags.contains(.command) { mask |= 0x10 }
        return mask
    }
}

// MARK: - UIKit Touch / Apple Pencil / Pointer / Keyboard Surface

public final class RemoteInputUIView: UIView, UIGestureRecognizerDelegate {
    public var onInputEvent: ((InputEventPayload) -> Void)?
    public weak var displayController: MetalDisplayController?
    public var interactionMode: TouchInteractionMode = .directTouch

    private var activeTouchIds: [ObjectIdentifier: UInt32] = [:]
    private var nextPointerId: UInt32 = 1
    private var activeIndirectButton: InputMouseButton?
    private var pinchBaseZoom: CGFloat = 1.0
    private var panLastTranslation: CGPoint = .zero
    private var hapticEngine: CHHapticEngine?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        isUserInteractionEnabled = true

        setupHaptics()
        setupGestureRecognizers()
    }

    public override var canBecomeFirstResponder: Bool { true }

    private func setupHaptics() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        hapticEngine = try? CHHapticEngine()
        try? hapticEngine?.start()
    }

    private func triggerLightHaptic() {
        guard let hapticEngine else { return }
        let intensity = CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.35)
        let sharpness = CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.6)
        let event = CHHapticEvent(eventType: .hapticTransient, parameters: [intensity, sharpness], relativeTime: 0)
        if let pattern = try? CHHapticPattern(events: [event], parameters: []),
           let player = try? hapticEngine.makePlayer(with: pattern) {
            try? player.start(atTime: 0)
        }
    }

    private func setupGestureRecognizers() {
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        addGestureRecognizer(hover)

        let scrollPan = UIPanGestureRecognizer(target: self, action: #selector(handleScrollOrTwoFingerPan(_:)))
        scrollPan.allowedScrollTypesMask = .all
        scrollPan.minimumNumberOfTouches = 2
        scrollPan.maximumNumberOfTouches = 2
        scrollPan.delegate = self
        addGestureRecognizer(scrollPan)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    private func currentTransform() -> ViewportTransform {
        var t = displayController?.currentTransformSnapshot() ?? ViewportTransform()
        if bounds.width > 0 && bounds.height > 0 {
            t.viewSize = bounds.size
        }
        return t
    }

    private func pointerId(for touch: UITouch) -> UInt32 {
        let key = ObjectIdentifier(touch)
        if let existing = activeTouchIds[key] {
            return existing
        }
        let id = nextPointerId
        nextPointerId &+= 1
        if nextPointerId == 0 { nextPointerId = 1 }
        activeTouchIds[key] = id
        return id
    }

    // MARK: - Pointer Hover & Trackpad Scroll / Pinch Zoom

    @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
        guard gesture.state == .began || gesture.state == .changed else { return }
        let pt = gesture.location(in: self)
        let (nx, ny) = InputNormalizer.normalizePoint(pt, transform: currentTransform())
        onInputEvent?(.mouseMove(x: nx, y: ny))
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard let displayController else { return }
        switch gesture.state {
        case .began:
            pinchBaseZoom = displayController.currentTransformSnapshot().zoomScale
        case .changed:
            let newZoom = pinchBaseZoom * gesture.scale
            displayController.updateViewport(viewSize: bounds.size, zoomScale: newZoom)
        default:
            break
        }
    }

    @objc private func handleScrollOrTwoFingerPan(_ gesture: UIPanGestureRecognizer) {
        // Distinguish discrete/continuous trackpad scroll wheel vs two-finger viewport pan when zoomed
        let loc = gesture.location(in: self)
        let (nx, ny) = InputNormalizer.normalizePoint(loc, transform: currentTransform())

        if gesture.numberOfTouches == 0 {
            // Trackpad/mouse scroll event (no touch contacts)
            if gesture.state == .changed {
                let trans = gesture.translation(in: self)
                let dx = Int16(max(-32000, min(32000, Int((trans.x * 2.0).rounded()))))
                let dy = Int16(max(-32000, min(32000, Int((trans.y * 2.0).rounded()))))
                gesture.setTranslation(.zero, in: self)
                if dx != 0 || dy != 0 {
                    onInputEvent?(.mouseWheel(x: nx, y: ny, dx: dx, dy: dy))
                }
            }
            return
        }

        guard let displayController else { return }
        let snapshot = displayController.currentTransformSnapshot()
        if snapshot.zoomScale > 1.02 {
            switch gesture.state {
            case .began:
                panLastTranslation = gesture.translation(in: self)
            case .changed:
                let cur = gesture.translation(in: self)
                let deltaX = cur.x - panLastTranslation.x
                let deltaY = cur.y - panLastTranslation.y
                panLastTranslation = cur
                let updatedPan = CGSize(
                    width: snapshot.panOffset.width + deltaX,
                    height: snapshot.panOffset.height + deltaY
                )
                displayController.updateViewport(viewSize: bounds.size, panOffset: updatedPan)
            default:
                break
            }
        } else if gesture.state == .changed {
            let trans = gesture.translation(in: self)
            let dx = Int16(max(-32000, min(32000, Int((trans.x * 1.5).rounded()))))
            let dy = Int16(max(-32000, min(32000, Int((trans.y * 1.5).rounded()))))
            gesture.setTranslation(.zero, in: self)
            if dx != 0 || dy != 0 {
                onInputEvent?(.mouseWheel(x: nx, y: ny, dx: dx, dy: dy))
            }
        }
    }

    // MARK: - Direct Touch, Apple Pencil & Indirect Pointer Clicks

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if !isFirstResponder {
            _ = becomeFirstResponder()
        }
        let transform = currentTransform()
        for touch in touches {
            if touch.type == .indirectPointer {
                let pt = touch.location(in: self)
                let (nx, ny) = InputNormalizer.normalizePoint(pt, transform: transform)
                let btn: InputMouseButton = (event?.buttonMask.contains(.secondary) == true) ? .right : .left
                activeIndirectButton = btn
                onInputEvent?(.mouseButton(x: nx, y: ny, button: btn, down: true))
                triggerLightHaptic()
                continue
            }

            if interactionMode == .trackpadCursor && touch.type == .direct {
                let pt = touch.location(in: self)
                let (nx, ny) = InputNormalizer.normalizePoint(pt, transform: transform)
                if touches.count >= 2 {
                    onInputEvent?(.mouseButton(x: nx, y: ny, button: .right, down: true))
                    onInputEvent?(.mouseButton(x: nx, y: ny, button: .right, down: false))
                } else {
                    onInputEvent?(.mouseButton(x: nx, y: ny, button: .left, down: true))
                }
                continue
            }

            emitTouchEvent(touch, phase: .down, transform: transform)
            if touch.type == .pencil {
                triggerLightHaptic()
            }
        }
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let transform = currentTransform()
        for touch in touches {
            if touch.type == .indirectPointer || (interactionMode == .trackpadCursor && touch.type == .direct) {
                let pt = touch.location(in: self)
                let (nx, ny) = InputNormalizer.normalizePoint(pt, transform: transform)
                onInputEvent?(.mouseMove(x: nx, y: ny))
                continue
            }

            if let coalesced = event?.coalescedTouches(for: touch), !coalesced.isEmpty {
                for subTouch in coalesced {
                    emitTouchEvent(subTouch, phase: .move, transform: transform)
                }
            } else {
                emitTouchEvent(touch, phase: .move, transform: transform)
            }
        }
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let transform = currentTransform()
        for touch in touches {
            if touch.type == .indirectPointer {
                let pt = touch.location(in: self)
                let (nx, ny) = InputNormalizer.normalizePoint(pt, transform: transform)
                let btn = activeIndirectButton ?? .left
                activeIndirectButton = nil
                onInputEvent?(.mouseButton(x: nx, y: ny, button: btn, down: false))
                continue
            }

            if interactionMode == .trackpadCursor && touch.type == .direct {
                let pt = touch.location(in: self)
                let (nx, ny) = InputNormalizer.normalizePoint(pt, transform: transform)
                onInputEvent?(.mouseButton(x: nx, y: ny, button: .left, down: false))
                continue
            }

            emitTouchEvent(touch, phase: .up, transform: transform)
            activeTouchIds.removeValue(forKey: ObjectIdentifier(touch))
        }
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        let transform = currentTransform()
        for touch in touches {
            if touch.type == .indirectPointer {
                if let btn = activeIndirectButton {
                    let pt = touch.location(in: self)
                    let (nx, ny) = InputNormalizer.normalizePoint(pt, transform: transform)
                    onInputEvent?(.mouseButton(x: nx, y: ny, button: btn, down: false))
                    activeIndirectButton = nil
                }
                continue
            }

            if interactionMode == .trackpadCursor && touch.type == .direct {
                let pt = touch.location(in: self)
                let (nx, ny) = InputNormalizer.normalizePoint(pt, transform: transform)
                onInputEvent?(.mouseButton(x: nx, y: ny, button: .left, down: false))
                continue
            }

            emitTouchEvent(touch, phase: .cancel, transform: transform)
            activeTouchIds.removeValue(forKey: ObjectIdentifier(touch))
        }
    }

    private func emitTouchEvent(_ touch: UITouch, phase: TouchPhaseCode, transform: ViewportTransform) {
        let pt = touch.preciseLocation(in: self)
        let (nx, ny) = InputNormalizer.normalizePoint(pt, transform: transform)
        let pid = pointerId(for: touch)
        let isPencil = (touch.type == .pencil)

        let pressure: UInt16
        let tiltX: Int8
        let tiltY: Int8
        let azDeg: Int16?
        let altDeg: Int16?

        if isPencil {
            pressure = InputNormalizer.stylusPressurePerMille(
                force: touch.force,
                maximumForce: touch.maximumPossibleForce
            )
            let tilt = InputNormalizer.stylusTilt(
                altitudeRadians: touch.altitudeAngle,
                azimuthRadians: touch.azimuthAngle(in: self)
            )
            tiltX = tilt.tiltX
            tiltY = tilt.tiltY
            azDeg = tilt.azimuthDeg
            altDeg = tilt.altitudeDeg
        } else {
            pressure = (phase == .up || phase == .cancel) ? 0 : 500
            tiltX = 0
            tiltY = 0
            azDeg = nil
            altDeg = nil
        }

        onInputEvent?(
            .touchPoint(
                pointerId: pid,
                phase: phase,
                isStylus: isPencil,
                pressurePerMille: pressure,
                x: nx,
                y: ny,
                tiltX: tiltX,
                tiltY: tiltY,
                azimuthDeg: azDeg,
                altitudeDeg: altDeg
            )
        )
    }

    // MARK: - External Hardware Keyboard

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let key = press.key, handleUIKey(key, down: true) {
                handled = true
            }
        }
        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    public override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let key = press.key, handleUIKey(key, down: false) {
                handled = true
            }
        }
        if !handled {
            super.pressesEnded(presses, with: event)
        }
    }

    public override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            if let key = press.key {
                _ = handleUIKey(key, down: false)
            }
        }
        super.pressesCancelled(presses, with: event)
    }

    private func handleUIKey(_ key: UIKey, down: Bool) -> Bool {
        let mods = InputNormalizer.modifierMask(from: key.modifierFlags)
        let hasShortcutMods = !key.modifierFlags.intersection([.command, .control, .alternate]).isEmpty

        if !hasShortcutMods,
           down,
           key.characters.unicodeScalars.count == 1,
           let scalar = key.characters.unicodeScalars.first,
           scalar.value >= 0x20,
           scalar.value <= 0xFFFF {
            let code = UInt16(scalar.value)
            onInputEvent?(.unicodeChar(utf16: code, down: true))
            onInputEvent?(.unicodeChar(utf16: code, down: false))
            return true
        }

        if let mapped = InputNormalizer.hidKeyToVirtualKey(key.keyCode) {
            onInputEvent?(
                .keyEvent(
                    vkey: mapped.vkey,
                    scancode: mapped.scancode,
                    down: down,
                    modifiers: mods,
                    extended: mapped.extended
                )
            )
            return true
        }
        return false
    }
}

// MARK: - SwiftUI Wrapper

public struct TouchPencilInputView: UIViewRepresentable {
    public let displayController: MetalDisplayController
    public var interactionMode: TouchInteractionMode
    public let onInputEvent: (InputEventPayload) -> Void

    public init(
        displayController: MetalDisplayController,
        interactionMode: TouchInteractionMode = .directTouch,
        onInputEvent: @escaping (InputEventPayload) -> Void
    ) {
        self.displayController = displayController
        self.interactionMode = interactionMode
        self.onInputEvent = onInputEvent
    }

    public func makeUIView(context: Context) -> RemoteInputUIView {
        let view = RemoteInputUIView()
        view.displayController = displayController
        view.interactionMode = interactionMode
        view.onInputEvent = onInputEvent
        return view
    }

    public func updateUIView(_ uiView: RemoteInputUIView, context: Context) {
        uiView.displayController = displayController
        uiView.interactionMode = interactionMode
        uiView.onInputEvent = onInputEvent
    }
}
