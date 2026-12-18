import Foundation
import ApplicationServices
import AppKit
import CoreGraphics

// =============================================================================
// QuietMacInputObserve.swift
// Branch: feat/mac-desktop-input-observe
// Zero-intrusion macOS background keyboard/hotkey, atomic clipboard snapshot,
// window-targeted hover (with AXShowAlternateUI reveal), combined observe
// (tree + screenshot + capture_id), and silent desktop-scope capture.
// Informed by MIT-licensed trycua/cua macOS input/hover contracts while
// strictly upholding AI Focus Stolen = 0 & Physical Mouse Hijack = 0 px.
// =============================================================================

// ------------------------------------------------ Capture Registry (Cua-style)

struct RegisteredCapture {
    let captureId: String
    let scope: String      // "window" | "desktop"
    let pid: pid_t
    let wid: CGWindowID
    let frame: CGRect
    let path: String
    let createdAt: Date
}

final class CaptureRegistry {
    static let shared = CaptureRegistry()
    private var entries: [String: RegisteredCapture] = [:]
    private var order: [String] = []
    private var seq: Int = 0
    private let maxEntries = 32

    func register(scope: String, pid: pid_t, wid: CGWindowID, frame: CGRect, path: String) -> RegisteredCapture {
        seq += 1
        let ts = Int(Date().timeIntervalSince1970)
        let cid = "cap_\(ts)_\(seq)"
        let item = RegisteredCapture(captureId: cid, scope: scope, pid: pid, wid: wid, frame: frame, path: path, createdAt: Date())
        entries[cid] = item
        order.append(cid)
        while order.count > maxEntries {
            let old = order.removeFirst()
            entries.removeValue(forKey: old)
        }
        return item
    }

    func lookup(_ captureId: String) -> RegisteredCapture? {
        return entries[captureId]
    }

    func validateFresh(_ captureId: String, maxAgeSeconds: TimeInterval = 30.0) -> (capture: RegisteredCapture?, error: String?) {
        guard let item = entries[captureId] else {
            return (nil, "ERROR: unknown or expired capture_id '\(captureId)'. Re-run `observe` or `shot` first.")
        }
        let age = Date().timeIntervalSince(item.createdAt)
        if age > maxAgeSeconds {
            return (nil, "ERROR: stale capture_id '\(captureId)' (age \(String(format: "%.1f", age))s > \(Int(maxAgeSeconds))s). Re-capture before clicking.")
        }
        return (item, nil)
    }
}

// -------------------------------------------------- Atomic Clipboard Snapshot

struct QuietClipboardSnapshot {
    let items: [[NSPasteboard.PasteboardType: Data]]
    let capturedAt: Date

    static func capture() -> QuietClipboardSnapshot {
        let pb = NSPasteboard.general
        var saved: [[NSPasteboard.PasteboardType: Data]] = []
        for item in pb.pasteboardItems ?? [] {
            var map: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types {
                if let d = item.data(forType: t) {
                    map[t] = d
                }
            }
            if !map.isEmpty { saved.append(map) }
        }
        return QuietClipboardSnapshot(items: saved, capturedAt: Date())
    }

    func restore() {
        let pb = NSPasteboard.general
        pb.clearContents()
        guard !items.isEmpty else { return }
        var pbItems: [NSPasteboardItem] = []
        for map in items {
            let it = NSPasteboardItem()
            for (t, d) in map {
                it.setData(d, forType: t)
            }
            pbItems.append(it)
        }
        pb.writeObjects(pbItems)
    }

    /// Execute an operation that temporarily touches the pasteboard while
    /// unconditionally restoring the user's previous clipboard contents afterward.
    static func withPreservedClipboard<T>(_ body: () -> T) -> T {
        let snap = capture()
        defer { snap.restore() }
        return body()
    }
}

final class ClipboardStateStore {
    static let shared = ClipboardStateStore()
    var savedSnapshot: QuietClipboardSnapshot? = nil
}

// ------------------------------------------- macOS KeyCode & Modifier Mapping

