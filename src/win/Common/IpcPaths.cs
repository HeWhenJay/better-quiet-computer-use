using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Web.Script.Serialization;

namespace QuietComputerUse.Common
{
    public static class IpcPaths
    {
        private const string PipePrefix = @"\\.\pipe\";

        public static string GetNormalizedUserName()
        {
            string raw = Environment.UserName;
            return SanitizeToken(raw, "default");
        }

        public static string SanitizeToken(string raw, string fallback)
        {
            if (string.IsNullOrWhiteSpace(raw))
            {
                return fallback;
            }

            string lower = raw.Trim().ToLowerInvariant();
            StringBuilder sb = new StringBuilder(lower.Length);
            for (int i = 0; i < lower.Length; i++)
            {
                char ch = lower[i];
                bool safe = (ch >= 'a' && ch <= 'z')
                    || (ch >= '0' && ch <= '9')
                    || ch == '-'
                    || ch == '_';
                sb.Append(safe ? ch : '_');
            }

            string result = sb.ToString().Trim('_');
            return result.Length > 0 ? result : fallback;
        }

        public static string GetCursorPipeName()
        {
            string overridePipe = Environment.GetEnvironmentVariable("QUIET_CURSOR_PIPE");
            if (string.IsNullOrWhiteSpace(overridePipe))
            {
                overridePipe = Environment.GetEnvironmentVariable("QUIET_CURSOR_SOCKET");
            }

            if (!string.IsNullOrWhiteSpace(overridePipe))
            {
                string trimmed = overridePipe.Trim();
                if (trimmed.StartsWith(PipePrefix, StringComparison.OrdinalIgnoreCase))
                {
                    return trimmed.Substring(PipePrefix.Length);
                }
                if (!trimmed.Contains("/") && !trimmed.Contains("\\"))
                {
                    return trimmed;
                }
            }

            return "quiet-cursor-" + GetNormalizedUserName();
        }

        public static string GetCursorPipeFullPath()
        {
            return PipePrefix + GetCursorPipeName();
        }

        public static string GetCursorSingletonMutexName()
        {
            return @"Local\quiet-cursor-singleton-" + GetNormalizedUserName();
        }

        public static string GetCursorLaunchMutexName()
        {
            return @"Local\quiet-cursor-launch-" + GetNormalizedUserName();
        }

        public static string GetAbortFilePath()
        {
            string overridePath = Environment.GetEnvironmentVariable("QUIET_ABORT_FILE");
            if (!string.IsNullOrWhiteSpace(overridePath))
            {
                return overridePath.Trim();
            }

            return Path.Combine(
                Path.GetTempPath(),
                "quiet-computer-use-abort-" + GetNormalizedUserName() + ".json");
        }

        public static string GetSafetyConfigFilePath()
        {
            return Path.Combine(
                Path.GetTempPath(),
                "quiet-computer-use-guard-" + GetNormalizedUserName() + ".json");
        }

        public static string GetPauseFilePath(string targetKey)
        {
            string safeKey = SanitizeToken(targetKey, "unknown");
            return Path.Combine(
                Path.GetTempPath(),
                string.Format("quiet-win-pause-{0}-{1}.json", GetNormalizedUserName(), safeKey));
        }

        public static string GetActionShieldFilePath()
        {
            return Path.Combine(
                Path.GetTempPath(),
                "quiet-computer-use-action-shield-" + GetNormalizedUserName() + ".json");
        }

        public static void WriteActionShieldLease(int targetPid, int durationMs, string reason)
        {
            try
            {
                DateTime unixEpoch = new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc);
                long nowMs = (long)(DateTime.UtcNow - unixEpoch).TotalMilliseconds;
                int dur = Math.Max(200, Math.Min(15000, durationMs));
                Dictionary<string, object> payload = new Dictionary<string, object>();
                payload["version"] = 1;
                payload["pid"] = targetPid > 0 ? targetPid : 0;
                payload["bundleId"] = string.Empty;
                payload["startedAtMs"] = nowMs;
                payload["untilMs"] = nowMs + dur;
                payload["reason"] = string.IsNullOrWhiteSpace(reason) ? "quiet_win_action" : reason;
                WriteJsonAtomic(GetActionShieldFilePath(), payload);
            }
            catch
            {
            }
        }

        public static bool IsActionShieldActive(int targetPid)
        {
            string shieldPath = GetActionShieldFilePath();
            Dictionary<string, object> dict = ReadJsonDictionary(shieldPath);
            if (dict == null)
            {
                return false;
            }

            object untilObj;
            if (!dict.TryGetValue("untilMs", out untilObj) || untilObj == null)
            {
                return false;
            }

            long untilMs;
            if (!long.TryParse(Convert.ToString(untilObj), out untilMs))
            {
                double untilDouble;
                if (!double.TryParse(Convert.ToString(untilObj), out untilDouble))
                {
                    return false;
                }
                untilMs = (long)untilDouble;
            }

            DateTime unixEpoch = new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc);
            long nowMs = (long)(DateTime.UtcNow - unixEpoch).TotalMilliseconds;
            if (nowMs > untilMs)
            {
                return false;
            }

