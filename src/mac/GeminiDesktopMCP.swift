// gemini-desktop-mcp — 零打扰原生 macOS Gemini 客户端（com.google.GeminiMacOS）全功能 MCP 服务。
//
// 核心原则：
//   1. 100% 静默零打扰：严禁调用 NSRunningApplication.activate / AXRaise / kAXMainAttribute / 全局 CGEventPost。
//   2. 全能力原生封装：对话模式/任务模式、模型选择（自动/Hydrogen/Neon/Carbon）、思考强度（低/中/高）、
//      远程浏览器（云端电脑）、Deep Research、Canvas、生图/生视频/音乐、学习辅导、屏幕共享、
//      文件/云端硬盘/文件夹连接、临时对话、迷你对话、Antigravity 联动、已排定任务、Gems、笔记本、
//      立即回答/停止/重新生成，以及无损剪贴板快照保护的完整 Markdown 回复读取。
//   3. 跨进程协同：遵守 `/tmp/quiet-computer-use-abort-<uid>` 全局急停哨兵，并同步操作状态至 `quiet-cursor` 画中画。

import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import Vision
import Darwin

let GEMINI_BUNDLE_ID = "com.google.GeminiMacOS"

// ---------------------------------------------------------------- Utilities --

func writeLine(_ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
          let s = String(data: data, encoding: .utf8) else { return }
    FileHandle.standardOutput.write((s + "\n").data(using: .utf8)!)
}

func logErr(_ s: String) {
    FileHandle.standardError.write(("[gemini-desktop] " + s + "\n").data(using: .utf8)!)
}

func oneLine(_ s: String) -> String {
    return s.replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\t", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

func abortSentinelPath() -> String {
    if let env = ProcessInfo.processInfo.environment["QUIET_ABORT_FILE"], !env.isEmpty { return env }
    return "/tmp/quiet-computer-use-abort-\(getuid())"
}

func checkEmergencyStop() -> String? {
    let path = abortSentinelPath()
    guard FileManager.default.fileExists(atPath: path) else { return nil }
    var reason = "emergency stop sentinel active"
    if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
       let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
       let r = obj["reason"] as? String, !r.isEmpty {
        reason = r
    }
    return "ERROR: EMERGENCY_STOP active (\(reason)). Clear via quiet-mac control(action:'resume') before continuing."
}

func notifyCursorPiP(pid: pid_t, wid: CGWindowID, kind: String, label: String, rect: CGRect? = nil, winRect: CGRect? = nil) {
    let sockPath = ProcessInfo.processInfo.environment["QUIET_CURSOR_SOCKET"] ?? "/tmp/quiet-cursor-\(getuid()).sock"
    guard FileManager.default.fileExists(atPath: sockPath) else { return }
    var payload: [String: Any] = [
        "cmd": "event",
        "kind": kind,
        "label": String(oneLine(label).prefix(42)),
        "app": "Gemini",
        "source": "gemini-desktop",
        "pid": Int(pid),
    ]
    if wid > 0 { payload["wid"] = Int(wid) }
    if let r = rect, r.width > 1, r.height > 1 {
        payload["rect"] = [Double(r.origin.x), Double(r.origin.y), Double(r.size.width), Double(r.size.height)]
    }
    if let wr = winRect, wr.width > 40, wr.height > 40 {
        payload["winRect"] = [Double(wr.origin.x), Double(wr.origin.y), Double(wr.size.width), Double(wr.size.height)]
    }
    if rect == nil { payload["silentCursor"] = true }
    guard let data = try? JSONSerialization.data(withJSONObject: payload),
          var msg = String(data: data, encoding: .utf8) else { return }
    msg += "\n"

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return }
    defer { close(fd) }
    var nosig: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: 0, tv_usec: 80_000)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(sockPath.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    guard bytes.count < maxLen else { return }
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { buf in
            for i in 0..<bytes.count { buf[i] = bytes[i] }
            buf[bytes.count] = 0
        }
    }
    let rc = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if rc == 0 {
        _ = msg.withCString { Darwin.write(fd, $0, strlen($0)) }
    }
}

// -------------------------------------------------------------- AX Helpers --

func axCopy(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
    var out: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, attr as CFString, &out) == .success ? out : nil
}

func axString(_ el: AXUIElement, _ attr: String) -> String? {
    return axCopy(el, attr) as? String
}

func axBool(_ el: AXUIElement, _ attr: String) -> Bool? {
    if let b = axCopy(el, attr) as? Bool { return b }
    if let n = axCopy(el, attr) as? NSNumber { return n.boolValue }
    return nil
}

func axElements(_ el: AXUIElement, _ attr: String) -> [AXUIElement] {
    guard let v = axCopy(el, attr) else { return [] }
    if let arr = v as? [AXUIElement] { return arr }
    let cf = v as! CFArray
    var res: [AXUIElement] = []
    for i in 0..<CFArrayGetCount(cf) {
        res.append(unsafeBitCast(CFArrayGetValueAtIndex(cf, i), to: AXUIElement.self))
    }
    return res
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    return axElements(el, kAXChildrenAttribute as String)
}

func axActions(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    if AXUIElementCopyActionNames(el, &names) == .success, let arr = names as? [String] {
        return arr
    }
    return []
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard let pVal = axCopy(el, kAXPositionAttribute as String),
          let sVal = axCopy(el, kAXSizeAttribute as String),
          AXValueGetValue(pVal as! AXValue, .cgPoint, &pt),
          AXValueGetValue(sVal as! AXValue, .cgSize, &sz) else { return nil }
    return CGRect(origin: pt, size: sz)
}

func axRole(_ el: AXUIElement) -> String {
    return axString(el, kAXRoleAttribute as String) ?? ""
}

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ idOut: UnsafeMutablePointer<CGWindowID>) -> AXError

func axPrimaryLabelText(_ el: AXUIElement) -> String {
    let parts = [
        axString(el, kAXTitleAttribute as String),
        axString(el, kAXDescriptionAttribute as String),
    ].compactMap { $0 }.map { oneLine($0) }.filter { !$0.isEmpty }
    return parts.first ?? ""
}

func axLabelText(_ el: AXUIElement) -> String {
    let parts = [
        axString(el, kAXTitleAttribute as String),
        axString(el, kAXDescriptionAttribute as String),
        axString(el, kAXHelpAttribute as String),
        axString(el, kAXPlaceholderValueAttribute as String),
    ].compactMap { $0 }.map { oneLine($0) }.filter { !$0.isEmpty }
    return parts.joined(separator: " | ")
}

func axValueText(_ el: AXUIElement) -> String {
    if let s = axCopy(el, kAXValueAttribute as String) as? String { return s }
    if let n = axCopy(el, kAXValueAttribute as String) as? NSNumber { return n.stringValue }
    return ""
}

func axWindowId(_ win: AXUIElement) -> CGWindowID {
    var wid: CGWindowID = 0
    if _AXUIElementGetWindow(win, &wid) == .success, wid > 0 { return wid }
    if let n = axCopy(win, "AXWindowNumber") as? NSNumber { return CGWindowID(n.uint32Value) }
    return 0
}

func findGeminiApp() -> NSRunningApplication? {
    if let app = NSRunningApplication.runningApplications(withBundleIdentifier: GEMINI_BUNDLE_ID).first {
        return app
    }
    return NSWorkspace.shared.runningApplications.first {
        ($0.localizedName ?? "").caseInsensitiveCompare("Gemini") == .orderedSame
    }
}

struct GeminiContext {
    let pid: pid_t
    let appEl: AXUIElement
    let winEl: AXUIElement
    let wid: CGWindowID
    let winTitle: String
    let winFrame: CGRect?
}

func resolveGeminiContext() -> (ctx: GeminiContext?, error: String?) {
    guard AXIsProcessTrusted() else {
        return (nil, "ERROR: macOS Accessibility permission NOT granted. Grant Accessibility to your host app in System Settings > Privacy & Security > Accessibility.")
    }
    guard let running = findGeminiApp() else {
        return (nil, "ERROR: Gemini.app (\(GEMINI_BUNDLE_ID)) is not running. Call `gemini_launch()` first to start it silently.")
    }
    let pid = running.processIdentifier
    let appEl = AXUIElementCreateApplication(pid)
    let wins = axElements(appEl, kAXWindowsAttribute as String)
    guard !wins.isEmpty else {
        return (nil, "ERROR: Gemini.app (pid=\(pid)) has no open AX window. Call `gemini_launch(restart: false)` or `gemini_menu(click_path: \"文件 > 发起新对话\")`.")
    }
    // Prefer the main Gemini chat/task window over auxiliary popups (e.g. Periodic Table, Settings, Mini Chat)
    var bestWin = wins[0]
    var bestScore = Int.min
    for w in wins {
        let t = oneLine(axString(w, kAXTitleAttribute as String) ?? "")
        let f = axFrame(w)
        var score = 0
        if t.hasPrefix("Gemini") { score += 120 }
        if !t.isEmpty { score += 30 }
        if t.contains("元素周期表") || t.lowercased().contains("periodic") || t.contains("设置") || t.lowercased().contains("settings") {
            score -= 250
        }
        if let f = f {
            if f.width >= 700 && f.height >= 450 { score += 60 }
            score += Int((f.width * f.height) / 50000.0)
        }
        // Quick shallow probe: prefer Gemini's main SplitGroup / Outline sidebar; strongly penalize Search modal & Periodic Table
        let probe = collectNodes(w, maxNodes: 60, maxDepth: 8)
        if probe.contains(where: { $0.role == "AXOutline" || $0.primaryLabel.contains("发起新对话") }) {
            score += 120
        }
        if probe.contains(where: { $0.label.contains("元素周期表") }) {
            score -= 350
        }
        if probe.contains(where: { $0.role == "AXTextField" && ($0.primaryLabel == "搜索" || $0.primaryLabel.lowercased() == "search") }) && !probe.contains(where: { $0.role == "AXOutline" }) {
            score -= 350
        }
        if score > bestScore {
            bestScore = score
            bestWin = w
        }
    }
    let winEl = bestWin
    var wid = axWindowId(winEl)
    var wf = axFrame(winEl)
    if wid == 0 || wf == nil {
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            var bestWid: CGWindowID = 0
            var bestRect: CGRect? = nil
            var bestDist = Double.greatestFiniteMagnitude
            for w in list {
                guard (w[kCGWindowOwnerPID as String] as? Int ?? 0) == Int(pid),
                      (w[kCGWindowLayer as String] as? Int ?? -1) == 0 else { continue }
                let b = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
                let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
                guard r.width >= 300 && r.height >= 200 else { continue }
                let candidateWid = CGWindowID(w[kCGWindowNumber as String] as? Int ?? 0)
                if let targetFrame = wf {
                    let dist = abs(Double(r.origin.x - targetFrame.origin.x))
                        + abs(Double(r.origin.y - targetFrame.origin.y))
                        + abs(Double(r.size.width - targetFrame.size.width))
                        + abs(Double(r.size.height - targetFrame.size.height))
                    if dist < bestDist {
                        bestDist = dist
                        bestWid = candidateWid
                        bestRect = r
                    }
                } else {
                    let areaInv = 1.0 / max(1.0, Double(r.width * r.height))
                    if areaInv < bestDist {
                        bestDist = areaInv
                        bestWid = candidateWid
                        bestRect = r
                    }
                }
            }
            if wid == 0 { wid = bestWid }
            if wf == nil { wf = bestRect }
        }
    }
    let title = oneLine(axString(winEl, kAXTitleAttribute as String) ?? "")
    return (GeminiContext(pid: pid, appEl: appEl, winEl: winEl, wid: wid, winTitle: title, winFrame: wf), nil)
}

