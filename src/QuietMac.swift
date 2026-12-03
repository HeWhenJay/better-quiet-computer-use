// quiet-mac — 零干扰 macOS 原生桌面 Computer Use MCP 服务（基于 Accessibility + Vision）。
//
// 核心铁律（严格保障静默、不抢输入、不抢鼠标、不提窗口）：
//   1. 绝不调用 activate() / kAXRaiseAction / kAXMainAttribute / kAXFocusedAttribute（已彻底移除 focus 工具）。
//   2. 绝不调用 CGEventPost 发送全局键鼠事件，不触碰物理光标与键盘通道。
//   3. 文本通过 AXUIElementSetAttributeValue(kAXValueAttribute) 原地写入并回读校验。
//   4. 升级支持：
//      - `menu`: 后台读取并直接触发任意 App 顶部菜单项（无需聚焦窗口即可执行保存/导出/偏好设置等命令）
//      - `scroll`: 后台操纵 AXScrollBar / 滚动容器，不发鼠标滚轮事件
//      - `shot`: 支持按 `window` 索引静默抓指定窗口（兼容虚拟屏窗口 `.optionAll`），并支持 `ocr: true` 直接走 macOS Vision 提取图中文字
//      - `open_permission_settings`: 若未授予辅助功能权限，可一键打开系统设置并定位当前二进制路径

import Foundation
import ApplicationServices
import AppKit
import CoreGraphics
import Vision
import Darwin

// ---------------------------------------------------------------- utilities --

func writeLine(_ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
          let s = String(data: data, encoding: .utf8) else { return }
    FileHandle.standardOutput.write((s + "\n").data(using: .utf8)!)
}

func logErr(_ s: String) {
    FileHandle.standardError.write(("[quiet-mac] " + s + "\n").data(using: .utf8)!)
}

func clamp(_ s: String, _ n: Int) -> String {
    if s.count <= n { return s }
    return String(s.prefix(n)) + "…"
}

func oneLine(_ s: String) -> String {
    return s.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
}

// --------------------------------------------------------------- AX wrapping --

func axCopy(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
    var out: CFTypeRef?
    let e = AXUIElementCopyAttributeValue(el, attr as CFString, &out)
    if e == .success { return out }
    return nil
}

func axElements(_ el: AXUIElement, _ attr: String) -> [AXUIElement] {
    guard let v = axCopy(el, attr) else { return [] }
    if let arr = v as? [AXUIElement] { return arr }
    let ns = v as! CFArray
    var out: [AXUIElement] = []
    for i in 0..<CFArrayGetCount(ns) {
        let raw = CFArrayGetValueAtIndex(ns, i)
        out.append(unsafeBitCast(raw, to: AXUIElement.self))
    }
    return out
}

func axString(_ el: AXUIElement, _ attr: String) -> String? {
    if let v = axCopy(el, attr) as? String { return v }
    return nil
}

func axBool(_ el: AXUIElement, _ attr: String) -> Bool? {
    if let v = axCopy(el, attr) as? Bool { return v }
    return nil
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    return axElements(el, kAXChildrenAttribute as String)
}

func axActions(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    if AXUIElementCopyActionNames(el, &names) == .success,
       let arr = names as? [String] { return arr }
    return []
}

func axWindows(_ appEl: AXUIElement) -> [AXUIElement] {
    let direct = axElements(appEl, kAXWindowsAttribute as String)
    if !direct.isEmpty { return direct }
    var fallback: [AXUIElement] = []
    for attr in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
        if let w = axCopy(appEl, attr as String) {
            let el = unsafeBitCast(w, to: AXUIElement.self)
            if !fallback.contains(where: { CFEqual($0, el) }) { fallback.append(el) }
        }
    }
    if !fallback.isEmpty { return fallback }
    return axChildren(appEl).filter {
        axString($0, kAXRoleAttribute as String) == (kAXWindowRole as String)
    }
}

func axApp(_ pid: pid_t) -> AXUIElement {
    return AXUIElementCreateApplication(pid)
}

struct ElementGeom {
    let frame: CGRect?
    let collapsed: Bool
}

func axElementGeometry(_ el: AXUIElement) -> ElementGeom {
    var pt = CGPoint.zero
    var hasPt = false
    if let v = axCopy(el, kAXPositionAttribute as String) {
        hasPt = AXValueGetValue(v as! AXValue, .cgPoint, &pt)
    }
    var sz = CGSize.zero
    var hasSz = false
    if let v = axCopy(el, kAXSizeAttribute as String) {
        hasSz = AXValueGetValue(v as! AXValue, .cgSize, &sz)
    }
    if hasPt && hasSz && sz.width > 1 && sz.height > 1 {
        return ElementGeom(frame: CGRect(origin: pt, size: sz), collapsed: false)
    }
    return ElementGeom(frame: hasPt ? CGRect(origin: pt, size: .zero) : nil, collapsed: true)
}

func isElementOffscreen(_ geom: ElementGeom, winFrame: CGRect?) -> Bool {
    if geom.collapsed { return true }
    guard let f = geom.frame else { return true }
    if let wf = winFrame {
        return !f.intersects(wf.insetBy(dx: -4, dy: -4))
    }
    return false
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    let g = axElementGeometry(el)
    if !g.collapsed, let f = g.frame { return f }
    if let f = g.frame {
        return CGRect(x: f.origin.x - 12, y: f.origin.y - 12, width: 24, height: 24)
    }
    return nil
}

// ------------------------------------------------------ Visual Cursor IPC --

final class CursorBridge {
    static let shared = CursorBridge()

    var enabled: Bool
    let socketPath: String
    private var lastLaunchAttempt: CFAbsoluteTime = 0

    private init() {
        let env = ProcessInfo.processInfo.environment
        if let raw = env["QUIET_CURSOR"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           (raw == "0" || raw == "false" || raw == "off" || raw == "no") {
            self.enabled = false
        } else {
            self.enabled = true
        }
        if let s = env["QUIET_CURSOR_SOCKET"], !s.isEmpty {
            self.socketPath = s
        } else {
            self.socketPath = "/tmp/quiet-cursor-\(getuid()).sock"
        }
    }

    private func siblingBinaryPath() -> String? {
        let selfPath = URL(fileURLWithPath: CommandLine.arguments.first ?? "")
            .resolvingSymlinksInPath()
        let candidate = selfPath.deletingLastPathComponent().appendingPathComponent("quiet-cursor").path
        if FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    private func sendRaw(_ obj: [String: Any], timeoutMs: Int = 90) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              var payload = String(data: data, encoding: .utf8) else { return nil }
        payload += "\n"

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
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { return nil }

        _ = payload.withCString { ptr in Darwin.write(fd, ptr, strlen(ptr)) }
        _ = Darwin.shutdown(fd, SHUT_WR)

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 2048)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 { out.append(contentsOf: buf[0..<n]) }
            else { break }
        }
        let str = String(data: out, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (str?.isEmpty == false) ? str : nil
    }

    @discardableResult
    func ensureDaemon() -> Bool {
        if sendRaw(["cmd": "ping"], timeoutMs: 80) != nil {
            return true
        }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastLaunchAttempt < 5.0 { return false }
        lastLaunchAttempt = now

        guard let bin = siblingBinaryPath() else {
            logErr("quiet-cursor sibling binary not found")
            return false
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = [
            "--socket", socketPath,
            "--abort-file", SafetyControl.shared.abortFilePath,
            "--parent-pid", String(getpid()),
            "--idle-exit", "600",
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            logErr("failed to launch quiet-cursor: \(error)")
            return false
        }
        // Poll briefly for AppKit + Unix socket readiness (up to 1.5s on cold start)
        for _ in 0..<50 {
            usleep(30_000)
            if sendRaw(["cmd": "ping"], timeoutMs: 80) != nil {
                return true
            }
        }
        return false
    }

    func emit(
        kind: String,
        rect: CGRect?,
        point: CGPoint? = nil,
        label: String,
        app: String,
        pid: pid_t = 0,
        wid: CGWindowID = 0,
        title: String = "",
        winRect: CGRect? = nil,
        silentCursor: Bool = false
    ) {
        guard enabled || silentCursor else { return }
        guard rect != nil || point != nil || silentCursor else { return }
        var payload: [String: Any] = [
            "cmd": "event",
            "kind": kind,
            "label": clamp(oneLine(label), 42),
            "app": app,
            "source": "mac",
        ]
        if pid > 0 { payload["pid"] = Int(pid) }
        if wid > 0 { payload["wid"] = Int(wid) }
        if !title.isEmpty { payload["title"] = clamp(oneLine(title), 60) }
        if silentCursor { payload["silentCursor"] = true }
        if let r = rect {
            payload["rect"] = [Double(r.origin.x), Double(r.origin.y), Double(r.size.width), Double(r.size.height)]
        }
        if let wr = winRect, wr.width > 40, wr.height > 40 {
            payload["winRect"] = [Double(wr.origin.x), Double(wr.origin.y), Double(wr.size.width), Double(wr.size.height)]
        }
        if let p = point {
            payload["x"] = Double(p.x)
            payload["y"] = Double(p.y)
        }
        if sendRaw(payload, timeoutMs: 90) == nil {
            if ensureDaemon() {
                _ = sendRaw(payload, timeoutMs: 90)
            }
        }
    }

    func touchWindow(pid: pid_t, wid: CGWindowID, title: String, winRect: CGRect?, label: String) {
        guard pid > 0 || wid > 0 else { return }
        emit(
            kind: "inspect",
            rect: nil,
            point: nil,
            label: label,
            app: pid > 0 ? appName(pid) : "",
            pid: pid,
            wid: wid,
            title: title,
            winRect: winRect,
            silentCursor: true
        )
    }

    func command(_ obj: [String: Any], autoStart: Bool = false) -> String? {
        if let res = sendRaw(obj, timeoutMs: 250) { return res }
        if autoStart && ensureDaemon() {
            return sendRaw(obj, timeoutMs: 250)
        }
        return nil
    }
}

// ----------------------------------------- Emergency Stop & Sensitive Guard --

final class SafetyControl {
    static let shared = SafetyControl()

    let abortFilePath: String
    var guardEnabled: Bool
    var blockedTargets: Set<String>
    var allowedOverrides: Set<String> = []

    private init() {
        let env = ProcessInfo.processInfo.environment
        if let f = env["QUIET_ABORT_FILE"], !f.isEmpty {
            self.abortFilePath = f
        } else {
            self.abortFilePath = "/tmp/quiet-computer-use-abort-\(getuid())"
        }

        if let raw = env["QUIET_SENSITIVE_GUARD"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           (raw == "0" || raw == "false" || raw == "off" || raw == "no") {
            self.guardEnabled = false
        } else {
            self.guardEnabled = true
        }

        var defaults: Set<String> = [
            "com.apple.keychainaccess",
            "com.apple.securityagent",
            "com.apple.passwords",
            "com.1password.1password",
            "com.agilebits.onepassword7",
            "com.agilebits.onepassword-osx",
            "com.bitwarden.desktop",
            "com.lastpass.lastpass",
            "com.dashlane.dashlane",
            "org.keepassxc.keepassxc",
            "keychain access",
            "passwords",
            "钥匙串访问",
            "密码",
        ]
        if let extra = env["QUIET_BLOCKLIST"], !extra.isEmpty {
            for item in extra.split(separator: ",") {
                let s = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !s.isEmpty { defaults.insert(s) }
            }
        }
        self.blockedTargets = defaults
    }

    func abortErrorIfActive() -> String? {
        guard FileManager.default.fileExists(atPath: abortFilePath) else { return nil }
        var reason = "emergency stop sentinel active"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: abortFilePath)),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let r = obj["reason"] as? String, !r.isEmpty {
            reason = r
        }
        return "ERROR: EMERGENCY_STOP active (\(reason)). Call `control(action: \"resume\")` or click 恢复 on the status capsule to resume."
    }

    func triggerAbort(reason: String) -> String {
        let payload: [String: Any] = [
            "aborted": true,
            "reason": reason,
            "source": "mcp",
            "ts": Int(Date().timeIntervalSince1970),
            "pid": Int(getpid()),
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            let tmp = abortFilePath + ".tmp.\(getpid())"
            try? data.write(to: URL(fileURLWithPath: tmp), options: .atomic)
            chmod(tmp, 0o600)
            _ = Darwin.rename(tmp, abortFilePath)
        }
        _ = CursorBridge.shared.command(["cmd": "abort", "reason": reason, "source": "mcp"], autoStart: false)
        return "ok: EMERGENCY_STOP activated (\(reason)); sentinel=\(abortFilePath)"
    }

    func resume() -> String {
        unlink(abortFilePath)
        _ = CursorBridge.shared.command(["cmd": "resume"], autoStart: false)
        return "ok: EMERGENCY_STOP cleared; operations resumed"
    }

