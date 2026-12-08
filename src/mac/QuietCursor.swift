// quiet-cursor — 零干扰 macOS 原生 AI 专属光标与操作轨迹覆层守护进程。
//
// 设计原则：
//   1. 绝不抢焦点、绝不置顶宿主窗口：NSApplication(.accessory) + NSPanel(.borderless, .nonactivatingPanel)，
//      重写 canBecomeKey = false / canBecomeMain = false，并设置 ignoresMouseEvents = true（100% 鼠标穿透）。
//   2. 精准多屏坐标映射：将 AXUIElement / CGDisplayBounds 的 Quartz 左上角坐标系精准换算为 AppKit 左下角坐标系，
//      并为每块屏幕独立挂载轻量化透明覆层，空闲时自动淡出并 orderOut 释放合成器开销。
//   3. 杜绝“幽灵光标”残留：内置空闲自动淡出看门狗（默认 2.8s）、SIGTERM/SIGINT 清理及可选父进程退出看门狗。
//   4. 极速本机 Unix Domain Socket（JSONL）IPC：供 quiet-mac / 外部脚本毫秒级推送轨迹、高亮框与动效事件。

import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore
import Darwin

// ------------------------------------------------------------ Configuration --

struct CursorConfig {
    var enabled: Bool = true
    var accentHex: String = "#339CFF"
    var showLabel: Bool = true
    var showTrail: Bool = true
    var showBox: Bool = true
    var showStatus: Bool = true
    var escAbort: Bool = true
    /// window (default: sandwich directly above target wid & hide when occluded) | visible_only | always_top
    var layerMode: String = "window"
    var idleTimeout: Double = 2.8
    var fadeDuration: Double = 0.45
}

func defaultSocketPath() -> String {
    if let env = ProcessInfo.processInfo.environment["QUIET_CURSOR_SOCKET"], !env.isEmpty {
        return env
    }
    return "/tmp/quiet-cursor-\(getuid()).sock"
}

func defaultAbortFilePath() -> String {
    if let env = ProcessInfo.processInfo.environment["QUIET_ABORT_FILE"], !env.isEmpty {
        return env
    }
    return "/tmp/quiet-computer-use-abort-\(getuid())"
}

func isAbortSentinelActive(_ path: String = defaultAbortFilePath()) -> Bool {
    return FileManager.default.fileExists(atPath: path)
}

func writeAbortSentinel(reason: String, source: String, path: String = defaultAbortFilePath()) {
    let payload: [String: Any] = [
        "aborted": true,
        "reason": reason,
        "source": source,
        "ts": Int(Date().timeIntervalSince1970),
        "pid": Int(getpid()),
    ]
    if let data = try? JSONSerialization.data(withJSONObject: payload) {
        let tmp = path + ".tmp.\(getpid())"
        try? data.write(to: URL(fileURLWithPath: tmp), options: .atomic)
        chmod(tmp, 0o600)
        _ = Darwin.rename(tmp, path)
    }
}

func clearAbortSentinel(_ path: String = defaultAbortFilePath()) {
    unlink(path)
}

func pauseMarkerPathForPid(_ pid: Int) -> String {
    return "/tmp/quiet-win-pause-\(getuid())-\(pid)"
}

func markVirtualConfinementPaused(pid: Int, reason: String) {
    guard pid > 0 else { return }
    let path = pauseMarkerPathForPid(pid)
    let payload: [String: Any] = [
        "pid": pid,
        "reason": reason,
        "ts": Int(Date().timeIntervalSince1970),
    ]
    if let data = try? JSONSerialization.data(withJSONObject: payload) {
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        chmod(path, 0o600)
    }
}

func clearVirtualConfinementPaused(pid: Int) {
    guard pid > 0 else { return }
    unlink(pauseMarkerPathForPid(pid))
}

func parkedMarkerPathForPid(_ pid: Int) -> String {
    return "/tmp/quiet-win-parked-\(getuid())-\(pid)"
}

func markParkedOnVirtual(pid: Int) {
    guard pid > 0 else { return }
    let path = parkedMarkerPathForPid(pid)
    try? "\(Int(Date().timeIntervalSince1970))".write(toFile: path, atomically: true, encoding: .utf8)
    chmod(path, 0o600)
}

func clearParkedOnVirtual(pid: Int) {
    guard pid > 0 else { return }
    unlink(parkedMarkerPathForPid(pid))
}

func isParkedOnVirtual(pid: Int) -> Bool {
    guard pid > 0 else { return false }
    return FileManager.default.fileExists(atPath: parkedMarkerPathForPid(pid))
}

func launchGuardLeasePath(bundleId: String) -> String {
    let safe = bundleId.replacingOccurrences(of: "/", with: "_")
    return "/tmp/quiet-win-guard-\(getuid())/\(safe).json"
}

func hasActiveLaunchGuardLease(bundleId: String) -> Bool {
    guard !bundleId.isEmpty else { return false }
    let path = launchGuardLeasePath(bundleId: bundleId)
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let untilMs = (obj["suppressRecallUntilMs"] as? NSNumber)?.int64Value else {
        return false
    }
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
    if nowMs > untilMs {
        unlink(path)
        return false
    }
    return true
}

func clearLaunchGuardLease(bundleId: String) {
    guard !bundleId.isEmpty else { return }
    unlink(launchGuardLeasePath(bundleId: bundleId))
}

func isGenuineUserSwitchGestureHID() -> Bool {
    let src = CGEventSourceStateID.hidSystemState
    let mouseDownAge = CGEventSource.secondsSinceLastEventType(src, eventType: .leftMouseDown)
    let mouseUpAge   = CGEventSource.secondsSinceLastEventType(src, eventType: .leftMouseUp)
    let flagsAge     = CGEventSource.secondsSinceLastEventType(src, eventType: .flagsChanged)
    let keyDownAge   = CGEventSource.secondsSinceLastEventType(src, eventType: .keyDown)
    if min(mouseDownAge, mouseUpAge) < 0.55 {
        if let mouseLoc = CGEvent(source: nil)?.location {
            if mouseLoc.y <= 38.0 { return true }
            if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
                let owners: Set<String> = ["Dock", "Spotlight", "SystemUIServer", "Control Center"]
                for info in list {
                    guard let owner = info[kCGWindowOwnerName as String] as? String, owners.contains(owner) else { continue }
                    let layer = info[kCGWindowLayer as String] as? Int ?? -1
                    if owner == "Dock" && layer < 10 { continue }
                    guard let b = info[kCGWindowBounds as String] as? [String: Double] else { continue }
                    let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
                    if rect.width >= 30 && rect.height >= 24 && rect.insetBy(dx: -10, dy: -10).contains(mouseLoc) {
                        return true
                    }
                }
            }
        }
    }
    if flagsAge < 0.45 && keyDownAge < 1.20 {
        return true
    }
    return false
}