enum QuietKeyMap {
    static let keyCodes: [String: CGKeyCode] = [
        // Letters (ANSI US layout)
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06,
        "x": 0x07, "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E,
        "r": 0x0F, "y": 0x10, "t": 0x11, "o": 0x1F, "u": 0x20, "i": 0x22, "p": 0x23,
        "l": 0x25, "j": 0x26, "k": 0x28, "n": 0x2D, "m": 0x2E,
        // Digits
        "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17,
        "9": 0x19, "7": 0x1A, "8": 0x1C, "0": 0x1D,
        // Punctuation
        "=": 0x18, "equal": 0x18, "plus": 0x18,
        "-": 0x1B, "minus": 0x1B, "hyphen": 0x1B,
        "]": 0x1E, "rightbracket": 0x1E,
        "[": 0x21, "leftbracket": 0x21,
        "'": 0x27, "quote": 0x27,
        ";": 0x29, "semicolon": 0x29,
        "\\": 0x2A, "backslash": 0x2A,
        ",": 0x2B, "comma": 0x2B,
        "/": 0x2C, "slash": 0x2C,
        ".": 0x2F, "period": 0x2F, "dot": 0x2F,
        "`": 0x32, "grave": 0x32, "backtick": 0x32,
        // Control & editing keys
        "return": 0x24, "enter": 0x24, "kp_enter": 0x4C,
        "tab": 0x30,
        "space": 0x31, "spacebar": 0x31,
        "delete": 0x33, "backspace": 0x33,
        "forwarddelete": 0x75, "del": 0x75,
        "escape": 0x35, "esc": 0x35,
        // Navigation
        "left": 0x7B, "arrowleft": 0x7B,
        "right": 0x7C, "arrowright": 0x7C,
        "down": 0x7D, "arrowdown": 0x7D,
        "up": 0x7E, "arrowup": 0x7E,
        "home": 0x73, "end": 0x77,
        "pageup": 0x74, "pgup": 0x74,
        "pagedown": 0x79, "pgdn": 0x79,
        // Function keys
        "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61,
        "f7": 0x62, "f8": 0x64, "f9": 0x65, "f10": 0x6D, "f11": 0x67, "f12": 0x6F,
        "f13": 0x69, "f14": 0x6B, "f15": 0x71, "f16": 0x6A,
        // Standalone modifiers
        "cmd": 0x37, "command": 0x37, "meta": 0x37, "super": 0x37,
        "shift": 0x38, "capslock": 0x39,
        "opt": 0x3A, "option": 0x3A, "alt": 0x3A,
        "ctrl": 0x3B, "control": 0x3B,
        "fn": 0x3F,
    ]

    static func resolveModifier(_ raw: String) -> (keyCode: CGKeyCode, flag: CGEventFlags, canonical: String)? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "cmd", "command", "meta", "super", "⌘":
            return (0x37, .maskCommand, "cmd")
        case "shift", "⇧":
            return (0x38, .maskShift, "shift")
        case "opt", "option", "alt", "⌥":
            return (0x3A, .maskAlternate, "opt")
        case "ctrl", "control", "⌃":
            return (0x3B, .maskControl, "ctrl")
        case "fn":
            return (0x3F, .maskSecondaryFn, "fn")
        default:
            return nil
        }
    }

    static func resolveKeyCode(_ raw: String) -> CGKeyCode? {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        if let code = keyCodes[norm] { return code }
        // Support hex or numeric keycode override like "0x24"
        if norm.hasPrefix("0x"), let v = UInt16(norm.dropFirst(2), radix: 16) {
            return CGKeyCode(v)
        }
        return nil
    }

    /// Parse hotkey chord notation like "cmd+shift+p" or "ctrl+c" into (key, modifiers).
    static func parseChord(_ chord: String) -> (key: String, modifiers: [String]) {
        let parts = chord
            .split(whereSeparator: { $0 == "+" || $0 == "-" })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return ("", []) }
        if parts.count == 1 { return (parts[0], []) }
        var mods: [String] = []
        var mainKey = ""
        for (idx, part) in parts.enumerated() {
            if idx < parts.count - 1 && resolveModifier(part) != nil {
                mods.append(part)
            } else {
                mainKey = part
            }
        }
        if mainKey.isEmpty { mainKey = parts.last ?? "" }
        return (mainKey, mods)
    }
}

// ----------------------------------------- QuietBackgroundDispatcher Extensions

