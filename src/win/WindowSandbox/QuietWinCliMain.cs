using System;
using System.Collections.Generic;
using System.Globalization;
using System.Web.Script.Serialization;
using QuietComputerUse.Common;

namespace QuietComputerUse.WindowSandbox
{
    public static class QuietWinCliMain
    {
        private const string AccessDeniedMsg = "ERROR: target window belongs to an elevated (Administrator) process (UIPI access denied)";

        public static int Main(string[] args)
        {
            if (args == null || args.Length == 0)
            {
                PrintUsage();
                return 2;
            }

            string cmd = args[0].Trim().ToLowerInvariant();
            if (cmd == "-h" || cmd == "--help" || cmd == "help")
            {
                PrintUsage();
                return 0;
            }

            if (cmd == "screens")
            {
                return HandleScreens();
            }
            if (cmd == "frontmost")
            {
                return HandleFrontmost();
            }
            if (cmd == "list")
            {
                return HandleList();
            }
            if (cmd == "windows")
            {
                return HandleWindows(args);
            }
            if (cmd == "moveinto")
            {
                return HandleMoveInto(args);
            }
            if (cmd == "movewid")
            {
                return HandleMoveWid(args);
            }
            if (cmd == "guard-host")
            {
                return HandleGuardHost(args);
            }
            if (cmd == "watchdisp")
            {
                return HandleWatchDisp(args);
            }
            if (cmd == "launch")
            {
                return HandleLaunch(args);
            }
            if (cmd == "pid-by-port")
            {
                return HandlePidByPort(args);
            }
            if (cmd == "show")
            {
                return HandleShow(args);
            }
            if (cmd == "hide")
            {
                return HandleHide(args);
            }
            if (cmd == "recall")
            {
                return HandleRecall(args);
            }
            if (cmd == "park")
            {
                return HandlePark(args);
            }

            Utf8Stdio.WriteErrLine(string.Format("Unknown command: {0}", args[0]));
            PrintUsage();
            return 2;
        }

        private static int HandleScreens()
        {
            List<ScreenInfo> screens = DisplayTopology.GetScreens();
            List<Dictionary<string, object>> items = new List<Dictionary<string, object>>(screens.Count);
            for (int i = 0; i < screens.Count; i++)
            {
                items.Add(screens[i].ToJsonObject());
            }
            WriteJson(items);
            return 0;
        }

        private static int HandleFrontmost()
        {
            FrontmostInfo info = WindowInspector.GetFrontmost();
            WriteJson(info.ToJsonObject());
            return 0;
        }

        private static int HandleList()
        {
            List<ProcessEntry> entries = WindowInspector.ListProcessesWithWindows();
            for (int i = 0; i < entries.Count; i++)
            {
                Utf8Stdio.WriteOutLine(string.Format(
                    CultureInfo.InvariantCulture,
                    "{0}\t{1}",
                    entries[i].Pid,
                    entries[i].Name));
            }
            return 0;
        }

        private static int HandleWindows(string[] args)
        {
            if (args.Length < 2)
            {
                Utf8Stdio.WriteErrLine("usage: quietwin windows <target>");
                return 2;
            }

            string resolvedTarget = WindowConfiner.NormalizeTargetForResolve(args[1]);
            TargetResolution res = WindowInspector.ResolveTarget(resolvedTarget, true, true);
            for (int i = 0; i < res.Windows.Count; i++)
            {
                Utf8Stdio.WriteOutLine(WindowInspector.FormatWindowLine(res.Windows[i]));
            }
            return 0;
        }

        private static int HandleMoveInto(string[] args)
        {
            SandboxBounds bounds;
            if (!TryParseBounds(args, out bounds))
            {
                Utf8Stdio.WriteErrLine("usage: quietwin moveinto <target> <x> <y> <w> <h>");
                return 2;
            }

            ConfineResult result = WindowConfiner.ConfineTarget(args[1], bounds);
            if (!result.HasTargetMatch)
            {
                Utf8Stdio.WriteErrLine("ERROR: no matching process or window for target: " + args[1]);
                return 1;
            }
            if (result.LastError == Win32Native.ERROR_ACCESS_DENIED)
            {
                Utf8Stdio.WriteErrLine(AccessDeniedMsg);
                return 1;
            }

            Utf8Stdio.WriteOutLine(string.Format(
                CultureInfo.InvariantCulture,
                "pid {0}: confined {1} window(s) into {2},{3} {4}x{5}",
                result.PrimaryPid,
                result.MovedCount,
                bounds.X,
                bounds.Y,
                bounds.Width,
                bounds.Height));
            return 0;
        }

