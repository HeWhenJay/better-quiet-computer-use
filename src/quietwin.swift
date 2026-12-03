// quietwin — 窗口静默隔离、屏幕探测与前台检查工具（原生编译，毫秒级返回，彻底取代慢速 swift -e）。
//
// 全程不主动抢焦点、不产生任何键盘或鼠标事件；同时尊重用户主动打开/查看窗口的意图：
// 当用户在 Dock / Cmd+Tab / 画中画 / 状态胶囊中主动激活处于虚拟屏的应用时，
// watchdisp 会立即将该应用窗口安全移回物理主屏居中可见区并暂停强拽，避免“点开却没有任何可见窗口”。
//
// 用法：
//   quietwin screens                            输出所有屏幕 JSON（含虚拟屏名称与坐标）
//   quietwin frontmost                          输出当前最前应用名称与 pid（JSON）
//   quietwin list                               列出有窗口的 App（pid\t名称）
//   quietwin windows <pid|name>                 打印该进程所有窗口 id/层级/onscreen/位置
//   quietwin moveinto <pid|name> x y w h        把所有真窗口限制在虚拟屏区域内（并清除主屏暂停标记）
//   quietwin watchdisp <pid|name> x y w h [秒]  智能守护：后台压回虚拟屏；用户主动切到前台时自动召回主屏
//   quietwin reposition <displayID> x y         动态把已有虚拟屏挪到斜对角安全区（防鼠标滑入）
//   quietwin show <pid|name> [wid]              将窗口安全居中移回主屏并解除隐藏/最小化（写入暂停标记）
//   quietwin resume <pid|name>                  清除主屏查看暂停标记，允许守护将窗口收回虚拟屏
//   quietwin hide / ishidden <pid|name>         AXHidden 操作

import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import Darwin

func out(_ s: String) { FileHandle.standardOutput.write((s + "\n").data(using: .utf8)!) }
func err(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

func outJson(_ obj: Any) {
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
       let s = String(data: data, encoding: .utf8) {
        out(s)
    }
}

func pauseMarkerPath(for pid: pid_t) -> String {
    return "/tmp/quiet-win-pause-\(getuid())-\(pid)"
}

func isPausedOnMain(_ pid: pid_t) -> Bool {
    return FileManager.default.fileExists(atPath: pauseMarkerPath(for: pid))
}

func markPausedOnMain(_ pid: pid_t, reason: String) {
    let path = pauseMarkerPath(for: pid)
    let payload: [String: Any] = [
        "pid": Int(pid),
        "reason": reason,
        "ts": Int(Date().timeIntervalSince1970),
    ]
    if let data = try? JSONSerialization.data(withJSONObject: payload) {
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        chmod(path, 0o600)
    }
}

func clearPausedOnMain(_ pid: pid_t) {
    unlink(pauseMarkerPath(for: pid))
}

func isParkedOnVirtual(_ pid: pid_t) -> Bool {
    return FileManager.default.fileExists(atPath: "/tmp/quiet-win-parked-\(getuid())-\(pid)")
}

func clearParkedOnVirtual(_ pid: pid_t) {
    unlink("/tmp/quiet-win-parked-\(getuid())-\(pid)")
}

func notifyCursorDaemon(_ payloadObj: [String: Any]) {
    let sockPath = ProcessInfo.processInfo.environment["QUIET_CURSOR_SOCKET"]
        ?? "/tmp/quiet-cursor-\(getuid()).sock"
    guard FileManager.default.fileExists(atPath: sockPath),
          let data = try? JSONSerialization.data(withJSONObject: payloadObj),
          var msg = String(data: data, encoding: .utf8) else { return }
    msg += "\n"

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return }
    defer { close(fd) }

    var nosig: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: 0, tv_usec: 100_000)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    let bytes = Array(sockPath.utf8)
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
    guard rc == 0 else { return }
    _ = msg.withCString { ptr in Darwin.write(fd, ptr, strlen(ptr)) }
}

func axCopy(_ el: AXUIElement, _ attr: String) -> AnyObject? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
    return v
}

func axPoint(_ el: AXUIElement, _ attr: String) -> CGPoint? {
    guard let raw = axCopy(el, attr), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero
    guard AXValueGetType(raw as! AXValue) == .cgPoint,
          AXValueGetValue(raw as! AXValue, .cgPoint, &p) else { return nil }
    return p
}