    func sensitiveBlockError(pid: pid_t) -> String? {
        guard guardEnabled else { return nil }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        let bundle = (app.bundleIdentifier ?? "").lowercased()
        let name = (app.localizedName ?? "").lowercased()
        if (!bundle.isEmpty && allowedOverrides.contains(bundle)) || (!name.isEmpty && allowedOverrides.contains(name)) {
            return nil
        }
        if (!bundle.isEmpty && blockedTargets.contains(bundle)) || (!name.isEmpty && blockedTargets.contains(name)) {
            return "ERROR: BLOCKED by sensitive-app guard (\(app.localizedName ?? "?") / \(app.bundleIdentifier ?? "-")). Call `control(action: \"allow_app\", target: \"\(bundle.isEmpty ? name : bundle)\")` if you explicitly want to allow access."
        }
        return nil
    }

    func sensitiveBlockError(ref: String) -> String? {
        let clean = ref.replacingOccurrences(of: "@", with: "")
        guard let pid = refPids[clean] else { return nil }
        return sensitiveBlockError(pid: pid)
    }

    func statusSummary() -> String {
        let aborted = FileManager.default.fileExists(atPath: abortFilePath)
        var lines: [String] = []
        lines.append("emergency_stop: \(aborted ? "ACTIVE" : "inactive")")
        lines.append("abort_file: \(abortFilePath)")
        lines.append("sensitive_guard: \(guardEnabled ? "enabled" : "disabled")")
        lines.append("blocked_count: \(blockedTargets.count)")
        if !allowedOverrides.isEmpty {
            lines.append("allowed_overrides: \(allowedOverrides.sorted().joined(separator: ", "))")
        }
        return lines.joined(separator: "\n")
    }
}

// ------------------------------------------------------------------- refs --

var refEls: [String: AXUIElement] = [:]
var refDescs: [String: String] = [:]
var refPids: [String: pid_t] = [:]
var refWids: [String: CGWindowID] = [:]
var refSeq = 0

func resetRefs() {
    refEls.removeAll()
    refDescs.removeAll()
    refPids.removeAll()
    refWids.removeAll()
    refSeq = 0
}

func registerRef(_ el: AXUIElement, desc: String, pid: pid_t, wid: CGWindowID = 0) -> String {
    refSeq += 1
    let ref = "a\(refSeq)"
    refEls[ref] = el
    refDescs[ref] = desc
    refPids[ref] = pid
    if wid > 0 { refWids[ref] = wid }
    return ref
}

func isValueSettable(_ el: AXUIElement) -> Bool {
    var settableOut: DarwinBoolean = false
    return AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settableOut) == .success
        && settableOut.boolValue
}

func formatFrameBrief(_ r: CGRect?) -> String {
    guard let r = r else { return "" }
    return " @\(Int(r.origin.x)),\(Int(r.origin.y)) \(Int(r.size.width))x\(Int(r.size.height))"
}

func describe(_ el: AXUIElement) -> (text: String, interesting: Bool) {
    let role = axString(el, kAXRoleAttribute as String) ?? "?"
    let shortRole = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role

    var label = axString(el, kAXTitleAttribute as String) ?? ""
    if label.isEmpty { label = axString(el, kAXDescriptionAttribute as String) ?? "" }
    if label.isEmpty { label = axString(el, kAXPlaceholderValueAttribute as String) ?? "" }

    var value = ""
    if let s = axCopy(el, kAXValueAttribute as String) as? String, s != label {
        value = oneLine(s)
    } else if let n = axCopy(el, kAXValueAttribute as String) as? NSNumber {
        value = n.stringValue
    }

    var parts = [shortRole]
    if !label.isEmpty { parts.append("\"" + oneLine(clamp(label, 80)) + "\"") }
    if !value.isEmpty { parts.append("value=\"" + clamp(value, 60) + "\"") }

    var flags: [String] = []
    if axBool(el, kAXEnabledAttribute as String) == false { flags.append("disabled") }
    if axBool(el, kAXFocusedAttribute as String) == true { flags.append("focused") }
    if let sel = axBool(el, kAXSelectedAttribute as String), sel { flags.append("selected") }
    if !flags.isEmpty { parts.append("[" + flags.joined(separator: " ") + "]") }

    let interesting = !label.isEmpty || !value.isEmpty || !flags.isEmpty
    return (parts.joined(separator: " "), interesting)
}

func walk(_ el: AXUIElement, pid: pid_t, wid: CGWindowID, depth: Int, maxDepth: Int,
          budget: inout Int, out: inout [String], includeBounds: Bool = false) {
    if budget <= 0 { return }
    budget -= 1

    let d = describe(el)
    let role = axString(el, kAXRoleAttribute as String) ?? "?"
    let kids = axChildren(el)

    let skip = !d.interesting && kids.count == 1 && role != (kAXWindowRole as String)

    if !skip {
        let ref = registerRef(el, desc: d.text, pid: pid, wid: wid)
        let pad = String(repeating: "  ", count: depth)
        let more = kids.count > 0 ? " (\(kids.count))" : ""
        let bStr = includeBounds ? formatFrameBrief(axFrame(el)) : ""
        out.append("\(pad)@\(ref) \(d.text)\(more)\(bStr)")
    }

    if depth >= maxDepth {
        if !kids.isEmpty && !skip {
            out.append(String(repeating: "  ", count: depth + 1) + "…")
        }
        return
    }
    for k in kids {
        walk(k, pid: pid, wid: wid, depth: skip ? depth : depth + 1,
             maxDepth: maxDepth, budget: &budget, out: &out, includeBounds: includeBounds)
        if budget <= 0 { break }
    }
}

struct FindMatch {
    let ref: String
    let desc: String
    let role: String
    let frame: CGRect?
    let offscreen: Bool
    let matchTier: String
    let actions: [String]
    let settable: Bool
}

struct FindCandidate {
    let element: AXUIElement
    let desc: String
    let role: String
    let frame: CGRect?
    let offscreen: Bool
    let matchTier: String
    let score: Int
    let order: Int
    let actions: [String]
    let settable: Bool
}

func normalizeRoleFilter(_ raw: String) -> String {
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if t.isEmpty { return "" }
    return t.hasPrefix("ax") ? t : "ax" + t
}

func stripDecorativeLabel(_ s: String) -> String {
    let glyphs = CharacterSet(charactersIn: "→←↑↓›»‹«•·…* ")
        .union(.whitespacesAndNewlines)
    return s.trimmingCharacters(in: glyphs).lowercased()
}

func extractPrimaryLabel(_ el: AXUIElement) -> String {
    var label = axString(el, kAXTitleAttribute as String) ?? ""
    if label.isEmpty { label = axString(el, kAXDescriptionAttribute as String) ?? "" }
    if label.isEmpty { label = axString(el, kAXPlaceholderValueAttribute as String) ?? "" }
    if label.isEmpty, let v = axCopy(el, kAXValueAttribute as String) as? String { label = v }
    return oneLine(label)
}

func scoreFindCandidate(label: String, desc: String, queryLower: String,
                        offscreen: Bool, hasAction: Bool, settable: Bool) -> (tier: String, score: Int) {
    var score = offscreen ? 0 : 1000
    var tier = ""
    if !queryLower.isEmpty {
        let lblLower = label.lowercased()
        let strippedLbl = stripDecorativeLabel(label)
        let strippedQuery = stripDecorativeLabel(queryLower)
        if lblLower == queryLower || (!strippedQuery.isEmpty && strippedLbl == strippedQuery) {
            score += 500
            tier = "exact"
        } else if lblLower.hasPrefix(queryLower) || (!strippedQuery.isEmpty && strippedLbl.hasPrefix(strippedQuery)) {
            score += 300
            tier = "prefix"
        } else if lblLower.contains(queryLower) {
            score += 120
            tier = "contains"
        } else {
            score += 40
            tier = "desc"
        }
        score += max(0, 30 - min(30, label.count))
    }
    if hasAction || settable { score += 20 }
    return (tier, score)
}

func walkFind(_ el: AXUIElement, winFrame: CGRect?, depth: Int, maxDepth: Int,
              queryLower: String, roleFilter: String, actionableOnly: Bool, visibleOnly: Bool,
              nodeBudget: inout Int, poolCap: Int, seq: inout Int, candidates: inout [FindCandidate]) {
    if nodeBudget <= 0 || candidates.count >= poolCap { return }
    nodeBudget -= 1

    let role = axString(el, kAXRoleAttribute as String) ?? ""
    let d = describe(el)

    var roleOk = true
    if !roleFilter.isEmpty {
        let rl = role.lowercased()
        roleOk = (rl == roleFilter) || rl.contains(roleFilter.dropFirst(2))
    }

    var queryOk = true
    if !queryLower.isEmpty {
        queryOk = d.text.lowercased().contains(queryLower)
    }

    if roleOk && queryOk {
        let geom = axElementGeometry(el)
        let offscreen = isElementOffscreen(geom, winFrame: winFrame)
        if !visibleOnly || !offscreen {
            let acts = axActions(el).filter { $0 != "AXRaise" }
            let settable = isValueSettable(el)
            if !actionableOnly || !acts.isEmpty || settable {
                let lbl = extractPrimaryLabel(el)
                let ranked = scoreFindCandidate(
                    label: lbl, desc: d.text, queryLower: queryLower,
                    offscreen: offscreen, hasAction: !acts.isEmpty, settable: settable
                )
                seq += 1
                candidates.append(FindCandidate(
                    element: el, desc: d.text, role: role,
                    frame: geom.collapsed ? nil : geom.frame,
                    offscreen: offscreen, matchTier: ranked.tier,
                    score: ranked.score, order: seq,
                    actions: acts, settable: settable
                ))
            }
        }
    }

    if depth >= maxDepth || candidates.count >= poolCap { return }
    for k in axChildren(el) {
        walkFind(k, winFrame: winFrame, depth: depth + 1, maxDepth: maxDepth,
                 queryLower: queryLower, roleFilter: roleFilter, actionableOnly: actionableOnly,
                 visibleOnly: visibleOnly, nodeBudget: &nodeBudget, poolCap: poolCap,
                 seq: &seq, candidates: &candidates)
        if nodeBudget <= 0 || candidates.count >= poolCap { break }
    }
}

// -------------------------------------------- Custom Control Compatibility --

var unlockedAXPids: Set<pid_t> = []

func axParent(_ el: AXUIElement) -> AXUIElement? {
    guard let p = axCopy(el, kAXParentAttribute as String) else { return nil }
    return unsafeBitCast(p, to: AXUIElement.self)
}

/// 静默解锁 Electron / Chromium / Qt / WebView 应用的完整无障碍树（绝不激活或置顶窗口）。
@discardableResult
func ensureAppAccessibilityEnabled(_ pid: pid_t, appEl: AXUIElement, force: Bool = false) -> Bool {
    if !force && unlockedAXPids.contains(pid) { return false }
    let r1 = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    let r2 = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    unlockedAXPids.insert(pid)
    if r1 == .success || r2 == .success {
        usleep(60_000)
        return true
    }
    return false
}

func nearestActionableElement(_ el: AXUIElement, maxHops: Int = 4) -> (element: AXUIElement, actions: [String], settable: Bool, hops: Int) {
    var cur: AXUIElement = el
    for hop in 0...maxHops {
        let role = axString(cur, kAXRoleAttribute as String) ?? ""
        if hop > 0 && (role == (kAXWindowRole as String) || role == (kAXApplicationRole as String)) {
            break
        }
        let acts = axActions(cur).filter { $0 != "AXRaise" }
        let settable = isValueSettable(cur)
        if !acts.isEmpty || settable {
            return (cur, acts, settable, hop)
        }
        guard let parent = axParent(cur) else { break }
        cur = parent
    }
    return (el, axActions(el).filter { $0 != "AXRaise" }, isValueSettable(el), 0)
}

func findSettableDescendant(_ el: AXUIElement, maxDepth: Int = 3) -> AXUIElement? {
    if maxDepth <= 0 { return nil }
    for child in axChildren(el) {
        if isValueSettable(child) {
            let role = axString(child, kAXRoleAttribute as String) ?? ""
            if role == (kAXTextFieldRole as String) || role == (kAXTextAreaRole as String) ||
               role == (kAXComboBoxRole as String) || role == "AXSearchField" {
                return child
            }
        }
        if let deeper = findSettableDescendant(child, maxDepth: maxDepth - 1) {
            return deeper
        }
    }
    for child in axChildren(el) {
        if isValueSettable(child) { return child }
    }
    return nil
}

// ---------------------------------------------------------------- Vision OCR --