        private static int HandleMoveWid(string[] args)
        {
            long wid;
            int x;
            int y;
            int w;
            int h;
            if (args.Length < 7
                || !long.TryParse(args[2], NumberStyles.Integer, CultureInfo.InvariantCulture, out wid)
                || wid <= 0
                || !TryParseInt(args[3], out x)
                || !TryParseInt(args[4], out y)
                || !TryParseInt(args[5], out w)
                || !TryParseInt(args[6], out h))
            {
                Utf8Stdio.WriteErrLine("usage: quietwin movewid <pid|name> <wid> <x> <y> <w> <h>");
                return 2;
            }

            IntPtr hWnd = new IntPtr(wid);
            if (!Win32Native.IsWindow(hWnd))
            {
                Utf8Stdio.WriteErrLine("ERROR: invalid window handle wid=" + wid.ToString(CultureInfo.InvariantCulture));
                return 1;
            }

            int expectedPid;
            if (TryParseInt(args[1], out expectedPid) && expectedPid > 0)
            {
                int ownerPid = WindowInspector.GetPidForHwnd(hWnd);
                if (ownerPid > 0 && ownerPid != expectedPid)
                {
                    Utf8Stdio.WriteErrLine("ERROR: wid does not belong to pid " + expectedPid.ToString(CultureInfo.InvariantCulture));
                    return 1;
                }
            }

            SandboxBounds bounds = new SandboxBounds(x, y, w, h);
            int lastError;
            bool moved = WindowConfiner.MoveWindowInto(hWnd, bounds, out lastError);
            if (lastError == Win32Native.ERROR_ACCESS_DENIED)
            {
                Utf8Stdio.WriteErrLine(AccessDeniedMsg);
                return 1;
            }

            Utf8Stdio.WriteOutLine(string.Format(
                CultureInfo.InvariantCulture,
                "pid {0}: confined {1} window(s) (wid={2}) into {3},{4} {5}x{6}",
                WindowInspector.GetPidForHwnd(hWnd),
                moved ? 1 : 0,
                wid,
                x,
                y,
                w,
                h));
            return 0;
        }

        private static int HandleGuardHost(string[] args)
        {
            string bundleId = string.Empty;
            int pid = 0;
            bool pinnedPid = false;
            string vdispStr = string.Empty;
            string configPath = string.Empty;
            string pidFilePath = string.Empty;
            double idleSec = 900.0;

            int i = 1;
            while (i < args.Length)
            {
                string a = args[i];
                string next = (i + 1 < args.Length) ? args[i + 1] : null;
                if (a == "--bundle" && next != null) { bundleId = next; i += 2; }
                else if (a == "--pid" && next != null)
                {
                    int parsedPid;
                    if (TryParseInt(next, out parsedPid) && parsedPid > 0)
                    {
                        pid = parsedPid;
                        pinnedPid = true;
                    }
                    i += 2;
                }
                else if (a == "--vdisplay" && next != null) { vdispStr = next; i += 2; }
                else if (a == "--config" && next != null) { configPath = next; i += 2; }
                else if (a == "--pid-file" && next != null) { pidFilePath = next; i += 2; }
                else if (a == "--idle-sec" && next != null)
                {
                    double parsedIdle;
                    if (double.TryParse(next, NumberStyles.Float, CultureInfo.InvariantCulture, out parsedIdle) && parsedIdle > 0)
                    {
                        idleSec = parsedIdle;
                    }
                    i += 2;
                }
                else
                {
                    i += 1;
                }
            }

            if (string.IsNullOrWhiteSpace(bundleId) && pid <= 0)
            {
                Utf8Stdio.WriteErrLine("usage: quietwin guard-host --bundle <bundleId> [--pid <pid>] [--vdisplay x,y,w,h] [--config <path>] [--pid-file <path>] [--idle-sec 900]");
                return 2;
            }

            SandboxBounds vBounds = ParseBoundsCsv(vdispStr);
            return HostFocusGuard.Run(bundleId, pid, pinnedPid, vBounds, configPath, pidFilePath, idleSec);
        }

