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
//   quietwin watchdisp <pid|name> x y w h [秒]  智能守护：后台压回虚拟屏、跨 PID 续盯重启；仅用户主动切窗才召回主屏
//   quietwin watchdisp --bundle <bid> x y w h   按 BundleID 跨 PID 持续守护（捕获 App 自重启换新 PID）
//   quietwin launch --app <name|path> [--mode vdisplay|behind] [--vdisplay x,y,w,h] [--grace-ms 4500] [--arg ...]
//   quietwin restart --app <name|path|bundle> [--mode vdisplay|behind] [--vdisplay x,y,w,h] [--grace-ms 4500] [--arg ...]
//   quietwin audit --target-bundle <bid> --baseline-pid <pid> --vdisplay x,y,w,h [--duration-ms 5000]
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

// ------------------------------ Shared Silent Launch/Restart Lease Guard --

enum QuietLaunchMode: String, Codable {
    case vdisplay = "vdisplay"
    case behindFrontmost = "behind"
}

struct LaunchGuardLease: Codable {
    let version: Int
    let bundleId: String
    let mode: String
    let startedAtMs: Int64
    let suppressRecallUntilMs: Int64
    let beforeFrontPid: Int32
    var oldPid: Int32?
    var newPid: Int32?
    let reason: String
}

struct ActionShieldLease: Codable {
    let version: Int
    let pid: Int32
    let bundleId: String
    let startedAtMs: Int64
    let untilMs: Int64
    let reason: String
}

enum QuietLaunchGuard {
    static let switcherBundleIds: Set<String> = [
        "com.apple.dock",
        "com.apple.Spotlight",
        "com.apple.systemuiserver",
        "com.apple.controlcenter",
        "com.raycast.macos",
        "com.runningwithcrayons.Alfred",
        "com.runningwithcrayons.Alfred-3",
    ]

    static var dirURL: URL {
        let dir = URL(fileURLWithPath: "/tmp/quiet-win-guard-\(getuid())", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return dir
    }

    static var actionShieldURL: URL {
        return dirURL.appendingPathComponent("cdp-action-shield.json")
    }

    static func leaseURL(for bundleId: String) -> URL {
        let safe = bundleId.replacingOccurrences(of: "/", with: "_")
        return dirURL.appendingPathComponent("\(safe).json")
    }

    static func nowMs() -> Int64 {
        return Int64(Date().timeIntervalSince1970 * 1000.0)
    }

    static func writeLease(_ lease: LaunchGuardLease) {
        guard !lease.bundleId.isEmpty, let data = try? JSONEncoder().encode(lease) else { return }
        let url = leaseURL(for: lease.bundleId)
        try? data.write(to: url, options: .atomic)
        chmod(url.path, 0o600)
    }

    static func readActiveLease(for bundleId: String) -> LaunchGuardLease? {
        guard !bundleId.isEmpty else { return nil }
        let url = leaseURL(for: bundleId)
        guard let data = try? Data(contentsOf: url),
              let lease = try? JSONDecoder().decode(LaunchGuardLease.self, from: data) else {
            return nil
        }
        if nowMs() > lease.suppressRecallUntilMs {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return lease
    }

    static func readActiveActionShield(forPid pid: pid_t, bundleId: String) -> ActionShieldLease? {
        guard let data = try? Data(contentsOf: actionShieldURL),
              let lease = try? JSONDecoder().decode(ActionShieldLease.self, from: data) else {
            return nil
        }
        if nowMs() > lease.untilMs {
            return nil
        }
        if lease.pid > 0 && pid > 0 && lease.pid != pid {
            if bundleId.isEmpty || lease.bundleId.isEmpty || lease.bundleId != bundleId {
                return nil
            }
        } else if lease.pid <= 0 && !lease.bundleId.isEmpty && !bundleId.isEmpty && lease.bundleId != bundleId {
            return nil
        }
        return lease
    }

    static func clearLease(for bundleId: String) {
        guard !bundleId.isEmpty else { return }
        try? FileManager.default.removeItem(at: leaseURL(for: bundleId))
    }

    /// 正交信号判定本次激活是否源于真实物理用户的切窗操作（Dock 点击 / 菜单栏 / Cmd+Tab / Mission Control / Spotlight），
    /// 通过 .hidSystemState 严格隔离 CDP 合成事件、后台静默注入与前台在别的 App 内正常打字。
    static func isGenuineUserSwitchGesture(targetPid: pid_t = 0, recentSwitcherAtMs: Int64 = 0) -> Bool {
        let src = CGEventSourceStateID.hidSystemState
        let mouseDownAge = CGEventSource.secondsSinceLastEventType(src, eventType: .leftMouseDown)
        let mouseUpAge   = CGEventSource.secondsSinceLastEventType(src, eventType: .leftMouseUp)
        let flagsAge     = CGEventSource.secondsSinceLastEventType(src, eventType: .flagsChanged)
        let keyDownAge   = CGEventSource.secondsSinceLastEventType(src, eventType: .keyDown)

        // Path A: recent physical click on Dock / Cmd+Tab switcher / Stage Manager / Menu Bar / target window
        if min(mouseDownAge, mouseUpAge) < 0.65 {
            if let mouseLoc = CGEvent(source: nil)?.location {
                if mouseLoc.y <= 38.0
                    || isPointInSystemSwitcher(mouseLoc)
                    || (targetPid > 0 && isPointInPidWindow(mouseLoc, pid: targetPid)) {
                    return true
                }
            }
        }
        // Path B: keyboard Cmd+Tab / Cmd+~ release (modifier transition right before activation)
        if flagsAge < 0.55 && keyDownAge < 1.20 {
            return true
        }
        // Path C: just switched from Spotlight / Raycast / Alfred / Dock (Mission Control) with recent physical input
        if recentSwitcherAtMs > 0
            && (nowMs() - recentSwitcherAtMs) < 900
            && min(min(mouseDownAge, mouseUpAge), min(keyDownAge, flagsAge)) < 0.90 {
            return true
        }
        return false
    }

    private static func isPointInPidWindow(_ pt: CGPoint, pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for info in list {
            guard let ownerPid = info[kCGWindowOwnerPID as String] as? Int32,
                  ownerPid == pid,
                  let b = info[kCGWindowBounds as String] as? [String: Double] else { continue }
            let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if rect.width >= 60 && rect.height >= 40 && rect.contains(pt) {
                return true
            }
        }
        return false
    }

    private static func isPointInSystemSwitcher(_ pt: CGPoint) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let owners: Set<String> = ["Dock", "Spotlight", "SystemUIServer", "Control Center", "quiet-cursor"]
        for info in list {
            guard let owner = info[kCGWindowOwnerName as String] as? String,
                  owners.contains(owner) else { continue }
            let layer = info[kCGWindowLayer as String] as? Int ?? -1
            if owner == "Dock" && layer < 10 { continue } // skip desktop wallpaper layer
            guard let b = info[kCGWindowBounds as String] as? [String: Double] else { continue }
            let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if rect.width >= 30 && rect.height >= 24 && rect.insetBy(dx: -10, dy: -10).contains(pt) {
                return true
            }
        }
        return false
    }

    static func evaluateRecallOnActivation(
        app: NSRunningApplication,
        enforceFullLifecycle: Bool = false,
        recentSwitcherAtMs: Int64 = 0
    ) -> (allow: Bool, reason: String) {
        let bundleId = app.bundleIdentifier ?? ""
        let pid = app.processIdentifier
        let userSwitch = isGenuineUserSwitchGesture(targetPid: pid, recentSwitcherAtMs: recentSwitcherAtMs)

        // Gate 1: Active silent launch/restart shield lease
        if !bundleId.isEmpty, readActiveLease(for: bundleId) != nil {
            if userSwitch {
                clearLease(for: bundleId)
                return (true, "user_switch_during_launch_lease")
            }
            return (false, "launch_guard_lease")
        }

        // Gate 2: Active cross-process CDP action shield lease (e.g. click/navigate/new-tab)
        if readActiveActionShield(forPid: pid, bundleId: bundleId) != nil {
            if userSwitch {
                return (true, "user_switch_during_cdp_shield")
            }
            return (false, "cdp_action_shield")
        }

        // Gate 3: Freshly launched process (< 4.5s old) self-activating without user switch gesture
        if let launched = app.launchDate, Date().timeIntervalSince(launched) < 4.5, !userSwitch {
            return (false, "fresh_launch_self_activation")
        }

        // Gate 4: Full-lifecycle HID switch-gesture gate (blocks browser NEW_FOREGROUND_TAB / window.open /
        // window.focus() self-activation even hours after launch while allowing Dock/Cmd+Tab/Spotlight recall)
        if enforceFullLifecycle {
            if userSwitch {
                return (true, "genuine_user_switch")
            }
            return (false, "self_activation_without_user_switch_gesture")
        }

        return (true, "default_allow")
    }

    static func shouldAllowRecallOnActivation(app: NSRunningApplication) -> Bool {
        return evaluateRecallOnActivation(app: app, enforceFullLifecycle: false, recentSwitcherAtMs: 0).allow
    }
}

struct FocusSnapshot {
    let pid: pid_t
    let bundleId: String?
    let appAX: AXUIElement
    let focusedWindowAX: AXUIElement?

