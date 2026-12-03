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
    var idleTimeout: Double = 2.8
    var fadeDuration: Double = 0.45
}

func defaultSocketPath() -> String {
    if let env = ProcessInfo.processInfo.environment["QUIET_CURSOR_SOCKET"], !env.isEmpty {
        return env
    }
    return "/tmp/quiet-cursor-\(getuid()).sock"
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

    func handleEvent(kind: String, quartzPoint: CGPoint?, quartzRect: CGRect?, label: String, app: String, durationOverride: Double?) {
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
        case "scroll":
            actionColor = NSColor(calibratedRed: 0.66, green: 0.45, blue: 0.98, alpha: 1.0)
        case "menu":
            actionColor = NSColor(calibratedRed: 0.98, green: 0.62, blue: 0.18, alpha: 1.0)
        case "shot":
            actionColor = NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 1.0)
        default:
            actionColor = accent
        }

        // Starting position: either current cursor or subtle nearby offset on first appearance
        let startPt: CGPoint
        if hasPosition && (now - lastActivityTime) < (config.idleTimeout + 2.0) {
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

        if dist >= 3.0 {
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
        } else {
            currentPos = dest
            animActive = false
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
        case "set", "input":
            ripples.append(RippleEffect(center: dest, startTime: effectStart, duration: 0.55, maxRadius: 24, color: actionColor))
        case "scroll":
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
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        // Float above normal windows and fullscreen apps without interfering with screensaver lock
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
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

        // 4. Dedicated AI Vector Cursor + Action Label Pill
        if model.hasPosition {
            let localTip = toLocal(model.currentPos)
            if bounds.insetBy(dx: -240, dy: -120).contains(localTip) {
                var scale: CGFloat = 1.0
                let bounceElapsed = now - model.clickBounceStart
                if bounceElapsed >= 0 && bounceElapsed < 0.22 {
                    let bt = CGFloat(bounceElapsed / 0.22)
                    scale = 1.0 - 0.16 * sin(bt * .pi)
                }
                drawAICursor(ctx: ctx, tip: localTip, accent: accent, scale: scale)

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
}

// ------------------------------------------------------ Overlay Controller --

final class OverlayController: NSObject {
    let model = CursorVisualModel()
    var panels: [(panel: PassiveOverlayPanel, view: CursorCanvasView)] = []
    var renderTimer: Timer?
    var watchdogTimer: Timer?
    var panelsShown: Bool = false

    let socketPath: String
    let parentPid: pid_t
    let idleExitSeconds: Double
    var lastCommandTime: CFTimeInterval = CACurrentMediaTime()

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?

    init(socketPath: String, parentPid: pid_t, idleExitSeconds: Double, accentHex: String?) {
        self.socketPath = socketPath
        self.parentPid = parentPid
        self.idleExitSeconds = idleExitSeconds
        super.init()
        if let hex = accentHex, !hex.isEmpty {
            model.config.accentHex = hex
        }
    }

    func start() {
        rebuildPanels()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        setupUnixSocket()

        // 60Hz lightweight animation tick (only redraws when model.isVisible)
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
    }

    func rebuildPanels() {
        for item in panels {
            item.panel.orderOut(nil)
            item.panel.close()
        }
        panels.removeAll()
        panelsShown = false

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

    func showPanelsIfNeeded() {
        guard !panelsShown else { return }
        for item in panels {
            item.panel.orderFrontRegardless()
        }
        panelsShown = true
    }

    func hidePanelsIfNeeded() {
        guard panelsShown else { return }
        for item in panels {
            item.panel.orderOut(nil)
        }
        panelsShown = false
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
            if elapsed > idleExitSeconds && !model.isVisible {
                logErr("idle timeout (\(Int(idleExitSeconds))s) reached; shutting down cleanly")
                shutdown()
            }
        }
    }

    func shutdown() {
        renderTimer?.invalidate()
        watchdogTimer?.invalidate()
        acceptSource?.cancel()
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
        unlink(socketPath)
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
                "color": model.config.accentHex,
                "showLabel": model.config.showLabel,
                "showTrail": model.config.showTrail,
                "showBox": model.config.showBox,
                "idleTimeout": model.config.idleTimeout,
                "screens": panels.count,
            ]
        case "config":
            if let v = obj["enabled"] as? Bool {
                model.config.enabled = v
                if !v { model.hideNow(); hidePanelsIfNeeded() }
            }
            if let c = obj["color"] as? String, !c.isEmpty { model.config.accentHex = c }
            if let v = obj["showLabel"] as? Bool { model.config.showLabel = v }
            if let v = obj["showTrail"] as? Bool { model.config.showTrail = v }
            if let v = obj["showBox"] as? Bool { model.config.showBox = v }
            if let v = (obj["idleTimeout"] as? NSNumber)?.doubleValue, v >= 0.3, v <= 30.0 {
                model.config.idleTimeout = v
            }
            return [
                "ok": true,
                "enabled": model.config.enabled,
                "color": model.config.accentHex,
                "showLabel": model.config.showLabel,
                "showTrail": model.config.showTrail,
                "showBox": model.config.showBox,
                "idleTimeout": model.config.idleTimeout,
            ]
        case "hide":
            model.hideNow()
            hidePanelsIfNeeded()
            return ["ok": true, "visible": false]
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
            var qRect: CGRect?
            if let arr = obj["rect"] as? [NSNumber], arr.count == 4 {
                qRect = CGRect(
                    x: arr[0].doubleValue,
                    y: arr[1].doubleValue,
                    width: arr[2].doubleValue,
                    height: arr[3].doubleValue
                )
            }
            let label = obj["label"] as? String ?? ""
            let app = obj["app"] as? String ?? ""
            let dur = (obj["duration"] as? NSNumber)?.doubleValue

            model.handleEvent(kind: kind, quartzPoint: qPt, quartzRect: qRect, label: label, app: app, durationOverride: dur)
            if model.isVisible {
                showPanelsIfNeeded()
                for item in panels { item.view.needsDisplay = true }
            }
            return ["ok": true, "visible": model.isVisible, "enabled": model.config.enabled]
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

// Ignore SIGPIPE globally so abrupt client disconnects never crash the daemon or CLI
signal(SIGPIPE, SIG_IGN)

let args = CommandLine.arguments
let sockPath = parseArg("--socket") ?? defaultSocketPath()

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
    parentPid: parentPid,
    idleExitSeconds: idleExit,
    accentHex: accentColor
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