        private static SandboxBounds ParseBoundsCsv(string csv)
        {
            if (string.IsNullOrWhiteSpace(csv)) return null;
            string[] parts = csv.Split(',');
            if (parts.Length != 4) return null;
            int x;
            int y;
            int w;
            int h;
            if (!TryParseInt(parts[0].Trim(), out x)
                || !TryParseInt(parts[1].Trim(), out y)
                || !TryParseInt(parts[2].Trim(), out w)
                || !TryParseInt(parts[3].Trim(), out h)
                || w < 200
                || h < 150)
            {
                return null;
            }
            return new SandboxBounds(x, y, w, h);
        }

        private static int HandleWatchDisp(string[] args)
        {
            SandboxBounds bounds;
            if (!TryParseBounds(args, out bounds))
            {
                Utf8Stdio.WriteErrLine("usage: quietwin watchdisp <target> <x> <y> <w> <h> [intervalSec]");
                return 2;
            }

            double intervalSec = 0.5;
            if (args.Length >= 7)
            {
                double parsed;
                if (!double.TryParse(args[6], NumberStyles.Float, CultureInfo.InvariantCulture, out parsed) || parsed <= 0)
                {
                    Utf8Stdio.WriteErrLine("usage: quietwin watchdisp <target> <x> <y> <w> <h> [intervalSec]");
                    return 2;
                }
                intervalSec = parsed;
            }

            return WindowConfiner.WatchDisplay(args[1], bounds, intervalSec);
        }

        private static int HandleLaunch(string[] args)
        {
            SandboxBounds bounds;
            if (!TryParseBounds(args, out bounds))
            {
                Utf8Stdio.WriteErrLine("usage: quietwin launch <app> <x> <y> <w> <h> [-- <args...>]");
                return 2;
            }

            string[] launchArgs = ExtractLaunchArgs(args, 6);
            LaunchResult result = ProcessLauncher.Launch(args[1], bounds, launchArgs);
            if (!result.Ok)
            {
                Utf8Stdio.WriteErrLine(result.Error ?? "Launch failed");
                WriteJson(result.ToJsonObject());
                return 1;
            }

            WriteJson(result.ToJsonObject());
            return 0;
        }

        private static int HandlePidByPort(string[] args)
        {
            int port;
            if (args.Length < 2 || !TryParseInt(args[1], out port) || port <= 0 || port > 65535)
            {
                Utf8Stdio.WriteErrLine("usage: quietwin pid-by-port <port>");
                return 2;
            }

            int pid = WindowInspector.FindPidByLocalPort(port);
            if (pid <= 0)
            {
                return 1;
            }

            Utf8Stdio.WriteOutLine(pid.ToString(CultureInfo.InvariantCulture));
            return 0;
        }

        private static int HandleShow(string[] args)
        {
            if (args.Length < 2)
            {
                Utf8Stdio.WriteErrLine("usage: quietwin show <target>");
                return 2;
            }

            int primaryPid;
            int restoredCount;
            int lastError;
            WindowConfiner.RestoreToMain(args[1], out primaryPid, out restoredCount, out lastError);
            if (lastError == Win32Native.ERROR_ACCESS_DENIED)
            {
                Utf8Stdio.WriteErrLine(AccessDeniedMsg);
                return 1;
            }

            Utf8Stdio.WriteOutLine(string.Format(
                CultureInfo.InvariantCulture,
                "pid {0}: restored {1} window(s)",
                primaryPid,
                restoredCount));
            return 0;
        }

        private static int HandleHide(string[] args)
        {
            if (args.Length < 2)
            {
                Utf8Stdio.WriteErrLine("usage: quietwin hide <target>");
                return 2;
            }

            int primaryPid;
            int hiddenCount;
            WindowConfiner.HideTarget(args[1], out primaryPid, out hiddenCount);
            Utf8Stdio.WriteOutLine(string.Format(
                CultureInfo.InvariantCulture,
                "pid {0}: hidden={1}",
                primaryPid,
                hiddenCount));
            return 0;
        }

