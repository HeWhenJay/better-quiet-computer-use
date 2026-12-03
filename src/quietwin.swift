// quietwin — 窗口静默隔离、屏幕探测与前台检查工具（原生编译，毫秒级返回，彻底取代慢速 swift -e）。
//
// 全程不 activate、不 raise、不产生任何键盘或鼠标事件。
//
// 用法：
//   quietwin screens                            输出所有屏幕 JSON（含虚拟屏名称与坐标）
//   quietwin frontmost                          输出当前最前应用名称与 pid（JSON）
//   quietwin list                               列出有窗口的 App（pid\t名称）
//   quietwin windows <pid|name>                 打印该进程所有窗口 id/层级/onscreen/位置
//   quietwin moveinto <pid|name> x y w h        把所有真窗口限制在虚拟屏区域内
//   quietwin watchdisp <pid|name> x y w h [秒]  守护：持续把新弹窗/窗口压回虚拟屏区域
//   quietwin reposition <displayID> x y         动态把已有虚拟屏挪到斜对角安全区（防鼠标滑入）
//   quietwin hide / show / ishidden <pid|name>  AXHidden 操作

import Foundation
import AppKit
import ApplicationServices
import CoreGraphics

func out(_ s: String) { FileHandle.standardOutput.write((s + "\n").data(using: .utf8)!) }
func err(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

func outJson(_ obj: Any) {
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
       let s = String(data: data, encoding: .utf8) {
        out(s)
    }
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

func mainFrame() -> CGRect {
    CGDisplayBounds(CGMainDisplayID())
}

func realWindows(_ pid: pid_t) -> [AXUIElement] {
    windowElements(pid).filter { w in
        let sub = (axCopy(w, kAXSubroleAttribute as String) as? String) ?? ""
        return !sub.isEmpty && sub != "AXUnknown"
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
                var ns = CGSize(width: min(sz.width, maxW), height: min(sz.height, maxH))
                if let v = AXValueCreate(.cgSize, &ns) {
                    _ = AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v)
                }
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

func bringBack(_ pid: pid_t) {
    let f = mainFrame()
    let home = CGPoint(x: max(40, f.midX - 500), y: max(60, f.midY - 340))
    for w in realWindows(pid) {
        setPoint(w, kAXPositionAttribute as String, home)
    }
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

let argv = Array(CommandLine.arguments.dropFirst())
guard let cmd = argv.first else {
    out("usage: quietwin screens | frontmost | list | windows <pid|name> | moveinto <pid> x y w h | watchdisp <pid> x y w h [sec] | reposition <displayID> x y | show <pid> | hide <pid>")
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
    bringBack(pid)
    _ = AXUIElementSetAttributeValue(appElement(pid), "AXHidden" as CFString, kCFBooleanFalse)
    NSRunningApplication(processIdentifier: pid)?.unhide()
    out("pid \(pid): restored")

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
    let interval = argv.count > 6 ? (Double(argv[6]) ?? 0.5) : 0.5
    out("confining pid \(pid) into \(Int(x)),\(Int(y)) \(Int(ww))x\(Int(hh)) every \(interval)s")
    var first = true
    while true {
        if NSRunningApplication(processIdentifier: pid) == nil { break }
        let n = moveInto(pid, area: area)
        if first { out("first pass: \(n) window(s) moved"); first = false }
        Thread.sleep(forTimeInterval: interval)
    }
    out("target gone, watchdisp exits")

default:
    err("unknown command: \(cmd)")
    exit(2)
}