    static func capture(excludingBundle excludedBundleId: String, excludingPid: pid_t = 0) -> FocusSnapshot? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != getpid(),
              (excludingPid <= 0 || front.processIdentifier != excludingPid),
              (excludedBundleId.isEmpty || front.bundleIdentifier != excludedBundleId) else { return nil }
        let ax = AXUIElementCreateApplication(front.processIdentifier)
        var winRef: CFTypeRef?
        let ok = AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &winRef) == .success
        let winAX: AXUIElement? = (ok && winRef != nil) ? unsafeBitCast(winRef!, to: AXUIElement.self) : nil
        return FocusSnapshot(pid: front.processIdentifier, bundleId: front.bundleIdentifier, appAX: ax, focusedWindowAX: winAX)
    }

    static func liveFrontmostPid() -> pid_t {
        let sysWide = AXUIElementCreateSystemWide()
        var focusedAppRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(sysWide, kAXFocusedApplicationAttribute as CFString, &focusedAppRef) == .success,
           let raw = focusedAppRef {
            let el = unsafeBitCast(raw, to: AXUIElement.self)
            var p: pid_t = 0
            if AXUIElementGetPid(el, &p) == .success, p > 0 {
                return p
            }
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    }

    /// 仅在当前 WindowServer 实时前台应用确实不是 pid 时才归还焦点；若已是前台，直接返回 false，绝不重复触发激活/置顶。
    @discardableResult
    func restoreFocusIfNeeded() -> Bool {
        guard pid > 0, pid != getpid(), let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else {
            return false
        }
        if Self.liveFrontmostPid() == pid {
            return false
        }
        _ = AXUIElementSetAttributeValue(appAX, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if let win = focusedWindowAX {
            _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementSetAttributeValue(win, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }
        if #available(macOS 14.0, *) {
            _ = running.activate()
        } else {
            _ = running.activate(options: [.activateIgnoringOtherApps])
        }
        return true
    }

    /// 仅做最小 Z-order 窗口抬升（kAXRaiseAction），绝不调用 activate() 或 kAXFrontmostAttribute，用于解决 ShowInactive/弹层遮挡。
    @discardableResult
    func raiseWindowZOrderIfNeeded() -> Bool {
        guard pid > 0, pid != getpid(), let win = focusedWindowAX,
              let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else {
            return false
        }
        return AXUIElementPerformAction(win, kAXRaiseAction as CFString) == .success
    }

    /// 兼容旧调用方：等同于 restoreFocusIfNeeded()。
    func restoreImmediately() {
        _ = restoreFocusIfNeeded()
    }
}

func resolveAppBundle(target: String, explicitBundle: String?) -> (url: URL, bundleId: String, appName: String)? {
    let ws = NSWorkspace.shared
    // 1. Explicit bundle ID
    if let bid = explicitBundle, !bid.isEmpty, let u = ws.urlForApplication(withBundleIdentifier: bid) {
        let name = Bundle(url: u)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle(url: u)?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? u.deletingPathExtension().lastPathComponent
        return (u, bid, name)
    }
    // 2. Direct PID of running app
    if let pid = pid_t(target), let running = NSRunningApplication(processIdentifier: pid),
       let u = running.bundleURL, let bid = running.bundleIdentifier {
        return (u, bid, running.localizedName ?? u.deletingPathExtension().lastPathComponent)
    }
    // 3. Direct .app path
    if target.hasSuffix(".app") && FileManager.default.fileExists(atPath: target) {
        let u = URL(fileURLWithPath: target)
        let b = Bundle(url: u)
        let bid = b?.bundleIdentifier ?? ""
        let name = b?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? b?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? u.deletingPathExtension().lastPathComponent
        if !bid.isEmpty { return (u, bid, name) }
    }
    // 4. Target itself is a bundle ID
    if target.contains("."), let u = ws.urlForApplication(withBundleIdentifier: target) {
        let name = Bundle(url: u)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle(url: u)?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? u.deletingPathExtension().lastPathComponent
        return (u, target, name)
    }
    // 5. Running app by localized name / bundle substring
    for app in ws.runningApplications {
        let ln = app.localizedName ?? ""
        let bid = app.bundleIdentifier ?? ""
        if (!ln.isEmpty && ln.caseInsensitiveCompare(target) == .orderedSame) ||
           (!bid.isEmpty && bid.caseInsensitiveCompare(target) == .orderedSame) {
            if let u = app.bundleURL, !bid.isEmpty {
                return (u, bid, ln.isEmpty ? target : ln)
            }
        }
    }
    // 6. Standard macOS Application directories
    let clean = target.hasSuffix(".app") ? target : "\(target).app"
    let searchDirs = [
        "/Applications",
        "/System/Applications",
        "/System/Applications/Utilities",
        (NSHomeDirectory() as NSString).appendingPathComponent("Applications"),
    ]
    for dir in searchDirs {
        let p = (dir as NSString).appendingPathComponent(clean)
        if FileManager.default.fileExists(atPath: p) {
            let u = URL(fileURLWithPath: p)
            if let bid = Bundle(url: u)?.bundleIdentifier, !bid.isEmpty {
                return (u, bid, u.deletingPathExtension().lastPathComponent)
            }
        }
    }
    // 7. Partial match on running apps
    for app in ws.runningApplications {
        let ln = app.localizedName ?? ""
        let bid = app.bundleIdentifier ?? ""
        if (!ln.isEmpty && ln.localizedCaseInsensitiveContains(target)) ||
           (!bid.isEmpty && bid.localizedCaseInsensitiveContains(target)) {
            if let u = app.bundleURL, !bid.isEmpty {
                return (u, bid, ln.isEmpty ? target : ln)
            }
        }
    }
    return nil
}

func parseRectCSV(_ s: String) -> CGRect? {
    let parts = s.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    guard parts.count == 4, parts[2] > 50, parts[3] > 50 else { return nil }
    return CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
}

final class QuietLaunchEngine {
    let bundleId: String
    let appURL: URL
    let appName: String
    let mode: QuietLaunchMode
    let vdisplayRect: CGRect
    let graceMs: Int64
    let shouldRestart: Bool

    private var baselineFocus: FocusSnapshot?
    private var axObservers: [pid_t: AXObserver] = [:]
    private var savedMainFrames: [CGRect] = []
    private var unhiddenFallbackTriggered = false
    private var focusRestoredCount = 0
    private var zOrderRaiseCount = 0
    private var lastFocusRestoreAtMs: Int64 = 0

    init(bundleId: String, appURL: URL, appName: String, mode: QuietLaunchMode, vdisplayRect: CGRect, graceMs: Int64, shouldRestart: Bool) {
        self.bundleId = bundleId
        self.appURL = appURL
        self.appName = appName
        self.mode = mode
        self.vdisplayRect = vdisplayRect
        self.graceMs = max(1200, min(15000, graceMs))
        self.shouldRestart = shouldRestart
    }

    func execute(extraArgs: [String]) -> [String: Any] {
        let nsApp = NSApplication.shared
        nsApp.setActivationPolicy(.prohibited)

        baselineFocus = FocusSnapshot.capture(excludingBundle: bundleId)
        let oldApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
        let oldPid = oldApps.first?.processIdentifier ?? 0

        if mode == .behindFrontmost && oldPid > 0 {
            savedMainFrames = realWindows(oldPid).compactMap { w in
                guard let p = axPoint(w, kAXPositionAttribute as String),
                      let s = axSizeOf(w), s.width > 80, s.height > 60 else { return nil }
                return CGRect(origin: p, size: s)
            }
        }

        // Step 1: Pre-arm shared launch/restart guard lease BEFORE terminating or launching
        let nowStart = QuietLaunchGuard.nowMs()
        QuietLaunchGuard.writeLease(LaunchGuardLease(
            version: 1,
            bundleId: bundleId,
            mode: mode.rawValue,
            startedAtMs: nowStart,
            suppressRecallUntilMs: nowStart + graceMs + 2500,
            beforeFrontPid: baselineFocus?.pid ?? -1,
            oldPid: oldPid > 0 ? oldPid : nil,
            newPid: nil,
            reason: shouldRestart ? "quiet_restart_app" : "quiet_launch_app"
        ))

        // Step 2: If restarting, terminate existing instance(s) cleanly and wait until fully exited
        if shouldRestart && !oldApps.isEmpty {
            for old in oldApps {
                clearPausedOnMain(old.processIdentifier)
                terminateAndWait(app: old, timeoutMs: 2200)
            }
            // Brief settle for LaunchServices process table
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        }

        // Step 3: Arm zero-millisecond Workspace + KVO interceptors BEFORE calling openApplication
        var launchedPid: pid_t = 0
        var openErrStr: String? = nil
        var tokens: [NSObjectProtocol] = []
        let nc = NSWorkspace.shared.notificationCenter

        let onCandidate: (NSRunningApplication) -> Void = { [weak self] app in
            guard let self = self, app.bundleIdentifier == self.bundleId else { return }
            let pid = app.processIdentifier
            guard pid > 0, (!self.shouldRestart || pid != oldPid) else { return }
            launchedPid = pid
            self.attachAXObserverIfNeeded(pid: pid)
            _ = self.enforcePlacementAndFocus(pid: pid)
        }

        tokens.append(nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                onCandidate(app)
            }
        })
        tokens.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self = self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == self.bundleId else { return }
            if !QuietLaunchGuard.isGenuineUserSwitchGesture() {
                self.restoreBaselineIfStolen(by: app.processIdentifier)
                _ = self.enforcePlacementAndFocus(pid: app.processIdentifier)
            }
        })
        let kvo = NSWorkspace.shared.observe(\.frontmostApplication, options: [.new]) { [weak self] ws, _ in
            guard let self = self,
                  let front = ws.frontmostApplication,
                  front.bundleIdentifier == self.bundleId else { return }
            if !QuietLaunchGuard.isGenuineUserSwitchGesture() {
                self.restoreBaselineIfStolen(by: front.processIdentifier)
                _ = self.enforcePlacementAndFocus(pid: front.processIdentifier)
            }
        }

        defer {
            tokens.forEach { nc.removeObserver($0) }
            kvo.invalidate()
            for obs in axObservers.values {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
            }
            axObservers.removeAll()
        }

        // Step 4: Launch with NSWorkspace.OpenConfiguration (activates=false, hides=true) + framework frame-0 args
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        config.addsToRecentItems = false
        config.promptsUserIfNeeded = false
        config.arguments = buildFrameworkLaunchArgs(extraArgs: extraArgs)

        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, err in
            DispatchQueue.main.async {
                if let err = err { openErrStr = err.localizedDescription }
                if let app = app { onCandidate(app) }
            }
        }

        // Step 5: Dual-speed burst shield (15ms for first 1500ms, then 50ms) to catch splash->main window swaps
        let launchStart = QuietLaunchGuard.nowMs()
        let deadline = launchStart + graceMs
        var settledAt: Int64? = nil
        var finalWinCount = 0

        while QuietLaunchGuard.nowMs() < deadline {
            if let e = openErrStr {
                return ["ok": false, "error": e, "bundleId": bundleId]
            }
            let elapsed = QuietLaunchGuard.nowMs() - launchStart
            let stepSec = (elapsed < 1500) ? 0.015 : 0.050
            RunLoop.main.run(until: Date().addingTimeInterval(stepSec))

            let candidates = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
                .filter { !shouldRestart || $0.processIdentifier != oldPid }
            for app in candidates {
                let pid = app.processIdentifier
                guard pid > 0 else { continue }
                launchedPid = pid
                attachAXObserverIfNeeded(pid: pid)
                let wc = enforcePlacementAndFocus(pid: pid)
                finalWinCount = max(finalWinCount, wc)
                if wc > 0 && settledAt == nil {
                    settledAt = QuietLaunchGuard.nowMs()
                } else if wc == 0 && elapsed > 380 && !unhiddenFallbackTriggered {
                    // macOS 15 SwiftUI hides=true headless trap: unhide via AXHidden=false while AXObserver is armed
                    unhiddenFallbackTriggered = true
                    _ = AXUIElementSetAttributeValue(appElement(pid), "AXHidden" as CFString, kCFBooleanFalse)
                }
            }

            if let seen = settledAt, (QuietLaunchGuard.nowMs() - seen) >= 1100, elapsed >= 1800 {
                break
            }
        }

        // Final placement & focus verification
        if launchedPid > 0 {
            clearPausedOnMain(launchedPid)
            finalWinCount = enforcePlacementAndFocus(pid: launchedPid)
            // Keep trailing 1.5s shield lease so delayed didActivate notifications never trigger false recall
            QuietLaunchGuard.writeLease(LaunchGuardLease(
                version: 1,
                bundleId: bundleId,
                mode: mode.rawValue,
                startedAtMs: launchStart,
                suppressRecallUntilMs: QuietLaunchGuard.nowMs() + 1500,
                beforeFrontPid: baselineFocus?.pid ?? -1,
                oldPid: oldPid > 0 ? oldPid : nil,
                newPid: launchedPid,
                reason: shouldRestart ? "quiet_restart_settled" : "quiet_launch_settled"
            ))
        }

        let afterFrontPid = FocusSnapshot.liveFrontmostPid()
        let afterFront = (afterFrontPid > 0 ? NSRunningApplication(processIdentifier: afterFrontPid) : nil) ?? NSWorkspace.shared.frontmostApplication
        let preserved = (baselineFocus == nil) || (afterFrontPid == baselineFocus?.pid)
        return [
            "ok": launchedPid > 0,
            "bundleId": bundleId,
            "appName": appName,
            "mode": mode.rawValue,
            "oldPid": Int(oldPid),
            "pid": Int(launchedPid),
            "windowsCount": finalWinCount,
            "focusRestoredCount": focusRestoredCount,
            "zOrderRaiseCount": zOrderRaiseCount,
            "frontmostBefore": baselineFocus?.bundleId ?? "",
            "frontmostAfter": afterFront?.localizedName ?? "",
            "frontmostPidAfter": Int(afterFront?.processIdentifier ?? -1),
            "frontmostPreserved": preserved,
        ]
    }

    private func restoreBaselineIfStolen(by pid: pid_t) {
        // 使用 WindowServer 实时 AX 前台查询，避免 NSWorkspace.frontmostApplication 缓存滞后导致连刷计数
        guard FocusSnapshot.liveFrontmostPid() == pid else { return }
        guard !QuietLaunchGuard.isGenuineUserSwitchGesture() else { return }
        let now = QuietLaunchGuard.nowMs()
        guard (now - lastFocusRestoreAtMs) >= 60 else { return }
        if baselineFocus?.restoreFocusIfNeeded() == true {
            lastFocusRestoreAtMs = now
            focusRestoredCount += 1
        }
    }

    @discardableResult
    private func enforcePlacementAndFocus(pid: pid_t) -> Int {
        restoreBaselineIfStolen(by: pid)
        let wins = realWindows(pid)
        guard !wins.isEmpty else { return 0 }

        let appEl = appElement(pid)
        switch mode {
        case .vdisplay:
            _ = moveInto(pid, area: vdisplayRect, verbose: false)
            _ = AXUIElementSetAttributeValue(appEl, "AXHidden" as CFString, kCFBooleanFalse)
        case .behindFrontmost:
            for (idx, w) in wins.enumerated() where idx < savedMainFrames.count {
                setPoint(w, kAXPositionAttribute as String, savedMainFrames[idx].origin)
                setSize(w, savedMainFrames[idx].size)
            }
            _ = AXUIElementSetAttributeValue(appEl, "AXHidden" as CFString, kCFBooleanFalse)
            if let base = baselineFocus {
                if FocusSnapshot.liveFrontmostPid() == base.pid {
                    if base.raiseWindowZOrderIfNeeded() {
                        zOrderRaiseCount += 1
                    }
                } else {
                    restoreBaselineIfStolen(by: pid)
                }
            }
        }
        restoreBaselineIfStolen(by: pid)
        return wins.count
    }

    private func attachAXObserverIfNeeded(pid: pid_t) {
        guard axObservers[pid] == nil else { return }
        var observer: AXObserver?
        let cb: AXObserverCallback = { _, element, _, refcon in
            guard let refcon = refcon else { return }
            let engine = Unmanaged<QuietLaunchEngine>.fromOpaque(refcon).takeUnretainedValue()
            var p: pid_t = 0
            AXUIElementGetPid(element, &p)
            if p > 0 { _ = engine.enforcePlacementAndFocus(pid: p) }
        }
        guard AXObserverCreate(pid, cb, &observer) == .success, let obs = observer else { return }
        let appEl = appElement(pid)
        let ptr = Unmanaged.passUnretained(self).toOpaque()
        let notifs: [String] = [
            kAXWindowCreatedNotification as String,
            kAXMainWindowChangedNotification as String,
            kAXFocusedWindowChangedNotification as String,
            kAXApplicationActivatedNotification as String,
            kAXApplicationShownNotification as String,
        ]
        var added = 0
        for n in notifs {
            let rc = AXObserverAddNotification(obs, appEl, n as CFString, ptr)
            if rc == .success || rc == .notificationAlreadyRegistered { added += 1 }
        }
        guard added > 0 else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        axObservers[pid] = obs
    }

    private func buildFrameworkLaunchArgs(extraArgs: [String]) -> [String] {
        var args = extraArgs
        guard mode == .vdisplay else { return args }
        let tx = Int(vdisplayRect.origin.x + 24)
        let ty = Int(vdisplayRect.origin.y + 24)
        let fwPath = appURL.appendingPathComponent("Contents/Frameworks").path
        let items = (try? FileManager.default.contentsOfDirectory(atPath: fwPath)) ?? []
        let isChromium = items.contains { $0.contains("Electron Framework") || $0.contains("Chrome Framework") || $0.contains("Chromium Framework") }
        let isQt = items.contains { $0.hasPrefix("QtGui") || $0.hasPrefix("QtCore") }
        if isChromium {
            if !args.contains(where: { $0.hasPrefix("--window-position=") }) {
                args.append("--window-position=\(tx),\(ty)")
            }
        } else if isQt {
            if !args.contains("-qwindowgeometry") {
                args.append(contentsOf: ["-qwindowgeometry", "1280x800+\(tx)+\(ty)"])
            }
        } else {
            if !args.contains("-ApplePersistenceIgnoreState") {
                args.append(contentsOf: ["-ApplePersistenceIgnoreState", "YES"])
            }
        }
        return args
    }

    private func terminateAndWait(app: NSRunningApplication, timeoutMs: Int64) {
        let pid = app.processIdentifier
        _ = app.terminate()
        let start = QuietLaunchGuard.nowMs()
        while !app.isTerminated && (QuietLaunchGuard.nowMs() - start) < timeoutMs {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        if !app.isTerminated {
            _ = app.forceTerminate()
            let wait2 = QuietLaunchGuard.nowMs()
            while !app.isTerminated && (QuietLaunchGuard.nowMs() - wait2) < 600 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
        if !app.isTerminated && pid > 0 {
            kill(pid, SIGKILL)
            let wait3 = QuietLaunchGuard.nowMs()
            while kill(pid, 0) == 0 && (QuietLaunchGuard.nowMs() - wait3) < 400 {
                usleep(15_000)
            }
        }
    }
}

func runLaunchAudit(targetBundle: String, baselinePid: pid_t, vdisplayRect: CGRect, durationMs: Int64) {
    let mainRect = CGDisplayBounds(CGMainDisplayID())
    let start = QuietLaunchGuard.nowMs()
    var totalSamples = 0
    var focusStolenSamples = 0
    var mainTopIntrusionSamples = 0
    var finalVDisplayWindows = 0
    var observedPids: Set<Int> = []

    while (QuietLaunchGuard.nowMs() - start) < durationMs {
        totalSamples += 1
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        if baselinePid > 0 && frontPid != baselinePid {
            focusStolenSamples += 1
        }
        let targetApps = NSRunningApplication.runningApplications(withBundleIdentifier: targetBundle)
        let targetPids = Set(targetApps.map { Int($0.processIdentifier) })
        observedPids.formUnion(targetPids)

        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            var seenBaseline = false
            var vdCount = 0
            for info in list {
                let layer = info[kCGWindowLayer as String] as? Int ?? -1
                if layer != 0 { continue }
                let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
                if alpha <= 0.05 { continue }
                let owner = info[kCGWindowOwnerPID as String] as? Int ?? 0
                let b = info[kCGWindowBounds as String] as? [String: Double] ?? [:]
                let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
                if rect.width < 120 || rect.height < 80 { continue }

                if owner == Int(baselinePid) {
                    seenBaseline = true
                }
                if targetPids.contains(owner) {
                    if vdisplayRect.intersects(rect) {
                        vdCount += 1
                    }
                    if mainRect.intersects(rect) && !seenBaseline {
                        mainTopIntrusionSamples += 1
                    }
                }
            }
            finalVDisplayWindows = vdCount
        }
        usleep(5_000) // 200Hz (5ms) high-frequency Z-order audit
    }

    let finalFront = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
    let passed = (mainTopIntrusionSamples == 0) && (focusStolenSamples <= 3) && (baselinePid <= 0 || finalFront == baselinePid)
    outJson([
        "ok": true,
        "passed": passed,
        "targetBundle": targetBundle,
        "baselinePid": Int(baselinePid),
        "finalFrontmostPid": Int(finalFront),
        "totalSamples": totalSamples,
        "focusStolenSamples": focusStolenSamples,
        "mainTopIntrusionSamples": mainTopIntrusionSamples,
        "finalVDisplayWindows": finalVDisplayWindows,
        "observedPids": Array(observedPids).sorted(),
    ])
    exit(passed ? 0 : 1)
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

/// 仅将指定 CGWindowID 集合内的窗口限制在虚拟屏区域内，绝不触碰同一进程下用户自己的主屏窗口。
@discardableResult
func moveWindowsByIds(_ pid: pid_t, wids: Set<Int>, area: CGRect, verbose: Bool = false) -> Int {
    guard !wids.isEmpty else { return 0 }
    let pad: CGFloat = 24
    let target = CGPoint(x: area.minX + pad, y: area.minY + pad)
    var n = 0
    for w in realWindows(pid) {
        let wid = axWindowId(w)
        guard wid > 0 && wids.contains(wid) else { continue }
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
                out("  moved wid=\(wid) -> \(Int(p.x)),\(Int(p.y))")
            }
        }
    }
    return n
}

