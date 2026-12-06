import Foundation
import AppKit

// =============================================================================
// QuietRiskGuard.swift
// Branch: feat/mac-vm-isolation
// Code-level half of the dual-layer (Rules + MCP Code) high-risk isolation gate.
//
// Policy contract:
//   1. Default: VM isolation is OFF for normal desktop/browser tasks.
//   2. High-risk trigger: When targeting installer/system-privilege/untrusted-exec
//      surfaces without an explicit user decision in the active grant store,
//      blocks silent host execution and returns `NEEDS_ISOLATION_CONFIRMATION`,
//      requiring the Agent to ask the user whether to proceed on host or switch
//      to `quiet-vm` strong isolation.
//   3. User decision recorded via `control(action:"confirm_risk", decision:"host"|"vm", scope:"...")`.
// =============================================================================

struct RiskGrant: Codable {
    let scope: String          // e.g. "installer", "system_settings", "terminal_exec", "all"
    let decision: String       // "host" | "vm"
    let grantedAtEpoch: Double
    let expiresAtEpoch: Double
    let note: String
}

struct RiskGuardState: Codable {
    var enabled: Bool = true
    var grants: [RiskGrant] = []
}

final class RiskIsolationGuard {
    static let shared = RiskIsolationGuard()

    let statePath: String
    private var state: RiskGuardState

    /// Bundle IDs whose mutating actions represent elevated host risk (installers,
    /// disk image mounters, system security/privacy preference panes, terminal).
    private let highRiskBundles: [String: (scope: String, label: String, recommendedGuest: String)] = [
        "com.apple.installer": ("installer", "macOS Package Installer (.pkg)", "macos"),
        "com.apple.frameworks.diskimages.diuiagent": ("installer", "Disk Image Mounter (.dmg)", "macos"),
        "com.apple.systempreferences": ("system_settings", "macOS System Settings", "macos"),
        "com.apple.SystemPreferences": ("system_settings", "macOS System Settings", "macos"),
    ]

    /// Dangerous shell/script patterns if sent directly into a terminal app.
    private let riskyCommandFragments = [
        "curl ", "wget ", "chmod +x", "sudo ", "rm -rf", "mkfs", "dd if=", "installer -pkg", "xattr -d com.apple.quarantine"
    ]

    private init() {
        let env = ProcessInfo.processInfo.environment
        if let f = env["QUIET_RISK_GUARD_FILE"], !f.isEmpty {
            self.statePath = f
        } else {
            self.statePath = "/tmp/quiet-computer-use-risk-grants-\(getuid()).json"
        }
        self.state = RiskGuardState()
        reload()
    }

    private func reload() {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: statePath)),
              let loaded = try? JSONDecoder().decode(RiskGuardState.self, from: d) else { return }
        state = loaded
        pruneExpiredGrants()
    }

    private func save() {
        pruneExpiredGrants()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(state) {
            try? d.write(to: URL(fileURLWithPath: statePath))
        }
    }

    private func pruneExpiredGrants() {
        let now = Date().timeIntervalSince1970
        state.grants.removeAll { $0.expiresAtEpoch <= now }
    }

    func activeGrant(forScope scope: String) -> RiskGrant? {
        reload()
        let now = Date().timeIntervalSince1970
        return state.grants.first { ($0.scope == scope || $0.scope == "all") && $0.expiresAtEpoch > now }
    }

    /// Evaluate whether a mutating desktop action on `pid` (with optional text payload)
    /// requires explicit user confirmation for VM strong isolation vs host execution.
    func checkMutatingAction(pid: pid_t, action: String, textPayload: String = "") -> String? {
        reload()
        guard state.enabled, pid > 0 else { return nil }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        let bid = app.bundleIdentifier ?? ""

        var matchedScope: String? = nil
        var reason = ""
        var recGuest = "linux"

        if let hit = highRiskBundles[bid] {
            matchedScope = hit.scope
            reason = "Mutating action '\(action)' targets high-risk host app \(hit.label) (\(bid))."
            recGuest = hit.recommendedGuest
        } else if (bid == "com.apple.Terminal" || bid == "com.googlecode.iterm2" || bid == "dev.warp.Warp-Stable") && !textPayload.isEmpty {
            let lower = textPayload.lowercased()
            if let frag = riskyCommandFragments.first(where: { lower.contains($0) }) {
                matchedScope = "terminal_exec"
                reason = "Text sent to terminal (\(bid)) contains elevated-risk command pattern '\(frag.trimmingCharacters(in: .whitespaces))'."
                recGuest = "linux"
            }
        }

        guard let scope = matchedScope else { return nil }

        if let grant = activeGrant(forScope: scope) {
            if grant.decision == "host" { return nil }
            return "ERROR: ISOLATION_REQUIRED (scope=\(scope)). User chose VM isolation for this task — run inside `quiet-vm` (recommended guest: \(recGuest)) instead of mutating host app \(bid)."
        }

        return """
        ERROR: NEEDS_ISOLATION_CONFIRMATION (scope=\(scope), recommended_guest=\(recGuest))
        Reason: \(reason)
        Policy: VM isolation is OFF by default, and high-risk host mutations must not proceed without asking the user first.
        Required next step: Ask the user whether to (A) isolate in `quiet-vm` (\(recGuest) VM) or (B) proceed directly on host.
        If the user approves host execution, call `control(action:"confirm_risk", decision:"host", scope:"\(scope)")` and retry.
        """
    }

    func handleControlAction(_ action: String, args: [String: Any]) -> String? {
        switch action {
        case "risk_status":
            reload()
            let now = Date().timeIntervalSince1970
            let grantLines = state.grants.map { g in
                let remMin = max(0, Int((g.expiresAtEpoch - now) / 60.0))
                return "  - scope=\(g.scope) decision=\(g.decision) expires_in=\(remMin)m note=\"\(g.note)\""
            }
            return """
            risk_isolation_guard: \(state.enabled ? "ON (dual-layer rules + MCP gate)" : "OFF")
            default_vm_isolation: OFF (lazy on-demand, asks user only on high-risk triggers)
            state_file: \(statePath)
            active_grants (\(state.grants.count)):
            \(grantLines.isEmpty ? "  (none)" : grantLines.joined(separator: "\n"))
            """

        case "confirm_risk":
            reload()
            let decision = ((args["decision"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard decision == "host" || decision == "vm" else {
                return "ERROR: confirm_risk requires `decision`: 'host' or 'vm'"
            }
            let scope = ((args["scope"] as? String) ?? "all").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let ttlMin = max(1.0, min(1440.0, (args["ttl_minutes"] as? NSNumber)?.doubleValue ?? 60.0))
            let note = (args["reason"] as? String) ?? "user confirmed"
            let now = Date().timeIntervalSince1970
            state.grants.removeAll { $0.scope == scope }
            state.grants.append(RiskGrant(
                scope: scope,
                decision: decision,
                grantedAtEpoch: now,
                expiresAtEpoch: now + ttlMin * 60.0,
                note: note
            ))
            save()
            return "ok: recorded user risk decision='\(decision)' for scope='\(scope)' (ttl=\(Int(ttlMin))m)"

        case "clear_risk_grants":
            reload()
            state.grants.removeAll()
            save()
            return "ok: cleared all active risk-isolation grants"

        case "risk_guard_on":
            reload()
            state.enabled = true
            save()
            return "ok: high-risk VM isolation gate enabled"

        case "risk_guard_off":
            reload()
            state.enabled = false
            save()
            return "ok: high-risk VM isolation gate disabled"

        default:
            return nil
        }
    }
}
