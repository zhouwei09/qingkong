import AppKit
import CoreGraphics
import Foundation
import OSLog

enum VirtualDisplayMode: String, CaseIterable, Sendable {
    case mirror
    case extended
    case headlessPrimary

    var title: String {
        switch self {
        case .mirror: return "镜像模式"
        case .extended: return "扩展副屏"
        case .headlessPrimary: return "无头主屏"
        }
    }

    init(wireValue: String?) {
        switch wireValue?.lowercased() {
        case "extended": self = .extended
        case "headlessprimary", "headless": self = .headlessPrimary
        default: self = .mirror
        }
    }
}

func onlineDisplayIDs() -> [CGDirectDisplayID] {
    var list = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    return CGGetOnlineDisplayList(16, &list, &count) == .success ? Array(list.prefix(Int(count))) : []
}

@MainActor final class DisplayManager {
    static let shared = DisplayManager()
    private static let modeOpts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary

    private(set) var originalModes: [CGDirectDisplayID: CGDisplayMode] = [:]
    private(set) var originalOrigins: [CGDirectDisplayID: CGPoint] = [:]
    var onTopologyChanged: (() -> Void)?

    func onlinePhysicalIDs(excluding ex: CGDirectDisplayID = kCGNullDirectDisplay) -> [CGDirectDisplayID] {
        let ids = onlineDisplayIDs().filter { $0 != ex && CGDisplayBounds($0).width >= 100 }
        return ids.isEmpty ? [CGMainDisplayID()] : ids
    }

    func snapshotTopologyIfNeeded(excluding virtualID: CGDirectDisplayID = kCGNullDirectDisplay) {
        for id in onlinePhysicalIDs(excluding: virtualID) {
            if originalOrigins[id] == nil {
                originalOrigins[id] = CGDisplayBounds(id).origin
            }
            if originalModes[id] == nil, let mode = CGDisplayCopyDisplayMode(id) {
                originalModes[id] = mode
            }
        }
    }

    func describe(excluding ex: CGDirectDisplayID = kCGNullDirectDisplay, virtualMode: VirtualDisplayMode = .mirror) -> [[String: Any]] {
        let screens = NSScreen.screens
        let mainID = CGMainDisplayID()
        let physIDs = onlinePhysicalIDs(excluding: ex)
        var items: [[String: Any]] = physIDs.enumerated().map { idx, id in
            let name = screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
            }?.localizedName ?? "显示屏 \(idx + 1)"
            let cur = CGDisplayCopyDisplayMode(id)
            let curW = cur?.width ?? Int(CGDisplayBounds(id).width)
            let curH = cur?.height ?? Int(CGDisplayBounds(id).height)
            var best: [String: CGDisplayMode] = [:]
            for m in (CGDisplayCopyAllDisplayModes(id, Self.modeOpts) as? [CGDisplayMode]) ?? []
            where m.isUsableForDesktopGUI() && m.width >= 800 && m.height >= 600 {
                let k = "\(m.width)x\(m.height)_\(m.pixelWidth > m.width ? 1 : 0)"
                if best[k].map({ m.refreshRate > $0.refreshRate }) ?? true { best[k] = m }
            }
            let modes: [[String: Any]] = best.values.sorted {
                let ah = $0.pixelWidth > $0.width, bh = $1.pixelWidth > $1.width
                return ah != bh ? ah : ($0.width != $1.width ? $0.width > $1.width : $0.height > $1.height)
            }.prefix(28).map {
                ["w": $0.width, "h": $0.height, "hidpi": $0.pixelWidth > $0.width, "hz": Int($0.refreshRate.rounded())]
            }
            return [
                "id": Int(id),
                "name": name,
                "main": id == mainID,
                "virtual": false,
                "w": curW,
                "h": curH,
                "hidpi": (cur?.pixelWidth ?? curW) > curW,
                "custom": originalModes[id] != nil,
                "modes": modes
            ]
        }