func axSizeOf(_ el: AXUIElement) -> CGSize? {
    guard let raw = axCopy(el, kAXSizeAttribute as String), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var s = CGSize.zero
    guard AXValueGetValue(raw as! AXValue, .cgSize, &s) else { return nil }
    return s
}

func setPoint(_ el: AXUIElement, _ attr: String, _ p: CGPoint) {
    var v = p
    if let ax = AXValueCreate(.cgPoint, &v) {
        _ = AXUIElementSetAttributeValue(el, attr as CFString, ax)
    }
}

func setSize(_ el: AXUIElement, _ s: CGSize) {
    var v = s
    if let ax = AXValueCreate(.cgSize, &v) {
        _ = AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, ax)
    }
}

func axWindowId(_ el: AXUIElement) -> Int {
    if let n = axCopy(el, "AXWindowNumber") as? NSNumber {
        return n.intValue
    }
    return 0
}

func appElement(_ pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }

func windowElements(_ pid: pid_t) -> [AXUIElement] {
    guard let raw = axCopy(appElement(pid), kAXWindowsAttribute as String) else { return [] }
    if let ws = raw as? [AXUIElement] { return ws }
    let ns = raw as! CFArray
    var res: [AXUIElement] = []
    for i in 0..<CFArrayGetCount(ns) {
        let item = CFArrayGetValueAtIndex(ns, i)
        res.append(unsafeBitCast(item, to: AXUIElement.self))
    }
    return res
}