struct OCRBox {
    let text: String
    let confidence: Float
    let winRect: CGRect      // Top-left relative to window (points)
    let screenRect: CGRect   // Quartz global coordinates (points)
}

func visionOCRBoxes(imagePath: String, windowFrame: CGRect?) -> [OCRBox] {
    let url = URL(fileURLWithPath: imagePath)
    guard let imgSrc = CGImageSourceCreateWithURL(url as CFURL, nil),
          let cgImg = CGImageSourceCreateImageAtIndex(imgSrc, 0, nil) else {
        return []
    }
    let wf = windowFrame ?? CGRect(x: 0, y: 0, width: CGFloat(cgImg.width), height: CGFloat(cgImg.height))
    var out: [OCRBox] = []
    let req = VNRecognizeTextRequest { req, _ in
        guard let results = req.results as? [VNRecognizedTextObservation] else { return }
        for obs in results {
            guard let top = obs.topCandidates(1).first else { continue }
            let bb = obs.boundingBox // normalized [0..1], bottom-left origin
            let rx = bb.origin.x * wf.size.width
            let ry = (1.0 - bb.origin.y - bb.size.height) * wf.size.height
            let rw = bb.size.width * wf.size.width
            let rh = bb.size.height * wf.size.height
            let wr = CGRect(x: rx, y: ry, width: rw, height: rh)
            let sr = CGRect(x: wf.origin.x + rx, y: wf.origin.y + ry, width: rw, height: rh)
            out.append(OCRBox(text: top.string, confidence: top.confidence, winRect: wr, screenRect: sr))
        }
    }
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    req.usesLanguageCorrection = true
    let handler = VNImageRequestHandler(cgImage: cgImg, options: [:])
    try? handler.perform([req])
    // Sort naturally top-to-bottom, left-to-right
    out.sort {
        if abs($0.winRect.origin.y - $1.winRect.origin.y) > 8 {
            return $0.winRect.origin.y < $1.winRect.origin.y
        }
        return $0.winRect.origin.x < $1.winRect.origin.x
    }
    return out
}

func visionOCR(imagePath: String) -> String {
    let boxes = visionOCRBoxes(imagePath: imagePath, windowFrame: nil)
    return boxes.isEmpty ? "(no text recognized)" : boxes.map { $0.text }.joined(separator: "\n")
}

// ---------------------------------------------------------------- the tools --

let TOOLS: [[String: Any]] = [
    [
        "name": "info",
        "description": "Check Accessibility permission status, binary path, and prompt option. Call this first if AX tree/actions fail.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "prompt": ["type": "boolean", "description": "If true, asks macOS to show the official Accessibility permission prompt for this host/binary."],
            ],
        ],
    ],
    [
        "name": "apps",
        "description": "List running macOS apps with pid, bundleId, hidden state, and frontmost indicator. Never activates or raises anything.",
        "inputSchema": ["type": "object", "properties": [:] as [String: Any]],
    ],
    [
        "name": "windows",
        "description": "List windows of an app by pid: index, windowId, title, position, size. Reading never raises or focuses them.",
        "inputSchema": [
            "type": "object",
            "properties": ["pid": ["type": "number", "description": "Process id from `apps`"]],
            "required": ["pid"],
        ],
    ],
    [
        "name": "tree",
        "description": "Compact text dump of an app window's Accessibility tree with @aN refs. Never raises or steals focus. Optionally filter by `query`/`role` or include `bounds:true`. Refs are consumed by `press`, `set`, `scroll`, and `batch`.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "pid": ["type": "number", "description": "Process id from `apps`"],
                "window": ["type": "number", "description": "Window index from `windows`, default 0"],
                "limit": ["type": "number", "description": "Max elements, default 300"],
                "depth": ["type": "number", "description": "Max nesting depth, default 12"],
                "query": ["type": "string", "description": "Optional case-insensitive substring filter; returns only matching nodes"],
                "role": ["type": "string", "description": "Optional AX role filter (e.g. Button, TextField, AXMenuItem)"],
                "bounds": ["type": "boolean", "description": "If true, appends screen coordinates and size to each node"],
            ],
            "required": ["pid"],
        ],
    ],
    [
        "name": "find",
        "description": "Fast targeted Accessibility search with smart ranking (in-viewport visible > offscreen/collapsed, exact > prefix > substring). Returns matched @aN refs with real bounds, [exact]/[prefix]/[offscreen] tags, and actions. Preserves existing @aN refs by default (`reset_refs:false`).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "pid": ["type": "number", "description": "Process id from `apps`"],
                "window": ["type": "number", "description": "Window index from `windows`, default 0"],
                "query": ["type": "string", "description": "Case-insensitive text/title/value/placeholder match"],
                "role": ["type": "string", "description": "Optional role filter, e.g. Button, TextField, CheckBox, StaticText"],
                "actionable": ["type": "boolean", "description": "If true, only returns interactive/actionable or settable controls"],
                "visible_only": ["type": "boolean", "description": "If true, excludes [offscreen] / collapsed (0x0) inactive-tab or scrolled-out elements"],
                "limit": ["type": "number", "description": "Max ranked matches to return, default 30 (max 200)"],
                "max_nodes": ["type": "number", "description": "Max AX nodes to scan, default 3000 (max 10000)"],
                "depth": ["type": "number", "description": "Max nesting depth, default 24"],
                "reset_refs": ["type": "boolean", "description": "If true, clears previous @aN refs before searching (default false)"],
            ],
            "required": ["pid"],
        ],
    ],
    [
        "name": "batch",
        "description": "Execute multiple silent macOS actions in ONE MCP round-trip (`press`, `set`, `scroll`, `menu`, `wait`, `find`, `find_and_press`, `find_and_set`, `ocr_find`, `assert`, `shot`). Pass optional top-level `pid` and `window` so steps automatically inherit them without repeating `pid` on every step. Supports `$var` binding via `as: \"varName\"` and checks emergency stop before every step.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "pid": ["type": "number", "description": "Optional default process id inherited by all steps that omit `pid`"],
                "window": ["type": "number", "description": "Optional default window index (0-based, default 0) inherited by steps that omit `window`"],
                "steps": [
                    "type": "array",
                    "description": "Ordered array of step objects, each with an `op` field (`press`|`set`|`scroll`|`menu`|`wait`|`find`|`find_and_press`|`find_and_set`|`ocr_find`|`assert`|`shot`).",
                    "items": ["type": "object"],
                ],
                "stop_on_error": ["type": "boolean", "description": "Abort remaining steps on first error (default true)"],
                "step_delay_ms": ["type": "number", "description": "Delay between steps in milliseconds (default 60, max 2000)"],
            ],
            "required": ["steps"],
        ],
    ],
    [
        "name": "ocr_find",
        "description": "Locate visible text on custom-drawn / Electron / Canvas / WebView controls via silent window capture + Apple Vision OCR bounding boxes, then silently hit-test the underlying AX element (`AXUIElementCopyElementAtPosition`) and register an actionable @aN ref without raising windows or touching the physical mouse.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "pid": ["type": "number", "description": "Process id from `apps`"],
                "window": ["type": "number", "description": "Window index (0-based), default 0"],
                "query": ["type": "string", "description": "Case-insensitive text to locate (omit to list all OCR text boxes with screen coordinates)"],
                "resolve_ax": ["type": "boolean", "description": "If true (default), silently resolves underlying AX element at match center into an @aN ref"],
                "highlight": ["type": "boolean", "description": "If true (default), highlights the first match with quiet-cursor"],
                "limit": ["type": "number", "description": "Max matches to return, default 15"],
            ],
            "required": ["pid"],
        ],
    ],
    [
        "name": "press",
        "description": "Invoke an Accessibility action on an @aN ref (always defaults to AXPress — never silently dispatches AXShowMenu) in-place on background windows without raising them or moving the mouse. Pass optional `expect` substring to guard against stale refs.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "ref": ["type": "string", "description": "Ref such as a12 or @a12"],
                "action": ["type": "string", "description": "AXPress (default), AXConfirm, AXShowMenu, AXIncrement, AXDecrement, AXCancel, AXPick"],
                "auto_fallback": ["type": "boolean", "description": "If true (default) and AXPress fails, try click-like semantic actions (AXConfirm/AXPick/AXOpen) or clickable child/ancestor (never AXShowMenu)"],
                "expect": ["type": "string", "description": "Optional case-insensitive substring expected in target element description; refuses click if mismatched (stale-ref guard)"],
            ],
            "required": ["ref"],
        ],
    ],
    [
        "name": "set",
        "description": "Write text directly into a field's AXValue without generating keyboard events or changing focus. Uses backoff async readback polling (up to ~480ms) to handle React/WebView controlled inputs reliably. Pass optional `expect` substring to guard against stale refs.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "ref": ["type": "string", "description": "Ref of a text field/control from `tree` or `find`"],
                "text": ["type": "string", "description": "Text to write (empty string clears it)"],
                "auto_fallback": ["type": "boolean", "description": "Try editable descendant or AXSelectedText fallback for custom containers (default true)"],
                "expect": ["type": "string", "description": "Optional case-insensitive substring expected in target element description; refuses write if mismatched"],
                "strict_verify": ["type": "boolean", "description": "If true, returns ERROR instead of readback_unverified warning when async WebView readback lags past 480ms (default false)"],
            ],
            "required": ["ref", "text"],
        ],
    ],
    [
        "name": "menu",
        "description": "List or silently trigger menu bar items of an app in the background without activating the app or sending keyboard shortcuts. Pass `click_path` like 'File > Save' or '文件 > 新建' to invoke a menu item, or omit `click_path` to list available menu paths.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "pid": ["type": "number", "description": "Process id from `apps`"],
                "click_path": ["type": "string", "description": "Optional '>' separated menu path to invoke, e.g. 'File > Export…'"],
            ],
            "required": ["pid"],
        ],
    ],
    [
        "name": "scroll",
        "description": "Silently adjust a scroll area/scrollbar (@aN ref) via AXValue (vertical or horizontal), or pass `direction:\"visible\"` to invoke `AXScrollToVisible` on any element in virtualized/custom lists without sending mouse wheel events.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "ref": ["type": "string", "description": "Ref of AXScrollArea, AXScrollBar, or any element (when direction='visible')"],
                "to": ["type": "number", "description": "Target normalized scroll position between 0.0 and 1.0"],
                "direction": ["type": "string", "description": "down | up | top | bottom | visible (AXScrollToVisible on target ref)"],
                "axis": ["type": "string", "description": "vertical (default) | horizontal"],
            ],
            "required": ["ref"],
        ],
    ],
    [
        "name": "shot",
        "description": "Silently capture a single background or virtual-display window by window ID (`screencapture -x -o -l <wid>`) without raising it. Optionally runs local macOS Vision OCR (`ocr:true`) or returns bounding boxes (`ocr_boxes:true`).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "pid": ["type": "number", "description": "Process id from `apps`"],
                "window": ["type": "number", "description": "Window index (0-based), default 0"],
                "path": ["type": "string", "description": "Optional PNG output path, default /tmp/quiet-mac-<pid>-<win>.png"],
                "ocr": ["type": "boolean", "description": "If true, runs macOS Vision OCR on the captured window and returns extracted text directly."],
                "ocr_boxes": ["type": "boolean", "description": "If true, returns OCR text lines annotated with Quartz screen coordinates (@x,y wxh)."],
            ],
            "required": ["pid"],
        ],
    ],
    [
        "name": "cursor",
        "description": "Control the zero-intrusion dedicated AI visual cursor & status capsule overlay (`quiet-cursor`): check status, turn on/off, hide immediately, configure color/trail/box/label/status_capsule/esc_abort/idle_timeout, or stop the overlay daemon.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "action": ["type": "string", "description": "status (default) | on | off | hide | config | stop"],
                "color": ["type": "string", "description": "Hex accent color such as #339CFF, #22C55E, #A855F7"],
                "show_label": ["type": "boolean", "description": "Show short floating action badge beside the AI cursor"],
                "show_trail": ["type": "boolean", "description": "Show fading trajectory ribbon behind AI cursor motion"],
                "show_box": ["type": "boolean", "description": "Show target element highlight box"],
                "show_status": ["type": "boolean", "description": "Show compact top-center status capsule with emergency-stop button"],
                "esc_abort": ["type": "boolean", "description": "Enable global passive double-ESC emergency stop while AI is active"],
                "layer_mode": ["type": "string", "description": "window (default: sandwich directly above target window & hide when occluded behind your foreground window) | visible_only | always_top"],
                "idle_timeout": ["type": "number", "description": "Seconds before idle cursor auto-fades out (0.3-30.0)"],
            ],
        ],
    ],
    [
        "name": "control",
        "description": "Manage safety controls: check status, trigger/clear cross-process emergency stop (`abort` / `resume`), or manage sensitive-app guard (`allow_app` / `block_app` / `guard_on` / `guard_off`).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "action": ["type": "string", "description": "status (default) | abort | resume | allow_app | block_app | guard_on | guard_off"],
                "reason": ["type": "string", "description": "Optional reason when action=abort"],
                "target": ["type": "string", "description": "Bundle ID or app name when action=allow_app or block_app"],
            ],
        ],
    ],
    [
        "name": "pip",
        "description": "Control the Codex-style zero-intrusion multi-window Picture-in-Picture (PiP) live preview (`quiet-cursor`) to watch all windows currently controlled by the Agent (including occluded and virtual-display windows) in Focus or multi-window Grid layout.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "action": ["type": "string", "description": "status (default) | show | hide | toggle | grid | focus | pin | unpin | select | remove | clear | bring_to_main | send_to_virtual | config"],
                "mode": ["type": "string", "description": "auto (default: show on activity unless user dismissed) | always | manual | off"],
                "layout": ["type": "string", "description": "auto (default) | focus (single preview + multi-window dock) | grid (2-column live multi-window gallery)"],
                "size": ["type": "string", "description": "compact | medium (default) | large"],
                "corner": ["type": "string", "description": "bottom_right (default) | bottom_left | top_right | top_left"],
                "wid": ["type": "number", "description": "Window ID for action=select or action=remove"],
                "fps": ["type": "number", "description": "Live capture refresh rate when active (0.5-4.0, default 2.0)"],
                "idle_timeout": ["type": "number", "description": "Seconds of inactivity before auto-hiding in mode=auto (5-600, default 35)"],
                "pinned": ["type": "boolean", "description": "Keep PiP open without idle auto-hide"],
                "auto_follow": ["type": "boolean", "description": "Automatically switch Focus preview to the most recently operated window"],
            ],
        ],
    ],
]