extension QuietBackgroundDispatcher {
    /// Post a process-directed keyboard press with explicit modifier sequence
    /// using an isolated `.privateState` event source so user's physical modifiers
    /// never leak into or get disturbed by the agent's background keystroke.
    func postSilentKeyCombo(
        pid: pid_t,
        windowId: CGWindowID,
        keyCode: CGKeyCode,
        modifiers: [(keyCode: CGKeyCode, flag: CGEventFlags, canonical: String)],
        count: Int = 1,
        holdMs: Int = 20
    ) {
        let focusGuard = QuietDesktopFocusGuard.begin(targetPid: pid, reason: "quiet_mac_key_combo", waitTypingPause: false, shieldMs: 1800)
        defer { focusGuard.finish(settleMs: 160) }

        let source = makePrivateEventSource()
        let reps = max(1, min(20, count))
        let holdUs = useconds_t(max(8, min(500, holdMs)) * 1000)

        for r in 0..<reps {
            if SafetyControl.shared.abortErrorIfActive() != nil { break }

            // 1. Press modifiers in order, accumulating flags cleanly.
            var activeFlags = CGEventFlags()
            for mod in modifiers {
                activeFlags.insert(mod.flag)
                if let mDown = CGEvent(keyboardEventSource: source, virtualKey: mod.keyCode, keyDown: true) {
                    mDown.flags = activeFlags
                    if windowId != 0 {
                        mDown.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(windowId))
                    }
                    mDown.postToPid(pid)
                }
                usleep(6_000)
            }

            // 2. Main key down with full modifier flags.
            if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true) {
                down.flags = activeFlags
                if windowId != 0 {
                    down.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(windowId))
                }
                down.postToPid(pid)
            }
            usleep(holdUs)

            // 3. Main key up — strip maskCommand per Cua keyboard.rs best practice
            //    to avoid sticky-command interpretations in some AppKit/Electron targets.
            if let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
                var upFlags = activeFlags
                upFlags.remove(.maskCommand)
                up.flags = upFlags
                if windowId != 0 {
                    up.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(windowId))
                }
                up.postToPid(pid)
            }
            usleep(6_000)

            // 4. Release modifiers in reverse order so zero keys ever stick.
            for mod in modifiers.reversed() {
                activeFlags.remove(mod.flag)
                if let mUp = CGEvent(keyboardEventSource: source, virtualKey: mod.keyCode, keyDown: false) {
                    mUp.flags = activeFlags
                    if windowId != 0 {
                        mUp.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(windowId))
                    }
                    mUp.postToPid(pid)
                }
                usleep(5_000)
            }

            if r + 1 < reps { usleep(65_000) }
        }
    }

    /// Post Unicode text directly to a background process in 20-code-unit chunks
    /// (CGEventKeyboardSetUnicodeString documented ceiling) with clean empty flags.
    func postSilentUnicodeText(pid: pid_t, windowId: CGWindowID, text: String) {
        guard !text.isEmpty else { return }
        let focusGuard = QuietDesktopFocusGuard.begin(targetPid: pid, reason: "quiet_mac_text", waitTypingPause: false, shieldMs: 1800)
        defer { focusGuard.finish(settleMs: 140) }
        let source = makePrivateEventSource()
        let units = Array(text.utf16)
        let chunkSize = 20
        var offset = 0
        while offset < units.count {
            if SafetyControl.shared.abortErrorIfActive() != nil { break }
            let end = min(offset + chunkSize, units.count)
            var slice = Array(units[offset..<end])
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) {
                down.flags = []
                down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                if windowId != 0 {
                    down.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(windowId))
                }
                down.postToPid(pid)
            }
            usleep(12_000)
            if let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                up.flags = []
                up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                if windowId != 0 {
                    up.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(windowId))
                }
                up.postToPid(pid)
            }
            usleep(16_000)
            offset = end
        }
    }

    /// Window-targeted smooth silent hover (zero physical cursor movement).
    func postSilentHover(
        pid: pid_t,
        windowId: CGWindowID,
        windowOrigin: CGPoint,
        to target: CGPoint,
        dwellMs: Int = 120
    ) {
        let src = makePrivateEventSource()
        let start = CGPoint(x: target.x - 14.0, y: target.y - 8.0)
        let steps = 4
        for i in 1...steps {
            if SafetyControl.shared.abortErrorIfActive() != nil { break }
            let t = Double(i) / Double(steps)
            let pt = CGPoint(x: start.x + (target.x - start.x) * t, y: start.y + (target.y - start.y) * t)
            if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                mv.flags = []
                WindowEventStamper.stamp(mv, windowId: windowId, globalPoint: pt, windowOrigin: windowOrigin).postToPid(pid)
            }
            usleep(14_000)
        }
        let dwell = max(0, min(dwellMs, 3000))
        if dwell > 0 {
            _ = interruptibleSleep(ms: dwell)
        }
    }
}

// --------------------------------------------------- Tool Implementations --