/// 返回主屏安全可见区域（Quartz 左上原点坐标系，已扣除顶部菜单栏与底部 Dock）。
func mainVisibleQuartzFrame() -> CGRect {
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

func realWindows(_ pid: pid_t) -> [AXUIElement] {
    return windowElements(pid).filter { w in
        let sub = (axCopy(w, kAXSubroleAttribute as String) as? String) ?? ""
        if !sub.isEmpty && sub != "AXUnknown" {
            return true
        }
        // Fallback for Electron / Chrome / custom windows whose subrole may be empty
        if let sz = axSizeOf(w), sz.width >= 150, sz.height >= 100 {
            let role = (axCopy(w, kAXRoleAttribute as String) as? String) ?? ""
            return role == "AXWindow" || role.isEmpty
        }
        return false
    }
}

func resolvePid(_ arg: String) -> pid_t? {
    if let p = pid_t(arg) { return p }
    for app in NSWorkspace.shared.runningApplications {
        let name = app.localizedName ?? ""
        let bundle = app.bundleIdentifier ?? ""
        if !name.isEmpty, name.localizedCaseInsensitiveContains(arg) { return app.processIdentifier }
        if !bundle.isEmpty, bundle.localizedCaseInsensitiveContains(arg) { return app.processIdentifier }
    }
    return nil
}

func listWindows(_ pid: pid_t) {
    let opts: CGWindowListOption = [.optionAll, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return }
    for w in list {
        guard let owner = w[kCGWindowOwnerPID as String] as? Int, owner == Int(pid) else { continue }
        let wid = w[kCGWindowNumber as String] as? Int ?? 0
        let layer = w[kCGWindowLayer as String] as? Int ?? -1
        let b = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
        let onscreen = (w[kCGWindowIsOnscreen as String] as? Bool ?? false) ? "yes" : "no"
        let x = Int(b["X"] ?? 0), y = Int(b["Y"] ?? 0)
        let ww = Int(b["Width"] ?? 0), hh = Int(b["Height"] ?? 0)
        out("wid=\(wid)  layer=\(layer)  onscreen=\(onscreen)  pos=\(x),\(y)  size=\(ww)x\(hh)")
    }
}

@discardableResult
func moveInto(_ pid: pid_t, area: CGRect, verbose: Bool = false) -> Int {
    let pad: CGFloat = 24
    let target = CGPoint(x: area.minX + pad, y: area.minY + pad)
    var n = 0
    for w in realWindows(pid) {
        var moved = false
        if let sz = axSizeOf(w) {
            let maxW = max(200, area.width - pad * 2)
            let maxH = max(200, area.height - pad * 2)
            if sz.width > maxW || sz.height > maxH {
                setSize(w, CGSize(width: min(sz.width, maxW), height: min(sz.height, maxH)))
            }
        }
        let here = axPoint(w, kAXPositionAttribute as String) ?? .zero
        if !area.contains(CGPoint(x: here.x + 8, y: here.y + 8)) {
            setPoint(w, kAXPositionAttribute as String, target)
            moved = true
        }
        if moved {
            n += 1
            if verbose, let p = axPoint(w, kAXPositionAttribute as String) {
                out("  moved -> \(Int(p.x)),\(Int(p.y))")
            }
        }
    }
    return n
}

/// 将处于虚拟屏或物理主屏外的窗口安全缩放并居中移回主屏可见区域。
@discardableResult
func bringBack(_ pid: pid_t, preferredWid: Int = 0, onlyIfOutsideMain: Bool = false) -> Int {
    let vis = mainVisibleQuartzFrame()
    let margin: CGFloat = 28
    let maxW = max(320, vis.width - margin * 2)
    let maxH = max(240, vis.height - margin * 2)
    let wins = realWindows(pid)
    var movedCount = 0
    var raisedPreferred: AXUIElement?

    for (idx, w) in wins.enumerated() {
        let wid = axWindowId(w)
        // Unminimize if minimized
        if let minFlag = axCopy(w, kAXMinimizedAttribute as String) as? Bool, minFlag {
            _ = AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }

        let curPt = axPoint(w, kAXPositionAttribute as String) ?? .zero
        let curSz = axSizeOf(w) ?? CGSize(width: min(1160, maxW), height: min(760, maxH))
        let curRect = CGRect(origin: curPt, size: curSz)
        let centerInMain = vis.contains(CGPoint(x: curRect.midX, y: curRect.midY))
        let mostlyVisibleOnMain = vis.intersection(curRect).width >= min(240, curSz.width * 0.5)
            && vis.intersection(curRect).height >= min(180, curSz.height * 0.5)

        if onlyIfOutsideMain && (centerInMain || mostlyVisibleOnMain) {
            if preferredWid > 0 && wid == preferredWid { raisedPreferred = w }
            continue
        }

        var targetSz = curSz
        if targetSz.width > maxW || targetSz.height > maxH {
            targetSz = CGSize(width: min(targetSz.width, maxW), height: min(targetSz.height, maxH))
            setSize(w, targetSz)
        }

        let offset = CGFloat(idx % 5) * 26
        let cx = vis.minX + max(margin, (vis.width - targetSz.width) * 0.5) + offset
        let cy = vis.minY + max(margin * 0.6, (vis.height - targetSz.height) * 0.45) + offset
        let clampedX = min(vis.maxX - targetSz.width - 12, max(vis.minX + 12, cx))
        let clampedY = min(vis.maxY - targetSz.height - 12, max(vis.minY + 12, cy))
        setPoint(w, kAXPositionAttribute as String, CGPoint(x: clampedX, y: clampedY))
        movedCount += 1

        if preferredWid > 0 && wid == preferredWid {
            raisedPreferred = w
        }
    }

    _ = AXUIElementSetAttributeValue(appElement(pid), "AXHidden" as CFString, kCFBooleanFalse)
    NSRunningApplication(processIdentifier: pid)?.unhide()

    if let pref = raisedPreferred ?? wins.first {
        _ = AXUIElementSetAttributeValue(pref, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(pref, kAXRaiseAction as CFString)
    }
    return movedCount
}

func hasWindowInsideArea(_ pid: pid_t, area: CGRect) -> Bool {
    for w in realWindows(pid) {
        if let p = axPoint(w, kAXPositionAttribute as String) {
            if area.contains(CGPoint(x: p.x + 8, y: p.y + 8)) {
                return true
            }
        }
    }
    return false
}

let PARK = CGPoint(x: 40000, y: -40000)

func quieten(_ pid: pid_t, verbose: Bool = false) -> (Bool, Int) {
    var parked = 0
    for w in realWindows(pid) {
        setPoint(w, kAXPositionAttribute as String, PARK)
        parked += 1
    }
    let el = appElement(pid)
    var hidden = false
    for _ in 0..<4 {
        var cur: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, "AXHidden" as CFString, &cur) == .success,
           let n = cur as? NSNumber, n.boolValue {
            hidden = true
            break
        }
        _ = AXUIElementSetAttributeValue(el, "AXHidden" as CFString, kCFBooleanTrue)
        Thread.sleep(forTimeInterval: 0.05)
        if let app = NSRunningApplication(processIdentifier: pid), !app.isHidden { _ = app.hide() }
    }
    return (hidden, parked)
}

signal(SIGPIPE, SIG_IGN)

let argv = Array(CommandLine.arguments.dropFirst())
guard let cmd = argv.first else {
    out("usage: quietwin screens | frontmost | list | windows <pid|name> | moveinto <pid> x y w h | watchdisp <pid> x y w h [sec] | reposition <displayID> x y | show <pid> [wid] | resume <pid> | hide <pid>")
    exit(0)
}

let needPid = { () -> pid_t in
    guard argv.count > 1, let p = resolvePid(argv[1]) else {
        err("no such app: \(argv.count > 1 ? argv[1] : "(missing)")")
        exit(2)
    }
    return p
}

switch cmd {
case "screens":
    // 注意：NSScreen.frame 原点在左下角，而 CGDisplayBounds 原点在左上角（窗口坐标）。
    // 这里统一输出 CGDisplayBounds 窗口坐标系，避免多屏/负坐标错位！
    var items: [[String: Any]] = []
    for s in NSScreen.screens {
        let num = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        let cg = num != 0 ? CGDisplayBounds(num) : s.frame
        let isMain = (num == CGMainDisplayID())
        let isVirtual = s.localizedName.contains("VirtualDisplay")
        items.append([
            "displayID": Int(num),
            "name": s.localizedName,
            "x": Int(cg.origin.x),
            "y": Int(cg.origin.y),
            "w": Int(cg.size.width),
            "h": Int(cg.size.height),
            "isMain": isMain,
            "isVirtual": isVirtual,
        ])
    }
    outJson(items)

case "frontmost":
    let app = NSWorkspace.shared.frontmostApplication
    outJson([
        "name": app?.localizedName ?? "-",
        "bundleId": app?.bundleIdentifier ?? "",
        "pid": Int(app?.processIdentifier ?? -1),
        "accessibilityTrusted": AXIsProcessTrusted(),
    ])

case "reposition":
    guard argv.count > 3,
          let did = UInt32(argv[1]),
          let tx = Int32(argv[2]),
          let ty = Int32(argv[3]) else {
        err("usage: quietwin reposition <displayID> <x> <y>")
        exit(2)
    }
    var cfg: CGDisplayConfigRef?
    if CGBeginDisplayConfiguration(&cfg) == .success, let c = cfg {
        CGConfigureDisplayOrigin(c, did, tx, ty)
        let rc = CGCompleteDisplayConfiguration(c, .forSession)
        let b = CGDisplayBounds(did)
        outJson([
            "ok": rc == .success,
            "displayID": Int(did),
            "x": Int(b.origin.x),
            "y": Int(b.origin.y),
            "w": Int(b.size.width),
            "h": Int(b.size.height),
        ])
    } else {
        outJson(["ok": false, "error": "CGBeginDisplayConfiguration failed"])
        exit(1)
    }

case "list":
    let opts: CGWindowListOption = [.optionAll, .excludeDesktopElements]
    var seen: Set<pid_t> = []
    if let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] {
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? Int,
                  let name = w[kCGWindowOwnerName as String] as? String else { continue }
            if seen.contains(pid_t(pid)) { continue }
            seen.insert(pid_t(pid))
            out("\(pid)\t\(name)")
        }
    }

