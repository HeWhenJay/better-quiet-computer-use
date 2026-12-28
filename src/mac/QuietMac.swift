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
        fromPoint: CGPoint? = nil,
        wheelDir: String = "",
        duration: Double? = nil,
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
        if !wheelDir.isEmpty { payload["direction"] = wheelDir }
        if let d = duration, d > 0 { payload["duration"] = d }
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
        if let fp = fromPoint {
            payload["fromX"] = Double(fp.x)
            payload["fromY"] = Double(fp.y)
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

// --------------------------------------- Silent Process-Directed Events --
// Uses CGEvent.postToPid(pid) + kCGSEventWindowIDField(51) + CGEventSetWindowLocation SPI
// to deliver mouse clicks, press-and-drag gestures, smooth wheel scrolls, and page keys
// directly to a background or virtual-display window WITHOUT moving the physical cursor
// and WITHOUT activating/raising the window (NEVER uses global HID CGEventPost).

enum WindowEventStamper {
    private static let kCGSEventWindowIDField = CGEventField(rawValue: 51)!
    private typealias SetWinLocFn = @convention(c) (CGEvent, CGPoint) -> Void

    private static let setWindowLocationSPI: SetWinLocFn? = {
        for sym in ["CGEventSetWindowLocation", "SLEventSetWindowLocation"] {
            if let ptr = dlsym(UnsafeMutableRawPointer(bitPattern: -2), sym) {
                return unsafeBitCast(ptr, to: SetWinLocFn.self)
            }
        }
        return nil
    }()

    private static let supportedTypes: Set<CGEventType> = [
        .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged, .scrollWheel,
    ]

    static func stamp(
        _ event: CGEvent,
        windowId: CGWindowID,
        globalPoint: CGPoint,
        windowOrigin: CGPoint
    ) -> CGEvent {
        guard windowId > 0, supportedTypes.contains(event.type) else { return event }
        event.location = globalPoint
        let wid64 = Int64(windowId)
        event.setIntegerValueField(kCGSEventWindowIDField, value: wid64)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: wid64)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: wid64)

        let localPt = CGPoint(x: globalPoint.x - windowOrigin.x, y: globalPoint.y - windowOrigin.y)
        if let spi = setWindowLocationSPI {
            spi(event, localPt)
            return event
        }
        // Fallback: patch SLSEventRecord.windowLocation (big-endian Float32 pair at offset 44)
        guard let cfData = event.data,
              CFDataGetLength(cfData) >= 52,
              let mutable = CFDataCreateMutableCopy(nil, 0, cfData),
              let base = CFDataGetMutableBytePtr(mutable) else { return event }
        var lx = Float32(localPt.x).bitPattern.bigEndian
        var ly = Float32(localPt.y).bitPattern.bigEndian
        memcpy(base.advanced(by: 44), &lx, 4)
        memcpy(base.advanced(by: 48), &ly, 4)
        return CGEvent(withDataAllocator: nil, data: mutable) ?? event
    }
}

final class QuietDesktopFocusGuard {
    private static let guardDirPath = "/tmp/quiet-win-guard-\(getuid())"
    private static let shieldFilePath = "/tmp/quiet-win-guard-\(getuid())/cdp-action-shield.json"

    let targetPid: pid_t
    let targetBundleId: String
    let reason: String
    let alreadyFrontmost: Bool
    let wasPausedBeforeAction: Bool
    let beforeFrontPid: pid_t
    let beforeFocusedWindowAX: AXUIElement?
    private var finished = false

    private init(
        targetPid: pid_t,
        targetBundleId: String,
        reason: String,
        alreadyFrontmost: Bool,
        wasPausedBeforeAction: Bool,
        beforeFrontPid: pid_t,
        beforeFocusedWindowAX: AXUIElement?
    ) {
        self.targetPid = targetPid
        self.targetBundleId = targetBundleId
        self.reason = reason
        self.alreadyFrontmost = alreadyFrontmost
        self.wasPausedBeforeAction = wasPausedBeforeAction
        self.beforeFrontPid = beforeFrontPid
        self.beforeFocusedWindowAX = beforeFocusedWindowAX
    }

    static func nowMs() -> Int64 {
        return Int64(Date().timeIntervalSince1970 * 1000.0)
    }

