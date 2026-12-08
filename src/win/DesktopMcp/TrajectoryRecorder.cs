using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    /// <summary>
    /// Opt-in trajectory recorder & replay for Windows (mirrors macOS QuietRecorder.swift).
    /// Default OFF (0 runtime overhead). Automatically redacts secrets/passwords/tokens and
    /// prunes expired sessions by TTL, session count, and disk MB cap.
    /// </summary>
    internal static class TrajectoryRecorder
    {
        private sealed class RecordedStep
        {
            public int Index;
            public double TimestampEpoch;
            public string Tool;
            public Dictionary<string, object> Args;
            public bool IsError;
            public int ElapsedMs;
            public string ResultPreview;
            public bool Redacted;
            public string ScreenshotPath;
        }

        private sealed class SessionData
        {
            public string SessionId;
            public string Name;
            public double CreatedAtEpoch;
            public double UpdatedAtEpoch;
            public double ExpiresAtEpoch;
            public bool CaptureScreenshots;
            public List<RecordedStep> Steps = new List<RecordedStep>();
        }

        private static readonly object SyncRoot = new object();
        private static bool _isRecording;
        private static SessionData _activeSession;
        private static double _defaultTtlHours = 24.0 * 7.0;
        private static int _maxSessions = 100;
        private static int _maxTotalMb = 500;
        private static DateTime _lastPruneUtc = DateTime.MinValue;

        private static readonly Regex SecretPattern = new Regex(
            "(password|passwd|pwd|secret|token|api[_-]?key|private[_-]?key|bearer\\s+[a-z0-9._-]+|sk-[a-z0-9]{16,}|ghp_[a-z0-9]{20,}|AIza[0-9A-Za-z_-]{20,})",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly HashSet<string> NonRecordableTools = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "record",
            "replay",
            "info"
        };

        private static readonly HashSet<string> ReplayableTools = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "press",
            "set",
            "key",
            "hover",
            "scroll",
            "drag",
            "menu",
            "clipboard",
            "observe",
            "perceive",
            "shot",
            "find",
            "ocr_find",
            "batch"
        };

        public static bool IsRecording
        {
            get
            {
                lock (SyncRoot)
                {
                    return _isRecording && _activeSession != null;
                }
            }
        }

        private static string GetBaseDir()
        {
            string envDir = Environment.GetEnvironmentVariable("QUIET_RECORD_DIR");
            if (!string.IsNullOrWhiteSpace(envDir))
            {
                return envDir.Trim();
            }
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            return Path.Combine(Path.Combine(home, ".quiet-computer-use"), "recordings");
        }

        private static string GetConfigPath()
        {
            return Path.Combine(GetBaseDir(), "config.json");
        }

        private static double NowEpoch()
        {
            return (DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalSeconds;
        }

        private static void EnsureDir()
        {
            string dir = GetBaseDir();
            if (!Directory.Exists(dir))
            {
                Directory.CreateDirectory(dir);
            }
        }

        private static void LoadConfigLocked()
        {
            Dictionary<string, object> cfg = IpcPaths.ReadJsonDictionary(GetConfigPath());
            if (cfg == null) return;
            double? ttlH = McpStdioServer.GetNullableDouble(cfg, "defaultTtlHours");
            if (ttlH.HasValue && ttlH.Value >= 0.5 && ttlH.Value <= 8760.0) _defaultTtlHours = ttlH.Value;
            int maxS = McpStdioServer.GetInt(cfg, "maxSessions", _maxSessions);
            if (maxS >= 1 && maxS <= 5000) _maxSessions = maxS;
            int maxMb = McpStdioServer.GetInt(cfg, "maxTotalMb", _maxTotalMb);
            if (maxMb >= 10 && maxMb <= 10240) _maxTotalMb = maxMb;
        }

        private static void SaveConfigLocked()
        {
            EnsureDir();
            Dictionary<string, object> cfg = new Dictionary<string, object>();
            cfg["defaultTtlHours"] = _defaultTtlHours;
            cfg["maxSessions"] = _maxSessions;
            cfg["maxTotalMb"] = _maxTotalMb;
            IpcPaths.WriteJsonAtomic(GetConfigPath(), cfg);
        }

        private static void SaveSessionLocked(SessionData s)
        {
            EnsureDir();
            string path = Path.Combine(GetBaseDir(), s.SessionId + ".json");
            Dictionary<string, object> d = new Dictionary<string, object>();
            d["sessionId"] = s.SessionId;
            d["name"] = s.Name ?? string.Empty;
            d["createdAtEpoch"] = s.CreatedAtEpoch;
            d["updatedAtEpoch"] = s.UpdatedAtEpoch;
            d["expiresAtEpoch"] = s.ExpiresAtEpoch;
            d["captureScreenshots"] = s.CaptureScreenshots;

            List<Dictionary<string, object>> steps = new List<Dictionary<string, object>>();
            for (int i = 0; i < s.Steps.Count; i++)
            {
                RecordedStep st = s.Steps[i];
                Dictionary<string, object> sd = new Dictionary<string, object>();
                sd["index"] = st.Index;
                sd["timestampEpoch"] = st.TimestampEpoch;
                sd["tool"] = st.Tool;
                sd["args"] = st.Args ?? new Dictionary<string, object>();
                sd["isError"] = st.IsError;
                sd["elapsedMs"] = st.ElapsedMs;
                sd["resultPreview"] = st.ResultPreview ?? string.Empty;
                sd["redacted"] = st.Redacted;
                if (!string.IsNullOrEmpty(st.ScreenshotPath)) sd["screenshotPath"] = st.ScreenshotPath;
                steps.Add(sd);
            }
            d["steps"] = steps;
            IpcPaths.WriteJsonAtomic(path, d);
        }

        private static SessionData LoadSession(string sessionId)
        {
            string clean = SanitizeSessionId(sessionId);
            if (string.IsNullOrEmpty(clean)) return null;
            string path = Path.Combine(GetBaseDir(), clean + ".json");
            Dictionary<string, object> d = IpcPaths.ReadJsonDictionary(path);
            if (d == null) return null;

            SessionData s = new SessionData();
            s.SessionId = McpStdioServer.GetString(d, "sessionId", clean);
            s.Name = McpStdioServer.GetString(d, "name", string.Empty);
            double? cAt = McpStdioServer.GetNullableDouble(d, "createdAtEpoch");
            double? uAt = McpStdioServer.GetNullableDouble(d, "updatedAtEpoch");
            double? eAt = McpStdioServer.GetNullableDouble(d, "expiresAtEpoch");
            s.CreatedAtEpoch = cAt.HasValue ? cAt.Value : 0;
            s.UpdatedAtEpoch = uAt.HasValue ? uAt.Value : 0;
            s.ExpiresAtEpoch = eAt.HasValue ? eAt.Value : 0;
            s.CaptureScreenshots = McpStdioServer.GetBool(d, "captureScreenshots", false);

            object stepsObj;
            if (d.TryGetValue("steps", out stepsObj) && stepsObj is IEnumerable)
            {
                foreach (object item in (IEnumerable)stepsObj)
                {
                    Dictionary<string, object> sd = item as Dictionary<string, object>;
                    if (sd == null) continue;
                    RecordedStep st = new RecordedStep();
                    st.Index = McpStdioServer.GetInt(sd, "index", s.Steps.Count + 1);
                    double? ts = McpStdioServer.GetNullableDouble(sd, "timestampEpoch");
                    st.TimestampEpoch = ts.HasValue ? ts.Value : 0;
                    st.Tool = McpStdioServer.GetString(sd, "tool", string.Empty);
                    object ao;
                    st.Args = (sd.TryGetValue("args", out ao) && ao is Dictionary<string, object>)
                        ? (Dictionary<string, object>)ao
                        : new Dictionary<string, object>();
                    st.IsError = McpStdioServer.GetBool(sd, "isError", false);
                    st.ElapsedMs = McpStdioServer.GetInt(sd, "elapsedMs", 0);
                    st.ResultPreview = McpStdioServer.GetString(sd, "resultPreview", string.Empty);
                    st.Redacted = McpStdioServer.GetBool(sd, "redacted", false);
                    st.ScreenshotPath = McpStdioServer.GetString(sd, "screenshotPath", string.Empty);
                    s.Steps.Add(st);
                }
            }
            return s;
        }

        private static string SanitizeSessionId(string raw)
        {
            if (string.IsNullOrWhiteSpace(raw)) return string.Empty;
            StringBuilder sb = new StringBuilder();
            string s = raw.Trim();
            for (int i = 0; i < s.Length; i++)
            {
                char c = s[i];
                if (char.IsLetterOrDigit(c) || c == '_' || c == '-')
                {
                    sb.Append(c);
                }
            }
            return sb.ToString();
        }

        private static Dictionary<string, object> RedactArgs(string tool, Dictionary<string, object> args, out bool redacted)
        {
            redacted = false;
            Dictionary<string, object> copy = new Dictionary<string, object>();
            if (args == null) return copy;

            foreach (KeyValuePair<string, object> kv in args)
            {
                string key = kv.Key ?? string.Empty;
                object val = kv.Value;
                if (val is string)
                {
                    string sv = (string)val;
                    bool sensitiveKey = key.IndexOf("password", StringComparison.OrdinalIgnoreCase) >= 0
                        || key.IndexOf("secret", StringComparison.OrdinalIgnoreCase) >= 0
                        || key.IndexOf("token", StringComparison.OrdinalIgnoreCase) >= 0;
                    if (sensitiveKey || ((tool == "set" || tool == "key" || tool == "clipboard") && SecretPattern.IsMatch(sv)))
                    {
                        copy[key] = "[REDACTED]";
                        redacted = true;
                        continue;
                    }
                }
                copy[key] = val;
            }
            return copy;
        }

        public static void RecordExecution(
            string tool,
            Dictionary<string, object> args,
            string resultText,
            bool isError,
            int elapsedMs)
        {
            if (NonRecordableTools.Contains(tool)) return;
            lock (SyncRoot)
            {
                if (!_isRecording || _activeSession == null) return;

                bool redacted;
                Dictionary<string, object> safeArgs = RedactArgs(tool, args, out redacted);
                string preview = resultText ?? string.Empty;
                if (redacted || SecretPattern.IsMatch(preview))
                {
                    preview = "[REDACTED_OUTPUT]";
                    redacted = true;
                }
                else if (preview.Length > 240)
                {
                    preview = preview.Substring(0, 240) + "...";
                }

                RecordedStep st = new RecordedStep();
                st.Index = _activeSession.Steps.Count + 1;
                st.TimestampEpoch = NowEpoch();
                st.Tool = tool;
                st.Args = safeArgs;
                st.IsError = isError;
                st.ElapsedMs = elapsedMs;
                st.ResultPreview = preview;
                st.Redacted = redacted;

                if (_activeSession.CaptureScreenshots && (tool == "press" || tool == "set" || tool == "key" || tool == "drag"))
                {
                    int pid = McpStdioServer.GetInt(args, "pid", 0);
                    long winArg = McpStdioServer.GetLong(args, "window", 0);
                    if (pid > 0 || winArg >= 65536L)
                    {
                        int rIdx;
                        string rErr;
                        IntPtr hw = UiaTreeBuilder.ResolveWindowHandle(pid, winArg, out rIdx, out rErr);
                        if (hw != IntPtr.Zero)
                        {
                            string shotDir = Path.Combine(GetBaseDir(), _activeSession.SessionId + "_shots");
                            string shotPath = Path.Combine(shotDir, string.Format("step_{0:D3}.png", st.Index));
                            CaptureResult cap = WindowCapturer.CaptureWindow(hw, pid, shotPath);
                            if (cap.Ok) st.ScreenshotPath = cap.SavedPath;
                        }
                    }
                }

                _activeSession.Steps.Add(st);
                _activeSession.UpdatedAtEpoch = st.TimestampEpoch;
                SaveSessionLocked(_activeSession);
            }
        }

        private static int PruneLocked(bool force)
        {
            if (!force && (DateTime.UtcNow - _lastPruneUtc).TotalMinutes < 5.0)
            {
                return 0;
            }
            _lastPruneUtc = DateTime.UtcNow;
            LoadConfigLocked();
            string dir = GetBaseDir();
            if (!Directory.Exists(dir)) return 0;

            string[] files = Directory.GetFiles(dir, "rec_*.json");
            double now = NowEpoch();
            int removed = 0;
            List<KeyValuePair<string, double>> kept = new List<KeyValuePair<string, double>>();

            for (int i = 0; i < files.Length; i++)
            {
                string f = files[i];
                string sid = Path.GetFileNameWithoutExtension(f);
                if (_activeSession != null && string.Equals(sid, _activeSession.SessionId, StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }
                SessionData s = LoadSession(sid);
                if (s == null || (s.ExpiresAtEpoch > 0 && s.ExpiresAtEpoch <= now))
                {
                    DeleteSessionFiles(sid);
                    removed++;
                }
                else
                {
                    kept.Add(new KeyValuePair<string, double>(sid, s.UpdatedAtEpoch));
                }
            }

            kept.Sort(delegate(KeyValuePair<string, double> a, KeyValuePair<string, double> b)
            {
                return a.Value.CompareTo(b.Value);
            });

            while (kept.Count > _maxSessions)
            {
                DeleteSessionFiles(kept[0].Key);
                kept.RemoveAt(0);
                removed++;
            }

            long maxBytes = (long)_maxTotalMb * 1024L * 1024L;
            while (kept.Count > 0 && ComputeDirectoryBytes(dir) > maxBytes)
            {
                DeleteSessionFiles(kept[0].Key);
                kept.RemoveAt(0);
                removed++;
            }

            return removed;
        }

        private static void DeleteSessionFiles(string sid)
        {
            string dir = GetBaseDir();
            try
            {
                string jf = Path.Combine(dir, sid + ".json");
                if (File.Exists(jf)) File.Delete(jf);
                string sd = Path.Combine(dir, sid + "_shots");
                if (Directory.Exists(sd)) Directory.Delete(sd, true);
            }
            catch { }
        }

        private static long ComputeDirectoryBytes(string dir)
        {
            long total = 0;
            try
            {
                string[] files = Directory.GetFiles(dir, "*", SearchOption.AllDirectories);
                for (int i = 0; i < files.Length; i++)
                {
                    total += new FileInfo(files[i]).Length;
                }
            }
            catch { }
            return total;
        }

        public static string ExecuteRecord(Dictionary<string, object> args)
        {
            string action = McpStdioServer.GetString(args, "action", "status").Trim().ToLowerInvariant();
            if (string.IsNullOrEmpty(action)) action = "status";

            lock (SyncRoot)
            {
                LoadConfigLocked();
                PruneLocked(false);

                switch (action)
                {
                    case "start":
                    {
                        double ttlHours = _defaultTtlHours;
                        double? ttlHArg = McpStdioServer.GetNullableDouble(args, "ttl_hours");
                        double? ttlDArg = McpStdioServer.GetNullableDouble(args, "ttl_days");
                        if (ttlHArg.HasValue && ttlHArg.Value > 0) ttlHours = ttlHArg.Value;
                        else if (ttlDArg.HasValue && ttlDArg.Value > 0) ttlHours = ttlDArg.Value * 24.0;

                        double now = NowEpoch();
                        string sid = string.Format("rec_{0}_{1}", (long)now, Guid.NewGuid().ToString("N").Substring(0, 6));
                        SessionData s = new SessionData();
                        s.SessionId = sid;
                        s.Name = McpStdioServer.GetString(args, "name", "session").Trim();
                        s.CreatedAtEpoch = now;
                        s.UpdatedAtEpoch = now;
                        s.ExpiresAtEpoch = now + (ttlHours * 3600.0);
                        s.CaptureScreenshots = McpStdioServer.GetBool(args, "capture_screenshots", false);

                        _activeSession = s;
                        _isRecording = true;
                        SaveSessionLocked(s);
                        return string.Format("ok: recording started session_id={0} name=\"{1}\" ttl_hours={2:F1} screenshots={3}",
                            s.SessionId, s.Name, ttlHours, s.CaptureScreenshots);
                    }
                    case "stop":
                    {
                        if (!_isRecording || _activeSession == null)
                        {
                            return "ok: recorder is not currently active";
                        }
                        SessionData done = _activeSession;
                        _isRecording = false;
                        _activeSession = null;
                        SaveSessionLocked(done);
                        return string.Format("ok: recording stopped session_id={0} steps={1}", done.SessionId, done.Steps.Count);
                    }
                    case "list":
                    {
                        EnsureDir();
                        string[] files = Directory.GetFiles(GetBaseDir(), "rec_*.json");
                        Array.Sort(files);
                        Array.Reverse(files);
                        if (files.Length == 0) return "recordings: (none)";
                        StringBuilder sb = new StringBuilder();
                        sb.AppendFormat("recordings ({0}):\n", files.Length);
                        for (int i = 0; i < files.Length; i++)
                        {
                            string sid = Path.GetFileNameWithoutExtension(files[i]);
                            SessionData s = LoadSession(sid);
                            if (s == null) continue;
                            bool active = _isRecording && _activeSession != null && _activeSession.SessionId == s.SessionId;
                            sb.AppendFormat("  - {0} name=\"{1}\" steps={2}{3}\n",
                                s.SessionId, s.Name, s.Steps.Count, active ? " [RECORDING]" : "");
                        }
                        return sb.ToString().TrimEnd();
                    }
                    case "inspect":
                    {
                        string sid = McpStdioServer.GetString(args, "session_id", string.Empty).Trim();
                        if (string.IsNullOrEmpty(sid) && _activeSession != null) sid = _activeSession.SessionId;
                        SessionData s = LoadSession(sid);
                        if (s == null) return "ERROR: recording session not found: " + sid;
                        int limit = Math.Max(1, Math.Min(200, McpStdioServer.GetInt(args, "limit", 40)));
                        StringBuilder sb = new StringBuilder();
                        sb.AppendFormat("session: {0} name=\"{1}\" steps={2}\n", s.SessionId, s.Name, s.Steps.Count);
                        JavaScriptSerializer ser = IpcPaths.CreateSerializer();
                        int show = Math.Min(limit, s.Steps.Count);
                        for (int i = 0; i < show; i++)
                        {
                            RecordedStep st = s.Steps[i];
                            sb.AppendFormat("  [{0}] {1}({2}) {3}ms{4}\n",
                                st.Index, st.Tool, ser.Serialize(st.Args), st.ElapsedMs, st.Redacted ? " [REDACTED]" : "");
                        }
                        return sb.ToString().TrimEnd();
                    }
                    case "export":
                    {
                        string sid = McpStdioServer.GetString(args, "session_id", string.Empty).Trim();
                        SessionData s = LoadSession(sid);
                        if (s == null) return "ERROR: recording session not found: " + sid;
                        List<Dictionary<string, object>> batchSteps = new List<Dictionary<string, object>>();
                        for (int i = 0; i < s.Steps.Count; i++)
                        {
                            RecordedStep st = s.Steps[i];
                            if (st.Redacted || !ReplayableTools.Contains(st.Tool)) continue;
                            Dictionary<string, object> bs = new Dictionary<string, object>();
                            bs["op"] = st.Tool;
                            if (st.Args != null)
                            {
                                foreach (KeyValuePair<string, object> kv in st.Args) bs[kv.Key] = kv.Value;
                            }
                            batchSteps.Add(bs);
                        }
                        Dictionary<string, object> exp = new Dictionary<string, object>();
                        exp["session_id"] = s.SessionId;
                        exp["name"] = s.Name;
                        exp["steps"] = batchSteps;
                        return IpcPaths.CreateSerializer().Serialize(exp);
                    }
                    case "config":
                    {
                        double? ttlH = McpStdioServer.GetNullableDouble(args, "ttl_hours");
                        double? ttlD = McpStdioServer.GetNullableDouble(args, "ttl_days");
                        if (ttlH.HasValue && ttlH.Value >= 0.5) _defaultTtlHours = ttlH.Value;
                        else if (ttlD.HasValue && ttlD.Value > 0) _defaultTtlHours = ttlD.Value * 24.0;
                        int maxS = McpStdioServer.GetInt(args, "max_sessions", 0);
                        if (maxS >= 1) _maxSessions = maxS;
                        int maxMb = McpStdioServer.GetInt(args, "max_total_mb", 0);
                        if (maxMb >= 10) _maxTotalMb = maxMb;
                        SaveConfigLocked();
                        return string.Format("ok: recorder config updated (ttl_hours={0:F1}, max_sessions={1}, max_total_mb={2})",
                            _defaultTtlHours, _maxSessions, _maxTotalMb);
                    }
                    case "prune":
                    {
                        int n = PruneLocked(true);
                        return string.Format("ok: pruned {0} expired/over-budget recording session(s)", n);
                    }
                    case "delete":
                    {
                        string sid = McpStdioServer.GetString(args, "session_id", string.Empty).Trim();
                        if (string.IsNullOrEmpty(sid)) return "ERROR: session_id (or 'all') is required for delete";
                        if (string.Equals(sid, "all", StringComparison.OrdinalIgnoreCase))
                        {
                            _isRecording = false;
                            _activeSession = null;
                            if (Directory.Exists(GetBaseDir()))
                            {
                                string[] files = Directory.GetFiles(GetBaseDir(), "rec_*.json");
                                for (int i = 0; i < files.Length; i++)
                                {
                                    DeleteSessionFiles(Path.GetFileNameWithoutExtension(files[i]));
                                }
                            }
                            return "ok: deleted all recording sessions";
                        }
                        if (_activeSession != null && string.Equals(_activeSession.SessionId, sid, StringComparison.OrdinalIgnoreCase))
                        {
                            _isRecording = false;
                            _activeSession = null;
                        }
                        DeleteSessionFiles(SanitizeSessionId(sid));
                        return "ok: deleted recording session " + sid;
                    }
                    case "status":
                    default:
                    {
                        EnsureDir();
                        int count = Directory.GetFiles(GetBaseDir(), "rec_*.json").Length;
                        double mb = ComputeDirectoryBytes(GetBaseDir()) / (1024.0 * 1024.0);
                        return string.Format(
                            CultureInfo.InvariantCulture,
                            "recording: {0}\nactive_session: {1}\nstored_sessions: {2}\ndisk_mb: {3:F2}\nretention: ttl_hours={4:F1}, max_sessions={5}, max_total_mb={6}\ndir: {7}",
                            _isRecording ? "ACTIVE" : "off",
                            (_isRecording && _activeSession != null) ? (_activeSession.SessionId + " (" + _activeSession.Steps.Count + " steps)") : "(none)",
                            count, mb, _defaultTtlHours, _maxSessions, _maxTotalMb, GetBaseDir());
                    }
                }
            }
        }

        public static string ExecuteReplay(
            Dictionary<string, object> args,
            Func<string, Dictionary<string, object>, Dictionary<string, object>> dispatchCore)
        {
            string sid = McpStdioServer.GetString(args, "session_id", string.Empty).Trim();
            if (string.IsNullOrEmpty(sid)) return "ERROR: session_id is required for replay";
            SessionData s = LoadSession(sid);
            if (s == null) return "ERROR: recording session not found: " + sid;

            bool dryRun = McpStdioServer.GetBool(args, "dry_run", false);
            bool stopOnError = McpStdioServer.GetBool(args, "stop_on_error", true);
            double? spdArg = McpStdioServer.GetNullableDouble(args, "speed");
            double speed = spdArg.HasValue ? Math.Max(0.25, Math.Min(20.0, spdArg.Value)) : 2.0;
            int targetPid = McpStdioServer.GetInt(args, "target_pid", 0);

            List<string> lines = new List<string>();
            lines.Add(string.Format(CultureInfo.InvariantCulture,
                "replay {0}: session={1} steps={2} speed={3:F2}x target_pid={4}",
                dryRun ? "(dry_run)" : "", s.SessionId, s.Steps.Count, speed, targetPid > 0 ? targetPid.ToString() : "original"));

            int okCount = 0;
            int failCount = 0;
            int skipCount = 0;
            double prevTs = 0;

            for (int i = 0; i < s.Steps.Count; i++)
            {
                RecordedStep st = s.Steps[i];
                if (st.Redacted || !ReplayableTools.Contains(st.Tool))
                {
                    skipCount++;
                    lines.Add(string.Format("  [{0}] SKIP {1} ({2})", st.Index, st.Tool, st.Redacted ? "redacted secret" : "non-replayable"));
                    continue;
                }

                Dictionary<string, object> callArgs = new Dictionary<string, object>();
                if (st.Args != null)
                {
                    foreach (KeyValuePair<string, object> kv in st.Args) callArgs[kv.Key] = kv.Value;
                }
                if (targetPid > 0 && callArgs.ContainsKey("pid"))
                {
                    callArgs["pid"] = targetPid;
                }

                if (dryRun)
                {
                    okCount++;
                    lines.Add(string.Format("  [{0}] WOULD_RUN {1}({2})", st.Index, st.Tool, IpcPaths.CreateSerializer().Serialize(callArgs)));
                    continue;
                }

                string abortErr;
                if (!SafetyGuard.CheckAbortOrError("replay", out abortErr))
                {
                    lines.Add("  ABORTED: " + abortErr);
                    failCount++;
                    break;
                }

                if (prevTs > 0 && st.TimestampEpoch > prevTs)
                {
                    int waitMs = (int)Math.Min(1500.0, Math.Max(30.0, ((st.TimestampEpoch - prevTs) * 1000.0) / speed));
                    Thread.Sleep(waitMs);
                }
                prevTs = st.TimestampEpoch;

                Dictionary<string, object> res = dispatchCore(st.Tool, callArgs);
                bool isErr = McpStdioServer.GetBool(res, "isError", false);
                string txt = ExtractResultText(res);
                if (isErr)
                {
                    failCount++;
                    lines.Add(string.Format("  [{0}] FAIL {1}: {2}", st.Index, st.Tool, UiaTreeBuilder.Clamp(UiaTreeBuilder.OneLine(txt), 120)));
                    if (stopOnError) break;
                }
                else
                {
                    okCount++;
                    lines.Add(string.Format("  [{0}] OK {1}: {2}", st.Index, st.Tool, UiaTreeBuilder.Clamp(UiaTreeBuilder.OneLine(txt), 100)));
                }
            }

            lines.Add(string.Format("replay summary: ok={0} skipped={1} failed={2}", okCount, skipCount, failCount));
            return string.Join("\n", lines.ToArray());
        }

        private static string ExtractResultText(Dictionary<string, object> res)
        {
            if (res == null) return string.Empty;
            object cObj;
            if (res.TryGetValue("content", out cObj) && cObj is IEnumerable)
            {
                foreach (object item in (IEnumerable)cObj)
                {
                    Dictionary<string, object> d = item as Dictionary<string, object>;
                    if (d != null) return McpStdioServer.GetString(d, "text", string.Empty);
                }
            }
            return string.Empty;
        }
    }
}