        if ex != kCGNullDirectDisplay && onlineDisplayIDs().contains(ex) {
            let vb = CGDisplayBounds(ex)
            let cur = CGDisplayCopyDisplayMode(ex)
            items.append([
                "id": Int(ex),
                "name": "轻控虚拟屏 (\(virtualMode.title))",
                "main": ex == mainID,
                "virtual": true,
                "topology": virtualMode.rawValue,
                "w": cur?.width ?? Int(vb.width),
                "h": cur?.height ?? Int(vb.height),
                "hidpi": (cur?.pixelWidth ?? Int(vb.width)) > (cur?.width ?? Int(vb.width)),
                "custom": false,
                "modes": []
            ])
        }
        return items
    }

    func setMode(displayID: CGDirectDisplayID, width: Int, height: Int, hidpi: Bool) -> Bool {
        let id = displayID == kCGNullDirectDisplay ? CGMainDisplayID() : displayID
        guard let mode = ((CGDisplayCopyAllDisplayModes(id, Self.modeOpts) as? [CGDisplayMode]) ?? [])
            .filter({ $0.isUsableForDesktopGUI() && $0.width == width && $0.height == height && ($0.pixelWidth > $0.width) == hidpi })
            .max(by: { $0.refreshRate < $1.refreshRate }) else { return false }
        snapshotTopologyIfNeeded()
        guard CGDisplaySetDisplayMode(id, mode, nil) == .success else { return false }
        onTopologyChanged?()
        return true
    }

    @discardableResult func restore(displayID: CGDirectDisplayID) -> Bool {
        let id = displayID == kCGNullDirectDisplay ? CGMainDisplayID() : displayID
        let origin = originalOrigins.removeValue(forKey: id)
        let mode = originalModes.removeValue(forKey: id)
        var ok = false
        var cfg: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&cfg) == .success, let cfg {
            if let origin {
                _ = CGConfigureDisplayOrigin(cfg, id, Int32(origin.x.rounded()), Int32(origin.y.rounded()))
            }
            if let mode {
                _ = CGConfigureDisplayWithDisplayMode(cfg, id, mode, nil)
            }
            ok = (CGCompleteDisplayConfiguration(cfg, .forSession) == .success)
            if !ok { CGCancelDisplayConfiguration(cfg) }
        }
        if !ok, let mode {
            ok = (CGDisplaySetDisplayMode(id, mode, nil) == .success)
        }
        onTopologyChanged?()
        return ok
    }

    func restoreAll() {
        let savedModes = originalModes
        let savedOrigins = originalOrigins
        originalModes.removeAll()
        originalOrigins.removeAll()
        guard !savedModes.isEmpty || !savedOrigins.isEmpty else {
            onTopologyChanged?()
            return
        }

        let online = Set(onlineDisplayIDs())
        var cfg: CGDisplayConfigRef?
        var completed = false
        if CGBeginDisplayConfiguration(&cfg) == .success, let cfg {
            for id in Set(savedModes.keys).union(savedOrigins.keys) where online.contains(id) {
                if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay {
                    _ = CGConfigureDisplayMirrorOfDisplay(cfg, id, kCGNullDirectDisplay)
                }
                if let origin = savedOrigins[id] {
                    _ = CGConfigureDisplayOrigin(cfg, id, Int32(origin.x.rounded()), Int32(origin.y.rounded()))
                }
                if let mode = savedModes[id] {
                    _ = CGConfigureDisplayWithDisplayMode(cfg, id, mode, nil)
                }
            }
            completed = (CGCompleteDisplayConfiguration(cfg, .forSession) == .success)
            if !completed { CGCancelDisplayConfiguration(cfg) }
        }
        if !completed {
            for (id, mode) in savedModes where online.contains(id) {
                _ = CGDisplaySetDisplayMode(id, mode, nil)
            }
        }
        onTopologyChanged?()
    }
}

@MainActor final class PrivacyCurtain {
    private var windows: [NSWindow] = []
    private var monitors: [Any] = []
    private var screenObserver: NSObjectProtocol?
    var excludedDisplayID: CGDirectDisplayID = kCGNullDirectDisplay
    var onDismiss: (() -> Void)?