// ----------------------------------------- Virtual Display Zero-Top Shield --

func siblingBinaryPath(_ name: String) -> String? {
    let exePath = ProcessInfo.processInfo.arguments.first ?? ""
    var candidates: [String] = []
    if !exePath.isEmpty {
        let dir = URL(fileURLWithPath: exePath).resolvingSymlinksInPath().deletingLastPathComponent().path
        candidates.append((dir as NSString).appendingPathComponent(name))
    }
    let home = NSHomeDirectory() as NSString
    candidates.append(home.appendingPathComponent(".gemini/config/plugins/quiet-computer-use/bin/\(name)"))
    candidates.append(home.appendingPathComponent(".pi/agent/mcp/quiet-computer-use/bin/\(name)"))
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
}

func isRectOnVirtualDisplay(_ rect: CGRect?) -> Bool {
    guard let r = rect else { return false }
    let mainB = CGDisplayBounds(CGMainDisplayID())
    return r.midX >= mainB.maxX - 2 || r.midY >= mainB.maxY - 2
}

func findQuietVirtualDisplayBounds() -> CGRect? {
    let mainID = CGMainDisplayID()
    let mainB = CGDisplayBounds(mainID)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 1 else { return nil }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return nil }

    // Prefer named QuietVirtualDisplay or diagonal non-main display
    var fallback: CGRect? = nil
    for did in ids where did != mainID {
        let b = CGDisplayBounds(did)
        if b.width < 400 || b.height < 300 { continue }
        for s in NSScreen.screens {
            if let num = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               CGDirectDisplayID(num.uint32Value) == did {
                if s.localizedName.localizedCaseInsensitiveContains("QuietVirtualDisplay") || s.localizedName.localizedCaseInsensitiveContains("Virtual") {
                    return b
                }
            }
        }
        if b.minX >= mainB.maxX - 4 && b.minY >= mainB.maxY - 4 {
            return b
        }
        if fallback == nil { fallback = b }
    }
    return fallback
}

func geminiVdisplayLeasePath() -> String {
    return "/tmp/quiet-win-guard-\(getuid())/vdisplay-leases/gemini-desktop-\(getpid()).json"
}

func touchGeminiVdisplayLease(targetPid: pid_t = 0, reason: String = "gemini_desktop") {
    let dir = "/tmp/quiet-win-guard-\(getuid())/vdisplay-leases"
    let fm = FileManager.default
    try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var idleSec: Int64 = 210
    if let raw = ProcessInfo.processInfo.environment["QUIET_VDISPLAY_IDLE_SEC"], let n = Int64(raw), n >= 0 {
        idleSec = n > 0 ? n : 210
    }
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
    let payload: [String: Any] = [
        "version": 1,
        "key": "gemini-desktop-\(getpid())",
        "kind": "gemini-desktop",
        "pid": Int(getpid()),
        "targetPid": Int(targetPid),
        "reason": reason,
        "updatedAtMs": nowMs,
        "expiresAtMs": nowMs + max(5000, idleSec * 1000),
    ]
    let path = geminiVdisplayLeasePath()
    if let data = try? JSONSerialization.data(withJSONObject: payload) {
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        chmod(path, 0o600)
    }
}

func clearGeminiVdisplayLease() {
    unlink(geminiVdisplayLeasePath())
}

func ensureVirtualDisplayAvailable() -> CGRect? {
    if let vd = findQuietVirtualDisplayBounds() {
        touchGeminiVdisplayLease(reason: "gemini_reuse_vdisplay")
        return vd
    }
    guard let vdispBin = siblingBinaryPath("vdisplay") else { return nil }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: vdispBin)
    p.arguments = ["--width", "1920", "--height", "1080"]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
    } catch {
        return nil
    }
    touchGeminiVdisplayLease(reason: "gemini_spawn_vdisplay")
    let deadline = Date().addingTimeInterval(2.5)
    while Date() < deadline {
        usleep(100_000)
        if let vd = findQuietVirtualDisplayBounds() {
            usleep(150_000)
            return vd
        }
    }
    return nil
}

func markGeminiParkedOnVirtual(_ pid: pid_t) {
    let uid = getuid()
    unlink("/tmp/quiet-win-pause-\(uid)-\(pid)")
    let parkPath = "/tmp/quiet-win-parked-\(uid)-\(pid)"
    let payload: [String: Any] = ["pid": Int(pid), "bundleId": GEMINI_BUNDLE_ID, "ts": Int(Date().timeIntervalSince1970)]
    if let data = try? JSONSerialization.data(withJSONObject: payload) {
        try? data.write(to: URL(fileURLWithPath: parkPath), options: .atomic)
        chmod(parkPath, 0o600)
    }
}

func moveAXWindow(_ win: AXUIElement, into vd: CGRect) -> Bool {
    let cur = axFrame(win)
    let w = min(cur?.width ?? 1400, vd.width - 48)
    let h = min(cur?.height ?? 820, vd.height - 48)
    var pt = CGPoint(x: vd.minX + 24, y: vd.minY + 24)
    var sz = CGSize(width: max(600, w), height: max(420, h))
    if let pVal = AXValueCreate(.cgPoint, &pt) {
        _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, pVal)
    }
    if cur != nil, (cur!.width > vd.width - 20 || cur!.height > vd.height - 20),
       let sVal = AXValueCreate(.cgSize, &sz) {
        _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sVal)
    }
    usleep(90_000)
    return isRectOnVirtualDisplay(axFrame(win))
}

func confineGeminiToVirtualDisplay(_ ctx: GeminiContext) -> (ok: Bool, moved: Bool, ctx: GeminiContext, note: String) {
    if isRectOnVirtualDisplay(ctx.winFrame) {
        touchGeminiVdisplayLease(targetPid: ctx.pid, reason: "gemini_already_on_vdisplay")
        markGeminiParkedOnVirtual(ctx.pid)
        return (true, false, ctx, "already on virtual display")
    }
    guard let vd = ensureVirtualDisplayAvailable() else {
        return (false, false, ctx, "QuietVirtualDisplay unavailable")
    }
    // Move Gemini main window (and any other main-screen Gemini windows) onto QuietVirtualDisplay
    var movedAny = false
    for w in axElements(ctx.appEl, kAXWindowsAttribute as String) {
        if !isRectOnVirtualDisplay(axFrame(w)) {
            if moveAXWindow(w, into: vd) { movedAny = true }
        }
    }
    if !movedAny {
        movedAny = moveAXWindow(ctx.winEl, into: vd)
    }
    if movedAny {
        touchGeminiVdisplayLease(targetPid: ctx.pid, reason: "gemini_confined")
        markGeminiParkedOnVirtual(ctx.pid)
        let refreshed = resolveGeminiContext().ctx ?? ctx
        return (true, true, refreshed, "shielded Gemini onto QuietVirtualDisplay (\(Int(vd.minX)),\(Int(vd.minY)))")
    }
    clearGeminiVdisplayLease()
    return (false, false, ctx, "failed to move Gemini window onto QuietVirtualDisplay")
}

/// Zero-Top-Intrusion Guard for AppKit NSMenu / Modal Triggers (`附加`, `共享屏幕`, `更多`, `设置`, `迷你对话`).
/// On macOS, opening an NSMenu (`layer=101`) from a background main-screen window automatically orders its owning
/// main window (`layer=0`) ABOVE the user's foreground window even without changing `frontmost`.
/// When Gemini is in the background on the main screen, this guard automatically relocates Gemini onto
/// `QuietVirtualDisplay` BEFORE clicking the menu trigger (keeping Dock/PiP 1-click recall intact) — guaranteeing
/// 0 frames of main-screen top-layer intrusion.
func shieldBeforePopupOp(_ ctx: GeminiContext, opName: String, allowMainPopup: Bool = false) -> (ok: Bool, ctx: GeminiContext, shielded: Bool, error: String?) {
    // If user is actively focused on Gemini right now, never yank the window away from them.
    if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == ctx.pid {
        return (true, ctx, false, nil)
    }
    if isRectOnVirtualDisplay(ctx.winFrame) {
        return (true, ctx, false, nil)
    }
    let moved = confineGeminiToVirtualDisplay(ctx)
    if moved.ok {
        return (true, moved.ctx, moved.moved, nil)
    }
    if allowMainPopup {
        return (true, ctx, false, nil)
    }
    return (false, ctx, false, "BLOCKED(\(opName)): Gemini.app is in the background on the main screen and QuietVirtualDisplay is unavailable; opening AppKit NSMenu/modal here would pop Gemini above your active window. Start the virtual display (`quiet_start` / `gemini_launch(confine:true)`) or pass `allow_main_screen_popup: true` to override.")
}

struct AXNodeInfo {
    let el: AXUIElement
    let role: String
    let primaryLabel: String
    let label: String
    let value: String
    let selected: Bool
    let focused: Bool
    let frame: CGRect?
    let actions: [String]
}

func collectNodes(_ root: AXUIElement, maxNodes: Int = 600, maxDepth: Int = 20) -> [AXNodeInfo] {
    var out: [AXNodeInfo] = []
    var budget = maxNodes
    func walk(_ el: AXUIElement, _ depth: Int) {
        if budget <= 0 || depth > maxDepth { return }
        budget -= 1
        let role = axRole(el)
        let primary = axPrimaryLabelText(el)
        let label = axLabelText(el)
        let val = oneLine(String(axValueText(el).prefix(200)))
        let sel = axBool(el, kAXSelectedAttribute as String) ?? false
        let foc = axBool(el, kAXFocusedAttribute as String) ?? false
        let f = axFrame(el)
        let acts = axActions(el).filter { $0 != "AXRaise" }
        out.append(AXNodeInfo(el: el, role: role, primaryLabel: primary, label: label, value: val, selected: sel, focused: foc, frame: f, actions: acts))
        for c in axChildren(el) {
            if budget <= 0 { break }
            walk(c, depth + 1)
        }
    }
    walk(root, 0)
    return out
}

func isVisibleInWindow(_ f: CGRect?, winFrame: CGRect?) -> Bool {
    guard let f = f, f.width > 1, f.height > 1 else { return false }
    if let wf = winFrame {
        return f.intersects(wf.insetBy(dx: -8, dy: -8))
    }
    return true
}

func findNode(_ nodes: [AXNodeInfo], roles: [String] = [], queries: [String], winFrame: CGRect?, visibleOnly: Bool = false) -> AXNodeInfo? {
    let roleSet = Set(roles.map { $0.hasPrefix("AX") ? $0 : "AX\($0)" })
    let qLowers = queries.map { $0.lowercased() }.filter { !$0.isEmpty }
    var best: AXNodeInfo?
    var bestScore = -1

    for n in nodes {
        if !roleSet.isEmpty && !roleSet.contains(n.role) { continue }
        let vis = isVisibleInWindow(n.frame, winFrame: winFrame)
        if visibleOnly && !vis { continue }
        let hay = (n.label + " " + n.value).lowercased()
        var score = -1
        for q in qLowers {
            if n.label.lowercased() == q { score = max(score, 100) }
            else if n.label.lowercased().hasPrefix(q) { score = max(score, 80) }
            else if hay.contains(q) { score = max(score, 60) }
        }
        guard score >= 0 else { continue }
        if vis { score += 30 }
        if n.actions.contains("AXPress") || n.actions.contains("AXPick") { score += 10 }
        if score > bestScore {
            bestScore = score
            best = n
        }
    }
    return best
}