case "windows":
    listWindows(needPid())

case "hide":
    let pid = needPid()
    let (hidden, parked) = quieten(pid, verbose: true)
    out("pid \(pid): hidden=\(hidden) parked=\(parked)")

case "show":
    let pid = needPid()
    let prefWid = argv.count > 2 ? (Int(argv[2]) ?? 0) : 0
    markPausedOnMain(pid, reason: "quietwin show")
    let moved = bringBack(pid, preferredWid: prefWid, onlyIfOutsideMain: false)
    notifyCursorDaemon(["cmd": "pip", "action": "release", "pid": Int(pid)])
    out("pid \(pid): restored \(moved) window(s) to main screen")

case "resume":
    let pid = needPid()
    clearPausedOnMain(pid)
    out("pid \(pid): resumed virtual-display confinement")

case "ishidden":
    let pid = needPid()
    var hidden = NSRunningApplication(processIdentifier: pid)?.isHidden ?? false
    var cur: CFTypeRef?
    if AXUIElementCopyAttributeValue(appElement(pid), "AXHidden" as CFString, &cur) == .success,
       let n = cur as? NSNumber, n.boolValue { hidden = true }
    out(hidden ? "true" : "false")

case "moveinto":
    let pid = needPid()
    guard argv.count > 5,
          let x = Double(argv[2]), let y = Double(argv[3]),
          let ww = Double(argv[4]), let hh = Double(argv[5]) else {
        err("usage: quietwin moveinto <pid|name> <x> <y> <w> <h>"); exit(2)
    }
    clearPausedOnMain(pid)
    let n = moveInto(pid, area: CGRect(x: x, y: y, width: ww, height: hh), verbose: true)
    out("pid \(pid): confined \(n) window(s) into \(Int(x)),\(Int(y)) \(Int(ww))x\(Int(hh))")

