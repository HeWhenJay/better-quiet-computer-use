// QuietPiP.swift — Codex 风格零干扰多窗口画中画（Picture-in-Picture）实时预览模块。
//
// 核心能力：
//   1. 多界面追踪：实时记录 Agent 通过 quiet-mac / quiet-browser / quiet-display 操控的所有窗口（含被遮挡窗口与虚拟屏窗口）。
//   2. 零干扰实况采集：优先使用 macOS 原生 ScreenCaptureKit (SCScreenshotManager) 内存直出单窗画面（~40ms、零落盘、零快门声、不抢焦点），
//      失败时静默降级至 `screencapture -x -o -l <wid>`。
//   3. 双视图一键切换：
//      - Focus（聚焦单窗 + 底部多窗切换芯片条）：大图实况 + 缩略 AI 光标/高亮框/波纹叠加 + 一键切换/跳转。
//      - Grid（多窗同屏画廊）：2 列同屏实时展示 Agent 正在协同操控的全部窗口，一眼看清操作进展。
//   4. 绝对零焦点抢夺：NSPanel(.borderless, .nonactivatingPanel)，可自由拖拽、切换尺寸、固定、收起或触发全局急停，
//      仅在用户主动点击 ↗ 跳转按钮（或双击预览画面）时才激活目标窗口。

import Foundation
import AppKit
import CoreGraphics
import QuartzCore
import ScreenCaptureKit
import Darwin

// ------------------------------------------------------------ Configuration --

struct PiPConfig {
    /// auto (default: show automatically on activity unless user dismissed) | always | manual | off
    var mode: String = "auto"
    /// auto (focus for 1 window, focus+dock or grid on user toggle) | focus | grid
    var layout: String = "auto"
    /// compact | medium | large
    var sizePreset: String = "medium"
    /// bottom_right | bottom_left | top_right | top_left
    var corner: String = "bottom_right"
    /// Active refresh rate (0.5 - 4.0 fps)
    var fps: Double = 2.0
    /// Seconds of inactivity before auto-hiding in mode=="auto" (ignored when pinned or hovered)
    var idleTimeout: Double = 35.0
    var maxTrackedWindows: Int = 6
    var pinned: Bool = false
    /// Follow most recently operated window automatically in focus mode
    var autoFollow: Bool = true

    var focusWidth: CGFloat {
        switch sizePreset {
        case "compact": return 316
        case "large": return 496
        default: return 392
        }
    }

    var gridCardWidth: CGFloat {
        switch sizePreset {
        case "compact": return 224
        case "large": return 300
        default: return 256
        }
    }
}

// --------------------------------------------------------- Tracked Windows --

final class TrackedTargetWindow {
    let wid: Int
    var pid: Int
    var appName: String
    var windowTitle: String
    var windowBounds: CGRect
    var isVirtualDisplay: Bool
    var wasVirtualDisplay: Bool = false
    var isBrowser: Bool
    var source: String
    var appIcon: NSImage?

    var lastActionKind: String = "inspect"
    var lastActionLabel: String = ""
    var lastActionTime: CFTimeInterval = CACurrentMediaTime()

    /// Normalized coordinates inside the window (0..1, top-left origin) for live PiP cursor overlay
    var normPoint: CGPoint?
    var normFromPoint: CGPoint?
    var normRect: CGRect?
    var wheelDirection: String = ""
    var effectStartTime: CFTimeInterval = -100
    var effectColor: NSColor = colorFromHex("#339CFF")

    /// Latest captured live thumbnail frame
    var lastImage: CGImage?
    var lastCaptureTime: CFTimeInterval = 0
    var captureFailures: Int = 0

    init(
        wid: Int,
        pid: Int,
        appName: String,
        windowTitle: String,
        windowBounds: CGRect,
        isVirtualDisplay: Bool,
        isBrowser: Bool,
        source: String
    ) {
        self.wid = wid
        self.pid = pid
        self.appName = appName
        self.windowTitle = windowTitle
        self.windowBounds = windowBounds
        self.isVirtualDisplay = isVirtualDisplay
        self.wasVirtualDisplay = isVirtualDisplay
        self.isBrowser = isBrowser
        self.source = source
        if pid > 0, let running = NSRunningApplication(processIdentifier: pid_t(pid)) {
            self.appIcon = running.icon
            if self.appName.isEmpty, let name = running.localizedName {
                self.appName = name
            }
        }
    }

    var displayTitle: String {
        if !appName.isEmpty { return appName }
        if !windowTitle.isEmpty { return windowTitle }
        return "窗口 #\(wid)"
    }

    var shortSubtitle: String {
        let t = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t.caseInsensitiveCompare(appName) == .orderedSame {
            return isVirtualDisplay ? "虚拟屏" : ""
        }
        return t.count > 26 ? String(t.prefix(25)) + "…" : t
    }

    func toDict(now: CFTimeInterval, selectedWid: Int) -> [String: Any] {
        return [
            "wid": wid,
            "pid": pid,
            "app": appName,
            "title": windowTitle,
            "virtualDisplay": isVirtualDisplay,
            "wasVirtualDisplay": wasVirtualDisplay,
            "browser": isBrowser,
            "source": source,
            "lastKind": lastActionKind,
            "lastLabel": lastActionLabel,
            "ageSec": round(max(0, now - lastActionTime) * 10) / 10,
            "hasFrame": lastImage != nil,
            "selected": wid == selectedWid,
            "bounds": [
                Int(windowBounds.origin.x),
                Int(windowBounds.origin.y),
                Int(windowBounds.width),
                Int(windowBounds.height),
            ],
        ]
    }
}

// -------------------------------------------------- Window Metadata Lookup --

struct ResolvedWindowMeta {
    let wid: Int
    let pid: Int
    let appName: String
    let title: String
    let bounds: CGRect
    let isVirtualDisplay: Bool
}

func isQuartzPointOnVirtualDisplay(_ pt: CGPoint) -> Bool {
    let pH = primaryScreenHeight()
    let cocoaPt = CGPoint(x: pt.x, y: pH - pt.y)
    guard let scr = NSScreen.screens.first(where: { $0.frame.contains(cocoaPt) }) else {
        // Off all standard Cocoa screens or extreme diagonal coordinates -> treat as virtual display if > main bounds
        if NSScreen.screens.count > 1 {
            let main = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame ?? .zero
            if pt.x >= main.maxX || pt.y >= main.maxY {
                return true
            }
        }
        return false
    }
    let name = scr.localizedName.lowercased()
    return name.contains("virtual") || name.contains("quiet")
}

/// 从 WindowServer 查询窗口精确元信息（支持后台遮挡窗与虚拟屏窗口）。
func resolveWindowMetadata(
    pid: Int,
    wid: Int,
    fallbackApp: String,
    fallbackTitle: String,
    hintPoint: CGPoint?,
    hintRect: CGRect?
) -> ResolvedWindowMeta? {
    let myPid = Int(getpid())
    let opts: CGWindowListOption = [.optionAll, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }

    var resolvedPid = pid
    if resolvedPid <= 0 && wid <= 0 && !fallbackApp.isEmpty {
        if let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.localizedName?.caseInsensitiveCompare(fallbackApp) == .orderedSame
        }) {
            resolvedPid = Int(app.processIdentifier)
        }
    }

    var bestMatch: [String: Any]?
    var bestScore = -1.0

    for w in list {
        let owner = w[kCGWindowOwnerPID as String] as? Int ?? 0
        if owner == myPid || owner <= 0 { continue }
        let layer = w[kCGWindowLayer as String] as? Int ?? -1
        if layer != 0 { continue }
        let alpha = w[kCGWindowAlpha as String] as? Double ?? 1.0
        if alpha <= 0.05 { continue }
        let bDict = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
        let rect = CGRect(
            x: bDict["X"] ?? 0,
            y: bDict["Y"] ?? 0,
            width: bDict["Width"] ?? 0,
            height: bDict["Height"] ?? 0
        )
        if rect.width < 120 || rect.height < 90 { continue }
        let wNum = w[kCGWindowNumber as String] as? Int ?? 0
        if wNum <= 0 { continue }

        if wid > 0 && wNum == wid {
            bestMatch = w
            break
        }
        if wid <= 0 && resolvedPid > 0 && owner == resolvedPid {
            var score = Double(rect.width * rect.height) / 1_000_000.0
            let onScreen = (w[kCGWindowIsOnscreen as String] as? Bool) ?? false
            if onScreen { score += 50.0 }
            if let pt = hintPoint, rect.contains(pt) { score += 200.0 }
            if let hr = hintRect, rect.intersects(hr) { score += 180.0 }
            let title = (w[kCGWindowName as String] as? String) ?? ""
            if !title.isEmpty { score += 10.0 }
            if score > bestScore {
                bestScore = score
                bestMatch = w
            }
        }
    }

    guard let hit = bestMatch else { return nil }
    let wNum = hit[kCGWindowNumber as String] as? Int ?? wid
    let owner = hit[kCGWindowOwnerPID as String] as? Int ?? resolvedPid
    let ownerName = (hit[kCGWindowOwnerName as String] as? String) ?? ""
    let winName = (hit[kCGWindowName as String] as? String) ?? ""
    let bDict = hit[kCGWindowBounds as String] as? [String: Double] ?? [:]
    let rect = CGRect(
        x: bDict["X"] ?? 0,
        y: bDict["Y"] ?? 0,
        width: bDict["Width"] ?? 0,
        height: bDict["Height"] ?? 0
    )
    let finalApp = !fallbackApp.isEmpty ? fallbackApp : ownerName
    let finalTitle = !fallbackTitle.isEmpty ? fallbackTitle : winName
    let isVirt = isQuartzPointOnVirtualDisplay(CGPoint(x: rect.midX, y: rect.midY))
    return ResolvedWindowMeta(
        wid: wNum,
        pid: owner,
        appName: finalApp,
        title: finalTitle,
        bounds: rect,
        isVirtualDisplay: isVirt
    )
}