    /// Always query the live frontmost PID directly from WindowServer via SystemWide AX
    /// (headless stdio MCP servers don't continuously pump NSApplication RunLoop, so
    /// `NSWorkspace.shared.frontmostApplication` can return a stale cached PID!).
    static func liveFrontmostPid() -> pid_t {
        let sysWide = AXUIElementCreateSystemWide()
        var appRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(sysWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
           let raw = appRef {
            let appEl = unsafeBitCast(raw, to: AXUIElement.self)
            var pid: pid_t = 0
            if AXUIElementGetPid(appEl, &pid) == .success, pid > 0 {
                return pid
            }
        }
        RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.002))
        return NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    }

    static func writeActionShield(pid: pid_t, bundleId: String, durationMs: Int64 = 1800, reason: String = "quiet_mac_action") {
        let fm = FileManager.default
        if !fm.fileExists(atPath: guardDirPath) {
            try? fm.createDirectory(atPath: guardDirPath, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let now = nowMs()
        let dur = max(200, min(15000, durationMs))
        let payload: [String: Any] = [
            "version": 1,
            "pid": Int(pid),
            "bundleId": bundleId,
            "startedAtMs": now,
            "untilMs": now + dur,
            "reason": reason,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return }
        let url = URL(fileURLWithPath: shieldFilePath)
        try? data.write(to: url, options: .atomic)
        chmod(shieldFilePath, 0o600)
    }

    static func isGenuineUserSwitchGestureHID() -> Bool {
        let src = CGEventSourceStateID.hidSystemState
        let mouseDownAge = CGEventSource.secondsSinceLastEventType(src, eventType: .leftMouseDown)
        let mouseUpAge   = CGEventSource.secondsSinceLastEventType(src, eventType: .leftMouseUp)
        let flagsAge     = CGEventSource.secondsSinceLastEventType(src, eventType: .flagsChanged)
        let keyDownAge   = CGEventSource.secondsSinceLastEventType(src, eventType: .keyDown)
        if min(mouseDownAge, mouseUpAge) < 0.60 {
            if let mouseLoc = CGEvent(source: nil)?.location {
                if mouseLoc.y <= 38.0 { return true }
                if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
                    let owners: Set<String> = ["Dock", "Spotlight", "SystemUIServer", "Control Center", "quiet-cursor"]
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
        if flagsAge < 0.50 && keyDownAge < 1.20 {
            return true
        }
        return false
    }

    static func waitForTypingPause(maxWaitMs: Int = 180) {
        let start = nowMs()
        let src = CGEventSourceStateID.hidSystemState
        while Int(nowMs() - start) < maxWaitMs {
            let keyAge = CGEventSource.secondsSinceLastEventType(src, eventType: .keyDown)
            if keyAge >= 0.16 { break }
            usleep(20_000)
        }
    }

    static func begin(
        targetPid: pid_t,
        reason: String,
        waitTypingPause: Bool = false,
        shieldMs: Int64 = 1800
    ) -> QuietDesktopFocusGuard {
        let targetApp = targetPid > 0 ? NSRunningApplication(processIdentifier: targetPid) : nil
        let bundleId = targetApp?.bundleIdentifier ?? ""
        let userPausedOnMain = targetPid > 0 && FileManager.default.fileExists(atPath: "/tmp/quiet-win-pause-\(getuid())-\(targetPid)")
        if targetPid > 0 && !userPausedOnMain {
            writeActionShield(pid: targetPid, bundleId: bundleId, durationMs: shieldMs, reason: reason)
        }
        let frontPid = liveFrontmostPid()
        let alreadyFront = (targetPid <= 0) || (frontPid == targetPid) || (frontPid == getpid())
        var focusedWin: AXUIElement? = nil
        if !alreadyFront && frontPid > 0 {
            let appEl = AXUIElementCreateApplication(frontPid)
            var winRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success, let w = winRef {
                focusedWin = unsafeBitCast(w, to: AXUIElement.self)
            }
            if waitTypingPause {
                waitForTypingPause(maxWaitMs: 180)
            }
        }
        return QuietDesktopFocusGuard(
            targetPid: targetPid,
            targetBundleId: bundleId,
            reason: reason,
            alreadyFrontmost: alreadyFront,
            wasPausedBeforeAction: userPausedOnMain,
            beforeFrontPid: alreadyFront ? 0 : frontPid,
            beforeFocusedWindowAX: focusedWin
        )
    }

    private func restoreUserFocusNow() {
        guard beforeFrontPid > 0, beforeFrontPid != getpid(),
              let prevApp = NSRunningApplication(processIdentifier: beforeFrontPid), !prevApp.isTerminated else {
            return
        }
        if Self.liveFrontmostPid() == beforeFrontPid {
            return
        }
        let appEl = AXUIElementCreateApplication(beforeFrontPid)
        _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if #available(macOS 14.0, *) {
            _ = prevApp.activate()
        } else {
            _ = prevApp.activate(options: [.activateIgnoringOtherApps])
        }
        if let win = beforeFocusedWindowAX {
            _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }
    }

    func finish(settleMs: Int = 220) {
        if finished { return }
        finished = true
        let pausePath = "/tmp/quiet-win-pause-\(getuid())-\(targetPid)"
        let userPausedNow = targetPid > 0 && FileManager.default.fileExists(atPath: pausePath)
        let userJustRecalled = !wasPausedBeforeAction && userPausedNow
        if targetPid > 0 && !userPausedNow {
            Self.writeActionShield(pid: targetPid, bundleId: targetBundleId, durationMs: 1100, reason: reason + "_post")
        }
        guard !userJustRecalled, !alreadyFrontmost, beforeFrontPid > 0, targetPid > 0, settleMs > 0 else { return }

        let start = Self.nowMs()
        let maxTotalMs: Int64 = 560
        var deadline = start + Int64(settleMs)
        var restoredCount = 0
        var lastRestoreMs: Int64 = 0

        while Self.nowMs() < deadline && (Self.nowMs() - start) < maxTotalMs {
            if !wasPausedBeforeAction && FileManager.default.fileExists(atPath: pausePath) {
                break
            }
            let now = Self.nowMs()
            if Self.liveFrontmostPid() == targetPid && (now - lastRestoreMs) >= 35 {
                if Self.isGenuineUserSwitchGestureHID() {
                    break
                }
                restoreUserFocusNow()
                lastRestoreMs = now
                restoredCount += 1
                // Extend observation briefly to catch secondary Qt/Electron popup activation
                deadline = max(deadline, now + 120)
            }
            usleep(10_000)
        }
        if restoredCount > 0 {
            logErr("suppressed \(restoredCount) self-activation(s) during \(reason) on pid=\(targetPid) (\(targetBundleId)); restored focus to pid=\(beforeFrontPid)")
        }
    }
}

final class QuietBackgroundDispatcher {
    static let shared = QuietBackgroundDispatcher()
    static let quietEventMagicTag: Int64 = 0x5155494554 // "QUIET"
    private let lock = NSLock()
    private var seqEventNum: Int64 = 2000

    private func nextEventNumber() -> Int64 {
        lock.lock()
        seqEventNum += 1
        let v = seqEventNum
        lock.unlock()
        return v
    }

    func makePrivateEventSource() -> CGEventSource? {
        let src = CGEventSource(stateID: .privateState)
        src?.userData = Self.quietEventMagicTag
        return src
    }

    func postSilentClick(
        pid: pid_t,
        windowId: CGWindowID,
        windowOrigin: CGPoint,
        globalPoint: CGPoint,
        button: CGMouseButton = .left,
        clickCount: Int = 1
    ) {
        let focusGuard = QuietDesktopFocusGuard.begin(targetPid: pid, reason: "quiet_mac_click", waitTypingPause: true, shieldMs: 2200)
        defer { focusGuard.finish(settleMs: 240) }

        let src = makePrivateEventSource()
        let downType: CGEventType = (button == .right) ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = (button == .right) ? .rightMouseUp : .leftMouseUp
        let btnNum = Int64(button.rawValue)
        let count = max(1, min(3, clickCount))

        // Hover warmup so Qt (WeChat/WPS) / Electron / Chromium refresh hovered widget before mouseDown
        if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: globalPoint, mouseButton: .left) {
            mv.flags = []
            WindowEventStamper.stamp(mv, windowId: windowId, globalPoint: globalPoint, windowOrigin: windowOrigin).postToPid(pid)
        }
        usleep(14_000)

        for state in 1...count {
            let evNum = nextEventNumber()
            if var down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: globalPoint, mouseButton: button) {
                down.flags = []
                down.setIntegerValueField(.mouseEventClickState, value: Int64(state))
                down.setIntegerValueField(.mouseEventNumber, value: evNum)
                down.setIntegerValueField(.mouseEventButtonNumber, value: btnNum)
                down = WindowEventStamper.stamp(down, windowId: windowId, globalPoint: globalPoint, windowOrigin: windowOrigin)
                down.postToPid(pid)
            }
            usleep(24_000)
            if var up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: globalPoint, mouseButton: button) {
                up.flags = []
                up.setIntegerValueField(.mouseEventClickState, value: Int64(state))
                up.setIntegerValueField(.mouseEventNumber, value: evNum)
                up.setIntegerValueField(.mouseEventButtonNumber, value: btnNum)
                up = WindowEventStamper.stamp(up, windowId: windowId, globalPoint: globalPoint, windowOrigin: windowOrigin)
                up.postToPid(pid)
            }
            if state < count { usleep(36_000) }
        }
    }

    /// Returns nil on success or an error string if interrupted by emergency stop (always sends mouseUp cleanly).
    func postSilentDrag(
        pid: pid_t,
        windowId: CGWindowID,
        windowOrigin: CGPoint,
        from start: CGPoint,
        to end: CGPoint,
        button: CGMouseButton = .left,
        holdMs: Int = 40,
        durationMs: Int = 260,
        steps: Int = 18
    ) -> String? {
        let clampedHold = max(15, min(1500, holdMs))
        let clampedDur = max(60, min(4000, durationMs))
        let focusGuard = QuietDesktopFocusGuard.begin(
            targetPid: pid,
            reason: "quiet_mac_drag",
            waitTypingPause: true,
            shieldMs: Int64(clampedHold + clampedDur + 1800)
        )
        defer { focusGuard.finish(settleMs: 220) }

        let src = makePrivateEventSource()
        let downType: CGEventType = (button == .right) ? .rightMouseDown : .leftMouseDown
        let dragType: CGEventType = (button == .right) ? .rightMouseDragged : .leftMouseDragged
        let upType: CGEventType = (button == .right) ? .rightMouseUp : .leftMouseUp
        let btnNum = Int64(button.rawValue)

        let evNum = nextEventNumber()
        let nSteps = max(6, min(60, steps))
        let stepUs = useconds_t(max(8_000, (clampedDur * 1000) / nSteps))

        // 1. Hover at start
        if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: button) {
            mv.flags = []
            WindowEventStamper.stamp(mv, windowId: windowId, globalPoint: start, windowOrigin: windowOrigin).postToPid(pid)
        }
        usleep(14_000)

        // 2. Press button down and hold briefly to enter drag tracking in Qt/AppKit/Electron
        if var down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: start, mouseButton: button) {
            down.flags = []
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            down.setIntegerValueField(.mouseEventNumber, value: evNum)
            down.setIntegerValueField(.mouseEventButtonNumber, value: btnNum)
            down = WindowEventStamper.stamp(down, windowId: windowId, globalPoint: start, windowOrigin: windowOrigin)
            down.postToPid(pid)
        }
        usleep(useconds_t(clampedHold * 1000))

        // 3. Smoothstep interpolated drag sharing the same mouseEventNumber + explicit deltaX/deltaY
        var prev = start
        var abortErr: String?
        for i in 1...nSteps {
            if let err = SafetyControl.shared.abortErrorIfActive() {
                abortErr = err
                break
            }
            let t = CGFloat(i) / CGFloat(nSteps)
            let ease = t * t * (3.0 - 2.0 * t)
            let curr = CGPoint(
                x: start.x + (end.x - start.x) * ease,
                y: start.y + (end.y - start.y) * ease
            )
            let dx = Int64((curr.x - prev.x).rounded())
            let dy = Int64((curr.y - prev.y).rounded())
            if var drag = CGEvent(mouseEventSource: src, mouseType: dragType, mouseCursorPosition: curr, mouseButton: button) {
                drag.flags = []
                drag.setIntegerValueField(.mouseEventClickState, value: 1)
                drag.setIntegerValueField(.mouseEventNumber, value: evNum)
                drag.setIntegerValueField(.mouseEventButtonNumber, value: btnNum)
                drag.setIntegerValueField(.mouseEventDeltaX, value: dx)
                drag.setIntegerValueField(.mouseEventDeltaY, value: dy)
                drag = WindowEventStamper.stamp(drag, windowId: windowId, globalPoint: curr, windowOrigin: windowOrigin)
                drag.postToPid(pid)
            }
            prev = curr
            usleep(stepUs)
        }

        // 4. Stationary dwell before release to suppress unwanted inertia/fling in Qt & AppKit
        let releasePt = (abortErr == nil) ? end : prev
        usleep(25_000)
        if var up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: releasePt, mouseButton: button) {
            up.flags = []
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            up.setIntegerValueField(.mouseEventNumber, value: evNum)
            up.setIntegerValueField(.mouseEventButtonNumber, value: btnNum)
            up.setIntegerValueField(.mouseEventDeltaX, value: 0)
            up.setIntegerValueField(.mouseEventDeltaY, value: 0)
            up = WindowEventStamper.stamp(up, windowId: windowId, globalPoint: releasePt, windowOrigin: windowOrigin)
            up.postToPid(pid)
        }
        return abortErr
    }

    /// Single-channel continuous pixel wheel sequence (Began -> Changed x N -> Ended).
    /// Never blindly fires .line right after .pixel to avoid 2x scrolling in AppKit/Qt/Blink.
    func postSilentPixelWheel(
        pid: pid_t,
        windowId: CGWindowID,
        windowOrigin: CGPoint,
        at globalPoint: CGPoint,
        deltaY: Int32,
        deltaX: Int32 = 0
    ) {
        let src = makePrivateEventSource()
        if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: globalPoint, mouseButton: .left) {
            mv.flags = []
            WindowEventStamper.stamp(mv, windowId: windowId, globalPoint: globalPoint, windowOrigin: windowOrigin).postToPid(pid)
        }
        usleep(10_000)

        let mag = max(abs(Int(deltaY)), abs(Int(deltaX)))
        let ticks = max(4, min(14, mag / 55))
        let stepY = Int32(Double(deltaY) / Double(ticks))
        let stepX = Int32(Double(deltaX) / Double(ticks))

        func emit(dy: Int32, dx: Int32, phase: Int64) {
            guard var ev = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
            ev.flags = []
            ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            ev.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
            ev = WindowEventStamper.stamp(ev, windowId: windowId, globalPoint: globalPoint, windowOrigin: windowOrigin)
            ev.postToPid(pid)
        }

        emit(dy: stepY / 2, dx: stepX / 2, phase: 1) // kCGScrollPhaseBegan
        usleep(12_000)
        for _ in 0..<ticks {
            if SafetyControl.shared.abortErrorIfActive() != nil { break }
            emit(dy: stepY, dx: stepX, phase: 2)     // kCGScrollPhaseChanged
            usleep(14_000)
        }
        emit(dy: 0, dx: 0, phase: 4)                 // kCGScrollPhaseEnded
    }

    /// Discrete line-unit scroll wheel (for legacy views that ignore continuous pixel wheel events).
    func postSilentLineWheel(
        pid: pid_t,
        windowId: CGWindowID,
        windowOrigin: CGPoint,
        at globalPoint: CGPoint,
        linesY: Int32,
        linesX: Int32 = 0
    ) {
        let src = makePrivateEventSource()
        if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: globalPoint, mouseButton: .left) {
            mv.flags = []
            WindowEventStamper.stamp(mv, windowId: windowId, globalPoint: globalPoint, windowOrigin: windowOrigin).postToPid(pid)
        }
        usleep(10_000)

        let mag = max(abs(Int(linesY)), abs(Int(linesX)))
        let ticks = max(1, min(10, (mag + 2) / 3))
        let stepY: Int32 = linesY == 0 ? 0 : (linesY > 0 ? max(1, linesY / Int32(ticks)) : min(-1, linesY / Int32(ticks)))
        let stepX: Int32 = linesX == 0 ? 0 : (linesX > 0 ? max(1, linesX / Int32(ticks)) : min(-1, linesX / Int32(ticks)))
        for _ in 0..<ticks {
            if SafetyControl.shared.abortErrorIfActive() != nil { break }
            guard var ev = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2, wheel1: stepY, wheel2: stepX, wheel3: 0) else { break }
            ev.flags = []
            ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
            ev = WindowEventStamper.stamp(ev, windowId: windowId, globalPoint: globalPoint, windowOrigin: windowOrigin)
            ev.postToPid(pid)
            usleep(16_000)
        }
    }

    /// Process-directed silent key press (e.g. PageDown 0x79 / PageUp 0x74 / Home 0x73 / End 0x77).
    func postSilentKey(pid: pid_t, keyCode: CGKeyCode, count: Int = 1) {
        let src = makePrivateEventSource()
        let reps = max(1, min(20, count))
        for i in 0..<reps {
            if SafetyControl.shared.abortErrorIfActive() != nil { break }
            if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true) {
                down.flags = []
                down.postToPid(pid)
            }
            usleep(22_000)
            if let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) {
                up.flags = []
                up.postToPid(pid)
            }
            if i + 1 < reps { usleep(90_000) }
        }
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

func visionOCRBoxes(imagePath: String, windowFrame: CGRect?, fast: Bool = false) -> [OCRBox] {
    let url = URL(fileURLWithPath: imagePath)
    guard let imgSrc = CGImageSourceCreateWithURL(url as CFURL, nil),
          let cgImg = CGImageSourceCreateImageAtIndex(imgSrc, 0, nil) else {
        return []
    }
    return visionOCRBoxesFromImage(cgImg, windowFrame: windowFrame, fast: fast)
}