struct HostGuardConfigPayload: Codable {
    struct RectObj: Codable {
        let x: Double
        let y: Double
        let w: Double
        let h: Double
    }
    let pid: Int32?
    let bundleId: String?
    let vdisplay: RectObj?
    let agentWids: [Int]?
    let updatedAtMs: Int64?
}

/// 宿主机日常浏览器（host-cdp / host-applescript）专属零抢焦回弹护盾：
/// - 仅在存在有效 ActionShieldLease 且用户当前未主动使用该浏览器时介入；
/// - 同时监听 NSWorkspace 激活、AXObserver 事件与 CGWindowList Z-order 弹层（覆盖 ShowInactive）；
/// - 仅将 agentWids 中的 Agent 离屏窗口锁回虚拟屏，绝不移动或影响用户自己的主屏浏览器窗口。
final class HostFocusGuardDaemon {
    let bundleId: String
    var targetPid: pid_t
    let pinnedPid: Bool
    let configPath: String
    let pidFilePath: String
    let idleExitMs: Int64

    var vdisplayRect: CGRect?
    var agentWids: Set<Int> = []
    private var lastConfigMtime: TimeInterval = 0

    var lastUserFrontFocus: FocusSnapshot?
    var userOwnsHostBrowser: Bool = false
    var lastSwitcherAtMs: Int64 = 0
    private var lastActivityAtMs: Int64 = QuietLaunchGuard.nowMs()
    private var lastRestoreAtMs: Int64 = 0
    private var axObserver: AXObserver?
    private var axObservedPid: pid_t = 0
    private var mainRect: CGRect = CGDisplayBounds(CGMainDisplayID())