func existingNormalWindowIds() -> Set<Int> {
    let opts: CGWindowListOption = [.optionAll, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
        return []
    }
    var ids: Set<Int> = []
    for w in list {
        let layer = w[kCGWindowLayer as String] as? Int ?? -1
        if layer != 0 { continue }
        if let wid = w[kCGWindowNumber as String] as? Int, wid > 0 {
            ids.insert(wid)
        }
    }
    return ids
}

// --------------------------------------------- ScreenCaptureKit Live Engine --

@available(macOS 14.0, *)
actor SCKCaptureActor {
    private var cachedWindows: [Int: SCWindow] = [:]
    private var lastRefreshTime: CFAbsoluteTime = 0

    func refreshWindowsIfNeeded(force: Bool = false) async {
        let now = CFAbsoluteTimeGetCurrent()
        if !force && !cachedWindows.isEmpty && (now - lastRefreshTime) < 2.2 {
            return
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            var map: [Int: SCWindow] = [:]
            for w in content.windows where w.windowLayer == 0 && w.frame.width >= 80 && w.frame.height >= 60 {
                map[Int(w.windowID)] = w
            }
            cachedWindows = map
            lastRefreshTime = CFAbsoluteTimeGetCurrent()
        } catch {
            // Silently ignore; caller will fall back if needed
        }
    }

    func capture(wid: Int, targetWidth: Int) async -> (image: CGImage, title: String?, frame: CGRect)? {
        await refreshWindowsIfNeeded(force: cachedWindows[wid] == nil)
        guard let scWin = cachedWindows[wid] else {
            return nil
        }
        let f = scWin.frame
        let aspect = max(0.35, min(2.2, f.height / max(1.0, f.width)))
        let capW = max(240, min(960, targetWidth))
        let capH = max(140, min(720, Int(Double(capW) * aspect)))

        let filter = SCContentFilter(desktopIndependentWindow: scWin)
        let cfg = SCStreamConfiguration()
        cfg.width = capW
        cfg.height = capH
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        cfg.capturesAudio = false

        do {
            let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            return (img, scWin.title, f)
        } catch {
            // Window may have been recreated/resized; invalidate cache once
            cachedWindows.removeValue(forKey: wid)
            return nil
        }
    }
}

/// 静音降级抓取：仅当 ScreenCaptureKit 不可用或特定窗口抓图失败时使用。
func fallbackCaptureWindowSync(wid: Int) -> CGImage? {
    let tmp = "/tmp/quiet-pip-\(getpid())-\(wid)-\(UInt32.random(in: 1000...9999)).jpg"
    defer { unlink(tmp) }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    proc.arguments = ["-x", "-o", "-t", "jpg", "-l", String(wid), tmp]
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        guard let provider = CGDataProvider(filename: tmp),
              let img = CGImage(
                jpegDataProviderSource: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            return nil
        }
        return img
    } catch {
        return nil
    }
}

// -------------------------------------------------- Non-Activating PiP Panel --

final class PiPPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(frame: CGRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        isMovable = false
        isMovableByWindowBackground = false
        acceptsMouseMovedEvents = true
    }
}

// --------------------------------------------------------- PiP Canvas View --

enum PiPHitAction: Equatable {
    case none
    case dragHeader
    case toggleLayout
    case togglePin
    case cycleSize
    case toggleAbort
    case closePiP
    case jumpWindow(Int)
    case sendToVirtual(Int)
    case selectWindow(Int)
    case removeWindow(Int)
    case previewCanvas(Int)
}

struct PiPHitRegion {
    let rect: CGRect
    let action: PiPHitAction
    let tooltip: String
}

final class PiPContentView: NSView {
    weak var pipController: PiPController?
    var tracking: NSTrackingArea?
    var isHovered: Bool = false
    var hoverAction: PiPHitAction = .none
    var hoverTooltip: String = ""
    var hitRegions: [PiPHitRegion] = []
    var pulsePhase: CGFloat = 0

    // Manual borderless drag state (zero focus stealing)
    private var isDragging: Bool = false
    private var dragStartMouse: CGPoint = .zero
    private var dragStartOrigin: CGPoint = .zero