func visionOCR(imagePath: String, fast: Bool = false) -> String {
    let boxes = visionOCRBoxes(imagePath: imagePath, windowFrame: nil, fast: fast)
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
                "max_depth": ["type": "number", "description": "Alias for depth (cross-platform compatibility with quiet-win)"],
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
        "description": "Execute multiple silent macOS actions in ONE MCP round-trip (`press`, `set`, `scroll`, `drag`, `menu`, `wait`, `find`, `find_and_press`, `find_and_set`, `ocr_find`, `assert`, `shot`). Pass optional top-level `pid` and `window` so steps automatically inherit them without repeating `pid` on every step. Supports `$var` binding via `as: \"varName\"`, automatically adds render-breathing delay between consecutive scrolls, and checks emergency stop before every step.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "pid": ["type": "number", "description": "Optional default process id inherited by all steps that omit `pid`"],
                "window": ["type": "number", "description": "Optional default window index (0-based, default 0) inherited by steps that omit `window`"],
                "steps": [
                    "type": "array",
                    "description": "Ordered array of step objects, each with an `op` field (`press`|`set`|`scroll`|`drag`|`menu`|`wait`|`find`|`find_and_press`|`find_and_set`|`ocr_find`|`assert`|`shot`).",
                    "items": ["type": "object"],
                ],
                "stop_on_error": ["type": "boolean", "description": "Abort remaining steps on first error (default true)"],
                "step_delay_ms": ["type": "number", "description": "Delay between steps in milliseconds (default 25, max 2000)"],
                "final_delta": ["type": "boolean", "description": "Append compact dual-channel UI delta (semantic_ax or visual_stream pixel-diff + fast OCR) at the end of batch when pid is known (default true)"],
            ],
            "required": ["steps"],
        ],
    ],
    [
        "name": "ocr_find",
        "description": "Locate visible text on custom-drawn / Electron / Canvas / WebView controls via zero-disk ScreenCaptureKit in-memory capture + Apple Vision OCR bounding boxes, then silently hit-test the underlying AX element (`AXUIElementCopyElementAtPosition`) and register an actionable @aN ref without raising windows or touching the physical mouse.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "pid": ["type": "number", "description": "Process id from `apps`"],
                "window": ["type": "number", "description": "Window index (0-based), default 0"],
                "query": ["type": "string", "description": "Case-insensitive text to locate (omit to list all OCR text boxes with screen coordinates)"],
                "match_index": ["type": "number", "description": "0-based match index to select when multiple matches exist (default 0; aligns with quiet-win)"],
                "resolve_ax": ["type": "boolean", "description": "If true (default), silently resolves underlying AX element at match center into an @aN ref"],
                "highlight": ["type": "boolean", "description": "If true (default), highlights the first match with quiet-cursor"],
                "fast": ["type": "boolean", "description": "Use fast Vision OCR level for 4x-6x speedup (~70-120ms, default true); set false for maximum accuracy on tiny/blurry fonts"],
                "limit": ["type": "number", "description": "Max matches to return, default 15"],
            ],
            "required": ["pid"],
        ],
    ],
    [
        "name": "press",
        "description": "Silently click a control by @aN ref or by background window coordinates `(pid, x, y)` without raising windows or moving the physical mouse. On @ref: auto-scrolls offscreen items into view (`AXScrollToVisible`), tries semantic AX (`AXPress` / `AXSelected` / `AXConfirm` / child / ancestor), and automatically falls back to silent window-targeted background click (`postToPid`) for custom Qt/WPS/Electron/WebView controls. Also supports double-click (`click_count:2`), right-click (`button:\"right\"`), and `action:\"click\"` to force coordinate click on @ref.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "ref": ["type": "string", "description": "Ref such as a12 / @a12 (from `tree`/`find`) or @v5 (from `perceive`), optional when `pid`, `x`, `y` are given"],
                "capture_id": ["type": "string", "description": "Optional freshness capture_id from `perceive` to reject stale visual clicks"],
                "pid": ["type": "number", "description": "Process id for direct coordinate click (when omitting `ref`)"],
                "window": ["type": "number", "description": "Window index (0-based, default 0) for direct coordinate click"],
                "x": ["type": "number", "description": "Target X coordinate (window-local by default, or screen Quartz when coord_space='screen')"],
                "y": ["type": "number", "description": "Target Y coordinate (window-local by default, or screen Quartz when coord_space='screen')"],
                "coord_space": ["type": "string", "description": "window (default: offset from window top-left) | screen (Quartz global)"],
                "action": ["type": "string", "description": "AXPress (default), click (force silent background mouse click at @ref center), AXConfirm, AXShowMenu, AXIncrement, AXDecrement, AXCancel, AXPick"],
                "button": ["type": "string", "description": "left (default) | right"],
                "click_count": ["type": "number", "description": "1 (default single click) | 2 (double-click) | 3 (triple-click)"],
                "auto_fallback": ["type": "boolean", "description": "If true (default) and AXPress fails, try semantic actions, AXSelected, clickable child/ancestor, and silent coordinate click fallback"],
                "fallback_click": ["type": "boolean", "description": "Allow silent background postToPid click fallback when AX actions fail (default true)"],
                "expect": ["type": "string", "description": "Optional case-insensitive substring expected in target element description; refuses click if mismatched (stale-ref guard)"],
                "delta": ["type": "boolean", "description": "Append compact dual-channel UI delta after click (semantic_ax diff or visual_stream pixel-diff + fast OCR) to avoid extra observe round-trips (default false)"],
            ],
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
                "delta": ["type": "boolean", "description": "Append compact dual-channel UI delta after write (default false)"],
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
                "window": ["type": "number", "description": "Optional window index (kept for cross-platform compatibility with quiet-win; macOS menu bar is app-level)"],
                "click_path": ["type": "string", "description": "Optional '>' separated menu path to invoke, e.g. 'File > Export…'"],
            ],
            "required": ["pid"],
        ],
    ],
    [
        "name": "scroll",
        "description": "Silent background mouse-wheel scrolling, page-turning, and AX scrollbar control — works on WPS Office canvases, PDFs, WebViews, Electron, and custom scroll views WITHOUT needing an AXScrollBar ref. For visual document page-turning in WPS/Preview/PDF, pass `pid` + `direction` ('down'|'up') + `pages` (e.g. 1.0) and optional `(x,y)` inside the document pane; or pass `mode:'page_key'` for strict PageDown/PageUp stepping. Still supports legacy `ref` + `to` (0..1) and `direction:'visible'` (`AXScrollToVisible`).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "ref": ["type": "string", "description": "Optional @aN ref of AXScrollArea, AXScrollBar, or any element (required only for `direction:'visible'` or when omitting `pid`)"],
                "pid": ["type": "number", "description": "Process id from `apps` — lets you send silent wheel/page scrolls to any background window (e.g. WPS Office) without needing an AXScrollBar ref"],
                "window": ["type": "number", "description": "Window index (0-based, default 0) when using `pid`"],
                "direction": ["type": "string", "description": "down (default) | up | left | right | top | bottom | visible (AXScrollToVisible on `ref`)"],
                "pages": ["type": "number", "description": "Page multiplier (e.g. 0.5 = half page, 1.0 = full page; default 0.85 for wheel, 1 for page_key)"],
                "amount": ["type": "number", "description": "Wheel notches (~120px each) or page_key repeat count (cross-platform alias compatible with quiet-win)"],
                "pixels": ["type": "number", "description": "Explicit pixel distance to scroll (overrides `pages` and `amount`, e.g. 500)"],
                "to": ["type": "number", "description": "Target normalized AXScrollBar position between 0.0 and 1.0 (uses AX scrollbar directly)"],
                "axis": ["type": "string", "description": "vertical (default) | horizontal"],
                "mode": ["type": "string", "description": "auto (default: smooth continuous pixel wheel with AX fallback) | wheel (pixel wheel) | wheel_line (discrete line wheel) | ax | uia (alias for ax: AXScrollBar/AXScrollByPage only) | page_key (silent background PageDown/PageUp/Home/End keys for PDF/PPT/WPS strict paging)"],
                "x": ["type": "number", "description": "Optional hover X coordinate inside the target scrollable pane (window-local by default)"],
                "y": ["type": "number", "description": "Optional hover Y coordinate inside the target scrollable pane (window-local by default)"],
                "coord_space": ["type": "string", "description": "window (default) | screen"],
            ],
        ],
    ],
    [
        "name": "drag",
        "description": "Silent background left-button press-and-drag without moving the physical mouse cursor or stealing window focus. Ideal for dragging scrollbar thumbs, sliders, splitters, panning document/design canvases (WPS/Preview/Figma), drag-selecting text, or drag-and-drop. Supports 3 modes: (1) `from_ref` + `to_ref`, (2) `from_ref` + `dx`/`dy`, or (3) `pid` + `from_x`/`from_y`/`to_x`/`to_y` (window-local by default).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "pid": ["type": "number", "description": "Process id from `apps` (required when using coordinate mode without `from_ref`)"],
                "window": ["type": "number", "description": "Window index (0-based, default 0)"],
                "from_ref": ["type": "string", "description": "Optional start element @aN ref"],
                "to_ref": ["type": "string", "description": "Optional end element @aN ref"],
                "dx": ["type": "number", "description": "Optional horizontal drag delta in pixels from start point (e.g. dragging a slider or horizontal scrollbar)"],
                "dy": ["type": "number", "description": "Optional vertical drag delta in pixels from start point (positive = downward, e.g. dragging a scrollbar thumb)"],
                "from_x": ["type": "number", "description": "Start X coordinate (window-local by default, or screen Quartz when coord_space='screen')"],
                "from_y": ["type": "number", "description": "Start Y coordinate (window-local by default, or screen Quartz when coord_space='screen')"],
                "to_x": ["type": "number", "description": "End X coordinate (window-local by default, or screen Quartz when coord_space='screen')"],
                "to_y": ["type": "number", "description": "End Y coordinate (window-local by default, or screen Quartz when coord_space='screen')"],
                "coord_space": ["type": "string", "description": "window (default: offset from window top-left) | screen (Quartz global)"],
                "button": ["type": "string", "description": "left (default) | right"],
                "hold_ms": ["type": "number", "description": "Pause after mouseDown before dragging in ms (default 40; use 150+ for long-press drag)"],
                "duration_ms": ["type": "number", "description": "Total drag travel duration in ms (default 260, range 60-4000)"],
                "steps": ["type": "number", "description": "Number of smooth interpolation steps (default 18, range 6-60)"],
            ],
        ],
    ],
    [
        "name": "shot",
        "description": "Silently capture a single background or virtual-display window (`scope:'window'`, default) or the full primary desktop (`scope:'desktop'`) without raising windows. Registers a `capture_id` and optionally runs local macOS Vision OCR (`ocr:true`) or returns bounding boxes (`ocr_boxes:true`).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "scope": ["type": "string", "description": "window (default: single window by pid) | desktop (full primary display)"],
                "pid": ["type": "number", "description": "Process id from `apps` (required when scope='window')"],
                "window": ["type": "number", "description": "Window index (0-based), default 0"],
                "path": ["type": "string", "description": "Optional PNG output path"],
                "ocr": ["type": "boolean", "description": "If true, runs in-memory macOS Vision OCR on the captured image and returns extracted text directly."],
                "ocr_boxes": ["type": "boolean", "description": "If true, returns OCR text lines annotated with Quartz screen coordinates (@x,y wxh)."],
                "fast_ocr": ["type": "boolean", "description": "Use fast Vision OCR mode when ocr/ocr_boxes is enabled (default true; set false for maximum accuracy)."],
            ],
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
                "show_status": ["type": "boolean", "description": "Show compact floating status capsule with locate, PiP, emergency-stop, and hide buttons (freely draggable, right-click to hide)"],
                "reset_status_position": ["type": "boolean", "description": "Reset the floating status capsule back to its default top-center position (aligns with quiet-win)"],
                "esc_abort": ["type": "boolean", "description": "Enable global passive double-ESC emergency stop while AI is active"],
                "layer_mode": ["type": "string", "description": "window (default: sandwich directly above target window & hide when occluded behind your foreground window) | visible_only | always_top"],
                "idle_timeout": ["type": "number", "description": "Seconds before idle cursor auto-fades out (0.3-30.0)"],
            ],
        ],
    ],
    [
        "name": "control",
        "description": "Manage safety controls: check status, trigger/clear cross-process emergency stop (`abort` / `resume`), manage sensitive-app guard (`allow_app` / `block_app` / `guard_on` / `guard_off`), or manage the high-risk VM isolation gate (`risk_status` / `confirm_risk` / `clear_risk_grants` / `risk_guard_on` / `risk_guard_off`).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "action": ["type": "string", "description": "status (default) | abort | resume | allow_app | block_app | guard_on | guard_off | risk_status | confirm_risk | clear_risk_grants | risk_guard_on | risk_guard_off"],
                "reason": ["type": "string", "description": "Optional reason when action=abort or confirm_risk"],
                "target": ["type": "string", "description": "Bundle ID or app name when action=allow_app or block_app"],
                "decision": ["type": "string", "description": "User decision when action=confirm_risk: host | vm"],
                "scope": ["type": "string", "description": "Risk scope when action=confirm_risk: installer | system_settings | terminal_exec | all"],
                "ttl_minutes": ["type": "number", "description": "Grant validity in minutes for action=confirm_risk (default 60)"],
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

func toolBatch(_ steps: [[String: Any]], stopOnError: Bool, stepDelayMs: Int, defaultPid: pid_t = 0, defaultWindow: Int = 0, finalDelta: Bool = true) -> String {
    guard !steps.isEmpty else { return "ERROR: steps array is empty" }
    guard steps.count <= 50 else { return "ERROR: max 50 steps per batch call (got \(steps.count))" }

    let t0 = CFAbsoluteTimeGetCurrent()
    var vars: [String: String] = [:]
    var lines: [String] = []
    var okCount = 0
    var failCount = 0
    var lastActivePid: pid_t = defaultPid
    var lastActiveWin: Int = defaultWindow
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

    var executedSteps = 0
    func runSteps(_ list: [[String: Any]], prefix: String = "", depth: Int = 0) -> Bool {
        if depth > 3 {
            lines.append("[\(prefix)] ERROR: if_found nesting exceeded max depth 3")
            failCount += 1
            return false
        }
        for (i, step) in list.enumerated() {
            executedSteps += 1
            let tag = prefix.isEmpty ? "\(i + 1)/\(list.count)" : "\(prefix).\(i + 1)"
            if executedSteps > 80 {
                lines.append("[\(tag)] ERROR: batch exceeded max 80 executed steps")
                failCount += 1
                return false
            }
            if let err = SafetyControl.shared.abortErrorIfActive() {
                lines.append("[\(tag)] ABORTED: \(err)")
                failCount += 1
                return false
            }
            let op = ((step["op"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let stepHint = "步骤 \(tag) · \(op)"
            var statusCmd: [String: Any] = ["cmd": "status_bar", "text": "AI 批处理 · \(stepHint)", "state": "active", "hold": 3.5]
            let curPid = stepPid(step)
            if curPid > 0 {
                lastActivePid = curPid
                lastActiveWin = stepWin(step)
                statusCmd["pid"] = Int(curPid)
                statusCmd["app"] = appName(curPid)
            }
            _ = CursorBridge.shared.command(statusCmd, autoStart: false)

            if op == "if_found" {
                let pid = stepPid(step)
                let win = stepWin(step)
                let q = (step["query"] as? String) ?? (step["text"] as? String) ?? ""
                let role = (step["role"] as? String) ?? ""
                let useOCR = (step["ocr"] as? Bool) ?? false
                var matched = false
                if pid > 0 {
                    if !useOCR && AXIsProcessTrusted() {
                        let f = findMatchesInWindow(pid, window: win, query: q, role: role, actionable: false, limit: 1, maxNodes: 1200, depth: 18, reset: false, visibleOnly: true)
                        matched = !f.matches.isEmpty
                    }
                    if !matched && (useOCR || !AXIsProcessTrusted()) && !q.isEmpty {
                        let ocrRes = ocrFindMatches(pid, windowIdx: win, query: q, matchIndex: 0, resolveAX: false, highlight: false, limit: 1, fast: true)
                        matched = !ocrRes.lines.isEmpty
                    }
                }
                let branch = matched ? ((step["then"] as? [[String: Any]]) ?? []) : ((step["else"] as? [[String: Any]]) ?? [])
                okCount += 1
                lines.append("[\(tag)] if_found(\(q)): \(matched ? "THEN" : "ELSE") (\(branch.count) substeps)")
                if !branch.isEmpty {
                    let okBranch = runSteps(branch, prefix: tag, depth: depth + 1)
                    if !okBranch && stopOnError { return false }
                }
                continue
            }

            let res: String
            switch op {
        case "press":
            let ref = resolveVarRef((step["ref"] as? String) ?? "")
            let pid = stepPid(step)
            let win = stepWin(step)
            let act = (step["action"] as? String) ?? ""
            let fb = (step["auto_fallback"] as? Bool) ?? true
            let fbClick = (step["fallback_click"] as? Bool) ?? true
            let exp = (step["expect"] as? String) ?? ""
            let x = (step["x"] as? NSNumber)?.doubleValue
            let y = (step["y"] as? NSNumber)?.doubleValue
            let cs = (step["coord_space"] as? String) ?? "window"
            let btn = (step["button"] as? String) ?? "left"
            let clicks = (step["click_count"] as? NSNumber)?.intValue ?? 1
            res = toolPress(ref, action: act, autoFallback: fb, expect: exp, pid: pid, window: win, x: x, y: y, coordSpace: cs, button: btn, clickCount: clicks, fallbackClick: fbClick)
        case "set":
            let ref = resolveVarRef((step["ref"] as? String) ?? "")
            let txt = (step["text"] as? String) ?? ""
            let fb = (step["auto_fallback"] as? Bool) ?? true
            let exp = (step["expect"] as? String) ?? ""
            let strict = (step["strict_verify"] as? Bool) ?? false
            res = toolSet(ref, text: txt, autoFallback: fb, expect: exp, strictVerify: strict)
        case "scroll":
            let ref = resolveVarRef((step["ref"] as? String) ?? "")
            let pid = stepPid(step)
            let win = stepWin(step)
            let to = (step["to"] as? NSNumber)?.doubleValue
            let dir = (step["direction"] as? String) ?? ""
            let axis = (step["axis"] as? String) ?? "vertical"
            let mode = (step["mode"] as? String) ?? "auto"
            let pages = (step["pages"] as? NSNumber)?.doubleValue
            let amount = (step["amount"] as? NSNumber)?.doubleValue
            let pixels = (step["pixels"] as? NSNumber)?.intValue
            let x = (step["x"] as? NSNumber)?.doubleValue
            let y = (step["y"] as? NSNumber)?.doubleValue
            let cs = (step["coord_space"] as? String) ?? "window"
            res = toolScroll(ref, to: to, direction: dir, axis: axis, pid: pid, window: win, mode: mode, pages: pages, amount: amount, pixels: pixels, x: x, y: y, coordSpace: cs)
        case "drag":
            let pid = stepPid(step)
            let win = stepWin(step)
            let fromRef = resolveVarRef((step["from_ref"] as? String) ?? "")
            let toRef = resolveVarRef((step["to_ref"] as? String) ?? "")
            let fromX = (step["from_x"] as? NSNumber)?.doubleValue
            let fromY = (step["from_y"] as? NSNumber)?.doubleValue
            let toX = (step["to_x"] as? NSNumber)?.doubleValue
            let toY = (step["to_y"] as? NSNumber)?.doubleValue
            let dx = (step["dx"] as? NSNumber)?.doubleValue
            let dy = (step["dy"] as? NSNumber)?.doubleValue
            let cs = (step["coord_space"] as? String) ?? "window"
            let btn = (step["button"] as? String) ?? "left"
            let holdMs = (step["hold_ms"] as? NSNumber)?.intValue ?? 40
            let durMs = (step["duration_ms"] as? NSNumber)?.intValue ?? 260
            let nSteps = (step["steps"] as? NSNumber)?.intValue ?? 18
            res = toolDrag(pid: pid, window: win, fromRef: fromRef, toRef: toRef, fromX: fromX, fromY: fromY, toX: toX, toY: toY, dx: dx, dy: dy, coordSpace: cs, button: btn, holdMs: holdMs, durationMs: durMs, steps: nSteps)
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
        case "wait_change":
            let pid = stepPid(step)
            guard pid > 0 else { res = "ERROR: pid is required for wait_change"; break }
            let win = stepWin(step)
            let timeoutMs = (step["timeout_ms"] as? NSNumber)?.intValue ?? 2500
            let minRatio = (step["min_change_ratio"] as? NSNumber)?.doubleValue ?? 0.015
            let settleMs = (step["settle_quiet_ms"] as? NSNumber)?.intValue ?? 120
            let w = FastFrameCache.shared.waitForVisualChange(pid: pid, windowIdx: win, timeoutMs: timeoutMs, minChangeRatio: minRatio, settleQuietMs: settleMs)
            if let err = w.error {
                res = err
            } else if w.changed {
                res = "ok: visual changed \(String(format: "%.1f%%", w.changedRatio * 100.0)) and settled in \(w.elapsedMs)ms"
            } else {
                res = "ok: no visual change above \(String(format: "%.1f%%", minRatio * 100.0)) within \(w.elapsedMs)ms"
            }
        case "wait_text":
            let pid = stepPid(step)
            guard pid > 0 else { res = "ERROR: pid is required for wait_text"; break }
            let win = stepWin(step)
            let needle = ((step["text"] as? String) ?? (step["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !needle.isEmpty else { res = "ERROR: text/query is required for wait_text"; break }
            let absent = (step["absent"] as? Bool) ?? false
            let timeoutMs = max(200, min((step["timeout_ms"] as? NSNumber)?.intValue ?? 5000, 30_000))
            let useFastOCR = (step["fast"] as? Bool) ?? true
            let deadline = CFAbsoluteTimeGetCurrent() + Double(timeoutMs) / 1000.0
            let wt0 = CFAbsoluteTimeGetCurrent()
            var matched = false
            var channel = "semantic_ax"
            var aborted: String? = nil
            while CFAbsoluteTimeGetCurrent() < deadline {
                if let err = SafetyControl.shared.abortErrorIfActive() { aborted = err; break }
                var foundNow = false
                if AXIsProcessTrusted() {
                    let f = findMatchesInWindow(pid, window: win, query: needle, role: "", actionable: false, limit: 1, maxNodes: 900, depth: 16, reset: false, visibleOnly: true)
                    if !f.matches.isEmpty { foundNow = true; channel = "semantic_ax" }
                }
                if !foundNow {
                    let ocrRes = ocrFindMatches(pid, windowIdx: win, query: needle, matchIndex: 0, resolveAX: false, highlight: false, limit: 1, fast: useFastOCR)
                    if !ocrRes.lines.isEmpty { foundNow = true; channel = "visual_ocr" }
                }
                if absent ? !foundNow : foundNow {
                    matched = true
                    break
                }
                usleep(90_000)
            }
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - wt0) * 1000)
            if let a = aborted {
                res = a
            } else if matched {
                res = "ok: wait_text '\(needle)' \(absent ? "disappeared" : "appeared") via \(channel) in \(elapsed)ms"
            } else {
                res = "ERROR: wait_text timeout (\(timeoutMs)ms) waiting for \(absent ? "absence of " : "")'\(needle)'"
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
                let rawAs = ((step["as"] as? String) ?? (step["save_as"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "$", with: "")
                if !rawAs.isEmpty {
                    vars[rawAs] = boundRef
                    res = "ok: found \(boundRef) -> $\(rawAs) (\(first.desc))"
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
            let matchIdx = (step["match_index"] as? NSNumber)?.intValue ?? 0
            let resolveAX = (step["resolve_ax"] as? Bool) ?? true
            let highlight = (step["highlight"] as? Bool) ?? true
            let fastOCR = (step["fast"] as? Bool) ?? true
            let ocrRes = ocrFindMatches(pid, windowIdx: win, query: q, matchIndex: matchIdx, resolveAX: resolveAX, highlight: highlight, limit: max(5, matchIdx + 1), fast: fastOCR)
            if let err = ocrRes.error {
                res = err
            } else if let firstRef = ocrRes.firstRef {
                let rawAs = ((step["as"] as? String) ?? (step["save_as"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "$", with: "")
                if !rawAs.isEmpty {
                    vars[rawAs] = firstRef
                    res = "ok: ocr_find matched \(firstRef) -> $\(rawAs) (\(ocrRes.summaryLine))"
                } else {
                    res = "ok: ocr_find matched \(firstRef) (\(ocrRes.summaryLine))"
                }
            } else if !ocrRes.lines.isEmpty {
                res = "ok: ocr_find located text (no actionable AX ref): \(ocrRes.summaryLine)"
            } else {
                res = "ERROR: ocr_find matched 0 items for query='\(q)' (total_ocr_boxes=\(ocrRes.totalBoxes))"
            }
        case "shot":
            let scope = ((step["scope"] as? String) ?? "window").lowercased()
            let path = step["path"] as? String
            let ocr = (step["ocr"] as? Bool) ?? false
            let ocrBoxes = (step["ocr_boxes"] as? Bool) ?? false
            if scope == "desktop" {
                res = toolShotDesktop(path: path, ocr: ocr, ocrBoxes: ocrBoxes)
            } else {
                let pid = stepPid(step)
                guard pid > 0 else { res = "ERROR: pid is required for shot (pass step.pid or top-level batch.pid)"; break }
                let win = stepWin(step)
                res = toolShot(pid, windowIdx: win, path: path, ocr: ocr, ocrBoxes: ocrBoxes)
            }
        case "key", "press_key", "hotkey":
            let ref = resolveVarRef((step["ref"] as? String) ?? "")
            let pid = stepPid(step)
            let win = stepWin(step)
            let key = (step["key"] as? String) ?? ""
            let hotkey = (step["hotkey"] as? String) ?? ""
            let mods = (step["modifiers"] as? [String]) ?? []
            let txt = (step["text"] as? String) ?? ""
            let cnt = (step["count"] as? NSNumber)?.intValue ?? 1
            let hold = (step["hold_ms"] as? NSNumber)?.intValue ?? 20
            res = toolKey(pid: pid, windowIdx: win, ref: ref, key: key, hotkey: hotkey, modifiers: mods, text: txt, count: cnt, holdMs: hold)
        case "hover", "move_cursor":
            let ref = resolveVarRef((step["ref"] as? String) ?? "")
            let pid = stepPid(step)
            let win = stepWin(step)
            let x = (step["x"] as? NSNumber)?.doubleValue
            let y = (step["y"] as? NSNumber)?.doubleValue
            let cs = (step["coord_space"] as? String) ?? "window"
            let rev = (step["reveal_alternate_ui"] as? Bool) ?? true
            let dwell = (step["dwell_ms"] as? NSNumber)?.intValue ?? 120
            res = toolHover(ref: ref, pid: pid, windowIdx: win, x: x, y: y, coordSpace: cs, revealAlternateUI: rev, dwellMs: dwell)
        case "clipboard":
            res = toolClipboard(step)
        case "observe", "get_window_state":
            let pid = stepPid(step)
            guard pid > 0 else { res = "ERROR: pid is required for observe"; break }
            let win = stepWin(step)
            res = toolObserve(
                pid: pid,
                windowIdx: win,
                includeScreenshot: (step["include_screenshot"] as? Bool) ?? true,
                includeOCR: (step["include_ocr"] as? Bool) ?? false,
                limit: (step["limit"] as? NSNumber)?.intValue ?? 160,
                depth: (step["depth"] as? NSNumber)?.intValue ?? 10,
                bounds: (step["bounds"] as? Bool) ?? true,
                path: step["path"] as? String
            )
        case "perceive", "parse_visual_regions":
            let pid = stepPid(step)
            let win = stepWin(step)
            res = toolPerceive(
                pid: pid,
                windowIdx: win,
                scope: (step["scope"] as? String) ?? "window",
                includeIcons: (step["include_icons"] as? Bool) ?? true,
                includeAX: (step["include_ax"] as? Bool) ?? true,
                annotate: (step["annotate"] as? Bool) ?? true,
                maxRegions: (step["max_regions"] as? NSNumber)?.intValue ?? 60,
                backend: (step["backend"] as? String) ?? "native",
                endpointOverride: (step["endpoint"] as? String) ?? "",
                outputPath: step["path"] as? String,
                fast: (step["fast"] as? Bool) ?? false
            )
        default:
            res = "ERROR: unknown batch op '\(op)'"
        }

            let failed = res.hasPrefix("ERROR")
            if failed { failCount += 1 } else { okCount += 1 }
            lines.append("[\(tag)] \(op): \(oneLine(res))")

            if failed && stopOnError { return false }
            if i + 1 < list.count && op != "wait" && op != "wait_change" && op != "wait_text" {
                let nextOp = ((list[i + 1]["op"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let extraRenderMs = (op == "scroll" && (nextOp == "scroll" || nextOp == "shot" || nextOp == "ocr_find")) ? 90 : 0
                let effectiveDelay = max(delay, extraRenderMs)
                if effectiveDelay > 0 {
                    if let abortErr = interruptibleSleep(ms: effectiveDelay) {
                        lines.append("[\(tag)] ABORTED: \(abortErr)")
                        failCount += 1
                        return false
                    }
                }
            }
        }
        return true
    }

    _ = runSteps(steps)

    let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    let summary = "batch complete: ok=\(okCount) failed=\(failCount) total=\(steps.count) elapsed=\(elapsedMs)ms"
    if failCount > 0 && stopOnError {
        return "ERROR: \(summary)\n" + lines.joined(separator: "\n")
    }
    var out = summary + "\n" + lines.joined(separator: "\n")
    if finalDelta && lastActivePid > 0 {
        let deltaStr = DualChannelDeltaEngine.shared.formatDelta(pid: lastActivePid, windowIdx: lastActiveWin)
        if !deltaStr.isEmpty {
            out += "\n\n" + deltaStr
        }
    }
    return out
}

func resolve(_ ref: String) -> AXUIElement? {
    let r = ref.hasPrefix("@") ? String(ref.dropFirst()) : ref
    return refEls[r]
}

func resolveWindowFrameForWid(_ pid: pid_t, wid: CGWindowID, fallbackWindowIdx: Int = 0) -> (wid: CGWindowID, frame: CGRect?) {
    if wid > 0 {
        let cgWins = cgWindowsForPid(pid)
        if let hit = cgWins.first(where: { ($0[kCGWindowNumber as String] as? Int ?? 0) == Int(wid) }) {
            let b = cgWindowBounds(hit)
            if b.width > 20 && b.height > 20 { return (wid, b) }
        }
    }
    return resolveWindowIdAndFrame(pid, windowIdx: fallbackWindowIdx)
}

func mapCoordToGlobal(x: Double, y: Double, coordSpace: String, winFrame: CGRect?) -> CGPoint {
    let cs = coordSpace.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if cs == "screen" || cs == "global" {
        return CGPoint(x: x, y: y)
    }
    if let wf = winFrame {
        return CGPoint(x: wf.origin.x + CGFloat(x), y: wf.origin.y + CGFloat(y))
    }
    return CGPoint(x: x, y: y)
}

func toolPress(
    _ ref: String,
    action: String,
    autoFallback: Bool = true,
    expect: String = "",
    pid: pid_t = 0,
    window: Int = 0,
    x: Double? = nil,
    y: Double? = nil,
    coordSpace: String = "window",
    button: String = "left",
    clickCount: Int = 1,
    fallbackClick: Bool = true,
    captureId: String = ""
) -> String {
    if let err = SafetyControl.shared.abortErrorIfActive() { return err }
    let reqAction = action.trimmingCharacters(in: .whitespacesAndNewlines)
    if reqAction == "AXRaise" {
        return "ERROR: AXRaise is blocked by silent-mode policy (never raise windows)"
    }
    let cgBtn: CGMouseButton = button.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("r") ? .right : .left
    let clicks = max(1, min(3, clickCount))

    // Path A: Direct background coordinate click (no @ref required — ideal for WPS canvas / OCR boxes / custom widgets)
    let trimmedRef = ref.trimmingCharacters(in: .whitespacesAndNewlines)
    if let cx = x, let cy = y, trimmedRef.isEmpty {
        guard pid > 0 else { return "ERROR: pid is required for coordinate press (pass `pid` + `x` + `y`, or pass `ref`)" }
        if let err = SafetyControl.shared.sensitiveBlockError(pid: pid) { return err }
        if let err = RiskIsolationGuard.shared.checkMutatingAction(pid: pid, action: "press") { return err }
        let winInfo = resolveWindowIdAndFrame(pid, windowIdx: window)
        guard winInfo.wid > 0, let wf = winInfo.frame else {
            return "ERROR: could not resolve target window for pid \(pid) window \(window)"
        }
        let globalPt = mapCoordToGlobal(x: cx, y: cy, coordSpace: coordSpace, winFrame: wf)
        let clickBox = CGRect(x: globalPt.x - 10, y: globalPt.y - 10, width: 20, height: 20)
        let btnLabel = (cgBtn == .right) ? "右键" : (clicks >= 2 ? "\(clicks)连击" : "静默点击")
        CursorBridge.shared.emit(kind: "press", rect: clickBox, point: globalPt, label: "\(btnLabel) @\(Int(globalPt.x)),\(Int(globalPt.y))", app: appName(pid), pid: pid, wid: winInfo.wid, winRect: wf)
        QuietBackgroundDispatcher.shared.postSilentClick(pid: pid, windowId: winInfo.wid, windowOrigin: wf.origin, globalPoint: globalPt, button: cgBtn, clickCount: clicks)
        return "ok: silent background \(cgBtn == .right ? "right-" : "")click(\(clicks)x) at (\(Int(globalPt.x)),\(Int(globalPt.y))) on \(appName(pid)) wid=\(winInfo.wid)"
    }

    // Path A2: Visual @vN region click from `perceive`
    if trimmedRef.hasPrefix("@v") || (trimmedRef.hasPrefix("v") && Int(trimmedRef.dropFirst()) != nil) {
        if let visRes = pressVisualRegion(trimmedRef, captureId: captureId, button: cgBtn, clickCount: clicks, forceCoord: reqAction.lowercased() == "click") {
            return visRes
        }
        return "ERROR: unknown visual ref \(trimmedRef) — call `perceive` first"
    }

    if let err = SafetyControl.shared.sensitiveBlockError(ref: ref) { return err }
    if let rp = refPids[ref.replacingOccurrences(of: "@", with: "")], rp > 0,
       let err = RiskIsolationGuard.shared.checkMutatingAction(pid: rp, action: "press") { return err }
    guard let el = resolve(ref) else { return "ERROR: unknown ref \(ref) - call `tree` or `find` first (or pass `pid`, `x`, `y`)" }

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

    let ownerPid = refPids[cleanRef] ?? pid
    let storedWid = refWids[cleanRef] ?? 0
    let winInfo: (wid: CGWindowID, frame: CGRect?) = ownerPid > 0 ? resolveWindowFrameForWid(ownerPid, wid: storedWid, fallbackWindowIdx: window) : (wid: storedWid, frame: nil)
    let ownerWid = winInfo.wid > 0 ? winInfo.wid : storedWid
    let winFrame = winInfo.frame
    let ownerApp = ownerPid > 0 ? appName(ownerPid) : ""

    // Auto-reveal offscreen elements before clicking (prevents silent no-ops on virtualized/scrolled lists)
    var available = axActions(el).filter { $0 != "AXRaise" }
    var geom = axElementGeometry(el)
    if isElementOffscreen(geom, winFrame: winFrame), available.contains("AXScrollToVisible") {
        _ = AXUIElementPerformAction(el, "AXScrollToVisible" as CFString)
        usleep(45_000)
        geom = axElementGeometry(el)
        available = axActions(el).filter { $0 != "AXRaise" }
    }
    let frame = (!geom.collapsed ? geom.frame : nil) ?? axFrame(el)

    // Dynamic titlebar / traffic-light exclusion guard (handles native 32pt, Electron 44pt, WeChat 4.x 56pt)
    func isPointInForbiddenTitlebar(pid: pid_t, winFrame wf: CGRect, pt: CGPoint) -> Bool {
        let relY = pt.y - wf.origin.y
        if relY < 0 { return false }
        let appEl = axApp(pid)
        var dynHeight: CGFloat = 0
        if let win = axWindows(appEl).first(where: { w in
            guard let f = axFrame(w) else { return false }
            return abs(f.origin.x - wf.origin.x) < 12 && abs(f.origin.y - wf.origin.y) < 12
        }) {
            for attr in [kAXCloseButtonAttribute, kAXMinimizeButtonAttribute, kAXFullScreenButtonAttribute] {
                if let raw = axCopy(win, attr as String) {
                    let btnEl = unsafeBitCast(raw, to: AXUIElement.self)
                    if let bf = axFrame(btnEl), bf.width > 4, bf.height > 4 {
                        if bf.insetBy(dx: -8, dy: -8).contains(pt) {
                            return true
                        }
                        let symH = (bf.maxY - wf.origin.y) + max(0, bf.minY - wf.origin.y)
                        if symH > dynHeight && symH <= 72 {
                            dynHeight = symH
                        }
                    }
                }
            }
        }
        let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        let fallbackH: CGFloat
        if bundle == "com.tencent.xinWeChat" || bundle.localizedCaseInsensitiveContains("wechat") {
            fallbackH = 56
        } else if bundle.localizedCaseInsensitiveContains("chrome")
            || bundle.localizedCaseInsensitiveContains("edge")
            || bundle.localizedCaseInsensitiveContains("electron")
            || bundle.localizedCaseInsensitiveContains("vscode") {
            fallbackH = 44
        } else {
            fallbackH = 32
        }
        let guardH = max(dynHeight, fallbackH)
        if relY < guardH {
            // Allow if AX hit-test explicitly lands on a real interactive control (e.g. search bar / button)
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(appEl, Float(pt.x), Float(pt.y), &hit) == .success, let h = hit {
                let role = axString(h, kAXRoleAttribute as String) ?? ""
                let sub = axString(h, kAXSubroleAttribute as String) ?? ""
                if sub == "AXCloseButton" || sub == "AXMinimizeButton" || sub == "AXFullScreenButton" || sub == "AXZoomButton" {
                    return true
                }
                if role == "AXTextField" || role == "AXSearchField" || role == "AXButton" || role == "AXRadioButton" || role == "AXTab" {
                    return false
                }
            }
            return true
        }
        return false
    }

    // Helper: safe window-targeted background click at @ref center (guards traffic lights & custom titlebar drag strip)
    func tryBackgroundCoordClick(explicit: Bool) -> String? {
        guard ownerPid > 0, ownerWid > 0, let wf = winFrame, let f = frame, f.width > 1, f.height > 1 else { return nil }
        let center = CGPoint(x: f.midX, y: f.midY)
        if !explicit && isPointInForbiddenTitlebar(pid: ownerPid, winFrame: wf, pt: center) {
            return nil
        }
        QuietBackgroundDispatcher.shared.postSilentClick(pid: ownerPid, windowId: ownerWid, windowOrigin: wf.origin, globalPoint: center, button: cgBtn, clickCount: clicks)
        return "ok: silent background \(cgBtn == .right ? "right-" : "")click(\(clicks)x) on \(ref) @(\(Int(center.x)),\(Int(center.y))) -> \(shortDesc)"
    }

    // Explicit coordinate click on @ref (`action:"click"`, double/triple-click, or right-click)
    if reqAction.lowercased() == "click" || clicks >= 2 || cgBtn == .right {
        let lbl = cgBtn == .right ? "右键 · \(shortDesc)" : (clicks >= 2 ? "\(clicks)连击 · \(shortDesc)" : "点击 · \(shortDesc)")
        CursorBridge.shared.emit(kind: "press", rect: frame, label: lbl, app: ownerApp, pid: ownerPid, wid: ownerWid, winRect: winFrame)
        if let msg = tryBackgroundCoordClick(explicit: true) {
            return msg
        }
        return "ERROR: could not perform background click on \(ref) (missing live bounds or window)"
    }

    // Always default to AXPress — NEVER silently substitute AXShowMenu when action is omitted!
    let primaryAct = reqAction.isEmpty ? (kAXPressAction as String) : reqAction
    CursorBridge.shared.emit(kind: "press", rect: frame, label: "\(primaryAct) · \(shortDesc)", app: ownerApp, pid: ownerPid, wid: ownerWid, winRect: winFrame)

    let axFocusGuard = QuietDesktopFocusGuard.begin(targetPid: ownerPid, reason: "quiet_mac_ax_press", waitTypingPause: false, shieldMs: 1800)

    let e = AXUIElementPerformAction(el, primaryAct as CFString)
    if e == .success {
        axFocusGuard.finish(settleMs: 140)
        return "ok: \(primaryAct) on \(ref) -> \(shortDesc)"
    }
    guard autoFallback && reqAction.isEmpty else {
        axFocusGuard.finish(settleMs: 0)
        return "ERROR: \(primaryAct) failed (\(e.rawValue)); available actions: \(available.joined(separator: ", "))"
    }

    // Fallback 1: List/Table/Tab/Radio items often respond to AXSelected instead of AXPress
    let elRole = axString(el, kAXRoleAttribute as String) ?? ""
    if ["AXRow", "AXCell", "AXTab", "AXRadioButton"].contains(elRole) {
        if AXUIElementSetAttributeValue(el, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
            axFocusGuard.finish(settleMs: 140)
            return "ok: AXSelected=true (fallback) on \(ref) -> \(shortDesc)"
        }
    }

    // Fallback 2: Click-like semantic actions ONLY (never AXShowMenu or AXIncrement)
    for alt in ["AXConfirm", "AXPick", "AXOpen"] {
        if alt != primaryAct && available.contains(alt) {
            if AXUIElementPerformAction(el, alt as CFString) == .success {
                axFocusGuard.finish(settleMs: 180)
                return "ok: \(alt) (fallback action) on \(ref) -> \(shortDesc)"
            }
        }
    }

    // Fallback 3: Clickable direct child (common when wrapper group holds an AXButton/AXLink)
    for child in axChildren(el) {
        let cActs = axActions(child).filter { $0 != "AXRaise" }
        for cand in ["AXPress", "AXConfirm", "AXPick"] where cActs.contains(cand) {
            if AXUIElementPerformAction(child, cand as CFString) == .success {
                axFocusGuard.finish(settleMs: 140)
                return "ok: \(cand) via child \(describe(child).text) of \(ref)"
            }
        }
    }

    // Fallback 4: Clickable ancestor up to 3 hops (common when StaticText/Image is inside custom button)
    var cur = el
    for hop in 1...3 {
        guard let parent = axParent(cur) else { break }
        let pRole = axString(parent, kAXRoleAttribute as String) ?? ""
        if pRole == (kAXWindowRole as String) || pRole == (kAXApplicationRole as String) { break }
        let pActs = axActions(parent).filter { $0 != "AXRaise" }
        for cand in ["AXPress", "AXConfirm", "AXPick"] where pActs.contains(cand) {
            if AXUIElementPerformAction(parent, cand as CFString) == .success {
                axFocusGuard.finish(settleMs: 140)
                return "ok: \(cand) via parent[\(hop)] \(describe(parent).text) of \(ref)"
            }
        }
        cur = parent
    }

    // Fallback 5: Silent process-directed background click (handles Qt/WeChat/WPS/Electron/WebArea widgets lacking AXPress)
    if fallbackClick, let msg = tryBackgroundCoordClick(explicit: false) {
        axFocusGuard.finish(settleMs: 0) // postSilentClick already ran its own 240ms guard
        return msg + " (postToPid fallback)"
    }

    axFocusGuard.finish(settleMs: 0)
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
    if let rp = refPids[ref.replacingOccurrences(of: "@", with: "")], rp > 0,
       let err = RiskIsolationGuard.shared.checkMutatingAction(pid: rp, action: "set", textPayload: text) { return err }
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

    let setFocusGuard = QuietDesktopFocusGuard.begin(targetPid: ownerPid, reason: "quiet_mac_set", waitTypingPause: false, shieldMs: 1800)
    defer { setFocusGuard.finish(settleMs: 100) }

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
    if !trimmedCheck.isEmpty, let err = RiskIsolationGuard.shared.checkMutatingAction(pid: pid, action: "menu:\(trimmedCheck)") { return err }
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
    let focusGuard = QuietDesktopFocusGuard.begin(targetPid: pid, reason: "quiet_mac_menu", waitTypingPause: false, shieldMs: 2200)
    defer { focusGuard.finish(settleMs: 220) }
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

func toolScroll(
    _ ref: String,
    to: Double?,
    direction: String,
    axis: String = "vertical",
    pid: pid_t = 0,
    window: Int = 0,
    mode: String = "auto",
    pages: Double? = nil,
    amount: Double? = nil,
    pixels: Int? = nil,
    x: Double? = nil,
    y: Double? = nil,
    coordSpace: String = "window"
) -> String {
    if let err = SafetyControl.shared.abortErrorIfActive() { return err }
    let trimmedRef = ref.trimmingCharacters(in: .whitespacesAndNewlines)
    let el = trimmedRef.isEmpty ? nil : resolve(trimmedRef)
    if !trimmedRef.isEmpty && el == nil {
        return "ERROR: unknown ref \(ref) - call `tree` or `find` first (or omit `ref` and pass `pid`)"
    }

    let cleanRef = trimmedRef.replacingOccurrences(of: "@", with: "")
    let ownerPid = (!cleanRef.isEmpty ? (refPids[cleanRef] ?? 0) : 0) > 0 ? (refPids[cleanRef] ?? 0) : pid
    guard ownerPid > 0 else {
        return "ERROR: pass `pid` (e.g. for WPS/PDF/canvas wheel scrolling) or a valid `ref`"
    }
    if !trimmedRef.isEmpty {
        if let err = SafetyControl.shared.sensitiveBlockError(ref: trimmedRef) { return err }
    } else {
        if let err = SafetyControl.shared.sensitiveBlockError(pid: ownerPid) { return err }
    }

    let storedWid = !cleanRef.isEmpty ? (refWids[cleanRef] ?? 0) : 0
    let winInfo = resolveWindowFrameForWid(ownerPid, wid: storedWid, fallbackWindowIdx: window)
    let ownerWid = winInfo.wid > 0 ? winInfo.wid : storedWid
    let winFrame = winInfo.frame
    let ownerApp = appName(ownerPid)

    var dirLower = direction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let rawMode = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let modeLower = (rawMode == "uia") ? "ax" : rawMode
    let horizontal = axis.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("h") || dirLower == "left" || dirLower == "right"
    if dirLower.isEmpty && to == nil {
        dirLower = horizontal ? "right" : "down"
    }

    // 1. AXScrollToVisible directly on any target element
    if dirLower == "visible" {
        guard let targetEl = el else { return "ERROR: `ref` is required when direction='visible'" }
        CursorBridge.shared.emit(kind: "scroll", rect: axFrame(targetEl), wheelDir: "down", label: "滚动至可见 · \(ref)", app: ownerApp, pid: ownerPid, wid: ownerWid, winRect: winFrame)
        let rc = AXUIElementPerformAction(targetEl, "AXScrollToVisible" as CFString)
        if rc == .success {
            return "ok: scrolled \(ref) into view via AXScrollToVisible"
        }
        return "ERROR: AXScrollToVisible failed (\(rc.rawValue)) on \(ref)"
    }

    // Helper: legacy AXScrollBar / AXScrollByPage adjustment
    func tryAXScroll(targetEl: AXUIElement) -> String? {
        if let bar = findScrollBar(targetEl, horizontal: horizontal) {
            let cur = (axCopy(bar, kAXValueAttribute as String) as? NSNumber)?.doubleValue ?? 0.0
            let next: Double
            if let target = to {
                next = max(0.0, min(1.0, target))
            } else {
                let step = max(0.05, min(0.95, (pages ?? 0.25) * 0.25))
                switch dirLower {
                case "top", "left": next = (dirLower == "top") ? 0.0 : max(0.0, cur - step)
                case "bottom", "right": next = (dirLower == "bottom") ? 1.0 : min(1.0, cur + step)
                case "up": next = max(0.0, cur - step)
                default: next = min(1.0, cur + step)
                }
            }
            let frame = axFrame(targetEl) ?? axFrame(bar)
            CursorBridge.shared.emit(kind: "scroll", rect: frame, wheelDir: dirLower, label: "滚动 \(Int(cur * 100))%→\(Int(next * 100))%", app: ownerApp, pid: ownerPid, wid: ownerWid, winRect: winFrame)
            let rc = AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next))
            if rc == .success {
                return String(format: "ok: scrolled %@ silently %.2f -> %.2f (AXScrollBar)", trimmedRef.isEmpty ? ownerApp : ref, cur, next)
            }
            let fallbackAct = (next >= cur) ? "AXIncrement" : "AXDecrement"
            if AXUIElementPerformAction(bar, fallbackAct as CFString) == .success {
                return "ok: scrolled \(trimmedRef.isEmpty ? ownerApp : ref) via \(fallbackAct) fallback"
            }
        }
        // Try page-scroll actions on AXScrollArea itself
        let pageAct: String? = {
            switch dirLower {
            case "down": return "AXScrollDownByPage"
            case "up": return "AXScrollUpByPage"
            case "left": return "AXScrollLeftByPage"
            case "right": return "AXScrollRightByPage"
            default: return nil
            }
        }()
        if let pa = pageAct, axActions(targetEl).contains(pa) {
            CursorBridge.shared.emit(kind: "scroll", rect: axFrame(targetEl), wheelDir: dirLower, label: "翻页 · \(dirLower)", app: ownerApp, pid: ownerPid, wid: ownerWid, winRect: winFrame)
            if AXUIElementPerformAction(targetEl, pa as CFString) == .success {
                return "ok: scrolled \(trimmedRef.isEmpty ? ownerApp : ref) via \(pa)"
            }
        }
        return nil
    }

    // 2. Explicit normalized position `to` (0..1) or `mode == "ax"` -> AX scrollbar path
    if to != nil || modeLower == "ax" {
        if let targetEl = el, let msg = tryAXScroll(targetEl: targetEl) {
            return msg
        }
        if modeLower == "ax" || to != nil {
            return "ERROR: no writable \(horizontal ? "horizontal" : "vertical") AXScrollBar found (omit `to` or use `mode:'wheel'` for WPS/PDF/custom canvases)"
        }
    }

    // Resolve hover point inside target window/pane
    let hoverPt: CGPoint
    if let cx = x, let cy = y {
        hoverPt = mapCoordToGlobal(x: cx, y: cy, coordSpace: coordSpace, winFrame: winFrame)
    } else if let targetEl = el, let ef = axFrame(targetEl), ef.width > 40, ef.height > 40 {
        hoverPt = CGPoint(x: ef.midX, y: ef.midY)
    } else if let wf = winFrame {
        // Safe document body center (below typical titlebar / ribbon)
        hoverPt = CGPoint(x: wf.origin.x + wf.width * 0.5, y: wf.origin.y + max(72.0, wf.height * 0.54))
    } else {
        return "ERROR: could not resolve window bounds for pid \(ownerPid)"
    }

    // 3. Explicit `mode == "page_key"` -> silent background PageDown/PageUp/Home/End keys (strict WPS PDF/PPT paging)
    if modeLower == "page_key" {
        let keyCode: CGKeyCode
        let keyLabel: String
        switch dirLower {
        case "up": keyCode = 0x74; keyLabel = "PageUp"
        case "top": keyCode = 0x73; keyLabel = "Home"
        case "bottom": keyCode = 0x77; keyLabel = "End"
        default: keyCode = 0x79; keyLabel = "PageDown"
        }
        let reps = (dirLower == "top" || dirLower == "bottom") ? 1 : max(1, Int(round(pages ?? amount ?? 1.0)))
        CursorBridge.shared.emit(kind: "scroll", rect: nil, point: hoverPt, wheelDir: dirLower, label: "翻页 \(keyLabel) ×\(reps)", app: ownerApp, pid: ownerPid, wid: ownerWid, winRect: winFrame)
        QuietBackgroundDispatcher.shared.postSilentKey(pid: ownerPid, keyCode: keyCode, count: reps)
        return "ok: silently sent \(keyLabel) x\(reps) to \(ownerApp) (pid=\(ownerPid))"
    }

    // 4. For top/bottom in auto mode, prefer instant AXScrollBar jump if a writable scrollbar exists on `ref`
    if modeLower == "auto", (dirLower == "top" || dirLower == "bottom"), let targetEl = el, let msg = tryAXScroll(targetEl: targetEl) {
        return msg
    }

    guard ownerWid > 0, let wf = winFrame else {
        if let targetEl = el, let msg = tryAXScroll(targetEl: targetEl) { return msg }
        return "ERROR: could not resolve window id/frame for silent wheel scroll on pid \(ownerPid)"
    }

    // Compute pixel distance from `pixels` or `pages * visibleContentHeight`
    let contentH = max(240.0, Double(wf.height) - 96.0)
    let contentW = max(240.0, Double(wf.width) - 48.0)
    let rawPx: Int
    if let p = pixels {
        rawPx = max(20, min(6000, abs(p)))
    } else if let amt = amount, pages == nil {
        rawPx = max(40, min(6000, Int(round(abs(amt) * 120.0))))
    } else if dirLower == "top" || dirLower == "bottom" {
        rawPx = 3600
    } else {
        let pageMul = max(0.1, min(10.0, pages ?? 0.85))
        rawPx = max(40, min(5000, Int(round(pageMul * (horizontal ? contentW : contentH) * 0.82))))
    }

    var deltaY: Int32 = 0
    var deltaX: Int32 = 0
    switch dirLower {
    case "up", "top": deltaY = Int32(rawPx)
    case "left": deltaX = Int32(rawPx)
    case "right": deltaX = -Int32(rawPx)
    default: deltaY = -Int32(rawPx) // "down", "bottom"
    }

    let dirCn: String = {
        switch dirLower {
        case "up", "top": return "向上"
        case "left": return "向左"
        case "right": return "向右"
        default: return "向下"
        }
    }()
    CursorBridge.shared.emit(kind: "scroll", rect: nil, point: hoverPt, wheelDir: dirLower, label: "滚轮\(dirCn) \(rawPx)px", app: ownerApp, pid: ownerPid, wid: ownerWid, winRect: winFrame)

    if modeLower == "wheel_line" {
        let lines = max(1, min(30, rawPx / 45))
        let ly: Int32 = deltaY == 0 ? 0 : (deltaY > 0 ? Int32(lines) : -Int32(lines))
        let lx: Int32 = deltaX == 0 ? 0 : (deltaX > 0 ? Int32(lines) : -Int32(lines))
        QuietBackgroundDispatcher.shared.postSilentLineWheel(pid: ownerPid, windowId: ownerWid, windowOrigin: wf.origin, at: hoverPt, linesY: ly, linesX: lx)
        return "ok: silent line-wheel scrolled \(dirLower) ~\(lines) lines at (\(Int(hoverPt.x)),\(Int(hoverPt.y))) on \(ownerApp) wid=\(ownerWid)"
    }

    // Capture observable AXScrollBar baseline if `ref` has one (used ONLY in auto mode to detect no-op)
    let obsBar = (modeLower == "auto") ? el.flatMap { findScrollBar($0, horizontal: horizontal) } : nil
    let obsBefore = obsBar.flatMap { (axCopy($0, kAXValueAttribute as String) as? NSNumber)?.doubleValue }

    // Primary: single-channel continuous pixel wheel (works natively on WPS Qt, AppKit, Electron, PDF, WebView)
    QuietBackgroundDispatcher.shared.postSilentPixelWheel(pid: ownerPid, windowId: ownerWid, windowOrigin: wf.origin, at: hoverPt, deltaY: deltaY, deltaX: deltaX)

    // Auto fallback ONLY if an observable AXScrollBar was present and stayed completely frozen after 45ms
    if modeLower == "auto", let bar = obsBar, let before = obsBefore, let targetEl = el {
        usleep(45_000)
        if let after = (axCopy(bar, kAXValueAttribute as String) as? NSNumber)?.doubleValue,
           abs(after - before) < 0.0005 {
            let atBoundary = (deltaY < 0 && before >= 0.995) || (deltaY > 0 && before <= 0.005)
            if !atBoundary, let axMsg = tryAXScroll(targetEl: targetEl) {
                return axMsg + " (wheel-to-AX fallback)"
            }
        }
    }

    return "ok: silent wheel scrolled \(dirLower) \(rawPx)px at (\(Int(hoverPt.x)),\(Int(hoverPt.y))) on \(ownerApp) wid=\(ownerWid)"
}

func toolDrag(
    pid: pid_t = 0,
    window: Int = 0,
    fromRef: String = "",
    toRef: String = "",
    fromX: Double? = nil,
    fromY: Double? = nil,
    toX: Double? = nil,
    toY: Double? = nil,
    dx: Double? = nil,
    dy: Double? = nil,
    coordSpace: String = "window",
    button: String = "left",
    holdMs: Int = 40,
    durationMs: Int = 260,
    steps: Int = 18
) -> String {
    if let err = SafetyControl.shared.abortErrorIfActive() { return err }

    let fRefTrim = fromRef.trimmingCharacters(in: .whitespacesAndNewlines)
    let tRefTrim = toRef.trimmingCharacters(in: .whitespacesAndNewlines)
    let fEl = fRefTrim.isEmpty ? nil : resolve(fRefTrim)
    if !fRefTrim.isEmpty && fEl == nil { return "ERROR: unknown from_ref \(fromRef)" }
    let tEl = tRefTrim.isEmpty ? nil : resolve(tRefTrim)
    if !tRefTrim.isEmpty && tEl == nil { return "ERROR: unknown to_ref \(toRef)" }

    let cleanF = fRefTrim.replacingOccurrences(of: "@", with: "")
    let ownerPid = (!cleanF.isEmpty ? (refPids[cleanF] ?? 0) : 0) > 0 ? (refPids[cleanF] ?? 0) : pid
    guard ownerPid > 0 else {
        return "ERROR: pass `pid` (with from_x/from_y/to_x/to_y) or a valid `from_ref`"
    }
    if !fRefTrim.isEmpty {
        if let err = SafetyControl.shared.sensitiveBlockError(ref: fRefTrim) { return err }
    } else {
        if let err = SafetyControl.shared.sensitiveBlockError(pid: ownerPid) { return err }
    }

    let storedWid = !cleanF.isEmpty ? (refWids[cleanF] ?? 0) : 0
    let winInfo = resolveWindowFrameForWid(ownerPid, wid: storedWid, fallbackWindowIdx: window)
    guard winInfo.wid > 0, let wf = winInfo.frame else {
        return "ERROR: could not resolve target window for drag on pid \(ownerPid)"
    }
    let ownerWid = winInfo.wid
    let ownerApp = appName(ownerPid)

    // Resolve start point
    let startPt: CGPoint
    if let el = fEl, let r = axFrame(el) {
        startPt = CGPoint(x: r.midX, y: r.midY)
    } else if let sx = fromX, let sy = fromY {
        startPt = mapCoordToGlobal(x: sx, y: sy, coordSpace: coordSpace, winFrame: wf)
    } else {
        return "ERROR: provide `from_ref` or (`from_x`, `from_y`)"
    }

    // Resolve end point
    let endPt: CGPoint
    if let el = tEl, let r = axFrame(el) {
        endPt = CGPoint(x: r.midX, y: r.midY)
    } else if let ex = toX, let ey = toY {
        endPt = mapCoordToGlobal(x: ex, y: ey, coordSpace: coordSpace, winFrame: wf)
    } else if dx != nil || dy != nil {
        endPt = CGPoint(x: startPt.x + CGFloat(dx ?? 0), y: startPt.y + CGFloat(dy ?? 0))
    } else {
        return "ERROR: provide `to_ref`, (`to_x`, `to_y`), or (`dx`, `dy`)"
    }

    let dist = hypot(endPt.x - startPt.x, endPt.y - startPt.y)
    if dist < 3.0 {
        return "ERROR: drag distance is < 3pt (\(String(format: "%.1f", dist))pt) — use `press` for clicks instead of zero-distance drag"
    }

    let cgBtn: CGMouseButton = button.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("r") ? .right : .left
    let clampedDur = max(60, min(4000, durationMs))
    CursorBridge.shared.emit(
        kind: "drag",
        rect: nil,
        point: endPt,
        fromPoint: startPt,
        duration: Double(clampedDur) / 1000.0,
        label: "静默拖拽 \(Int(dist))px",
        app: ownerApp,
        pid: ownerPid,
        wid: ownerWid,
        winRect: wf
    )

    // Dual-insurance check if dragging an AXValueIndicator (scrollbar thumb)
    var thumbParentBar: AXUIElement?
    var thumbBarBefore: Double?
    if let el = fEl, (axString(el, kAXRoleAttribute as String) ?? "") == "AXValueIndicator",
       let parent = axParent(el), (axString(parent, kAXRoleAttribute as String) ?? "") == (kAXScrollBarRole as String) {
        thumbParentBar = parent
        thumbBarBefore = (axCopy(parent, kAXValueAttribute as String) as? NSNumber)?.doubleValue
    }

    if let abortErr = QuietBackgroundDispatcher.shared.postSilentDrag(
        pid: ownerPid,
        windowId: ownerWid,
        windowOrigin: wf.origin,
        from: startPt,
        to: endPt,
        button: cgBtn,
        holdMs: holdMs,
        durationMs: clampedDur,
        steps: steps
    ) {
        return abortErr
    }

    // If dragging a scrollbar thumb didn't update AXScrollBar.AXValue (e.g. background Qt/AppKit), sync AXValue cleanly
    if let bar = thumbParentBar, let before = thumbBarBefore, let barFrame = axFrame(bar) {
        usleep(35_000)
        if let after = (axCopy(bar, kAXValueAttribute as String) as? NSNumber)?.doubleValue,
           abs(after - before) < 0.001 {
            let isHoriz = barFrame.width > barFrame.height
            let span = max(20.0, Double(isHoriz ? barFrame.width : barFrame.height))
            let delta = Double(isHoriz ? (endPt.x - startPt.x) : (endPt.y - startPt.y))
            let targetVal = max(0.0, min(1.0, before + delta / span))
            if AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: targetVal)) == .success {
                return String(format: "ok: silent drag (%.0f,%.0f)->(%.0f,%.0f) + synced scrollbar AXValue %.2f->%.2f on %@ wid=%u", startPt.x, startPt.y, endPt.x, endPt.y, before, targetVal, ownerApp, ownerWid)
            }
        }
    }

    return String(format: "ok: silent drag (%.0f,%.0f)->(%.0f,%.0f) (%dpx, %dms, %d steps) on %@ wid=%u", startPt.x, startPt.y, endPt.x, endPt.y, Int(dist), clampedDur, max(6, min(60, steps)), ownerApp, ownerWid)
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
    let out = path ?? "/tmp/quiet-mac-\(pid)-\(windowIdx).png"
    let hot = FastFrameCache.shared.captureHotImage(pid: pid, windowIdx: windowIdx, maxAgeMs: 0, maxDimension: 1800)
    if let img = hot.image, hot.error == nil {
        if FastFrameCache.shared.saveCGImage(img, to: out) {
            return (hot.wid, hot.frame, out, nil)
        }
    }
    // Fallback to silent screencapture CLI if ScreenCaptureKit or image save unavailable
    let info = resolveWindowIdAndFrame(pid, windowIdx: windowIdx)
    guard info.wid != 0 else {
        return (0, nil, nil, hot.error ?? "ERROR: could not resolve window id for pid \(pid) window \(windowIdx)")
    }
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

func toolShot(_ pid: pid_t, windowIdx: Int, path: String?, ocr: Bool, ocrBoxes: Bool = false, fastOCR: Bool = true) -> String {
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
    let out = path ?? "/tmp/quiet-mac-\(pid)-\(windowIdx).png"
    let hot = FastFrameCache.shared.captureHotImage(pid: pid, windowIdx: windowIdx, maxAgeMs: 0, maxDimension: 1800)
    let capWid: CGWindowID
    let capFrame: CGRect?
    let inMemImage: CGImage?
    let capMethod: String

    if let img = hot.image, hot.error == nil, FastFrameCache.shared.saveCGImage(img, to: out) {
        capWid = hot.wid
        capFrame = hot.frame
        inMemImage = img
        capMethod = hot.method
    } else {
        let cap = captureWindowSilent(pid, windowIdx: windowIdx, path: out)
        if let err = cap.error { return err }
        capWid = cap.wid
        capFrame = cap.frame
        inMemImage = nil
        capMethod = "screencapture"
    }

    let reg = CaptureRegistry.shared.register(scope: "window", pid: pid, wid: capWid, frame: capFrame ?? info.frame ?? .zero, path: out)
    if ocrBoxes {
        let boxes = inMemImage != nil
            ? visionOCRBoxesFromImage(inMemImage!, windowFrame: capFrame, fast: fastOCR)
            : visionOCRBoxes(imagePath: out, windowFrame: capFrame, fast: fastOCR)
        let body = boxes.isEmpty ? "(no text recognized)" : boxes.map { b in
            let r = b.screenRect
            return "\"\(oneLine(b.text))\" @\(Int(r.origin.x)),\(Int(r.origin.y)) \(Int(r.size.width))x\(Int(r.size.height))"
        }.joined(separator: "\n")
        return "saved: \(out) (windowId=\(capWid), capture_id=\(reg.captureId), method=\(capMethod), silent, not raised)\n--- OCR BOXES (\(boxes.count)) ---\n\(body)"
    }
    if ocr {
        let extracted: String
        if let img = inMemImage {
            let boxes = visionOCRBoxesFromImage(img, windowFrame: capFrame, fast: fastOCR)
            extracted = boxes.isEmpty ? "(no text recognized)" : boxes.map { $0.text }.joined(separator: "\n")
        } else {
            extracted = visionOCR(imagePath: out, fast: fastOCR)
        }
        return "saved: \(out) (windowId=\(capWid), capture_id=\(reg.captureId), method=\(capMethod), silent, not raised)\n--- OCR ---\n\(extracted)"
    }
    return "saved: \(out) (windowId=\(capWid), capture_id=\(reg.captureId), method=\(capMethod), silent, not raised)"
}

func normalizeOCRText(_ s: String) -> String {
    let stripSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "·•—–-_…()[]{}「」『』《》【】\"'“”‘’.,:;!?/\\|→←↑↓›»‹«"))
    return String(s.lowercased().unicodeScalars.filter { !stripSet.contains($0) })
}

func ocrFindMatches(_ pid: pid_t, windowIdx: Int, query: String, matchIndex: Int = 0, resolveAX: Bool, highlight: Bool, limit: Int, fast: Bool = true) -> (lines: [String], firstRef: String?, summaryLine: String, totalBoxes: Int, sampleTexts: [String], error: String?) {
    if let err = SafetyControl.shared.sensitiveBlockError(pid: pid) { return ([], nil, "", 0, [], err) }
    let hot = FastFrameCache.shared.captureHotImage(pid: pid, windowIdx: windowIdx, maxAgeMs: 120, maxDimension: 1600)
    if let err = hot.error { return ([], nil, "", 0, [], err) }
    guard let cgImg = hot.image else { return ([], nil, "", 0, [], "ERROR: empty window image") }
    let cap: (wid: CGWindowID, frame: CGRect?) = (hot.wid, hot.frame)

    let allBoxes = visionOCRBoxesFromImage(cgImg, windowFrame: cap.frame, fast: fast)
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
    let effLimit = max(1, min(max(limit, matchIndex + 1), 80))
    let capped = Array(matched.prefix(effLimit))
    let selectedIdx = capped.isEmpty ? 0 : max(0, min(matchIndex, capped.count - 1))
    let sampleTexts = allBoxes.prefix(10).map { oneLine(clamp($0.text, 48)) }

    let appEl = axApp(pid)
    let canAX = resolveAX && AXIsProcessTrusted()
    if canAX { _ = ensureAppAccessibilityEnabled(pid, appEl: appEl) }

    var outLines: [String] = []
    var selectedRef: String?
    var fallbackRef: String?
    var selectedRect: CGRect?

    for (idx, box) in capped.enumerated() {
        let sr = box.screenRect
        let cx = sr.midX
        let cy = sr.midY
        if idx == selectedIdx { selectedRect = sr }

        var axTag = ""
        if canAX {
            var hitRaw: AXUIElement?
            if AXUIElementCopyElementAtPosition(appEl, Float(cx), Float(cy), &hitRaw) == .success, let hit = hitRaw {
                let resolved = nearestActionableElement(hit, maxHops: 4)
                let desc = describe(resolved.element).text
                let ref = registerRef(resolved.element, desc: desc, pid: pid, wid: cap.wid)
                if !resolved.actions.isEmpty || resolved.settable {
                    if idx == selectedIdx { selectedRef = "@\(ref)" }
                    if fallbackRef == nil { fallbackRef = "@\(ref)" }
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
        let selMark = (matchIndex > 0 && idx == selectedIdx) ? " [selected]" : ""
        outLines.append("[\(idx)] \"\(oneLine(box.text))\" center=(\(Int(cx)),\(Int(cy))) box=@\(Int(sr.origin.x)),\(Int(sr.origin.y)) \(Int(sr.size.width))x\(Int(sr.size.height))\(axTag)\(selMark)")
    }

    if highlight, let r = selectedRect {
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

    let summary = outLines.indices.contains(selectedIdx) ? outLines[selectedIdx] : (outLines.first ?? "(0 matches; total_ocr_boxes=\(allBoxes.count))")
    return (outLines, selectedRef ?? fallbackRef, summary, allBoxes.count, sampleTexts, nil)
}

func toolOCRFind(_ pid: pid_t, windowIdx: Int, query: String, matchIndex: Int = 0, resolveAX: Bool, highlight: Bool, limit: Int, fast: Bool = true) -> String {
    let res = ocrFindMatches(pid, windowIdx: windowIdx, query: query, matchIndex: matchIndex, resolveAX: resolveAX, highlight: highlight, limit: limit, fast: fast)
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
        if let v = a["reset_status_position"] as? Bool { cmd["resetStatusPosition"] = v }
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
        if let riskRes = RiskIsolationGuard.shared.handleControlAction(action, args: a) {
            return riskRes
        }
        return safety.statusSummary()
    }
}

// ------------------------------------------------------------- MCP stdio --

let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
var protocolVersion = "2024-11-05"

func send(_ obj: [String: Any]) { writeLine(obj) }

func executeCoreTool(_ name: String, _ a: [String: Any]) -> [String: Any] {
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
        let depthVal = (a["depth"] as? NSNumber)?.intValue ?? (a["max_depth"] as? NSNumber)?.intValue ?? 12
        let r = toolTree(pid, window: num("window", 0), limit: num("limit", 300), depth: depthVal,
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
        let delayMs = num("step_delay_ms", 25)
        let defPid = pid_t(num("pid", 0))
        let defWin = num("window", 0)
        let finalDelta = (a["final_delta"] as? Bool) ?? true
        let r = toolBatch(steps, stopOnError: stopOnError, stepDelayMs: delayMs, defaultPid: defPid, defaultWindow: defWin, finalDelta: finalDelta)
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "ocr_find":
        let pid = pid_t(num("pid", 0))
        guard pid > 0 else { return textResult("ERROR: pid is required (see `apps`)", isError: true) }
        let resolveAX = (a["resolve_ax"] as? Bool) ?? true
        let highlight = (a["highlight"] as? Bool) ?? true
        let fastOCR = (a["fast"] as? Bool) ?? true
        let r = toolOCRFind(pid, windowIdx: num("window", 0), query: str("query"), matchIndex: num("match_index", 0),
                            resolveAX: resolveAX, highlight: highlight, limit: num("limit", 15), fast: fastOCR)
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "press":
        let autoFallback = (a["auto_fallback"] as? Bool) ?? true
        let fallbackClick = (a["fallback_click"] as? Bool) ?? true
        let refStr = str("ref")
        let explicitPid = pid_t(num("pid", 0))
        let winIdx = num("window", 0)
        var r = toolPress(
            refStr,
            action: str("action"),
            autoFallback: autoFallback,
            expect: str("expect"),
            pid: explicitPid,
            window: winIdx,
            x: dbl("x"),
            y: dbl("y"),
            coordSpace: str("coord_space").isEmpty ? "window" : str("coord_space"),
            button: str("button").isEmpty ? "left" : str("button"),
            clickCount: num("click_count", 1),
            fallbackClick: fallbackClick,
            captureId: str("capture_id")
        )
        if flag("delta") && !r.hasPrefix("ERROR") {
            let cleanR = refStr.hasPrefix("@") ? String(refStr.dropFirst()) : refStr
            let inferredPid = explicitPid > 0 ? explicitPid : (refPids[cleanR] ?? VisualRegionStore.shared.resolve(refStr)?.pid ?? 0)
            if inferredPid > 0 {
                let d = DualChannelDeltaEngine.shared.formatDelta(pid: inferredPid, windowIdx: winIdx)
                if !d.isEmpty { r += "\n" + d }
            }
        }
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "set":
        let autoFallback = (a["auto_fallback"] as? Bool) ?? true
        let refStr = str("ref")
        var r = toolSet(refStr, text: str("text"), autoFallback: autoFallback, expect: str("expect"), strictVerify: flag("strict_verify"))
        if flag("delta") && !r.hasPrefix("ERROR") {
            let cleanR = refStr.hasPrefix("@") ? String(refStr.dropFirst()) : refStr
            let inferredPid = refPids[cleanR] ?? 0
            if inferredPid > 0 {
                let d = DualChannelDeltaEngine.shared.formatDelta(pid: inferredPid, windowIdx: 0)
                if !d.isEmpty { r += "\n" + d }
            }
        }
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "menu":
        let pid = pid_t(num("pid", 0))
        guard pid > 0 else { return textResult("ERROR: pid is required", isError: true) }
        let r = toolMenu(pid, clickPath: str("click_path"))
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "scroll":
        let pixels = (a["pixels"] as? NSNumber)?.intValue
        let r = toolScroll(
            str("ref"),
            to: dbl("to"),
            direction: str("direction"),
            axis: str("axis").isEmpty ? "vertical" : str("axis"),
            pid: pid_t(num("pid", 0)),
            window: num("window", 0),
            mode: str("mode").isEmpty ? "auto" : str("mode"),
            pages: dbl("pages"),
            amount: dbl("amount"),
            pixels: pixels,
            x: dbl("x"),
            y: dbl("y"),
            coordSpace: str("coord_space").isEmpty ? "window" : str("coord_space")
        )
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "drag":
        let r = toolDrag(
            pid: pid_t(num("pid", 0)),
            window: num("window", 0),
            fromRef: str("from_ref"),
            toRef: str("to_ref"),
            fromX: dbl("from_x"),
            fromY: dbl("from_y"),
            toX: dbl("to_x"),
            toY: dbl("to_y"),
            dx: dbl("dx"),
            dy: dbl("dy"),
            coordSpace: str("coord_space").isEmpty ? "window" : str("coord_space"),
            button: str("button").isEmpty ? "left" : str("button"),
            holdMs: num("hold_ms", 40),
            durationMs: num("duration_ms", 260),
            steps: num("steps", 18)
        )
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "shot":
        let scope = str("scope").lowercased()
        let fastOCR = (a["fast_ocr"] as? Bool) ?? true
        if scope == "desktop" {
            let r = toolShotDesktop(path: a["path"] as? String, ocr: flag("ocr"), ocrBoxes: flag("ocr_boxes"), fastOCR: fastOCR)
            return textResult(r, isError: r.hasPrefix("ERROR"))
        }
        let pid = pid_t(num("pid", 0))
        guard pid > 0 else { return textResult("ERROR: pid is required when scope='window'", isError: true) }
        let r = toolShot(pid, windowIdx: num("window", 0), path: a["path"] as? String, ocr: flag("ocr"), ocrBoxes: flag("ocr_boxes"), fastOCR: fastOCR)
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
        if let extra = dispatchInputObserveTool(name, a) {
            return extra
        }
        if let extra = dispatchPerceptionTool(name, a) {
            return extra
        }
        if let extra = dispatchRecorderTool(name, a) {
            return extra
        }
        return textResult("ERROR: unknown tool \(name)", isError: true)
    }
}

func callTool(_ name: String, _ a: [String: Any]) -> [String: Any] {
    let t0 = CFAbsoluteTimeGetCurrent()
    let res = executeCoreTool(name, a)
    if TrajectoryRecorder.shared.isRecording {
        let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        let isErr = (res["isError"] as? Bool) ?? false
        let txt = ((res["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        TrajectoryRecorder.shared.recordToolExecution(tool: name, args: a, resultText: txt, isError: isErr, elapsedMs: elapsed)
    }
    return res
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
            "serverInfo": ["name": "quiet-mac", "version": "2.3.0"],
            "instructions": "Zero-intrusion macOS Accessibility MCP. Loop: apps -> windows -> observe/perceive/tree -> press/set/key/hover/menu/scroll/clipboard/shot/record/replay. Never raises windows, steals focus, or touches physical mouse/keyboard.",
        ]])
    case "ping":
        send(["jsonrpc": "2.0", "id": id, "result": [:] as [String: Any]])
    case "tools/list":
        send(["jsonrpc": "2.0", "id": id, "result": ["tools": TOOLS + INPUT_OBSERVE_TOOLS + PERCEPTION_TOOLS + RECORDER_TOOLS]])
    case "tools/call":
        let name = params["name"] as? String ?? ""
        let args = params["arguments"] as? [String: Any] ?? [:]
        send(["jsonrpc": "2.0", "id": id, "result": callTool(name, args)])
    default:
        send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "method not found: \(method)"]])
    }
}

@main
enum QuietMacEntry {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        NSApplication.shared.setActivationPolicy(.prohibited)

        if CommandLine.arguments.contains("--selftest") {
            print(toolInfo(prompt: false))
            print("---")
            print(toolApps())
            exit(0)
        }

        _ = TrajectoryRecorder.shared
        logErr("ready (accessibility=\(AXIsProcessTrusted()))")
        while let line = readLine(strippingNewline: true) {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { handle(t) }
        }
    }
}
