import Foundation
import ApplicationServices
import AppKit
import CoreGraphics

// =============================================================================
// QuietRecorder.swift
// Branch: feat/mac-recorder-replay
// Opt-in trajectory recording, privacy redaction, step-by-step replay,
// batch JSON export, and automatic periodic TTL + size-cap retention cleanup.
// =============================================================================

struct RetentionPolicy: Codable {
    var ttlDays: Double = 7.0
    var maxTotalMB: Double = 500.0
    var maxSessions: Int = 100
}

struct RecordingMeta: Codable {
    let sessionId: String
    var name: String
    let createdAtISO: String
    let createdAtEpoch: Double
    var expiresAtEpoch: Double
    var ttlDays: Double
    var captureScreenshots: Bool
    var stepCount: Int
    var status: String // "recording" | "completed"
}

final class TrajectoryRecorder {
    static let shared = TrajectoryRecorder()

    let rootDir: String
    let retentionFile: String

    private var policy: RetentionPolicy
    private var activeMeta: RecordingMeta? = nil
    private var activeSessionDir: String? = nil
    private var lastEventEpoch: Double = 0
    private var lastPruneEpoch: Double = 0
    var isReplaying: Bool = false

    private let skipTools: Set<String> = [
        "record", "replay", "info", "apps", "windows", "cursor", "pip", "control"
    ]
    private let sensitiveKeyFragments = [
        "password", "passwd", "pwd", "secret", "token", "api_key", "apikey", "cookie", "auth", "credential"
    ]

    private init() {
        let envDir = ProcessInfo.processInfo.environment["QUIET_RECORDINGS_DIR"] ?? ""
        if !envDir.isEmpty {
            self.rootDir = envDir
        } else {
            self.rootDir = (NSHomeDirectory() as NSString).appendingPathComponent(".quiet-computer-use/recordings")
        }
        self.retentionFile = (self.rootDir as NSString).appendingPathComponent("retention.json")
        self.policy = RetentionPolicy()
        loadPolicy()
        // Auto-prune expired sessions cleanly on startup
        _ = pruneExpired(force: true)
    }

    var isRecording: Bool { activeMeta != nil }

    private func ensureRootDir() {
        try? FileManager.default.createDirectory(atPath: rootDir, withIntermediateDirectories: true)
    }