    override var isFlipped: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = tracking { removeTrackingArea(old) }
        let t = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(t)
        tracking = t
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return true
    }

    private func hitTestRegion(at pt: CGPoint) -> PiPHitRegion? {
        // Iterate in reverse so topmost drawn controls (buttons on cards) win over background rects
        for reg in hitRegions.reversed() {
            if reg.rect.contains(pt) {
                return reg
            }
        }
        return nil
    }

    private func updateHover(at pt: CGPoint) {
        let hit = hitTestRegion(at: pt)
        let nextAction = hit?.action ?? .none
        let nextTip = hit?.tooltip ?? ""
        if nextAction != hoverAction || nextTip != hoverTooltip {
            hoverAction = nextAction
            hoverTooltip = nextTip
            switch nextAction {
            case .dragHeader:
                NSCursor.openHand.set()
            case .none:
                NSCursor.arrow.set()
            default:
                NSCursor.pointingHand.set()
            }
            needsDisplay = true
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        isHovered = true
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        hoverAction = .none
        hoverTooltip = ""
        NSCursor.arrow.set()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard let reg = hitTestRegion(at: pt) else { return }

        if reg.action == .dragHeader {
            if let win = window {
                isDragging = true
                dragStartMouse = NSEvent.mouseLocation
                dragStartOrigin = win.frame.origin
                NSCursor.closedHand.set()
            }
            return
        }

        if case let .previewCanvas(wid) = reg.action {
            if event.clickCount == 1 {
                pipController?.handleCanvasSingleClick(wid: wid)
            } else if event.clickCount == 2 {
                // Virtual-display windows are already recalled on the 1st click; double-click jumps main-screen windows
                if pipController?.windowById(wid)?.isVirtualDisplay != true {
                    pipController?.handleJump(wid: wid)
                }
            }
            return
        }

        pipController?.handleHitAction(reg.action)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging, let win = window else { return }
        let cur = NSEvent.mouseLocation
        let dx = cur.x - dragStartMouse.x
        let dy = cur.y - dragStartMouse.y
        let newOrigin = CGPoint(x: dragStartOrigin.x + dx, y: dragStartOrigin.y + dy)
        win.setFrameOrigin(newOrigin)
        pipController?.rememberUserDraggedOrigin(newOrigin)
    }

    override func mouseUp(with event: NSEvent) {
        if isDragging {
            isDragging = false
            NSCursor.openHand.set()
        }
    }

    // ------------------------------------------------------------- Drawing --

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext,
              let ctrl = pipController else { return }

        hitRegions.removeAll(keepingCapacity: true)
        let now = CACurrentMediaTime()
        let aborted = ctrl.isAborted()
        let accent = ctrl.accentColor()
        let windows = ctrl.orderedWindows()
        let isGrid = ctrl.effectiveIsGrid()

        // Outer card with subtle glow/border
        let cardRect = bounds.insetBy(dx: 3, dy: 3)
        let cardRadius: CGFloat = 14
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cardRadius, cornerHeight: cardRadius, transform: nil)

        ctx.saveGState()
        let bgColor = aborted
            ? NSColor(calibratedRed: 0.16, green: 0.06, blue: 0.08, alpha: 0.95)
            : NSColor(calibratedRed: 0.07, green: 0.09, blue: 0.13, alpha: 0.94)
        let recentlyActive = windows.first.map { (now - $0.lastActionTime) < 2.2 } ?? false
        let wave = 0.5 + 0.5 * sin(pulsePhase)
        let borderAlpha: CGFloat = aborted ? 0.95 : (recentlyActive ? (0.58 + 0.42 * wave) : 0.34)
        let borderColor = aborted
            ? NSColor(calibratedRed: 0.96, green: 0.28, blue: 0.35, alpha: borderAlpha)
            : (recentlyActive ? accent.withAlphaComponent(borderAlpha) : NSColor.white.withAlphaComponent(0.16))

        ctx.addPath(cardPath)
        ctx.setFillColor(bgColor.cgColor)
        ctx.fillPath()
        ctx.addPath(cardPath)
        ctx.setStrokeColor(borderColor.cgColor)
        ctx.setLineWidth(recentlyActive || aborted ? 1.5 : 1.0)
        ctx.strokePath()

        // Clip interior to rounded card
        ctx.addPath(cardPath)
        ctx.clip()

        let headerH: CGFloat = 34
        let headerRect = CGRect(x: cardRect.minX, y: cardRect.maxY - headerH, width: cardRect.width, height: headerH)
        drawHeader(ctx: ctx, rect: headerRect, windows: windows, isGrid: isGrid, aborted: aborted, accent: accent, now: now)

        let bodyRect = CGRect(x: cardRect.minX, y: cardRect.minY, width: cardRect.width, height: cardRect.height - headerH)
        if windows.isEmpty {
            drawEmptyState(ctx: ctx, rect: bodyRect, accent: accent)
        } else if isGrid {
            drawGridBody(ctx: ctx, rect: bodyRect, windows: windows, accent: accent, now: now)
        } else {
            drawFocusBody(ctx: ctx, rect: bodyRect, windows: windows, accent: accent, now: now)
        }

        ctx.restoreGState()
    }

    private func drawHeader(
        ctx: CGContext,
        rect: CGRect,
        windows: [TrackedTargetWindow],
        isGrid: Bool,
        aborted: Bool,
        accent: NSColor,
        now: CFTimeInterval
    ) {
        // Subtle header tint & bottom hairline
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.035).cgColor)
        ctx.fill(rect)
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.08).cgColor)
        ctx.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 1))

        // Entire header defaults to drag handle (buttons registered after override it)
        hitRegions.append(PiPHitRegion(rect: rect, action: .dragHeader, tooltip: "拖动移动画中画位置"))

        // Right-aligned control buttons (drawn right to left)
        var cursorX = rect.maxX - 8
        let btnH: CGFloat = 22
        let btnY = rect.midY - btnH / 2
        let gap: CGFloat = 4

        func addHeaderBtn(width: CGFloat, title: String, action: PiPHitAction, tip: String, activeTint: NSColor? = nil, textColor: NSColor? = nil) {
            let r = CGRect(x: cursorX - width, y: btnY, width: width, height: btnH)
            cursorX = r.minX - gap
            let hovered = (hoverAction == action)
            let p = CGPath(roundedRect: r, cornerWidth: 6, cornerHeight: 6, transform: nil)
            if let tint = activeTint {
                ctx.addPath(p)
                ctx.setFillColor(tint.withAlphaComponent(hovered ? 0.98 : 0.84).cgColor)
                ctx.fillPath()
            } else if hovered {
                ctx.addPath(p)
                ctx.setFillColor(NSColor.white.withAlphaComponent(0.16).cgColor)
                ctx.fillPath()
            }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: textColor ?? NSColor.white.withAlphaComponent(hovered ? 1.0 : 0.86),
            ]
            let str = NSAttributedString(string: title, attributes: attrs)
            let sz = str.size()
            str.draw(at: CGPoint(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2 + 0.5))
            hitRegions.append(PiPHitRegion(rect: r, action: action, tooltip: tip))
        }

        // 1) Close / Collapse
        addHeaderBtn(width: 24, title: "✕", action: .closePiP, tip: "收起画中画（可从顶部状态胶囊重开）")

        // 2) Emergency Stop / Resume
        if aborted {
            addHeaderBtn(
                width: 40,
                title: "恢复",
                action: .toggleAbort,
                tip: "解除急停恢复操控",
                activeTint: NSColor(calibratedRed: 0.16, green: 0.68, blue: 0.42, alpha: 1.0),
                textColor: .white
            )
        } else {
            addHeaderBtn(
                width: 40,
                title: "急停",
                action: .toggleAbort,
                tip: "立即停止 AI 后台操控",
                activeTint: NSColor(calibratedRed: 0.86, green: 0.22, blue: 0.28, alpha: 0.86),
                textColor: .white
            )
        }

        // 3) Size toggle
        let sizeSym: String
        switch pipController?.config.sizePreset {
        case "compact": sizeSym = "S"
        case "large": sizeSym = "L"
        default: sizeSym = "M"
        }
        addHeaderBtn(width: 24, title: sizeSym, action: .cycleSize, tip: "切换画中画尺寸 (S / M / L)")

        // 4) Pin toggle
        let pinned = pipController?.config.pinned ?? false
        addHeaderBtn(
            width: 24,
            title: pinned ? "●" : "○",
            action: .togglePin,
            tip: pinned ? "取消固定（允许空闲自动收起）" : "固定画中画（不自动收起）",
            activeTint: pinned ? accent.withAlphaComponent(0.32) : nil,
            textColor: pinned ? accent : NSColor.white.withAlphaComponent(0.75)
        )

        // 5) Multi-window Grid / Focus toggle
        if windows.count >= 2 {
            let label = isGrid ? "单窗" : "⊞ \(windows.count)"
            addHeaderBtn(
                width: isGrid ? 38 : 38,
                title: label,
                action: .toggleLayout,
                tip: isGrid ? "切回聚焦单窗视图" : "同屏网格预览全部 \(windows.count) 个受控界面",
                activeTint: isGrid ? accent.withAlphaComponent(0.85) : accent.withAlphaComponent(0.28),
                textColor: .white
            )
        }

        // Left side: breathing dot + title + count badge
        let dotRect = CGRect(x: rect.minX + 11, y: rect.midY - 4, width: 8, height: 8)
        let isFresh = windows.first.map { (now - $0.lastActionTime) < 3.0 } ?? false
        let dotAlpha: CGFloat = aborted ? 1.0 : (isFresh ? (0.48 + 0.52 * (0.5 + 0.5 * sin(pulsePhase))) : 0.78)
        let dotColor = aborted ? NSColor(calibratedRed: 0.98, green: 0.30, blue: 0.36, alpha: 1.0) : accent
        ctx.setFillColor(dotColor.withAlphaComponent(dotAlpha).cgColor)
        ctx.fillEllipse(in: dotRect)

        var textX = dotRect.maxX + 7
        let maxTextRight = cursorX - 4

        let headerTitle: String
        if aborted {
            headerTitle = "已急停"
        } else if isGrid {
            headerTitle = "受控界面 · \(windows.count)"
        } else if let sel = pipController?.selectedWindow() {
            headerTitle = sel.displayTitle
            if let icon = sel.appIcon, maxTextRight - textX > 64 {
                let iconRect = CGRect(x: textX, y: rect.midY - 8, width: 16, height: 16)
                icon.draw(in: iconRect)
                textX = iconRect.maxX + 5
            }
        } else {
            headerTitle = "AI 画中画"
        }

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.96),
        ]
        let availW = max(24, maxTextRight - textX)
        let clipped = truncateString(headerTitle, attributes: titleAttrs, maxWidth: availW)
        let tStr = NSAttributedString(string: clipped, attributes: titleAttrs)
        let tSz = tStr.size()
        tStr.draw(at: CGPoint(x: textX, y: rect.midY - tSz.height / 2 + 0.5))
        textX += tSz.width + 6

        // Virtual display / count pill next to title if space allows
        if !isGrid, let sel = pipController?.selectedWindow(), sel.isVirtualDisplay, maxTextRight - textX >= 44 {
            drawPillBadge(
                ctx: ctx,
                text: "虚拟屏",
                x: textX,
                midY: rect.midY,
                bg: NSColor(calibratedRed: 0.58, green: 0.34, blue: 0.96, alpha: 0.42),
                fg: NSColor(calibratedRed: 0.88, green: 0.78, blue: 1.0, alpha: 0.98)
            )
        } else if !isGrid && windows.count == 1, maxTextRight - textX >= 44 {
            drawPillBadge(
                ctx: ctx,
                text: "1 界面",
                x: textX,
                midY: rect.midY,
                bg: NSColor.white.withAlphaComponent(0.10),
                fg: NSColor.white.withAlphaComponent(0.75)
            )
        }
    }

    private func drawEmptyState(ctx: CGContext, rect: CGRect, accent: NSColor) {
        let msg = "等待 Agent 操控界面…"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.65),
        ]
        let s = NSAttributedString(string: msg, attributes: attrs)
        let sz = s.size()
        s.draw(at: CGPoint(x: rect.midX - sz.width / 2, y: rect.midY - sz.height / 2))
    }

    private func drawFocusBody(
        ctx: CGContext,
        rect: CGRect,
        windows: [TrackedTargetWindow],
        accent: NSColor,
        now: CFTimeInterval
    ) {
        let dockH: CGFloat = 38
        let pad: CGFloat = 8
        let dockRect = CGRect(x: rect.minX + pad, y: rect.minY + 6, width: rect.width - pad * 2, height: dockH - 6)
        let canvasRect = CGRect(
            x: rect.minX + pad,
            y: dockRect.maxY + 6,
            width: rect.width - pad * 2,
            height: max(80, rect.height - dockH - 16)
        )

        if let sel = pipController?.selectedWindow() ?? windows.first {
            drawWindowPreviewCard(
                ctx: ctx,
                rect: canvasRect,
                win: sel,
                accent: accent,
                now: now,
                compactCard: false
            )
        }

        // Bottom multi-window dock strip
        drawWindowDockStrip(ctx: ctx, rect: dockRect, windows: windows, accent: accent, now: now)
    }

    private func drawGridBody(
        ctx: CGContext,
        rect: CGRect,
        windows: [TrackedTargetWindow],
        accent: NSColor,
        now: CFTimeInterval
    ) {
        let pad: CGFloat = 8
        let gap: CGFloat = 8
        let shown = Array(windows.prefix(6))
        let cols = shown.count <= 1 ? 1 : 2
        let rows = Int(ceil(Double(shown.count) / Double(cols)))
        let inner = rect.insetBy(dx: pad, dy: pad)
        let cardW = (inner.width - CGFloat(cols - 1) * gap) / CGFloat(cols)
        let cardH = (inner.height - CGFloat(rows - 1) * gap) / CGFloat(rows)

        for (idx, win) in shown.enumerated() {
            let col = idx % cols
            let row = idx / cols
            let x = inner.minX + CGFloat(col) * (cardW + gap)
            // Top-to-bottom layout in Cocoa bottom-left coordinates
            let y = inner.maxY - CGFloat(row + 1) * cardH - CGFloat(row) * gap
            let cardRect = CGRect(x: x, y: y, width: cardW, height: cardH)
            drawWindowPreviewCard(
                ctx: ctx,
                rect: cardRect,
                win: win,
                accent: accent,
                now: now,
                compactCard: true
            )
        }
    }

    private func drawWindowPreviewCard(
        ctx: CGContext,
        rect: CGRect,
        win: TrackedTargetWindow,
        accent: NSColor,
        now: CFTimeInterval,
        compactCard: Bool
    ) {
        let radius: CGFloat = compactCard ? 9 : 10
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let isActiveNow = (now - win.lastActionTime) < 2.6

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(NSColor(calibratedRed: 0.03, green: 0.04, blue: 0.06, alpha: 1.0).cgColor)
        ctx.fillPath()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()

        let footerH: CGFloat = compactCard ? 26 : 0
        let imageArea = CGRect(x: rect.minX, y: rect.minY + footerH, width: rect.width, height: max(40, rect.height - footerH))

        var drawnImgRect = imageArea
        if let cgImg = win.lastImage {
            let imgAspect = CGFloat(cgImg.width) / max(1.0, CGFloat(cgImg.height))
            let areaAspect = imageArea.width / max(1.0, imageArea.height)
            if imgAspect > areaAspect {
                let h = imageArea.width / imgAspect
                drawnImgRect = CGRect(x: imageArea.minX, y: imageArea.midY - h / 2, width: imageArea.width, height: h)
            } else {
                let w = imageArea.height * imgAspect
                drawnImgRect = CGRect(x: imageArea.midX - w / 2, y: imageArea.minY, width: w, height: imageArea.height)
            }
            ctx.interpolationQuality = .high
            ctx.draw(cgImg, in: drawnImgRect)
        } else {
            // Placeholder before first frame arrives (~50ms) or when window is minimized/in another Space
            let phText = win.captureFailures >= 2 ? "窗口未在当前桌面 · 点击画面唤回" : "正在同步窗口画面…"
            let phAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.55),
            ]
            let ph = NSAttributedString(string: phText, attributes: phAttrs)
            let sz = ph.size()
            ph.draw(at: CGPoint(x: imageArea.midX - sz.width / 2, y: imageArea.midY - sz.height / 2))
        }

        // Mini AI Cursor + Element Highlight Box + Ripple overlay directly on live preview!
        let fxAge = now - win.effectStartTime
        if fxAge >= 0 && fxAge < 3.0 {
            let fade: CGFloat = fxAge < 2.2 ? 1.0 : CGFloat(max(0.0, 1.0 - (fxAge - 2.2) / 0.8))
            if let nr = win.normRect {
                // normRect uses top-left normalized coords -> map to Cocoa bottom-left drawnImgRect
                let rx = drawnImgRect.minX + nr.origin.x * drawnImgRect.width
                let rw = max(10, nr.size.width * drawnImgRect.width)
                let rh = max(8, nr.size.height * drawnImgRect.height)
                let ry = drawnImgRect.maxY - (nr.origin.y + nr.size.height) * drawnImgRect.height
                let box = CGRect(x: rx, y: ry, width: rw, height: rh).intersection(drawnImgRect)
                if !box.isNull && box.width > 2 && box.height > 2 {
                    let bp = CGPath(roundedRect: box, cornerWidth: 4, cornerHeight: 4, transform: nil)
                    ctx.addPath(bp)
                    ctx.setFillColor(win.effectColor.withAlphaComponent(0.20 * fade).cgColor)
                    ctx.fillPath()
                    ctx.addPath(bp)
                    ctx.setStrokeColor(win.effectColor.withAlphaComponent(0.95 * fade).cgColor)
                    ctx.setLineWidth(compactCard ? 1.4 : 1.8)
                    ctx.strokePath()
                }
            }
            if let np = win.normPoint {
                let px = drawnImgRect.minX + max(0.02, min(0.98, np.x)) * drawnImgRect.width
                let py = drawnImgRect.maxY - max(0.02, min(0.98, np.y)) * drawnImgRect.height
                // Mini drag vector dashed line from start to target
                if win.lastActionKind == "drag", let nfp = win.normFromPoint {
                    let fx = drawnImgRect.minX + max(0.02, min(0.98, nfp.x)) * drawnImgRect.width
                    let fy = drawnImgRect.maxY - max(0.02, min(0.98, nfp.y)) * drawnImgRect.height
                    ctx.saveGState()
                    ctx.setStrokeColor(win.effectColor.withAlphaComponent(0.92 * fade).cgColor)
                    ctx.setLineWidth(compactCard ? 1.5 : 2.0)
                    ctx.setLineDash(phase: CGFloat(-now * 20.0), lengths: [5.0, 3.5])
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: fx, y: fy))
                    ctx.addLine(to: CGPoint(x: px, y: py))
                    ctx.strokePath()
                    ctx.setLineDash(phase: 0, lengths: [])
                    ctx.setFillColor(win.effectColor.withAlphaComponent(0.95 * fade).cgColor)
                    ctx.fillEllipse(in: CGRect(x: fx - 3, y: fy - 3, width: 6, height: 6))
                    ctx.restoreGState()
                }
                // Expanding ripple
                if fxAge < 0.9 {
                    let t = CGFloat(fxAge / 0.9)
                    let r = (compactCard ? 14.0 : 20.0) * (0.25 + 0.75 * t)
                    let alpha = (1.0 - t) * 0.85
                    ctx.setStrokeColor(win.effectColor.withAlphaComponent(alpha).cgColor)
                    ctx.setLineWidth(1.6)
                    ctx.strokeEllipse(in: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2))
                }
                // Mini AI vector cursor pointer
                drawMiniCursor(ctx: ctx, tip: CGPoint(x: px, y: py), color: win.effectColor, alpha: fade, scale: compactCard ? 0.62 : 0.78)
                // Mini wheel arrow badge
                if (win.lastActionKind == "scroll" || win.lastActionKind == "wheel") && fxAge < 1.3 {
                    let dirSym: String
                    switch win.wheelDirection {
                    case "up", "top": dirSym = "↑"
                    case "left": dirSym = "←"
                    case "right": dirSym = "→"
                    default: dirSym = "↓"
                    }
                    let bAttrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: compactCard ? 9.5 : 11, weight: .bold),
                        .foregroundColor: win.effectColor.withAlphaComponent(fade),
                    ]
                    NSAttributedString(string: dirSym, attributes: bAttrs)
                        .draw(at: CGPoint(x: px + 11, y: py - 14))
                }
            }
        }

        // Register canvas click region
        hitRegions.append(PiPHitRegion(
            rect: rect,
            action: .previewCanvas(win.wid),
            tooltip: win.isVirtualDisplay
                ? "点击窗口主体直接拉回主屏查看 \(win.displayTitle)"
                : (compactCard ? "单击放大预览，双击跳转到 \(win.displayTitle)" : "双击跳转到 \(win.displayTitle)")
        ))

        if compactCard {
            // Grid card bottom metadata strip
            let footerRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: footerH)
            ctx.setFillColor(NSColor(calibratedRed: 0.08, green: 0.11, blue: 0.16, alpha: 0.96).cgColor)
            ctx.fill(footerRect)
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.08).cgColor)
            ctx.fill(CGRect(x: footerRect.minX, y: footerRect.maxY - 1, width: footerRect.width, height: 1))

            // Top-left live status badge when actively operated
            if isActiveNow {
                drawPillBadge(
                    ctx: ctx,
                    text: "● 操控中",
                    x: imageArea.minX + 6,
                    midY: imageArea.maxY - 13,
                    bg: accent.withAlphaComponent(0.88),
                    fg: .white
                )
            } else if win.isVirtualDisplay {
                drawPillBadge(
                    ctx: ctx,
                    text: "虚拟屏",
                    x: imageArea.minX + 6,
                    midY: imageArea.maxY - 13,
                    bg: NSColor(calibratedRed: 0.45, green: 0.25, blue: 0.85, alpha: 0.85),
                    fg: .white
                )
            }

            // Right action buttons inside footer (only shown when window is on main screen; virtual windows recall directly on card click)
            var footerRightLimit = footerRect.maxX - 6
            if !win.isVirtualDisplay {
                let jRect = CGRect(x: footerRect.maxX - 24, y: footerRect.midY - 9, width: 20, height: 18)
                let jHov = (hoverAction == .jumpWindow(win.wid))
                if jHov {
                    let jp = CGPath(roundedRect: jRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
                    ctx.addPath(jp)
                    ctx.setFillColor(accent.withAlphaComponent(0.85).cgColor)
                    ctx.fillPath()
                }
                let jAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 11, weight: .bold),
                    .foregroundColor: jHov ? NSColor.white : accent,
                ]
                let jStr = NSAttributedString(string: "↗", attributes: jAttrs)
                let jSz = jStr.size()
                jStr.draw(at: CGPoint(x: jRect.midX - jSz.width / 2, y: jRect.midY - jSz.height / 2 + 0.5))
                hitRegions.append(PiPHitRegion(rect: jRect, action: .jumpWindow(win.wid), tooltip: "跳转到 \(win.displayTitle)"))
                footerRightLimit = jRect.minX - 4

                if win.wasVirtualDisplay && activeVirtualDisplayQuartzBounds() != nil {
                    let vAttrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
                        .foregroundColor: NSColor.white,
                    ]
                    let vStr = NSAttributedString(string: "回虚拟屏", attributes: vAttrs)
                    let vSz = vStr.size()
                    let vW = vSz.width + 10
                    let vRect = CGRect(x: jRect.minX - vW - 4, y: footerRect.midY - 8.5, width: vW, height: 17)
                    let vHov = (hoverAction == .sendToVirtual(win.wid))
                    let vp = CGPath(roundedRect: vRect, cornerWidth: 8.5, cornerHeight: 8.5, transform: nil)
                    ctx.addPath(vp)
                    ctx.setFillColor(NSColor(calibratedRed: 0.48, green: 0.28, blue: 0.90, alpha: vHov ? 0.96 : 0.78).cgColor)
                    ctx.fillPath()
                    vStr.draw(at: CGPoint(x: vRect.midX - vSz.width / 2, y: vRect.midY - vSz.height / 2 + 0.5))
                    hitRegions.append(PiPHitRegion(rect: vRect, action: .sendToVirtual(win.wid), tooltip: "将 \(win.displayTitle) 送回虚拟屏"))
                    footerRightLimit = vRect.minX - 4
                }
            }

            // App icon + name + latest action in footer
            var fx = footerRect.minX + 7
            if let icon = win.appIcon {
                icon.draw(in: CGRect(x: fx, y: footerRect.midY - 6.5, width: 13, height: 13))
                fx += 17
            }
            let fText = win.lastActionLabel.isEmpty ? win.displayTitle : "\(win.displayTitle) · \(win.lastActionLabel)"
            let fAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.92),
            ]
            let clipped = truncateString(fText, attributes: fAttrs, maxWidth: max(20, footerRightLimit - fx))
            let fStr = NSAttributedString(string: clipped, attributes: fAttrs)
            let fSz = fStr.size()
            fStr.draw(at: CGPoint(x: fx, y: footerRect.midY - fSz.height / 2 + 0.5))
        } else {
            // Focus mode bottom floating action overlay & main-screen buttons
            let overlayH: CGFloat = 28
            let overlayRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: overlayH)
            let gradColors = [
                NSColor(calibratedRed: 0.04, green: 0.06, blue: 0.10, alpha: 0.88).cgColor,
                NSColor(calibratedRed: 0.04, green: 0.06, blue: 0.10, alpha: 0.0).cgColor,
            ] as CFArray
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: gradColors, locations: [0.0, 1.0]) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: overlayRect.midX, y: overlayRect.minY),
                    end: CGPoint(x: overlayRect.midX, y: overlayRect.maxY + 8),
                    options: []
                )
            }

            // On virtual display: no pull button (clicking the window body itself recalls it directly).
            // Once on main screen: show "跳转 ↗", plus "回虚拟屏" if the window came from virtual display.
            var rightMostLeft = rect.maxX - 9
            if !win.isVirtualDisplay {
                let jTitle = "跳转 ↗"
                let jAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
                    .foregroundColor: NSColor.white,
                ]
                let jStr = NSAttributedString(string: jTitle, attributes: jAttrs)
                let jSz = jStr.size()
                let jW = jSz.width + 14
                let jRect = CGRect(x: rect.maxX - jW - 7, y: rect.minY + 5, width: jW, height: 20)
                let jHov = (hoverAction == .jumpWindow(win.wid))
                let jp = CGPath(roundedRect: jRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
                ctx.addPath(jp)
                ctx.setFillColor(accent.withAlphaComponent(jHov ? 0.98 : 0.84).cgColor)
                ctx.fillPath()
                jStr.draw(at: CGPoint(x: jRect.midX - jSz.width / 2, y: jRect.midY - jSz.height / 2 + 0.5))
                hitRegions.append(PiPHitRegion(
                    rect: jRect,
                    action: .jumpWindow(win.wid),
                    tooltip: "切换并聚焦到 \(win.displayTitle)"
                ))
                rightMostLeft = jRect.minX

                if win.wasVirtualDisplay && activeVirtualDisplayQuartzBounds() != nil {
                    let vTitle = "回虚拟屏"
                    let vAttrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                        .foregroundColor: NSColor.white,
                    ]
                    let vStr = NSAttributedString(string: vTitle, attributes: vAttrs)
                    let vSz = vStr.size()
                    let vW = vSz.width + 12
                    let vRect = CGRect(x: jRect.minX - vW - 5, y: rect.minY + 5, width: vW, height: 20)
                    let vHov = (hoverAction == .sendToVirtual(win.wid))
                    let vp = CGPath(roundedRect: vRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
                    ctx.addPath(vp)
                    let vBg = NSColor(calibratedRed: 0.48, green: 0.28, blue: 0.90, alpha: vHov ? 0.96 : 0.78)
                    ctx.setFillColor(vBg.cgColor)
                    ctx.fillPath()
                    vStr.draw(at: CGPoint(x: vRect.midX - vSz.width / 2, y: vRect.midY - vSz.height / 2 + 0.5))
                    hitRegions.append(PiPHitRegion(rect: vRect, action: .sendToVirtual(win.wid), tooltip: "将 \(win.displayTitle) 重新送回虚拟屏后台运行"))
                    rightMostLeft = vRect.minX
                }
            }

            // Left floating status caption
            let age = Int(max(0, now - win.lastActionTime))
            let ageTag = age <= 2 ? "刚刚" : (age < 60 ? "\(age)s前" : "\(age / 60)m前")
            let sub = win.lastActionLabel.isEmpty ? (win.shortSubtitle.isEmpty ? "正在监控窗口" : win.shortSubtitle) : win.lastActionLabel
            let capText = "\(sub) · \(ageTag)"
            let capAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.94),
            ]
            let capClipped = truncateString(capText, attributes: capAttrs, maxWidth: max(30, rightMostLeft - rect.minX - 18))
            let capStr = NSAttributedString(string: capClipped, attributes: capAttrs)
            let capSz = capStr.size()
            capStr.draw(at: CGPoint(x: rect.minX + 9, y: rect.minY + 15 - capSz.height / 2))
        }

        ctx.restoreGState()

        // Inner border on preview card
        ctx.addPath(path)
        let cardBorderColor = isActiveNow
            ? accent.withAlphaComponent(0.85)
            : NSColor.white.withAlphaComponent(0.14)
        ctx.setStrokeColor(cardBorderColor.cgColor)
        ctx.setLineWidth(isActiveNow ? 1.4 : 0.9)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawWindowDockStrip(
        ctx: CGContext,
        rect: CGRect,
        windows: [TrackedTargetWindow],
        accent: NSColor,
        now: CFTimeInterval
    ) {
        let selectedWid = pipController?.selectedWindow()?.wid ?? 0
        var x = rect.minX
        let chipH: CGFloat = 24
        let chipY = rect.midY - chipH / 2
        let gap: CGFloat = 5
        let maxW = rect.maxX

        for (idx, win) in windows.enumerated() {
            let isSel = (win.wid == selectedWid)
            let isLive = (now - win.lastActionTime) < 3.0
            let title = "\(idx + 1). \(win.displayTitle)"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10.5, weight: isSel ? .semibold : .medium),
                .foregroundColor: isSel ? NSColor.white : NSColor.white.withAlphaComponent(0.78),
            ]
            let maxChipTextW: CGFloat = windows.count <= 2 ? 128 : 88
            let clipped = truncateString(title, attributes: attrs, maxWidth: maxChipTextW)
            let tStr = NSAttributedString(string: clipped, attributes: attrs)
            let tSz = tStr.size()
            let dotSpace: CGFloat = 14
            let chipW = min(maxW - x, tSz.width + dotSpace + 14)
            if chipW < 34 { break }

            let chipRect = CGRect(x: x, y: chipY, width: chipW, height: chipH)
            let hovered = (hoverAction == .selectWindow(win.wid))
            let cp = CGPath(roundedRect: chipRect, cornerWidth: chipH / 2, cornerHeight: chipH / 2, transform: nil)

            ctx.addPath(cp)
            let fill = isSel
                ? accent.withAlphaComponent(0.32)
                : (hovered ? NSColor.white.withAlphaComponent(0.14) : NSColor.white.withAlphaComponent(0.06))
            ctx.setFillColor(fill.cgColor)
            ctx.fillPath()

            ctx.addPath(cp)
            let stroke = isSel
                ? accent.withAlphaComponent(0.92)
                : (isLive ? accent.withAlphaComponent(0.55) : NSColor.white.withAlphaComponent(0.12))
            ctx.setStrokeColor(stroke.cgColor)
            ctx.setLineWidth(isSel ? 1.2 : 0.8)
            ctx.strokePath()

            // Active status dot
            let dRect = CGRect(x: chipRect.minX + 7, y: chipRect.midY - 3, width: 6, height: 6)
            let dColor = win.isVirtualDisplay
                ? NSColor(calibratedRed: 0.72, green: 0.50, blue: 1.0, alpha: 1.0)
                : (isLive ? accent : NSColor.white.withAlphaComponent(0.38))
            ctx.setFillColor(dColor.cgColor)
            ctx.fillEllipse(in: dRect)

            tStr.draw(at: CGPoint(x: dRect.maxX + 5, y: chipRect.midY - tSz.height / 2 + 0.5))
            hitRegions.append(PiPHitRegion(
                rect: chipRect,
                action: .selectWindow(win.wid),
                tooltip: "预览 \(win.displayTitle)" + (win.shortSubtitle.isEmpty ? "" : " — \(win.shortSubtitle)")
            ))

            x = chipRect.maxX + gap
            if x + 36 > maxW { break }
        }
    }

    private func drawMiniCursor(ctx: CGContext, tip: CGPoint, color: NSColor, alpha: CGFloat, scale: CGFloat) {
        ctx.saveGState()
        ctx.translateBy(x: tip.x, y: tip.y)
        ctx.scaleBy(x: scale, y: scale)

        // Arrow pointer pointing top-left in Cocoa (tip at 0,0, body down-right -> negative Y in Cocoa)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: 0, y: -19))
        path.addLine(to: CGPoint(x: 5.2, y: -14.2))
        path.addLine(to: CGPoint(x: 9.2, y: -21.5))
        path.addLine(to: CGPoint(x: 12.2, y: -19.8))
        path.addLine(to: CGPoint(x: 8.2, y: -12.6))
        path.addLine(to: CGPoint(x: 14.5, y: -12.6))
        path.closeSubpath()

        ctx.setShadow(offset: CGSize(width: 0, height: -1.5), blur: 3, color: NSColor.black.withAlphaComponent(0.55 * alpha).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(color.withAlphaComponent(alpha).cgColor)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95 * alpha).cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawPillBadge(ctx: CGContext, text: String, x: CGFloat, midY: CGFloat, bg: NSColor, fg: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: fg,
        ]
        let s = NSAttributedString(string: text, attributes: attrs)
        let sz = s.size()
        let r = CGRect(x: x, y: midY - 8.5, width: sz.width + 10, height: 17)
        let p = CGPath(roundedRect: r, cornerWidth: 8.5, cornerHeight: 8.5, transform: nil)
        ctx.addPath(p)
        ctx.setFillColor(bg.cgColor)
        ctx.fillPath()
        s.draw(at: CGPoint(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2 + 0.5))
    }

    private func truncateString(_ s: String, attributes: [NSAttributedString.Key: Any], maxWidth: CGFloat) -> String {
        let full = NSAttributedString(string: s, attributes: attributes)
        if full.size().width <= maxWidth { return s }
        var cur = s
        while cur.count > 2 {
            cur.removeLast()
            let cand = NSAttributedString(string: cur + "…", attributes: attributes)
            if cand.size().width <= maxWidth {
                return cur + "…"
            }
        }
        return cur
    }
}