func physicalScreensQuartzBounds() -> [CGRect] {
    var rects: [CGRect] = []
    let pH = primaryScreenHeight()
    for scr in NSScreen.screens {
        let name = scr.localizedName.lowercased()
        if name.contains("virtual") || name.contains("quiet") { continue }
        let num = (scr.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        if num != 0 {
            rects.append(CGDisplayBounds(num))
        } else {
            let f = scr.frame
            rects.append(CGRect(x: f.origin.x, y: pH - (f.origin.y + f.height), width: f.width, height: f.height))
        }
    }
    if rects.isEmpty {
        rects.append(CGDisplayBounds(CGMainDisplayID()))
    }
    return rects
}

/// 判断一个窗口矩形是否落在虚拟屏上，或完全脱出所有物理显示器可见区域（兼容右下角探出虚拟屏边界的窗口，如 UTM）。
func isWindowRectOutsidePhysicalOrOnVirtual(_ rect: CGRect) -> Bool {
    if let vRect = activeVirtualDisplayQuartzBounds() {
        let vInter = vRect.intersection(rect)
        if !vInter.isNull && vInter.width > 20 && vInter.height > 20 {
            return true
        }
    }
    let phys = physicalScreensQuartzBounds()
    for p in phys {
        let inter = p.intersection(rect)
        if !inter.isNull && inter.width >= min(120, rect.width * 0.3) && inter.height >= min(80, rect.height * 0.3) {
            return false
        }
    }
    return true
}

func mainVisibleQuartzBounds() -> CGRect {
    let full = CGDisplayBounds(CGMainDisplayID())
    if let mainScr = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main {
        let vf = mainScr.visibleFrame
        let h = mainScr.frame.height
        let qY = h - (vf.origin.y + vf.height)
        if vf.width >= 300 && vf.height >= 200 {
            return CGRect(x: vf.origin.x, y: qY, width: vf.width, height: vf.height)
        }
    }
    return CGRect(x: full.origin.x, y: full.origin.y + 32, width: full.width, height: max(200, full.height - 96))
}

func activeVirtualDisplayQuartzBounds() -> CGRect? {
    for scr in NSScreen.screens {
        let name = scr.localizedName.lowercased()
        if name.contains("virtual") || name.contains("quiet") {
            let num = (scr.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            if num != 0 {
                return CGDisplayBounds(num)
            }
            let pH = primaryScreenHeight()
            let f = scr.frame
            return CGRect(x: f.origin.x, y: pH - (f.origin.y + f.height), width: f.width, height: f.height)
        }
    }
    return nil
}

func colorFromHex(_ hex: String, alpha: CGFloat = 1.0) -> NSColor {
    var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6, let val = UInt32(s, radix: 16) else {
        return NSColor(calibratedRed: 0.20, green: 0.61, blue: 1.0, alpha: alpha)
    }
    let r = CGFloat((val >> 16) & 0xFF) / 255.0
    let g = CGFloat((val >> 8) & 0xFF) / 255.0
    let b = CGFloat(val & 0xFF) / 255.0
    return NSColor(calibratedRed: r, green: g, blue: b, alpha: alpha)
}

func logErr(_ msg: String) {
    FileHandle.standardError.write(("[quiet-cursor] " + msg + "\n").data(using: .utf8)!)
}

// ---------------------------------------------------- Coordinate Conversion --

/// 返回主屏（Quartz 原点所在屏幕）的高度，用于 Quartz(左上) <-> Cocoa(左下) 坐标转换。
func primaryScreenHeight() -> CGFloat {
    if let main = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
        return main.frame.height
    }
    let b = CGDisplayBounds(CGMainDisplayID())
    return b.height > 0 ? b.height : (NSScreen.main?.frame.height ?? 1080)
}

func quartzPointToCocoa(_ p: CGPoint) -> CGPoint {
    let h = primaryScreenHeight()
    return CGPoint(x: p.x, y: h - p.y)
}

func quartzRectToCocoa(_ r: CGRect) -> CGRect {
    let h = primaryScreenHeight()
    return CGRect(x: r.origin.x, y: h - (r.origin.y + r.size.height), width: r.size.width, height: r.size.height)
}

// ----------------------------------------------------------- Visual State --

struct TrailPoint {
    let point: CGPoint   // Cocoa global coordinates
    let time: CFTimeInterval
}

struct RippleEffect {
    let center: CGPoint  // Cocoa global coordinates
    let startTime: CFTimeInterval
    let duration: CFTimeInterval
    let maxRadius: CGFloat
    let color: NSColor
}

struct HighlightBox {
    let rect: CGRect     // Cocoa global coordinates
    let startTime: CFTimeInterval
    let duration: CFTimeInterval
    let kind: String
    let color: NSColor
}

final class CursorVisualModel {
    var config = CursorConfig()

    // Cursor position in Cocoa global coordinates
    var hasPosition: Bool = false
    var currentPos: CGPoint = .zero

    // Active Bezier travel animation
    var animActive: Bool = false
    var animStart: CFTimeInterval = 0
    var animDuration: CFTimeInterval = 0.25
    var p0: CGPoint = .zero
    var p1: CGPoint = .zero
    var p2: CGPoint = .zero
    var p3: CGPoint = .zero

    // Click press micro-bounce
    var clickBounceStart: CFTimeInterval = -10

    // Drag gesture visual state (Cocoa global coordinates)
    var dragOrigin: CGPoint?
    var dragEndTime: CFTimeInterval = -10
    var dragFadeDuration: CFTimeInterval = 0.55
    var isDragActive: Bool = false

    // Scroll-wheel directional indicator state
    var wheelDirection: String = ""
    var wheelTime: CFTimeInterval = -10

    // Trail, ripples, highlight boxes, badge
    var trail: [TrailPoint] = []
    var ripples: [RippleEffect] = []
    var boxes: [HighlightBox] = []

    var labelText: String = ""
    var badgeKind: String = ""
    var badgeTime: CFTimeInterval = -10

    var lastActivityTime: CFTimeInterval = -100
    var masterAlpha: CGFloat = 0.0
    var isVisible: Bool = false

    func easeInOutCubic(_ t: CGFloat) -> CGFloat {
        return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    func evalBezier(_ t: CGFloat) -> CGPoint {
        let u = 1 - t
        let tt = t * t
        let uu = u * u
        let uuu = uu * u
        let ttt = tt * t
        let x = uuu * p0.x + 3 * uu * t * p1.x + 3 * u * tt * p2.x + ttt * p3.x
        let y = uuu * p0.y + 3 * uu * t * p1.y + 3 * u * tt * p2.y + ttt * p3.y
        return CGPoint(x: x, y: y)
    }

    func handleEvent(
        kind: String,
        quartzPoint: CGPoint?,
        quartzRect: CGRect?,
        fromQuartzPoint: CGPoint? = nil,
        wheelDir: String = "",
        label: String,
        app: String,
        durationOverride: Double?
    ) {
        guard config.enabled else { return }
        let now = CACurrentMediaTime()

        // Determine target Cocoa point
        var targetCocoa: CGPoint?
        var boxCocoa: CGRect?
        if let qr = quartzRect, qr.width > 0, qr.height > 0 {
            let cr = quartzRectToCocoa(qr)
            boxCocoa = cr
            targetCocoa = CGPoint(x: cr.midX, y: cr.midY)
        }
        if let qp = quartzPoint {
            targetCocoa = quartzPointToCocoa(qp)
        }
        guard let dest = targetCocoa else { return }

        let accent = colorFromHex(config.accentHex)
        let actionColor: NSColor
        switch kind {
        case "set", "input":
            actionColor = NSColor(calibratedRed: 0.16, green: 0.78, blue: 0.55, alpha: 1.0)
        case "scroll", "wheel":
            actionColor = NSColor(calibratedRed: 0.66, green: 0.45, blue: 0.98, alpha: 1.0)
        case "drag":
            actionColor = NSColor(calibratedRed: 0.96, green: 0.45, blue: 0.71, alpha: 1.0)
        case "menu":
            actionColor = NSColor(calibratedRed: 0.98, green: 0.62, blue: 0.18, alpha: 1.0)
        case "shot":
            actionColor = NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 1.0)
        default:
            actionColor = accent
        }

        // Starting position: for drag use explicit fromQuartzPoint; else current cursor or nearby offset
        let startPt: CGPoint
        if kind == "drag", let fp = fromQuartzPoint {
            startPt = quartzPointToCocoa(fp)
            currentPos = startPt
            hasPosition = true
            trail.removeAll()
        } else if hasPosition && (now - lastActivityTime) < (config.idleTimeout + 2.0) {
            startPt = currentPos
        } else {
            startPt = CGPoint(x: dest.x - 42, y: dest.y + 32)
            currentPos = startPt
            hasPosition = true
            trail.removeAll()
        }

        let dx = dest.x - startPt.x
        let dy = dest.y - startPt.y
        let dist = hypot(dx, dy)

        if kind == "drag", dist >= 3.0 {
            let dur = durationOverride ?? min(0.85, max(0.24, Double(dist) / 900.0))
            // Straight smooth drag trajectory matching real mouse-down drag vector
            p0 = startPt
            p1 = CGPoint(x: startPt.x + dx * 0.33, y: startPt.y + dy * 0.33)
            p2 = CGPoint(x: startPt.x + dx * 0.67, y: startPt.y + dy * 0.67)
            p3 = dest
            animStart = now
            animDuration = dur
            animActive = true
            dragOrigin = startPt
            isDragActive = true
            dragEndTime = now + dur
        } else if dist >= 3.0 {
            let dur = durationOverride ?? min(0.42, max(0.16, Double(dist) / 1400.0))
            // Build natural subtle Bezier arc perpendicular to movement direction
            let nx = -dy / dist
            let ny = dx / dist
            let bend = min(68.0, max(12.0, dist * 0.14)) * (dx >= 0 ? 1.0 : -1.0)
            p0 = startPt
            p3 = dest
            p1 = CGPoint(x: startPt.x + dx * 0.30 + nx * bend, y: startPt.y + dy * 0.30 + ny * bend)
            p2 = CGPoint(x: startPt.x + dx * 0.72 + nx * bend * 0.5, y: startPt.y + dy * 0.72 + ny * bend * 0.5)
            animStart = now
            animDuration = dur
            animActive = true
            isDragActive = false
        } else {
            currentPos = dest
            animActive = false
            isDragActive = false
        }

        // Effects triggered at arrival (or immediately for short hops)
        let arrivalDelay = animActive ? animDuration * 0.85 : 0.0
        let effectStart = now + arrivalDelay

        if config.showBox, let rect = boxCocoa {
            let boxDur: CFTimeInterval = (kind == "shot") ? 0.85 : 1.25
            boxes.append(HighlightBox(rect: rect, startTime: now, duration: boxDur, kind: kind, color: actionColor))
            if boxes.count > 6 { boxes.removeFirst(boxes.count - 6) }
        }

        switch kind {
        case "press", "click", "menu":
            clickBounceStart = effectStart
            ripples.append(RippleEffect(center: dest, startTime: effectStart, duration: 0.62, maxRadius: 34, color: actionColor))
            ripples.append(RippleEffect(center: dest, startTime: effectStart + 0.09, duration: 0.56, maxRadius: 22, color: .white))
        case "drag":
            ripples.append(RippleEffect(center: startPt, startTime: now, duration: 0.45, maxRadius: 18, color: actionColor))
            ripples.append(RippleEffect(center: dest, startTime: now + animDuration, duration: 0.58, maxRadius: 28, color: actionColor))
        case "set", "input":
            ripples.append(RippleEffect(center: dest, startTime: effectStart, duration: 0.55, maxRadius: 24, color: actionColor))
        case "scroll", "wheel":
            wheelDirection = wheelDir.isEmpty ? "down" : wheelDir
            wheelTime = now
            ripples.append(RippleEffect(center: dest, startTime: effectStart, duration: 0.55, maxRadius: 26, color: actionColor))
        case "shot":
            // Camera flash corner brackets are rendered via HighlightBox with kind == "shot"
            break
        default:
            break
        }
        if ripples.count > 10 { ripples.removeFirst(ripples.count - 10) }

        if !label.isEmpty || !app.isEmpty {
            let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedApp = app.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedApp.isEmpty && !trimmedLabel.isEmpty {
                labelText = "\(trimmedApp) · \(trimmedLabel)"
            } else {
                labelText = trimmedLabel.isEmpty ? trimmedApp : trimmedLabel
            }
            if labelText.count > 44 {
                labelText = String(labelText.prefix(43)) + "…"
            }
            badgeKind = kind
            badgeTime = now
        }

        lastActivityTime = now + arrivalDelay
        masterAlpha = 1.0
        isVisible = true
    }

    func hideNow() {
        animActive = false
        isDragActive = false
        dragOrigin = nil
        trail.removeAll()
        ripples.removeAll()
        boxes.removeAll()
        masterAlpha = 0.0
        isVisible = false
        lastActivityTime = -100
    }

    /// 推进一帧动画状态；返回 true 表示当前仍有可见内容需要绘制。
    func tick(now: CFTimeInterval) -> Bool {
        guard isVisible else { return false }

        // Advance Bezier animation
        if animActive {
            let rawT = CGFloat((now - animStart) / max(0.001, animDuration))
            if rawT >= 1.0 {
                currentPos = p3
                animActive = false
                isDragActive = false
            } else if rawT >= 0 {
                currentPos = evalBezier(easeInOutCubic(rawT))
            }
            if config.showTrail {
                if let last = trail.last {
                    if hypot(currentPos.x - last.point.x, currentPos.y - last.point.y) >= 2.0 {
                        trail.append(TrailPoint(point: currentPos, time: now))
                    }
                } else {
                    trail.append(TrailPoint(point: currentPos, time: now))
                }
            }
        }
        if dragOrigin != nil && !isDragActive && (now - dragEndTime) > dragFadeDuration {
            dragOrigin = nil
        }

        // Prune aged trail points (0.58s lifetime)
        let trailLifetime: CFTimeInterval = 0.58
        trail.removeAll { now - $0.time > trailLifetime }
        if trail.count > 48 {
            trail.removeFirst(trail.count - 48)
        }

        // Prune finished ripples & highlight boxes
        ripples.removeAll { now - $0.startTime > $0.duration }
        boxes.removeAll { now - $0.startTime > $0.duration }

        // Idle fade watchdog
        let idleElapsed = now - lastActivityTime
        if idleElapsed > config.idleTimeout {
            let fadeProgress = (idleElapsed - config.idleTimeout) / max(0.05, config.fadeDuration)
            if fadeProgress >= 1.0 {
                hideNow()
                return false
            }
            masterAlpha = CGFloat(max(0.0, 1.0 - fadeProgress))
        } else {
            masterAlpha = 1.0
        }

        return true
    }
}

// ----------------------------------------- Window Visibility & Occlusion --

struct TargetVisibility {
    let foundOnScreen: Bool
    let resolvedWid: Int
    let anchorWid: Int
    let windowBounds: CGRect?
    let centerOccluded: Bool
    let fullyOccluded: Bool
}

/// 按 WindowServer 前到后真实 Z-order 检查目标窗口/控件是否被外部前台窗口遮挡。
/// 关键修复：绝不将目标进程自身（owner == targetPid）的子窗/悬浮条/工具提示误判为遮挡物！
func inspectTargetVisibility(targetPid: Int, targetWid: Int, quartzPoint: CGPoint?, quartzRect: CGRect?) -> TargetVisibility {
    let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
        return TargetVisibility(foundOnScreen: false, resolvedWid: targetWid, anchorWid: targetWid, windowBounds: nil, centerOccluded: false, fullyOccluded: false)
    }

    let myPid = Int(getpid())
    let centerPt: CGPoint? = quartzPoint ?? quartzRect.map { CGPoint(x: $0.midX, y: $0.midY) }

    var externalOccluders: [CGRect] = []
    var samePidAbove: [(wid: Int, occluderCountAtHit: Int)] = []
    var fallbackPidWid: Int = 0
    var fallbackPidBounds: CGRect?
    var fallbackPidOccluders: [CGRect] = []

    func checkSamples(against rects: [CGRect]) -> (center: Bool, all: Bool) {
        guard !rects.isEmpty else { return (false, false) }
        var samplePts: [CGPoint] = []
        if let c = centerPt { samplePts.append(c) }
        if let r = quartzRect, r.width > 8, r.height > 8 {
            let insetX = min(6.0, r.width * 0.2)
            let insetY = min(6.0, r.height * 0.2)
            samplePts.append(CGPoint(x: r.minX + insetX, y: r.minY + insetY))
            samplePts.append(CGPoint(x: r.maxX - insetX, y: r.minY + insetY))
            samplePts.append(CGPoint(x: r.minX + insetX, y: r.maxY - insetY))
            samplePts.append(CGPoint(x: r.maxX - insetX, y: r.maxY - insetY))
        }
        guard !samplePts.isEmpty else { return (false, false) }
        let centerCovered = centerPt.map { pt in rects.contains { $0.contains(pt) } } ?? false
        let allCovered = samplePts.allSatisfy { pt in rects.contains { $0.contains(pt) } }
        return (centerCovered, allCovered)
    }

    // Choose highest contiguous same-PID window above targetWid WITHOUT crossing any external app window
    func bestAnchor(for baseWid: Int, occluderCount: Int) -> Int {
        if let contiguous = samePidAbove.first(where: { $0.occluderCountAtHit == occluderCount }) {
            return contiguous.wid
        }
        return baseWid
    }

    for w in list {
        let owner = w[kCGWindowOwnerPID as String] as? Int ?? 0
        if owner == myPid { continue }
        let layer = w[kCGWindowLayer as String] as? Int ?? -1
        if layer != 0 { continue }
        let alpha = w[kCGWindowAlpha as String] as? Double ?? 1.0
        if alpha <= 0.05 { continue }
        let bDict = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
        let rect = CGRect(x: bDict["X"] ?? 0, y: bDict["Y"] ?? 0, width: bDict["Width"] ?? 0, height: bDict["Height"] ?? 0)
        if rect.width < 20 || rect.height < 20 { continue }
        let wid = w[kCGWindowNumber as String] as? Int ?? 0

        if targetWid > 0 && wid == targetWid {
            let occ = checkSamples(against: externalOccluders)
            let anchor = bestAnchor(for: wid, occluderCount: externalOccluders.count)
            return TargetVisibility(foundOnScreen: true, resolvedWid: wid, anchorWid: anchor, windowBounds: rect, centerOccluded: occ.center, fullyOccluded: occ.all)
        }

        if targetPid > 0 && owner == targetPid {
            if targetWid <= 0 {
                let matchesPt = centerPt.map { rect.contains($0) } ?? false
                let matchesRect = quartzRect.map { rect.intersects($0) } ?? false
                if matchesPt || matchesRect {
                    let occ = checkSamples(against: externalOccluders)
                    let anchor = bestAnchor(for: wid, occluderCount: externalOccluders.count)
                    return TargetVisibility(foundOnScreen: true, resolvedWid: wid, anchorWid: anchor, windowBounds: rect, centerOccluded: occ.center, fullyOccluded: occ.all)
                }
                if fallbackPidWid == 0 {
                    fallbackPidWid = wid
                    fallbackPidBounds = rect
                    fallbackPidOccluders = externalOccluders
                }
            } else {
                // Same-app sibling/child/popover window sitting above targetWid -> never treat as external occluder!
                samePidAbove.append((wid: wid, occluderCountAtHit: externalOccluders.count))
            }
            continue
        }

        // Only external applications' opaque normal-layer windows count as occluders
        externalOccluders.append(rect)
    }

    if fallbackPidWid > 0 {
        let occ = checkSamples(against: fallbackPidOccluders)
        return TargetVisibility(foundOnScreen: true, resolvedWid: fallbackPidWid, anchorWid: fallbackPidWid, windowBounds: fallbackPidBounds, centerOccluded: occ.center, fullyOccluded: occ.all)
    }

    return TargetVisibility(foundOnScreen: false, resolvedWid: 0, anchorWid: 0, windowBounds: nil, centerOccluded: true, fullyOccluded: true)
}

func frontmostNormalWindowId() -> Int {
    guard let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return 0 }
    let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return 0 }
    for w in list {
        let owner = w[kCGWindowOwnerPID as String] as? Int ?? 0
        let layer = w[kCGWindowLayer as String] as? Int ?? -1
        let bDict = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
        if owner == Int(frontPid) && layer == 0 && (bDict["Width"] ?? 0) > 40 && (bDict["Height"] ?? 0) > 40 {
            return w[kCGWindowNumber as String] as? Int ?? 0
        }
    }
    return 0
}

// ------------------------------------------------------- Non-Activating UI --

final class PassiveOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(frame: CGRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Explicitly disable floating panel elevation so level = .normal truly stays at WindowServer layer 0
        isFloatingPanel = false
        level = .normal
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    // Prevent AppKit from clamping overlay frames when moving/spanning across physical + virtual screens
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        return frameRect
    }
}

final class CursorCanvasView: NSView {
    unowned let model: CursorVisualModel
    var screenOrigin: CGPoint = .zero