    init(bundleId: String, pid: pid_t, pinnedPid: Bool, vdisplay: CGRect?, configPath: String, pidFilePath: String, idleExitSec: Double) {
        self.bundleId = bundleId
        self.targetPid = pid
        self.pinnedPid = pinnedPid
        self.vdisplayRect = vdisplay
        self.configPath = configPath
        self.pidFilePath = pidFilePath
        self.idleExitMs = Int64(max(60.0, idleExitSec) * 1000.0)
    }

    private static func isExistingGuardAlive(pidFilePath: String) -> Bool {
        guard let raw = try? String(contentsOfFile: pidFilePath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let oldPid = pid_t(raw),
              oldPid > 1,
              oldPid != getpid(),
              kill(oldPid, 0) == 0 else { return false }
        var buf = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(oldPid, &buf, UInt32(buf.count))
        if len > 0 {
            let path = String(cString: buf)
            return path.hasSuffix("/quietwin")
        }
        return true
    }

    private func reloadConfigIfChanged() {
        guard !configPath.isEmpty,
              let attrs = try? FileManager.default.attributesOfItem(atPath: configPath),
              let mod = attrs[.modificationDate] as? Date else { return }
        let mtime = mod.timeIntervalSince1970
        if mtime <= lastConfigMtime { return }
        lastConfigMtime = mtime
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: configPath)),
              let cfg = try? JSONDecoder().decode(HostGuardConfigPayload.self, from: data) else { return }
        if !pinnedPid, let p = cfg.pid, p > 0 {
            targetPid = p
        }
        if let r = cfg.vdisplay, r.w >= 200, r.h >= 150 {
            vdisplayRect = CGRect(x: r.x, y: r.y, width: r.w, height: r.h)
        }
        if let wids = cfg.agentWids {
            agentWids = Set(wids.filter { $0 > 0 })
        }
        lastActivityAtMs = QuietLaunchGuard.nowMs()
    }

    private func resolveLiveTargetPid() -> pid_t {
        if targetPid > 0 {
            if NSRunningApplication(processIdentifier: targetPid) != nil || kill(targetPid, 0) == 0 {
                return targetPid
            }
            if pinnedPid {
                return 0
            }
        }
        if !bundleId.isEmpty,
           let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first {
            targetPid = running.processIdentifier
            return targetPid
        }
        return 0
    }

    private func hasActiveShield(for pid: pid_t) -> Bool {
        if QuietLaunchGuard.readActiveActionShield(forPid: pid, bundleId: bundleId) != nil {
            lastActivityAtMs = QuietLaunchGuard.nowMs()
            return true
        }
        return false
    }

    private func isTargetAboveUserFocus(targetPid: pid_t, focusPid: pid_t) -> Bool {
        guard targetPid > 0, focusPid > 0, targetPid != focusPid else { return false }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        var seenTargetOnMain = false
        for info in list {
            let layer = info[kCGWindowLayer as String] as? Int ?? -1
            if layer != 0 { continue }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            if alpha <= 0.05 { continue }
            let owner = info[kCGWindowOwnerPID as String] as? Int32 ?? 0
            let b = info[kCGWindowBounds as String] as? [String: Double] ?? [:]
            let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if rect.width < 120 || rect.height < 80 { continue }
            if owner == focusPid {
                return seenTargetOnMain
            }
            if owner == targetPid {
                // mainRect 与 vdisplayRect 均为 Quartz 全局左上原点坐标：
                // 仅当窗口与主屏交集达到显著尺寸（>=80x60）且主体并不在虚拟屏内（vArea < mainArea）时，才判定为主屏侵扰。
                let mainInter = mainRect.intersection(rect)
                if !mainInter.isNull && mainInter.width >= 80 && mainInter.height >= 60 {
                    if let area = vdisplayRect {
                        let vInter = area.intersection(rect)
                        let mainArea = mainInter.width * mainInter.height
                        let vArea = vInter.isNull ? 0.0 : (vInter.width * vInter.height)
                        if vArea >= mainArea {
                            continue
                        }
                    }
                    seenTargetOnMain = true
                }
            }
        }
        return false
    }

    private func isVirtualDisplayStillPresent(_ area: CGRect) -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &count) == .success, count > 0 else { return false }
        let mainId = CGMainDisplayID()
        for i in 0..<Int(count) {
            if ids[i] == mainId { continue }
            let b = CGDisplayBounds(ids[i])
            if !b.intersection(area).isNull && b.intersection(area).width >= 100 && b.intersection(area).height >= 100 {
                return true
            }
        }
        return false
    }

    private func confineAgentWidsIfNeeded(_ pid: pid_t) {
        guard let area = vdisplayRect, !agentWids.isEmpty, pid > 0 else { return }
        if !isVirtualDisplayStillPresent(area) {
            vdisplayRect = nil
            agentWids.removeAll()
            out("guard-host detected virtual display closed; cleared stale vdisplayRect")
            return
        }
        _ = moveWindowsByIds(pid, wids: agentWids, area: area)
    }

    func suppressHostIntrusion(reason: String) {
        let pid = resolveLiveTargetPid()
        guard pid > 0 else { return }
        reloadConfigIfChanged()
        confineAgentWidsIfNeeded(pid)

        guard !userOwnsHostBrowser else { return }
        guard hasActiveShield(for: pid) else { return }

        if QuietLaunchGuard.isGenuineUserSwitchGesture(targetPid: pid, recentSwitcherAtMs: lastSwitcherAtMs) {
            userOwnsHostBrowser = true
            return
        }

        let now = QuietLaunchGuard.nowMs()
        if (now - lastRestoreAtMs) < 60 { return }
        if let snap = lastUserFrontFocus, NSRunningApplication(processIdentifier: snap.pid) != nil {
            let liveFront = FocusSnapshot.liveFrontmostPid()
            if reason == "poll_zorder_popover" && liveFront == snap.pid {
                if snap.raiseWindowZOrderIfNeeded() {
                    lastRestoreAtMs = now
                    out("guard-host raised z-order for pid=\(snap.pid) over \(bundleId) (pid=\(pid))")
                }
            } else if snap.restoreFocusIfNeeded() {
                lastRestoreAtMs = now
                out("guard-host suppressed \(bundleId) (pid=\(pid)) via \(reason); restored pid=\(snap.pid)")
            }
        }
    }

    private func installAXObserver(for pid: pid_t) {
        guard pid > 0, pid != axObservedPid else { return }
        if let old = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(old), .defaultMode)
            axObserver = nil
            axObservedPid = 0
        }
        var obs: AXObserver?
        let cb: AXObserverCallback = { _, _, notif, refcon in
            guard let refcon = refcon else { return }
            let daemon = Unmanaged<HostFocusGuardDaemon>.fromOpaque(refcon).takeUnretainedValue()
            let n = notif as String
            daemon.suppressHostIntrusion(reason: "ax:\(n)")
        }
        guard AXObserverCreate(pid, cb, &obs) == .success, let observer = obs else { return }
        let appEl = appElement(pid)
        let ptr = Unmanaged.passUnretained(self).toOpaque()
        let notifs: [String] = [
            kAXApplicationActivatedNotification as String,
            kAXWindowCreatedNotification as String,
            kAXMainWindowChangedNotification as String,
            kAXFocusedWindowChangedNotification as String,
        ]
        var added = 0
        for n in notifs {
            let rc = AXObserverAddNotification(observer, appEl, n as CFString, ptr)
            if rc == .success || rc == .notificationAlreadyRegistered { added += 1 }
        }
        guard added > 0 else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        axObserver = observer
        axObservedPid = pid
    }

    func run() {
        if !pidFilePath.isEmpty && Self.isExistingGuardAlive(pidFilePath: pidFilePath) {
            out("guard-host already running for \(bundleId)")
            return
        }
        if !pidFilePath.isEmpty {
            let dir = URL(fileURLWithPath: pidFilePath).deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? "\(getpid())\n".write(toFile: pidFilePath, atomically: true, encoding: .utf8)
            chmod(pidFilePath, 0o600)
        }
        defer {
            if !pidFilePath.isEmpty {
                if let raw = try? String(contentsOfFile: pidFilePath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                   raw == "\(getpid())" {
                    unlink(pidFilePath)
                }
            }
            if let obs = axObserver {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
            }
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        reloadConfigIfChanged()
        let initialPid = resolveLiveTargetPid()
        if let front = NSWorkspace.shared.frontmostApplication {
            let fPid = front.processIdentifier
            let fBundle = front.bundleIdentifier ?? ""
            let frontMatches = (initialPid > 0) ? (fPid == initialPid) : (!bundleId.isEmpty && fBundle == bundleId)
            if frontMatches {
                userOwnsHostBrowser = true
            } else if fPid != getpid() {
                userOwnsHostBrowser = false
                lastUserFrontFocus = FocusSnapshot.capture(
                    excludingBundle: initialPid > 0 ? "" : bundleId,
                    excludingPid: initialPid
                )
            }
        }
        if initialPid > 0 { installAXObserver(for: initialPid) }

        let nc = NSWorkspace.shared.notificationCenter
        let activateObs = nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self = self,
                  let activated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let actPid = activated.processIdentifier
            let actBundle = activated.bundleIdentifier ?? ""
            let livePid = self.resolveLiveTargetPid()
            let isTarget = (livePid > 0) ? (actPid == livePid) : (!self.bundleId.isEmpty && actBundle == self.bundleId)

            if !isTarget {
                if QuietLaunchGuard.switcherBundleIds.contains(actBundle) {
                    self.lastSwitcherAtMs = QuietLaunchGuard.nowMs()
                } else if actPid != getpid() {
                    self.userOwnsHostBrowser = false
                    if let snap = FocusSnapshot.capture(
                        excludingBundle: livePid > 0 ? "" : self.bundleId,
                        excludingPid: livePid
                    ) {
                        self.lastUserFrontFocus = snap
                    }
                }
                return
            }

            if self.userOwnsHostBrowser {
                return
            }
            if self.hasActiveShield(for: actPid) {
                if QuietLaunchGuard.isGenuineUserSwitchGesture(targetPid: actPid, recentSwitcherAtMs: self.lastSwitcherAtMs) {
                    self.userOwnsHostBrowser = true
                } else {
                    self.suppressHostIntrusion(reason: "workspace_activate")
                }
            } else {
                // No active CDP shield -> normal user activation of everyday browser
                self.userOwnsHostBrowser = true
            }
        }
        defer { nc.removeObserver(activateObs) }

        out("guard-host started bundle=\(bundleId) pid=\(initialPid) idleExitSec=\(Int(idleExitMs / 1000))")
        while true {
            reloadConfigIfChanged()
            let livePid = resolveLiveTargetPid()
            if livePid <= 0 {
                out("guard-host target exited, stopping")
                break
            }
            if livePid != axObservedPid {
                installAXObserver(for: livePid)
            }

            let now = QuietLaunchGuard.nowMs()
            let frontApp = NSWorkspace.shared.frontmostApplication
            let frontPid = frontApp?.processIdentifier ?? 0
            let frontBundle = frontApp?.bundleIdentifier ?? ""
            let frontIsTarget = (livePid > 0) ? (frontPid == livePid) : (!bundleId.isEmpty && frontBundle == bundleId)

            if !frontIsTarget && frontPid > 0 && frontPid != getpid() {
                if QuietLaunchGuard.switcherBundleIds.contains(frontBundle) {
                    lastSwitcherAtMs = now
                } else {
                    userOwnsHostBrowser = false
                    if lastUserFrontFocus == nil || lastUserFrontFocus?.pid != frontPid {
                        if let snap = FocusSnapshot.capture(
                            excludingBundle: livePid > 0 ? "" : bundleId,
                            excludingPid: livePid
                        ) {
                            lastUserFrontFocus = snap
                        }
                    }
                }
            }

            let inShield = hasActiveShield(for: livePid)
            if !agentWids.isEmpty && vdisplayRect != nil {
                confineAgentWidsIfNeeded(livePid)
            }

            if inShield && !userOwnsHostBrowser {
                mainRect = CGDisplayBounds(CGMainDisplayID())
                if frontIsTarget {
                    suppressHostIntrusion(reason: "poll_frontmost")
                } else if let snap = lastUserFrontFocus, isTargetAboveUserFocus(targetPid: livePid, focusPid: snap.pid) {
                    suppressHostIntrusion(reason: "poll_zorder_popover")
                }
            }

            if !inShield && ((now - lastActivityAtMs) > idleExitMs || (agentWids.isEmpty && (now - lastActivityAtMs) > 15_000)) {
                out("guard-host idle timeout reached, exiting cleanly")
                break
            }

            let step = inShield ? 0.018 : 0.25
            RunLoop.current.run(until: Date(timeIntervalSinceNow: step))
        }
    }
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

func isRectIntersectingPhysicalScreen(_ rect: CGRect, virtualArea: CGRect) -> Bool {
    guard rect.width >= 80, rect.height >= 60 else { return false }
    var ids = [CGDirectDisplayID](repeating: 0, count: 32)
    var count: UInt32 = 0
    if CGGetActiveDisplayList(32, &ids, &count) == .success && count > 0 {
        for i in 0..<Int(count) {
            let b = CGDisplayBounds(ids[i])
            // Skip virtual display bounds matching the confined area
            if abs(b.origin.x - virtualArea.origin.x) < 20 && abs(b.origin.y - virtualArea.origin.y) < 20 {
                continue
            }
            let inter = b.intersection(rect)
            if !inter.isNull && inter.width >= min(100, rect.width * 0.25) && inter.height >= min(70, rect.height * 0.25) {
                return true
            }
        }
        return false
    }
    let mainB = CGDisplayBounds(CGMainDisplayID())
    let inter = mainB.intersection(rect)
    return !inter.isNull && inter.width >= 80 && inter.height >= 60
}

enum UserManualMoveState {
    case none
    case activelyDragging
    case movedToMainScreen
}

func topNormalWindowPidAt(_ pt: CGPoint) -> pid_t {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return 0
    }
    for info in list {
        let layer = info[kCGWindowLayer as String] as? Int ?? -1
        if layer != 0 { continue }
        let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
        if alpha <= 0.05 { continue }
        guard let b = info[kCGWindowBounds as String] as? [String: Double],
              let owner = info[kCGWindowOwnerPID as String] as? Int32 else { continue }
        let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        if r.width >= 60 && r.height >= 40 && r.contains(pt) {
            return owner
        }
    }
    return 0
}