// ------------------------------------------------------------ PiP Controller --

final class PiPController: @unchecked Sendable {
    weak var owner: OverlayController?
    var config = PiPConfig()

    private(set) var panel: PiPPanel?
    private(set) var view: PiPContentView?
    private(set) var isVisible: Bool = false

    /// User manually clicked × close -> stay closed in "auto" mode until user clicks PiP button or calls pip(show)
    private var userDismissed: Bool = false
    /// Preserved custom drag origin so resizing/re-showing stays where the user put it
    private var customOrigin: CGPoint?

    /// Tracked windows keyed by CGWindowID
    private var trackedByWid: [Int: TrackedTargetWindow] = [:]
    /// Ordered most-recently-active first
    private var windowOrder: [Int] = []
    /// Currently selected wid in focus mode
    private var selectedWid: Int = 0
    /// In-flight async captures keyed by wid
    private var inFlightWids: Set<Int> = []
    private var lastPruneTime: CFTimeInterval = 0
    private var captureTimer: Timer?
    private var lastActivityTime: CFTimeInterval = -100

    private var sckActorAny: Any?

    init(owner: OverlayController) {
        self.owner = owner
        if #available(macOS 14.0, *) {
            self.sckActorAny = SCKCaptureActor()
        }
        if let envMode = ProcessInfo.processInfo.environment["QUIET_PIP"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch envMode {
            case "0", "false", "off", "no":
                config.mode = "off"
            case "1", "true", "always", "on":
                config.mode = "always"
            case "manual":
                config.mode = "manual"
            case "auto":
                config.mode = "auto"
            default:
                break
            }
        }
        if let envLayout = ProcessInfo.processInfo.environment["QUIET_PIP_LAYOUT"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["auto", "focus", "grid"].contains(envLayout) {
            config.layout = envLayout
        }
        if let envCorner = ProcessInfo.processInfo.environment["QUIET_PIP_CORNER"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["bottom_right", "bottom_left", "top_right", "top_left"].contains(envCorner) {
            config.corner = envCorner
        }
    }

    func start() {
        rebuildPanel()
        captureTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.captureTick()
        }
        if let t = captureTimer {
            RunLoop.main.add(t, forMode: .common)
        }
    }