@discardableResult
func silentPress(_ el: AXUIElement, ctx: GeminiContext, label: String, action: String = "AXPress") -> Bool {
    guard action != "AXRaise" else { return false }
    notifyCursorPiP(pid: ctx.pid, wid: ctx.wid, kind: "press", label: label, rect: axFrame(el), winRect: ctx.winFrame)
    if AXUIElementPerformAction(el, action as CFString) == .success { return true }
    for alt in ["AXPick", "AXConfirm"] where alt != action {
        if AXUIElementPerformAction(el, alt as CFString) == .success { return true }
    }
    return false
}

func silentCancelMenuIfOpen(_ ctx: GeminiContext) {
    let nodes = collectNodes(ctx.winEl, maxNodes: 300, maxDepth: 16)
    if let menu = nodes.first(where: { $0.role == "AXMenu" || $0.role == "AXMenuItem" }) {
        _ = AXUIElementPerformAction(menu.el, "AXCancel" as CFString)
        usleep(80_000)
    }
}

// ------------------------------------------------------------ Menu Bar API --

func collectMenuPaths(_ el: AXUIElement, prefix: [String], depth: Int, out: inout [String]) {
    if depth > 5 || out.count >= 250 { return }
    for child in axChildren(el) {
        let role = axRole(child)
        let title = oneLine(axString(child, kAXTitleAttribute as String) ?? "")
        if role == "AXMenu" {
            collectMenuPaths(child, prefix: prefix, depth: depth + 1, out: &out)
        } else if !title.isEmpty {
            let nextPrefix = prefix + [title]
            let sub = axChildren(child)
            if sub.isEmpty {
                let enabled = axBool(child, kAXEnabledAttribute as String) ?? true
                out.append(nextPrefix.joined(separator: " > ") + (enabled ? "" : " [disabled]"))
            } else {
                collectMenuPaths(child, prefix: nextPrefix, depth: depth + 1, out: &out)
            }
        }
    }
}

func findMenuItem(_ el: AXUIElement, parts: [String], idx: Int) -> AXUIElement? {
    if idx >= parts.count { return el }
    let target = parts[idx].lowercased()
    for child in axChildren(el) {
        if axRole(child) == "AXMenu" {
            if let hit = findMenuItem(child, parts: parts, idx: idx) { return hit }
            continue
        }
        let title = oneLine(axString(child, kAXTitleAttribute as String) ?? "").lowercased()
        if title == target || title.hasPrefix(target) || title.contains(target) {
            if idx == parts.count - 1 { return child }
            if let hit = findMenuItem(child, parts: parts, idx: idx + 1) { return hit }
        }
    }
    return nil
}

func invokeGeminiMenu(_ ctx: GeminiContext, candidatePaths: [[String]]) -> (ok: Bool, matched: String, error: String?) {
    guard let menuBarRaw = axCopy(ctx.appEl, kAXMenuBarAttribute as String) else {
        return (false, "", "Gemini menu bar unavailable")
    }
    let menuBar = unsafeBitCast(menuBarRaw, to: AXUIElement.self)
    for parts in candidatePaths {
        if let item = findMenuItem(menuBar, parts: parts, idx: 0) {
            let joined = parts.joined(separator: " > ")
            notifyCursorPiP(pid: ctx.pid, wid: ctx.wid, kind: "menu", label: "菜单 · \(joined)", rect: nil, winRect: ctx.winFrame)
            if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
                return (true, joined, nil)
            }
        }
    }
    return (false, "", "Menu path not found: \(candidatePaths.map { $0.joined(separator: " > ") }.joined(separator: " | "))")
}

// -------------------------------------------------- Safe Clipboard Snapshot --

struct ClipboardSnapshot {
    let items: [[NSPasteboard.PasteboardType: Data]]

    static func capture() -> ClipboardSnapshot {
        let pb = NSPasteboard.general
        var saved: [[NSPasteboard.PasteboardType: Data]] = []
        for item in pb.pasteboardItems ?? [] {
            var map: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types {
                if let d = item.data(forType: t) { map[t] = d }
            }
            if !map.isEmpty { saved.append(map) }
        }
        return ClipboardSnapshot(items: saved)
    }

    func restore() {
        let pb = NSPasteboard.general
        pb.clearContents()
        guard !items.isEmpty else { return }
        var pbItems: [NSPasteboardItem] = []
        for map in items {
            let it = NSPasteboardItem()
            for (t, d) in map { it.setData(d, forType: t) }
            pbItems.append(it)
        }
        pb.writeObjects(pbItems)
    }
}

// ---------------------------------------------------- Silent OCR Fallback --

func silentWindowOCR(_ ctx: GeminiContext) -> String {
    guard ctx.wid > 0 else { return "" }
    let tmp = "/tmp/gemini-desktop-ocr-\(getpid()).png"
    defer { try? FileManager.default.removeItem(atPath: tmp) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-x", "-o", "-l", String(ctx.wid), tmp]
    do { try p.run(); p.waitUntilExit() } catch { return "" }
    guard let img = NSImage(contentsOfFile: tmp),
          let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return "" }
    var lines: [String] = []
    let req = VNRecognizeTextRequest { r, _ in
        guard let obs = r.results as? [VNRecognizedTextObservation] else { return }
        for o in obs {
            if let top = o.topCandidates(1).first?.string { lines.append(top) }
        }
    }
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    req.usesLanguageCorrection = true
    try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
    return lines.joined(separator: "\n")
}

// ------------------------------------------------ State & Core Operations --

func parseModelLabel(_ label: String, mode: String = "chat") -> (model: String, thinking: String) {
    let lower = label.lowercased()
    var model = "unknown"
    if lower.contains("carbon") { model = "carbon" }
    else if lower.contains("neon") { model = "neon" }
    else if lower.contains("hydrogen") { model = "hydrogen" }
    else if lower.contains("自动") || lower.contains("auto") { model = "auto" }

    var thinking = ""
    if label.contains("高") || lower.contains("high") { thinking = "high" }
    else if label.contains("中") || lower.contains("medium") { thinking = "medium" }
    else if label.contains("低") || lower.contains("low") { thinking = "low" }
    else if mode == "chat" && (model == "hydrogen" || model == "neon" || model == "carbon") {
        // In Gemini chat mode, "低" (low) thinking is shown without a suffix (e.g. "Carbon，选择模型")
        thinking = "low"
    }
    return (model, thinking)
}

func inspectGeminiState(_ ctx: GeminiContext) -> [String: Any] {
    let nodes = collectNodes(ctx.winEl, maxNodes: 450, maxDepth: 18)
    let inputNode = findNode(nodes, roles: ["AXTextArea"], queries: ["问问 gemini", "分配任务", "ask gemini", "assign", "描述任务"], winFrame: ctx.winFrame)
        ?? nodes.first(where: { $0.role == "AXTextArea" && isVisibleInWindow($0.frame, winFrame: ctx.winFrame) })
    let modelBtn = findNode(nodes, roles: ["AXButton"], queries: ["选择模型", "choose model", "model"], winFrame: ctx.winFrame, visibleOnly: true)
    let chatBtn = findExactPrimaryButton(nodes, exactNames: ["对话", "chat"], winFrame: ctx.winFrame)
    let taskBtn = findExactPrimaryButton(nodes, exactNames: ["任务", "task"], winFrame: ctx.winFrame)
    let folderBtn = findNode(nodes, roles: ["AXButton"], queries: ["文件夹", "folder"], winFrame: ctx.winFrame, visibleOnly: true)
    let removeToolBtn = findNode(nodes, roles: ["AXButton"], queries: ["移除工具", "remove tool"], winFrame: ctx.winFrame, visibleOnly: true)
    let stopBtn = findNode(nodes, roles: ["AXButton"], queries: ["停止生成", "停止回答", "stop generating", "stop response", "立即回答", "answer now"], winFrame: ctx.winFrame, visibleOnly: true)
    let copyBtns = nodes.filter { $0.role == "AXButton" && ($0.label.lowercased().contains("copy response") || $0.label.contains("复制回复")) }
    let answerNowBtn = findNode(nodes, roles: ["AXButton"], queries: ["立即回答", "answer now"], winFrame: ctx.winFrame, visibleOnly: true)

    var mode = "chat"
    if let tb = taskBtn, tb.selected { mode = "task" }
    else if folderBtn != nil { mode = "task" }
    else if let inp = inputNode, (inp.label.contains("任务") || inp.label.lowercased().contains("task")) { mode = "task" }
    else if let cb = chatBtn, cb.selected { mode = "chat" }

    let parsed = parseModelLabel(modelBtn?.label ?? "", mode: mode)
    let isVirtual: Bool = {
        guard let wf = ctx.winFrame else { return false }
        let mainB = CGDisplayBounds(CGMainDisplayID())
        return wf.midX >= mainB.maxX || wf.midY >= mainB.maxY
    }()

    return [
        "ok": true,
        "running": true,
        "pid": Int(ctx.pid),
        "wid": Int(ctx.wid),
        "windowTitle": ctx.winTitle,
        "virtualDisplay": isVirtual,
        "mode": mode,
        "model": parsed.model,
        "thinking": parsed.thinking,
        "modelButtonLabel": modelBtn?.label ?? "",
        "inputPlaceholder": inputNode?.label ?? "",
        "hasActiveToolPill": removeToolBtn != nil,
        "hasFolderControl": folderBtn != nil,
        "generating": stopBtn != nil || answerNowBtn != nil,
        "canAnswerNow": answerNowBtn != nil,
        "copyResponseButtonsCount": copyBtns.count,
        "accessibilityTrusted": AXIsProcessTrusted(),
    ]
}

func findExactPrimaryButton(_ nodes: [AXNodeInfo], exactNames: [String], winFrame: CGRect?) -> AXNodeInfo? {
    let targets = Set(exactNames.map { $0.lowercased() })
    for n in nodes where n.role == "AXButton" {
        guard isVisibleInWindow(n.frame, winFrame: winFrame) else { continue }
        let p = n.primaryLabel.lowercased()
        if targets.contains(p) { return n }
    }
    return nil
}

func doSetMode(_ ctx: GeminiContext, mode: String) -> (ok: Bool, message: String) {
    let m = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let wantTask = ["task", "任务", "tasks", "agent"].contains(m)
    let wantChat = ["chat", "对话", "conversation"].contains(m)
    guard wantTask || wantChat else {
        return (false, "ERROR: invalid mode '\(mode)'; use 'chat' or 'task'")
    }
    let nodes = collectNodes(ctx.winEl, maxNodes: 350, maxDepth: 16)
    // Temporary Chat has no chat/task mode toggle (always chat) — NEVER accidentally click Search ("搜索对话")!
    if let inp = nodes.first(where: { $0.role == "AXTextArea" && isVisibleInWindow($0.frame, winFrame: ctx.winFrame) }),
       (inp.label.contains("临时对话") || inp.label.lowercased().contains("temporary")) {
        if wantChat { return (true, "temporary chat is already chat mode") }
        return (false, "ERROR: task mode is unavailable inside Temporary Chat; start a normal chat first")
    }
    let exactTargets = wantTask ? ["任务", "task"] : ["对话", "chat"]
    if let btn = findExactPrimaryButton(nodes, exactNames: exactTargets, winFrame: ctx.winFrame) {
        if btn.selected {
            return (true, "already in \(wantTask ? "task" : "chat") mode")
        }
        if silentPress(btn.el, ctx: ctx, label: "切换模式 · \(wantTask ? "任务" : "对话")") {
            usleep(220_000)
            return (true, "switched to \(wantTask ? "task" : "chat") mode")
        }
    }
    if wantTask {
        let menuRes = invokeGeminiMenu(ctx, candidatePaths: [["显示", "切换到任务"], ["View", "Switch to Tasks"]])
        if menuRes.ok {
            usleep(220_000)
            return (true, "switched to task mode via menu (\(menuRes.matched))")
        }
    }
    return (false, "ERROR: mode button '\(wantTask ? "任务" : "对话")' not visible (start a new chat first if inside an existing chat)")
}