        private static int HandleRecall(string[] args)
        {
            if (args.Length < 2)
            {
                Utf8Stdio.WriteErrLine("usage: quietwin recall <pid|wid:N|name>");
                return 2;
            }

            string rawTarget = args[1];
            string normalizedTarget = WindowConfiner.NormalizeTargetForResolve(rawTarget);
            long explicitWid = WindowConfiner.ExtractExplicitWid(rawTarget);
            TargetResolution preRes = WindowInspector.ResolveTarget(normalizedTarget, true, true);
            bool hasTargetMatch = preRes.MatchedPids.Count > 0 || preRes.Windows.Count > 0;

            int primaryPid = preRes.PrimaryPid;
            int restoredCount = 0;
            int lastError = 0;

            if (hasTargetMatch)
            {
                long markerWid = explicitWid > 0
                    ? explicitWid
                    : (preRes.Windows.Count > 0 ? preRes.Windows[0].ToInt64() : 0);
                IpcPaths.WritePauseMarker(rawTarget, primaryPid, markerWid, "recall");

                int restoredPid;
                WindowConfiner.RestoreToMain(rawTarget, out restoredPid, out restoredCount, out lastError);
                if (primaryPid <= 0)
                {
                    primaryPid = restoredPid;
                }

                if (lastError == 0)
                {
                    Dictionary<string, object> pipePayload = new Dictionary<string, object>();
                    pipePayload["cmd"] = "pip";
                    pipePayload["action"] = "recalled";
                    pipePayload["pid"] = primaryPid;
                    CursorPipeClient.SendCommand(pipePayload, false);
                }
            }

            bool ok = hasTargetMatch && lastError == 0;
            Dictionary<string, object> jsonOut = new Dictionary<string, object>();
            jsonOut["ok"] = ok;
            jsonOut["pid"] = primaryPid;
            jsonOut["restored"] = restoredCount;
            jsonOut["lastError"] = lastError;
            WriteJson(jsonOut);

            if (lastError == Win32Native.ERROR_ACCESS_DENIED)
            {
                Utf8Stdio.WriteErrLine(AccessDeniedMsg);
                return 1;
            }
            if (!hasTargetMatch)
            {
                Utf8Stdio.WriteErrLine("ERROR: no matching process or window for target: " + rawTarget);
                return 1;
            }
            return 0;
        }

        private static int HandlePark(string[] args)
        {
            if (args.Length < 2 || (args.Length > 2 && args.Length < 6))
            {
                Utf8Stdio.WriteErrLine("usage: quietwin park <pid|wid:N|name> [x y w h]");
                return 2;
            }

            string rawTarget = args[1];
            string normalizedTarget = WindowConfiner.NormalizeTargetForResolve(rawTarget);
            long explicitWid = WindowConfiner.ExtractExplicitWid(rawTarget);
            TargetResolution preRes = WindowInspector.ResolveTarget(normalizedTarget, true);

            SandboxBounds bounds;
            if (args.Length >= 6)
            {
                if (!TryParseBounds(args, out bounds))
                {
                    Utf8Stdio.WriteErrLine("usage: quietwin park <pid|wid:N|name> [x y w h]");
                    return 2;
                }
            }
            else
            {
                bounds = ResolveParkBounds(rawTarget, preRes.PrimaryPid);
            }

            ConfineResult res = WindowConfiner.ConfineTarget(rawTarget, bounds);
            if (!res.HasTargetMatch)
            {
                WindowConfiner.ClearPauseMarkersForTarget(rawTarget, preRes);
                IpcPaths.ClearPauseMarkers(rawTarget, preRes.PrimaryPid, explicitWid);
            }
            else if (res.LastError == 0)
            {
                Dictionary<string, object> pipePayload = new Dictionary<string, object>();
                pipePayload["cmd"] = "pip";
                pipePayload["action"] = "register";
                pipePayload["pid"] = res.PrimaryPid;
                IntPtr primaryHwnd = ResolvePrimaryWindow(preRes, explicitWid);
                if (primaryHwnd != IntPtr.Zero)
                {
                    pipePayload["wid"] = primaryHwnd.ToInt64();
                }
                pipePayload["virtualDisplay"] = true;
                pipePayload["source"] = "park";
                CursorPipeClient.SendCommand(pipePayload, false);
            }

            bool ok = res.HasTargetMatch && res.LastError == 0;
            Dictionary<string, object> jsonOut = new Dictionary<string, object>();
            jsonOut["ok"] = ok;
            jsonOut["pid"] = res.PrimaryPid;
            jsonOut["moved"] = res.MovedCount;
            jsonOut["lastError"] = res.LastError;
            WriteJson(jsonOut);

            if (res.LastError == Win32Native.ERROR_ACCESS_DENIED)
            {
                Utf8Stdio.WriteErrLine(AccessDeniedMsg);
                return 1;
            }
            if (!res.HasTargetMatch)
            {
                Utf8Stdio.WriteErrLine("ERROR: no matching process or window for target: " + rawTarget);
                return 1;
            }
            return 0;
        }