    func shutdown() {
        captureTimer?.invalidate()
        captureTimer = nil
        hide(markUserDismissed: false)
        panel?.close()
        panel = nil
        view = nil
    }

    func rebuildPanel() {
        let wasVisible = isVisible
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        view = nil
        isVisible = false

        let frame = computePanelFrame()
        let p = PiPPanel(frame: frame)
        let v = PiPContentView(frame: CGRect(origin: .zero, size: frame.size))
        v.pipController = self
        p.contentView = v
        panel = p
        view = v

        if wasVisible && config.mode != "off" && !windowOrder.isEmpty {
            show(explicit: false)
        }
    }

    // ------------------------------------------------------------- Queries --

    func trackedCount() -> Int {
        return windowOrder.count
    }

    func orderedWindows() -> [TrackedTargetWindow] {
        return windowOrder.compactMap { trackedByWid[$0] }
    }

    func selectedWindow() -> TrackedTargetWindow? {
        if selectedWid > 0, let w = trackedByWid[selectedWid] { return w }
        if let first = windowOrder.first, let w = trackedByWid[first] { return w }
        return nil
    }

    func effectiveIsGrid() -> Bool {
        if windowOrder.count < 2 { return false }
        if config.layout == "grid" { return true }
        return false
    }

    func isAborted() -> Bool {
        guard let o = owner else { return false }
        return isAbortSentinelActive(o.abortFilePath)
    }