func normalizeModelName(_ raw: String) -> (canonical: String, queries: [String])? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if s.isEmpty { return nil }
    if ["auto", "自动"].contains(s) { return ("auto", ["自动", "auto", "根据需求调整"]) }
    if ["hydrogen", "flash", "fast", "日常", "日常帮助"].contains(s) { return ("hydrogen", ["hydrogen", "日常帮助"]) }
    if ["neon", "thinking", "pro", "深入", "更深入的分析"].contains(s) { return ("neon", ["neon", "更深入的分析"]) }
    if ["carbon", "ultra", "max", "code", "coding", "代码", "复杂", "代码和复杂工作"].contains(s) { return ("carbon", ["carbon", "代码和复杂工作"]) }
    return (s, [raw])
}

func normalizeThinkingLevel(_ raw: String) -> (canonical: String, queries: [String])? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if s.isEmpty { return nil }
    if ["low", "fast", "低", "快速", "快速、高效"].contains(s) { return ("low", ["低、快速、高效", "快速、高效", "low"]) }
    if ["medium", "med", "balanced", "中", "适中", "深度适中"].contains(s) { return ("medium", ["中、深度适中", "深度适中", "medium"]) }
    if ["high", "max", "deep", "高", "详尽", "超级详尽"].contains(s) { return ("high", ["高、超级详尽", "超级详尽", "high"]) }
    return (s, [raw])
}

func doSetModelAndThinking(_ ctx: GeminiContext, modelRaw: String, thinkingRaw: String) -> (ok: Bool, details: [String: Any]) {
    let targetModel = normalizeModelName(modelRaw)
    let targetThink = normalizeThinkingLevel(thinkingRaw)
    guard targetModel != nil || targetThink != nil else {
        return (false, ["error": "provide `model` (auto|hydrogen|neon|carbon) and/or `thinking` (low|medium|high)"])
    }

    func findPicker() -> AXNodeInfo? {
        let nodes = collectNodes(ctx.winEl, maxNodes: 400, maxDepth: 18)
        return findNode(nodes, roles: ["AXButton"], queries: ["选择模型", "choose model"], winFrame: ctx.winFrame, visibleOnly: true)
    }

    func detectModeNow() -> String {
        let nodes = collectNodes(ctx.winEl, maxNodes: 350, maxDepth: 16)
        if findNode(nodes, roles: ["AXButton"], queries: ["文件夹", "folder"], winFrame: ctx.winFrame, visibleOnly: true) != nil {
            return "task"
        }
        if let tb = findNode(nodes, roles: ["AXButton"], queries: ["任务", "task"], winFrame: ctx.winFrame, visibleOnly: true), tb.selected {
            return "task"
        }
        return "chat"
    }

    func popoverChildren(of pBtn: AXNodeInfo) -> [AXNodeInfo] {
        let sub = collectNodes(pBtn.el, maxNodes: 80, maxDepth: 8)
        return sub.count > 1 ? Array(sub.dropFirst()) : []
    }

    func waitPopoverClosed(timeoutMs: Int = 650) {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            if let p = findPicker(), popoverChildren(of: p).isEmpty {
                usleep(120_000) // Let SwiftUI NSPopover fade animation settle
                return
            }
            usleep(60_000)
        }
    }

    func openPickerPopover(label: String) -> (picker: AXNodeInfo, items: [AXNodeInfo])? {
        for attempt in 0..<3 {
            guard let p = findPicker() else { return nil }
            let existing = popoverChildren(of: p)
            if !existing.isEmpty {
                return (p, existing)
            }
            _ = silentPress(p.el, ctx: ctx, label: attempt == 0 ? label : "\(label) (重试)")
            let deadline = Date().addingTimeInterval(0.65)
            while Date() < deadline {
                usleep(70_000)
                if let pNow = findPicker() {
                    let items = popoverChildren(of: pNow)
                    if !items.isEmpty { return (pNow, items) }
                }
            }
            usleep(180_000)
        }
        return nil
    }

    var notes: [String] = []
    let curMode = detectModeNow()
    guard let pickerBtn0 = findPicker() else {
        return (false, ["error": "model selector button not found in current Gemini view"])
    }

    let curParsed = parseModelLabel(pickerBtn0.label, mode: curMode)
    let needModelChange = targetModel != nil && curParsed.model != targetModel!.canonical
    let needThinkChange = targetThink != nil && curParsed.thinking != targetThink!.canonical

    if !needModelChange && !needThinkChange {
        return (true, ["ok": true, "model": curParsed.model, "thinking": curParsed.thinking, "changed": false, "label": pickerBtn0.label])
    }

    func cycleViaMenuFallback() -> (ok: Bool, details: [String: Any])? {
        let wantModel = targetModel?.canonical ?? curParsed.model
        let wantThink = targetThink?.canonical
        for step in 1...14 {
            let mRes = invokeGeminiMenu(ctx, candidatePaths: [["编辑", "下一个模型"], ["Edit", "Next Model"]])
            if !mRes.ok { return nil }
            usleep(140_000)
            guard let pNow = findPicker() else { continue }
            let nowMode = detectModeNow()
            let nowParsed = parseModelLabel(pNow.label, mode: nowMode)
            let modelOk = nowParsed.model == wantModel
            let thinkOk = (wantThink == nil) || (wantModel == "auto") || (nowMode == "task") || (nowParsed.thinking == wantThink)
            if modelOk && thinkOk {
                return (true, [
                    "ok": true,
                    "model": nowParsed.model,
                    "thinking": nowParsed.thinking,
                    "changed": true,
                    "label": pNow.label,
                    "notes": ["menu_cycle_fallback(\(step))"],
                ])
            }
        }
        return nil
    }

    // 1. Select Model if requested
    if let tm = targetModel, needModelChange {
        guard let opened = openPickerPopover(label: "打开模型选择") else {
            if let cycled = cycleViaMenuFallback() { return cycled }
            return (false, ["error": "failed to open model picker popover (and menu-cycle fallback did not match target)"])
        }
        if let mBtn = findNode(opened.items, roles: ["AXButton"], queries: tm.queries, winFrame: nil, visibleOnly: false) {
            _ = silentPress(mBtn.el, ctx: ctx, label: "选择模型 · \(tm.canonical)")
            notes.append("model->\(tm.canonical)")
            waitPopoverClosed(timeoutMs: 750)
        } else {
            // Dismiss popover cleanly if target unavailable (e.g. 'auto' not available in task mode)
            _ = silentPress(opened.picker.el, ctx: ctx, label: "收起模型菜单")
            waitPopoverClosed(timeoutMs: 500)
            return (false, ["error": "model '\(tm.canonical)' not available in current mode (task mode supports hydrogen/neon/carbon)"])
        }
    }

    // 2. Select Thinking Level if requested (available in chat mode for non-auto models)
    if let tt = targetThink {
        if let pNow = findPicker() {
            let recheck = parseModelLabel(pNow.label, mode: curMode)
            if recheck.thinking == tt.canonical {
                notes.append("thinking_already(\(tt.canonical))")
            } else if recheck.model == "auto" || curMode == "task" {
                notes.append("thinking_level_not_available_in_current_mode_or_model")
            } else if let opened = openPickerPopover(label: "打开模型选择") {
                var lvlBtn = findNode(opened.items, roles: ["AXButton"], queries: tt.queries, winFrame: nil, visibleOnly: false)
                if lvlBtn == nil,
                   let te = findNode(opened.items, roles: ["AXButton"], queries: ["思考等级", "thinking level"], winFrame: nil, visibleOnly: false) {
                    _ = silentPress(te.el, ctx: ctx, label: "打开思考等级")
                    let deadline = Date().addingTimeInterval(0.75)
                    while Date() < deadline {
                        usleep(70_000)
                        if let pSub = findPicker() {
                            let subItems = popoverChildren(of: pSub)
                            if let hit = findNode(subItems, roles: ["AXButton"], queries: tt.queries, winFrame: nil, visibleOnly: false) {
                                lvlBtn = hit
                                break
                            }
                        }
                    }
                }
                if let hit = lvlBtn {
                    _ = silentPress(hit.el, ctx: ctx, label: "思考等级 · \(tt.canonical)")
                    notes.append("thinking->\(tt.canonical)")
                    waitPopoverClosed(timeoutMs: 750)
                } else {
                    if let pClose = findPicker(), !popoverChildren(of: pClose).isEmpty {
                        _ = silentPress(pClose.el, ctx: ctx, label: "收起模型菜单")
                        waitPopoverClosed(timeoutMs: 500)
                    }
                    notes.append("thinking_level_not_available_in_current_mode_or_model")
                }
            } else if let cycled = cycleViaMenuFallback() {
                return cycled
            } else {
                return (false, ["error": "failed to open model picker popover for thinking level '\(tt.canonical)'"])
            }
        }
    }

    // Ensure popover is closed cleanly
    if let pEnd = findPicker(), !popoverChildren(of: pEnd).isEmpty {
        _ = silentPress(pEnd.el, ctx: ctx, label: "收起模型菜单")
        waitPopoverClosed(timeoutMs: 500)
    }

    let finalBtn = findPicker()
    let finalParsed = parseModelLabel(finalBtn?.label ?? "", mode: curMode)
    let okModel = (targetModel == nil || finalParsed.model == targetModel!.canonical)
    let okThink = (targetThink == nil || finalParsed.model == "auto" || curMode == "task" || finalParsed.thinking == targetThink!.canonical)
    let okFinal = okModel && okThink
    return (okFinal, [
        "ok": okFinal,
        "model": finalParsed.model,
        "thinking": finalParsed.thinking,
        "label": finalBtn?.label ?? "",
        "notes": notes,
    ])
}