        private static IntPtr ResolvePrimaryWindow(TargetResolution res, long explicitWid)
        {
            if (res != null)
            {
                for (int i = 0; i < res.Windows.Count; i++)
                {
                    IntPtr candidate = res.Windows[i];
                    if (candidate != IntPtr.Zero && Win32Native.IsWindow(candidate))
                    {
                        return candidate;
                    }
                }
            }
            if (explicitWid > 0)
            {
                IntPtr explicitPtr = new IntPtr(explicitWid);
                if (Win32Native.IsWindow(explicitPtr))
                {
                    return explicitPtr;
                }
            }
            return IntPtr.Zero;
        }

        private static SandboxBounds ResolveParkBounds(string rawTarget, int primaryPid)
        {
            SandboxBounds stateBounds;
            if (TryReadVirtualDisplayBoundsFromState(rawTarget, primaryPid, out stateBounds))
            {
                return stateBounds;
            }

            List<ScreenInfo> screens = DisplayTopology.GetScreens();
            int maxRight = 0;
            int maxBottom = 0;
            bool foundPhysical = false;

            if (screens != null)
            {
                for (int i = 0; i < screens.Count; i++)
                {
                    ScreenInfo s = screens[i];
                    if (s.IsVirtual)
                    {
                        continue;
                    }
                    UpdateMaxRightBottom(s, ref foundPhysical, ref maxRight, ref maxBottom);
                }

                if (!foundPhysical)
                {
                    for (int i = 0; i < screens.Count; i++)
                    {
                        UpdateMaxRightBottom(screens[i], ref foundPhysical, ref maxRight, ref maxBottom);
                    }
                }
            }

            int safeX = Math.Min(maxRight + 3200, 28000);
            int safeY = Math.Min(maxBottom + 3200, 28000);
            return new SandboxBounds(safeX, safeY, 1440, 900);
        }

        private static void UpdateMaxRightBottom(ScreenInfo screen, ref bool initialized, ref int maxRight, ref int maxBottom)
        {
            int right = screen.X + screen.W;
            int bottom = screen.Y + screen.H;
            if (!initialized)
            {
                maxRight = right;
                maxBottom = bottom;
                initialized = true;
                return;
            }
            if (right > maxRight) maxRight = right;
            if (bottom > maxBottom) maxBottom = bottom;
        }

        private static bool TryReadVirtualDisplayBoundsFromState(string rawTarget, int primaryPid, out SandboxBounds bounds)
        {
            bounds = null;
            Dictionary<string, object> state = IpcPaths.ReadJsonDictionary(IpcPaths.GetConfinedAppsStatePath());
            if (state == null)
            {
                return false;
            }

            if (TryExtractBoundsFromKey(state, "virtualDisplay", out bounds))
            {
                return true;
            }

            if (!string.IsNullOrWhiteSpace(rawTarget) && TryExtractBoundsFromEntryKey(state, rawTarget.Trim(), out bounds))
            {
                return true;
            }

            if (primaryPid > 0 && TryExtractBoundsFromEntryKey(state, primaryPid.ToString(CultureInfo.InvariantCulture), out bounds))
            {
                return true;
            }

            foreach (KeyValuePair<string, object> kv in state)
            {
                Dictionary<string, object> entry = kv.Value as Dictionary<string, object>;
                if (entry == null)
                {
                    continue;
                }
                if (TryExtractBoundsFromKey(entry, "virtualDisplay", out bounds)
                    || TryExtractBoundsFromKey(entry, "display", out bounds))
                {
                    return true;
                }
            }

            return false;
        }