    func accentColor() -> NSColor {
        guard let o = owner else { return colorFromHex("#339CFF") }
        return colorFromHex(o.model.config.accentHex)
    }

    // ------------------------------------------------------- Layout & Size --

    private func computePanelSize() -> CGSize {
        let headerH: CGFloat = 34
        let borderPad: CGFloat = 6
        if effectiveIsGrid() {
            let count = min(6, max(2, windowOrder.count))
            let cols = 2
            let rows = Int(ceil(Double(count) / Double(cols)))
            let cardW = config.gridCardWidth
            let cardH = round(cardW * 0.62) + 26
            let w = borderPad + 16 + CGFloat(cols) * cardW + CGFloat(cols - 1) * 8
            let h = borderPad + headerH + 16 + CGFloat(rows) * cardH + CGFloat(rows - 1) * 8
            return CGSize(width: w, height: h)
        } else {
            let w = config.focusWidth
            let aspect: CGFloat
            if let sel = selectedWindow(), sel.windowBounds.width > 80, sel.windowBounds.height > 80 {
                aspect = max(0.50, min(0.82, sel.windowBounds.height / sel.windowBounds.width))
            } else {
                aspect = 0.625
            }
            let previewH = round((w - 22) * aspect)
            let dockH: CGFloat = 38
            let h = borderPad + headerH + previewH + dockH + 18
            return CGSize(width: w, height: h)
        }
    }