func doSetTool(_ ctx0: GeminiContext, toolRaw: String, clearExisting: Bool = true, allowMainPopup: Bool = false) -> (ok: Bool, message: String, ctx: GeminiContext, shielded: Bool) {
    var ctx = ctx0
    var shielded = false
    let t = toolRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let nodes0 = collectNodes(ctx.winEl, maxNodes: 350, maxDepth: 16)
    if clearExisting || t == "none" || t == "clear" || t == "off" {
        if let rmBtn = findNode(nodes0, roles: ["AXButton"], queries: ["移除工具", "remove tool"], winFrame: ctx.winFrame, visibleOnly: true) {
            _ = silentPress(rmBtn.el, ctx: ctx, label: "移除当前工具")
            usleep(180_000)
        }
        if t == "none" || t == "clear" || t == "off" {
            return (true, "cleared active tool pill", ctx, false)
        }
    }

    // Zero-Top-Intrusion Shield: pressing '附加' opens a native AppKit NSMenu (layer=101), which would
    // permanently order Gemini's main window above the user's foreground window if Gemini is on the main screen!
    let guardRes = shieldBeforePopupOp(ctx, opName: "gemini_set_tool(\(t))", allowMainPopup: allowMainPopup)
    if !guardRes.ok {
        return (false, guardRes.error ?? "blocked main-screen NSMenu", ctx, false)
    }
    ctx = guardRes.ctx
    shielded = guardRes.shielded

    let queryMap: [String: [String]] = [
        "remote_browser": ["远程浏览器", "remote browser"],
        "cloud_computer": ["远程浏览器", "remote browser", "云端电脑"],
        "cloud_browser": ["远程浏览器", "remote browser"],
        "deep_research": ["deep research", "深度研究"],
        "research": ["deep research", "深度研究"],
        "canvas": ["canvas"],
        "image": ["生成图片", "create image", "imagen"],
        "video": ["生成视频", "create video", "veo"],
        "music": ["创作音乐", "create music", "lyria"],
        "guided_learning": ["学习辅导", "guided learning"],
        "learning": ["学习辅导", "guided learning"],
        "personalization": ["个性化智能服务", "personalization"],
    ]
    let targetQueries = queryMap[t] ?? [toolRaw]

    let nodes1 = collectNodes(ctx.winEl, maxNodes: 350, maxDepth: 16)
    guard let plusBtn = findNode(nodes1, roles: ["AXButton"], queries: ["附加", "attach", "add", "工具"], winFrame: ctx.winFrame, visibleOnly: true) else {
        return (false, "ERROR: '附加' button not found", ctx, shielded)
    }
    guard silentPress(plusBtn.el, ctx: ctx, label: "打开附加与工具菜单") else {
        return (false, "ERROR: failed to open '附加' menu", ctx, shielded)
    }
    usleep(240_000)

    let menuNodes = collectNodes(ctx.winEl, maxNodes: 400, maxDepth: 18)
    if let item = findNode(menuNodes, roles: ["AXMenuItem"], queries: targetQueries, winFrame: ctx.winFrame, visibleOnly: false) {
        if silentPress(item.el, ctx: ctx, label: "启用工具 · \(t)") {
            usleep(260_000)
            let suffix = shielded ? " [auto-shielded onto QuietVirtualDisplay]" : ""
            return (true, "enabled tool '\(t)' via MenuItem '\(item.label)'\(suffix)", ctx, shielded)
        }
    }
    silentCancelMenuIfOpen(ctx)
    return (false, "ERROR: tool '\(toolRaw)' not found in current mode's 附加 menu (note: Canvas/Deep Research/Image/Video/Music require 'chat' mode; Remote Browser works in both 'chat' and 'task' modes)", ctx, shielded)
}

func doReadLatestReply(_ ctx: GeminiContext, wait: Bool, timeoutSec: Double, saveTo: String, includeOcrFallback: Bool) -> [String: Any] {
    let deadline = Date().addingTimeInterval(max(1.0, min(600.0, timeoutSec)))
    var generating = false
    var copyBtn: AXNodeInfo? = nil

    while true {
        if let err = checkEmergencyStop() {
            return ["ok": false, "error": err]
        }
        let nodes = collectNodes(ctx.winEl, maxNodes: 550, maxDepth: 20)
        let stopBtn = findNode(nodes, roles: ["AXButton"], queries: ["停止生成", "停止回答", "stop generating", "stop response", "立即回答", "answer now"], winFrame: ctx.winFrame, visibleOnly: true)
        generating = (stopBtn != nil)

        // Scroll to bottom if "Scroll to bottom" button is visible so latest virtualized Copy button mounts
        if let scrollBtn = findNode(nodes, roles: ["AXButton"], queries: ["scroll to bottom", "滚动到底部"], winFrame: ctx.winFrame, visibleOnly: true) {
            _ = silentPress(scrollBtn.el, ctx: ctx, label: "滚动到底部")
            usleep(220_000)
        }

        let refreshed = collectNodes(ctx.winEl, maxNodes: 600, maxDepth: 20)
        let stopBtn2 = findNode(refreshed, roles: ["AXButton"], queries: ["停止生成", "停止回答", "stop generating", "stop response", "立即回答", "answer now"], winFrame: ctx.winFrame, visibleOnly: true)
        generating = (stopBtn2 != nil)

        let copies = refreshed.filter {
            $0.role == "AXButton" && ($0.label.lowercased().contains("copy response") || $0.label.contains("复制回复"))
        }
        // Prefer the bottom-most (latest) Copy response button
        copyBtn = copies.sorted { ($0.frame?.maxY ?? 0) > ($1.frame?.maxY ?? 0) }.first

        if !wait || (!generating && copyBtn != nil) || Date() >= deadline {
            break
        }
        usleep(1_000_000) // 1s polite poll
    }

    if generating && copyBtn == nil {
        let preview = includeOcrFallback ? silentWindowOCR(ctx) : ""
        return [
            "ok": true,
            "done": false,
            "generating": true,
            "text": preview,
            "source": preview.isEmpty ? "none" : "ocr_preview",
        ]
    }

    // Lossless extraction via Copy response + full NSPasteboard backup/restore!
    if let cb = copyBtn {
        let backup = ClipboardSnapshot.capture()
        let pb = NSPasteboard.general
        let sentinel = "__QCU_GEMINI_SENTINEL_\(UUID().uuidString)__"
        pb.clearContents()
        pb.setString(sentinel, forType: .string)
        let beforeChangeCount = pb.changeCount

        if !isVisibleInWindow(cb.frame, winFrame: ctx.winFrame), cb.actions.contains("AXScrollToVisible") {
            _ = AXUIElementPerformAction(cb.el, "AXScrollToVisible" as CFString)
            usleep(80_000)
        }
        _ = silentPress(cb.el, ctx: ctx, label: "无损读取回复")

        var copied: String? = nil
        for _ in 0..<20 {
            usleep(50_000)
            if pb.changeCount != beforeChangeCount, let s = pb.string(forType: .string), s != sentinel {
                copied = s
                break
            }
        }
        backup.restore()

        if let text = copied {
            var savedPath = ""
            if !saveTo.isEmpty {
                let expanded = (saveTo as NSString).expandingTildeInPath
                try? FileManager.default.createDirectory(atPath: (expanded as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                if (try? text.write(toFile: expanded, atomically: true, encoding: .utf8)) != nil {
                    savedPath = expanded
                }
            }
            return [
                "ok": true,
                "done": !generating,
                "generating": generating,
                "source": "copy_response_lossless",
                "length": text.count,
                "savedTo": savedPath,
                "text": text,
            ]
        }
    }

    if includeOcrFallback {
        let ocr = silentWindowOCR(ctx)
        return [
            "ok": true,
            "done": !generating,
            "generating": generating,
            "source": "vision_ocr_fallback",
            "length": ocr.count,
            "text": ocr,
        ]
    }
    return ["ok": false, "done": !generating, "generating": generating, "error": "no Copy response button found yet"]
}

// --------------------------------------------------- Launch / Quietwin CLI --

func quietwinBinaryPath() -> String? {
    return siblingBinaryPath("quietwin")
}

func runQuietLaunchOrRestart(restart: Bool, confine: Bool) -> [String: Any] {
    if let qwin = quietwinBinaryPath() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: qwin)
        p.arguments = [
            restart ? "restart" : "launch",
            "--bundle", GEMINI_BUNDLE_ID,
            "--mode", confine ? "vdisplay" : "behind",
            "--grace-ms", "4500",
        ]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                return obj
            }
        } catch {}
    }
    // Built-in zero-focus NSWorkspace fallback if quietwin is absent
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: GEMINI_BUNDLE_ID) else {
        return ["ok": false, "error": "Gemini.app (\(GEMINI_BUNDLE_ID)) not installed"]
    }
    if restart {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: GEMINI_BUNDLE_ID) {
            _ = app.terminate()
        }
        usleep(600_000)
    }
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = false
    cfg.hides = true
    cfg.addsToRecentItems = false
    let sem = DispatchSemaphore(value: 0)
    var outPid: pid_t = 0
    NSWorkspace.shared.openApplication(at: url, configuration: cfg) { app, _ in
        outPid = app?.processIdentifier ?? 0
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + 5.0)
    return ["ok": outPid > 0, "pid": Int(outPid), "bundleId": GEMINI_BUNDLE_ID, "mode": "nsworkspace_background"]
}

// ------------------------------------------------------------ MCP Schemas --