case "watchdisp":
    let pid = needPid()
    guard argv.count > 5,
          let x = Double(argv[2]), let y = Double(argv[3]),
          let ww = Double(argv[4]), let hh = Double(argv[5]) else {
        err("usage: quietwin watchdisp <pid|name> <x> <y> <w> <h> [interval]"); exit(2)
    }
    let area = CGRect(x: x, y: y, width: ww, height: hh)
    let requestedInterval = argv.count > 6 ? (Double(argv[6]) ?? 0.35) : 0.35
    let interval = max(0.15, min(requestedInterval, 0.35))

    // Initialize prohibited AppKit + Workspace notification observer so we detect Dock/Cmd+Tab activation immediately
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    let startedAt = CFAbsoluteTimeGetCurrent()
    var recalledByActivation = false

    func recallTargetToMain(reason: String) {
        markPausedOnMain(pid, reason: reason)
        let moved = bringBack(pid, preferredWid: 0, onlyIfOutsideMain: true)
        notifyCursorDaemon(["cmd": "pip", "action": "release", "pid": Int(pid)])
        out("user activated pid \(pid) (\(reason)): brought \(moved) window(s) to main screen and paused confinement")
    }

    let obs = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didActivateApplicationNotification,
        object: nil,
        queue: nil
    ) { note in
        guard CFAbsoluteTimeGetCurrent() - startedAt >= 1.0 else { return }
        if let activated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           activated.processIdentifier == pid {
            clearParkedOnVirtual(pid)
            if !isPausedOnMain(pid) || hasWindowInsideArea(pid, area: area) {
                recalledByActivation = true
                recallTargetToMain(reason: "user activated app")
            }
        }
    }
    defer { NSWorkspace.shared.notificationCenter.removeObserver(obs) }

    out("confining pid \(pid) into \(Int(x)),\(Int(y)) \(Int(ww))x\(Int(hh)) every \(interval)s (auto-recall on user activation)")
    var first = true
    while true {
        if NSRunningApplication(processIdentifier: pid) == nil { break }

        let now = CFAbsoluteTimeGetCurrent()
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        if frontPid == pid && (now - startedAt) >= 1.0 && !isParkedOnVirtual(pid) {
            if !isPausedOnMain(pid) || hasWindowInsideArea(pid, area: area) {
                recallTargetToMain(reason: "frontmost app check")
            }
        } else if !isPausedOnMain(pid) {
            if recalledByActivation { recalledByActivation = false }
            let n = moveInto(pid, area: area)
            if first { out("first pass: \(n) window(s) moved"); first = false }
        } else {
            if first { first = false }
        }

        // Pump RunLoop so NSWorkspace notifications & frontmostApplication stay 100% live
        RunLoop.current.run(until: Date(timeIntervalSinceNow: interval))
    }
    clearPausedOnMain(pid)
    out("target gone, watchdisp exits")

default:
    err("unknown command: \(cmd)")
    exit(2)
}