    init(frame: CGRect, model: CursorVisualModel, screenOrigin: CGPoint) {
        self.model = model
        self.screenOrigin = screenOrigin
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    private func toLocal(_ globalPt: CGPoint) -> CGPoint {
        return CGPoint(x: globalPt.x - screenOrigin.x, y: globalPt.y - screenOrigin.y)
    }

    private func toLocal(_ globalRect: CGRect) -> CGRect {
        return CGRect(
            x: globalRect.origin.x - screenOrigin.x,
            y: globalRect.origin.y - screenOrigin.y,
            width: globalRect.width,
            height: globalRect.height
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard model.isVisible, model.masterAlpha > 0.005 else { return }
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let now = CACurrentMediaTime()
        let alpha = model.masterAlpha
        let accent = colorFromHex(model.config.accentHex)

        ctx.saveGState()
        ctx.setAlpha(alpha)

        // 1. Target Highlight Boxes
        if model.config.showBox {
            for box in model.boxes {
                let localRect = toLocal(box.rect)
                guard localRect.intersects(bounds.insetBy(dx: -40, dy: -40)) else { continue }
                let progress = CGFloat(max(0, min(1, (now - box.startTime) / box.duration)))
                let fade = progress < 0.72 ? 1.0 : max(0, (1.0 - progress) / 0.28)
                let pulse = 1.0 + 0.02 * sin(progress * .pi * 3.0)
                let drawRect = localRect.insetBy(dx: -2 * pulse, dy: -2 * pulse)

                if box.kind == "shot" {
                    drawCameraBrackets(ctx: ctx, rect: drawRect, color: box.color, fade: fade)
                } else {
                    let radius = min(8.0, min(drawRect.width, drawRect.height) * 0.22)
                    let path = CGPath(roundedRect: drawRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

                    ctx.saveGState()
                    ctx.addPath(path)
                    ctx.setFillColor(box.color.withAlphaComponent(0.11 * fade).cgColor)
                    ctx.fillPath()

                    ctx.addPath(path)
                    ctx.setStrokeColor(box.color.withAlphaComponent(0.92 * fade).cgColor)
                    ctx.setLineWidth(2.0)
                    ctx.setShadow(offset: .zero, blur: 6.0, color: box.color.withAlphaComponent(0.55 * fade).cgColor)
                    ctx.strokePath()
                    ctx.restoreGState()
                }
            }
        }

        // 2. Trajectory Trail Ribbon
        if model.config.showTrail && model.trail.count >= 2 {
            let trailLifetime: CFTimeInterval = 0.58
            ctx.saveGState()
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            for i in 1..<model.trail.count {
                let a = model.trail[i - 1]
                let b = model.trail[i]
                let age = now - b.time
                let life = CGFloat(max(0.0, 1.0 - age / trailLifetime))
                if life <= 0.01 { continue }
                let pA = toLocal(a.point)
                let pB = toLocal(b.point)
                if !bounds.insetBy(dx: -30, dy: -30).contains(pA) && !bounds.insetBy(dx: -30, dy: -30).contains(pB) {
                    continue
                }
                let width = max(1.4, life * 6.5)
                ctx.beginPath()
                ctx.move(to: pA)
                ctx.addLine(to: pB)
                ctx.setStrokeColor(accent.withAlphaComponent(life * 0.58).cgColor)
                ctx.setLineWidth(width)
                ctx.strokePath()
            }
            ctx.restoreGState()
        }

        // 3. Expanding Click / Action Ripples
        for r in model.ripples {
            let elapsed = now - r.startTime
            if elapsed < 0 || elapsed > r.duration { continue }
            let localCenter = toLocal(r.center)
            guard bounds.insetBy(dx: -r.maxRadius - 10, dy: -r.maxRadius - 10).contains(localCenter) else { continue }
            let t = CGFloat(elapsed / r.duration)
            let eased = 1.0 - pow(1.0 - t, 3)
            let radius = 4.0 + eased * r.maxRadius
            let fade = max(0, 1.0 - t)

            ctx.saveGState()
            let oval = CGRect(x: localCenter.x - radius, y: localCenter.y - radius, width: radius * 2, height: radius * 2)
            ctx.setStrokeColor(r.color.withAlphaComponent(0.85 * fade).cgColor)
            ctx.setLineWidth(max(1.2, 2.8 * fade))
            ctx.strokeEllipse(in: oval)
            ctx.restoreGState()
        }

        // 3.5 Drag Gesture Vector Line + Origin Ring
        if let dragStart = model.dragOrigin, model.hasPosition {
            let dragFade: CGFloat
            if model.isDragActive {
                dragFade = 1.0
            } else {
                let postElapsed = max(0.0, now - model.dragEndTime)
                dragFade = CGFloat(max(0.0, 1.0 - postElapsed / max(0.05, model.dragFadeDuration)))
            }
            if dragFade > 0.01 {
                let pStart = toLocal(dragStart)
                let pCur = toLocal(model.currentPos)
                if bounds.insetBy(dx: -40, dy: -40).contains(pStart) || bounds.insetBy(dx: -40, dy: -40).contains(pCur) {
                    let dragColor = NSColor(calibratedRed: 0.96, green: 0.45, blue: 0.71, alpha: 1.0)
                    ctx.saveGState()
                    // Flowing dashed vector line from drag start to current tip
                    ctx.setStrokeColor(dragColor.withAlphaComponent(0.88 * dragFade).cgColor)
                    ctx.setLineWidth(2.4)
                    ctx.setLineCap(.round)
                    ctx.setLineDash(phase: CGFloat(-now * 28.0), lengths: [7.0, 5.0])
                    ctx.beginPath()
                    ctx.move(to: pStart)
                    ctx.addLine(to: pCur)
                    ctx.strokePath()

                    // Origin anchor dot + outer ring
                    ctx.setLineDash(phase: 0, lengths: [])
                    ctx.setFillColor(dragColor.withAlphaComponent(0.92 * dragFade).cgColor)
                    ctx.fillEllipse(in: CGRect(x: pStart.x - 4.5, y: pStart.y - 4.5, width: 9, height: 9))
                    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.9 * dragFade).cgColor)
                    ctx.setLineWidth(1.4)
                    ctx.strokeEllipse(in: CGRect(x: pStart.x - 7.5, y: pStart.y - 7.5, width: 15, height: 15))
                    ctx.restoreGState()
                }
            }
        }

        // 4. Dedicated AI Vector Cursor + Wheel Pill + Action Label Pill
        if model.hasPosition {
            let localTip = toLocal(model.currentPos)
            if bounds.insetBy(dx: -240, dy: -120).contains(localTip) {
                var scale: CGFloat = model.isDragActive ? 0.86 : 1.0
                let bounceElapsed = now - model.clickBounceStart
                if bounceElapsed >= 0 && bounceElapsed < 0.22 {
                    let bt = CGFloat(bounceElapsed / 0.22)
                    scale = 1.0 - 0.16 * sin(bt * .pi)
                }
                if model.isDragActive {
                    // Active drag press ring around cursor hotspot
                    ctx.saveGState()
                    let dragColor = NSColor(calibratedRed: 0.96, green: 0.45, blue: 0.71, alpha: 0.85)
                    ctx.setStrokeColor(dragColor.cgColor)
                    ctx.setLineWidth(2.0)
                    ctx.strokeEllipse(in: CGRect(x: localTip.x - 10, y: localTip.y - 10, width: 20, height: 20))
                    ctx.restoreGState()
                }
                drawAICursor(ctx: ctx, tip: localTip, accent: accent, scale: scale)

                let wheelAge = now - model.wheelTime
                if wheelAge >= 0 && wheelAge < 1.1 {
                    let wFade: CGFloat = wheelAge < 0.75 ? 1.0 : CGFloat(max(0.0, 1.0 - (wheelAge - 0.75) / 0.35))
                    drawWheelIndicator(ctx: ctx, tip: localTip, direction: model.wheelDirection, phase: CGFloat(wheelAge * 9.0), fade: wFade)
                }

                if model.config.showLabel && !model.labelText.isEmpty && (now - model.badgeTime) < (model.config.idleTimeout + 0.5) {
                    drawActionBadge(ctx: ctx, tip: localTip, text: model.labelText, accent: accent)
                }
            }
        }

        ctx.restoreGState()
    }

    private func drawCameraBrackets(ctx: CGContext, rect: CGRect, color: NSColor, fade: CGFloat) {
        let len = min(22.0, min(rect.width, rect.height) * 0.25)
        ctx.saveGState()
        ctx.setStrokeColor(color.withAlphaComponent(0.95 * fade).cgColor)
        ctx.setLineWidth(3.0)
        ctx.setLineCap(.round)

        let corners: [(CGPoint, CGPoint, CGPoint)] = [
            (CGPoint(x: rect.minX, y: rect.minY + len), CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.minX + len, y: rect.minY)),
            (CGPoint(x: rect.maxX - len, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY + len)),
            (CGPoint(x: rect.minX, y: rect.maxY - len), CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.minX + len, y: rect.maxY)),
            (CGPoint(x: rect.maxX - len, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY - len)),
        ]
        for (a, b, c) in corners {
            ctx.beginPath()
            ctx.move(to: a)
            ctx.addLine(to: b)
            ctx.addLine(to: c)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawAICursor(ctx: CGContext, tip: CGPoint, accent: NSColor, scale: CGFloat) {
        ctx.saveGState()
        ctx.translateBy(x: tip.x, y: tip.y)
        ctx.scaleBy(x: scale, y: scale)

        // Subtle halo dot at cursor hotspot
        let haloRect = CGRect(x: -5, y: -5, width: 10, height: 10)
        ctx.setFillColor(accent.withAlphaComponent(0.28).cgColor)
        ctx.fillEllipse(in: haloRect)

        // Crisp arrow pointer (in Cocoa y-up coordinates, pointer points up-left to (0,0))
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: 0, y: -23))
        path.addLine(to: CGPoint(x: 6.2, y: -17.5))
        path.addLine(to: CGPoint(x: 10.6, y: -25.8))
        path.addLine(to: CGPoint(x: 14.0, y: -24.0))
        path.addLine(to: CGPoint(x: 9.6, y: -15.8))
        path.addLine(to: CGPoint(x: 17.2, y: -15.5))
        path.closeSubpath()

        ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 6.0, color: NSColor.black.withAlphaComponent(0.38).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(accent.cgColor)
        ctx.fillPath()

        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.addPath(path)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.96).cgColor)
        ctx.setLineWidth(1.8)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        // Tiny "AI" tag beside pointer tail
        let tagRect = CGRect(x: 15, y: -32, width: 22, height: 13)
        let tagPath = CGPath(roundedRect: tagRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.addPath(tagPath)
        ctx.setFillColor(accent.withAlphaComponent(0.94).cgColor)
        ctx.fillPath()
        ctx.addPath(tagPath)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 8.5, weight: .bold),
            .foregroundColor: NSColor.white,
        ]
        let aiStr = NSAttributedString(string: "AI", attributes: attrs)
        let aiSize = aiStr.size()
        aiStr.draw(at: CGPoint(x: tagRect.midX - aiSize.width / 2, y: tagRect.midY - aiSize.height / 2 + 0.5))

        ctx.restoreGState()
    }

    private func drawActionBadge(ctx: CGContext, tip: CGPoint, text: String, accent: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let textSize = attrStr.size()
        let padX: CGFloat = 9
        let padY: CGFloat = 4.5
        let w = textSize.width + padX * 2 + 8
        let h = textSize.height + padY * 2

        // Default position: below-right of cursor, auto-flip if near edges
        var bx = tip.x + 18
        var by = tip.y - 54
        if bx + w + 12 > bounds.maxX {
            bx = tip.x - w - 12
        }
        if by < 12 {
            by = tip.y + 14
        }
        bx = max(8, min(bounds.maxX - w - 8, bx))
        by = max(8, min(bounds.maxY - h - 8, by))

        let pillRect = CGRect(x: bx, y: by, width: w, height: h)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: h / 2, cornerHeight: h / 2, transform: nil)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 8.0, color: NSColor.black.withAlphaComponent(0.32).cgColor)
        ctx.addPath(pillPath)
        ctx.setFillColor(NSColor(calibratedRed: 0.07, green: 0.09, blue: 0.14, alpha: 0.86).cgColor)
        ctx.fillPath()

        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.addPath(pillPath)
        ctx.setStrokeColor(accent.withAlphaComponent(0.75).cgColor)
        ctx.setLineWidth(1.1)
        ctx.strokePath()

        // Leading accent status dot
        let dotRect = CGRect(x: pillRect.minX + 8, y: pillRect.midY - 3, width: 6, height: 6)
        ctx.setFillColor(accent.cgColor)
        ctx.fillEllipse(in: dotRect)

        attrStr.draw(at: CGPoint(x: pillRect.minX + 18, y: pillRect.midY - textSize.height / 2 + 0.5))
        ctx.restoreGState()
    }

    private func drawWheelIndicator(ctx: CGContext, tip: CGPoint, direction: String, phase: CGFloat, fade: CGFloat) {
        let dir = direction.lowercased()
        let isHoriz = (dir == "left" || dir == "right")
        let w: CGFloat = isHoriz ? 30 : 18
        let h: CGFloat = isHoriz ? 18 : 28
        let rect = CGRect(x: tip.x + 20, y: tip.y - 22, width: w, height: h)
        let path = CGPath(roundedRect: rect, cornerWidth: min(w, h) / 2, cornerHeight: min(w, h) / 2, transform: nil)
        let wheelColor = NSColor(calibratedRed: 0.66, green: 0.45, blue: 0.98, alpha: 1.0)
        let pulse = sin(phase) * 2.5

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(NSColor(calibratedRed: 0.07, green: 0.09, blue: 0.14, alpha: 0.88 * fade).cgColor)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(wheelColor.withAlphaComponent(0.85 * fade).cgColor)
        ctx.setLineWidth(1.2)
        ctx.strokePath()

        let sym: String
        var ox: CGFloat = 0
        var oy: CGFloat = 0
        switch dir {
        case "up", "top":
            sym = "↑"
            oy = abs(pulse)
        case "left":
            sym = "←"
            ox = -abs(pulse)
        case "right":
            sym = "→"
            ox = abs(pulse)
        default:
            sym = "↓"
            oy = -abs(pulse)
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .bold),
            .foregroundColor: wheelColor.withAlphaComponent(fade),
        ]
        let s = NSAttributedString(string: sym, attributes: attrs)
        let sz = s.size()
        s.draw(at: CGPoint(x: rect.midX - sz.width / 2 + ox, y: rect.midY - sz.height / 2 + oy + 0.5))
        ctx.restoreGState()
    }
}

// --------------------------------------------------- Floating Status Capsule --

final class StatusCapsulePanel: NSPanel {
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
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }
}

final class StatusCapsuleView: NSView {
    var text: String = "AI 静默操控中"
    var accent: NSColor = NSColor(calibratedRed: 0.20, green: 0.61, blue: 1.0, alpha: 1.0)
    var aborted: Bool = false
    var hasJumpTarget: Bool = false
    var pipVisible: Bool = false
    var pipCount: Int = 0
    var pipEnabled: Bool = true
    var pulsePhase: CGFloat = 0.0
    var onButtonTap: (() -> Void)?
    var onJumpTap: (() -> Void)?
    var onPiPTap: (() -> Void)?
    var onHideTap: (() -> Void)?
    var onPositionChanged: ((CGPoint) -> Void)?