func toolKey(
    pid: pid_t,
    windowIdx: Int,
    ref: String,
    key: String,
    hotkey: String,
    modifiers rawModifiers: [String],
    text: String,
    count: Int,
    holdMs: Int
) -> String {
    if let err = SafetyControl.shared.abortErrorIfActive() { return err }

    var targetPid = pid
    var targetWid: CGWindowID = 0
    var targetFrame: CGRect? = nil

    if !ref.isEmpty {
        if let rp = refPids[ref], rp > 0 { targetPid = rp }
        if let rw = refWids[ref], rw > 0 { targetWid = rw }
        if let el = resolve(ref) { targetFrame = axFrame(el) }
    }
    guard targetPid > 0 else {
        return "ERROR: pid (or valid @ref) is required for `key`"
    }
    if let err = SafetyControl.shared.sensitiveBlockError(pid: targetPid) { return err }
    if let err = RiskIsolationGuard.shared.checkMutatingAction(pid: targetPid, action: "key", textPayload: text) { return err }

    let wInfo = targetWid > 0
        ? resolveWindowFrameForWid(targetPid, wid: targetWid, fallbackWindowIdx: windowIdx)
        : resolveWindowIdAndFrame(targetPid, windowIdx: windowIdx)
    let wid = wInfo.wid
    let winFrame = wInfo.frame
    let ownerApp = appName(targetPid)

    // Mode A: Background Unicode text typing (chunked 20 UTF-16 units)
    if !text.isEmpty && key.isEmpty && hotkey.isEmpty {
        CursorBridge.shared.emit(
            kind: "set",
            rect: targetFrame ?? winFrame,
            label: "后台键入 \(text.count) 字",
            app: ownerApp,
            pid: targetPid,
            wid: wid,
            winRect: winFrame
        )
        QuietBackgroundDispatcher.shared.postSilentUnicodeText(pid: targetPid, windowId: wid, text: text)
        return "ok: silent background text typed (\(text.count) chars, 20-unit chunks, 0 focus stolen) to \(ownerApp) pid=\(targetPid) wid=\(wid)"
    }

    // Mode B: Key press / hotkey chord
    var mainKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
    var modNames = rawModifiers
    if !hotkey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        let parsed = QuietKeyMap.parseChord(hotkey)
        if mainKey.isEmpty { mainKey = parsed.key }
        if modNames.isEmpty { modNames = parsed.modifiers }
    }
    guard !mainKey.isEmpty else {
        return "ERROR: provide `key`, `hotkey` (e.g. 'cmd+s'), or `text` for `key` tool"
    }
    guard let keyCode = QuietKeyMap.resolveKeyCode(mainKey) else {
        return "ERROR: unsupported key name '\(mainKey)'. Examples: return, escape, tab, space, delete, up/down/left/right, f1..f12, a..z, 0..9, or hex '0x24'."
    }

    var resolvedMods: [(keyCode: CGKeyCode, flag: CGEventFlags, canonical: String)] = []
    for raw in modNames {
        guard let m = QuietKeyMap.resolveModifier(raw) else {
            return "ERROR: unsupported modifier '\(raw)'. Allowed: cmd, shift, opt/alt, ctrl, fn."
        }
        if !resolvedMods.contains(where: { $0.canonical == m.canonical }) {
            resolvedMods.append(m)
        }
    }

    let chordLabel = (resolvedMods.map { $0.canonical } + [mainKey.lowercased()]).joined(separator: "+")
    let reps = max(1, min(20, count))
    CursorBridge.shared.emit(
        kind: "press",
        rect: targetFrame ?? winFrame,
        label: "按键 \(chordLabel)\(reps > 1 ? " ×\(reps)" : "")",
        app: ownerApp,
        pid: targetPid,
        wid: wid,
        winRect: winFrame
    )

    QuietBackgroundDispatcher.shared.postSilentKeyCombo(
        pid: targetPid,
        windowId: wid,
        keyCode: keyCode,
        modifiers: resolvedMods,
        count: reps,
        holdMs: holdMs
    )

    let note = resolvedMods.isEmpty
        ? ""
        : " (Note: strictly 0 focus stolen via postToPid; if a foreground-only app ignores background shortcuts, use `menu` or `quiet_confine_app`.)"
    return "ok: silent key '\(chordLabel)' (code=0x\(String(keyCode, radix: 16)) ×\(reps)) delivered to \(ownerApp) pid=\(targetPid) wid=\(wid)\(note)"
}