func textResult(_ s: String, isError: Bool = false) -> [String: Any] {
    var r: [String: Any] = ["content": [["type": "text", "text": s]]]
    if isError { r["isError"] = true }
    return r
}

// ------------------------------------------------------------ tool bodies --

func appName(_ pid: pid_t) -> String {
    guard let app = NSRunningApplication(processIdentifier: pid) else { return "?" }
    return app.localizedName ?? "?"
}

func toolInfo(prompt: Bool) -> String {
    let trusted: Bool
    if prompt {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        trusted = AXIsProcessTrustedWithOptions(opts)
    } else {
        trusted = AXIsProcessTrusted()
    }
    let binPath = CommandLine.arguments.first ?? ProcessInfo.processInfo.processName
    var lines: [String] = []
    lines.append("accessibility: \(trusted ? "granted" : "NOT granted")")
    lines.append("binary: \(binPath)")
    lines.append("process: \(ProcessInfo.processInfo.processName) pid=\(getpid())")
    if !trusted {
        lines.append("")
        lines.append("To enable silent AX control, grant Accessibility in:")
        lines.append("System Settings > Privacy & Security > Accessibility")
        lines.append("(Grant to Antigravity.app and/or \(binPath))")
    }
    return lines.joined(separator: "\n")
}

func toolApps() -> String {
    let apps = NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular }
        .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    return apps.map { app in
        var tags: [String] = []
        if app.isActive { tags.append("frontmost") }
        if app.isHidden { tags.append("hidden") }
        let tagStr = tags.isEmpty ? "" : " [\(tags.joined(separator: ", "))]"
        return "\(app.processIdentifier)\t\(app.localizedName ?? "?")\t(\(app.bundleIdentifier ?? "-"))\(tagStr)"
    }.joined(separator: "\n")
}

func cgWindowsForPid(_ pid: pid_t) -> [[String: Any]] {
    // 使用 .optionAll 而非 .optionOnScreenOnly，确保虚拟屏或被遮挡窗口也能拿到 windowID
    let opts: CGWindowListOption = [.optionAll, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return [] }
    return list.filter { w in
        guard let owner = w[kCGWindowOwnerPID as String] as? Int, owner == Int(pid) else { return false }
        let layer = w[kCGWindowLayer as String] as? Int ?? -1
        let b = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
        let ww = Int(b["Width"] ?? 0), hh = Int(b["Height"] ?? 0)
        return layer == 0 && ww > 80 && hh > 50
    }
}

func cgWindowBounds(_ w: [String: Any]) -> CGRect {
    let b = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
    return CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
}

func matchCGWindow(_ cgWins: [[String: Any]], axFrame: CGRect?, axTitle: String, fallbackIdx: Int) -> (wid: CGWindowID, frame: CGRect?) {
    guard !cgWins.isEmpty else { return (0, axFrame) }

    if let target = axFrame {
        var bestWid = CGWindowID(0)
        var bestFrame: CGRect?
        var bestScore = Double.greatestFiniteMagnitude
        var bestDist = Double.greatestFiniteMagnitude
        for w in cgWins {
            guard let n = w[kCGWindowNumber as String] as? Int, n > 0 else { continue }
            let b = cgWindowBounds(w)
            let dist = abs(Double(b.origin.x - target.origin.x))
                + abs(Double(b.origin.y - target.origin.y))
                + abs(Double(b.size.width - target.size.width))
                + abs(Double(b.size.height - target.size.height))
            let onscreen = (w[kCGWindowIsOnscreen as String] as? Bool) ?? ((w[kCGWindowIsOnscreen as String] as? Int ?? 0) != 0)
            let title = (w[kCGWindowName as String] as? String) ?? ""
            var score = dist
            if onscreen { score -= 20.0 }
            if !axTitle.isEmpty && title == axTitle { score -= 15.0 }
            if score < bestScore {
                bestScore = score
                bestDist = dist
                bestWid = CGWindowID(n)
                bestFrame = b
            }
        }
        if bestWid != 0 && bestDist <= 40.0 {
            return (bestWid, bestFrame ?? target)
        }
    }

    if !axTitle.isEmpty {
        let titled = cgWins.filter { (($0[kCGWindowName as String] as? String) ?? "") == axTitle }
        if let hit = titled.first(where: { (($0[kCGWindowIsOnscreen as String] as? Bool) ?? (($0[kCGWindowIsOnscreen as String] as? Int ?? 0) != 0)) }) ?? titled.first,
           let n = hit[kCGWindowNumber as String] as? Int, n > 0 {
            return (CGWindowID(n), axFrame ?? cgWindowBounds(hit))
        }
    }

    let onscreenWins = cgWins.filter { (($0[kCGWindowIsOnscreen as String] as? Bool) ?? (($0[kCGWindowIsOnscreen as String] as? Int ?? 0) != 0)) }
    let pool = onscreenWins.isEmpty ? cgWins : onscreenWins
    let idx = max(0, min(fallbackIdx, pool.count - 1))
    let chosen = pool[idx]
    let wid = CGWindowID(chosen[kCGWindowNumber as String] as? Int ?? 0)
    return (wid, axFrame ?? cgWindowBounds(chosen))
}

func toolWindows(_ pid: pid_t) -> String {
    let appEl = axApp(pid)
    let wins = axWindows(appEl)
    let cgWins = cgWindowsForPid(pid)
    if !wins.isEmpty {
        var lines: [String] = []
        for (i, w) in wins.enumerated() {
            let title = axString(w, kAXTitleAttribute as String) ?? ""
            let frame = axFrame(w)
            let posStr = frame.map { " @\(Int($0.origin.x)),\(Int($0.origin.y))" } ?? ""
            let sizeStr = frame.map { " \(Int($0.size.width))x\(Int($0.size.height))" } ?? ""
            var wid = CGWindowID(0)
            var numOut: CFTypeRef?
            if AXUIElementCopyAttributeValue(w, "AXWindowNumber" as CFString, &numOut) == .success,
               let n = numOut as? NSNumber {
                wid = CGWindowID(n.uint32Value)
            }
            if wid == 0 {
                wid = matchCGWindow(cgWins, axFrame: frame, axTitle: title, fallbackIdx: i).wid
            }
            let widStr = wid != 0 ? " wid=\(wid)" : ""
            lines.append("\(i)\t\(oneLine(title))\(sizeStr)\(posStr)\(widStr)")
        }
        return lines.joined(separator: "\n")
    }
    // Fallback to CGWindowList when AX is not yet granted or app has non-AX windows
    if cgWins.isEmpty {
        let note = AXIsProcessTrusted() ? "" : " (Note: Accessibility permission is NOT granted yet)"
        return "no windows for pid \(pid) (\(appName(pid)))\(note)"
    }
    return cgWins.enumerated().map { (i, w) in
        let wid = w[kCGWindowNumber as String] as? Int ?? 0
        let title = w[kCGWindowName as String] as? String ?? ""
        let b = cgWindowBounds(w)
        return "\(i)\t\(oneLine(title)) \(Int(b.size.width))x\(Int(b.size.height)) @\(Int(b.origin.x)),\(Int(b.origin.y)) wid=\(wid) (via CGWindowList)"
    }.joined(separator: "\n")
}

func toolTree(_ pid: pid_t, window: Int, limit: Int, depth: Int,
              query: String = "", role: String = "", bounds: Bool = false) -> String {
    if let err = SafetyControl.shared.sensitiveBlockError(pid: pid) { return err }
    if !AXIsProcessTrusted() {
        return "ERROR: Accessibility permission NOT granted. Call `info` with prompt:true and grant permission in System Settings > Privacy & Security > Accessibility."
    }
    let qTrim = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let rTrim = role.trimmingCharacters(in: .whitespacesAndNewlines)
    if !qTrim.isEmpty || !rTrim.isEmpty {
        return toolFind(pid, window: window, query: qTrim, role: rTrim, actionable: false,
                        limit: max(1, min(limit, 200)), maxNodes: max(500, min(limit * 8, 5000)),
                        depth: max(2, min(depth, 40)), reset: true)
    }

    resetRefs()
    let appEl = axApp(pid)
    var wins = axWindows(appEl)
    if wins.isEmpty {
        if ensureAppAccessibilityEnabled(pid, appEl: appEl) {
            wins = axWindows(appEl)
        }
    }
    if wins.isEmpty { return "ERROR: no AX windows for pid \(pid) (\(appName(pid)))" }
    let idx = max(0, min(window, wins.count - 1))
    let win = wins[idx]
    let winInfo = resolveWindowIdAndFrame(pid, windowIdx: idx)
    let targetWid = winInfo.wid
    let winTitle = oneLine(axString(win, kAXTitleAttribute as String) ?? "")
    CursorBridge.shared.touchWindow(pid: pid, wid: targetWid, title: winTitle, winRect: winInfo.frame ?? axFrame(win), label: "读取控件树")

    var out: [String] = []
    out.append("app: \(appName(pid)) (\(pid)) window \(idx): \(winTitle)")
    var budget = max(20, min(limit, 3000))
    walk(win, pid: pid, wid: targetWid, depth: 0, maxDepth: max(2, min(depth, 40)), budget: &budget, out: &out, includeBounds: bounds)

    // Auto-unlock AXManualAccessibility for Electron/Chromium/Qt/WebView apps exposing shallow root trees
    if out.count <= 5 && ensureAppAccessibilityEnabled(pid, appEl: appEl) {
        resetRefs()
        out = ["app: \(appName(pid)) (\(pid)) window \(idx): \(oneLine(axString(win, kAXTitleAttribute as String) ?? "")) [AX unlocked]"]
        budget = max(20, min(limit, 3000))
        walk(win, pid: pid, wid: targetWid, depth: 0, maxDepth: max(2, min(depth, 40)), budget: &budget, out: &out, includeBounds: bounds)
    }

    if budget <= 0 { out.append("… (truncated at \(limit) elements; increase `limit` or `depth` or use `find`)") }
    return out.joined(separator: "\n")
}