    private var buttonRect: CGRect = .zero
    private var pipButtonRect: CGRect = .zero
    private var locateButtonRect: CGRect = .zero
    private var hideButtonRect: CGRect = .zero
    private var jumpRect: CGRect = .zero
    private var hoverZone: Int = 0 // 0=none, 1=body/jump, 2=stop/resume, 3=pip, 4=locate, 5=hide
    var isHovered: Bool { hoverZone != 0 || isDraggingCapsule }
    private var tracking: NSTrackingArea?
    private var isDraggingCapsule: Bool = false
    private var dragMoved: Bool = false
    private var dragStartScreen: CGPoint = .zero
    private var dragStartOrigin: CGPoint = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(t)
        tracking = t
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return true
    }

    private func updateHover(at pt: CGPoint) {
        let next: Int
        if hideButtonRect.insetBy(dx: -3, dy: -3).contains(pt) {
            next = 5
        } else if buttonRect.insetBy(dx: -3, dy: -3).contains(pt) {
            next = 2
        } else if pipEnabled && pipButtonRect.insetBy(dx: -2, dy: -2).contains(pt) {
            next = 3
        } else if hasJumpTarget && locateButtonRect.insetBy(dx: -2, dy: -2).contains(pt) {
            next = 4
        } else if bounds.contains(pt) {
            next = 1
        } else {
            next = 0
        }
        if next != hoverZone {
            hoverZone = next
            if next == 2 || next == 3 || next == 4 || next == 5 {
                NSCursor.pointingHand.set()
            } else if next == 1 {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
            needsDisplay = true
        }
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        if hoverZone != 0 {
            hoverZone = 0
            NSCursor.arrow.set()
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if hideButtonRect.insetBy(dx: -3, dy: -3).contains(pt) {
            onHideTap?()
        } else if buttonRect.insetBy(dx: -4, dy: -4).contains(pt) {
            onButtonTap?()
        } else if pipEnabled && pipButtonRect.insetBy(dx: -3, dy: -3).contains(pt) {
            onPiPTap?()
        } else if hasJumpTarget && locateButtonRect.insetBy(dx: -3, dy: -3).contains(pt) {
            onJumpTap?()
        } else if let win = window {
            isDraggingCapsule = true
            dragMoved = false
            dragStartScreen = NSEvent.mouseLocation
            dragStartOrigin = win.frame.origin
            NSCursor.closedHand.set()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingCapsule, let win = window else { return }
        let cur = NSEvent.mouseLocation
        let dx = cur.x - dragStartScreen.x
        let dy = cur.y - dragStartScreen.y
        if !dragMoved && hypot(dx, dy) < 3.5 { return }
        dragMoved = true
        let newOrigin = CGPoint(x: dragStartOrigin.x + dx, y: dragStartOrigin.y + dy)
        win.setFrameOrigin(newOrigin)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDraggingCapsule else { return }
        isDraggingCapsule = false
        NSCursor.arrow.set()
        if dragMoved, let win = window {
            onPositionChanged?(win.frame.origin)
        } else if hasJumpTarget {
            onJumpTap?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onHideTap?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let b = bounds.insetBy(dx: 2, dy: 2)
        let radius = b.height / 2
        let bgPath = CGPath(roundedRect: b, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        let bgColor = aborted
            ? NSColor(calibratedRed: 0.36, green: 0.08, blue: 0.11, alpha: 0.92)
            : NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.14, alpha: 0.90)
        let borderColor = aborted
            ? NSColor(calibratedRed: 0.96, green: 0.26, blue: 0.34, alpha: 0.95)
            : accent.withAlphaComponent(hoverZone == 1 ? 0.98 : 0.78)

        ctx.addPath(bgPath)
        ctx.setFillColor(bgColor.cgColor)
        ctx.fillPath()
        ctx.addPath(bgPath)
        ctx.setStrokeColor(borderColor.cgColor)
        ctx.setLineWidth(hoverZone == 1 ? 1.5 : 1.2)
        ctx.strokePath()

        // Compact right-most hide button ("×", also right-click anywhere on capsule to hide)
        let btnH = b.height - 10
        let hideSz = btnH
        hideButtonRect = CGRect(x: b.maxX - hideSz - 6, y: b.midY - hideSz / 2, width: hideSz, height: hideSz)
        let hidePath = CGPath(ellipseIn: hideButtonRect, transform: nil)
        ctx.addPath(hidePath)
        ctx.setFillColor(NSColor.white.withAlphaComponent(hoverZone == 5 ? 0.28 : 0.12).cgColor)
        ctx.fillPath()
        let hideAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .bold),
            .foregroundColor: NSColor.white.withAlphaComponent(hoverZone == 5 ? 1.0 : 0.78),
        ]
        let hideStr = NSAttributedString(string: "×", attributes: hideAttrs)
        let hStrSz = hideStr.size()
        hideStr.draw(at: CGPoint(x: hideButtonRect.midX - hStrSz.width / 2, y: hideButtonRect.midY - hStrSz.height / 2 + 0.5))

        // Action button pill immediately left of Hide button
        let btnTitle = aborted ? "恢复" : "急停 ESC×2"
        let btnAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let btnStr = NSAttributedString(string: btnTitle, attributes: btnAttrs)
        let btnTextSize = btnStr.size()
        let btnW = btnTextSize.width + 16
        buttonRect = CGRect(x: hideButtonRect.minX - btnW - 5, y: b.midY - btnH / 2, width: btnW, height: btnH)

        // Optional PiP toggle button immediately left of Stop button
        var rightEdgeForJump = buttonRect.minX - 6
        if pipEnabled {
            let pipTitle = pipCount > 0 ? "画中画·\(pipCount)" : "画中画"
            let pipAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
                .foregroundColor: pipVisible ? NSColor.white : NSColor.white.withAlphaComponent(0.90),
            ]
            let pipStr = NSAttributedString(string: pipTitle, attributes: pipAttrs)
            let pipSz = pipStr.size()
            let pipW = pipSz.width + 14
            pipButtonRect = CGRect(x: buttonRect.minX - pipW - 5, y: b.midY - btnH / 2, width: pipW, height: btnH)
            rightEdgeForJump = pipButtonRect.minX - 6

            let pp = CGPath(roundedRect: pipButtonRect, cornerWidth: btnH / 2, cornerHeight: btnH / 2, transform: nil)
            let pipFill: NSColor
            if pipVisible {
                pipFill = accent.withAlphaComponent(hoverZone == 3 ? 0.96 : 0.72)
            } else {
                pipFill = NSColor.white.withAlphaComponent(hoverZone == 3 ? 0.24 : 0.12)
            }
            ctx.addPath(pp)
            ctx.setFillColor(pipFill.cgColor)
            ctx.fillPath()
            if pipVisible {
                ctx.addPath(pp)
                ctx.setStrokeColor(accent.withAlphaComponent(0.95).cgColor)
                ctx.setLineWidth(1.0)
                ctx.strokePath()
            }
            pipStr.draw(at: CGPoint(x: pipButtonRect.midX - pipSz.width / 2, y: pipButtonRect.midY - pipSz.height / 2 + 0.5))
        } else {
            pipButtonRect = .zero
        }

        // Explicit Locate Window button immediately left of PiP button (matches Windows StatusCapsuleForm)
        if hasJumpTarget {
            let locTitle = "定位窗口"
            let locAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
                .foregroundColor: NSColor.white.withAlphaComponent(hoverZone == 4 ? 1.0 : 0.92),
            ]
            let locStr = NSAttributedString(string: locTitle, attributes: locAttrs)
            let locSz = locStr.size()
            let locW = locSz.width + 14
            locateButtonRect = CGRect(x: rightEdgeForJump - locW + 1, y: b.midY - btnH / 2, width: locW, height: btnH)
            rightEdgeForJump = locateButtonRect.minX - 6

            let lp = CGPath(roundedRect: locateButtonRect, cornerWidth: btnH / 2, cornerHeight: btnH / 2, transform: nil)
            let locFill = accent.withAlphaComponent(hoverZone == 4 ? 0.45 : 0.22)
            ctx.addPath(lp)
            ctx.setFillColor(locFill.cgColor)
            ctx.fillPath()
            ctx.addPath(lp)
            ctx.setStrokeColor(accent.withAlphaComponent(hoverZone == 4 ? 0.95 : 0.55).cgColor)
            ctx.setLineWidth(0.9)
            ctx.strokePath()
            locStr.draw(at: CGPoint(x: locateButtonRect.midX - locSz.width / 2, y: locateButtonRect.midY - locSz.height / 2 + 0.5))
        } else {
            locateButtonRect = .zero
        }

        // Draggable/clickable status body zone on left
        jumpRect = CGRect(x: b.minX + 3, y: b.minY + 3, width: max(20, rightEdgeForJump - b.minX - 3), height: b.height - 6)
        if hoverZone == 1 {
            let hoverPath = CGPath(roundedRect: jumpRect, cornerWidth: jumpRect.height / 2, cornerHeight: jumpRect.height / 2, transform: nil)
            ctx.addPath(hoverPath)
            ctx.setFillColor(accent.withAlphaComponent(0.12).cgColor)
            ctx.fillPath()
        }

        // Breathing status dot
        let dotColor = aborted
            ? NSColor(calibratedRed: 0.98, green: 0.32, blue: 0.38, alpha: 1.0)
            : accent
        let pulseAlpha: CGFloat = aborted ? 1.0 : (0.48 + 0.52 * (0.5 + 0.5 * sin(pulsePhase)))
        let dotRect = CGRect(x: b.minX + 12, y: b.midY - 4, width: 8, height: 8)
        ctx.setFillColor(dotColor.withAlphaComponent(pulseAlpha).cgColor)
        ctx.fillEllipse(in: dotRect)

        // Draw right action button
        let btnPath = CGPath(roundedRect: buttonRect, cornerWidth: btnH / 2, cornerHeight: btnH / 2, transform: nil)
        let btnAlpha: CGFloat = (hoverZone == 2) ? 1.0 : 0.92
        let btnFill = aborted
            ? NSColor(calibratedRed: 0.15, green: 0.68, blue: 0.42, alpha: btnAlpha)
            : NSColor(calibratedRed: 0.88, green: 0.22, blue: 0.28, alpha: btnAlpha)
        ctx.addPath(btnPath)
        ctx.setFillColor(btnFill.cgColor)
        ctx.fillPath()
        btnStr.draw(at: CGPoint(x: buttonRect.midX - btnTextSize.width / 2, y: buttonRect.midY - btnTextSize.height / 2 + 0.5))

        // Optional subtle jump hint icon "↗" at right side of jump zone
        var jumpHintW: CGFloat = 0
        if hasJumpTarget {
            let hintAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: (hoverZone == 1 ? NSColor.white : accent.withAlphaComponent(0.92)),
            ]
            let hintStr = NSAttributedString(string: "↗", attributes: hintAttrs)
            let hsz = hintStr.size()
            jumpHintW = hsz.width + 8
            hintStr.draw(at: CGPoint(x: jumpRect.maxX - hsz.width - 6, y: b.midY - hsz.height / 2 + 0.5))
        }

        // Status text clipped between dot and jump hint/button
        let textLeft = dotRect.maxX + 8
        let textMaxW = max(20, jumpRect.maxX - jumpHintW - textLeft - 4)
        let textAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.95),
        ]
        var displayText = text
        let fullStr = NSAttributedString(string: displayText, attributes: textAttrs)
        if fullStr.size().width > textMaxW {
            while displayText.count > 4 {
                displayText.removeLast()
                let cand = NSAttributedString(string: displayText + "…", attributes: textAttrs)
                if cand.size().width <= textMaxW {
                    displayText += "…"
                    break
                }
            }
        }
        let drawStr = NSAttributedString(string: displayText, attributes: textAttrs)
        let sz = drawStr.size()
        drawStr.draw(at: CGPoint(x: textLeft, y: b.midY - sz.height / 2 + 0.5))

        ctx.restoreGState()
    }
}

// ------------------------------------------------------ Overlay Controller --

final class OverlayController: NSObject {
    let model = CursorVisualModel()
    lazy var pip = PiPController(owner: self)
    var panels: [(panel: PassiveOverlayPanel, view: CursorCanvasView)] = []
    var statusPanel: StatusCapsulePanel?
    var statusView: StatusCapsuleView?
    var statusShown: Bool = false
    var statusExpireTime: CFTimeInterval = -100
    var statusExplicitHidden: Bool = false
    var hasCustomStatusPosition: Bool = false
    var customStatusOrigin: CGPoint = .zero
    private let statusPosXKey = "QuietCursorStatusOriginX"
    private let statusPosYKey = "QuietCursorStatusOriginY"
    private let statusPosSetKey = "QuietCursorStatusOriginSet"
    var globalKeyMonitor: Any?
    var globalDockClickMonitor: Any?
    var workspaceActivateObserver: Any?
    var lastEscPressTime: CFTimeInterval = -100

    var renderTimer: Timer?
    var watchdogTimer: Timer?
    var panelsShown: Bool = false
    var currentTargetPid: Int = 0
    var currentTargetWid: Int = 0
    var currentAnchorWid: Int = 0
    var orderedTargetWid: Int = -1
    var orderedLayerMode: String = ""
    var lastZOrderSyncTime: CFTimeInterval = -10
    // Last operated target window (retained even when occluded so clicking status capsule jumps directly to it)
    var lastActivePid: Int = 0
    var lastActiveWid: Int = 0
    var lastActiveApp: String = ""

    let socketPath: String
    let abortFilePath: String
    let parentPid: pid_t
    let idleExitSeconds: Double
    var lastCommandTime: CFTimeInterval = CACurrentMediaTime()

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?