let TOOLS: [[String: Any]] = [
    [
        "name": "gemini_status",
        "description": "Inspect live state of the native Gemini macOS app (com.google.GeminiMacOS): running status, PID, window title, current mode (chat vs task), active model (auto/hydrogen/neon/carbon), thinking level (low/medium/high), active tool pill, and whether a response is currently generating.",
        "inputSchema": ["type": "object", "properties": [:] as [String: Any]],
    ],
    [
        "name": "gemini_launch",
        "description": "Silently launch or atomically restart Gemini.app without stealing focus or popping to the top (uses quietwin zero-intrusion launch/restart shield).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "restart": ["type": "boolean", "description": "If true, cleanly terminates existing Gemini.app and restarts it silently (default false)"],
                "confine": ["type": "boolean", "description": "If true (default), confines Gemini.app to the diagonal virtual display; if false, keeps it silently behind user's foreground window"],
            ],
        ],
    ],
    [
        "name": "gemini_new_chat",
        "description": "Start a brand-new Gemini conversation (or incognito temporary chat) and optionally configure mode (defaults to 'task' / 任务 for non-temporary chats to avoid Chat-mode 'language model' refusals), model (auto/hydrogen/neon/carbon), thinking level (low/medium/high), and built-in tool (remote_browser/deep_research/canvas/image/video/music/guided_learning) in one call.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "temporary": ["type": "boolean", "description": "If true, starts a Temporary Chat (临时对话: chat-only, not saved to history or training). Leave false to use preferred Task mode."],
                "mode": ["type": "string", "description": "Optional mode: 'task' (任务, default for non-temporary new chats) | 'chat' (对话)"],
                "model": ["type": "string", "description": "Optional model: 'auto' | 'hydrogen' | 'neon' | 'carbon'"],
                "thinking": ["type": "string", "description": "Optional thinking intensity (chat mode): 'low' | 'medium' | 'high'"],
                "tool": ["type": "string", "description": "Optional built-in tool: 'remote_browser' (云端电脑/远程浏览器) | 'deep_research' | 'canvas' | 'image' | 'video' | 'music' | 'guided_learning' | 'none'"],
            ],
        ],
    ],
    [
        "name": "gemini_set_mode",
        "description": "Switch Gemini between Chat mode ('chat' / 对话) and autonomous Task mode ('task' / 任务, which supports local folder connection and multi-step execution).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "mode": ["type": "string", "description": "'chat' (对话) | 'task' (任务)"],
            ],
            "required": ["mode"],
        ],
    ],
    [
        "name": "gemini_set_model",
        "description": "Select Gemini model (auto / hydrogen / neon / carbon) and/or thinking intensity (low / medium / high) silently via the native model picker.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "model": ["type": "string", "description": "'auto' (自动) | 'hydrogen' (日常帮助) | 'neon' (更深入的分析) | 'carbon' (代码和复杂工作)"],
                "thinking": ["type": "string", "description": "'low' (低·快速高效) | 'medium' (中·深度适中) | 'high' (高·超级详尽) — available in chat mode for hydrogen/neon/carbon"],
            ],
        ],
    ],
    [
        "name": "gemini_set_tool",
        "description": "Enable or clear any Gemini built-in tool from the '+' (附加) menu: remote_browser / cloud_computer (远程浏览器/云端电脑), deep_research, canvas, image (生成图片), video (生成视频), music (创作音乐), guided_learning (学习辅导), personalization (个性化智能服务), or 'none' to clear.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "tool": ["type": "string", "description": "'remote_browser' | 'cloud_computer' | 'deep_research' | 'canvas' | 'image' | 'video' | 'music' | 'guided_learning' | 'personalization' | 'none'"],
                "clear_existing": ["type": "boolean", "description": "Clear any existing tool pill before enabling the new tool (default true)"],
            ],
            "required": ["tool"],
        ],
    ],
    [
        "name": "gemini_attach",
        "description": "Trigger Gemini attachment/context sources silently: local file ('file'), Google Drive ('drive'), Photos ('photos'), Camera ('camera'), Notebook ('notebook'), Maps ('maps'), or Task-mode local folder connector ('folder').",
        "inputSchema": [
            "type": "object",
            "properties": [
                "source": ["type": "string", "description": "'file' | 'drive' | 'photos' | 'camera' | 'notebook' | 'maps' | 'folder'"],
            ],
            "required": ["source"],
        ],
    ],
    [
        "name": "gemini_screen_share",
        "description": "Control Gemini's Screen Sharing (共享屏幕) feature: open window picker ('select_window' / 选择窗口), screen region selector ('select_region' / 从屏幕上选择), or inspect status ('status').",
        "inputSchema": [
            "type": "object",
            "properties": [
                "action": ["type": "string", "description": "'select_window' (选择窗口) | 'select_region' (从屏幕上选择) | 'status'"],
            ],
            "required": ["action"],
        ],
    ],
    [
        "name": "gemini_send",
        "description": "Write and submit a prompt to Gemini silently (zero focus theft). Prefers Task mode ('task' / 任务按钮) automatically on fresh non-temporary chats to avoid Chat-mode 'language model' refusals (pass mode:'chat' to force Chat mode). Optionally switches model/thinking/tool first, and optionally waits for completion (`wait_for_reply: true`) to return the full lossless Markdown response.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "prompt": ["type": "string", "description": "Prompt text to send to Gemini"],
                "submit": ["type": "boolean", "description": "Whether to press Submit immediately (default true; set false to only draft text)"],
                "new_chat": ["type": "boolean", "description": "Start a fresh conversation before sending (default false)"],
                "temporary": ["type": "boolean", "description": "If new_chat=true, use Temporary Chat (临时对话: chat-only). Leave false to enable preferred Task mode."],
                "mode": ["type": "string", "description": "Optional mode before sending: 'task' (任务, preferred default on fresh non-temporary chats) | 'chat' (对话)"],
                "model": ["type": "string", "description": "Optional model before sending: 'auto' | 'hydrogen' | 'neon' | 'carbon'"],
                "thinking": ["type": "string", "description": "Optional thinking level: 'low' | 'medium' | 'high'"],
                "tool": ["type": "string", "description": "Optional tool: 'remote_browser' | 'deep_research' | 'canvas' | 'image' | 'video' | 'music' | 'guided_learning' | 'none'"],
                "wait_for_reply": ["type": "boolean", "description": "If true, waits until generation finishes and returns the lossless Markdown reply (default false for async non-blocking)"],
                "timeout_sec": ["type": "number", "description": "Max seconds to wait when wait_for_reply=true (default 180, max 600)"],
                "save_to": ["type": "string", "description": "Optional file path to save the full Markdown response"],
            ],
            "required": ["prompt"],
        ],
    ],
    [
        "name": "gemini_read_reply",
        "description": "Read Gemini's latest reply losslessly as full Markdown (safely snapshots & restores user's clipboard while clicking 'Copy response', never steals focus). Supports polling until generation completes (`wait: true`).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "wait": ["type": "boolean", "description": "Poll until generation finishes (default false)"],
                "timeout_sec": ["type": "number", "description": "Max seconds to wait when wait=true (default 180, max 600)"],
                "save_to": ["type": "string", "description": "Optional file path to write the lossless Markdown reply"],
                "include_ocr_fallback": ["type": "boolean", "description": "Fall back to silent Vision OCR if Copy response is unavailable (default true)"],
            ],
        ],
    ],
    [
        "name": "gemini_control_generation",
        "description": "Control active or finished Gemini generation silently: 'answer_now' (立即回答, skip remaining thinking), 'stop' (停止生成), 'regenerate' (重新生成), or 'scroll_bottom' (滚动到底部).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "action": ["type": "string", "description": "'answer_now' | 'stop' | 'regenerate' | 'scroll_bottom'"],
            ],
            "required": ["action"],
        ],
    ],
    [
        "name": "gemini_chats",
        "description": "Manage Gemini sidebar conversations silently: list recent chats ('list'), open a chat by title substring ('open'), open search ('search'), cycle task filter ('filter'), or toggle sidebar ('toggle_sidebar').",
        "inputSchema": [
            "type": "object",
            "properties": [
                "action": ["type": "string", "description": "'list' (default) | 'open' | 'search' | 'filter' | 'toggle_sidebar'"],
                "title": ["type": "string", "description": "Title substring when action='open'"],
            ],
        ],
    ],
    [
        "name": "gemini_navigate",
        "description": "Navigate to any section of Gemini.app silently: 'library' (库), 'images' (图片), 'scheduled' (已排定/定时任务), 'student' (学生), 'gems' (更多>自定义 Gems), 'videos' (更多>视频), 'new_notebook' (新建笔记本), or 'settings' (设置).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "section": ["type": "string", "description": "'library' | 'images' | 'scheduled' | 'student' | 'gems' | 'videos' | 'new_notebook' | 'settings'"],
            ],
            "required": ["section"],
        ],
    ],
    [
        "name": "gemini_window_mode",
        "description": "Control Gemini desktop window placement & modes silently: 'confine_virtual' (park onto QuietVirtualDisplay with 1-click Dock/PiP recall), 'bring_to_main' (recall cleanly to main screen via quietwin), 'toggle_mini' (打开/关闭迷你对话), 'open_mini' (打开迷你对话), 'toggle_antigravity' (开启/关闭 Antigravity 联动), or 'reload' (重新加载).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "action": ["type": "string", "description": "'confine_virtual' | 'bring_to_main' | 'toggle_mini' | 'open_mini' | 'toggle_antigravity' | 'reload'"],
            ],
            "required": ["action"],
        ],
    ],
    [
        "name": "gemini_menu",
        "description": "List all available Gemini.app menu bar commands (omit `click_path`) or silently invoke any menu command in the background (e.g. '编辑 > 下一个模型', '文件 > 发起新的临时对话').",
        "inputSchema": [
            "type": "object",
            "properties": [
                "click_path": ["type": "string", "description": "Optional '>' separated menu path to invoke silently"],
            ],
        ],
    ],
]

// ------------------------------------------------------------ Tool Router --

func jsonResult(_ obj: Any, isError: Bool = false) -> [String: Any] {
    let text: String
    if let s = obj as? String {
        text = s
    } else if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let s = String(data: data, encoding: .utf8) {
        text = s
    } else {
        text = String(describing: obj)
    }
    var r: [String: Any] = ["content": [["type": "text", "text": text]]]
    if isError { r["isError"] = true }
    return r
}