func findMatchesInWindow(_ pid: pid_t, window: Int, query: String, role: String,
                         actionable: Bool, limit: Int, maxNodes: Int, depth: Int,
                         reset: Bool, visibleOnly: Bool = false) -> (header: String?, matches: [FindMatch], scanned: Int, error: String?) {
    if let err = SafetyControl.shared.sensitiveBlockError(pid: pid) { return (nil, [], 0, err) }
    if !AXIsProcessTrusted() {
        return (nil, [], 0, "ERROR: Accessibility permission NOT granted.")
    }
    if reset { resetRefs() }
    let appEl = axApp(pid)
    var wins = axWindows(appEl)
    if wins.isEmpty && ensureAppAccessibilityEnabled(pid, appEl: appEl) {
        wins = axWindows(appEl)
    }
    if wins.isEmpty { return (nil, [], 0, "ERROR: no AX windows for pid \(pid) (\(appName(pid)))") }
    let idx = max(0, min(window, wins.count - 1))
    let win = wins[idx]
    let winInfo = resolveWindowIdAndFrame(pid, windowIdx: idx)
    let targetWid = winInfo.wid
    let winFrame = winInfo.frame ?? axFrame(win)
    let winTitle = oneLine(axString(win, kAXTitleAttribute as String) ?? "")
    let findLabel = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? (role.isEmpty ? "检索控件" : "检索 \(role)")
        : "查找 · \(clamp(oneLine(query), 20))"
    CursorBridge.shared.touchWindow(pid: pid, wid: targetWid, title: winTitle, winRect: winFrame, label: findLabel)

    let capMatches = max(1, min(limit, 200))
    let poolCap = max(capMatches * 6, 150)
    let startBudget = max(50, min(maxNodes, 10000))
    let qLower = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let rFilter = normalizeRoleFilter(role)
    let maxD = max(2, min(depth, 40))

    var nodeBudget = startBudget
    var seq = 0
    var candidates: [FindCandidate] = []
    walkFind(
        win, winFrame: winFrame, depth: 0, maxDepth: maxD,
        queryLower: qLower, roleFilter: rFilter, actionableOnly: actionable,
        visibleOnly: visibleOnly, nodeBudget: &nodeBudget, poolCap: poolCap,
        seq: &seq, candidates: &candidates
    )
    var scanned = startBudget - nodeBudget
    if candidates.isEmpty && scanned <= 8 && ensureAppAccessibilityEnabled(pid, appEl: appEl) {
        nodeBudget = startBudget
        seq = 0
        candidates.removeAll()
        walkFind(
            win, winFrame: winFrame, depth: 0, maxDepth: maxD,
            queryLower: qLower, roleFilter: rFilter, actionableOnly: actionable,
            visibleOnly: visibleOnly, nodeBudget: &nodeBudget, poolCap: poolCap,
            seq: &seq, candidates: &candidates
        )
        scanned = startBudget - nodeBudget
    }

    // Sort by composite score descending (visible > offscreen, exact > prefix > contains), preserving DFS order on ties
    candidates.sort { a, b in
        if a.score != b.score { return a.score > b.score }
        return a.order < b.order
    }
    let top = candidates.prefix(capMatches)
    var matches: [FindMatch] = []
    matches.reserveCapacity(top.count)
    for c in top {
        let ref = registerRef(c.element, desc: c.desc, pid: pid, wid: targetWid)
        matches.append(FindMatch(
            ref: ref, desc: c.desc, role: c.role, frame: c.frame,
            offscreen: c.offscreen, matchTier: c.matchTier,
            actions: c.actions, settable: c.settable
        ))
    }

    let totalCand = candidates.count
    let visCount = matches.filter { !$0.offscreen }.count
    let header = "app: \(appName(pid)) (\(pid)) window \(idx): \(oneLine(axString(win, kAXTitleAttribute as String) ?? "")) [matches=\(matches.count)/\(totalCand), visible=\(visCount), scanned=\(scanned)]"
    return (header, matches, scanned, nil)
}

func toolFind(_ pid: pid_t, window: Int, query: String, role: String,
              actionable: Bool, limit: Int, maxNodes: Int, depth: Int, reset: Bool, visibleOnly: Bool = false) -> String {
    let res = findMatchesInWindow(pid, window: window, query: query, role: role,
                                  actionable: actionable, limit: limit, maxNodes: maxNodes,
                                  depth: depth, reset: reset, visibleOnly: visibleOnly)
    if let err = res.error { return err }
    var out: [String] = [res.header ?? ""]
    if res.matches.isEmpty {
        out.append("(no matching elements; try broader `query`, omit `role`, set `visible_only:false`, or use `shot(ocr:true)`)")
    } else {
        for m in res.matches {
            var caps: [String] = []
            if !m.actions.isEmpty { caps.append("actions=" + m.actions.prefix(4).joined(separator: ",")) }
            if m.settable { caps.append("settable") }
            let capStr = caps.isEmpty ? "" : " {\(caps.joined(separator: "; "))}"
            var tags: [String] = []
            if m.matchTier == "exact" || m.matchTier == "prefix" { tags.append(m.matchTier) }
            if m.offscreen { tags.append("offscreen") }
            let tagStr = tags.isEmpty ? "" : " [\(tags.joined(separator: ","))]"
            let boundsStr = m.offscreen ? "" : formatFrameBrief(m.frame)
            out.append("@\(m.ref) \(m.desc)\(boundsStr)\(tagStr)\(capStr)")
        }
    }
    return out.joined(separator: "\n")
}

func interruptibleSleep(ms: Int) -> String? {
    let clamped = max(0, min(ms, 10_000))
    var remaining = clamped
    while remaining > 0 {
        if let err = SafetyControl.shared.abortErrorIfActive() { return err }
        let chunk = min(50, remaining)
        usleep(useconds_t(chunk * 1000))
        remaining -= chunk
    }
    return nil
}

