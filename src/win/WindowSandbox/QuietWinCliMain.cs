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

            TargetResolution res = WindowInspector.ResolveTarget(args[1], true, true);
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
            Utf8Stdio.WriteErrLine("Commands: screens, frontmost, list, windows, moveinto, watchdisp, launch, pid-by-port, show, hide");
        }
    }
}