    func setVisible(_ v: Bool) { v ? show() : hide(notify: false) }

    private func buildWindows() {
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        for screen in NSScreen.screens {
            let sid = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? kCGNullDirectDisplay
            if excludedDisplayID != kCGNullDirectDisplay && sid == excludedDisplayID {
                continue
            }
            let win = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            win.setFrame(screen.frame, display: true)
            win.backgroundColor = NSColor(calibratedWhite: 0.03, alpha: 1)
            win.isOpaque = true
            win.level = .screenSaver
            win.ignoresMouseEvents = true
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let label = NSTextField(labelWithString: "轻控防窥屏已开启 · 断开远控或按 Esc 恢复")
            label.textColor = NSColor(calibratedWhite: 0.42, alpha: 1)
            label.font = .systemFont(ofSize: 16, weight: .medium)
            label.alignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            let box = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            box.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: box.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: box.centerYAnchor)
            ])
            win.contentView = box
            win.orderFrontRegardless()
            windows.append(win)
        }
    }

    private static func isPhysicalEsc(_ ev: NSEvent) -> Bool {
        ev.keyCode == 53 && ev.cgEvent?.getIntegerValueField(.eventSourceUserData) != Control.injectedEventTag
    }

    func show() {
        hide(notify: false)
        buildWindows()
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] ev in
            if Self.isPhysicalEsc(ev) { DispatchQueue.main.async { self?.hide(notify: true) } }
        }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] ev in
            if Self.isPhysicalEsc(ev) { DispatchQueue.main.async { self?.hide(notify: true) }; return nil }
            return ev
        }) { monitors.append(m) }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in if let self, !self.windows.isEmpty { self.buildWindows() } }
        }
    }

    func hide(notify: Bool = false) {
        let was = !windows.isEmpty
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver); self.screenObserver = nil }
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        if notify && was { onDismiss?() }
    }
}

@MainActor final class NativeDisplay {
    private let logger = Logger(subsystem: "local.zhou.qingkong", category: "Display")
    private let queue = DispatchQueue(label: "home.virtualdisplay", qos: .userInitiated)

    private static var serialCounter: UInt32 = 0
    private var virtualDisplay: Any?
    private var mirroredMain = kCGNullDirectDisplay
    private var savedPhysicalOrigins: [CGDirectDisplayID: CGPoint] = [:]
    private var savedPhysicalModes: [CGDirectDisplayID: CGDisplayMode] = [:]
    private var currentW = 0
    private var currentH = 0
    private var currentScale = 0
    private var currentFPS = 0
    private var generation: UInt64 = 0
    private var curtainActivatedByTopology = false

    private(set) var displayID = kCGNullDirectDisplay
    private(set) var activeMode: VirtualDisplayMode = .mirror
    private(set) var lastFailureReason = ""

    var onInvalidateControlCache: (() -> Void)?
    var onPrivacyCurtainRequest: ((Bool, CGDirectDisplayID) -> Void)?

    // Pure policy/layout helpers exposed for deterministic testing and internal reuse.
    static func shouldSkipForAspectRatio(mode: VirtualDisplayMode, physicalSize: CGSize, virtualRatio: Double) -> Bool {
        guard mode == .mirror else { return false }
        guard physicalSize.width > 0, physicalSize.height > 0, virtualRatio > 0 else { return false }
        let physRatio = Double(physicalSize.width / physicalSize.height)
        return abs(physRatio - virtualRatio) / physRatio < 0.03
    }

    static func computeExtendedOrigin(physicalBounds: [CGRect]) -> CGPoint {
        let maxX = physicalBounds.map(\.maxX).max() ?? 1920
        return CGPoint(x: maxX.rounded(), y: 0)
    }