func callTool(_ name: String, _ a: [String: Any]) -> [String: Any] {
    func str(_ k: String) -> String { (a[k] as? String) ?? "" }
    func flag(_ k: String, _ d: Bool = false) -> Bool { (a[k] as? Bool) ?? d }
    func dbl(_ k: String, _ d: Double) -> Double { (a[k] as? NSNumber)?.doubleValue ?? d }

    if name != "gemini_status" {
        if let err = checkEmergencyStop() { return jsonResult(["ok": false, "error": err], isError: true) }
    }

    if name == "gemini_launch" {
        let res = runQuietLaunchOrRestart(restart: flag("restart", false), confine: flag("confine", true))
        return jsonResult(res, isError: !(res["ok"] as? Bool ?? false))
    }

    let resolved = resolveGeminiContext()
    guard let ctx = resolved.ctx else {
        return jsonResult(["ok": false, "error": resolved.error ?? "Gemini unavailable"], isError: true)
    }

    switch name {
    case "gemini_status":
        return jsonResult(inspectGeminiState(ctx))

    case "gemini_new_chat":
        let temporary = flag("temporary", false)
        let menuPaths = temporary
            ? [["文件", "发起新的临时对话"], ["File", "New Temporary Chat"]]
            : [["文件", "发起新对话"], ["File", "New Chat"]]
        let mRes = invokeGeminiMenu(ctx, candidatePaths: menuPaths)
        if !mRes.ok {
            let nodes = collectNodes(ctx.winEl, maxNodes: 250, maxDepth: 14)
            let q = temporary ? ["临时对话", "temporary"] : ["发起新对话", "new chat"]
            guard let btn = findNode(nodes, roles: ["AXButton"], queries: q, winFrame: ctx.winFrame, visibleOnly: true),
                  silentPress(btn.el, ctx: ctx, label: temporary ? "发起临时对话" : "发起新对话") else {
                return jsonResult(["ok": false, "error": mRes.error ?? "failed to start new chat"], isError: true)
            }
        }
        usleep(350_000)

        var steps: [String] = [temporary ? "new_temporary_chat" : "new_chat"]
        let mode = str("mode")
        if !mode.isEmpty {
            let r = doSetMode(ctx, mode: mode)
            steps.append("mode:\(r.message)")
        } else if !temporary {
            // Prefer Task mode ("任务") by default on non-temporary new chats to avoid Chat-mode refusals.
            let r = doSetMode(ctx, mode: "task")
            steps.append("auto_mode:\(r.message)")
        }
        let model = str("model")
        let thinking = str("thinking")
        if !model.isEmpty || !thinking.isEmpty {
            let r = doSetModelAndThinking(ctx, modelRaw: model, thinkingRaw: thinking)
            steps.append("model_thinking:\(r.ok)")
        }
        var curCtx = ctx
        let tool = str("tool")
        if !tool.isEmpty {
            let r = doSetTool(curCtx, toolRaw: tool, allowMainPopup: flag("allow_main_screen_popup", false))
            curCtx = r.ctx
            steps.append("tool:\(r.message)")
        }
        var st = inspectGeminiState(curCtx)
        st["steps"] = steps
        return jsonResult(st)

    case "gemini_set_mode":
        let r = doSetMode(ctx, mode: str("mode"))
        return jsonResult(["ok": r.ok, "message": r.message, "state": inspectGeminiState(ctx)], isError: !r.ok)

    case "gemini_set_model":
        let r = doSetModelAndThinking(ctx, modelRaw: str("model"), thinkingRaw: str("thinking"))
        return jsonResult(r.details, isError: !r.ok)

    case "gemini_set_tool":
        let r = doSetTool(ctx, toolRaw: str("tool"), clearExisting: flag("clear_existing", true), allowMainPopup: flag("allow_main_screen_popup", false))
        return jsonResult(["ok": r.ok, "message": r.message, "shieldedToVirtualDisplay": r.shielded], isError: !r.ok)

    case "gemini_attach":
        let src = str("source").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let gAttach = shieldBeforePopupOp(ctx, opName: "gemini_attach(\(src))", allowMainPopup: flag("allow_main_screen_popup", false))
        guard gAttach.ok else {
            return jsonResult(["ok": false, "error": gAttach.error ?? "blocked main-screen popup"], isError: true)
        }
        let aCtx = gAttach.ctx
        if src == "folder" || src == "文件夹" {
            let nodes = collectNodes(aCtx.winEl, maxNodes: 350, maxDepth: 16)
            if let fBtn = findNode(nodes, roles: ["AXButton"], queries: ["文件夹", "folder"], winFrame: aCtx.winFrame, visibleOnly: true) {
                let ok = silentPress(fBtn.el, ctx: aCtx, label: "打开任务文件夹连接")
                return jsonResult(["ok": ok, "source": "folder", "shieldedToVirtualDisplay": gAttach.shielded, "message": ok ? "triggered folder picker in task mode" : "failed to press 文件夹"], isError: !ok)
            }
            return jsonResult(["ok": false, "error": "'文件夹' button only appears in Task mode (call gemini_set_mode(mode:'task') first)"], isError: true)
        }
        let map: [String: [String]] = [
            "file": ["文件", "upload file", "file"],
            "drive": ["云端硬盘", "google drive", "drive"],
            "photos": ["相册", "photos"],
            "camera": ["相机", "camera"],
            "notebook": ["笔记本", "notebook"],
            "maps": ["地图", "maps"],
        ]
        guard let queries = map[src] else {
            return jsonResult(["ok": false, "error": "unknown source '\(src)'; use file|drive|photos|camera|notebook|maps|folder"], isError: true)
        }
        let nodes0 = collectNodes(aCtx.winEl, maxNodes: 350, maxDepth: 16)
        guard let plusBtn = findNode(nodes0, roles: ["AXButton"], queries: ["附加", "attach"], winFrame: aCtx.winFrame, visibleOnly: true),
              silentPress(plusBtn.el, ctx: aCtx, label: "打开附加菜单") else {
            return jsonResult(["ok": false, "error": "'附加' button not found"], isError: true)
        }
        usleep(240_000)
        let menuNodes = collectNodes(aCtx.winEl, maxNodes: 400, maxDepth: 18)
        if let item = findNode(menuNodes, roles: ["AXMenuItem"], queries: queries, winFrame: aCtx.winFrame, visibleOnly: false),
           silentPress(item.el, ctx: aCtx, label: "附加 · \(src)") {
            return jsonResult(["ok": true, "source": src, "matched": item.label, "shieldedToVirtualDisplay": gAttach.shielded])
        }
        silentCancelMenuIfOpen(aCtx)
        return jsonResult(["ok": false, "error": "attachment item '\(src)' not found in 附加 menu"], isError: true)

    case "gemini_screen_share":
        let act = str("action").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let nodes0 = collectNodes(ctx.winEl, maxNodes: 350, maxDepth: 16)
        guard let shareBtn0 = findNode(nodes0, roles: ["AXButton"], queries: ["共享屏幕", "share screen"], winFrame: ctx.winFrame, visibleOnly: true) else {
            return jsonResult(["ok": false, "error": "'共享屏幕' button not found in current view"], isError: true)
        }
        if act == "status" {
            return jsonResult(["ok": true, "available": true, "buttonLabel": shareBtn0.label, "selected": shareBtn0.selected])
        }
        let gShare = shieldBeforePopupOp(ctx, opName: "gemini_screen_share(\(act))", allowMainPopup: flag("allow_main_screen_popup", false))
        guard gShare.ok else {
            return jsonResult(["ok": false, "error": gShare.error ?? "blocked main-screen NSMenu"], isError: true)
        }
        let sCtx = gShare.ctx
        let q: [String]
        if act == "select_window" || act == "window" || act == "选择窗口" {
            q = ["选择窗口", "select window", "share window"]
        } else if act == "select_region" || act == "region" || act == "从屏幕上选择" {
            q = ["从屏幕上选择", "select from screen", "select region"]
        } else {
            return jsonResult(["ok": false, "error": "invalid action '\(act)'; use select_window | select_region | status"], isError: true)
        }
        let sNodes = collectNodes(sCtx.winEl, maxNodes: 350, maxDepth: 16)
        guard let shareBtn = findNode(sNodes, roles: ["AXButton"], queries: ["共享屏幕", "share screen"], winFrame: sCtx.winFrame, visibleOnly: true),
              silentPress(shareBtn.el, ctx: sCtx, label: "打开共享屏幕菜单") else {
            return jsonResult(["ok": false, "error": "failed to open 共享屏幕 menu"], isError: true)
        }
        usleep(240_000)
        let menuNodes = collectNodes(sCtx.winEl, maxNodes: 350, maxDepth: 16)
        if let item = findNode(menuNodes, roles: ["AXMenuItem"], queries: q, winFrame: sCtx.winFrame, visibleOnly: false),
           silentPress(item.el, ctx: sCtx, label: "共享屏幕 · \(item.label)") {
            return jsonResult(["ok": true, "action": act, "matched": item.label, "shieldedToVirtualDisplay": gShare.shielded])
        }
        silentCancelMenuIfOpen(sCtx)
        return jsonResult(["ok": false, "error": "menu item for '\(act)' not found under 共享屏幕"], isError: true)

    case "gemini_send":
        let prompt = str("prompt")
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return jsonResult(["ok": false, "error": "prompt is empty"], isError: true)
        }
        var curCtx = ctx
        let wantNewChat = flag("new_chat", false)
        let wantTemp = flag("temporary", false)
        if wantNewChat {
            let menuPaths = wantTemp
                ? [["文件", "发起新的临时对话"], ["File", "New Temporary Chat"]]
                : [["文件", "发起新对话"], ["File", "New Chat"]]
            let ncRes = invokeGeminiMenu(curCtx, candidatePaths: menuPaths)
            if !ncRes.ok {
                return jsonResult(["ok": false, "error": "new_chat failed (refusing to send into existing chat): \(ncRes.error ?? "unknown")"], isError: true)
            }
            usleep(450_000)
        }
        let explicitMode = str("mode")
        if !explicitMode.isEmpty {
            let modeRes = doSetMode(curCtx, mode: explicitMode)
            if !modeRes.ok {
                return jsonResult(["ok": false, "error": "set_mode failed: \(modeRes.message)"], isError: true)
            }
        } else if wantNewChat && !wantTemp {
            // Prefer Task mode ("任务") automatically on fresh non-temporary chats.
            _ = doSetMode(curCtx, mode: "task")
        } else if !wantNewChat && !wantTemp {
            // If currently on a fresh home view where the "任务" button is visible and unselected, enable it automatically without leaving an existing chat.
            let preNodes = collectNodes(curCtx.winEl, maxNodes: 300, maxDepth: 15)
            if let taskBtn = findExactPrimaryButton(preNodes, exactNames: ["任务", "task"], winFrame: curCtx.winFrame),
               !taskBtn.selected {
                if silentPress(taskBtn.el, ctx: curCtx, label: "默认优先开启 · 任务") {
                    usleep(220_000)
                }
            }
        }
        if !str("model").isEmpty || !str("thinking").isEmpty {
            let mtRes = doSetModelAndThinking(curCtx, modelRaw: str("model"), thinkingRaw: str("thinking"))
            if !mtRes.ok {
                return jsonResult(["ok": false, "error": "set_model failed (refusing to send with wrong model): \(mtRes.details["error"] ?? "unknown")"], isError: true)
            }
        }
        if !str("tool").isEmpty {
            let tRes = doSetTool(curCtx, toolRaw: str("tool"), allowMainPopup: flag("allow_main_screen_popup", false))
            curCtx = tRes.ctx
            if !tRes.ok {
                return jsonResult(["ok": false, "error": tRes.message], isError: true)
            }
        }

        let nodes = collectNodes(curCtx.winEl, maxNodes: 400, maxDepth: 18)
        guard let inputNode = findNode(nodes, roles: ["AXTextArea"], queries: ["问问 gemini", "分配任务", "ask gemini", "描述任务", "通过临时对话提问"], winFrame: curCtx.winFrame, visibleOnly: true)
            ?? nodes.first(where: { $0.role == "AXTextArea" && isVisibleInWindow($0.frame, winFrame: curCtx.winFrame) }) else {
            return jsonResult(["ok": false, "error": "Gemini prompt TextArea not found"], isError: true)
        }

        notifyCursorPiP(pid: curCtx.pid, wid: curCtx.wid, kind: "set", label: "写入提示词 \(prompt.count) 字符", rect: inputNode.frame, winRect: curCtx.winFrame)
        let rc = AXUIElementSetAttributeValue(inputNode.el, kAXValueAttribute as CFString, prompt as CFString)
        guard rc == .success else {
            return jsonResult(["ok": false, "error": "failed to set AXValue on prompt TextArea (\(rc.rawValue))"], isError: true)
        }
        usleep(180_000)

        let shouldSubmit = flag("submit", true)
        var submitted = false
        if shouldSubmit {
            let postNodes = collectNodes(curCtx.winEl, maxNodes: 400, maxDepth: 18)
            if let sendBtn = findNode(postNodes, roles: ["AXButton"], queries: ["提交", "发送", "submit", "send"], winFrame: curCtx.winFrame, visibleOnly: true) {
                submitted = silentPress(sendBtn.el, ctx: curCtx, label: "提交提示词")
            }
            if !submitted {
                return jsonResult(["ok": false, "error": "prompt written (\(prompt.count) chars), but '提交' button was not found"], isError: true)
            }
        }

        if shouldSubmit && flag("wait_for_reply", false) {
            usleep(1_200_000) // allow generation UI to mount
            var reply = doReadLatestReply(curCtx, wait: true, timeoutSec: dbl("timeout_sec", 180.0), saveTo: str("save_to"), includeOcrFallback: true)
            reply["submitted"] = true
            reply["promptChars"] = prompt.count
            return jsonResult(reply, isError: !(reply["ok"] as? Bool ?? false))
        }

        return jsonResult([
            "ok": true,
            "submitted": submitted,
            "promptChars": prompt.count,
            "state": inspectGeminiState(curCtx),
        ])

    case "gemini_read_reply":
        let res = doReadLatestReply(
            ctx,
            wait: flag("wait", false),
            timeoutSec: dbl("timeout_sec", 180.0),
            saveTo: str("save_to"),
            includeOcrFallback: flag("include_ocr_fallback", true)
        )
        return jsonResult(res, isError: !(res["ok"] as? Bool ?? false))

    case "gemini_control_generation":
        let act = str("action").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let qMap: [String: [String]] = [
            "answer_now": ["立即回答", "answer now"],
            "stop": ["停止生成", "停止回答", "stop generating", "stop response", "stop"],
            "regenerate": ["regenerate", "重新生成"],
            "scroll_bottom": ["scroll to bottom", "滚动到底部"],
        ]
        guard let queries = qMap[act] else {
            return jsonResult(["ok": false, "error": "invalid action '\(act)'; use answer_now | stop | regenerate | scroll_bottom"], isError: true)
        }
        let nodes = collectNodes(ctx.winEl, maxNodes: 500, maxDepth: 18)
        guard let btn = findNode(nodes, roles: ["AXButton"], queries: queries, winFrame: ctx.winFrame, visibleOnly: true) else {
            return jsonResult(["ok": false, "error": "button for '\(act)' not currently visible"], isError: true)
        }
        let ok = silentPress(btn.el, ctx: ctx, label: "控制生成 · \(act)")
        return jsonResult(["ok": ok, "action": act, "matched": btn.label], isError: !ok)

    case "gemini_chats":
        let act = str("action").isEmpty ? "list" : str("action").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch act {
        case "list":
            let nodes = collectNodes(ctx.winEl, maxNodes: 350, maxDepth: 14)
            let chats = nodes.filter {
                $0.role == "AXButton" && $0.actions.contains("AXShowMenu") && $0.actions.contains("AXPress") && !$0.label.isEmpty
            }.map { ["title": $0.label, "selected": $0.selected] }
            return jsonResult(["ok": true, "count": chats.count, "chats": chats])
        case "open":
            let t = str("title").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return jsonResult(["ok": false, "error": "title substring is required for action='open'"], isError: true) }
            let nodes = collectNodes(ctx.winEl, maxNodes: 400, maxDepth: 16)
            if let hit = findNode(nodes, roles: ["AXButton"], queries: [t], winFrame: ctx.winFrame, visibleOnly: false) {
                if !isVisibleInWindow(hit.frame, winFrame: ctx.winFrame), hit.actions.contains("AXScrollToVisible") {
                    _ = AXUIElementPerformAction(hit.el, "AXScrollToVisible" as CFString)
                    usleep(80_000)
                }
                let ok = silentPress(hit.el, ctx: ctx, label: "切换对话 · \(String(hit.label.prefix(20)))")
                usleep(250_000)
                return jsonResult(["ok": ok, "opened": hit.label], isError: !ok)
            }
            // Fallback: try "对话 > <title>" menu
            let mRes = invokeGeminiMenu(ctx, candidatePaths: [["对话", t], ["Chats", t]])
            return jsonResult(["ok": mRes.ok, "opened": mRes.matched, "error": mRes.error ?? ""], isError: !mRes.ok)
        case "search":
            let mRes = invokeGeminiMenu(ctx, candidatePaths: [["对话", "搜索"], ["Chats", "Search"]])
            return jsonResult(["ok": mRes.ok, "matched": mRes.matched], isError: !mRes.ok)
        case "filter":
            let nodes = collectNodes(ctx.winEl, maxNodes: 300, maxDepth: 14)
            if let btn = findNode(nodes, roles: ["AXHeading", "AXButton"], queries: ["全部", "按任务状态过滤", "filter"], winFrame: ctx.winFrame, visibleOnly: true) {
                let ok = silentPress(btn.el, ctx: ctx, label: "按任务状态过滤")
                return jsonResult(["ok": ok, "matched": btn.label], isError: !ok)
            }
            return jsonResult(["ok": false, "error": "task filter heading not found"], isError: true)
        case "toggle_sidebar":
            let mRes = invokeGeminiMenu(ctx, candidatePaths: [["显示", "打开/关闭边栏"], ["View", "Toggle Sidebar"]])
            return jsonResult(["ok": mRes.ok, "matched": mRes.matched], isError: !mRes.ok)
        default:
            return jsonResult(["ok": false, "error": "unknown action '\(act)'"], isError: true)
        }

    case "gemini_navigate":
        let sec = str("section").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if sec == "settings" || sec == "设置" {
            let gSet = shieldBeforePopupOp(ctx, opName: "gemini_navigate(settings)", allowMainPopup: flag("allow_main_screen_popup", false))
            guard gSet.ok else { return jsonResult(["ok": false, "error": gSet.error ?? "blocked"], isError: true) }
            let mRes = invokeGeminiMenu(gSet.ctx, candidatePaths: [["Gemini", "设置…"], ["Gemini", "Settings…"]])
            return jsonResult(["ok": mRes.ok, "section": "settings", "matched": mRes.matched, "shieldedToVirtualDisplay": gSet.shielded], isError: !mRes.ok)
        }
        if sec == "gems" || sec == "自定义" || sec == "videos" || sec == "视频" {
            let gNav = shieldBeforePopupOp(ctx, opName: "gemini_navigate(\(sec))", allowMainPopup: flag("allow_main_screen_popup", false))
            guard gNav.ok else { return jsonResult(["ok": false, "error": gNav.error ?? "blocked"], isError: true) }
            let nCtx = gNav.ctx
            let nodes = collectNodes(nCtx.winEl, maxNodes: 350, maxDepth: 16)
            guard let moreBtn = findNode(nodes, roles: ["AXButton"], queries: ["更多", "more"], winFrame: nCtx.winFrame, visibleOnly: true),
                  silentPress(moreBtn.el, ctx: nCtx, label: "展开更多导航") else {
                return jsonResult(["ok": false, "error": "'更多' button not found in sidebar"], isError: true)
            }
            usleep(240_000)
            let pop = collectNodes(nCtx.winEl, maxNodes: 350, maxDepth: 16)
            let q = (sec == "gems" || sec == "自定义") ? ["自定义", "gems"] : ["视频", "videos"]
            if let target = findNode(pop, roles: ["AXButton", "AXMenuItem"], queries: q, winFrame: nCtx.winFrame, visibleOnly: false),
               silentPress(target.el, ctx: nCtx, label: "前往 · \(target.label)") {
                return jsonResult(["ok": true, "section": sec, "matched": target.label, "shieldedToVirtualDisplay": gNav.shielded])
            }
            silentCancelMenuIfOpen(nCtx)
            return jsonResult(["ok": false, "error": "'\(sec)' item not found under 更多"], isError: true)
        }
        let nodes = collectNodes(ctx.winEl, maxNodes: 350, maxDepth: 16)
        let navMap: [String: [String]] = [
            "library": ["库", "library"],
            "images": ["图片", "images"],
            "scheduled": ["已排定", "scheduled"],
            "student": ["学生", "student"],
            "new_notebook": ["新建笔记本", "new notebook"],
        ]
        guard let queries = navMap[sec] else {
            return jsonResult(["ok": false, "error": "unknown section '\(sec)'; use library|images|scheduled|student|gems|videos|new_notebook|settings"], isError: true)
        }
        if let btn = findNode(nodes, roles: ["AXButton"], queries: queries, winFrame: ctx.winFrame, visibleOnly: true),
           silentPress(btn.el, ctx: ctx, label: "导航 · \(btn.label)") {
            usleep(200_000)
            return jsonResult(["ok": true, "section": sec, "matched": btn.label])
        }
        return jsonResult(["ok": false, "error": "sidebar button for '\(sec)' not found (is sidebar collapsed?)"], isError: true)

    case "gemini_window_mode":
        let act = str("action").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if act == "confine_virtual" || act == "confine" || act == "vdisplay" {
            let res = confineGeminiToVirtualDisplay(ctx)
            return jsonResult(["ok": res.ok, "action": "confine_virtual", "moved": res.moved, "note": res.note, "state": inspectGeminiState(res.ctx)], isError: !res.ok)
        }
        if act == "bring_to_main" || act == "release" || act == "main" {
            clearGeminiVdisplayLease()
            if let qwin = quietwinBinaryPath() {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: qwin)
                p.arguments = ["show", String(ctx.pid)]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try? p.run()
                p.waitUntilExit()
                usleep(180_000)
                let refreshed = resolveGeminiContext().ctx ?? ctx
                return jsonResult(["ok": true, "action": "bring_to_main", "state": inspectGeminiState(refreshed)])
            }
            return jsonResult(["ok": false, "error": "quietwin binary unavailable"], isError: true)
        }
        let pathMap: [String: [[String]]] = [
            "toggle_mini": [["显示", "打开/关闭迷你对话"], ["View", "Toggle Mini Chat"]],
            "open_mini": [["文件", "打开迷你对话"], ["File", "Open Mini Chat"]],
            "toggle_antigravity": [["显示", "开启/关闭 Antigravity"], ["View", "Toggle Antigravity"]],
            "reload": [["显示", "重新加载"], ["View", "Reload"]],
        ]
        guard let paths = pathMap[act] else {
            return jsonResult(["ok": false, "error": "unknown action '\(act)'; use confine_virtual|bring_to_main|toggle_mini|open_mini|toggle_antigravity|reload"], isError: true)
        }
        var wCtx = ctx
        var shielded = false
        if act == "open_mini" || act == "toggle_mini" {
            let gMini = shieldBeforePopupOp(ctx, opName: "gemini_window_mode(\(act))", allowMainPopup: flag("allow_main_screen_popup", false))
            guard gMini.ok else { return jsonResult(["ok": false, "error": gMini.error ?? "blocked"], isError: true) }
            wCtx = gMini.ctx
            shielded = gMini.shielded
        }
        let mRes = invokeGeminiMenu(wCtx, candidatePaths: paths)
        return jsonResult(["ok": mRes.ok, "action": act, "matched": mRes.matched, "shieldedToVirtualDisplay": shielded, "error": mRes.error ?? ""], isError: !mRes.ok)

    case "gemini_menu":
        let cp = str("click_path").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let menuBarRaw = axCopy(ctx.appEl, kAXMenuBarAttribute as String) else {
            return jsonResult(["ok": false, "error": "Gemini menu bar unavailable"], isError: true)
        }
        let menuBar = unsafeBitCast(menuBarRaw, to: AXUIElement.self)
        if cp.isEmpty {
            var paths: [String] = []
            for top in Array(axChildren(menuBar).dropFirst()) {
                let title = oneLine(axString(top, kAXTitleAttribute as String) ?? "")
                if !title.isEmpty { collectMenuPaths(top, prefix: [title], depth: 1, out: &paths) }
            }
            return jsonResult(["ok": true, "count": paths.count, "menus": paths])
        }
        let parts = cp.split(separator: ">").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let mRes = invokeGeminiMenu(ctx, candidatePaths: [parts])
        return jsonResult(["ok": mRes.ok, "matched": mRes.matched, "error": mRes.error ?? ""], isError: !mRes.ok)

    default:
        return jsonResult(["ok": false, "error": "unknown tool \(name)"], isError: true)
    }
}