func toolClipboard(_ a: [String: Any]) -> String {
    if let err = SafetyControl.shared.abortErrorIfActive() { return err }
    let action = ((a["action"] as? String) ?? "read").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let pb = NSPasteboard.general

    switch action {
    case "types":
        let types = (pb.types ?? []).map { $0.rawValue }
        return "clipboard types (\(types.count)): \(types.isEmpty ? "(empty)" : types.joined(separator: ", "))"

    case "read", "get":
        let maxChars = max(64, min(200_000, (a["max_chars"] as? NSNumber)?.intValue ?? 16_000))
        let types = (pb.types ?? []).map { $0.rawValue }
        if let str = pb.string(forType: .string) {
            let truncated = str.count > maxChars
            let out = truncated ? String(str.prefix(maxChars)) + "\n...(truncated, total \(str.count) chars)" : str
            return "clipboard types: [\(types.joined(separator: ", "))]\nchars: \(str.count)\n--- TEXT ---\n\(out)"
        }
        return "clipboard types: [\(types.joined(separator: ", "))]\n(no plain-text string representation)"

    case "write", "set":
        let text = a["text"] as? String
        let imagePath = (a["image_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let filePath = (a["file_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let preserveSnapshot = (a["auto_snapshot"] as? Bool) ?? false

        if preserveSnapshot {
            ClipboardStateStore.shared.savedSnapshot = QuietClipboardSnapshot.capture()
        }

        if !imagePath.isEmpty {
            guard imagePath.hasPrefix("/") else { return "ERROR: image_path must be an absolute local path" }
            guard let img = NSImage(contentsOfFile: imagePath) else {
                return "ERROR: failed to load image at \(imagePath)"
            }
            pb.clearContents()
            let ok = pb.writeObjects([img])
            let types = (pb.types ?? []).map { $0.rawValue }
            return ok
                ? "ok: wrote image (\(imagePath)) to clipboard; types=[\(types.joined(separator: ", "))]"
                : "ERROR: failed to write image to clipboard"
        }

        if !filePath.isEmpty {
            guard filePath.hasPrefix("/") else { return "ERROR: file_path must be an absolute local path" }
            guard FileManager.default.fileExists(atPath: filePath) else {
                return "ERROR: file does not exist: \(filePath)"
            }
            let url = NSURL(fileURLWithPath: filePath)
            pb.clearContents()
            let ok = pb.writeObjects([url])
            let types = (pb.types ?? []).map { $0.rawValue }
            return ok
                ? "ok: wrote file URL (\(filePath)) to clipboard; types=[\(types.joined(separator: ", "))]"
                : "ERROR: failed to write file URL to clipboard"
        }

        guard let t = text else {
            return "ERROR: clipboard write requires `text`, `image_path`, or `file_path`"
        }
        pb.clearContents()
        let ok = pb.setString(t, forType: .string)
        return ok
            ? "ok: wrote \(t.count) chars to clipboard\(preserveSnapshot ? " (previous snapshot saved)" : "")"
            : "ERROR: failed to write text to clipboard"

    case "snapshot":
        let snap = QuietClipboardSnapshot.capture()
        ClipboardStateStore.shared.savedSnapshot = snap
        let typeCount = snap.items.reduce(0) { $0 + $1.count }
        return "ok: captured atomic clipboard snapshot (\(snap.items.count) items, \(typeCount) representations)"

    case "restore":
        guard let snap = ClipboardStateStore.shared.savedSnapshot else {
            return "ERROR: no saved clipboard snapshot available (call clipboard(action:'snapshot') first)"
        }
        snap.restore()
        return "ok: restored clipboard snapshot (\(snap.items.count) items)"

    case "clear":
        pb.clearContents()
        return "ok: clipboard cleared"

    default:
        return "ERROR: unknown clipboard action '\(action)' (use read|write|types|snapshot|restore|clear)"
    }
}

func toolHover(
    ref: String,
    pid: pid_t,
    windowIdx: Int,
    x: Double?,
    y: Double?,
    coordSpace: String,
    revealAlternateUI: Bool,
    dwellMs: Int
) -> String {
    if let err = SafetyControl.shared.abortErrorIfActive() { return err }

    var targetPid = pid
    var targetWid: CGWindowID = 0
    var targetEl: AXUIElement? = nil
    var targetRect: CGRect? = nil
    var targetPoint: CGPoint? = nil

    if !ref.isEmpty {
        if let vReg = VisualRegionStore.shared.resolve(ref) {
            targetPid = vReg.pid
            targetWid = vReg.wid
            targetRect = vReg.screenRect
            targetPoint = CGPoint(x: vReg.screenRect.midX, y: vReg.screenRect.midY)
            if let axR = vReg.axRef { targetEl = resolve(axR) }
        } else {
            guard let el = resolve(ref) else {
                return "ERROR: unknown ref '\(ref)' — call `tree`, `find`, `observe`, or `perceive` first"
            }
            targetEl = el
            if let rp = refPids[ref], rp > 0 { targetPid = rp }
            if let rw = refWids[ref], rw > 0 { targetWid = rw }
            if let f = axFrame(el) {
                targetRect = f
                targetPoint = CGPoint(x: f.midX, y: f.midY)
            }
        }
    }

    guard targetPid > 0 else {
        return "ERROR: hover requires either `ref` or `pid` + (`x`, `y`)"
    }
    if let err = SafetyControl.shared.sensitiveBlockError(pid: targetPid) { return err }

    let wInfo = targetWid > 0
        ? resolveWindowFrameForWid(targetPid, wid: targetWid, fallbackWindowIdx: windowIdx)
        : resolveWindowIdAndFrame(targetPid, windowIdx: windowIdx)
    let wid = wInfo.wid
    guard let winFrame = wInfo.frame else {
        return "ERROR: unable to resolve target window frame for pid=\(targetPid) window=\(windowIdx)"
    }

    if let cx = x, let cy = y {
        targetPoint = mapCoordToGlobal(x: cx, y: cy, coordSpace: coordSpace, winFrame: winFrame)
    }
    guard let pt = targetPoint else {
        return "ERROR: unable to resolve hover coordinates (provide `x`,`y` or an element ref with bounds)"
    }

    let ownerApp = appName(targetPid)
    CursorBridge.shared.emit(
        kind: "hover",
        rect: targetRect,
        point: pt,
        label: ref.isEmpty ? "悬停 (\(Int(pt.x)),\(Int(pt.y)))" : "悬停 \(ref)",
        app: ownerApp,
        pid: targetPid,
        wid: wid,
        winRect: winFrame
    )

    // 1. Send window-targeted background .mouseMoved without moving the physical pointer.
    QuietBackgroundDispatcher.shared.postSilentHover(
        pid: targetPid,
        windowId: wid,
        windowOrigin: winFrame.origin,
        to: pt,
        dwellMs: dwellMs
    )

    // 2. Per official Cua hover.rs: if element advertises AXShowAlternateUI, invoke it
    //    to reveal hover-only buttons (e.g. Finder/Notes/Mail inline action icons) silently!
    var altRevealed = false
    if revealAlternateUI {
        var candidate = targetEl
        if candidate == nil {
            let appEl = axApp(targetPid)
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(appEl, Float(pt.x), Float(pt.y), &hit) == .success {
                candidate = hit
            }
        }
        var cur = candidate
        for _ in 0..<4 {
            guard let el = cur else { break }
            let acts = axActions(el)
            if acts.contains("AXShowAlternateUI") {
                if AXUIElementPerformAction(el, "AXShowAlternateUI" as CFString) == .success {
                    altRevealed = true
                    break
                }
            }
            cur = axParent(el)
        }
    }

    return "ok: silent hover at (\(Int(pt.x)),\(Int(pt.y))) on \(ownerApp) pid=\(targetPid) wid=\(wid) (0 physical cursor move, alternate_ui_revealed=\(altRevealed))"
}

func toolShotDesktop(path: String?, ocr: Bool, ocrBoxes: Bool, fastOCR: Bool = true) -> String {
    if let err = SafetyControl.shared.abortErrorIfActive() { return err }
    let out = path ?? "/tmp/quiet-mac-desktop-\(Int(Date().timeIntervalSince1970)).png"
    let dcap = FastFrameCache.shared.captureDesktopImage(maxDimension: 1920)
    if let err = dcap.error { return err }
    guard let img = dcap.image else { return "ERROR: desktop capture returned empty image" }
    guard FastFrameCache.shared.saveCGImage(img, to: out) else {
        return "ERROR: failed to save desktop screenshot to \(out)"
    }
    let bounds = dcap.frame

    let cap = CaptureRegistry.shared.register(scope: "desktop", pid: 0, wid: 0, frame: bounds, path: out)
    let header = "saved: \(out) (scope=desktop, display=\(Int(bounds.width))x\(Int(bounds.height)), method=\(dcap.method), capture_id=\(cap.captureId), silent)"

    if ocrBoxes {
        let boxes = visionOCRBoxesFromImage(img, windowFrame: bounds, fast: fastOCR)
        let body = boxes.isEmpty ? "(no text recognized)" : boxes.map { b in
            let r = b.screenRect
            return "\"\(oneLine(b.text))\" @\(Int(r.origin.x)),\(Int(r.origin.y)) \(Int(r.size.width))x\(Int(r.size.height))"
        }.joined(separator: "\n")
        return "\(header)\n--- OCR BOXES (\(boxes.count)) ---\n\(body)"
    }
    if ocr {
        let boxes = visionOCRBoxesFromImage(img, windowFrame: bounds, fast: fastOCR)
        let extracted = boxes.isEmpty ? "(no text recognized)" : boxes.map { $0.text }.joined(separator: "\n")
        return "\(header)\n--- OCR ---\n\(extracted)"
    }
    return header
}

func toolObserve(
    pid: pid_t,
    windowIdx: Int,
    includeScreenshot: Bool,
    includeOCR: Bool,
    limit: Int,
    depth: Int,
    bounds: Bool,
    path: String?,
    mode: String = "auto"
) -> String {
    if let err = SafetyControl.shared.abortErrorIfActive() { return err }
    if let err = SafetyControl.shared.sensitiveBlockError(pid: pid) { return err }

    let t0 = CFAbsoluteTimeGetCurrent()
    var sections: [String] = []
    let wInfo = resolveWindowIdAndFrame(pid, windowIdx: windowIdx)
    let wf = wInfo.frame
    let ownerApp = appName(pid)
    let normMode = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

    // Dual-channel auto routing: probe AX tree first (~12-30ms)
    let treeText = toolTree(pid, window: windowIdx, limit: limit, depth: depth, query: "", role: "", bounds: bounds)
    let axActionableCount = treeText.components(separatedBy: "\n").filter { $0.contains("@a") }.count
    let sparseAX = axActionableCount < 6
    let channel = (normMode == "visual" || (normMode == "auto" && sparseAX)) ? "visual_stream" : "semantic_ax"

    let wantShot: Bool = {
        if normMode == "semantic" { return false }
        if normMode == "visual" || normMode == "full" { return true }
        return includeScreenshot
    }()
    let wantOCR: Bool = includeOCR || (normMode == "visual") || (normMode == "auto" && sparseAX)

    var captureId = ""
    var shotPath = ""
    var dirtySummary = ""
    var capMethod = ""

    if wantShot || wantOCR {
        let hot = FastFrameCache.shared.captureHotImage(
            pid: pid,
            windowIdx: windowIdx,
            maxAgeMs: 80,
            maxDimension: 1600
        )
        if let img = hot.image, hot.error == nil {
            capMethod = hot.method
            let diff = FastFrameCache.shared.diffAgainstBaseline(wid: hot.wid, grid: hot.grid, updateBaseline: true)
            if diff.hasBaseline {
                dirtySummary = " changed=\(String(format: "%.1f%%", diff.changedRatio * 100.0))"
            }
            if wantShot {
                let outPath = path ?? "/tmp/quiet-mac-observe-\(pid)-\(windowIdx).png"
                if FastFrameCache.shared.saveCGImage(img, to: outPath) {
                    shotPath = outPath
                    let reg = CaptureRegistry.shared.register(
                        scope: "window",
                        pid: pid,
                        wid: hot.wid,
                        frame: hot.frame ?? wf ?? .zero,
                        path: outPath
                    )
                    captureId = reg.captureId
                    sections.append("screenshot: \(outPath)")
                    sections.append("capture_id: \(captureId)")
                }
            }
            if wantOCR {
                let boxes = visionOCRBoxesFromImage(img, windowFrame: hot.frame ?? wf, fast: true)
                if channel == "visual_stream" {
                    let body = boxes.prefix(40).map { b in
                        let r = b.winRect
                        return "\"\(oneLine(clamp(b.text, 56)))\" @\(Int(r.midX)),\(Int(r.midY))"
                    }.joined(separator: "\n")
                    sections.append("--- FAST VISUAL OCR (\(boxes.count) boxes, window-local centers) ---\n\(body.isEmpty ? "(no text)" : body)")
                } else {
                    let txt = boxes.map { $0.text }.joined(separator: "\n")
                    sections.append("--- OCR ---\n\(clamp(txt, 4000))")
                }
            }
        } else if let err = hot.error {
            sections.append("screenshot: \(err)")
        }
    }

    let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    let frameStr = wf.map { "@\(Int($0.origin.x)),\(Int($0.origin.y)) \(Int($0.width))x\(Int($0.height))" } ?? "(unknown)"
    let methodTag = capMethod.isEmpty ? "" : " method=\(capMethod)"
    let meta = "observe: \(ownerApp) pid=\(pid) window=\(windowIdx) wid=\(wInfo.wid) channel=\(channel) ax_nodes=\(axActionableCount)\(methodTag)\(dirtySummary) elapsed=\(elapsedMs)ms frame=\(frameStr)\(captureId.isEmpty ? "" : " capture_id=\(captureId)")\(shotPath.isEmpty ? "" : " screenshot=\(shotPath)")"

    if sections.isEmpty {
        return "\(meta)\n--- TREE ---\n\(treeText)"
    }
    return "\(meta)\n\(sections.joined(separator: "\n"))\n--- TREE ---\n\(treeText)"
}

// --------------------------------------------------------- Tool Definitions --

let INPUT_OBSERVE_TOOLS: [[String: Any]] = [
    [
        "name": "key",
        "description": "Silently send a key press, modifier hotkey chord (e.g. `cmd+s`, `cmd+shift+p`), or background Unicode text directly to a target process via `CGEvent.postToPid` with an isolated `.privateState` event source (0 focus stolen, 0 physical keyboard hijack). Strictly never raises or activates windows.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "pid": ["type": "number", "description": "Process id from `apps` (optional if `ref` is provided)"],
                "window": ["type": "number", "description": "Window index (0-based), default 0"],
                "ref": ["type": "string", "description": "Optional @aN ref to infer target pid/window"],
                "key": ["type": "string", "description": "Single key name (return, escape, tab, space, delete, up/down/left/right, pageup/pagedown, home, end, f1..f12, a..z, 0..9, or hex 0x..)"],
                "modifiers": ["type": "array", "items": ["type": "string"], "description": "Optional modifier list: cmd, shift, opt/alt, ctrl, fn"],
                "hotkey": ["type": "string", "description": "Shorthand chord string such as 'cmd+s' or 'cmd+shift+p'"],
                "text": ["type": "string", "description": "Optional background Unicode text to type directly to custom canvases/terminals (20-unit chunked)"],
                "count": ["type": "number", "description": "Repeat count (1-20, default 1)"],
                "hold_ms": ["type": "number", "description": "Key hold duration in ms (default 20)"],
                "delta": ["type": "boolean", "description": "Append compact dual-channel UI delta after key press (default false)"],
            ],
        ],
    ],
    [
        "name": "clipboard",
        "description": "Read, write, inspect, or atomically snapshot/restore the macOS system clipboard (`NSPasteboard.general`). Supports plain text, local image files, and local file URLs without disturbing active windows.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "action": ["type": "string", "description": "read (default) | write | types | snapshot | restore | clear"],
                "text": ["type": "string", "description": "Plain text to write when action=write"],
                "image_path": ["type": "string", "description": "Absolute local image path to write when action=write"],
                "file_path": ["type": "string", "description": "Absolute local file path to write as file URL when action=write"],
                "auto_snapshot": ["type": "boolean", "description": "If true on action=write, automatically captures previous clipboard snapshot so action=restore recovers it"],
                "max_chars": ["type": "number", "description": "Maximum text chars to return on action=read (default 16000)"],
            ],
        ],
    ],
    [
        "name": "hover",
        "description": "Silently hover over an `@aN` element or window coordinates without moving the physical mouse cursor or raising the window. Sends window-targeted `.mouseMoved` events and automatically invokes `AXShowAlternateUI` when advertised to reveal hover-only buttons.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "ref": ["type": "string", "description": "Element ref from `tree`/`find`/`observe`"],
                "pid": ["type": "number", "description": "Target process id when hovering by coordinates"],
                "window": ["type": "number", "description": "Window index (0-based), default 0"],
                "x": ["type": "number", "description": "Hover X coordinate (window-local by default, or screen Quartz when coord_space='screen')"],
                "y": ["type": "number", "description": "Hover Y coordinate"],
                "coord_space": ["type": "string", "description": "window (default) | screen"],
                "reveal_alternate_ui": ["type": "boolean", "description": "Invoke AXShowAlternateUI if supported by target control (default true)"],
                "dwell_ms": ["type": "number", "description": "Hover dwell duration in ms (default 120)"],
            ],
        ],
    ],
    [
        "name": "observe",
        "description": "Dual-channel high-speed window observation: probes the compact Accessibility tree first (~15ms) and automatically routes between `semantic_ax` (rich AX controls) and `visual_stream` (ScreenCaptureKit in-memory hot frame + pixel dirty-diff + fast Vision OCR for sparse-AX / canvas / Electron / WPS windows).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "pid": ["type": "number", "description": "Process id from `apps`"],
                "window": ["type": "number", "description": "Window index (0-based), default 0"],
                "mode": ["type": "string", "description": "auto (default: auto-route semantic_ax vs visual_stream) | semantic (AX-only ultra-fast ~15ms, no screenshot) | visual (force hot frame + pixel diff + fast OCR) | full (always screenshot + AX)"],
                "include_screenshot": ["type": "boolean", "description": "Capture silent window PNG via ScreenCaptureKit and mint capture_id (default true; ignored when mode='semantic')"],
                "include_ocr": ["type": "boolean", "description": "Also run in-memory fast Vision OCR on the captured window (default false; auto-enabled when AX is sparse)"],
                "limit": ["type": "number", "description": "Max AX nodes (default 160)"],
                "depth": ["type": "number", "description": "Max AX tree depth (default 10)"],
                "bounds": ["type": "boolean", "description": "Include element bounding boxes (default true)"],
                "path": ["type": "string", "description": "Optional PNG path for the captured screenshot"],
            ],
            "required": ["pid"],
        ],
    ],
]