/// 检测用户是否正在用物理鼠标/调度中心（Mission Control）手动把受控窗口从虚拟屏拖回物理主屏。
/// 仅针对曾经已被关入虚拟屏（knownConfinedWids）的已有窗口生效，且要求真实物理拖拽（leftMouseDragged）
/// 与顶层命中或调度中心上下文，绝不误放后台 App 在别的窗口后面自发跳回主屏。
func detectUserManualMoveOutOfVirtual(
    pid: pid_t,
    area: CGRect,
    knownConfinedWids: inout Set<Int>,
    recentSwitcherAtMs: Int64
) -> UserManualMoveState {
    let src = CGEventSourceStateID.hidSystemState
    let leftButtonDown = CGEventSource.buttonState(src, button: .left)
    let mouseDragAge = CGEventSource.secondsSinceLastEventType(src, eventType: .leftMouseDragged)
    let recentDrag = leftButtonDown ? (mouseDragAge < 0.65) : (mouseDragAge < 0.95)
    let recentMissionControl = recentSwitcherAtMs > 0 && (QuietLaunchGuard.nowMs() - recentSwitcherAtMs) < 2500
    let mouseLoc = CGEvent(source: nil)?.location
    let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    let topPidAtCursor: pid_t = mouseLoc.map { topNormalWindowPidAt($0) } ?? 0

    var currentInsideWids: Set<Int> = []
    var sawDragging = false
    var sawDroppedOnMain = false

    for w in realWindows(pid) {
        let wid = axWindowId(w)
        guard let pt = axPoint(w, kAXPositionAttribute as String),
              let sz = axSizeOf(w), sz.width >= 100, sz.height >= 70 else { continue }
        let rect = CGRect(origin: pt, size: sz)
        let insideArea = area.contains(CGPoint(x: pt.x + 8, y: pt.y + 8))
        if insideArea {
            if wid > 0 { currentInsideWids.insert(wid) }
            continue
        }

        // Window is currently outside the virtual display area.
        let wasConfined = (wid > 0) ? knownConfinedWids.contains(wid) : !knownConfinedWids.isEmpty
        guard wasConfined else { continue }

        let cursorOnWindow: Bool = {
            guard let loc = mouseLoc else { return false }
            return rect.insetBy(dx: -36, dy: -36).contains(loc)
        }()
        let userOwnsTargetUnderCursor = cursorOnWindow && (frontPid == pid || topPidAtCursor == pid)
        let onPhysical = isRectIntersectingPhysicalScreen(rect, virtualArea: area)

        if leftButtonDown && ((recentDrag && userOwnsTargetUnderCursor) || recentMissionControl) {
            sawDragging = true
        } else if onPhysical && ((recentDrag && userOwnsTargetUnderCursor) || recentMissionControl) {
            sawDroppedOnMain = true
        }
    }

    knownConfinedWids.formUnion(currentInsideWids)
    if sawDragging { return .activelyDragging }
    if sawDroppedOnMain { return .movedToMainScreen }
    return .none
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
NSApplication.shared.setActivationPolicy(.prohibited)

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

case "launch", "restart":
    let isRestart = (cmd == "restart")
    var targetApp = ""
    var explicitBundle: String? = nil
    var modeStr = "vdisplay"
    var vdispStr = ""
    var graceMs: Int64 = 4500
    var extraArgs: [String] = []
    var i = 1
    while i < argv.count {
        let a = argv[i]
        let next = (i + 1 < argv.count) ? argv[i + 1] : nil
        if a == "--app", let v = next { targetApp = v; i += 2 }
        else if a == "--bundle", let v = next { explicitBundle = v; i += 2 }
        else if a == "--mode", let v = next { modeStr = v.lowercased(); i += 2 }
        else if a == "--vdisplay", let v = next { vdispStr = v; i += 2 }
        else if a == "--grace-ms", let v = next, let g = Int64(v) { graceMs = g; i += 2 }
        else if a == "--arg", let v = next { extraArgs.append(v); i += 2 }
        else { if targetApp.isEmpty { targetApp = a }; i += 1 }
    }
    guard let resolved = resolveAppBundle(target: targetApp, explicitBundle: explicitBundle) else {
        outJson(["ok": false, "error": "could not resolve application bundle for '\(targetApp.isEmpty ? (explicitBundle ?? "") : targetApp)'"])
        exit(2)
    }
    let launchMode: QuietLaunchMode = (modeStr == "behind" || modeStr == "behind_frontmost") ? .behindFrontmost : .vdisplay
    var vRect = parseRectCSV(vdispStr) ?? CGRect(x: 1590, y: 1076, width: 1920, height: 1080)
    if vdispStr.isEmpty {
        for s in NSScreen.screens where s.localizedName.contains("VirtualDisplay") {
            let num = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            if num != 0 { vRect = CGDisplayBounds(num); break }
        }
    }
    let engine = QuietLaunchEngine(
        bundleId: resolved.bundleId,
        appURL: resolved.url,
        appName: resolved.appName,
        mode: launchMode,
        vdisplayRect: vRect,
        graceMs: graceMs,
        shouldRestart: isRestart
    )
    let result = engine.execute(extraArgs: extraArgs)
    outJson(result)
    exit((result["ok"] as? Bool ?? false) ? 0 : 1)

case "audit":
    var targetBundle = ""
    var baselinePid: pid_t = 0
    var vdispStr = ""
    var durationMs: Int64 = 5000
    var i = 1
    while i < argv.count {
        let a = argv[i]
        let next = (i + 1 < argv.count) ? argv[i + 1] : nil
        if a == "--target-bundle", let v = next { targetBundle = v; i += 2 }
        else if a == "--baseline-pid", let v = next, let p = pid_t(v) { baselinePid = p; i += 2 }
        else if a == "--vdisplay", let v = next { vdispStr = v; i += 2 }
        else if a == "--duration-ms", let v = next, let d = Int64(v) { durationMs = d; i += 2 }
        else { i += 1 }
    }
    guard !targetBundle.isEmpty else {
        err("usage: quietwin audit --target-bundle <bundleId> --baseline-pid <pid> --vdisplay x,y,w,h [--duration-ms 5000]")
        exit(2)
    }
    let vRect = parseRectCSV(vdispStr) ?? CGRect(x: 1590, y: 1076, width: 1920, height: 1080)
    runLaunchAudit(targetBundle: targetBundle, baselinePid: baselinePid, vdisplayRect: vRect, durationMs: durationMs)

case "watchdisp":
    var watchedBundleId = ""
    var initialPid: pid_t = 0
    var coordStartIdx = 2
    if argv.count > 2 && argv[1] == "--bundle" {
        watchedBundleId = argv[2]
        coordStartIdx = 3
        initialPid = NSRunningApplication.runningApplications(withBundleIdentifier: watchedBundleId).first?.processIdentifier ?? 0
    } else {
        initialPid = needPid()
        watchedBundleId = NSRunningApplication(processIdentifier: initialPid)?.bundleIdentifier ?? ""
        coordStartIdx = 2
    }
    guard argv.count > coordStartIdx + 3,
          let x = Double(argv[coordStartIdx]),
          let y = Double(argv[coordStartIdx + 1]),
          let ww = Double(argv[coordStartIdx + 2]),
          let hh = Double(argv[coordStartIdx + 3]) else {
        err("usage: quietwin watchdisp <pid|name|--bundle bundleId> <x> <y> <w> <h> [interval]"); exit(2)
    }
    let area = CGRect(x: x, y: y, width: ww, height: hh)
    let requestedInterval = argv.count > coordStartIdx + 4 ? (Double(argv[coordStartIdx + 4]) ?? 0.30) : 0.30
    let steadyInterval = max(0.15, min(requestedInterval, 0.35))

    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    var activePid: pid_t = initialPid
    let startedAt = CFAbsoluteTimeGetCurrent()
    var burstUntilMs: Int64 = QuietLaunchGuard.nowMs() + 2500
    var exitGraceUntilMs: Int64 = 0
    var preservedFocusOnExit: FocusSnapshot? = nil
    var lastUserFrontFocus: FocusSnapshot? = FocusSnapshot.capture(excludingBundle: watchedBundleId, excludingPid: activePid)
    var lastSwitcherAtMs: Int64 = 0
    var exitSource: DispatchSourceProcess? = nil

    func restorePreviousUserFocus() {
        if let snap = lastUserFrontFocus, NSRunningApplication(processIdentifier: snap.pid) != nil {
            snap.restoreImmediately()
            return
        }
        if let snap = preservedFocusOnExit, NSRunningApplication(processIdentifier: snap.pid) != nil {
            snap.restoreImmediately()
            return
        }
        if let lease = QuietLaunchGuard.readActiveLease(for: watchedBundleId), lease.beforeFrontPid > 0 {
            let beforeAX = AXUIElementCreateApplication(lease.beforeFrontPid)
            _ = AXUIElementSetAttributeValue(beforeAX, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
    }

    func recallTargetToMain(_ pid: pid_t, reason: String) {
        markPausedOnMain(pid, reason: reason)
        let moved = bringBack(pid, preferredWid: 0, onlyIfOutsideMain: true)
        notifyCursorDaemon(["cmd": "pip", "action": "release", "pid": Int(pid)])
        out("user activated pid \(pid) (\(reason)): brought \(moved) window(s) to main screen and paused confinement")
    }

    func armExitSource(for pid: pid_t) {
        exitSource?.cancel()
        exitSource = nil
        guard pid > 0, !watchedBundleId.isEmpty else { return }
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        src.setEventHandler {
            // Kernel-level NOTE_EXIT: target exited -> immediately pre-arm 7s auto-respawn shield!
            preservedFocusOnExit = FocusSnapshot.capture(excludingBundle: watchedBundleId)
            let now = QuietLaunchGuard.nowMs()
            burstUntilMs = now + 7000
            exitGraceUntilMs = now + 8000
            if QuietLaunchGuard.readActiveLease(for: watchedBundleId) == nil {
                QuietLaunchGuard.writeLease(LaunchGuardLease(
                    version: 1,
                    bundleId: watchedBundleId,
                    mode: QuietLaunchMode.vdisplay.rawValue,
                    startedAtMs: now,
                    suppressRecallUntilMs: now + 7000,
                    beforeFrontPid: preservedFocusOnExit?.pid ?? -1,
                    oldPid: pid,
                    newPid: nil,
                    reason: "watchdisp_auto_respawn_shield"
                ))
            }
            out("target pid \(pid) (\(watchedBundleId)) exited; armed 7s cross-PID respawn shield")
        }
        src.resume()
        exitSource = src
    }

    if activePid > 0 { armExitSource(for: activePid) }

    let nc = NSWorkspace.shared.notificationCenter
    let launchObs = nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { note in
        guard !watchedBundleId.isEmpty,
              let launched = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              launched.bundleIdentifier == watchedBundleId else { return }
        let newPid = launched.processIdentifier
        guard newPid > 0 else { return }
        activePid = newPid
        exitGraceUntilMs = 0
        burstUntilMs = QuietLaunchGuard.nowMs() + 5000
        clearPausedOnMain(newPid)
        armExitSource(for: newPid)
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == newPid && !QuietLaunchGuard.isGenuineUserSwitchGesture() {
            preservedFocusOnExit?.restoreImmediately()
        }
        _ = moveInto(newPid, area: area)
        out("caught respawned \(watchedBundleId) with new pid=\(newPid); confining to virtual display")
    }

    let activateObs = nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
        guard let activated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let actPid = activated.processIdentifier
        let actBundle = activated.bundleIdentifier ?? ""
        let matches = (actPid == activePid) || (!watchedBundleId.isEmpty && actBundle == watchedBundleId)
        if !matches {
            if QuietLaunchGuard.switcherBundleIds.contains(actBundle) {
                lastSwitcherAtMs = QuietLaunchGuard.nowMs()
            } else if actPid != getpid() {
                if let snap = FocusSnapshot.capture(excludingBundle: watchedBundleId, excludingPid: activePid) {
                    lastUserFrontFocus = snap
                }
            }
            return
        }

        // 用户已主动将窗口拉回主屏（点击画中画 / Dock / 胶囊 / 手动拖回）时，watchdisp 彻底让权，绝不再抢焦点或拉回虚拟屏！
        if isPausedOnMain(actPid) {
            return
        }

        // Full-lifecycle Gate 1-4: suppress launch/restart, CDP action shield, and browser NEW_FOREGROUND_TAB /
        // window.open / window.focus() self-activations without a genuine physical user switch gesture.
        let decision = QuietLaunchGuard.evaluateRecallOnActivation(
            app: activated,
            enforceFullLifecycle: true,
            recentSwitcherAtMs: lastSwitcherAtMs
        )
        if !decision.allow {
            restorePreviousUserFocus()
            _ = moveInto(actPid, area: area)
            out("suppressed self-activation of pid \(actPid) (\(decision.reason)); restored user focus & kept in virtual display")
            return
        }

        guard CFAbsoluteTimeGetCurrent() - startedAt >= 1.0 else { return }
        clearParkedOnVirtual(actPid)
        if !isPausedOnMain(actPid) || hasWindowInsideArea(actPid, area: area) {
            recallTargetToMain(actPid, reason: "user activated app (\(decision.reason))")
        }
    }
    defer {
        nc.removeObserver(launchObs)
        nc.removeObserver(activateObs)
        exitSource?.cancel()
    }

    out("confining pid=\(activePid) bundle=\(watchedBundleId) into \(Int(x)),\(Int(y)) \(Int(ww))x\(Int(hh)) (cross-PID respawn shield enabled)")
    var first = true
    var knownConfinedWids: Set<Int> = []
    while true {
        let nowMs = QuietLaunchGuard.nowMs()
        // Resolve live PID across restarts if we have a bundleId
        if activePid <= 0 || NSRunningApplication(processIdentifier: activePid) == nil {
            if !watchedBundleId.isEmpty,
               let respawned = NSRunningApplication.runningApplications(withBundleIdentifier: watchedBundleId).first {
                activePid = respawned.processIdentifier
                exitGraceUntilMs = 0
                burstUntilMs = nowMs + 5000
                knownConfinedWids.removeAll()
                clearPausedOnMain(activePid)
                armExitSource(for: activePid)
            } else if !watchedBundleId.isEmpty && (exitGraceUntilMs > nowMs || QuietLaunchGuard.readActiveLease(for: watchedBundleId) != nil) {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.025))
                continue
            } else {
                break
            }
        }

        let liveApp = NSRunningApplication(processIdentifier: activePid)
        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontPid = frontApp?.processIdentifier ?? 0
        let frontBundle = frontApp?.bundleIdentifier ?? ""
        if frontPid > 0 && frontPid != activePid && frontPid != getpid() {
            if QuietLaunchGuard.switcherBundleIds.contains(frontBundle) {
                lastSwitcherAtMs = nowMs
            } else if lastUserFrontFocus == nil || lastUserFrontFocus?.pid != frontPid {
                if let snap = FocusSnapshot.capture(excludingBundle: watchedBundleId, excludingPid: activePid) {
                    lastUserFrontFocus = snap
                }
            }
        }

        // 铁律：一旦用户主动将窗口拉回主屏（写入 pause marker），watchdisp 立即停止干预，
        // 绝不在 0.65s 后因手势窗口过期把用户正在主屏查看的窗口抢回虚拟屏！
        if isPausedOnMain(activePid) {
            if first { first = false }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: steadyInterval))
            continue
        }

        let hasLaunchLease = !watchedBundleId.isEmpty && QuietLaunchGuard.readActiveLease(for: watchedBundleId) != nil
        let hasActionShield = QuietLaunchGuard.readActiveActionShield(forPid: activePid, bundleId: watchedBundleId) != nil
        let inShield = hasLaunchLease || hasActionShield || (nowMs < burstUntilMs)

        // 检测用户用物理鼠标/调度中心手动拖出虚拟屏：拖拽途中暂不回拉，拖到物理主屏后自动暂停守护。
        if !hasLaunchLease && (CFAbsoluteTimeGetCurrent() - startedAt) >= 1.0 {
            let moveState = detectUserManualMoveOutOfVirtual(
                pid: activePid,
                area: area,
                knownConfinedWids: &knownConfinedWids,
                recentSwitcherAtMs: lastSwitcherAtMs
            )
            if moveState == .activelyDragging {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))
                continue
            } else if moveState == .movedToMainScreen {
                clearParkedOnVirtual(activePid)
                markPausedOnMain(activePid, reason: "user dragged window to main screen")
                notifyCursorDaemon(["cmd": "pip", "action": "release", "pid": Int(activePid)])
                out("user moved pid \(activePid) onto physical screen: paused virtual-display confinement")
                RunLoop.current.run(until: Date(timeIntervalSinceNow: steadyInterval))
                continue
            }
        }

        if frontPid == activePid && !isParkedOnVirtual(activePid) {
            if let appObj = liveApp {
                let decision = QuietLaunchGuard.evaluateRecallOnActivation(
                    app: appObj,
                    enforceFullLifecycle: true,
                    recentSwitcherAtMs: lastSwitcherAtMs
                )
                if decision.allow && (CFAbsoluteTimeGetCurrent() - startedAt) >= 1.0 {
                    recallTargetToMain(activePid, reason: "frontmost app check (\(decision.reason))")
                } else {
                    restorePreviousUserFocus()
                    _ = moveInto(activePid, area: area)
                }
            }
        } else {
            let n = moveInto(activePid, area: area)
            for w in realWindows(activePid) {
                let wid = axWindowId(w)
                if wid > 0, let p = axPoint(w, kAXPositionAttribute as String), area.contains(CGPoint(x: p.x + 8, y: p.y + 8)) {
                    knownConfinedWids.insert(wid)
                }
            }
            if first { out("first pass: \(n) window(s) moved"); first = false }
        }

        let step = inShield ? 0.025 : steadyInterval
        RunLoop.current.run(until: Date(timeIntervalSinceNow: step))
    }
    if activePid > 0 { clearPausedOnMain(activePid) }
    out("target gone, watchdisp exits")