// ------------------------------------------------------------ MCP Stdio --

let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
var protocolVersion = "2024-11-05"

func handleLine(_ line: String) {
    guard let data = line.data(using: .utf8),
          let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let id = msg["id"], let method = msg["method"] as? String else { return }
    let params = msg["params"] as? [String: Any] ?? [:]

    switch method {
    case "initialize":
        if let v = params["protocolVersion"] as? String, supportedVersions.contains(v) {
            protocolVersion = v
        }
        writeLine(["jsonrpc": "2.0", "id": id, "result": [
            "protocolVersion": protocolVersion,
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": ["name": "gemini-desktop", "version": "1.0.0"],
            "instructions": "Zero-intrusion native macOS Gemini.app (com.google.GeminiMacOS) MCP server. Prefer Task mode (`mode: 'task'` / 任务按钮, non-temporary chat) by default to avoid Chat-mode 'language model' refusals; gemini_new_chat and gemini_send auto-enable Task mode on fresh non-temporary chats unless mode:'chat' or temporary:true is explicitly requested. Encapsulates Chat/Task modes, Auto/Hydrogen/Neon/Carbon models, Low/Medium/High thinking intensity, Remote Browser (Cloud Computer), Deep Research, Canvas, Image/Video/Music generation, Screen Sharing, Attachments, Scheduled Actions, Gems, Mini Chat, Antigravity toggle, and lossless Markdown reply reading without stealing focus.",
        ]])
    case "ping":
        writeLine(["jsonrpc": "2.0", "id": id, "result": [:] as [String: Any]])
    case "tools/list":
        writeLine(["jsonrpc": "2.0", "id": id, "result": ["tools": TOOLS]])
    case "tools/call":
        let name = params["name"] as? String ?? ""
        let args = params["arguments"] as? [String: Any] ?? [:]
        writeLine(["jsonrpc": "2.0", "id": id, "result": callTool(name, args)])
    default:
        writeLine(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "method not found: \(method)"]])
    }
}

signal(SIGPIPE, SIG_IGN)
NSApplication.shared.setActivationPolicy(.prohibited)
if CommandLine.arguments.contains("--selftest") {
    let r = resolveGeminiContext()
    if let ctx = r.ctx {
        let st = inspectGeminiState(ctx)
        if let d = try? JSONSerialization.data(withJSONObject: st, options: [.prettyPrinted, .sortedKeys]),
           let s = String(data: d, encoding: .utf8) { print(s) }
    } else {
        print(r.error ?? "unavailable")
    }
    exit(0)
}

logErr("ready (accessibility=\(AXIsProcessTrusted()))")
while let line = readLine(strippingNewline: true) {
    let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if !t.isEmpty { handleLine(t) }
}