func dispatchInputObserveTool(_ name: String, _ a: [String: Any]) -> [String: Any]? {
    func num(_ k: String, _ d: Int) -> Int { (a[k] as? NSNumber).map { $0.intValue } ?? d }
    func dbl(_ k: String) -> Double? { (a[k] as? NSNumber)?.doubleValue }
    func str(_ k: String) -> String { (a[k] as? String) ?? "" }
    func flag(_ k: String, _ d: Bool = false) -> Bool { (a[k] as? Bool) ?? d }

    switch name {
    case "key", "press_key", "hotkey":
        let mods = (a["modifiers"] as? [String]) ?? []
        let kPid = pid_t(num("pid", 0))
        let kWin = num("window", 0)
        let kRef = str("ref")
        var r = toolKey(
            pid: kPid,
            windowIdx: kWin,
            ref: kRef,
            key: str("key"),
            hotkey: str("hotkey"),
            modifiers: mods,
            text: str("text"),
            count: num("count", 1),
            holdMs: num("hold_ms", 20)
        )
        if flag("delta") && !r.hasPrefix("ERROR") {
            let cleanR = kRef.hasPrefix("@") ? String(kRef.dropFirst()) : kRef
            let inferredPid = kPid > 0 ? kPid : (refPids[cleanR] ?? 0)
            if inferredPid > 0 {
                let d = DualChannelDeltaEngine.shared.formatDelta(pid: inferredPid, windowIdx: kWin)
                if !d.isEmpty { r += "\n" + d }
            }
        }
        return textResult(r, isError: r.hasPrefix("ERROR"))

    case "clipboard":
        let r = toolClipboard(a)
        return textResult(r, isError: r.hasPrefix("ERROR"))

    case "hover", "move_cursor":
        let r = toolHover(
            ref: str("ref"),
            pid: pid_t(num("pid", 0)),
            windowIdx: num("window", 0),
            x: dbl("x"),
            y: dbl("y"),
            coordSpace: str("coord_space").isEmpty ? "window" : str("coord_space"),
            revealAlternateUI: flag("reveal_alternate_ui", true),
            dwellMs: num("dwell_ms", 120)
        )
        return textResult(r, isError: r.hasPrefix("ERROR"))

    case "observe", "get_window_state":
        let pid = pid_t(num("pid", 0))
        guard pid > 0 else { return textResult("ERROR: pid is required for `observe`", isError: true) }
        let r = toolObserve(
            pid: pid,
            windowIdx: num("window", 0),
            includeScreenshot: flag("include_screenshot", true),
            includeOCR: flag("include_ocr", false),
            limit: num("limit", 160),
            depth: num("depth", 10),
            bounds: flag("bounds", true),
            path: a["path"] as? String,
            mode: str("mode").isEmpty ? "auto" : str("mode")
        )
        return textResult(r, isError: r.hasPrefix("ERROR"))

    default:
        return nil
    }
}