    init(socketPath: String, abortFilePath: String, parentPid: pid_t, idleExitSeconds: Double, accentHex: String?, layerMode: String?) {
        self.socketPath = socketPath
        self.abortFilePath = abortFilePath
        self.parentPid = parentPid
        self.idleExitSeconds = idleExitSeconds
        super.init()
        if let hex = accentHex, !hex.isEmpty {
            model.config.accentHex = hex
        }
        if let envLayer = ProcessInfo.processInfo.environment["QUIET_CURSOR_LAYER"], !envLayer.isEmpty {
            model.config.layerMode = envLayer.lowercased()
        }
        if let lm = layerMode, !lm.isEmpty {
            model.config.layerMode = lm.lowercased()
        }
        if let rawStatus = ProcessInfo.processInfo.environment["QUIET_STATUS_BAR"]?.lowercased(),
           (rawStatus == "0" || rawStatus == "false" || rawStatus == "off") {
            model.config.showStatus = false
        }
    }

    func start() {
        rebuildPanels()
        rebuildStatusCapsule()
        pip.start()
        setupPassiveEscMonitor()
        setupGlobalVirtualRecallMonitor()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        setupUnixSocket()

        // 60Hz lightweight animation tick (only redraws when model.isVisible, statusShown, or pip.isVisible)
        renderTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tickFrame()
        }
        RunLoop.main.add(renderTimer!, forMode: .common)