    private func loadPolicy() {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: retentionFile)),
              let p = try? JSONDecoder().decode(RetentionPolicy.self, from: data) else { return }
        policy = p
    }

    private func savePolicy() {
        ensureRootDir()
        if let data = try? JSONEncoder().encode(policy) {
            try? data.write(to: URL(fileURLWithPath: retentionFile))
        }
    }

    private func isoNow(_ date: Date = Date()) -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        return fmt.string(from: date)
    }

    private func dirSizeBytes(_ path: String) -> Int64 {
        let fm = FileManager.default
        guard let en = fm.enumerator(atPath: path) else { return 0 }
        var total: Int64 = 0
        while let rel = en.nextObject() as? String {
            let full = (path as NSString).appendingPathComponent(rel)
            if let attr = try? fm.attributesOfItem(atPath: full),
               let sz = attr[.size] as? NSNumber {
                total += sz.int64Value
            }
        }
        return total
    }

    private func readMeta(in sessionDir: String) -> RecordingMeta? {
        let p = (sessionDir as NSString).appendingPathComponent("meta.json")
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: p)) else { return nil }
        return try? JSONDecoder().decode(RecordingMeta.self, from: d)
    }

    private func writeMeta(_ meta: RecordingMeta, in sessionDir: String) {
        let p = (sessionDir as NSString).appendingPathComponent("meta.json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(meta) {
            try? d.write(to: URL(fileURLWithPath: p))
        }
    }

    /// Periodic automatic cleanup: deletes TTL-expired sessions first, then trims
    /// oldest sessions when total disk usage or session count exceeds limits.
    func pruneExpired(force: Bool = false) -> (removedExpired: Int, removedOverBudget: Int, freedBytes: Int64, remainingCount: Int, remainingBytes: Int64) {
        let now = Date().timeIntervalSince1970
        if !force && (now - lastPruneEpoch) < 300 {
            return (0, 0, 0, listSessionsRaw().count, totalDiskBytes())
        }
        lastPruneEpoch = now

        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDir),
              let entries = try? fm.contentsOfDirectory(atPath: rootDir) else {
            return (0, 0, 0, 0, 0)
        }

        struct DirRec {
            let id: String
            let path: String
            let created: Double
            let expires: Double
            let bytes: Int64
        }

        var recs: [DirRec] = []
        let activeId = activeMeta?.sessionId ?? ""

        for name in entries {
            let full = (rootDir as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue else { continue }
            if name == activeId { continue }

            let sz = dirSizeBytes(full)
            if let meta = readMeta(in: full) {
                recs.append(DirRec(id: name, path: full, created: meta.createdAtEpoch, expires: meta.expiresAtEpoch, bytes: sz))
            } else {
                let mtime = ((try? fm.attributesOfItem(atPath: full)[.modificationDate]) as? Date)?.timeIntervalSince1970 ?? 0
                let exp = mtime + policy.ttlDays * 86400.0
                recs.append(DirRec(id: name, path: full, created: mtime, expires: exp, bytes: sz))
            }
        }

        var removedExpired = 0
        var removedBudget = 0
        var freed: Int64 = 0
        var kept: [DirRec] = []

        // 1. Delete TTL-expired sessions
        for r in recs {
            if now >= r.expires {
                try? fm.removeItem(atPath: r.path)
                removedExpired += 1
                freed += r.bytes
            } else {
                kept.append(r)
            }
        }

        // 2. Enforce maxSessions & maxTotalMB (oldest first)
        kept.sort { $0.created < $1.created }
        let maxBytes = Int64(max(10.0, policy.maxTotalMB) * 1024.0 * 1024.0)
        var totalBytes = kept.reduce(Int64(0)) { $0 + $1.bytes }

        while !kept.isEmpty && (kept.count > max(1, policy.maxSessions) || totalBytes > maxBytes) {
            let oldest = kept.removeFirst()
            try? fm.removeItem(atPath: oldest.path)
            removedBudget += 1
            freed += oldest.bytes
            totalBytes -= oldest.bytes
        }

        return (removedExpired, removedBudget, freed, kept.count + (activeMeta != nil ? 1 : 0), totalBytes)
    }

    private func totalDiskBytes() -> Int64 {
        return dirSizeBytes(rootDir)
    }

    private func listSessionsRaw() -> [RecordingMeta] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: rootDir) else { return [] }
        var metas: [RecordingMeta] = []
        for name in entries {
            let full = (rootDir as NSString).appendingPathComponent(name)
            if let m = readMeta(in: full) { metas.append(m) }
        }
        return metas.sorted { $0.createdAtEpoch > $1.createdAtEpoch }
    }

    /// Strict redaction before persisting any tool arguments to disk.
    private func redactArgs(tool: String, args: [String: Any], pid: pid_t) -> [String: Any] {
        let isSensitiveApp = pid > 0 && SafetyControl.shared.sensitiveBlockError(pid: pid) != nil
        var isSecureField = false
        if let ref = args["ref"] as? String, let el = resolve(ref) {
            let role = axString(el, kAXRoleAttribute as String) ?? ""
            let subrole = axString(el, kAXSubroleAttribute as String) ?? ""
            if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
                isSecureField = true
            }
        }

        var out: [String: Any] = [:]
        for (k, v) in args {
            let kl = k.lowercased()
            let keySensitive = sensitiveKeyFragments.contains { kl.contains($0) }
            if keySensitive || (tool == "clipboard" && kl == "text") || ((isSecureField || isSensitiveApp) && kl == "text") {
                out[k] = "[REDACTED]"
            } else if let s = v as? String, s.count > 2000 {
                out[k] = String(s.prefix(2000)) + "...(truncated)"
            } else if let sub = v as? [String: Any] {
                out[k] = redactArgs(tool: tool, args: sub, pid: pid)
            } else if let arr = v as? [[String: Any]] {
                out[k] = arr.map { redactArgs(tool: tool, args: $0, pid: pid) }
            } else {
                out[k] = v
            }
        }
        return out
    }

    /// Invoked around every `callTool` — O(1) fast no-op when recording is off.
    func recordToolExecution(
        tool: String,
        args: [String: Any],
        resultText: String,
        isError: Bool,
        elapsedMs: Int
    ) {
        guard var meta = activeMeta, let dir = activeSessionDir, !isReplaying else { return }
        guard !skipTools.contains(tool) else { return }

        let now = Date().timeIntervalSince1970
        let dtMs = lastEventEpoch > 0 ? Int((now - lastEventEpoch) * 1000.0) : 0
        lastEventEpoch = now
        meta.stepCount += 1

        var pid: pid_t = 0
        if let n = args["pid"] as? NSNumber { pid = pid_t(n.intValue) }
        if pid == 0, let ref = args["ref"] as? String, let rp = refPids[ref] { pid = rp }

        var bundleId = ""
        if pid > 0, let app = NSRunningApplication(processIdentifier: pid) {
            bundleId = app.bundleIdentifier ?? ""
        }

        var shotRel = ""
        if meta.captureScreenshots && pid > 0 && (tool == "press" || tool == "set" || tool == "scroll" || tool == "drag" || tool == "menu" || tool == "key") {
            let winIdx = (args["window"] as? NSNumber)?.intValue ?? 0
            let fname = String(format: "step-%04d.png", meta.stepCount)
            let shotPath = (dir as NSString).appendingPathComponent(fname)
            let cap = captureWindowSilent(pid, windowIdx: winIdx, path: shotPath)
            if cap.error == nil { shotRel = fname }
        }

        let safeArgs = redactArgs(tool: tool, args: args, pid: pid)
        var entry: [String: Any] = [
            "seq": meta.stepCount,
            "ts_ms": Int64(now * 1000.0),
            "dt_ms": min(dtMs, 30_000),
            "tool": tool,
            "pid": Int(pid),
            "app": pid > 0 ? appName(pid) : "",
            "bundle_id": bundleId,
            "args": safeArgs,
            "ok": !isError,
            "elapsed_ms": elapsedMs,
            "result_summary": clamp(oneLine(resultText), 240),
        ]
        if !shotRel.isEmpty { entry["screenshot"] = shotRel }

        let tracePath = (dir as NSString).appendingPathComponent("trace.jsonl")
        if let jsonData = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]),
           var line = String(data: jsonData, encoding: .utf8) {
            line.append("\n")
            if let handle = FileHandle(forWritingAtPath: tracePath) {
                handle.seekToEndOfFile()
                if let d = line.data(using: .utf8) { handle.write(d) }
                try? handle.close()
            } else {
                try? line.write(toFile: tracePath, atomically: true, encoding: .utf8)
            }
        }

        activeMeta = meta
        writeMeta(meta, in: dir)

        // Opportunistic periodic prune every 5 min
        _ = pruneExpired(force: false)
    }

    // --------------------------------------------------- Tool Actions --

    func handleRecord(_ a: [String: Any]) -> String {
        let action = ((a["action"] as? String) ?? "status").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch action {
        case "start":
            if let cur = activeMeta {
                return "ERROR: already recording session '\(cur.sessionId)' (steps=\(cur.stepCount)). Call record(action:'stop') first."
            }
            let pruneRes = pruneExpired(force: true)
            ensureRootDir()
            let now = Date()
            let epoch = now.timeIntervalSince1970
            let customTtlDays: Double
            if let h = (a["ttl_hours"] as? NSNumber)?.doubleValue, h > 0 {
                customTtlDays = h / 24.0
            } else if let d = (a["ttl_days"] as? NSNumber)?.doubleValue, d > 0 {
                customTtlDays = d
            } else {
                customTtlDays = policy.ttlDays
            }

            let sid = "rec_\(Int(epoch))_\(Int.random(in: 100...999))"
            let dir = (rootDir as NSString).appendingPathComponent(sid)
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

            let name = ((a["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let capShots = (a["capture_screenshots"] as? Bool) ?? false
            let meta = RecordingMeta(
                sessionId: sid,
                name: name.isEmpty ? sid : name,
                createdAtISO: isoNow(now),
                createdAtEpoch: epoch,
                expiresAtEpoch: epoch + customTtlDays * 86400.0,
                ttlDays: customTtlDays,
                captureScreenshots: capShots,
                stepCount: 0,
                status: "recording"
            )
            writeMeta(meta, in: dir)
            activeMeta = meta
            activeSessionDir = dir
            lastEventEpoch = epoch

            let pruneNote = (pruneRes.removedExpired + pruneRes.removedOverBudget) > 0
                ? " (auto-pruned \(pruneRes.removedExpired) expired + \(pruneRes.removedOverBudget) over-budget sessions)"
                : ""
            return "ok: recording started session_id=\(sid) name=\"\(meta.name)\" capture_screenshots=\(capShots) ttl_days=\(String(format: "%.2f", customTtlDays)) dir=\(dir)\(pruneNote)"

        case "stop":
            guard var meta = activeMeta, let dir = activeSessionDir else {
                return "ok: no active recording session"
            }
            meta.status = "completed"
            writeMeta(meta, in: dir)
            let steps = meta.stepCount
            let sid = meta.sessionId
            activeMeta = nil
            activeSessionDir = nil
            return "ok: recording stopped session_id=\(sid) steps=\(steps) dir=\(dir)"

        case "status":
            let totalMB = Double(totalDiskBytes()) / (1024.0 * 1024.0)
            let activeStr = activeMeta.map { "ACTIVE session_id=\($0.sessionId) steps=\($0.stepCount) screenshots=\($0.captureScreenshots)" } ?? "idle (off)"
            return """
            recording: \(activeStr)
            root_dir: \(rootDir)
            sessions: \(listSessionsRaw().count) | disk_used: \(String(format: "%.2f", totalMB)) MB
            retention_policy: ttl_days=\(String(format: "%.2f", policy.ttlDays)), max_total_mb=\(Int(policy.maxTotalMB)), max_sessions=\(policy.maxSessions)
            """

        case "list":
            let p = pruneExpired(force: true)
            let metas = listSessionsRaw()
            if metas.isEmpty {
                return "recordings: 0 sessions (pruned_expired=\(p.removedExpired), root=\(rootDir))"
            }
            let now = Date().timeIntervalSince1970
            var lines = ["recordings (\(metas.count), pruned_expired=\(p.removedExpired)):"]
            for m in metas {
                let remHrs = max(0, (m.expiresAtEpoch - now) / 3600.0)
                let dir = (rootDir as NSString).appendingPathComponent(m.sessionId)
                let kb = dirSizeBytes(dir) / 1024
                lines.append("  \(m.sessionId)\t[\(m.status)]\tsteps=\(m.stepCount)\t\(kb)KB\texpires_in=\(String(format: "%.1f", remHrs))h\t\"\(m.name)\"")
            }
            return lines.joined(separator: "\n")

        case "inspect":
            let sid = ((a["session_id"] as? String) ?? activeMeta?.sessionId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sid.isEmpty else { return "ERROR: session_id is required for inspect" }
            let entries = loadTraceEntries(sessionId: sid)
            guard !entries.isEmpty else { return "ERROR: no trace entries found for session_id '\(sid)'" }
            let maxLines = max(1, min(100, (a["limit"] as? NSNumber)?.intValue ?? 40))
            var lines = ["session \(sid) (\(entries.count) steps):"]
            for e in entries.prefix(maxLines) {
                let seq = (e["seq"] as? NSNumber)?.intValue ?? 0
                let tool = (e["tool"] as? String) ?? ""
                let app = (e["app"] as? String) ?? ""
                let ok = (e["ok"] as? Bool) ?? true
                let sum = (e["result_summary"] as? String) ?? ""
                lines.append("  #\(seq) [\(ok ? "ok" : "err")] \(tool) (\(app)) -> \(clamp(sum, 120))")
            }
            return lines.joined(separator: "\n")

        case "export":
            let sid = ((a["session_id"] as? String) ?? activeMeta?.sessionId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sid.isEmpty else { return "ERROR: session_id is required for export" }
            let entries = loadTraceEntries(sessionId: sid)
            guard !entries.isEmpty else { return "ERROR: no trace entries found for session_id '\(sid)'" }
            var batchSteps: [[String: Any]] = []
            for e in entries {
                guard let tool = e["tool"] as? String else { continue }
                var step = (e["args"] as? [String: Any]) ?? [:]
                step["op"] = tool
                batchSteps.append(step)
            }
            if let data = try? JSONSerialization.data(withJSONObject: ["steps": batchSteps], options: [.prettyPrinted, .sortedKeys]),
               let json = String(data: data, encoding: .utf8) {
                return json
            }
            return "ERROR: failed to serialize batch export"

        case "config":
            if let d = (a["ttl_days"] as? NSNumber)?.doubleValue, d > 0 { policy.ttlDays = d }
            if let h = (a["ttl_hours"] as? NSNumber)?.doubleValue, h > 0 { policy.ttlDays = h / 24.0 }
            if let mb = (a["max_total_mb"] as? NSNumber)?.doubleValue, mb >= 10 { policy.maxTotalMB = mb }
            if let ms = (a["max_sessions"] as? NSNumber)?.intValue, ms >= 1 { policy.maxSessions = ms }
            savePolicy()
            let p = pruneExpired(force: true)
            return "ok: updated retention policy (ttl_days=\(String(format: "%.2f", policy.ttlDays)), max_total_mb=\(Int(policy.maxTotalMB)), max_sessions=\(policy.maxSessions)); pruned=\(p.removedExpired + p.removedOverBudget)"

        case "prune":
            let p = pruneExpired(force: true)
            let freedMB = Double(p.freedBytes) / (1024.0 * 1024.0)
            return "ok: pruned expired=\(p.removedExpired), over_budget=\(p.removedOverBudget), freed=\(String(format: "%.2f", freedMB))MB, remaining=\(p.remainingCount)"

        case "delete":
            let sid = ((a["session_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if sid == "all" {
                if activeMeta != nil { return "ERROR: stop active recording before deleting all sessions" }
                let metas = listSessionsRaw()
                for m in metas {
                    try? FileManager.default.removeItem(atPath: (rootDir as NSString).appendingPathComponent(m.sessionId))
                }
                return "ok: deleted all \(metas.count) recording sessions"
            }
            guard !sid.isEmpty, !sid.contains("/"), !sid.contains("..") else {
                return "ERROR: valid session_id (or 'all') is required for delete"
            }
            if activeMeta?.sessionId == sid {
                return "ERROR: stop active session '\(sid)' before deleting it"
            }
            let dir = (rootDir as NSString).appendingPathComponent(sid)
            guard FileManager.default.fileExists(atPath: dir) else {
                return "ERROR: session_id '\(sid)' not found"
            }
            try? FileManager.default.removeItem(atPath: dir)
            return "ok: deleted recording session '\(sid)'"

        default:
            return "ERROR: unknown record action '\(action)' (use start|stop|status|list|inspect|export|config|prune|delete)"
        }
    }

    private func loadTraceEntries(sessionId: String) -> [[String: Any]] {
        guard !sessionId.contains("/"), !sessionId.contains("..") else { return [] }
        let tracePath = ((rootDir as NSString).appendingPathComponent(sessionId) as NSString).appendingPathComponent("trace.jsonl")
        guard let text = try? String(contentsOfFile: tracePath, encoding: .utf8) else { return [] }
        var out: [[String: Any]] = []
        for raw in text.split(separator: "\n") {
            let s = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty, let d = s.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { continue }
            out.append(obj)
        }
        return out
    }

    func handleReplay(_ a: [String: Any]) -> String {
        if let err = SafetyControl.shared.abortErrorIfActive() { return err }
        let sid = ((a["session_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty else { return "ERROR: session_id is required for `replay` (see `record(action:'list')`)" }

        let entries = loadTraceEntries(sessionId: sid)
        guard !entries.isEmpty else { return "ERROR: session '\(sid)' has no recorded steps" }

        let speed = max(0.25, min(20.0, (a["speed"] as? NSNumber)?.doubleValue ?? 2.0))
        let stopOnError = (a["stop_on_error"] as? Bool) ?? true
        let dryRun = (a["dry_run"] as? Bool) ?? false
        let overridePid = (a["target_pid"] as? NSNumber)?.intValue ?? 0

        if dryRun {
            var lines = ["replay dry_run session=\(sid) steps=\(entries.count) speed=\(speed)x:"]
            for e in entries {
                let seq = (e["seq"] as? NSNumber)?.intValue ?? 0
                let tool = (e["tool"] as? String) ?? ""
                let args = (e["args"] as? [String: Any]) ?? [:]
                lines.append("  #\(seq) \(tool) args=\(args.keys.sorted().joined(separator: ","))")
            }
            return lines.joined(separator: "\n")
        }

        isReplaying = true
        defer { isReplaying = false }

        var okCount = 0
        var failCount = 0
        var logLines: [String] = []
        let t0 = CFAbsoluteTimeGetCurrent()

        for (idx, e) in entries.enumerated() {
            if let abortErr = SafetyControl.shared.abortErrorIfActive() {
                logLines.append("[\(idx + 1)/\(entries.count)] ABORTED: \(abortErr)")
                failCount += 1
                break
            }
            guard let tool = e["tool"] as? String, !skipTools.contains(tool) else { continue }
            var args = (e["args"] as? [String: Any]) ?? [:]
            if overridePid > 0 && args["pid"] != nil {
                args["pid"] = overridePid
            }
            // Skip steps whose sensitive text was redacted to avoid typing literal "[REDACTED]"
            if let txt = args["text"] as? String, txt == "[REDACTED]" {
                logLines.append("[\(idx + 1)/\(entries.count)] \(tool): SKIPPED (redacted sensitive text)")
                continue
            }

            if idx > 0 {
                let rawDt = (e["dt_ms"] as? NSNumber)?.doubleValue ?? 120.0
                let waitMs = Int(min(2500.0, max(30.0, rawDt / speed)))
                if let abortErr = interruptibleSleep(ms: waitMs) {
                    logLines.append("[\(idx + 1)/\(entries.count)] ABORTED: \(abortErr)")
                    failCount += 1
                    break
                }
            }

            let resObj = executeCoreTool(tool, args)
            let isErr = (resObj["isError"] as? Bool) ?? false
            let txt = ((resObj["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            if isErr { failCount += 1 } else { okCount += 1 }
            logLines.append("[\(idx + 1)/\(entries.count)] \(tool): \(clamp(oneLine(txt), 160))")
            if isErr && stopOnError { break }
        }

        let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        let header = "replay complete: session=\(sid) ok=\(okCount) failed=\(failCount) total=\(entries.count) elapsed=\(elapsed)ms"
        if failCount > 0 && stopOnError {
            return "ERROR: \(header)\n" + logLines.joined(separator: "\n")
        }
        return header + "\n" + logLines.joined(separator: "\n")
    }
}

let RECORDER_TOOLS: [[String: Any]] = [
    [
        "name": "record",
        "description": "Opt-in trajectory recorder with automatic privacy redaction and automatic periodic retention cleanup (TTL expiration + disk/session-count budget pruning). Default OFF (zero runtime overhead). Supports start/stop/status/list/inspect/export (to `batch` JSON)/config/prune/delete.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "action": ["type": "string", "description": "status (default) | start | stop | list | inspect | export | config | prune | delete"],
                "name": ["type": "string", "description": "Optional human-readable recording name for action=start"],
                "session_id": ["type": "string", "description": "Target recording session id (or 'all' for action=delete)"],
                "capture_screenshots": ["type": "boolean", "description": "Save silent window PNG after each mutating action (default false)"],
                "ttl_days": ["type": "number", "description": "Auto-expiration TTL in days (default 7; applies to action=start or action=config)"],
                "ttl_hours": ["type": "number", "description": "Optional fine-grained auto-expiration TTL in hours"],
                "max_total_mb": ["type": "number", "description": "Disk budget cap in MB for action=config (default 500)"],
                "max_sessions": ["type": "number", "description": "Max stored sessions for action=config (default 100)"],
                "limit": ["type": "number", "description": "Max steps shown for action=inspect (default 40)"],
            ],
        ],
    ],
    [
        "name": "replay",
        "description": "Replay a recorded trajectory session step-by-step with configurable speed, emergency-stop checking, redacted-secret skipping, and optional PID remapping (`target_pid`).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "session_id": ["type": "string", "description": "Session id from `record(action:'list')`"],
                "speed": ["type": "number", "description": "Playback speed multiplier (0.25-20.0, default 2.0)"],
                "stop_on_error": ["type": "boolean", "description": "Stop replay on first failed step (default true)"],
                "target_pid": ["type": "number", "description": "Optional new PID to remap recorded actions onto a restarted app instance"],
                "dry_run": ["type": "boolean", "description": "If true, preview recorded steps without executing them"],
            ],
            "required": ["session_id"],
        ],
    ],
]

func dispatchRecorderTool(_ name: String, _ a: [String: Any]) -> [String: Any]? {
    switch name {
    case "record":
        let r = TrajectoryRecorder.shared.handleRecord(a)
        return textResult(r, isError: r.hasPrefix("ERROR"))
    case "replay":
        let r = TrajectoryRecorder.shared.handleReplay(a)
        return textResult(r, isError: r.hasPrefix("ERROR"))
    default:
        return nil
    }
}
