using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Web.Script.Serialization;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    /// <summary>
    /// Dual-layer high-risk VM/Sandbox isolation gate for Windows (mirrors macOS QuietRiskGuard.swift).
    /// Policy: isolation is OFF by default for normal tasks. High-risk host mutations
    /// (installers, system settings/registry, dangerous shell commands) return
    /// NEEDS_ISOLATION_CONFIRMATION until the user approves host execution or chooses isolation.
    /// </summary>
    internal static class RiskIsolationGuard
    {
        private sealed class RiskGrant
        {
            public string Scope;
            public string Decision; // "host" | "vm"
            public string Reason;
            public double ExpiresAtEpoch;
        }

        private sealed class HighRiskRule
        {
            public string Scope;
            public string Label;
            public string RecommendedGuest;

            public HighRiskRule(string scope, string label, string recommendedGuest)
            {
                Scope = scope;
                Label = label;
                RecommendedGuest = recommendedGuest;
            }
        }

        private static readonly object SyncRoot = new object();
        private static bool _enabled = true;
        private static readonly List<RiskGrant> Grants = new List<RiskGrant>();

        private static readonly Dictionary<string, HighRiskRule> HighRiskProcesses =
            new Dictionary<string, HighRiskRule>(StringComparer.OrdinalIgnoreCase)
            {
                { "msiexec", new HighRiskRule("installer", "Windows Installer (msiexec)", "windows-sandbox") },
                { "setup", new HighRiskRule("installer", "Windows Setup Installer", "windows-sandbox") },
                { "systemsettings", new HighRiskRule("system_settings", "Windows Settings", "windows-sandbox") },
                { "control", new HighRiskRule("system_settings", "Windows Control Panel", "windows-sandbox") },
                { "regedit", new HighRiskRule("system_settings", "Windows Registry Editor", "windows-sandbox") },
                { "mmc", new HighRiskRule("system_settings", "Microsoft Management Console", "windows-sandbox") },
                { "secpol", new HighRiskRule("system_settings", "Local Security Policy", "windows-sandbox") },
                { "gpedit", new HighRiskRule("system_settings", "Group Policy Editor", "windows-sandbox") }
            };

        private static readonly HashSet<string> TerminalProcesses =
            new HashSet<string>(StringComparer.OrdinalIgnoreCase)
            {
                "cmd",
                "powershell",
                "pwsh",
                "windowsterminal",
                "wt",
                "conhost",
                "mintty",
                "bash",
                "wsl"
            };

        private static readonly string[] RiskyCommandFragments = new string[]
        {
            "curl ",
            "wget ",
            "irm ",
            "invoke-webrequest",
            "invoke-restmethod",
            "invoke-expression",
            "| iex",
            "|iex",
            "rm -rf",
            "remove-item -recurse -force c:\\",
            "format ",
            "diskpart",
            "bcdedit",
            "reg delete",
            "schtasks /create",
            "net user ",
            "net localgroup administrators",
            "set-mppreference",
            "add-mppreference",
            "powershell -enc",
            "powershell.exe -enc"
        };

        private static string GetStatePath()
        {
            string envPath = Environment.GetEnvironmentVariable("QUIET_RISK_GUARD_FILE");
            if (!string.IsNullOrWhiteSpace(envPath))
            {
                return envPath.Trim();
            }
            string dir = Path.GetDirectoryName(IpcPaths.GetSafetyConfigFilePath());
            return Path.Combine(string.IsNullOrEmpty(dir) ? Path.GetTempPath() : dir, "risk-grants.json");
        }

        private static double NowEpoch()
        {
            return (DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalSeconds;
        }

        private static void ReloadLocked()
        {
            string path = GetStatePath();
            Dictionary<string, object> data = IpcPaths.ReadJsonDictionary(path);
            if (data == null)
            {
                PruneExpiredLocked();
                return;
            }

            object enObj;
            if (data.TryGetValue("enabled", out enObj) && enObj is bool)
            {
                _enabled = (bool)enObj;
            }

            Grants.Clear();
            object grantsObj;
            if (data.TryGetValue("grants", out grantsObj) && grantsObj is IEnumerable)
            {
                foreach (object item in (IEnumerable)grantsObj)
                {
                    Dictionary<string, object> g = item as Dictionary<string, object>;
                    if (g == null) continue;
                    RiskGrant grant = new RiskGrant();
                    grant.Scope = McpStdioServer.GetString(g, "scope", string.Empty);
                    grant.Decision = McpStdioServer.GetString(g, "decision", string.Empty);
                    grant.Reason = McpStdioServer.GetString(g, "reason", string.Empty);
                    double? exp = McpStdioServer.GetNullableDouble(g, "expiresAtEpoch");
                    grant.ExpiresAtEpoch = exp.HasValue ? exp.Value : 0.0;
                    if (!string.IsNullOrEmpty(grant.Scope) && !string.IsNullOrEmpty(grant.Decision))
                    {
                        Grants.Add(grant);
                    }
                }
            }
            PruneExpiredLocked();
        }

        private static void SaveLocked()
        {
            PruneExpiredLocked();
            List<Dictionary<string, object>> list = new List<Dictionary<string, object>>();
            for (int i = 0; i < Grants.Count; i++)
            {
                RiskGrant g = Grants[i];
                Dictionary<string, object> d = new Dictionary<string, object>();
                d["scope"] = g.Scope;
                d["decision"] = g.Decision;
                d["reason"] = g.Reason ?? string.Empty;
                d["expiresAtEpoch"] = g.ExpiresAtEpoch;
                list.Add(d);
            }
            Dictionary<string, object> payload = new Dictionary<string, object>();
            payload["enabled"] = _enabled;
            payload["grants"] = list;
            IpcPaths.WriteJsonAtomic(GetStatePath(), payload);
        }

        private static void PruneExpiredLocked()
        {
            double now = NowEpoch();
            for (int i = Grants.Count - 1; i >= 0; i--)
            {
                if (Grants[i].ExpiresAtEpoch <= now)
                {
                    Grants.RemoveAt(i);
                }
            }
        }

        private static RiskGrant FindActiveGrantLocked(string scope)
        {
            double now = NowEpoch();
            for (int i = 0; i < Grants.Count; i++)
            {
                RiskGrant g = Grants[i];
                if ((string.Equals(g.Scope, scope, StringComparison.OrdinalIgnoreCase)
                    || string.Equals(g.Scope, "all", StringComparison.OrdinalIgnoreCase))
                    && g.ExpiresAtEpoch > now)
                {
                    return g;
                }
            }
            return null;
        }

        public static string CheckMutatingAction(int pid, IntPtr hWnd, string action, string textPayload)
        {
            int effectivePid = pid;
            if (effectivePid <= 0 && hWnd != IntPtr.Zero)
            {
                uint p;
                Win32Native.GetWindowThreadProcessId(hWnd, out p);
                effectivePid = (int)p;
            }
            if (effectivePid <= 0)
            {
                return null;
            }

            string procName = NormalizeProcessName(UiaTreeBuilder.GetProcessNameSafe(effectivePid));
            if (string.IsNullOrEmpty(procName))
            {
                return null;
            }

            string matchedScope = null;
            string reason = string.Empty;
            string recGuest = "wsl2-linux";

            HighRiskRule rule;
            if (HighRiskProcesses.TryGetValue(procName, out rule))
            {
                matchedScope = rule.Scope;
                reason = string.Format(
                    "Mutating action '{0}' targets high-risk host app {1} ({2}.exe).",
                    action,
                    rule.Label,
                    procName);
                recGuest = rule.RecommendedGuest;
            }
            else if (TerminalProcesses.Contains(procName) && !string.IsNullOrWhiteSpace(textPayload))
            {
                string lower = textPayload.ToLowerInvariant();
                for (int i = 0; i < RiskyCommandFragments.Length; i++)
                {
                    if (lower.IndexOf(RiskyCommandFragments[i], StringComparison.Ordinal) >= 0)
                    {
                        matchedScope = "terminal_exec";
                        reason = string.Format(
                            "Text sent to terminal ({0}.exe) contains elevated-risk command pattern '{1}'.",
                            procName,
                            RiskyCommandFragments[i].Trim());
                        recGuest = "wsl2-linux";
                        break;
                    }
                }
            }

            if (string.IsNullOrEmpty(matchedScope))
            {
                return null;
            }

            lock (SyncRoot)
            {
                ReloadLocked();
                if (!_enabled)
                {
                    return null;
                }

                RiskGrant grant = FindActiveGrantLocked(matchedScope);
                if (grant != null)
                {
                    if (string.Equals(grant.Decision, "host", StringComparison.OrdinalIgnoreCase))
                    {
                        return null;
                    }
                    return string.Format(
                        "ERROR: ISOLATION_REQUIRED (scope={0}). User chose VM/Sandbox isolation for this task — run inside `quiet-vm` (recommended guest: {1}) instead of mutating host app {2}.exe.",
                        matchedScope,
                        recGuest,
                        procName);
                }
            }

            return string.Format(
                "ERROR: NEEDS_ISOLATION_CONFIRMATION (scope={0}, recommended_guest={1})\n" +
                "Reason: {2}\n" +
                "Policy: VM/Sandbox isolation is OFF by default, and high-risk host mutations must not proceed without asking the user first.\n" +
                "Required next step: Ask the user whether to (A) isolate in `quiet-vm` ({1}) or (B) proceed directly on host.\n" +
                "If the user approves host execution, call `control(action:\"confirm_risk\", decision:\"host\", scope:\"{0}\")` and retry.",
                matchedScope,
                recGuest,
                reason);
        }

        public static string HandleControlAction(string action, Dictionary<string, object> args)
        {
            switch (action)
            {
                case "risk_status":
                {
                    lock (SyncRoot)
                    {
                        ReloadLocked();
                        double now = NowEpoch();
                        StringBuilder sb = new StringBuilder();
                        sb.AppendLine("risk_guard: " + (_enabled ? "enabled" : "disabled"));
                        sb.AppendLine("state_file: " + GetStatePath());
                        if (Grants.Count == 0)
                        {
                            sb.Append("active_grants: (none)");
                        }
                        else
                        {
                            sb.AppendLine("active_grants:");
                            for (int i = 0; i < Grants.Count; i++)
                            {
                                RiskGrant g = Grants[i];
                                int rem = Math.Max(0, (int)(g.ExpiresAtEpoch - now));
                                sb.AppendFormat("  - scope={0} decision={1} ttl_remaining={2}s reason={3}\n",
                                    g.Scope, g.Decision, rem, g.Reason);
                            }
                        }
                        return sb.ToString().TrimEnd();
                    }
                }
                case "confirm_risk":
                {
                    string decision = McpStdioServer.GetString(args, "decision", string.Empty).Trim().ToLowerInvariant();
                    if (decision != "host" && decision != "vm")
                    {
                        return "ERROR: confirm_risk requires decision='host' or decision='vm'";
                    }
                    string scope = McpStdioServer.GetString(args, "scope", "all").Trim().ToLowerInvariant();
                    if (string.IsNullOrEmpty(scope)) scope = "all";
                    int ttlMin = Math.Max(1, Math.Min(480, McpStdioServer.GetInt(args, "ttl_minutes", 60)));
                    string reason = McpStdioServer.GetString(args, "reason", "user approved");

                    lock (SyncRoot)
                    {
                        ReloadLocked();
                        for (int i = Grants.Count - 1; i >= 0; i--)
                        {
                            if (string.Equals(Grants[i].Scope, scope, StringComparison.OrdinalIgnoreCase))
                            {
                                Grants.RemoveAt(i);
                            }
                        }
                        RiskGrant g = new RiskGrant();
                        g.Scope = scope;
                        g.Decision = decision;
                        g.Reason = reason;
                        g.ExpiresAtEpoch = NowEpoch() + (ttlMin * 60.0);
                        Grants.Add(g);
                        SaveLocked();
                    }
                    return string.Format("ok: recorded risk decision '{0}' for scope '{1}' (ttl={2}m)", decision, scope, ttlMin);
                }
                case "clear_risk_grants":
                {
                    lock (SyncRoot)
                    {
                        ReloadLocked();
                        Grants.Clear();
                        SaveLocked();
                    }
                    return "ok: cleared all risk isolation grants";
                }
                case "risk_guard_on":
                {
                    lock (SyncRoot)
                    {
                        ReloadLocked();
                        _enabled = true;
                        SaveLocked();
                    }
                    return "ok: high-risk VM/Sandbox isolation guard enabled";
                }
                case "risk_guard_off":
                {
                    lock (SyncRoot)
                    {
                        ReloadLocked();
                        _enabled = false;
                        SaveLocked();
                    }
                    return "ok: high-risk VM/Sandbox isolation guard disabled";
                }
                default:
                    return null;
            }
        }

        private static string NormalizeProcessName(string raw)
        {
            if (string.IsNullOrWhiteSpace(raw) || raw == "?") return string.Empty;
            string s = raw.Trim().ToLowerInvariant();
            if (s.EndsWith(".exe", StringComparison.Ordinal))
            {
                s = s.Substring(0, s.Length - 4);
            }
            return s;
        }
    }
}