            object pidObj;
            if (targetPid > 0 && dict.TryGetValue("pid", out pidObj) && pidObj != null)
            {
                int shieldPid;
                if (int.TryParse(Convert.ToString(pidObj), out shieldPid) && shieldPid > 0 && shieldPid != targetPid)
                {
                    return false;
                }
            }

            return true;
        }

        public static string GetConfinedAppsStatePath()
        {
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            return Path.Combine(home, ".pi", "agent", "quiet-confined-apps.json");
        }

        public static Dictionary<string, object> ReadJsonDictionary(string path)
        {
            if (string.IsNullOrWhiteSpace(path) || !File.Exists(path))
            {
                return null;
            }

            try
            {
                using (FileStream fs = new FileStream(
                    path,
                    FileMode.Open,
                    FileAccess.Read,
                    FileShare.ReadWrite | FileShare.Delete))
                using (StreamReader reader = new StreamReader(fs, Encoding.UTF8))
                {
                    string json = reader.ReadToEnd();
                    if (string.IsNullOrWhiteSpace(json))
                    {
                        return null;
                    }

                    JavaScriptSerializer serializer = CreateSerializer();
                    return serializer.Deserialize<Dictionary<string, object>>(json);
                }
            }
            catch (IOException)
            {
                return null;
            }
            catch (UnauthorizedAccessException)
            {
                return null;
            }
            catch (ArgumentException)
            {
                return null;
            }
            catch (InvalidOperationException)
            {
                return null;
            }
        }

        public static bool WriteJsonAtomic(string path, object payload)
        {
            if (string.IsNullOrWhiteSpace(path))
            {
                return false;
            }

            string dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
            {
                Directory.CreateDirectory(dir);
            }

            JavaScriptSerializer serializer = CreateSerializer();
            string json = serializer.Serialize(payload);
            byte[] bytes = new UTF8Encoding(false).GetBytes(json);

            string tempPath = string.Format(
                "{0}.tmp.{1}.{2}",
                path,
                Process.GetCurrentProcess().Id,
                Guid.NewGuid().ToString("N").Substring(0, 6));

            try
            {
                using (FileStream fs = new FileStream(
                    tempPath,
                    FileMode.Create,
                    FileAccess.Write,
                    FileShare.ReadWrite | FileShare.Delete))
                {
                    fs.Write(bytes, 0, bytes.Length);
                    fs.Flush(true);
                }

                if (File.Exists(path))
                {
                    try
                    {
                        File.Replace(tempPath, path, null, true);
                        return true;
                    }
                    catch (IOException)
                    {
                    }
                }

                using (FileStream dst = new FileStream(
                    path,
                    FileMode.Create,
                    FileAccess.Write,
                    FileShare.ReadWrite | FileShare.Delete))
                {
                    dst.Write(bytes, 0, bytes.Length);
                    dst.Flush(true);
                }
                DeleteFileSafe(tempPath);
                return true;
            }
            catch (IOException)
            {
                DeleteFileSafe(tempPath);
                return false;
            }
            catch (UnauthorizedAccessException)
            {
                DeleteFileSafe(tempPath);
                return false;
            }
        }

        public static void DeleteFileSafe(string path)
        {
            if (string.IsNullOrWhiteSpace(path))
            {
                return;
            }

            try
            {
                if (File.Exists(path))
                {
                    File.Delete(path);
                }
            }
            catch (IOException)
            {
            }
            catch (UnauthorizedAccessException)
            {
            }
        }

        public static bool IsAbortActive(out string reason, out string source)
        {
            reason = string.Empty;
            source = string.Empty;

            string abortPath = GetAbortFilePath();
            if (!File.Exists(abortPath))
            {
                return false;
            }

            Dictionary<string, object> dict = ReadJsonDictionary(abortPath);
            if (dict != null)
            {
                object rObj;
                if (dict.TryGetValue("reason", out rObj) && rObj != null)
                {
                    reason = Convert.ToString(rObj);
                }
                object sObj;
                if (dict.TryGetValue("source", out sObj) && sObj != null)
                {
                    source = Convert.ToString(sObj);
                }
            }

            if (string.IsNullOrWhiteSpace(reason))
            {
                reason = "Emergency stop active";
            }
            return true;
        }

        public static void WriteAbortSentinel(string reason, string source)
        {
            Dictionary<string, object> payload = new Dictionary<string, object>();
            payload["aborted"] = true;
            payload["reason"] = string.IsNullOrWhiteSpace(reason) ? "手动触发急停" : reason;
            payload["source"] = string.IsNullOrWhiteSpace(source) ? "manual" : source;
            payload["pid"] = Process.GetCurrentProcess().Id;
            payload["timestamp"] = DateTime.UtcNow.ToString("o");
            WriteJsonAtomic(GetAbortFilePath(), payload);
        }

        public static void ClearAbortSentinel()
        {
            DeleteFileSafe(GetAbortFilePath());
        }

        public static void WritePauseMarker(string target, int primaryPid, long wid, string reason)
        {
            Dictionary<string, object> payload = new Dictionary<string, object>();
            payload["paused"] = true;
            payload["target"] = target ?? string.Empty;
            payload["pid"] = primaryPid;
            payload["wid"] = wid;
            payload["reason"] = reason ?? "recalled";
            payload["timestamp"] = DateTime.UtcNow.ToString("o");

            if (!string.IsNullOrWhiteSpace(target))
            {
                WriteJsonAtomic(GetPauseFilePath(target), payload);
            }
            if (primaryPid > 0)
            {
                WriteJsonAtomic(GetPauseFilePath(primaryPid.ToString()), payload);
            }
            if (wid > 0)
            {
                WriteJsonAtomic(GetPauseFilePath("wid_" + wid.ToString()), payload);
            }
        }

        public static bool IsTargetPaused(string target, int primaryPid)
        {
            if (!string.IsNullOrWhiteSpace(target) && File.Exists(GetPauseFilePath(target)))
            {
                return true;
            }
            if (primaryPid > 0 && File.Exists(GetPauseFilePath(primaryPid.ToString())))
            {
                return true;
            }
            return false;
        }

        public static void ClearPauseMarkers(string target, int primaryPid, long wid)
        {
            if (!string.IsNullOrWhiteSpace(target))
            {
                DeleteFileSafe(GetPauseFilePath(target));
            }
            if (primaryPid > 0)
            {
                DeleteFileSafe(GetPauseFilePath(primaryPid.ToString()));
            }
            if (wid > 0)
            {
                DeleteFileSafe(GetPauseFilePath("wid_" + wid.ToString()));
            }
        }

        public static string GetHiddenPopupsFilePath()
        {
            return Path.Combine(
                Path.GetTempPath(),
                "quiet-win-hidden-popups-" + GetNormalizedUserName() + ".json");
        }

        public static HashSet<long> ReadHiddenPopups()
        {
            HashSet<long> result = new HashSet<long>();
            Dictionary<string, object> dict = ReadJsonDictionary(GetHiddenPopupsFilePath());
            if (dict == null)
            {
                return result;
            }

            object rawList;
            if (!dict.TryGetValue("hwnds", out rawList) || rawList == null)
            {
                return result;
            }

            System.Collections.IEnumerable enumerable = rawList as System.Collections.IEnumerable;
            if (enumerable == null)
            {
                return result;
            }

            foreach (object item in enumerable)
            {
                if (item == null) continue;
                long val;
                if (long.TryParse(Convert.ToString(item), out val) && val != 0)
                {
                    result.Add(val);
                }
            }
            return result;
        }

        public static void RecordHiddenPopup(long hwnd)
        {
            if (hwnd == 0)
            {
                return;
            }
            HashSet<long> set = ReadHiddenPopups();
            if (set.Add(hwnd))
            {
                WriteHiddenPopupsSet(set);
            }
        }

        public static void RemoveHiddenPopups(IEnumerable<long> hwnds)
        {
            if (hwnds == null)
            {
                return;
            }
            HashSet<long> set = ReadHiddenPopups();
            if (set.Count == 0)
            {
                return;
            }

            bool changed = false;
            foreach (long h in hwnds)
            {
                if (set.Remove(h))
                {
                    changed = true;
                }
            }

            if (!changed)
            {
                return;
            }

            if (set.Count == 0)
            {
                DeleteFileSafe(GetHiddenPopupsFilePath());
            }
            else
            {
                WriteHiddenPopupsSet(set);
            }
        }

        private static void WriteHiddenPopupsSet(HashSet<long> set)
        {
            List<long> list = new List<long>(set);
            Dictionary<string, object> payload = new Dictionary<string, object>();
            payload["hwnds"] = list;
            payload["timestamp"] = DateTime.UtcNow.ToString("o");
            WriteJsonAtomic(GetHiddenPopupsFilePath(), payload);
        }

        public static JavaScriptSerializer CreateSerializer()
        {
            JavaScriptSerializer serializer = new JavaScriptSerializer();
            serializer.MaxJsonLength = 16 * 1024 * 1024;
            return serializer;
        }
    }
}