case "movewid":
    let pid = needPid()
    guard argv.count > 6,
          let wid = Int(argv[2]),
          let x = Double(argv[3]), let y = Double(argv[4]),
          let ww = Double(argv[5]), let hh = Double(argv[6]) else {
        err("usage: quietwin movewid <pid|name> <wid> <x> <y> <w> <h>"); exit(2)
    }
    let n = moveWindowsByIds(pid, wids: [wid], area: CGRect(x: x, y: y, width: ww, height: hh), verbose: true)
    out("pid \(pid) wid \(wid): confined \(n) window(s) into \(Int(x)),\(Int(y)) \(Int(ww))x\(Int(hh))")

case "guard-host":
    var bundleId = ""
    var targetPid: pid_t = 0
    var vdispStr = ""
    var configPath = ""
    var pidFilePath = ""
    var idleSec: Double = 900.0
    var i = 1
    while i < argv.count {
        let a = argv[i]
        let next = (i + 1 < argv.count) ? argv[i + 1] : nil
        if a == "--bundle", let v = next { bundleId = v; i += 2 }
        else if a == "--pid", let v = next, let p = pid_t(v) { targetPid = p; i += 2 }
        else if a == "--vdisplay", let v = next { vdispStr = v; i += 2 }
        else if a == "--config", let v = next { configPath = v; i += 2 }
        else if a == "--pid-file", let v = next { pidFilePath = v; i += 2 }
        else if a == "--idle-sec", let v = next, let d = Double(v) { idleSec = d; i += 2 }
        else { i += 1 }
    }
    let explicitPidPassed = (targetPid > 0)
    if targetPid <= 0 && !bundleId.isEmpty {
        targetPid = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first?.processIdentifier ?? 0
    }
    if bundleId.isEmpty && targetPid > 0 {
        bundleId = NSRunningApplication(processIdentifier: targetPid)?.bundleIdentifier ?? ""
    }
    guard !bundleId.isEmpty || targetPid > 0 else {
        err("usage: quietwin guard-host --bundle <bundleId> [--pid <pid>] [--vdisplay x,y,w,h] [--config <path>] [--pid-file <path>] [--idle-sec 900]")
        exit(2)
    }
    let safeBid = (bundleId.isEmpty ? "pid-\(targetPid)" : bundleId).replacingOccurrences(of: "/", with: "_")
    let resolvedCfg = configPath.isEmpty ? QuietLaunchGuard.dirURL.appendingPathComponent("host-guard-\(safeBid).json").path : configPath
    let resolvedPidFile = pidFilePath.isEmpty ? QuietLaunchGuard.dirURL.appendingPathComponent("host-guard-\(safeBid).pid").path : pidFilePath
    let daemon = HostFocusGuardDaemon(
        bundleId: bundleId,
        pid: targetPid,
        pinnedPid: explicitPidPassed,
        vdisplay: parseRectCSV(vdispStr),
        configPath: resolvedCfg,
        pidFilePath: resolvedPidFile,
        idleExitSec: idleSec
    )
    daemon.run()

default:
    err("unknown command: \(cmd)")
    exit(2)
}
