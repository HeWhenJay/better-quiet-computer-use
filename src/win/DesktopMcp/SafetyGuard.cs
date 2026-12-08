using System;
using System.Collections;
using System.Collections.Generic;
using System.Text;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    /// <summary>
    /// Enforces cross-process emergency stop checks, sensitive-app guardrails, and the MCP `control` tool.
    /// </summary>
    internal static class SafetyGuard
    {
        private static readonly string[] DefaultSensitiveTargets = new string[]
        {
            "1password",
            "bitwarden",
            "keepass",
            "keepassxc",
            "lastpass",
            "dashlane",
            "credwiz"
        };

        private static readonly object SyncRoot = new object();
        private static bool _guardEnabled = true;
        private static readonly HashSet<string> BlockedTargets = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private static readonly HashSet<string> AllowedOverrides = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private static bool _initialized;

        public static bool CheckAbortOrError(string toolName, out string error)
        {
            error = null;
            string abortReason;
            string abortSource;
            if (IpcPaths.IsAbortActive(out abortReason, out abortSource))
            {
                error = "ERROR: EMERGENCY_STOP active (" + abortReason + ") while running '"
                    + toolName + "'. Call control(action:'resume') to clear.";
                return false;
            }
            return true;
        }

        public static bool CheckAllowedOrError(int pid, IntPtr hWnd, string toolName, out string error)
        {
            if (!CheckAbortOrError(toolName, out error))
            {
                return false;
            }

            lock (SyncRoot)
            {
                LoadConfigLocked();
                if (!_guardEnabled)
                {
                    return true;
                }

                int effectivePid = pid > 0 ? pid : ResolvePidFromHwnd(hWnd);
                string procName = NormalizeProcessName(UiaTreeBuilder.GetProcessNameSafe(effectivePid));
                string winTitle = hWnd != IntPtr.Zero
                    ? UiaTreeBuilder.OneLine(Win32Native.GetWindowTitle(hWnd))
                    : string.Empty;

                if (IsAllowedOverrideLocked(procName, winTitle))
                {
                    return true;
                }

                string matchedRule;
                if (IsSensitiveMatchLocked(procName, winTitle, out matchedRule))
                {
                    string displayProc = string.IsNullOrEmpty(procName) ? ("pid=" + effectivePid) : procName;
                    error = "ERROR: sensitive-app guard blocked '" + toolName + "' on '" + displayProc
                        + "' (matched rule '" + matchedRule + "', title=\""
                        + UiaTreeBuilder.Clamp(winTitle, 60)
                        + "\"). Call control(action:'allow_app', target:'" + displayProc
                        + "') to allow or control(action:'guard_off') to disable.";
                    return false;
                }
            }

            return true;
        }

        public static string ExecuteControlTool(Dictionary<string, object> args)
        {
            string action = McpStdioServer.GetString(args, "action", "status").Trim().ToLowerInvariant();
            if (string.IsNullOrEmpty(action))
            {
                action = "status";
            }

            switch (action)
            {
                case "abort":
                case "stop":
                    return HandleAbort(args);
                case "resume":
                case "clear":
                    return HandleResume();
                case "allow_app":
                    return HandleAllowApp(args);
                case "block_app":
                    return HandleBlockApp(args);
                case "guard_on":
                    return SetGuardEnabled(true);
                case "guard_off":
                    return SetGuardEnabled(false);
                case "status":
                    return BuildStatusSummary();
                default:
                {
                    string riskRes = RiskIsolationGuard.HandleControlAction(action, args);
                    if (riskRes != null)
                    {
                        return riskRes;
                    }
                    return "ERROR: unknown control action '" + action
                        + "'; supported: status, abort, resume, allow_app, block_app, guard_on, guard_off, risk_status, confirm_risk, clear_risk_grants, risk_guard_on, risk_guard_off";
                }
            }
        }

        private static string HandleAbort(Dictionary<string, object> args)
        {
            string reason = McpStdioServer.GetString(args, "reason", string.Empty).Trim();
            if (string.IsNullOrEmpty(reason))
            {
                reason = "MCP 触发急停";
            }

            IpcPaths.WriteAbortSentinel(reason, "mcp");

            Dictionary<string, object> cmd = new Dictionary<string, object>();
            cmd["cmd"] = "abort";
            cmd["reason"] = reason;
            cmd["source"] = "mcp";
            CursorPipeClient.NotifyAsync(cmd, false);

            return "ok: EMERGENCY_STOP activated (reason=" + reason
                + "). All write actions are blocked until control(action:'resume').";
        }

        private static string HandleResume()
        {
            IpcPaths.ClearAbortSentinel();

            Dictionary<string, object> cmd = new Dictionary<string, object>();
            cmd["cmd"] = "resume";
            CursorPipeClient.NotifyAsync(cmd, false);

            return "ok: EMERGENCY_STOP cleared; operations resumed.";
        }

        private static string HandleAllowApp(Dictionary<string, object> args)
        {
            string target = NormalizeTargetToken(McpStdioServer.GetString(args, "target", string.Empty));
            if (string.IsNullOrEmpty(target))
            {
                return "ERROR: target (process name or title keyword) is required for allow_app";
            }

            lock (SyncRoot)
            {
                LoadConfigLocked();
                AllowedOverrides.Add(target);
                SaveConfigLocked();
            }

            return "ok: allowed '" + target + "' in sensitive-app guard";
        }

        private static string HandleBlockApp(Dictionary<string, object> args)
        {
            string target = NormalizeTargetToken(McpStdioServer.GetString(args, "target", string.Empty));
            if (string.IsNullOrEmpty(target))
            {
                return "ERROR: target (process name or title keyword) is required for block_app";
            }

            lock (SyncRoot)
            {
                LoadConfigLocked();
                AllowedOverrides.Remove(target);
                BlockedTargets.Add(target);
                SaveConfigLocked();
            }

            return "ok: added '" + target + "' to sensitive-app guard blocklist";
        }

        private static string SetGuardEnabled(bool enabled)
        {
            lock (SyncRoot)
            {
                LoadConfigLocked();
                _guardEnabled = enabled;
                SaveConfigLocked();
            }

            return "ok: sensitive-app guard " + (enabled ? "enabled" : "disabled");
        }

        private static string BuildStatusSummary()
        {
            string abortReason;
            string abortSource;
            bool aborted = IpcPaths.IsAbortActive(out abortReason, out abortSource);

            bool guardEnabled;
            List<string> blocked;
            List<string> allowed;
            lock (SyncRoot)
            {
                LoadConfigLocked();
                guardEnabled = _guardEnabled;
                blocked = SortedList(BlockedTargets);
                allowed = SortedList(AllowedOverrides);
            }

            StringBuilder sb = new StringBuilder();
            sb.AppendLine("emergency_stop: " + (aborted ? "ACTIVE" : "inactive"));
            if (aborted)
            {
                sb.AppendLine("abort_reason: " + abortReason);
                if (!string.IsNullOrEmpty(abortSource))
                {
                    sb.AppendLine("abort_source: " + abortSource);
                }
            }
            sb.AppendLine("abort_sentinel: " + IpcPaths.GetAbortFilePath());
            sb.AppendLine("sensitive_guard: " + (guardEnabled ? "enabled" : "disabled"));
            sb.AppendLine("safety_config: " + IpcPaths.GetSafetyConfigFilePath());
            sb.AppendLine("blocked_targets: " + (blocked.Count > 0 ? string.Join(", ", blocked.ToArray()) : "(none)"));
            sb.AppendLine("allowed_overrides: " + (allowed.Count > 0 ? string.Join(", ", allowed.ToArray()) : "(none)"));
            sb.Append("uipi_note: On Windows UIPI, a non-elevated quiet-cursor daemon cannot read double-ESC keys when an Administrator window is foreground, and non-elevated quiet-win cannot automate elevated windows; use the status capsule stop button or control(action:'abort').");
            return sb.ToString();
        }

        private static void LoadConfigLocked()
        {
            if (!_initialized)
            {
                ResetDefaultsLocked();
                _initialized = true;
            }

            Dictionary<string, object> data = IpcPaths.ReadJsonDictionary(IpcPaths.GetSafetyConfigFilePath());
            if (data == null)
            {
                return;
            }

            object guardObj;
            if (data.TryGetValue("guardEnabled", out guardObj) && guardObj is bool)
            {
                _guardEnabled = (bool)guardObj;
            }

            object blockedObj;
            if (data.TryGetValue("blockedTargets", out blockedObj) && blockedObj is IEnumerable)
            {
                HashSet<string> loadedBlocked = ReadNormalizedSet((IEnumerable)blockedObj);
                if (loadedBlocked.Count > 0)
                {
                    BlockedTargets.Clear();
                    foreach (string item in loadedBlocked)
                    {
                        BlockedTargets.Add(item);
                    }
                }
            }

            object allowedObj;
            if (data.TryGetValue("allowedOverrides", out allowedObj) && allowedObj is IEnumerable)
            {
                HashSet<string> loadedAllowed = ReadNormalizedSet((IEnumerable)allowedObj);
                AllowedOverrides.Clear();
                foreach (string item in loadedAllowed)
                {
                    AllowedOverrides.Add(item);
                }
            }
        }

        private static void SaveConfigLocked()
        {
            Dictionary<string, object> payload = new Dictionary<string, object>();
            payload["guardEnabled"] = _guardEnabled;
            payload["blockedTargets"] = SortedList(BlockedTargets).ToArray();
            payload["allowedOverrides"] = SortedList(AllowedOverrides).ToArray();
            payload["updatedAt"] = DateTime.UtcNow.ToString("o");
            IpcPaths.WriteJsonAtomic(IpcPaths.GetSafetyConfigFilePath(), payload);
        }

        private static void ResetDefaultsLocked()
        {
            _guardEnabled = true;
            BlockedTargets.Clear();
            for (int i = 0; i < DefaultSensitiveTargets.Length; i++)
            {
                BlockedTargets.Add(DefaultSensitiveTargets[i]);
            }
            AllowedOverrides.Clear();
        }

        private static bool IsAllowedOverrideLocked(string procName, string winTitle)
        {
            foreach (string allowed in AllowedOverrides)
            {
                if (string.IsNullOrEmpty(allowed))
                {
                    continue;
                }
                if (!string.IsNullOrEmpty(procName) && string.Equals(procName, allowed, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
                if (!string.IsNullOrEmpty(winTitle) && winTitle.IndexOf(allowed, StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    return true;
                }
            }
            return false;
        }

        private static bool IsSensitiveMatchLocked(string procName, string winTitle, out string matchedRule)
        {
            matchedRule = string.Empty;
            foreach (string blocked in BlockedTargets)
            {
                if (string.IsNullOrEmpty(blocked))
                {
                    continue;
                }
                if (!string.IsNullOrEmpty(procName) && procName.IndexOf(blocked, StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    matchedRule = blocked;
                    return true;
                }
                if (!string.IsNullOrEmpty(winTitle) && winTitle.IndexOf(blocked, StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    matchedRule = blocked;
                    return true;
                }
            }
            return false;
        }

        private static HashSet<string> ReadNormalizedSet(IEnumerable items)
        {
            HashSet<string> set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (object item in items)
            {
                string norm = NormalizeTargetToken(Convert.ToString(item));
                if (!string.IsNullOrEmpty(norm))
                {
                    set.Add(norm);
                }
            }
            return set;
        }

        private static List<string> SortedList(HashSet<string> set)
        {
            List<string> list = new List<string>(set);
            list.Sort(StringComparer.OrdinalIgnoreCase);
            return list;
        }

        private static string NormalizeProcessName(string raw)
        {
            if (string.IsNullOrWhiteSpace(raw) || string.Equals(raw, "?", StringComparison.Ordinal))
            {
                return string.Empty;
            }
            return NormalizeTargetToken(raw);
        }

        private static string NormalizeTargetToken(string raw)
        {
            if (string.IsNullOrWhiteSpace(raw))
            {
                return string.Empty;
            }
            string lower = raw.Trim().ToLowerInvariant();
            if (lower.EndsWith(".exe", StringComparison.Ordinal))
            {
                lower = lower.Substring(0, lower.Length - 4);
            }
            return lower;
        }

        private static int ResolvePidFromHwnd(IntPtr hWnd)
        {
            if (hWnd == IntPtr.Zero)
            {
                return 0;
            }
            uint pid;
            Win32Native.GetWindowThreadProcessId(hWnd, out pid);
            return (int)pid;
        }
    }
}