    private func computePanelFrame() -> CGRect {
        let size = computePanelSize()
        let screenFrame = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 16

        if let custom = customOrigin {
            // Keep top-right or origin anchored sensibly within visible screen bounds
            let clampedX = max(screenFrame.minX + 6, min(screenFrame.maxX - size.width - 6, custom.x))
            let clampedY = max(screenFrame.minY + 6, min(screenFrame.maxY - size.height - 6, custom.y))
            return CGRect(origin: CGPoint(x: clampedX, y: clampedY), size: size)
        }

        let x: CGFloat
        let y: CGFloat
        switch config.corner {
        case "bottom_left":
            x = screenFrame.minX + margin
            y = screenFrame.minY + margin
        case "top_right":
            x = screenFrame.maxX - size.width - margin
            y = screenFrame.maxY - size.height - 56
        case "top_left":
            x = screenFrame.minX + margin
            y = screenFrame.maxY - size.height - 56
        default: // bottom_right
            x = screenFrame.maxX - size.width - margin
            y = screenFrame.minY + margin
        }
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    func updatePanelGeometryIfNeeded() {
        guard let p = panel, let v = view else { return }
        let target = computePanelFrame()
        if abs(p.frame.width - target.width) > 1.5 || abs(p.frame.height - target.height) > 1.5 ||
           (customOrigin == nil && (abs(p.frame.origin.x - target.origin.x) > 1.5 || abs(p.frame.origin.y - target.origin.y) > 1.5)) {
            p.setFrame(target, display: true, animate: false)
            v.frame = CGRect(origin: .zero, size: target.size)
            v.needsDisplay = true
        }
    }

    func rememberUserDraggedOrigin(_ origin: CGPoint) {
        customOrigin = origin
    }

    // --------------------------------------------------- Window Registration --

    func recordActivity(
        pid: Int,
        wid: Int,
        app: String,
        title: String,
        kind: String,
        label: String,
        quartzPoint: CGPoint?,
        quartzRect: CGRect?,
        fromQuartzPoint: CGPoint? = nil,
        winRect: CGRect?,
        relRect: CGRect?,
        relFrom: CGPoint? = nil,
        wheelDir: String = "",
        virtualDisplayHint: Bool,
        isBrowser: Bool,
        source: String
    ) {
        guard config.mode != "off" else { return }

        let meta = resolveWindowMetadata(
            pid: pid,
            wid: wid,
            fallbackApp: app,
            fallbackTitle: title,
            hintPoint: quartzPoint,
            hintRect: quartzRect
        )

        let resolvedWid = meta?.wid ?? wid
        let resolvedPid = meta?.pid ?? pid
        guard resolvedWid > 0 else { return }

        let resolvedApp = (meta?.appName.isEmpty == false) ? meta!.appName : app
        let resolvedTitle = !title.isEmpty ? title : (meta?.title ?? "")
        let resolvedBounds = (winRect != nil && winRect!.width > 40 && winRect!.height > 40)
            ? winRect!
            : (meta?.bounds ?? .zero)
        // Prefer real live WindowServer coordinates when available so recalled windows aren't mislabeled as virtual
        let isVirt = (meta != nil) ? meta!.isVirtualDisplay : virtualDisplayHint
        let everVirt = isVirt || virtualDisplayHint
        let now = CACurrentMediaTime()

        let entry: TrackedTargetWindow
        if let existing = trackedByWid[resolvedWid] {
            entry = existing
            if resolvedPid > 0 { entry.pid = resolvedPid }
            if !resolvedApp.isEmpty { entry.appName = resolvedApp }
            if !resolvedTitle.isEmpty { entry.windowTitle = resolvedTitle }
            if resolvedBounds.width > 40 && resolvedBounds.height > 40 {
                entry.windowBounds = resolvedBounds
            }
            entry.isVirtualDisplay = isVirt
            if everVirt { entry.wasVirtualDisplay = true }
            if isBrowser { entry.isBrowser = true }
            if !source.isEmpty { entry.source = source }
        } else {
            entry = TrackedTargetWindow(
                wid: resolvedWid,
                pid: resolvedPid,
                appName: resolvedApp,
                windowTitle: resolvedTitle,
                windowBounds: resolvedBounds,
                isVirtualDisplay: isVirt,
                isBrowser: isBrowser,
                source: source
            )
            if everVirt { entry.wasVirtualDisplay = true }
            trackedByWid[resolvedWid] = entry
        }

        entry.lastActionKind = kind
        if !label.isEmpty {
            entry.lastActionLabel = label
        } else if entry.lastActionLabel.isEmpty {
            entry.lastActionLabel = kind
        }
        entry.lastActionTime = now
        lastActivityTime = now

        // Map action point / rect to normalized 0..1 window coordinates for live mini-cursor overlay
        let fxColor: NSColor
        switch kind {
        case "set", "input", "type":
            fxColor = NSColor(calibratedRed: 0.16, green: 0.78, blue: 0.55, alpha: 1.0)
        case "scroll", "wheel":
            fxColor = NSColor(calibratedRed: 0.66, green: 0.45, blue: 0.98, alpha: 1.0)
        case "drag":
            fxColor = NSColor(calibratedRed: 0.96, green: 0.45, blue: 0.71, alpha: 1.0)
        case "menu":
            fxColor = NSColor(calibratedRed: 0.98, green: 0.62, blue: 0.18, alpha: 1.0)
        default:
            fxColor = accentColor()
        }
        entry.wheelDirection = wheelDir
        entry.normFromPoint = nil

        if let rr = relRect, rr.width > 0, rr.height > 0 {
            entry.normRect = CGRect(
                x: max(0, min(1, rr.origin.x)),
                y: max(0, min(1, rr.origin.y)),
                width: max(0.01, min(1, rr.width)),
                height: max(0.01, min(1, rr.height))
            )
            entry.normPoint = CGPoint(x: entry.normRect!.midX, y: entry.normRect!.midY)
            if let rf = relFrom {
                entry.normFromPoint = CGPoint(x: max(0, min(1, rf.x)), y: max(0, min(1, rf.y)))
            }
            entry.effectColor = fxColor
            entry.effectStartTime = now
        } else if entry.windowBounds.width > 40 && entry.windowBounds.height > 40 {
            let wb = entry.windowBounds
            var updatedFx = false
            if let qr = quartzRect, qr.width > 2, qr.height > 2 {
                let nx = (qr.origin.x - wb.origin.x) / wb.width
                let ny = (qr.origin.y - wb.origin.y) / wb.height
                let nw = qr.width / wb.width
                let nh = qr.height / wb.height
                if nx < 1.05 && ny < 1.05 && nx + nw > -0.05 && ny + nh > -0.05 {
                    let clamped = CGRect(
                        x: max(0, min(0.98, nx)),
                        y: max(0, min(0.98, ny)),
                        width: max(0.01, min(1.0 - max(0, nx), nw)),
                        height: max(0.01, min(1.0 - max(0, ny), nh))
                    )
                    entry.normRect = clamped
                    entry.normPoint = CGPoint(x: clamped.midX, y: clamped.midY)
                    updatedFx = true
                }
            }
            if let qp = quartzPoint {
                let nx = (qp.x - wb.origin.x) / wb.width
                let ny = (qp.y - wb.origin.y) / wb.height
                if nx >= -0.05 && nx <= 1.05 && ny >= -0.05 && ny <= 1.05 {
                    entry.normPoint = CGPoint(x: max(0, min(1, nx)), y: max(0, min(1, ny)))
                    updatedFx = true
                }
            }
            if let fp = fromQuartzPoint {
                let fnx = (fp.x - wb.origin.x) / wb.width
                let fny = (fp.y - wb.origin.y) / wb.height
                if fnx >= -0.05 && fnx <= 1.05 && fny >= -0.05 && fny <= 1.05 {
                    entry.normFromPoint = CGPoint(x: max(0, min(1, fnx)), y: max(0, min(1, fny)))
                    updatedFx = true
                }
            }
            if updatedFx {
                entry.effectColor = fxColor
                entry.effectStartTime = now
            }
        }

        // Move to front of MRU order
        windowOrder.removeAll { $0 == resolvedWid }
        windowOrder.insert(resolvedWid, at: 0)
        while windowOrder.count > config.maxTrackedWindows {
            if let dropped = windowOrder.popLast() {
                trackedByWid.removeValue(forKey: dropped)
            }
        }

        if selectedWid <= 0 || trackedByWid[selectedWid] == nil || config.autoFollow {
            selectedWid = resolvedWid
        }

        // Auto-show policy (respecting userDismissed so closing never feels sticky/annoying)
        if config.mode == "always" || (config.mode == "auto" && !userDismissed) {
            show(explicit: false)
        } else {
            updatePanelGeometryIfNeeded()
        }

        // Immediately trigger a fresh frame capture for this active window
        if isVisible {
            triggerCapture(for: entry, force: true)
            view?.needsDisplay = true
        }
        owner?.syncCapsulePiPState()
    }

    func windowById(_ wid: Int) -> TrackedTargetWindow? {
        return trackedByWid[wid]
    }

    func markWindowReleased(pid: Int) {
        for w in trackedByWid.values where w.pid == pid {
            w.isVirtualDisplay = false
        }
        view?.needsDisplay = true
    }

    func markWindowRecalledFromVirtual(pid: Int) {
        for w in trackedByWid.values where w.pid == pid {
            w.isVirtualDisplay = false
            w.wasVirtualDisplay = true
        }
        view?.needsDisplay = true
    }

    func markWindowOnVirtualDisplay(pid: Int) {
        for w in trackedByWid.values where w.pid == pid {
            w.isVirtualDisplay = true
            w.wasVirtualDisplay = true
        }
        view?.needsDisplay = true
    }

    // --------------------------------------------------- Show / Hide / Tick --

    func show(explicit: Bool) {
        guard config.mode != "off" else { return }
        if explicit {
            userDismissed = false
        }
        if panel == nil { rebuildPanel() }
        updatePanelGeometryIfNeeded()
        guard let p = panel else { return }
        if !isVisible {
            p.orderFrontRegardless()
            isVisible = true
            // Kick off immediate captures for visible window(s)
            for w in visibleWindowsForCapture() {
                triggerCapture(for: w, force: true)
            }
        }
        view?.needsDisplay = true
        owner?.syncCapsulePiPState()
    }

    func hide(markUserDismissed: Bool) {
        if markUserDismissed {
            userDismissed = true
        }
        guard isVisible else {
            owner?.syncCapsulePiPState()
            return
        }
        panel?.orderOut(nil)
        isVisible = false
        owner?.syncCapsulePiPState()
    }

    func toggle() {
        if isVisible {
            hide(markUserDismissed: true)
        } else {
            if config.mode == "off" { config.mode = "manual" }
            show(explicit: true)
        }
    }

    func tickAnimation(now: CFTimeInterval) {
        guard isVisible, let v = view else { return }
        v.pulsePhase = CGFloat(now * 4.5)
        // Only repaint at 60Hz while effects or recent pulse are active; otherwise capture timer repaints
        let anyActiveFx = orderedWindows().contains { (now - $0.effectStartTime) < 3.2 || (now - $0.lastActionTime) < 3.2 }
        if anyActiveFx || v.isHovered || isAborted() {
            v.needsDisplay = true
        }
    }

    private func visibleWindowsForCapture() -> [TrackedTargetWindow] {
        if effectiveIsGrid() {
            return Array(orderedWindows().prefix(6))
        }
        if let sel = selectedWindow() {
            return [sel]
        }
        return []
    }

    private func captureTick() {
        let now = CACurrentMediaTime()

        // Periodically prune closed windows (every 3s)
        if now - lastPruneTime >= 3.0 && !windowOrder.isEmpty {
            lastPruneTime = now
            let alive = existingNormalWindowIds()
            if !alive.isEmpty {
                let beforeCount = windowOrder.count
                windowOrder.removeAll { wid in
                    guard let w = trackedByWid[wid] else { return true }
                    // Keep very fresh entries briefly in case window is still initializing
                    if now - w.lastActionTime < 2.0 { return false }
                    if !alive.contains(wid) {
                        trackedByWid.removeValue(forKey: wid)
                        return true
                    }
                    return false
                }
                if selectedWid > 0 && trackedByWid[selectedWid] == nil {
                    selectedWid = windowOrder.first ?? 0
                }
                if windowOrder.count != beforeCount {
                    if windowOrder.isEmpty && config.mode == "auto" && !config.pinned {
                        hide(markUserDismissed: false)
                    } else {
                        updatePanelGeometryIfNeeded()
                        view?.needsDisplay = true
                        owner?.syncCapsulePiPState()
                    }
                }
            }
        }

        guard isVisible else { return }

        // Auto-hide after inactivity in auto mode (unless pinned or mouse hovering)
        if config.mode == "auto" && !config.pinned && !(view?.isHovered ?? false) && !isAborted() {
            if lastActivityTime > 0 && (now - lastActivityTime) > config.idleTimeout {
                hide(markUserDismissed: false)
                return
            }
        }

        // Adaptive capture cadence: responsive when active, ultra-low CPU when idle
        let targets = visibleWindowsForCapture()
        let baseInterval = 1.0 / max(0.5, min(4.0, config.fps))
        for win in targets {
            let age = now - win.lastActionTime
            let interval: Double
            if age < 5.0 {
                interval = effectiveIsGrid() ? max(0.65, baseInterval * 1.4) : baseInterval
            } else if age < 20.0 {
                interval = effectiveIsGrid() ? 1.5 : 1.0
            } else {
                interval = 2.2
            }
            if (now - win.lastCaptureTime) >= interval {
                triggerCapture(for: win, force: false)
            }
        }
    }

    private func triggerCapture(for win: TrackedTargetWindow, force: Bool) {
        let wid = win.wid
        guard !inFlightWids.contains(wid) else { return }
        if !force && (CACurrentMediaTime() - win.lastCaptureTime) < 0.22 { return }
        inFlightWids.insert(wid)

        let captureWidth = effectiveIsGrid() ? 520 : 780

        if #available(macOS 14.0, *), let sck = sckActorAny as? SCKCaptureActor {
            Task.detached(priority: .utility) { [weak self] in
                var captured: CGImage?
                var scTitle: String?
                var scFrame: CGRect?
                if let res = await sck.capture(wid: wid, targetWidth: captureWidth) {
                    captured = res.image
                    scTitle = res.title
                    scFrame = res.frame
                } else {
                    captured = fallbackCaptureWindowSync(wid: wid)
                }
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.inFlightWids.remove(wid)
                    guard let entry = self.trackedByWid[wid] else { return }
                    entry.lastCaptureTime = CACurrentMediaTime()
                    if let img = captured {
                        entry.lastImage = img
                        entry.captureFailures = 0
                        if let t = scTitle, !t.isEmpty, entry.windowTitle.isEmpty {
                            entry.windowTitle = t
                        }
                        if let f = scFrame, f.width > 40, f.height > 40 {
                            entry.windowBounds = f
                        }
                        self.updatePanelGeometryIfNeeded()
                        self.view?.needsDisplay = true
                    } else {
                        entry.captureFailures += 1
                    }
                }
            }
        } else {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let img = fallbackCaptureWindowSync(wid: wid)
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.inFlightWids.remove(wid)
                    guard let entry = self.trackedByWid[wid] else { return }
                    entry.lastCaptureTime = CACurrentMediaTime()
                    if let img = img {
                        entry.lastImage = img
                        entry.captureFailures = 0
                        self.view?.needsDisplay = true
                    } else {
                        entry.captureFailures += 1
                    }
                }
            }
        }
    }

    // --------------------------------------------------------- UI Actions --

    func handleHitAction(_ action: PiPHitAction) {
        switch action {
        case .closePiP:
            hide(markUserDismissed: true)
        case .toggleAbort:
            guard let o = owner else { return }
            if isAbortSentinelActive(o.abortFilePath) {
                o.resumeOperations()
            } else {
                o.triggerAbort(reason: "用户点击画中画急停按钮", source: "pip")
            }
            view?.needsDisplay = true
        case .toggleLayout:
            config.layout = effectiveIsGrid() ? "focus" : "grid"
            updatePanelGeometryIfNeeded()
            for w in visibleWindowsForCapture() {
                triggerCapture(for: w, force: true)
            }
            view?.needsDisplay = true
        case .togglePin:
            config.pinned.toggle()
            view?.needsDisplay = true
        case .cycleSize:
            switch config.sizePreset {
            case "compact": config.sizePreset = "medium"
            case "medium": config.sizePreset = "large"
            default: config.sizePreset = "compact"
            }
            updatePanelGeometryIfNeeded()
            view?.needsDisplay = true
        case .selectWindow(let wid):
            if trackedByWid[wid] != nil {
                selectedWid = wid
                // If user manually picks an older window, temporarily pause autoFollow only when they pick non-top
                config.autoFollow = (wid == windowOrder.first)
                if effectiveIsGrid() { config.layout = "focus" }
                updatePanelGeometryIfNeeded()
                if let w = trackedByWid[wid] {
                    triggerCapture(for: w, force: true)
                }
                view?.needsDisplay = true
            }
        case .removeWindow(let wid):
            windowOrder.removeAll { $0 == wid }
            trackedByWid.removeValue(forKey: wid)
            if selectedWid == wid { selectedWid = windowOrder.first ?? 0 }
            updatePanelGeometryIfNeeded()
            view?.needsDisplay = true
            owner?.syncCapsulePiPState()
        case .jumpWindow(let wid):
            handleJump(wid: wid)
        case .sendToVirtual(let wid):
            handleSendToVirtual(wid: wid)
        default:
            break
        }
    }

    func handleCanvasSingleClick(wid: Int) {
        // Clicking the preview body of a virtual-display window directly recalls it onto the main screen
        if let win = trackedByWid[wid], win.isVirtualDisplay {
            handleJump(wid: wid)
            return
        }
        if effectiveIsGrid() {
            selectedWid = wid
            config.layout = "focus"
            config.autoFollow = (wid == windowOrder.first)
            updatePanelGeometryIfNeeded()
            if let w = trackedByWid[wid] {
                triggerCapture(for: w, force: true)
            }
            view?.needsDisplay = true
        }
    }

    func handleJump(wid: Int) {
        guard let o = owner, let win = trackedByWid[wid] else { return }
        _ = o.jumpToWindow(pid: win.pid, wid: win.wid, appHint: win.appName)
    }

    func handleSendToVirtual(wid: Int) {
        guard let o = owner, let win = trackedByWid[wid] else { return }
        _ = o.sendWindowBackToVirtualDisplay(pid: win.pid, wid: win.wid, appHint: win.appName)
    }

    // -------------------------------------------------------- IPC Commands --

    func handleIPCCommand(_ obj: [String: Any]) -> [String: Any] {
        let action = (obj["action"] as? String ?? "status").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // Apply optional config parameters alongside any action
        if let m = (obj["mode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["auto", "always", "manual", "off"].contains(m) {
            config.mode = m
            if m == "off" {
                hide(markUserDismissed: false)
            } else if m == "always" && !windowOrder.isEmpty {
                show(explicit: true)
            }
        }
        if let l = (obj["layout"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["auto", "focus", "grid"].contains(l) {
            config.layout = l
        }
        if let sz = (obj["size"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["compact", "medium", "large"].contains(sz) {
            config.sizePreset = sz
        }
        if let corner = (obj["corner"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["bottom_right", "bottom_left", "top_right", "top_left"].contains(corner) {
            config.corner = corner
            customOrigin = nil
        }
        if let fps = (obj["fps"] as? NSNumber)?.doubleValue, fps >= 0.5, fps <= 4.0 {
            config.fps = fps
        }
        if let idle = (obj["idleTimeout"] as? NSNumber)?.doubleValue, idle >= 5.0, idle <= 600.0 {
            config.idleTimeout = idle
        }
        if let pin = obj["pinned"] as? Bool {
            config.pinned = pin
        }
        if let af = obj["autoFollow"] as? Bool {
            config.autoFollow = af
        }

        switch action {
        case "status", "config":
            updatePanelGeometryIfNeeded()
            view?.needsDisplay = true
        case "show", "on":
            if config.mode == "off" { config.mode = "auto" }
            show(explicit: true)
        case "hide", "off":
            if action == "off" { config.mode = "off" }
            hide(markUserDismissed: true)
        case "toggle":
            toggle()
        case "grid":
            config.layout = "grid"
            if config.mode == "off" { config.mode = "auto" }
            show(explicit: true)
        case "focus":
            config.layout = "focus"
            if config.mode == "off" { config.mode = "auto" }
            show(explicit: true)
        case "pin":
            config.pinned = true
            show(explicit: true)
        case "unpin":
            config.pinned = false
            view?.needsDisplay = true
        case "select":
            if let wid = (obj["wid"] as? NSNumber)?.intValue, trackedByWid[wid] != nil {
                selectedWid = wid
                config.autoFollow = false
                if config.mode == "off" { config.mode = "auto" }
                show(explicit: true)
                if let w = trackedByWid[wid] { triggerCapture(for: w, force: true) }
            }
        case "remove":
            if let wid = (obj["wid"] as? NSNumber)?.intValue {
                windowOrder.removeAll { $0 == wid }
                trackedByWid.removeValue(forKey: wid)
                if selectedWid == wid { selectedWid = windowOrder.first ?? 0 }
                updatePanelGeometryIfNeeded()
                view?.needsDisplay = true
                owner?.syncCapsulePiPState()
            }
        case "clear":
            windowOrder.removeAll()
            trackedByWid.removeAll()
            selectedWid = 0
            hide(markUserDismissed: false)
        case "register":
            // Explicit window registration (e.g. from quiet_launch_app / quiet_confine_app)
            let pid = (obj["pid"] as? NSNumber)?.intValue ?? 0
            let wid = (obj["wid"] as? NSNumber)?.intValue ?? 0
            let app = obj["app"] as? String ?? ""
            let title = obj["title"] as? String ?? ""
            let label = obj["label"] as? String ?? "受控界面"
            let isVirt = (obj["virtualDisplay"] as? Bool) ?? false
            let isBrowser = (obj["browser"] as? Bool) ?? false
            let src = obj["source"] as? String ?? "ipc"
            recordActivity(
                pid: pid,
                wid: wid,
                app: app,
                title: title,
                kind: "inspect",
                label: label,
                quartzPoint: nil,
                quartzRect: nil,
                winRect: nil,
                relRect: nil,
                virtualDisplayHint: isVirt,
                isBrowser: isBrowser,
                source: src
            )
        case "release":
            if let pid = (obj["pid"] as? NSNumber)?.intValue, pid > 0 {
                markWindowReleased(pid: pid)
            }
        case "bring_to_main":
            let reqWid = (obj["wid"] as? NSNumber)?.intValue ?? 0
            let target = (reqWid > 0 ? trackedByWid[reqWid] : nil) ?? selectedWindow()
            if let win = target, let o = owner {
                return o.jumpToWindow(pid: win.pid, wid: win.wid, appHint: win.appName)
            }
            return ["ok": false, "error": "no tracked window to bring to main screen"]
        case "send_to_virtual":
            let reqWid = (obj["wid"] as? NSNumber)?.intValue ?? 0
            let target = (reqWid > 0 ? trackedByWid[reqWid] : nil) ?? selectedWindow()
            if let win = target, let o = owner {
                return o.sendWindowBackToVirtualDisplay(pid: win.pid, wid: win.wid, appHint: win.appName)
            }
            return ["ok": false, "error": "no tracked window to send to virtual display"]
        default:
            return ["ok": false, "error": "unknown pip action: \(action)"]
        }

        return statusDict()
    }

    func statusDict() -> [String: Any] {
        let now = CACurrentMediaTime()
        return [
            "ok": true,
            "visible": isVisible,
            "mode": config.mode,
            "layout": config.layout,
            "effectiveLayout": effectiveIsGrid() ? "grid" : "focus",
            "size": config.sizePreset,
            "corner": config.corner,
            "fps": config.fps,
            "idleTimeout": config.idleTimeout,
            "pinned": config.pinned,
            "autoFollow": config.autoFollow,
            "userDismissed": userDismissed,
            "selectedWid": selectedWid,
            "windowCount": windowOrder.count,
            "windows": orderedWindows().map { $0.toDict(now: now, selectedWid: selectedWid) },
        ]
    }
}