    static func computeHeadlessPrimaryLayout(
        virtualSize: CGSize,
        physicalDisplays: [(id: CGDirectDisplayID, bounds: CGRect)]
    ) -> (virtualOrigin: CGPoint, physicalOrigins: [(id: CGDirectDisplayID, origin: CGPoint)]) {
        var nextX = max(1, virtualSize.width.rounded())
        var physMoves: [(id: CGDirectDisplayID, origin: CGPoint)] = []
        for entry in physicalDisplays {
            let b = entry.bounds
            // Offset any physical display currently at (0,0) or overlapping [0, virtualSize.width)
            let overlapsOrigin = (b.origin.x == 0 && b.origin.y == 0) || b.minX < nextX
            if overlapsOrigin {
                physMoves.append((entry.id, CGPoint(x: nextX, y: 0)))
                nextX += max(100, b.width.rounded())
            } else {
                physMoves.append((entry.id, b.origin))
                nextX = max(nextX, b.maxX.rounded())
            }
        }
        return (CGPoint.zero, physMoves)
    }

    private static func isOnline(_ id: CGDirectDisplayID) -> Bool {
        onlineDisplayIDs().contains(id) && CGDisplayBounds(id).width >= 100 && CGDisplayBounds(id).height >= 100
    }

    private static func withDisplayConfig(_ body: (CGDisplayConfigRef) -> CGError) -> Bool {
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg else { return false }
        guard body(cfg) == .success, CGCompleteDisplayConfiguration(cfg, .forSession) == .success else {
            CGCancelDisplayConfiguration(cfg)
            return false
        }
        return true
    }