        // Parent PID & idle exit watchdog (every 1s)
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkWatchdog()
        }
        RunLoop.main.add(watchdogTimer!, forMode: .common)
    }

    @objc func screensChanged() {
        rebuildPanels()
        rebuildStatusCapsule()
        pip.rebuildPanel()
    }

    func syncCapsulePiPState() {
        guard let view = statusView else { return }
        view.pipVisible = pip.isVisible
        view.pipCount = pip.trackedCount()
        view.pipEnabled = (pip.config.mode != "off")
        if statusShown {
            view.needsDisplay = true
        }
    }

    private func defaultStatusCapsuleOrigin(width w: CGFloat, height h: CGFloat) -> CGPoint {
        let mainFrame = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        return CGPoint(x: mainFrame.midX - w / 2, y: mainFrame.maxY - h - 10)
    }

    private func clampCapsuleOrigin(_ origin: CGPoint, width w: CGFloat, height h: CGFloat) -> CGPoint {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return origin }
        var unionRect = screens[0].visibleFrame
        for s in screens.dropFirst() { unionRect = unionRect.union(s.visibleFrame) }
        let cx = max(unionRect.minX + 6, min(unionRect.maxX - w - 6, origin.x))
        let cy = max(unionRect.minY + 6, min(unionRect.maxY - h - 6, origin.y))
        return CGPoint(x: cx, y: cy)
    }

    func resetStatusCapsulePosition() {
        hasCustomStatusPosition = false
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: statusPosSetKey)
        defaults.removeObject(forKey: statusPosXKey)
        defaults.removeObject(forKey: statusPosYKey)
        if let panel = statusPanel {
            let sz = panel.frame.size
            let origin = defaultStatusCapsuleOrigin(width: sz.width, height: sz.height)
            panel.setFrameOrigin(origin)
        }
    }

    func rebuildStatusCapsule() {
        statusPanel?.orderOut(nil)
        statusPanel?.close()
        statusPanel = nil
        statusView = nil
        statusShown = false

        let w: CGFloat = 532
        let h: CGFloat = 36
        let defaults = UserDefaults.standard
        if !hasCustomStatusPosition && defaults.bool(forKey: statusPosSetKey) {
            hasCustomStatusPosition = true
            customStatusOrigin = CGPoint(
                x: defaults.double(forKey: statusPosXKey),
                y: defaults.double(forKey: statusPosYKey)
            )
        }
        let origin: CGPoint = hasCustomStatusPosition
            ? clampCapsuleOrigin(customStatusOrigin, width: w, height: h)
            : defaultStatusCapsuleOrigin(width: w, height: h)
        let panel = StatusCapsulePanel(frame: CGRect(origin: origin, size: CGSize(width: w, height: h)))
        let view = StatusCapsuleView(frame: CGRect(origin: .zero, size: CGSize(width: w, height: h)))
        view.onButtonTap = { [weak self] in
            guard let self = self else { return }
            if isAbortSentinelActive(self.abortFilePath) {
                self.resumeOperations()
            } else {
                self.triggerAbort(reason: "用户点击状态胶囊急停按钮", source: "capsule")
            }
        }
        view.onJumpTap = { [weak self] in
            _ = self?.jumpToActiveTargetWindow()
        }
        view.onPiPTap = { [weak self] in
            self?.pip.toggle()
        }
        view.onHideTap = { [weak self] in
            guard let self = self else { return }
            self.statusExplicitHidden = true
            self.hideStatusCapsuleIfNeeded()
        }
        view.onPositionChanged = { [weak self] rawOrigin in
            guard let self = self else { return }
            let clamped = self.clampCapsuleOrigin(rawOrigin, width: w, height: h)
            self.statusPanel?.setFrameOrigin(clamped)
            self.hasCustomStatusPosition = true
            self.customStatusOrigin = clamped
            let d = UserDefaults.standard
            d.set(true, forKey: self.statusPosSetKey)
            d.set(Double(clamped.x), forKey: self.statusPosXKey)
            d.set(Double(clamped.y), forKey: self.statusPosYKey)
        }
        panel.contentView = view
        statusPanel = panel
        statusView = view
        syncCapsulePiPState()
    }

    private func setupPassiveEscMonitor() {
        // Passive global monitor: never intercepts/blocks normal user keystrokes.
        // Only reacts to double-ESC (keyCode 53 within 0.55s) while AI automation was active recently.
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.model.config.escAbort else { return }
            guard event.keyCode == 53 else { return }
            let now = CACurrentMediaTime()
            let recentlyActive = self.model.isVisible || self.statusShown || (now - self.lastCommandTime < 8.0)
            guard recentlyActive else { return }
            if now - self.lastEscPressTime <= 0.55 {
                self.lastEscPressTime = -100
                DispatchQueue.main.async {
                    self.triggerAbort(reason: "双击 ESC 触发全局急停", source: "double-esc")
                }
            } else {
                self.lastEscPressTime = now
            }
        }
    }

    /// 全局虚拟屏召回守护：无论某个 App（例如 UTM / Chrome / 学习通）是否由 watchdisp 盯防、
    /// 也不管它已在虚拟屏里静置多久，只要用户点击底部程序坞（Dock）或通过 Cmd+Tab 激活它，
    /// 就自动将其滞留在虚拟屏中的窗口安全居中拉回物理主屏，彻底杜绝“点开却没有任何可见窗口”。
    private func setupGlobalVirtualRecallMonitor() {
        workspaceActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self else { return }
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = Int(app.processIdentifier)
            if pid <= 0 || pid == Int(getpid()) { return }
            let bundle = app.bundleIdentifier ?? ""
            if bundle == "com.apple.dock" || bundle == "com.apple.notificationcenterui" || bundle == "com.apple.UserNotificationCenter" {
                return
            }
            // Gate 1 & 2: Never mis-recall a silently launching/restarting app when it self-activates!
            let userSwitched = isGenuineUserSwitchGestureHID()
            if hasActiveLaunchGuardLease(bundleId: bundle) {
                if userSwitched {
                    clearLaunchGuardLease(bundleId: bundle)
                } else {
                    return
                }
            } else if let launched = app.launchDate, Date().timeIntervalSince(launched) < 4.5, !userSwitched {
                return
            }
            // User explicitly switched to this app -> clear any "parked" marker and recall if its windows are stuck on virtual display
            clearParkedOnVirtual(pid: pid)
            self.recallVirtualWindowsIfNeeded(pid: pid, app: app, reason: "user activated app")
        }

        // Passive left-mouse-up monitor ONLY for Dock clicks: handles clicking the Dock icon of an app
        // that is ALREADY frontmost (which does not re-fire didActivateApplicationNotification!).
        globalDockClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            guard let self = self else { return }
            guard activeVirtualDisplayQuartzBounds() != nil else { return }
            let mouseCocoa = NSEvent.mouseLocation
            guard self.isPointInDockZone(mouseCocoa) else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                guard let self = self,
                      let front = NSWorkspace.shared.frontmostApplication else { return }
                let pid = Int(front.processIdentifier)
                if pid <= 0 || pid == Int(getpid()) { return }
                let bundle = front.bundleIdentifier ?? ""
                if bundle == "com.apple.dock" || bundle == "com.apple.finder" && !self.appHasWindowsStuckOnVirtual(pid: pid) {
                    return
                }
                clearLaunchGuardLease(bundleId: bundle)
                clearParkedOnVirtual(pid: pid)
                self.recallVirtualWindowsIfNeeded(pid: pid, app: front, reason: "user clicked Dock icon")
            }
        }
    }

    private func isPointInDockZone(_ cocoaPt: CGPoint) -> Bool {
        // Check actual Dock window bounds or physical screen Dock margins (bottom / left / right)
        let pH = primaryScreenHeight()
        let qPt = CGPoint(x: cocoaPt.x, y: pH - cocoaPt.y)
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
            for w in list {
                let owner = (w[kCGWindowOwnerName as String] as? String) ?? ""
                guard owner == "Dock" else { continue }
                let layer = w[kCGWindowLayer as String] as? Int ?? -1
                if layer < 10 { continue } // ignore desktop wallpaper layer
                let b = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
                let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
                if r.width >= 40 && r.height >= 28 && r.insetBy(dx: -8, dy: -8).contains(qPt) {
                    return true
                }
            }
        }
        // Fallback: bottom / left / right 84pt edge of any physical screen (handles auto-hidden Dock)
        for scr in NSScreen.screens {
            let name = scr.localizedName.lowercased()
            if name.contains("virtual") || name.contains("quiet") { continue }
            let f = scr.frame
            guard f.contains(cocoaPt) else { continue }
            if cocoaPt.y <= f.minY + 88 || cocoaPt.x <= f.minX + 76 || cocoaPt.x >= f.maxX - 76 {
                return true
            }
        }
        return false
    }

    private func appHasWindowsStuckOnVirtual(pid: Int) -> Bool {
        guard activeVirtualDisplayQuartzBounds() != nil else { return false }
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        var hasVirtual = false
        var hasOnPhysical = false
        for w in list {
            let owner = w[kCGWindowOwnerPID as String] as? Int ?? 0
            if owner != pid { continue }
            let layer = w[kCGWindowLayer as String] as? Int ?? -1
            if layer != 0 { continue }
            let alpha = w[kCGWindowAlpha as String] as? Double ?? 1.0
            if alpha <= 0.05 { continue }
            let b = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if r.width < 150 || r.height < 100 { continue }
            if isWindowRectOutsidePhysicalOrOnVirtual(r) {
                hasVirtual = true
            } else {
                hasOnPhysical = true
            }
        }
        return hasVirtual && !hasOnPhysical
    }

    private func recallVirtualWindowsIfNeeded(pid: Int, app: NSRunningApplication, reason: String) {
        guard activeVirtualDisplayQuartzBounds() != nil else { return }
        guard !isParkedOnVirtual(pid: pid) else { return }
        guard appHasWindowsStuckOnVirtual(pid: pid) else { return }
        guard AXIsProcessTrusted() else { return }

        markVirtualConfinementPaused(pid: pid, reason: reason)

        let visMain = mainVisibleQuartzBounds()
        let margin: CGFloat = 28
        let maxW = max(320, visMain.width - margin * 2)
        let maxH = max(240, visMain.height - margin * 2)

        let appEl = AXUIElementCreateApplication(pid_t(pid))
        _ = AXUIElementSetAttributeValue(appEl, "AXHidden" as CFString, kCFBooleanFalse)
        if app.isHidden { app.unhide() }

        var movedCount = 0
        var firstRaised: AXUIElement?
        var winsOut: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsOut) == .success,
           let wins = winsOut as? [AXUIElement], !wins.isEmpty {
            var cascadeIdx = 0
            for w in wins {
                var pt = CGPoint.zero
                var sz = CGSize.zero
                var ptOut: CFTypeRef?
                var szOut: CFTypeRef?
                guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &ptOut) == .success,
                      AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &szOut) == .success,
                      AXValueGetValue(ptOut as! AXValue, .cgPoint, &pt),
                      AXValueGetValue(szOut as! AXValue, .cgSize, &sz) else { continue }
                if sz.width < 150 || sz.height < 100 { continue }
                let r = CGRect(origin: pt, size: sz)
                guard isWindowRectOutsidePhysicalOrOnVirtual(r) else { continue }

                var minOut: CFTypeRef?
                if AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute as CFString, &minOut) == .success,
                   (minOut as? Bool) == true {
                    _ = AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }

                var targetSz = sz
                if targetSz.width > maxW || targetSz.height > maxH {
                    targetSz = CGSize(width: min(targetSz.width, maxW), height: min(targetSz.height, maxH))
                    if let axSz = AXValueCreate(.cgSize, &targetSz) {
                        _ = AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, axSz)
                    }
                }
                let offset = CGFloat(cascadeIdx % 5) * 26
                let cx = visMain.minX + max(margin, (visMain.width - targetSz.width) * 0.5) + offset
                let cy = visMain.minY + max(margin * 0.6, (visMain.height - targetSz.height) * 0.45) + offset
                var targetPt = CGPoint(
                    x: min(visMain.maxX - targetSz.width - 12, max(visMain.minX + 12, cx)),
                    y: min(visMain.maxY - targetSz.height - 12, max(visMain.minY + 12, cy))
                )
                if let axPt = AXValueCreate(.cgPoint, &targetPt) {
                    if AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, axPt) == .success {
                        movedCount += 1
                        cascadeIdx += 1
                        if firstRaised == nil { firstRaised = w }
                    }
                }
            }
            if let topW = firstRaised {
                _ = AXUIElementSetAttributeValue(topW, kAXMainAttribute as CFString, kCFBooleanTrue)
                _ = AXUIElementPerformAction(topW, kAXRaiseAction as CFString)
            }
        }

        if movedCount > 0 {
            pip.markWindowRecalledFromVirtual(pid: pid)
            let appTitle = app.localizedName ?? "目标应用"
            showStatusCapsule(text: "已从虚拟屏拉回主屏 · \(appTitle)", aborted: isAbortSentinelActive(abortFilePath), holdSeconds: 2.6)
            logErr("global Dock/activation recall (\(reason)): moved \(movedCount) window(s) of \(appTitle) (pid=\(pid)) to main screen")
        }
    }

    func showStatusCapsule(text: String, aborted: Bool, holdSeconds: Double) {
        if aborted { statusExplicitHidden = false }
        guard (model.config.showStatus && !statusExplicitHidden) || aborted else { return }
        guard let panel = statusPanel, let view = statusView else { return }
        view.text = text
        view.aborted = aborted
        view.hasJumpTarget = (lastActivePid > 0 || lastActiveWid > 0 || !lastActiveApp.isEmpty)
        view.pipVisible = pip.isVisible
        view.pipCount = pip.trackedCount()
        view.pipEnabled = (pip.config.mode != "off")
        view.accent = colorFromHex(model.config.accentHex)
        view.needsDisplay = true
        statusExpireTime = CACurrentMediaTime() + holdSeconds
        if !statusShown {
            panel.orderFrontRegardless()
            statusShown = true
        }
    }

    /// 仅在用户主动点击顶部状态胶囊或画中画跳转按钮时调用：精确跳转到指定窗口（多窗口精确聚焦对应 wid）。
    @discardableResult
    func jumpToActiveTargetWindow() -> [String: Any] {
        return jumpToWindow(pid: lastActivePid, wid: lastActiveWid, appHint: lastActiveApp)
    }

    @discardableResult
    func jumpToWindow(pid rawPid: Int, wid: Int, appHint: String) -> [String: Any] {
        var pid = rawPid
        if pid <= 0 && !appHint.isEmpty {
            if let matched = NSWorkspace.shared.runningApplications.first(where: {
                $0.localizedName?.caseInsensitiveCompare(appHint) == .orderedSame
            }) {
                pid = Int(matched.processIdentifier)
            }
        }
        guard pid > 0, let runningApp = NSRunningApplication(processIdentifier: pid_t(pid)) else {
            return ["ok": false, "error": "no active target window to jump to"]
        }

        let visMain = mainVisibleQuartzBounds()
        let vDispRect = activeVirtualDisplayQuartzBounds()

        // Inspect current window bounds & whether it currently resides on a virtual display or off-screen
        var targetCgBounds: CGRect?
        var wasOnVirtualDisplay = false
        if wid > 0,
           let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
           let hit = list.first(where: { ($0[kCGWindowNumber as String] as? Int ?? 0) == wid }),
           let b = hit[kCGWindowBounds as String] as? [String: Double] {
            targetCgBounds = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            let center = CGPoint(x: targetCgBounds!.midX, y: targetCgBounds!.midY)
            if isQuartzPointOnVirtualDisplay(center) || (vDispRect?.contains(center) == true) {
                wasOnVirtualDisplay = true
            }
        }
        if !wasOnVirtualDisplay, let tracked = pip.windowById(wid), tracked.isVirtualDisplay {
            wasOnVirtualDisplay = true
        }

        // Pause any running `quietwin watchdisp` guard BEFORE moving windows so it never pulls them back!
        clearParkedOnVirtual(pid: pid)
        if wasOnVirtualDisplay {
            markVirtualConfinementPaused(pid: pid, reason: "user jumped from PiP/capsule")
        }

        if runningApp.isHidden {
            runningApp.unhide()
        }

        // Raise the exact target window via AXUIElement and pull it cleanly onto the main screen if off-screen/virtual
        var raisedExactWindow = false
        var movedToMainCount = 0
        if AXIsProcessTrusted() {
            let appEl = AXUIElementCreateApplication(pid_t(pid))
            _ = AXUIElementSetAttributeValue(appEl, "AXHidden" as CFString, kCFBooleanFalse)
            var winsOut: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsOut) == .success,
               let wins = winsOut as? [AXUIElement], !wins.isEmpty {
                var chosen: AXUIElement?
                if wid > 0 {
                    // 1) Exact AXWindowNumber match
                    for w in wins {
                        var numOut: CFTypeRef?
                        if AXUIElementCopyAttributeValue(w, "AXWindowNumber" as CFString, &numOut) == .success,
                           let n = numOut as? NSNumber, n.intValue == wid {
                            chosen = w
                            break
                        }
                    }
                    // 2) Bounds match against CGWindowBounds
                    if chosen == nil, let tb = targetCgBounds {
                        var bestDist = Double.greatestFiniteMagnitude
                        for w in wins {
                            var pt = CGPoint.zero
                            var sz = CGSize.zero
                            var ptOut: CFTypeRef?
                            var szOut: CFTypeRef?
                            guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &ptOut) == .success,
                                  AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &szOut) == .success,
                                  AXValueGetValue(ptOut as! AXValue, .cgPoint, &pt),
                                  AXValueGetValue(szOut as! AXValue, .cgSize, &sz) else { continue }
                            let dist = abs(Double(pt.x - tb.origin.x)) + abs(Double(pt.y - tb.origin.y))
                                + abs(Double(sz.width - tb.size.width)) + abs(Double(sz.height - tb.size.height))
                            if dist < bestDist {
                                bestDist = dist
                                chosen = w
                            }
                        }
                        if bestDist > 60.0 { chosen = nil }
                    }
                }
                let targetWin = chosen ?? wins.first!

                // Helper to move an AXWindow onto the physical main screen visible area if needed
                let margin: CGFloat = 28
                let maxW = max(320, visMain.width - margin * 2)
                let maxH = max(240, visMain.height - margin * 2)

                func ensureWindowVisibleOnMain(_ w: AXUIElement, cascadeIndex: Int) {
                    var pt = CGPoint.zero
                    var sz = CGSize.zero
                    var ptOut: CFTypeRef?
                    var szOut: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &ptOut) == .success,
                          AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &szOut) == .success,
                          AXValueGetValue(ptOut as! AXValue, .cgPoint, &pt),
                          AXValueGetValue(szOut as! AXValue, .cgSize, &sz) else { return }
                    if sz.width < 120 || sz.height < 80 { return }
                    let r = CGRect(origin: pt, size: sz)
                    let onVirtual = isWindowRectOutsidePhysicalOrOnVirtual(r)
                    let offMain = !visMain.intersects(r)
                    guard onVirtual || offMain else { return }

                    if onVirtual {
                        wasOnVirtualDisplay = true
                        markVirtualConfinementPaused(pid: pid, reason: "user jumped to virtual window")
                    }

                    var targetSz = sz
                    if targetSz.width > maxW || targetSz.height > maxH {
                        targetSz = CGSize(width: min(targetSz.width, maxW), height: min(targetSz.height, maxH))
                        if let axSz = AXValueCreate(.cgSize, &targetSz) {
                            _ = AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, axSz)
                        }
                    }
                    let offset = CGFloat(cascadeIndex % 5) * 26
                    let cx = visMain.minX + max(margin, (visMain.width - targetSz.width) * 0.5) + offset
                    let cy = visMain.minY + max(margin * 0.6, (visMain.height - targetSz.height) * 0.45) + offset
                    var targetPt = CGPoint(
                        x: min(visMain.maxX - targetSz.width - 12, max(visMain.minX + 12, cx)),
                        y: min(visMain.maxY - targetSz.height - 12, max(visMain.minY + 12, cy))
                    )
                    if let axPt = AXValueCreate(.cgPoint, &targetPt) {
                        _ = AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, axPt)
                        movedToMainCount += 1
                    }
                }

                // Always pull targetWin first at center, then any sibling virtual-display windows with neat cascade
                ensureWindowVisibleOnMain(targetWin, cascadeIndex: 0)
                var siblingIdx = 1
                for w in wins {
                    if CFEqual(w, targetWin) { continue }
                    ensureWindowVisibleOnMain(w, cascadeIndex: siblingIdx)
                    siblingIdx += 1
                }

                // Unminimize if minimized
                var minOut: CFTypeRef?
                if AXUIElementCopyAttributeValue(targetWin, kAXMinimizedAttribute as CFString, &minOut) == .success,
                   (minOut as? Bool) == true {
                    _ = AXUIElementSetAttributeValue(targetWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
                _ = AXUIElementSetAttributeValue(targetWin, kAXMainAttribute as CFString, kCFBooleanTrue)
                if AXUIElementPerformAction(targetWin, kAXRaiseAction as CFString) == .success {
                    raisedExactWindow = true
                }
            }
        }

        // Bring target application to front (user explicitly clicked jump on status capsule or PiP).
        // On macOS 14/15 cooperative activation, AXFrontmost works reliably even from a non-activating accessory panel.
        var frontSet = false
        if AXIsProcessTrusted() {
            let appEl = AXUIElementCreateApplication(pid_t(pid))
            if AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue) == .success {
                frontSet = true
            }
        }
        let activated: Bool
        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(to: runningApp)
            activated = runningApp.activate() || frontSet
        } else {
            activated = runningApp.activate(options: [.activateIgnoringOtherApps]) || frontSet
        }

        if wasOnVirtualDisplay || movedToMainCount > 0 {
            pip.markWindowRecalledFromVirtual(pid: pid)
        }

        let appTitle = runningApp.localizedName ?? (appHint.isEmpty ? "目标应用" : appHint)
        let msg = (wasOnVirtualDisplay || movedToMainCount > 0)
            ? "已从虚拟屏移回主屏 · \(appTitle)"
            : "已跳转 · \(appTitle)"
        showStatusCapsule(text: msg, aborted: isAbortSentinelActive(abortFilePath), holdSeconds: 2.6)
        logErr("user clicked jump -> jumped to pid=\(pid) wid=\(wid) (\(appTitle)) movedToMain=\(movedToMainCount) wasVirtual=\(wasOnVirtualDisplay) activated=\(activated) frontSet=\(frontSet) raisedExact=\(raisedExactWindow)")
        return [
            "ok": true,
            "jumped": true,
            "movedFromVirtual": wasOnVirtualDisplay || movedToMainCount > 0,
            "movedToMainCount": movedToMainCount,
            "pid": pid,
            "wid": wid,
            "app": appTitle,
            "activated": activated,
            "frontSet": frontSet,
            "raisedExactWindow": raisedExactWindow,
        ]
    }

    /// 用户在主屏查看完毕后，一键将目标窗口重新送回静默虚拟屏并恢复后台守护。
    @discardableResult
    func sendWindowBackToVirtualDisplay(pid rawPid: Int, wid: Int, appHint: String) -> [String: Any] {
        var pid = rawPid
        if pid <= 0 && !appHint.isEmpty {
            if let matched = NSWorkspace.shared.runningApplications.first(where: {
                $0.localizedName?.caseInsensitiveCompare(appHint) == .orderedSame
            }) {
                pid = Int(matched.processIdentifier)
            }
        }
        guard pid > 0 else {
            return ["ok": false, "error": "no target pid to send back to virtual display"]
        }
        guard let vRect = activeVirtualDisplayQuartzBounds() else {
            showStatusCapsule(text: "当前未开启虚拟显示器", aborted: false, holdSeconds: 2.4)
            return ["ok": false, "error": "no active virtual display"]
        }

        // Mark parked & clear pause marker so running watchdisp resumes confinement without immediately recalling while frontmost
        markParkedOnVirtual(pid: pid)
        clearVirtualConfinementPaused(pid: pid)

        var movedCount = 0
        if AXIsProcessTrusted() {
            let appEl = AXUIElementCreateApplication(pid_t(pid))
            var winsOut: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsOut) == .success,
               let wins = winsOut as? [AXUIElement] {
                let pad: CGFloat = 24
                let maxW = max(200, vRect.width - pad * 2)
                let maxH = max(200, vRect.height - pad * 2)
                var targetPt = CGPoint(x: vRect.minX + pad, y: vRect.minY + pad)
                for w in wins {
                    var sz = CGSize.zero
                    var szOut: CFTypeRef?
                    if AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &szOut) == .success,
                       AXValueGetValue(szOut as! AXValue, .cgSize, &sz) {
                        if sz.width < 120 || sz.height < 80 { continue }
                        if sz.width > maxW || sz.height > maxH {
                            var ns = CGSize(width: min(sz.width, maxW), height: min(sz.height, maxH))
                            if let axSz = AXValueCreate(.cgSize, &ns) {
                                _ = AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, axSz)
                            }
                        }
                    }
                    if let axPt = AXValueCreate(.cgPoint, &targetPt) {
                        if AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, axPt) == .success {
                            movedCount += 1
                        }
                    }
                }
            }
        }

        pip.markWindowOnVirtualDisplay(pid: pid)
        let appTitle = NSRunningApplication(processIdentifier: pid_t(pid))?.localizedName ?? (appHint.isEmpty ? "目标应用" : appHint)
        showStatusCapsule(text: "已送回虚拟屏 · \(appTitle)", aborted: isAbortSentinelActive(abortFilePath), holdSeconds: 2.2)
        logErr("sent pid=\(pid) wid=\(wid) (\(appTitle)) back to virtual display moved=\(movedCount)")
        return [
            "ok": true,
            "sentToVirtual": true,
            "pid": pid,
            "wid": wid,
            "movedCount": movedCount,
            "app": appTitle,
        ]
    }

    func hideStatusCapsuleIfNeeded() {
        guard statusShown else { return }
        statusPanel?.orderOut(nil)
        statusShown = false
    }

    func triggerAbort(reason: String, source: String) {
        writeAbortSentinel(reason: reason, source: source, path: abortFilePath)
        model.hideNow()
        hidePanelsIfNeeded()
        showStatusCapsule(text: "已急停 · \(reason)", aborted: true, holdSeconds: 5.0)
        pip.view?.needsDisplay = true
        logErr("EMERGENCY STOP triggered (\(source)): \(reason)")
    }

    func resumeOperations() {
        clearAbortSentinel(abortFilePath)
        showStatusCapsule(text: "已恢复后台操控", aborted: false, holdSeconds: 1.8)
        pip.view?.needsDisplay = true
        logErr("Emergency stop cleared; operations resumed")
    }

    func rebuildPanels() {
        for item in panels {
            item.panel.orderOut(nil)
            item.panel.close()
        }
        panels.removeAll()
        panelsShown = false
        orderedTargetWid = -1
        orderedLayerMode = ""

        for screen in NSScreen.screens {
            let f = screen.frame
            let panel = PassiveOverlayPanel(frame: f)
            let view = CursorCanvasView(
                frame: CGRect(origin: .zero, size: f.size),
                model: model,
                screenOrigin: f.origin
            )
            panel.contentView = view
            panels.append((panel, view))
        }
    }

    /// 检查所有透明覆层面板是否仍紧贴在 anchorWid 正上方，防止目标窗被点击置顶或弹出子窗后反超遮住 AI 光标。
    private func panelNeedsReorderAbove(panel: PassiveOverlayPanel, anchorWid: Int) -> Bool {
        let panelWid = panel.windowNumber
        guard panelWid > 0, anchorWid > 0 else { return true }
        guard let aboveList = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements], CGWindowID(anchorWid)) as? [[String: Any]] else {
            return true
        }
        // If panelWid is NOT listed among windows above anchorWid, the target window overtook our overlay!
        let foundAbove = aboveList.contains { ($0[kCGWindowNumber as String] as? Int ?? 0) == panelWid }
        return !foundAbove
    }

    func showPanelsIfNeeded(forceZCheck: Bool = false) {
        let mode = model.config.layerMode
        if mode == "always_top" {
            let topLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) - 1)
            if !panelsShown || orderedLayerMode != mode {
                for item in panels {
                    item.panel.isFloatingPanel = false
                    item.panel.level = topLevel
                    item.panel.orderFrontRegardless()
                }
                panelsShown = true
                orderedLayerMode = mode
                orderedTargetWid = 0
            }
            return
        }

        // Default "window" / "visible_only": strictly normal level (layer 0) sandwiched right above anchorWid
        let anchorWid = currentAnchorWid > 0 ? currentAnchorWid : currentTargetWid
        guard anchorWid > 0 else {
            hidePanelsIfNeeded()
            return
        }

        let now = CACurrentMediaTime()
        var needsReorder = !panelsShown || orderedLayerMode != mode || orderedTargetWid != anchorWid
        if !needsReorder && (forceZCheck || (now - lastZOrderSyncTime) >= 0.14) {
            lastZOrderSyncTime = now
            for item in panels {
                if panelNeedsReorderAbove(panel: item.panel, anchorWid: anchorWid) {
                    needsReorder = true
                    break
                }
            }
        }

        if needsReorder {
            lastZOrderSyncTime = now
            for item in panels {
                item.panel.isFloatingPanel = false
                item.panel.level = .normal
                item.panel.order(.above, relativeTo: anchorWid)
            }
            panelsShown = true
            orderedLayerMode = mode
            orderedTargetWid = anchorWid
        }
    }

    func hidePanelsIfNeeded() {
        guard panelsShown else { return }
        for item in panels {
            item.panel.orderOut(nil)
        }
        panelsShown = false
        orderedTargetWid = -1
    }

    func tickFrame() {
        let now = CACurrentMediaTime()
        if model.tick(now: now) {
            showPanelsIfNeeded()
            for item in panels {
                item.view.needsDisplay = true
            }
        } else {
            hidePanelsIfNeeded()
        }

        if statusShown {
            if let view = statusView, view.isHovered {
                // Keep capsule alive while user hovers to click Jump, PiP, or Stop
                statusExpireTime = max(statusExpireTime, now + 1.2)
                view.pulsePhase = CGFloat(now * 4.5)
                view.needsDisplay = true
            } else if now >= statusExpireTime {
                hideStatusCapsuleIfNeeded()
            } else if let view = statusView {
                view.pulsePhase = CGFloat(now * 4.5)
                view.needsDisplay = true
            }
        }

        pip.tickAnimation(now: now)
    }

    func checkWatchdog() {
        if parentPid > 1 {
            // kill(pid, 0) returns -1 with ESRCH once parent terminates
            if kill(parentPid, 0) != 0 && errno == ESRCH {
                logErr("parent pid \(parentPid) exited; shutting down cleanly")
                shutdown()
                return
            }
        }
        if idleExitSeconds > 0 {
            let elapsed = CACurrentMediaTime() - lastCommandTime
            let keepAliveForVirtual = (activeVirtualDisplayQuartzBounds() != nil)
            if elapsed > idleExitSeconds && !model.isVisible && !(pip.isVisible && pip.config.pinned) && !keepAliveForVirtual {
                logErr("idle timeout (\(Int(idleExitSeconds))s) reached; shutting down cleanly")
                shutdown()
            }
        }
    }

    func shutdown() {
        renderTimer?.invalidate()
        watchdogTimer?.invalidate()
        if let mon = globalKeyMonitor {
            NSEvent.removeMonitor(mon)
            globalKeyMonitor = nil
        }
        if let dockMon = globalDockClickMonitor {
            NSEvent.removeMonitor(dockMon)
            globalDockClickMonitor = nil
        }
        if let obs = workspaceActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceActivateObserver = nil
        }
        acceptSource?.cancel()
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
        unlink(socketPath)
        pip.shutdown()
        hideStatusCapsuleIfNeeded()
        statusPanel?.close()
        statusPanel = nil
        hidePanelsIfNeeded()
        for item in panels {
            item.panel.close()
        }
        panels.removeAll()
        exit(0)
    }

    // --------------------------------------------------- Unix Socket Server --

    private func setupUnixSocket() {
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            logErr("socket() failed: \(errno)")
            exit(1)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < maxLen else {
            logErr("socket path too long: \(socketPath)")
            close(fd)
            exit(1)
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { buf in
                for i in 0..<pathBytes.count { buf[i] = pathBytes[i] }
                buf[pathBytes.count] = 0
            }
        }

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            logErr("bind(\(socketPath)) failed: \(errno)")
            close(fd)
            exit(1)
        }
        // Restrict socket permissions to current user only
        chmod(socketPath, 0o600)

        guard listen(fd, 16) == 0 else {
            logErr("listen() failed: \(errno)")
            close(fd)
            exit(1)
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        listenFD = fd

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue.global(qos: .userInteractive))
        src.setEventHandler { [weak self] in
            self?.acceptPendingClients()
        }
        src.resume()
        acceptSource = src
        logErr("listening on \(socketPath) pid=\(getpid()) screens=\(NSScreen.screens.count)")
    }

    private func acceptPendingClients() {
        while true {
            var caddr = sockaddr()
            var clen = socklen_t(MemoryLayout<sockaddr>.size)
            let cfd = accept(listenFD, &caddr, &clen)
            if cfd < 0 { break }
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                self?.handleClient(fd: cfd)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        // On BSD/macOS, accepted sockets inherit O_NONBLOCK from listenFD; clear it so SO_RCVTIMEO works reliably.
        let cflags = fcntl(fd, F_GETFL, 0)
        if cflags >= 0 { _ = fcntl(fd, F_SETFL, cflags & ~O_NONBLOCK) }
        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n > 0 {
                data.append(contentsOf: buf[0..<n])
                if data.contains(0x0A) || data.count > 65536 { break }
            } else {
                break
            }
        }

        guard let text = String(data: data, encoding: .utf8) else { return }
        let lines = text.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        var replies: [String] = []

        for line in lines {
            guard let lineData = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                replies.append("{\"ok\":false,\"error\":\"invalid json\"}")
                continue
            }
            var replyObj: [String: Any] = ["ok": true]
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { [weak self] in
                if let self = self {
                    replyObj = self.processCommandOnMain(obj)
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 1.0)
            if let outData = try? JSONSerialization.data(withJSONObject: replyObj),
               let outStr = String(data: outData, encoding: .utf8) {
                replies.append(outStr)
            }
        }

        if !replies.isEmpty {
            let out = (replies.joined(separator: "\n") + "\n")
            _ = out.withCString { ptr in
                write(fd, ptr, strlen(ptr))
            }
        }
    }

    func processCommandOnMain(_ obj: [String: Any]) -> [String: Any] {
        lastCommandTime = CACurrentMediaTime()
        let cmd = (obj["cmd"] as? String ?? "event").lowercased()

        switch cmd {
        case "ping", "status":
            return [
                "ok": true,
                "pid": Int(getpid()),
                "enabled": model.config.enabled,
                "visible": model.isVisible,
                "statusVisible": statusShown,
                "pipVisible": pip.isVisible,
                "pipMode": pip.config.mode,
                "pipLayout": pip.effectiveIsGrid() ? "grid" : "focus",
                "pipWindows": pip.trackedCount(),
                "aborted": isAbortSentinelActive(abortFilePath),
                "abortFile": abortFilePath,
                "color": model.config.accentHex,
                "layerMode": model.config.layerMode,
                "targetWid": currentTargetWid,
                "lastActivePid": lastActivePid,
                "lastActiveWid": lastActiveWid,
                "lastActiveApp": lastActiveApp,
                "showLabel": model.config.showLabel,
                "showTrail": model.config.showTrail,
                "showBox": model.config.showBox,
                "showStatus": model.config.showStatus,
                "customStatusPosition": hasCustomStatusPosition,
                "escAbort": model.config.escAbort,
                "idleTimeout": model.config.idleTimeout,
                "screens": panels.count,
            ]
        case "pip":
            return pip.handleIPCCommand(obj)
        case "config":
            if let v = obj["enabled"] as? Bool {
                model.config.enabled = v
                if !v { model.hideNow(); hidePanelsIfNeeded() }
            }
            if let c = obj["color"] as? String, !c.isEmpty { model.config.accentHex = c }
            if let lm = (obj["layerMode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               ["window", "visible_only", "always_top"].contains(lm) {
                model.config.layerMode = lm
                orderedLayerMode = ""
                if lm != "always_top" && currentTargetWid <= 0 {
                    model.hideNow()
                    hidePanelsIfNeeded()
                }
            }
            if let v = obj["showLabel"] as? Bool { model.config.showLabel = v }
            if let v = obj["showTrail"] as? Bool { model.config.showTrail = v }
            if let v = obj["showBox"] as? Bool { model.config.showBox = v }
            if let v = obj["showStatus"] as? Bool {
                model.config.showStatus = v
                if v {
                    statusExplicitHidden = false
                } else {
                    hideStatusCapsuleIfNeeded()
                }
            }
            if let r = obj["resetStatusPosition"] as? Bool, r {
                statusExplicitHidden = false
                resetStatusCapsulePosition()
            }
            if let v = obj["escAbort"] as? Bool { model.config.escAbort = v }
            if let v = (obj["idleTimeout"] as? NSNumber)?.doubleValue, v >= 0.3, v <= 30.0 {
                model.config.idleTimeout = v
            }
            return [
                "ok": true,
                "enabled": model.config.enabled,
                "color": model.config.accentHex,
                "layerMode": model.config.layerMode,
                "showLabel": model.config.showLabel,
                "showTrail": model.config.showTrail,
                "showBox": model.config.showBox,
                "showStatus": model.config.showStatus,
                "customStatusPosition": hasCustomStatusPosition,
                "escAbort": model.config.escAbort,
                "idleTimeout": model.config.idleTimeout,
            ]
        case "status_bar":
            let text = obj["text"] as? String ?? "AI 静默操控中"
            let state = (obj["state"] as? String ?? "active").lowercased()
            let hold = (obj["hold"] as? NSNumber)?.doubleValue ?? 3.2
            if let p = (obj["pid"] as? NSNumber)?.intValue, p > 0 { lastActivePid = p }
            if let w = (obj["wid"] as? NSNumber)?.intValue, w > 0 { lastActiveWid = w }
            if let a = obj["app"] as? String, !a.isEmpty { lastActiveApp = a }
            if state == "idle" || state == "hide" {
                hideStatusCapsuleIfNeeded()
                return ["ok": true, "statusVisible": false]
            }
            if lastActivePid > 0 || lastActiveWid > 0 {
                pip.recordActivity(
                    pid: lastActivePid,
                    wid: lastActiveWid,
                    app: lastActiveApp,
                    title: obj["title"] as? String ?? "",
                    kind: "status",
                    label: text,
                    quartzPoint: nil,
                    quartzRect: nil,
                    winRect: nil,
                    relRect: nil,
                    virtualDisplayHint: (obj["virtualDisplay"] as? Bool) ?? false,
                    isBrowser: (obj["browser"] as? Bool) ?? false,
                    source: obj["source"] as? String ?? "status"
                )
            }
            showStatusCapsule(text: text, aborted: state == "aborted", holdSeconds: hold)
            return ["ok": true, "statusVisible": statusShown, "pipVisible": pip.isVisible]
        case "jump":
            let reqPid = (obj["pid"] as? NSNumber)?.intValue ?? 0
            let reqWid = (obj["wid"] as? NSNumber)?.intValue ?? 0
            let reqApp = obj["app"] as? String ?? ""
            if reqPid > 0 || reqWid > 0 || !reqApp.isEmpty {
                return jumpToWindow(pid: reqPid, wid: reqWid, appHint: reqApp)
            }
            return jumpToActiveTargetWindow()
        case "abort":
            let reason = obj["reason"] as? String ?? "手动触发急停"
            let source = obj["source"] as? String ?? "ipc"
            triggerAbort(reason: reason, source: source)
            return ["ok": true, "aborted": true, "abortFile": abortFilePath]
        case "resume":
            resumeOperations()
            return ["ok": true, "aborted": false]
        case "hide":
            model.hideNow()
            hidePanelsIfNeeded()
            hideStatusCapsuleIfNeeded()
            pip.hide(markUserDismissed: false)
            return ["ok": true, "visible": false, "statusVisible": false, "pipVisible": false]
        case "quit":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.shutdown()
            }
            return ["ok": true, "quitting": true]
        case "event":
            let kind = (obj["kind"] as? String ?? "move").lowercased()
            var qPt: CGPoint?
            if let x = (obj["x"] as? NSNumber)?.doubleValue,
               let y = (obj["y"] as? NSNumber)?.doubleValue {
                qPt = CGPoint(x: x, y: y)
            }
            var fromQPt: CGPoint?
            if let fx = (obj["fromX"] as? NSNumber)?.doubleValue,
               let fy = (obj["fromY"] as? NSNumber)?.doubleValue {
                fromQPt = CGPoint(x: fx, y: fy)
            }
            var qRect: CGRect?
            if let arr = obj["rect"] as? [NSNumber], arr.count == 4 {
                qRect = CGRect(
                    x: arr[0].doubleValue,
                    y: arr[1].doubleValue,
                    width: arr[2].doubleValue,
                    height: arr[3].doubleValue
                )
            }
            var winRect: CGRect?
            if let arr = obj["winRect"] as? [NSNumber], arr.count == 4 {
                winRect = CGRect(
                    x: arr[0].doubleValue,
                    y: arr[1].doubleValue,
                    width: arr[2].doubleValue,
                    height: arr[3].doubleValue
                )
            }
            var relRect: CGRect?
            if let arr = obj["relRect"] as? [NSNumber], arr.count == 4 {
                relRect = CGRect(
                    x: arr[0].doubleValue,
                    y: arr[1].doubleValue,
                    width: arr[2].doubleValue,
                    height: arr[3].doubleValue
                )
            }
            var relFrom: CGPoint?
            if let arr = obj["relFrom"] as? [NSNumber], arr.count == 2 {
                relFrom = CGPoint(x: arr[0].doubleValue, y: arr[1].doubleValue)
            }
            let wheelDir = (obj["direction"] as? String ?? obj["wheelDir"] as? String ?? "").lowercased()
            let label = obj["label"] as? String ?? ""
            let app = obj["app"] as? String ?? ""
            let title = obj["title"] as? String ?? ""
            let source = obj["source"] as? String ?? "mac"
            let virtualDisplay = (obj["virtualDisplay"] as? Bool) ?? false
            let isBrowser = (obj["browser"] as? Bool) ?? false
            var silentCursor = (obj["silentCursor"] as? Bool) ?? false
            let dur = (obj["duration"] as? NSNumber)?.doubleValue
            var targetPid = (obj["pid"] as? NSNumber)?.intValue ?? 0
            let targetWid = (obj["wid"] as? NSNumber)?.intValue ?? 0

            // Backward-compatible fallback: resolve pid by localized app name if caller omitted pid/wid
            if targetPid <= 0 && targetWid <= 0 && !app.isEmpty {
                if let matchedApp = NSWorkspace.shared.runningApplications.first(where: {
                    $0.localizedName?.caseInsensitiveCompare(app) == .orderedSame
                }) {
                    targetPid = Int(matchedApp.processIdentifier)
                }
            }

            if targetPid > 0 { lastActivePid = targetPid }
            if targetWid > 0 { lastActiveWid = targetWid }
            if !app.isEmpty { lastActiveApp = app }

            // Project relRect -> global Quartz coordinates when a browser/virtual-origin window
            // is currently displayed on a physical screen so the native main-screen cursor renders too!
            let isPassiveInspect = (kind == "inspect" || kind == "status")
            if qPt == nil && qRect == nil && !isPassiveInspect, let rr = relRect {
                let meta = resolveWindowMetadata(
                    pid: targetPid,
                    wid: targetWid,
                    fallbackApp: app,
                    fallbackTitle: title,
                    hintPoint: nil,
                    hintRect: nil
                )
                let liveBounds = (winRect != nil && winRect!.width > 40 && winRect!.height > 40)
                    ? winRect
                    : meta?.bounds
                if let wb = liveBounds, wb.width > 40, wb.height > 40 {
                    winRect = wb
                    if !isWindowRectOutsidePhysicalOrOnVirtual(wb) {
                        // Prefer exact viewport/chromeOffset if provided by quiet-browser
                        if let co = obj["chromeOffset"] as? [String: Any],
                           let leftOff = (co["left"] as? NSNumber)?.doubleValue,
                           let topOff = (co["top"] as? NSNumber)?.doubleValue,
                           let vw = (co["viewportW"] as? NSNumber)?.doubleValue, vw > 20,
                           let vh = (co["viewportH"] as? NSNumber)?.doubleValue, vh > 20,
                           let vx = (co["rectX"] as? NSNumber)?.doubleValue,
                           let vy = (co["rectY"] as? NSNumber)?.doubleValue,
                           let vrw = (co["rectW"] as? NSNumber)?.doubleValue,
                           let vrh = (co["rectH"] as? NSNumber)?.doubleValue {
                            let contentW = max(20.0, Double(wb.width) - leftOff * 2.0)
                            let contentH = max(20.0, Double(wb.height) - topOff)
                            let sx = contentW / vw
                            let sy = contentH / vh
                            qRect = CGRect(
                                x: Double(wb.origin.x) + leftOff + vx * sx,
                                y: Double(wb.origin.y) + topOff + vy * sy,
                                width: max(8.0, vrw * sx),
                                height: max(8.0, vrh * sy)
                            )
                            if let fvx = (co["fromX"] as? NSNumber)?.doubleValue,
                               let fvy = (co["fromY"] as? NSNumber)?.doubleValue {
                                fromQPt = CGPoint(
                                    x: Double(wb.origin.x) + leftOff + fvx * sx,
                                    y: Double(wb.origin.y) + topOff + fvy * sy
                                )
                            }
                        } else {
                            qRect = CGRect(
                                x: wb.origin.x + rr.origin.x * wb.width,
                                y: wb.origin.y + rr.origin.y * wb.height,
                                width: max(8.0, rr.size.width * wb.width),
                                height: max(8.0, rr.size.height * wb.height)
                            )
                            if let rf = relFrom {
                                fromQPt = CGPoint(
                                    x: wb.origin.x + rf.x * wb.width,
                                    y: wb.origin.y + rf.y * wb.height
                                )
                            }
                        }
                        // Window is live on a physical screen: allow native main-screen AI cursor!
                        silentCursor = false
                    }
                }
            }

            let mode = model.config.layerMode
            var suppressedByOcclusion = silentCursor
            var resolvedWid = targetWid
            var anchorWid = targetWid
            if !silentCursor && mode != "always_top" {
                if targetWid > 0 || targetPid > 0 {
                    let vis = inspectTargetVisibility(targetPid: targetPid, targetWid: targetWid, quartzPoint: qPt, quartzRect: qRect)
                    if vis.resolvedWid > 0 {
                        lastActiveWid = vis.resolvedWid
                        resolvedWid = vis.resolvedWid
                        anchorWid = vis.anchorWid > 0 ? vis.anchorWid : vis.resolvedWid
                    }
                    let shouldSuppress = !vis.foundOnScreen
                        || vis.fullyOccluded
                        || (mode == "visible_only" && vis.centerOccluded)
                    if shouldSuppress || vis.resolvedWid <= 0 {
                        suppressedByOcclusion = true
                        currentTargetPid = 0
                        currentTargetWid = 0
                        currentAnchorWid = 0
                        model.hideNow()
                        hidePanelsIfNeeded()
                    } else {
                        currentTargetPid = targetPid
                        currentTargetWid = vis.resolvedWid
                        currentAnchorWid = anchorWid
                    }
                } else {
                    // Unbound raw event (no pid/wid): sandwich above frontmost window rather than topmost
                    let fWid = frontmostNormalWindowId()
                    currentTargetPid = 0
                    currentTargetWid = fWid
                    currentAnchorWid = fWid
                }
            }

            // Always update PiP multi-window tracker (even when target is occluded or on virtual display!)
            pip.recordActivity(
                pid: targetPid,
                wid: resolvedWid,
                app: app,
                title: title,
                kind: kind,
                label: label,
                quartzPoint: qPt,
                quartzRect: qRect,
                fromQuartzPoint: fromQPt,
                winRect: winRect,
                relRect: relRect,
                relFrom: relFrom,
                wheelDir: wheelDir,
                virtualDisplayHint: virtualDisplay,
                isBrowser: isBrowser,
                source: source
            )
            if lastActiveWid <= 0, let sel = pip.selectedWindow(), sel.pid == targetPid {
                lastActiveWid = sel.wid
            }

            // Update compact status capsule AFTER resolving lastActivePid/lastActiveWid & PiP count
            if model.config.showStatus {
                let statusLine = [app, label].filter { !$0.isEmpty }.joined(separator: " · ")
                showStatusCapsule(
                    text: statusLine.isEmpty ? "AI 后台操控中" : "AI · \(statusLine)",
                    aborted: isAbortSentinelActive(abortFilePath),
                    holdSeconds: max(2.8, model.config.idleTimeout + 0.6)
                )
            }

            if !suppressedByOcclusion && !silentCursor {
                model.handleEvent(
                    kind: kind,
                    quartzPoint: qPt,
                    quartzRect: qRect,
                    fromQuartzPoint: fromQPt,
                    wheelDir: wheelDir,
                    label: label,
                    app: app,
                    durationOverride: dur
                )
                if model.isVisible {
                    showPanelsIfNeeded(forceZCheck: true)
                    for item in panels { item.view.needsDisplay = true }
                }
            }
            return [
                "ok": true,
                "visible": model.isVisible,
                "occluded": suppressedByOcclusion,
                "layerMode": mode,
                "targetWid": currentTargetWid,
                "anchorWid": currentAnchorWid,
                "enabled": model.config.enabled,
                "statusVisible": statusShown,
                "pipVisible": pip.isVisible,
                "pipWindows": pip.trackedCount(),
            ]
        default:
            return ["ok": false, "error": "unknown cmd: \(cmd)"]
        }
    }
}