func toolBatch(_ steps: [[String: Any]], stopOnError: Bool, stepDelayMs: Int, defaultPid: pid_t = 0, defaultWindow: Int = 0) -> String {
    guard !steps.isEmpty else { return "ERROR: steps array is empty" }
    guard steps.count <= 50 else { return "ERROR: max 50 steps per batch call (got \(steps.count))" }

    let t0 = CFAbsoluteTimeGetCurrent()
    var vars: [String: String] = [:]
    var lines: [String] = []
    var okCount = 0
    var failCount = 0
    let delay = max(0, min(stepDelayMs, 2000))

    func resolveVarRef(_ raw: String) -> String {
        if raw.hasPrefix("$") {
            let key = String(raw.dropFirst())
            if let bound = vars[key] { return bound }
        }
        return raw
    }

    func stepPid(_ step: [String: Any]) -> pid_t {
        if let p = (step["pid"] as? NSNumber)?.intValue, p > 0 { return pid_t(p) }
        return defaultPid
    }

    func stepWin(_ step: [String: Any]) -> Int {
        if let w = (step["window"] as? NSNumber)?.intValue { return w }
        return defaultWindow
    }

    for (i, step) in steps.enumerated() {
        if let err = SafetyControl.shared.abortErrorIfActive() {
            lines.append("[\(i + 1)/\(steps.count)] ABORTED: \(err)")
            failCount += 1
            break
        }
        let op = ((step["op"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let stepHint = "步骤 \(i + 1)/\(steps.count) · \(op)"
        var statusCmd: [String: Any] = ["cmd": "status_bar", "text": "AI 批处理 · \(stepHint)", "state": "active", "hold": 3.5]
        let curPid = stepPid(step)
        if curPid > 0 {
            statusCmd["pid"] = Int(curPid)
            statusCmd["app"] = appName(curPid)
        }
        _ = CursorBridge.shared.command(statusCmd, autoStart: false)

        let res: String
        switch op {
        case "press":
            let ref = resolveVarRef((step["ref"] as? String) ?? "")
            let act = (step["action"] as? String) ?? ""
            let fb = (step["auto_fallback"] as? Bool) ?? true
            let exp = (step["expect"] as? String) ?? ""
            res = toolPress(ref, action: act, autoFallback: fb, expect: exp)
        case "set":
            let ref = resolveVarRef((step["ref"] as? String) ?? "")
            let txt = (step["text"] as? String) ?? ""
            let fb = (step["auto_fallback"] as? Bool) ?? true
            let exp = (step["expect"] as? String) ?? ""
            let strict = (step["strict_verify"] as? Bool) ?? false
            res = toolSet(ref, text: txt, autoFallback: fb, expect: exp, strictVerify: strict)
        case "scroll":
            let ref = resolveVarRef((step["ref"] as? String) ?? "")
            let to = (step["to"] as? NSNumber)?.doubleValue
            let dir = (step["direction"] as? String) ?? ""
            let axis = (step["axis"] as? String) ?? "vertical"
            res = toolScroll(ref, to: to, direction: dir, axis: axis)
        case "menu":
            let pid = stepPid(step)
            let path = (step["click_path"] as? String) ?? ""
            res = pid > 0 ? toolMenu(pid, clickPath: path) : "ERROR: pid is required for menu (pass step.pid or top-level batch.pid)"
        case "wait":
            let ms = (step["ms"] as? NSNumber)?.intValue ?? 250
            if let abortErr = interruptibleSleep(ms: ms) {
                res = abortErr
            } else {
                res = "ok: waited \(max(0, min(ms, 10_000)))ms"
            }
        case "find":
            let pid = stepPid(step)
            guard pid > 0 else { res = "ERROR: pid is required for find (pass step.pid or top-level batch.pid)"; break }
            let win = stepWin(step)
            let q = (step["query"] as? String) ?? ""
            let role = (step["role"] as? String) ?? ""
            let actionable = (step["actionable"] as? Bool) ?? false
            let visOnly = (step["visible_only"] as? Bool) ?? false
            let maxNodes = (step["max_nodes"] as? NSNumber)?.intValue ?? 3000
            let depth = (step["depth"] as? NSNumber)?.intValue ?? 24
            let reset = (step["reset_refs"] as? Bool) ?? false
            let f = findMatchesInWindow(pid, window: win, query: q, role: role, actionable: actionable,
                                        limit: 5, maxNodes: maxNodes, depth: depth, reset: reset, visibleOnly: visOnly)
            if let err = f.error {
                res = err
            } else if let first = f.matches.first {
                let boundRef = "@\(first.ref)"
                if let asName = (step["as"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !asName.isEmpty {
                    vars[asName] = boundRef
                    res = "ok: found \(boundRef) -> $\(asName) (\(first.desc))"
                } else {
                    res = "ok: found \(boundRef) (\(first.desc))"
                }
            } else {
                res = "ERROR: find matched 0 elements (query='\(q)', role='\(role)')"
            }
        case "find_and_press":
            let pid = stepPid(step)
            guard pid > 0 else { res = "ERROR: pid is required for find_and_press (pass step.pid or top-level batch.pid)"; break }
            let win = stepWin(step)
            let q = (step["query"] as? String) ?? ""
            let role = (step["role"] as? String) ?? ""
            let act = (step["action"] as? String) ?? ""
            let visOnly = (step["visible_only"] as? Bool) ?? false
            let f = findMatchesInWindow(pid, window: win, query: q, role: role, actionable: true,
                                        limit: 3, maxNodes: 3000, depth: 24, reset: false, visibleOnly: visOnly)
            if let err = f.error {
                res = err
            } else if let first = f.matches.first {
                res = toolPress("@\(first.ref)", action: act)
            } else {
                res = "ERROR: find_and_press matched 0 actionable elements (query='\(q)', role='\(role)')"
            }
        case "find_and_set":
            let pid = stepPid(step)
            guard pid > 0 else { res = "ERROR: pid is required for find_and_set (pass step.pid or top-level batch.pid)"; break }
            let win = stepWin(step)
            let q = (step["query"] as? String) ?? ""
            let role = (step["role"] as? String) ?? ""
            let txt = (step["text"] as? String) ?? ""
            let visOnly = (step["visible_only"] as? Bool) ?? false
            let f = findMatchesInWindow(pid, window: win, query: q, role: role, actionable: true,
                                        limit: 5, maxNodes: 3000, depth: 24, reset: false, visibleOnly: visOnly)
            if let err = f.error {
                res = err
            } else if let target = f.matches.first(where: { $0.settable }) ?? f.matches.first {
                res = toolSet("@\(target.ref)", text: txt)
            } else {
                res = "ERROR: find_and_set matched 0 elements (query='\(q)', role='\(role)')"
            }
        case "assert":
            let ref = resolveVarRef((step["ref"] as? String) ?? "")
            let expected = (step["contains"] as? String) ?? ""
            guard let el = resolve(ref) else {
                res = "ERROR: assert unknown ref \(ref)"
                break
            }
            let d = describe(el).text
            let val = axString(el, kAXValueAttribute as String) ?? ""
            if expected.isEmpty || d.localizedCaseInsensitiveContains(expected) || val.localizedCaseInsensitiveContains(expected) {
                res = "ok: assert passed on \(ref) (\(clamp(d, 60)))"
            } else {
                res = "ERROR: assert failed on \(ref); expected '\(expected)', got '\(clamp(d, 80))'"
            }
        case "ocr_find":
            let pid = stepPid(step)
            guard pid > 0 else { res = "ERROR: pid is required for ocr_find (pass step.pid or top-level batch.pid)"; break }
            let win = stepWin(step)
            let q = (step["query"] as? String) ?? ""
            let resolveAX = (step["resolve_ax"] as? Bool) ?? true
            let highlight = (step["highlight"] as? Bool) ?? true
            let ocrRes = ocrFindMatches(pid, windowIdx: win, query: q, resolveAX: resolveAX, highlight: highlight, limit: 5)
            if let err = ocrRes.error {
                res = err
            } else if let firstRef = ocrRes.firstRef {
                if let asName = (step["as"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !asName.isEmpty {
                    vars[asName] = firstRef
                    res = "ok: ocr_find matched \(firstRef) -> $\(asName) (\(ocrRes.summaryLine))"
                } else {
                    res = "ok: ocr_find matched \(firstRef) (\(ocrRes.summaryLine))"
                }
            } else if !ocrRes.lines.isEmpty {
                res = "ok: ocr_find located text (no actionable AX ref): \(ocrRes.summaryLine)"
            } else {
                res = "ERROR: ocr_find matched 0 items for query='\(q)' (total_ocr_boxes=\(ocrRes.totalBoxes))"
            }
        case "shot":
            let pid = stepPid(step)
            guard pid > 0 else { res = "ERROR: pid is required for shot (pass step.pid or top-level batch.pid)"; break }
            let win = stepWin(step)
            let path = step["path"] as? String
            let ocr = (step["ocr"] as? Bool) ?? false
            let ocrBoxes = (step["ocr_boxes"] as? Bool) ?? false
            res = toolShot(pid, windowIdx: win, path: path, ocr: ocr, ocrBoxes: ocrBoxes)
        default:
            res = "ERROR: unknown batch op '\(op)'"
        }

        let failed = res.hasPrefix("ERROR")
        if failed { failCount += 1 } else { okCount += 1 }
        lines.append("[\(i + 1)/\(steps.count)] \(op): \(oneLine(res))")

        if failed && stopOnError { break }
        if i + 1 < steps.count && delay > 0 && op != "wait" {
            if let abortErr = interruptibleSleep(ms: delay) {
                lines.append("[\(i + 1)/\(steps.count)] ABORTED: \(abortErr)")
                failCount += 1
                break
            }
        }
    }

    let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    let summary = "batch complete: ok=\(okCount) failed=\(failCount) total=\(steps.count) elapsed=\(elapsedMs)ms"
    if failCount > 0 && stopOnError {
        return "ERROR: \(summary)\n" + lines.joined(separator: "\n")
    }
    return summary + "\n" + lines.joined(separator: "\n")
}

func resolve(_ ref: String) -> AXUIElement? {
    let r = ref.hasPrefix("@") ? String(ref.dropFirst()) : ref
    return refEls[r]
}

func toolPress(_ ref: String, action: String, autoFallback: Bool = true, expect: String = "") -> String {
    if let err = SafetyControl.shared.abortErrorIfActive() { return err }
    if let err = SafetyControl.shared.sensitiveBlockError(ref: ref) { return err }
    guard let el = resolve(ref) else { return "ERROR: unknown ref \(ref) - call `tree` or `find` first" }
    // Safety guard: never allow kAXRaiseAction
    let reqAction = action.trimmingCharacters(in: .whitespacesAndNewlines)
    if reqAction == "AXRaise" {
        return "ERROR: AXRaise is blocked by silent-mode policy (never raise windows)"
    }
    let cleanRef = ref.replacingOccurrences(of: "@", with: "")
    let liveDesc = describe(el).text
    let shortDesc = liveDesc.isEmpty ? (refDescs[cleanRef] ?? cleanRef) : liveDesc

    // Optional stale-ref guard: refuse click if live element description does not match `expect`
    let expTrim = expect.trimmingCharacters(in: .whitespacesAndNewlines)
    if !expTrim.isEmpty {
        let cachedDesc = refDescs[cleanRef] ?? ""
        if !liveDesc.localizedCaseInsensitiveContains(expTrim) && !cachedDesc.localizedCaseInsensitiveContains(expTrim) {
            return "ERROR: expect mismatch on \(ref) (expected '\(expTrim)', actual '\(shortDesc)')"
        }
    }

    let available = axActions(el).filter { $0 != "AXRaise" }
    // Always default to AXPress — NEVER silently substitute AXShowMenu / available.first when action is omitted!
    let primaryAct = reqAction.isEmpty ? (kAXPressAction as String) : reqAction
    let frame = axFrame(el)
    let ownerPid = refPids[cleanRef] ?? 0
    let ownerWid = refWids[cleanRef] ?? 0
    let ownerApp = ownerPid > 0 ? appName(ownerPid) : ""
    CursorBridge.shared.emit(kind: "press", rect: frame, label: "\(primaryAct) · \(shortDesc)", app: ownerApp, pid: ownerPid, wid: ownerWid)

    let e = AXUIElementPerformAction(el, primaryAct as CFString)
    if e == .success {
        return "ok: \(primaryAct) on \(ref) -> \(shortDesc)"
    }
    guard autoFallback && reqAction.isEmpty else {
        return "ERROR: \(primaryAct) failed (\(e.rawValue)); available actions: \(available.joined(separator: ", "))"
    }

    // Fallback 1: Click-like semantic actions ONLY (never AXShowMenu or AXIncrement)
    for alt in ["AXConfirm", "AXPick", "AXOpen"] {
        if alt != primaryAct && available.contains(alt) {
            if AXUIElementPerformAction(el, alt as CFString) == .success {
                return "ok: \(alt) (fallback action) on \(ref) -> \(shortDesc)"
            }
        }
    }

    // Fallback 2: Clickable direct child (common when wrapper group holds an AXButton/AXLink)
    for child in axChildren(el) {
        let cActs = axActions(child).filter { $0 != "AXRaise" }
        for cand in ["AXPress", "AXConfirm", "AXPick"] where cActs.contains(cand) {
            if AXUIElementPerformAction(child, cand as CFString) == .success {
                return "ok: \(cand) via child \(describe(child).text) of \(ref)"
            }
        }
    }

    // Fallback 3: Clickable ancestor up to 3 hops (common when StaticText/Image is inside custom button)
    var cur = el
    for hop in 1...3 {
        guard let parent = axParent(cur) else { break }
        let pRole = axString(parent, kAXRoleAttribute as String) ?? ""
        if pRole == (kAXWindowRole as String) || pRole == (kAXApplicationRole as String) { break }
        let pActs = axActions(parent).filter { $0 != "AXRaise" }
        for cand in ["AXPress", "AXConfirm", "AXPick"] where pActs.contains(cand) {
            if AXUIElementPerformAction(parent, cand as CFString) == .success {
                return "ok: \(cand) via parent[\(hop)] \(describe(parent).text) of \(ref)"
            }
        }
        cur = parent
    }

    return "ERROR: \(primaryAct) failed (\(e.rawValue)) and silent fallbacks found no clickable delegate; available actions: \(available.joined(separator: ", "))"
}

func axReadValueText(_ el: AXUIElement) -> String {
    if let s = axCopy(el, kAXValueAttribute as String) as? String { return s }
    if let n = axCopy(el, kAXValueAttribute as String) as? NSNumber { return n.stringValue }
    return ""
}

func axValuesEquivalent(_ got: String, _ expected: String) -> Bool {
    if got == expected { return true }
    let normGot = got.replacingOccurrences(of: "\r\n", with: "\n")
    let normExp = expected.replacingOccurrences(of: "\r\n", with: "\n")
    return normGot == normExp
}

func toolSet(_ ref: String, text: String, autoFallback: Bool = true, expect: String = "", strictVerify: Bool = false) -> String {
    if let err = SafetyControl.shared.abortErrorIfActive() { return err }
    if let err = SafetyControl.shared.sensitiveBlockError(ref: ref) { return err }
    guard let el = resolve(ref) else { return "ERROR: unknown ref \(ref) - call `tree` or `find` first" }

    let cleanRef = ref.replacingOccurrences(of: "@", with: "")
    let expTrim = expect.trimmingCharacters(in: .whitespacesAndNewlines)
    if !expTrim.isEmpty {
        let liveDesc = describe(el).text
        let cachedDesc = refDescs[cleanRef] ?? ""
        if !liveDesc.localizedCaseInsensitiveContains(expTrim) && !cachedDesc.localizedCaseInsensitiveContains(expTrim) {
            return "ERROR: expect mismatch on \(ref) (expected '\(expTrim)', actual '\(liveDesc.isEmpty ? cachedDesc : liveDesc)')"
        }
    }

    var targetEl = el
    var viaNote = ""
    if !isValueSettable(el) {
        if autoFallback, let child = findSettableDescendant(el, maxDepth: 3) {
            targetEl = child
            viaNote = " via child \(describe(child).text)"
        } else if autoFallback {
            // Try AXSelectedTextAttribute fallback for rich WebArea / contenteditable fields
            var selSettable: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(el, kAXSelectedTextAttribute as CFString, &selSettable) == .success && selSettable.boolValue {
                let ownerPid = refPids[cleanRef] ?? 0
                let ownerWid = refWids[cleanRef] ?? 0
                CursorBridge.shared.emit(kind: "set", rect: axFrame(el), label: "写入 \(text.count) 字符", app: ownerPid > 0 ? appName(ownerPid) : "", pid: ownerPid, wid: ownerWid)
                let rc = AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, text as CFString)
                if rc == .success {
                    return "ok: \(ref) wrote \(text.count) chars via AXSelectedText fallback"
                }
            }
            return "ERROR: this element's AXValue is not settable (and no editable descendant found)"
        } else {
            return "ERROR: this element's AXValue is not settable"
        }
    }

    let frame = axFrame(targetEl) ?? axFrame(el)
    let ownerPid = refPids[cleanRef] ?? 0
    let ownerWid = refWids[cleanRef] ?? 0
    let ownerApp = ownerPid > 0 ? appName(ownerPid) : ""
    CursorBridge.shared.emit(kind: "set", rect: frame, label: "写入 \(text.count) 字符", app: ownerApp, pid: ownerPid, wid: ownerWid)

    let e = AXUIElementSetAttributeValue(targetEl, kAXValueAttribute as CFString, text as CFString)
    if e != .success { return "ERROR: set AXValue failed (\(e.rawValue))" }

    // Backoff async readback polling: native AppKit matches immediately at 0ms,
    // while React/WebView controlled inputs commit asynchronously within ~40-300ms.
    let waitStepsMs = [0, 40, 80, 140, 220]
    var waitedMs = 0
    var got = ""
    for stepMs in waitStepsMs {
        if stepMs > 0 {
            usleep(useconds_t(stepMs * 1000))
            waitedMs += stepMs
        }
        got = axReadValueText(targetEl)
        if axValuesEquivalent(got, text) {
            if waitedMs == 0 {
                return "ok: \(ref) value set to \(text.count) chars\(viaNote) (verified silently)"
            }
            return "ok: \(ref) value set to \(text.count) chars\(viaNote) (verified silently after \(waitedMs)ms async commit)"
        }
    }

    if strictVerify {
        return "ERROR: readback_timeout (wrote \(text.count) chars, read back \(got.count) after \(waitedMs)ms)"
    }
    return "ok: \(ref) AXValue accepted by app (\(text.count) chars)\(viaNote) [readback_unverified: read back \(got.count) chars after \(waitedMs)ms; async WebView may still be committing — verify with `find` before retrying]"
}

func collectMenuPaths(_ el: AXUIElement, prefix: [String], depth: Int, out: inout [String]) {
    if depth > 5 || out.count >= 250 { return }
    for child in axChildren(el) {
        let role = axString(child, kAXRoleAttribute as String) ?? ""
        let title = oneLine(axString(child, kAXTitleAttribute as String) ?? "")
        if role == "AXMenu" {
            collectMenuPaths(child, prefix: prefix, depth: depth + 1, out: &out)
        } else if !title.isEmpty {
            let nextPrefix = prefix + [title]
            let subChildren = axChildren(child)
            if subChildren.isEmpty {
                let enabled = axBool(child, kAXEnabledAttribute as String) ?? true
                out.append(nextPrefix.joined(separator: " > ") + (enabled ? "" : " [disabled]"))
            } else {
                collectMenuPaths(child, prefix: nextPrefix, depth: depth + 1, out: &out)
            }
        }
    }
}

func findMenuItem(_ el: AXUIElement, parts: [String], index: Int) -> AXUIElement? {
    if index >= parts.count { return el }
    let target = parts[index].lowercased()
    for child in axChildren(el) {
        let role = axString(child, kAXRoleAttribute as String) ?? ""
        if role == "AXMenu" {
            if let found = findMenuItem(child, parts: parts, index: index) { return found }
            continue
        }
        let title = oneLine(axString(child, kAXTitleAttribute as String) ?? "")
        if title.lowercased() == target || title.lowercased().hasPrefix(target) {
            if index == parts.count - 1 { return child }
            if let found = findMenuItem(child, parts: parts, index: index + 1) { return found }
        }
    }
    return nil
}

func toolMenu(_ pid: pid_t, clickPath: String) -> String {
    if let err = SafetyControl.shared.sensitiveBlockError(pid: pid) { return err }
    let trimmedCheck = clickPath.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedCheck.isEmpty, let err = SafetyControl.shared.abortErrorIfActive() { return err }
    if !AXIsProcessTrusted() {
        return "ERROR: Accessibility permission NOT granted."
    }
    let appEl = axApp(pid)
    guard let menuBarRaw = axCopy(appEl, kAXMenuBarAttribute as String) else {
        return "ERROR: no menu bar accessible for pid \(pid) (\(appName(pid)))"
    }
    let menuBar = unsafeBitCast(menuBarRaw, to: AXUIElement.self)

    let trimmed = clickPath.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
        var paths: [String] = []
        // Skip index 0 (Apple menu)
        let topItems = Array(axChildren(menuBar).dropFirst())
        for item in topItems {
            let title = oneLine(axString(item, kAXTitleAttribute as String) ?? "")
            if title.isEmpty { continue }
            collectMenuPaths(item, prefix: [title], depth: 1, out: &paths)
        }
        return paths.isEmpty ? "(no menu items found)" : paths.joined(separator: "\n")
    }

    let parts = trimmed.split(separator: ">").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    guard !parts.isEmpty else { return "ERROR: invalid click_path" }
    guard let item = findMenuItem(menuBar, parts: parts, index: 0) else {
        return "ERROR: menu path not found: \(parts.joined(separator: " > "))"
    }
    let menuRect = axFrame(item) ?? axWindows(appEl).first.flatMap { win -> CGRect? in
        guard let wf = axFrame(win) else { return nil }
        return CGRect(x: wf.origin.x + 24, y: wf.origin.y + 8, width: 120, height: 24)
    }
    let menuWid = resolveWindowIdAndFrame(pid, windowIdx: 0).wid
    CursorBridge.shared.emit(kind: "menu", rect: menuRect, label: "菜单 · \(parts.joined(separator: " > "))", app: appName(pid), pid: pid, wid: menuWid)
    let rc = AXUIElementPerformAction(item, kAXPressAction as CFString)
    if rc != .success {
        return "ERROR: AXPress on menu item failed (\(rc.rawValue))"
    }
    return "ok: silently invoked menu '\(parts.joined(separator: " > "))' on \(appName(pid))"
}

func findScrollBar(_ el: AXUIElement, horizontal: Bool) -> AXUIElement? {
    let role = axString(el, kAXRoleAttribute as String) ?? ""
    if role == (kAXScrollBarRole as String) { return el }
    let attr = horizontal ? (kAXHorizontalScrollBarAttribute as String) : (kAXVerticalScrollBarAttribute as String)
    if let bar = axCopy(el, attr) {
        return unsafeBitCast(bar, to: AXUIElement.self)
    }
    for k in axChildren(el) {
        if let found = findScrollBar(k, horizontal: horizontal) { return found }
    }
    return nil
}

func toolScroll(_ ref: String, to: Double?, direction: String, axis: String = "vertical") -> String {
    if let err = SafetyControl.shared.abortErrorIfActive() { return err }
    if let err = SafetyControl.shared.sensitiveBlockError(ref: ref) { return err }
    guard let el = resolve(ref) else { return "ERROR: unknown ref \(ref) - call `tree` or `find` first" }

    let cleanRef = ref.replacingOccurrences(of: "@", with: "")
    let ownerPid = refPids[cleanRef] ?? 0
    let ownerWid = refWids[cleanRef] ?? 0
    let ownerApp = ownerPid > 0 ? appName(ownerPid) : ""
    let dirLower = direction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

    // Support AXScrollToVisible directly on any target element (works on SwiftUI / Electron virtual lists!)
    if dirLower == "visible" {
        CursorBridge.shared.emit(kind: "scroll", rect: axFrame(el), label: "滚动至可见 · \(ref)", app: ownerApp, pid: ownerPid, wid: ownerWid)
        let rc = AXUIElementPerformAction(el, "AXScrollToVisible" as CFString)
        if rc == .success {
            return "ok: scrolled \(ref) into view via AXScrollToVisible"
        }
        return "ERROR: AXScrollToVisible failed (\(rc.rawValue)) on \(ref)"
    }

    let horizontal = axis.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("h")
    guard let bar = findScrollBar(el, horizontal: horizontal) else {
        // Fallback: if element supports AXScrollToVisible, notify clearly
        if axActions(el).contains("AXScrollToVisible") {
            let rc = AXUIElementPerformAction(el, "AXScrollToVisible" as CFString)
            if rc == .success {
                return "ok: no scrollbar found; scrolled \(ref) via AXScrollToVisible fallback"
            }
        }
        return "ERROR: no \(horizontal ? "horizontal" : "vertical") AXScrollBar found on or inside \(ref)"
    }
    let cur = (axCopy(bar, kAXValueAttribute as String) as? NSNumber)?.doubleValue ?? 0.0
    let next: Double
    if let target = to {
        next = max(0.0, min(1.0, target))
    } else {
        switch dirLower {
        case "top", "left": next = 0.0
        case "bottom", "right": next = 1.0
        case "up": next = max(0.0, cur - 0.25)
        default: next = min(1.0, cur + 0.25)
        }
    }
    let frame = axFrame(el) ?? axFrame(bar)
    CursorBridge.shared.emit(kind: "scroll", rect: frame, label: "滚动 \(Int(cur * 100))%→\(Int(next * 100))%", app: ownerApp, pid: ownerPid, wid: ownerWid)
    let rc = AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next))
    if rc != .success {
        // Fallback: try AXIncrement / AXDecrement action on scrollbar if AXValue is read-only
        let fallbackAct = (next >= cur) ? "AXIncrement" : "AXDecrement"
        if AXUIElementPerformAction(bar, fallbackAct as CFString) == .success {
            return "ok: scrolled \(ref) via \(fallbackAct) fallback"
        }
        return "ERROR: setting scrollbar AXValue failed (\(rc.rawValue))"
    }
    return String(format: "ok: scrolled %@ silently %.2f -> %.2f", ref, cur, next)
}

func resolveWindowIdAndFrame(_ pid: pid_t, windowIdx: Int) -> (wid: CGWindowID, frame: CGRect?) {
    var wid = CGWindowID(0)
    var winRect: CGRect?
    var winTitle = ""
    let appEl = axApp(pid)
    let wins = axWindows(appEl)
    if !wins.isEmpty {
        let idx = max(0, min(windowIdx, wins.count - 1))
        winRect = axFrame(wins[idx])
        winTitle = axString(wins[idx], kAXTitleAttribute as String) ?? ""
        var numOut: CFTypeRef?
        if AXUIElementCopyAttributeValue(wins[idx], "AXWindowNumber" as CFString, &numOut) == .success,
           let n = numOut as? NSNumber {
            wid = CGWindowID(n.uint32Value)
        }
    }
    if wid == 0 || winRect == nil {
        let cgWins = cgWindowsForPid(pid)
        let matched = matchCGWindow(cgWins, axFrame: winRect, axTitle: winTitle, fallbackIdx: windowIdx)
        if wid == 0 { wid = matched.wid }
        if winRect == nil { winRect = matched.frame }
    }
    return (wid, winRect)
}

func captureWindowSilent(_ pid: pid_t, windowIdx: Int, path: String?) -> (wid: CGWindowID, frame: CGRect?, path: String?, error: String?) {
    let info = resolveWindowIdAndFrame(pid, windowIdx: windowIdx)
    guard info.wid != 0 else {
        return (0, nil, nil, "ERROR: could not resolve window id for pid \(pid) window \(windowIdx)")
    }
    let out = path ?? "/tmp/quiet-mac-\(pid)-\(windowIdx).png"
    try? FileManager.default.removeItem(atPath: out)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    // -x: 静音无快门声; -o: 去阴影省像素; -l <wid>: 后台按窗口 ID 捕获，绝不提窗口
    p.arguments = ["-x", "-o", "-l", String(info.wid), out]
    do { try p.run(); p.waitUntilExit() } catch {
        return (info.wid, info.frame, nil, "ERROR: screencapture failed: \(error)")
    }
    if !FileManager.default.fileExists(atPath: out) {
        return (info.wid, info.frame, nil, "ERROR: no file written. Screen Recording permission is likely missing for the host app.")
    }
    return (info.wid, info.frame, out, nil)
}

func toolShot(_ pid: pid_t, windowIdx: Int, path: String?, ocr: Bool, ocrBoxes: Bool = false) -> String {
    if let err = SafetyControl.shared.sensitiveBlockError(pid: pid) { return err }
    let info = resolveWindowIdAndFrame(pid, windowIdx: windowIdx)
    CursorBridge.shared.emit(
        kind: "shot",
        rect: info.frame,
        label: (ocr || ocrBoxes) ? "静音截屏 + OCR" : "静音截屏",
        app: appName(pid),
        pid: pid,
        wid: info.wid,
        winRect: info.frame
    )
    let cap = captureWindowSilent(pid, windowIdx: windowIdx, path: path)
    if let err = cap.error { return err }
    let out = cap.path!
    if ocrBoxes {
        let boxes = visionOCRBoxes(imagePath: out, windowFrame: cap.frame)
        let body = boxes.isEmpty ? "(no text recognized)" : boxes.map { b in
            let r = b.screenRect
            return "\"\(oneLine(b.text))\" @\(Int(r.origin.x)),\(Int(r.origin.y)) \(Int(r.size.width))x\(Int(r.size.height))"
        }.joined(separator: "\n")
        return "saved: \(out) (windowId=\(cap.wid), silent, not raised)\n--- OCR BOXES (\(boxes.count)) ---\n\(body)"
    }
    if ocr {
        let extracted = visionOCR(imagePath: out)
        return "saved: \(out) (windowId=\(cap.wid), silent, not raised)\n--- OCR ---\n\(extracted)"
    }
    return "saved: \(out) (windowId=\(cap.wid), silent, not raised)"
}

func normalizeOCRText(_ s: String) -> String {
    let stripSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "·•—–-_…()[]{}「」『』《》【】\"'“”‘’.,:;!?/\\|→←↑↓›»‹«"))
    return String(s.lowercased().unicodeScalars.filter { !stripSet.contains($0) })
}

func ocrFindMatches(_ pid: pid_t, windowIdx: Int, query: String, resolveAX: Bool, highlight: Bool, limit: Int) -> (lines: [String], firstRef: String?, summaryLine: String, totalBoxes: Int, sampleTexts: [String], error: String?) {
    if let err = SafetyControl.shared.sensitiveBlockError(pid: pid) { return ([], nil, "", 0, [], err) }
    let tmpPath = "/tmp/quiet-mac-ocrfind-\(pid)-\(windowIdx).png"
    let cap = captureWindowSilent(pid, windowIdx: windowIdx, path: tmpPath)
    if let err = cap.error { return ([], nil, "", 0, [], err) }
    defer { try? FileManager.default.removeItem(atPath: tmpPath) }

    let allBoxes = visionOCRBoxes(imagePath: tmpPath, windowFrame: cap.frame)
    let qLower = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let qNorm = normalizeOCRText(query)
    let matched: [OCRBox]
    if qLower.isEmpty {
        matched = allBoxes
    } else {
        matched = allBoxes.filter { box in
            if box.text.lowercased().contains(qLower) { return true }
            if !qNorm.isEmpty && normalizeOCRText(box.text).contains(qNorm) { return true }
            return false
        }
    }
    let capped = Array(matched.prefix(max(1, min(limit, 80))))
    let sampleTexts = allBoxes.prefix(10).map { oneLine(clamp($0.text, 48)) }

    let appEl = axApp(pid)
    let canAX = resolveAX && AXIsProcessTrusted()
    if canAX { _ = ensureAppAccessibilityEnabled(pid, appEl: appEl) }

    var outLines: [String] = []
    var firstRef: String?
    var firstRect: CGRect?

    for box in capped {
        let sr = box.screenRect
        let cx = sr.midX
        let cy = sr.midY
        if firstRect == nil { firstRect = sr }

        var axTag = ""
        if canAX {
            var hitRaw: AXUIElement?
            if AXUIElementCopyElementAtPosition(appEl, Float(cx), Float(cy), &hitRaw) == .success, let hit = hitRaw {
                let resolved = nearestActionableElement(hit, maxHops: 4)
                let desc = describe(resolved.element).text
                let ref = registerRef(resolved.element, desc: desc, pid: pid, wid: cap.wid)
                if firstRef == nil && (!resolved.actions.isEmpty || resolved.settable) {
                    firstRef = "@\(ref)"
                }
                var caps: [String] = []
                if !resolved.actions.isEmpty { caps.append("actions=" + resolved.actions.prefix(3).joined(separator: ",")) }
                if resolved.settable { caps.append("settable") }
                let capStr = caps.isEmpty ? "non-actionable" : caps.joined(separator: "; ")
                let hopStr = resolved.hops > 0 ? " (parent+\(resolved.hops))" : ""
                axTag = " -> @\(ref) \(desc)\(hopStr) {\(capStr)}"
            } else {
                axTag = " -> (no AX element at point; pure custom-drawn/canvas)"
            }
        }
        outLines.append("\"\(oneLine(box.text))\" center=(\(Int(cx)),\(Int(cy))) box=@\(Int(sr.origin.x)),\(Int(sr.origin.y)) \(Int(sr.size.width))x\(Int(sr.size.height))\(axTag)")
    }

    if highlight, let r = firstRect {
        CursorBridge.shared.emit(
            kind: "highlight",
            rect: r,
            label: qLower.isEmpty ? "OCR 定位 \(capped.count) 项" : "OCR · \(query)",
            app: appName(pid),
            pid: pid,
            wid: cap.wid,
            winRect: cap.frame
        )
    } else {
        CursorBridge.shared.touchWindow(
            pid: pid,
            wid: cap.wid,
            title: "",
            winRect: cap.frame,
            label: qLower.isEmpty ? "OCR 扫描" : "OCR · \(clamp(oneLine(query), 20))"
        )
    }

    let summary = outLines.first ?? "(0 matches; total_ocr_boxes=\(allBoxes.count))"
    return (outLines, firstRef, summary, allBoxes.count, sampleTexts, nil)
}

func toolOCRFind(_ pid: pid_t, windowIdx: Int, query: String, resolveAX: Bool, highlight: Bool, limit: Int) -> String {
    let res = ocrFindMatches(pid, windowIdx: windowIdx, query: query, resolveAX: resolveAX, highlight: highlight, limit: limit)
    if let err = res.error { return err }
    var out = ["app: \(appName(pid)) (\(pid)) window \(windowIdx) [ocr_matches=\(res.lines.count), total_ocr_boxes=\(res.totalBoxes)]"]
    if res.lines.isEmpty {
        out.append("(no matching OCR text found for query='\(query)' — note: OCR only reads visible in-viewport pixels; if target is scrolled off-screen, in an inactive tab, or an icon-only button, use `find` or `scroll(direction:\"visible\")`)")
        if !res.sampleTexts.isEmpty {
            out.append("visible_ocr_sample: " + res.sampleTexts.map { "\"\($0)\"" }.joined(separator: " | "))
        }
    } else {
        out.append(contentsOf: res.lines)
    }
    return out.joined(separator: "\n")
}

func toolCursor(_ a: [String: Any]) -> String {
    let action = ((a["action"] as? String) ?? "status").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let bridge = CursorBridge.shared

    switch action {
    case "on", "enable":
        bridge.enabled = true
        let res = bridge.command(["cmd": "config", "enabled": true], autoStart: true) ?? "(daemon unavailable)"
        return "ok: visual cursor enabled; daemon=\(res)"
    case "off", "disable":
        bridge.enabled = false
        let res = bridge.command(["cmd": "config", "enabled": false], autoStart: false) ?? "(daemon not running)"
        return "ok: visual cursor disabled; daemon=\(res)"
    case "hide":
        let res = bridge.command(["cmd": "hide"], autoStart: false) ?? "(daemon not running)"
        return "ok: visual cursor hidden; daemon=\(res)"
    case "stop":
        let res = bridge.command(["cmd": "quit"], autoStart: false) ?? "(daemon not running)"
        return "ok: visual cursor daemon stopped; reply=\(res)"
    case "config":
        var cmd: [String: Any] = ["cmd": "config"]
        if let c = a["color"] as? String, !c.isEmpty { cmd["color"] = c }
        if let v = a["show_label"] as? Bool { cmd["showLabel"] = v }
        if let v = a["show_trail"] as? Bool { cmd["showTrail"] = v }
        if let v = a["show_box"] as? Bool { cmd["showBox"] = v }
        if let v = a["show_status"] as? Bool { cmd["showStatus"] = v }
        if let v = a["esc_abort"] as? Bool { cmd["escAbort"] = v }
        if let lm = a["layer_mode"] as? String, !lm.isEmpty { cmd["layerMode"] = lm }
        if let v = (a["idle_timeout"] as? NSNumber)?.doubleValue { cmd["idleTimeout"] = v }
        let res = bridge.command(cmd, autoStart: bridge.enabled) ?? "(daemon unavailable)"
        return "ok: cursor config updated; daemon=\(res)"
    default: // status
        let ping = bridge.command(["cmd": "ping"], autoStart: false) ?? "not running"
        return "enabled: \(bridge.enabled)\nsocket: \(bridge.socketPath)\ndaemon: \(ping)"
    }
}

func toolPiP(_ a: [String: Any]) -> String {
    let action = ((a["action"] as? String) ?? "status").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    var cmd: [String: Any] = ["cmd": "pip", "action": action]
    if let m = a["mode"] as? String, !m.isEmpty { cmd["mode"] = m }
    if let l = a["layout"] as? String, !l.isEmpty { cmd["layout"] = l }
    if let s = a["size"] as? String, !s.isEmpty { cmd["size"] = s }
    if let c = a["corner"] as? String, !c.isEmpty { cmd["corner"] = c }
    if let w = (a["wid"] as? NSNumber)?.intValue, w > 0 { cmd["wid"] = w }
    if let f = (a["fps"] as? NSNumber)?.doubleValue { cmd["fps"] = f }
    if let t = (a["idle_timeout"] as? NSNumber)?.doubleValue { cmd["idleTimeout"] = t }
    if let p = a["pinned"] as? Bool { cmd["pinned"] = p }
    if let af = a["auto_follow"] as? Bool { cmd["autoFollow"] = af }

    let shouldAutoStart = !["hide", "off", "clear"].contains(action)
    let reply = CursorBridge.shared.command(cmd, autoStart: shouldAutoStart)
    if let reply = reply {
        return reply
    }
    return "pip: daemon not running (call `pip(action: \"show\")` or run any window action to start it)"
}

func toolControl(_ a: [String: Any]) -> String {
    let action = ((a["action"] as? String) ?? "status").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let safety = SafetyControl.shared

    switch action {
    case "abort", "stop":
        let reason = (a["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return safety.triggerAbort(reason: (reason?.isEmpty == false) ? reason! : "MCP 触发急停")
    case "resume", "clear":
        return safety.resume()
    case "allow_app":
        let t = ((a["target"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty else { return "ERROR: target (bundleId or app name) is required" }
        safety.allowedOverrides.insert(t)
        return "ok: temporarily allowed '\(t)' in sensitive-app guard"
    case "block_app":
        let t = ((a["target"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty else { return "ERROR: target (bundleId or app name) is required" }
        safety.allowedOverrides.remove(t)
        safety.blockedTargets.insert(t)
        return "ok: added '\(t)' to sensitive-app guard blocklist"
    case "guard_on":
        safety.guardEnabled = true
        return "ok: sensitive-app guard enabled"
    case "guard_off":
        safety.guardEnabled = false
        return "ok: sensitive-app guard disabled"
    default:
        return safety.statusSummary()
    }
}

// ------------------------------------------------------------- MCP stdio --

let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
var protocolVersion = "2024-11-05"

func send(_ obj: [String: Any]) { writeLine(obj) }

func callTool(_ name: String, _ a: [String: Any]) -> [String: Any] {
    func num(_ k: String, _ d: Int) -> Int { (a[k] as? NSNumber).map { $0.intValue } ?? d }
    func dbl(_ k: String) -> Double? { (a[k] as? NSNumber)?.doubleValue }
    func str(_ k: String) -> String { (a[k] as? String) ?? "" }
    func flag(_ k: String) -> Bool { (a[k] as? Bool) ?? false }

    switch name {
    case "info":
        return textResult(toolInfo(prompt: flag("prompt")))
    case "apps":
        return textResult(toolApps())
    case "windows":
        let pid = pid_t(num("pid", 0))
        guard pid > 0 else { return textResult("ERROR: pid is required (see `apps`)", isError: true) }
        return textResult(toolWindows(pid))
    case "tree":
        let pid = pid_t(num("pid", 0))
        guard pid > 0 else { return textResult("ERROR: pid is required (see `apps`)", isError: true) }
        let r = toolTree(pid, window: num("window", 0), limit: num("limit", 300), depth: num("depth", 12),
                         query: str("query"), role: str("role"), bounds: flag("bounds"))
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "find":
        let pid = pid_t(num("pid", 0))
        guard pid > 0 else { return textResult("ERROR: pid is required (see `apps`)", isError: true) }
        let r = toolFind(pid, window: num("window", 0), query: str("query"), role: str("role"),
                         actionable: flag("actionable"), limit: num("limit", 30),
                         maxNodes: num("max_nodes", 3000), depth: num("depth", 24),
                         reset: flag("reset_refs"), visibleOnly: flag("visible_only"))
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "batch":
        let steps = (a["steps"] as? [[String: Any]]) ?? []
        let stopOnError = (a["stop_on_error"] as? Bool) ?? true
        let delayMs = num("step_delay_ms", 60)
        let defPid = pid_t(num("pid", 0))
        let defWin = num("window", 0)
        let r = toolBatch(steps, stopOnError: stopOnError, stepDelayMs: delayMs, defaultPid: defPid, defaultWindow: defWin)
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "ocr_find":
        let pid = pid_t(num("pid", 0))
        guard pid > 0 else { return textResult("ERROR: pid is required (see `apps`)", isError: true) }
        let resolveAX = (a["resolve_ax"] as? Bool) ?? true
        let highlight = (a["highlight"] as? Bool) ?? true
        let r = toolOCRFind(pid, windowIdx: num("window", 0), query: str("query"),
                            resolveAX: resolveAX, highlight: highlight, limit: num("limit", 15))
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "press":
        let autoFallback = (a["auto_fallback"] as? Bool) ?? true
        let r = toolPress(str("ref"), action: str("action"), autoFallback: autoFallback, expect: str("expect"))
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "set":
        let autoFallback = (a["auto_fallback"] as? Bool) ?? true
        let r = toolSet(str("ref"), text: str("text"), autoFallback: autoFallback, expect: str("expect"), strictVerify: flag("strict_verify"))
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "menu":
        let pid = pid_t(num("pid", 0))
        guard pid > 0 else { return textResult("ERROR: pid is required", isError: true) }
        let r = toolMenu(pid, clickPath: str("click_path"))
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "scroll":
        let r = toolScroll(str("ref"), to: dbl("to"), direction: str("direction"), axis: str("axis"))
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "shot":
        let pid = pid_t(num("pid", 0))
        guard pid > 0 else { return textResult("ERROR: pid is required", isError: true) }
        let r = toolShot(pid, windowIdx: num("window", 0), path: a["path"] as? String, ocr: flag("ocr"), ocrBoxes: flag("ocr_boxes"))
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "cursor":
        return textResult(toolCursor(a))
    case "control":
        let r = toolControl(a)
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "pip":
        let r = toolPiP(a)
        return textResult(r, isError: r.hasPrefix("ERROR"))
    default:
        return textResult("ERROR: unknown tool \(name)", isError: true)
    }
}

func handle(_ line: String) {
    guard let data = line.data(using: .utf8),
          let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let id = msg["id"], let method = msg["method"] as? String else { return }
    let params = msg["params"] as? [String: Any] ?? [:]

    switch method {
    case "initialize":
        if let v = params["protocolVersion"] as? String, supportedVersions.contains(v) {
            protocolVersion = v
        }
        send(["jsonrpc": "2.0", "id": id, "result": [
            "protocolVersion": protocolVersion,
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": ["name": "quiet-mac", "version": "2.0.0"],
            "instructions": "Zero-intrusion macOS Accessibility MCP. Loop: apps -> windows -> tree -> press/set/menu/scroll/shot. Never raises windows, steals focus, or touches physical mouse/keyboard.",
        ]])
    case "ping":
        send(["jsonrpc": "2.0", "id": id, "result": [:] as [String: Any]])
    case "tools/list":
        send(["jsonrpc": "2.0", "id": id, "result": ["tools": TOOLS]])
    case "tools/call":
        let name = params["name"] as? String ?? ""
        let args = params["arguments"] as? [String: Any] ?? [:]
        send(["jsonrpc": "2.0", "id": id, "result": callTool(name, args)])
    default:
        send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "method not found: \(method)"]])
    }
}

signal(SIGPIPE, SIG_IGN)

if CommandLine.arguments.contains("--selftest") {
    print(toolInfo(prompt: false))
    print("---")
    print(toolApps())
    exit(0)
}

logErr("ready (accessibility=\(AXIsProcessTrusted()))")
while let line = readLine(strippingNewline: true) {
    let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if !t.isEmpty { handle(t) }
}