        private static bool TryExtractBoundsFromEntryKey(Dictionary<string, object> state, string entryKey, out SandboxBounds bounds)
        {
            bounds = null;
            object entryObj;
            if (!state.TryGetValue(entryKey, out entryObj))
            {
                return false;
            }

            Dictionary<string, object> entry = entryObj as Dictionary<string, object>;
            if (entry == null)
            {
                return false;
            }

            return TryExtractBoundsFromKey(entry, "virtualDisplay", out bounds)
                || TryExtractBoundsFromKey(entry, "display", out bounds);
        }

        private static bool TryExtractBoundsFromKey(Dictionary<string, object> parent, string key, out SandboxBounds bounds)
        {
            bounds = null;
            object childObj;
            if (parent == null || !parent.TryGetValue(key, out childObj))
            {
                return false;
            }

            Dictionary<string, object> rectDict = childObj as Dictionary<string, object>;
            if (rectDict == null)
            {
                return false;
            }

            int x;
            int y;
            if (!TryGetDictInt(rectDict, "x", out x) && !TryGetDictInt(rectDict, "originX", out x))
            {
                return false;
            }
            if (!TryGetDictInt(rectDict, "y", out y) && !TryGetDictInt(rectDict, "originY", out y))
            {
                return false;
            }

            int w;
            if (!TryGetDictInt(rectDict, "w", out w) && !TryGetDictInt(rectDict, "width", out w))
            {
                w = 1440;
            }
            int h;
            if (!TryGetDictInt(rectDict, "h", out h) && !TryGetDictInt(rectDict, "height", out h))
            {
                h = 900;
            }

            if (w <= 0) w = 1440;
            if (h <= 0) h = 900;
            bounds = new SandboxBounds(x, y, w, h);
            return true;
        }

        private static bool TryGetDictInt(Dictionary<string, object> dict, string key, out int value)
        {
            value = 0;
            object raw;
            if (dict == null || !dict.TryGetValue(key, out raw) || raw == null)
            {
                return false;
            }
            try
            {
                value = Convert.ToInt32(raw, CultureInfo.InvariantCulture);
                return true;
            }
            catch (Exception)
            {
                return false;
            }
        }

        private static string[] ExtractLaunchArgs(string[] args, int startIndex)
        {
            if (startIndex >= args.Length)
            {
                return new string[0];
            }

            int idx = startIndex;
            if (args[idx] == "--")
            {
                idx++;
            }

            int count = args.Length - idx;
            if (count <= 0)
            {
                return new string[0];
            }

            string[] result = new string[count];
            Array.Copy(args, idx, result, 0, count);
            return result;
        }

        private static bool TryParseBounds(string[] args, out SandboxBounds bounds)
        {
            bounds = null;
            int x;
            int y;
            int w;
            int h;
            if (args.Length < 6
                || !TryParseInt(args[2], out x)
                || !TryParseInt(args[3], out y)
                || !TryParseInt(args[4], out w)
                || !TryParseInt(args[5], out h))
            {
                return false;
            }
            bounds = new SandboxBounds(x, y, w, h);
            return true;
        }

        private static bool TryParseInt(string text, out int value)
        {
            return int.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out value);
        }

        private static void WriteJson(object obj)
        {
            JavaScriptSerializer serializer = new JavaScriptSerializer();
            Utf8Stdio.WriteOutLine(serializer.Serialize(obj));
        }

        private static void PrintUsage()
        {
            Utf8Stdio.WriteErrLine("Usage: quietwin <command> [args...]");
            Utf8Stdio.WriteErrLine("Commands: screens, frontmost, list, windows, moveinto, movewid, guard-host, watchdisp, launch, pid-by-port, show, hide, recall, park");
        }
    }
}