// --------------------------------------------------- Sync Socket Client --

func sendSocketCommand(socketPath: String, payload: String, timeoutMs: Int = 250) -> String? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var nosig: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: timeoutMs / 1000, tv_usec: __darwin_suseconds_t((timeoutMs % 1000) * 1000))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    let bytes = Array(socketPath.utf8)
    guard bytes.count < maxLen else { return nil }
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { buf in
            for i in 0..<bytes.count { buf[i] = bytes[i] }
            buf[bytes.count] = 0
        }
    }

    let rc = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard rc == 0 else { return nil }

    let msg = payload.hasSuffix("\n") ? payload : payload + "\n"
    _ = msg.withCString { ptr in write(fd, ptr, strlen(ptr)) }
    _ = Darwin.shutdown(fd, SHUT_WR)

    var out = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = read(fd, &buf, buf.count)
        if n > 0 { out.append(contentsOf: buf[0..<n]) }
        else { break }
    }
    return String(data: out, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
}

// ------------------------------------------------------------ Entry Point --

func parseArg(_ name: String) -> String? {
    let argv = CommandLine.arguments
    if let idx = argv.firstIndex(of: name), idx + 1 < argv.count {
        return argv[idx + 1]
    }
    return nil
}

@main
enum QuietCursorMain {
    static func main() {
        // Ignore SIGPIPE globally so abrupt client disconnects never crash the daemon or CLI
        signal(SIGPIPE, SIG_IGN)

        let args = CommandLine.arguments
        let sockPath = parseArg("--socket") ?? defaultSocketPath()
        let abortPath = parseArg("--abort-file") ?? defaultAbortFilePath()

        if args.contains("--abort") {
            let reason = parseArg("--reason") ?? "CLI 手动急停"
            writeAbortSentinel(reason: reason, source: "cli", path: abortPath)
            _ = sendSocketCommand(socketPath: sockPath, payload: "{\"cmd\":\"abort\",\"reason\":\"\(reason)\",\"source\":\"cli\"}", timeoutMs: 250)
            print("aborted: \(abortPath)")
            exit(0)
        }

        if args.contains("--resume") {
            clearAbortSentinel(abortPath)
            _ = sendSocketCommand(socketPath: sockPath, payload: "{\"cmd\":\"resume\"}", timeoutMs: 250)
            print("resumed: \(abortPath)")
            exit(0)
        }

        if args.contains("--selftest") {
            let _ = NSApplication.shared
            let pH = primaryScreenHeight()
            print("socket: \(sockPath)")
            print("primaryHeight: \(Int(pH))")
            print("screens: \(NSScreen.screens.count)")
            for (i, s) in NSScreen.screens.enumerated() {
                let f = s.frame
                let qOriginY = pH - (f.origin.y + f.height)
                print("  [\(i)] cocoa=(\(Int(f.origin.x)),\(Int(f.origin.y)),\(Int(f.width))x\(Int(f.height))) quartz=(\(Int(f.origin.x)),\(Int(qOriginY)),\(Int(f.width))x\(Int(f.height)))")
            }
            if let pong = sendSocketCommand(socketPath: sockPath, payload: "{\"cmd\":\"ping\"}") {
                print("daemon: running (\(pong))")
            } else {
                print("daemon: not running")
            }
            exit(0)
        }

        if let sendPayload = parseArg("--send") {
            if let reply = sendSocketCommand(socketPath: sockPath, payload: sendPayload, timeoutMs: 800) {
                print(reply)
                exit(0)
            } else {
                logErr("could not connect to daemon at \(sockPath)")
                exit(1)
            }
        }

        let isDemo = args.contains("--demo")
        let replaceExisting = args.contains("--replace")
        let parentPid = pid_t(parseArg("--parent-pid").flatMap(Int.init) ?? 0)
        let idleExit = parseArg("--idle-exit").flatMap(Double.init) ?? 0.0
        let accentColor = parseArg("--color")
        let layerArg = parseArg("--layer") ?? (isDemo ? "always_top" : nil)

        if !isDemo {
            // Check if an instance is already running
            if let pong = sendSocketCommand(socketPath: sockPath, payload: "{\"cmd\":\"ping\"}", timeoutMs: 150), !pong.isEmpty {
                if replaceExisting {
                    _ = sendSocketCommand(socketPath: sockPath, payload: "{\"cmd\":\"quit\"}", timeoutMs: 250)
                    usleep(120_000)
                } else {
                    logErr("already running at \(sockPath): \(pong)")
                    exit(0)
                }
            }
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let activeSocket = isDemo ? "/tmp/quiet-cursor-demo-\(getpid()).sock" : sockPath
        let controller = OverlayController(
            socketPath: activeSocket,
            abortFilePath: abortPath,
            parentPid: parentPid,
            idleExitSeconds: idleExit,
            accentHex: accentColor,
            layerMode: layerArg
        )

        // Clean signal traps via DispatchSourceSignal
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigIntSrc.setEventHandler { controller.shutdown() }
        sigIntSrc.resume()
        let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigTermSrc.setEventHandler { controller.shutdown() }
        sigTermSrc.resume()

        controller.start()

        if isDemo {
            let mainBounds = CGDisplayBounds(CGMainDisplayID())
            let cx = mainBounds.origin.x + mainBounds.width * 0.45
            let cy = mainBounds.origin.y + mainBounds.height * 0.42

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                _ = controller.processCommandOnMain([
                    "cmd": "event",
                    "kind": "move",
                    "x": cx - 140,
                    "y": cy - 90,
                    "label": "定位目标控件",
                    "app": "Demo",
                ])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                _ = controller.processCommandOnMain([
                    "cmd": "event",
                    "kind": "press",
                    "rect": [cx - 60, cy - 20, 120, 40],
                    "label": "AXPress · 示例按钮",
                    "app": "Demo",
                ])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.35) {
                _ = controller.processCommandOnMain([
                    "cmd": "event",
                    "kind": "set",
                    "rect": [cx + 90, cy + 50, 180, 34],
                    "label": "AXValue · 写入文本",
                    "app": "Demo",
                ])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
                controller.shutdown()
            }
        }

        app.run()
    }
}