    private func poll(gen: UInt64, attempts: Int, _ check: () -> Bool) async -> Bool {
        for _ in 0..<attempts {
            guard gen == generation else { return false }
            if check() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    private func snapshotPhysicalDisplays(excluding virtualID: CGDirectDisplayID) {
        DisplayManager.shared.snapshotTopologyIfNeeded(excluding: virtualID)
        for physID in onlineDisplayIDs() where physID != virtualID && CGDisplayBounds(physID).width >= 100 {
            if savedPhysicalOrigins[physID] == nil {
                savedPhysicalOrigins[physID] = CGDisplayBounds(physID).origin
            }
            if savedPhysicalModes[physID] == nil, let mode = CGDisplayCopyDisplayMode(physID) {
                savedPhysicalModes[physID] = mode
            }
        }
    }

    func ensure(
        viewW: Int,
        viewH: Int,
        dpr: Int,
        fps: Int,
        mode: VirtualDisplayMode = .mirror,
        enablePrivacyCurtain: Bool = false
    ) async -> CGDirectDisplayID? {
        generation &+= 1
        let gen = generation
        guard viewW >= 320, viewH >= 320 else { teardown(); return nil }

        let ptW = min(2560, max(640, (viewW / 2) * 2))
        let ptH = min(2560, max(480, (viewH / 2) * 2))
        let scale = (dpr >= 2 && max(ptW, ptH) * 2 <= 3840) ? 2 : 1
        let ratio = Double(ptW) / Double(ptH)

        // Only allow aspect-ratio skip in .mirror mode; .extended and .headlessPrimary ALWAYS create virtual display.
        if virtualDisplay == nil && Self.shouldSkipForAspectRatio(mode: mode, physicalSize: CGDisplayBounds(CGMainDisplayID()).size, virtualRatio: ratio) {
            lastFailureReason = "skipped_aspect_ratio"
            logger.notice("Virtual display skipped by <3% aspect ratio rule in mirror mode")
            return nil
        }

        if let existing = virtualDisplay, displayID != kCGNullDirectDisplay, Self.isOnline(displayID) {
            if activeMode == mode {
                let validTopology: Bool
                switch mode {
                case .mirror:
                    validTopology = mirroredMain == kCGNullDirectDisplay || CGDisplayPrimaryDisplay(mirroredMain) == displayID || CGDisplayMirrorsDisplay(mirroredMain) == displayID
                case .extended:
                    validTopology = CGDisplayMirrorsDisplay(displayID) == kCGNullDirectDisplay
                case .headlessPrimary:
                    validTopology = CGDisplayBounds(displayID).origin == .zero
                }
                if validTopology {
                    if currentW == ptW && currentH == ptH && currentScale == scale && currentFPS == fps {
                        if mode == .headlessPrimary && enablePrivacyCurtain && !curtainActivatedByTopology {
                            curtainActivatedByTopology = true
                            onPrivacyCurtainRequest?(true, displayID)
                        }
                        onInvalidateControlCache?()
                        return displayID
                    }
                    if qkUpdateVirtualDisplay(existing, UInt32(ptW), UInt32(ptH), UInt32(scale), Double(fps)) {
                        currentW = ptW; currentH = ptH; currentScale = scale; currentFPS = fps
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        onInvalidateControlCache?()
                        return gen == generation ? displayID : nil
                    }
                }
            } else {
                // Reconfigure topology in-place on the already-online virtual display without destroying it.
                if currentW != ptW || currentH != ptH || currentScale != scale || currentFPS != fps {
                    if qkUpdateVirtualDisplay(existing, UInt32(ptW), UInt32(ptH), UInt32(scale), Double(fps)) {
                        currentW = ptW; currentH = ptH; currentScale = scale; currentFPS = fps
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                }
                if await applyTopology(
                    virtualID: displayID,
                    ptW: ptW,
                    ptH: ptH,
                    ratio: ratio,
                    mode: mode,
                    enablePrivacyCurtain: enablePrivacyCurtain,
                    gen: gen
                ) {
                    activeMode = mode
                    onInvalidateControlCache?()
                    return gen == generation ? displayID : nil
                }
            }
            teardown()
        }

        snapshotPhysicalDisplays(excluding: kCGNullDirectDisplay)

        Self.serialCounter &+= 1
        let serial = Self.serialCounter
        var newID = kCGNullDirectDisplay
        guard let created = qkCreateVirtualDisplayWithSerial(UInt32(ptW), UInt32(ptH), UInt32(scale), Double(fps), serial, queue, &newID),
              newID != kCGNullDirectDisplay else {
            lastFailureReason = "qkCreateVirtualDisplay_failed"
            logger.error("qkCreateVirtualDisplay failed for mode=\(mode.rawValue, privacy: .public)")
            return nil
        }
        virtualDisplay = created
        displayID = newID
        activeMode = mode
        currentW = ptW; currentH = ptH; currentScale = scale; currentFPS = fps

        guard await poll(gen: gen, attempts: 60, { Self.isOnline(newID) }) else {
            lastFailureReason = "poll_online_timeout(\(newID))"
            logger.error("Virtual display \(newID) did not come online for mode=\(mode.rawValue, privacy: .public)")
            if gen == generation { teardown() }
            return nil
        }

        guard await applyTopology(
            virtualID: newID,
            ptW: ptW,
            ptH: ptH,
            ratio: ratio,
            mode: mode,
            enablePrivacyCurtain: enablePrivacyCurtain,
            gen: gen
        ) else {
            if gen == generation { teardown() }
            return nil
        }

        onInvalidateControlCache?()
        logger.notice("Virtual display active: mode=\(mode.rawValue, privacy: .public) id=\(newID) \(ptW)x\(ptH)@\(scale)x")
        return newID
    }

    private func applyTopology(
        virtualID newID: CGDirectDisplayID,
        ptW: Int,
        ptH: Int,
        ratio: Double,
        mode: VirtualDisplayMode,
        enablePrivacyCurtain: Bool,
        gen: UInt64
    ) async -> Bool {
        let physicalMain = CGMainDisplayID()
        let physicalIDs = onlineDisplayIDs().filter { $0 != newID && CGDisplayBounds($0).width >= 100 }
        switch mode {
        case .mirror:
            let mirrorTarget = physicalIDs.first(where: { $0 == physicalMain }) ?? physicalIDs.first ?? kCGNullDirectDisplay
            if mirrorTarget != kCGNullDirectDisplay && mirrorTarget != newID {
                guard Self.withDisplayConfig({
                    CGConfigureDisplayOrigin($0, newID, 0, 0)
                    return CGConfigureDisplayMirrorOfDisplay($0, mirrorTarget, newID)
                }) else {
                    lastFailureReason = "mirror_config_failed"
                    return false
                }
                mirroredMain = mirrorTarget
                let ok = await poll(gen: gen, attempts: 60) {
                    let b = CGDisplayBounds(newID)
                    return (CGDisplayPrimaryDisplay(mirrorTarget) == newID || CGDisplayMirrorsDisplay(mirrorTarget) == newID)
                        && b.width > 0 && b.height > 0 && abs((b.width / b.height) - ratio) / ratio < 0.08
                }
                guard ok else {
                    lastFailureReason = "mirror_poll_failed(bounds=\(CGDisplayBounds(newID)),primary=\(CGDisplayPrimaryDisplay(mirrorTarget)),mirrors=\(CGDisplayMirrorsDisplay(mirrorTarget)))"
                    return false
                }
            }
            if curtainActivatedByTopology {
                curtainActivatedByTopology = false
                onPrivacyCurtainRequest?(false, kCGNullDirectDisplay)
            }
            return true

        case .extended:
            // Do NOT call CGConfigureDisplayMirrorOfDisplay for mirroring; ensure unmirrored and place beside physical display.
            let physBounds: [CGRect] = physicalIDs.map { pid in
                let b = CGDisplayBounds(pid)
                let origW = savedPhysicalModes[pid].map { CGFloat($0.width) } ?? b.width
                let origH = savedPhysicalModes[pid].map { CGFloat($0.height) } ?? b.height
                return CGRect(x: b.origin.x, y: b.origin.y, width: max(b.width, origW), height: max(b.height, origH))
            }
            let extOrigin = Self.computeExtendedOrigin(physicalBounds: physBounds)
            let okCfg = Self.withDisplayConfig { cfg in
                for pid in physicalIDs where CGDisplayMirrorsDisplay(pid) != kCGNullDirectDisplay {
                    let err = CGConfigureDisplayMirrorOfDisplay(cfg, pid, kCGNullDirectDisplay)
                    if err != .success { return err }
                }
                for (pid, savedOrig) in savedPhysicalOrigins where physicalIDs.contains(pid) {
                    let err = CGConfigureDisplayOrigin(cfg, pid, Int32(savedOrig.x.rounded()), Int32(savedOrig.y.rounded()))
                    if err != .success { return err }
                }
                return CGConfigureDisplayOrigin(cfg, newID, Int32(extOrigin.x), Int32(extOrigin.y))
            }
            guard okCfg else { lastFailureReason = "extended_config_failed"; return false }
            mirroredMain = kCGNullDirectDisplay
            if curtainActivatedByTopology {
                curtainActivatedByTopology = false
                onPrivacyCurtainRequest?(false, kCGNullDirectDisplay)
            }
            let ok = await poll(gen: gen, attempts: 60) {
                let b = CGDisplayBounds(newID)
                guard b.width >= 100 && b.height >= 100 && CGDisplayMirrorsDisplay(newID) == kCGNullDirectDisplay else {
                    return false
                }
                return physicalIDs.allSatisfy { pid in
                    CGDisplayMirrorsDisplay(pid) == kCGNullDirectDisplay && !b.intersects(CGDisplayBounds(pid))
                }
            }
            guard ok else {
                lastFailureReason = "extended_poll_failed(ext=\(extOrigin),bounds=\(CGDisplayBounds(newID)))"
                return false
            }
            return true

        case .headlessPrimary:
            // In the SAME display config transaction: offset physical display(s) sitting at (0,0) FIRST, then move virtual to (0,0).
            let physEntries = physicalIDs.map { (id: $0, bounds: CGDisplayBounds($0)) }
            let layout = Self.computeHeadlessPrimaryLayout(
                virtualSize: CGSize(width: ptW, height: ptH),
                physicalDisplays: physEntries
            )
            let okCfg = Self.withDisplayConfig { cfg in
                for pid in physicalIDs where CGDisplayMirrorsDisplay(pid) != kCGNullDirectDisplay {
                    let err = CGConfigureDisplayMirrorOfDisplay(cfg, pid, kCGNullDirectDisplay)
                    if err != .success { return err }
                }
                for move in layout.physicalOrigins {
                    let err = CGConfigureDisplayOrigin(cfg, move.id, Int32(move.origin.x), Int32(move.origin.y))
                    if err != .success { return err }
                }
                return CGConfigureDisplayOrigin(cfg, newID, Int32(layout.virtualOrigin.x), Int32(layout.virtualOrigin.y))
            }
            guard okCfg else { lastFailureReason = "headlessPrimary_config_failed"; return false }
            mirroredMain = kCGNullDirectDisplay
            let ok = await poll(gen: gen, attempts: 60) {
                let b = CGDisplayBounds(newID)
                return b.width >= 100 && abs(b.origin.x) < 2.0 && abs(b.origin.y) < 2.0
            }
            guard ok else {
                lastFailureReason = "headlessPrimary_poll_failed(layout=\(layout.virtualOrigin),bounds=\(CGDisplayBounds(newID)))"
                return false
            }
            if enablePrivacyCurtain {
                curtainActivatedByTopology = true
                onPrivacyCurtainRequest?(true, newID)
            }
            return true
        }
    }

    func updateFPS(_ fps: Int) {
        if let e = virtualDisplay, displayID != kCGNullDirectDisplay, currentW > 0, currentH > 0, currentFPS != fps,
           qkUpdateVirtualDisplay(e, UInt32(currentW), UInt32(currentH), UInt32(currentScale), Double(fps)) {
            currentFPS = fps
        }
    }

    func teardown() {
        generation &+= 1
        let wasVirtual = displayID
        let savedOrigins = savedPhysicalOrigins
        let savedModes = savedPhysicalModes
        let prevMirror = mirroredMain
        let hideCurtain = curtainActivatedByTopology

        savedPhysicalOrigins.removeAll()
        savedPhysicalModes.removeAll()
        mirroredMain = kCGNullDirectDisplay
        curtainActivatedByTopology = false
        virtualDisplay = nil
        displayID = kCGNullDirectDisplay
        currentW = 0; currentH = 0; currentScale = 0; currentFPS = 0

        if prevMirror != kCGNullDirectDisplay || !savedOrigins.isEmpty || !savedModes.isEmpty {
            let online = Set(onlineDisplayIDs()).subtracting(wasVirtual == kCGNullDirectDisplay ? [] : [wasVirtual])
            let needMirrorReset = prevMirror != kCGNullDirectDisplay && online.contains(prevMirror) && CGDisplayMirrorsDisplay(prevMirror) != kCGNullDirectDisplay
            let originsToRestore = savedOrigins.filter { online.contains($0.key) && CGDisplayBounds($0.key).origin != $0.value }
            let modesToRestore = savedModes.filter { pid, savedMode in
                guard online.contains(pid), let cur = CGDisplayCopyDisplayMode(pid) else { return false }
                return cur.width != savedMode.width || cur.height != savedMode.height || cur.pixelWidth != savedMode.pixelWidth
            }
            if needMirrorReset || !originsToRestore.isEmpty || !modesToRestore.isEmpty {
                _ = Self.withDisplayConfig { cfg in
                    if needMirrorReset {
                        _ = CGConfigureDisplayMirrorOfDisplay(cfg, prevMirror, kCGNullDirectDisplay)
                    }
                    for (pid, origin) in originsToRestore {
                        _ = CGConfigureDisplayOrigin(cfg, pid, Int32(origin.x.rounded()), Int32(origin.y.rounded()))
                    }
                    for (pid, mode) in modesToRestore {
                        _ = CGConfigureDisplayWithDisplayMode(cfg, pid, mode, nil)
                    }
                    return .success
                }
            }
        }
        if hideCurtain {
            onPrivacyCurtainRequest?(false, kCGNullDirectDisplay)
        }
        onInvalidateControlCache?()
    }
}
