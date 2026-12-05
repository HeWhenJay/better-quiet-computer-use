using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32;
using QuietComputerUse.Common;

namespace QuietComputerUse.WindowSandbox
{
    public sealed class LaunchResult
    {
        public bool Ok { get; set; }
        public int LaunchedPid { get; set; }
        public List<long> Hwnds { get; set; }
        public List<int> OwnerPids { get; set; }
        public int WindowsMoved { get; set; }
        public string Error { get; set; }

        public LaunchResult()
        {
            Hwnds = new List<long>();
            OwnerPids = new List<int>();
        }

        public Dictionary<string, object> ToJsonObject()
        {
            Dictionary<string, object> obj = new Dictionary<string, object>();
            obj["ok"] = Ok;
            obj["launchedPid"] = LaunchedPid;
            obj["hwnds"] = Hwnds;
            obj["ownerPids"] = OwnerPids;
            obj["windowsMoved"] = WindowsMoved;
            if (!Ok && !string.IsNullOrEmpty(Error))
            {
                obj["error"] = Error;
            }
            return obj;
        }
    }

    public static class ProcessLauncher
    {
        private const int MaxWaitMs = 5000;
        private const int PollIntervalMs = 25;
        private const int PostFirstWindowObserveMs = 500;

        public static LaunchResult Launch(string app, SandboxBounds bounds, string[] args)
        {
            LaunchResult result = new LaunchResult();
            if (bounds == null)
            {
                result.Ok = false;
                result.Error = "Missing sandbox bounds";
                return result;
            }

            string resolvedPath = ResolveExecutablePath(app);
            if (string.IsNullOrEmpty(resolvedPath))
            {
                result.Ok = false;
                result.Error = string.Format("Executable not found: {0}", app);
                return result;
            }

            HashSet<long> beforeSnapshot = SnapshotTopLevelHwnds();
            StringBuilder commandLine = BuildCommandLine(resolvedPath, args);

            Win32Native.STARTUPINFOW startupInfo = new Win32Native.STARTUPINFOW();
            startupInfo.cb = Marshal.SizeOf(typeof(Win32Native.STARTUPINFOW));
            startupInfo.dwFlags = Win32Native.STARTF_USESHOWWINDOW
                | Win32Native.STARTF_USEPOSITION
                | Win32Native.STARTF_USESIZE;
            startupInfo.wShowWindow = (short)Win32Native.SW_SHOWNOACTIVATE;
            startupInfo.dwX = bounds.X + 24;
            startupInfo.dwY = bounds.Y + 24;
            startupInfo.dwXSize = Math.Min(1280, Math.Max(200, bounds.Width - 48));
            startupInfo.dwYSize = Math.Min(860, Math.Max(200, bounds.Height - 48));

            // Prevent newly spawned GUI apps (e.g. Edge/Chrome/Win11 UWP Notepad) from stealing foreground focus.
            bool fgLocked = Win32Native.LockSetForegroundWindow(Win32Native.LSFW_LOCK);
            try
            {
                Win32Native.PROCESS_INFORMATION procInfo;
                bool created = Win32Native.CreateProcessW(
                    resolvedPath,
                    commandLine,
                    IntPtr.Zero,
                    IntPtr.Zero,
                    false,
                    0,
                    IntPtr.Zero,
                    null,
                    ref startupInfo,
                    out procInfo);

                if (!created)
                {
                    int winErr = Marshal.GetLastWin32Error();
                    result.Ok = false;
                    result.Error = string.Format("CreateProcessW failed with Win32 error {0}", winErr);
                    return result;
                }

                result.LaunchedPid = (int)procInfo.dwProcessId;
                if (procInfo.hThread != IntPtr.Zero)
                {
                    Win32Native.CloseHandle(procInfo.hThread);
                }
                if (procInfo.hProcess != IntPtr.Zero)
                {
                    Win32Native.CloseHandle(procInfo.hProcess);
                }

                CollectAndConfineNewWindows(beforeSnapshot, bounds, result);
                result.Ok = true;
                return result;
            }
            finally
            {
                if (fgLocked)
                {
                    Win32Native.LockSetForegroundWindow(Win32Native.LSFW_UNLOCK);
                }
            }
        }

        private static void CollectAndConfineNewWindows(
            HashSet<long> beforeSnapshot,
            SandboxBounds bounds,
            LaunchResult result)
        {
            Stopwatch stopwatch = Stopwatch.StartNew();
            long firstWindowMs = -1;
            List<IntPtr> discovered = new List<IntPtr>();
            HashSet<long> discoveredIds = new HashSet<long>();
            HashSet<long> movedIds = new HashSet<long>();

            while (true)
            {
                List<WindowRecord> current = WindowInspector.GetTopLevelWindows(false);
                for (int i = 0; i < current.Count; i++)
                {
                    IntPtr hWnd = current[i].HWnd;
                    long id = hWnd.ToInt64();
                    if (beforeSnapshot.Contains(id))
                    {
                        continue;
                    }
                    if (!discoveredIds.Contains(id))
                    {
                        discoveredIds.Add(id);
                        discovered.Add(hWnd);
                        if (firstWindowMs < 0)
                        {
                            firstWindowMs = stopwatch.ElapsedMilliseconds;
                        }
                    }

                    int moveErr;
                    if (WindowConfiner.MoveWindowInto(hWnd, bounds, out moveErr))
                    {
                        movedIds.Add(id);
                    }
                    Win32Native.SetWindowPos(
                        hWnd,
                        Win32Native.HWND_BOTTOM,
                        0,
                        0,
                        0,
                        0,
                        Win32Native.SWP_NOMOVE
                            | Win32Native.SWP_NOSIZE
                            | Win32Native.SWP_NOACTIVATE
                            | Win32Native.SWP_NOOWNERZORDER
                            | Win32Native.SWP_ASYNCWINDOWPOS);
                }

                long elapsed = stopwatch.ElapsedMilliseconds;
                if (firstWindowMs >= 0 && (elapsed - firstWindowMs) >= PostFirstWindowObserveMs)
                {
                    break;
                }
                if (elapsed >= MaxWaitMs)
                {
                    break;
                }

                Thread.Sleep(PollIntervalMs);
            }

            HashSet<int> ownerPidSet = new HashSet<int>();
            for (int i = 0; i < discovered.Count; i++)
            {
                IntPtr hWnd = discovered[i];
                if (!Win32Native.IsWindow(hWnd))
                {
                    continue;
                }

                int moveErr;
                if (WindowConfiner.MoveWindowInto(hWnd, bounds, out moveErr))
                {
                    movedIds.Add(hWnd.ToInt64());
                }

                result.Hwnds.Add(hWnd.ToInt64());
                int ownerPid = WindowInspector.GetPidForHwnd(hWnd);
                if (ownerPid > 0 && !ownerPidSet.Contains(ownerPid))
                {
                    ownerPidSet.Add(ownerPid);
                    result.OwnerPids.Add(ownerPid);
                }
            }

            result.WindowsMoved = movedIds.Count;
        }

        private static HashSet<long> SnapshotTopLevelHwnds()
        {
            List<WindowRecord> windows = WindowInspector.GetTopLevelWindows(false);
            HashSet<long> set = new HashSet<long>();
            for (int i = 0; i < windows.Count; i++)
            {
                set.Add(windows[i].HWnd.ToInt64());
            }
            return set;
        }

        private static string ResolveExecutablePath(string app)
        {
            if (string.IsNullOrWhiteSpace(app))
            {
                return null;
            }

            string trimmed = app.Trim();
            if (File.Exists(trimmed))
            {
                return Path.GetFullPath(trimmed);
            }

            List<string> fileNames = BuildCandidateFileNames(trimmed);
            List<string> searchDirs = BuildSearchDirectories();

            for (int d = 0; d < searchDirs.Count; d++)
            {
                string dir = searchDirs[d];
                if (string.IsNullOrEmpty(dir))
                {
                    continue;
                }
                for (int f = 0; f < fileNames.Count; f++)
                {
                    string candidate = Path.Combine(dir, fileNames[f]);
                    if (File.Exists(candidate))
                    {
                        return candidate;
                    }
                }
            }

            for (int f = 0; f < fileNames.Count; f++)
            {
                string fromAppPaths = FindInAppPathsRegistry(fileNames[f]);
                if (!string.IsNullOrEmpty(fromAppPaths))
                {
                    return fromAppPaths;
                }
            }

            return null;
        }

        private static List<string> BuildCandidateFileNames(string name)
        {
            List<string> list = new List<string>();
            list.Add(name);
            if (!Path.HasExtension(name))
            {
                list.Add(name + ".exe");
            }
            return list;
        }

        private static List<string> BuildSearchDirectories()
        {
            List<string> dirs = new List<string>();
            dirs.Add(Environment.CurrentDirectory);

            string pathEnv = Environment.GetEnvironmentVariable("PATH");
            if (!string.IsNullOrEmpty(pathEnv))
            {
                string[] parts = pathEnv.Split(Path.PathSeparator);
                for (int i = 0; i < parts.Length; i++)
                {
                    string p = parts[i].Trim();
                    if (!string.IsNullOrEmpty(p))
                    {
                        dirs.Add(p);
                    }
                }
            }

            dirs.Add(Environment.SystemDirectory);
            string winDir = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
            if (!string.IsNullOrEmpty(winDir))
            {
                dirs.Add(winDir);
            }

            string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (!string.IsNullOrEmpty(localAppData))
            {
                dirs.Add(Path.Combine(localAppData, "Microsoft", "WindowsApps"));
            }

            return dirs;
        }

        private static string FindInAppPathsRegistry(string exeName)
        {
            string subKey = @"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\" + exeName;
            string found = ReadDefaultRegistryPath(Registry.CurrentUser, subKey);
            if (!string.IsNullOrEmpty(found))
            {
                return found;
            }
            return ReadDefaultRegistryPath(Registry.LocalMachine, subKey);
        }

        private static string ReadDefaultRegistryPath(RegistryKey root, string subKey)
        {
            try
            {
                using (RegistryKey key = root.OpenSubKey(subKey))
                {
                    if (key == null)
                    {
                        return null;
                    }
                    object val = key.GetValue(null);
                    string path = val as string;
                    if (!string.IsNullOrEmpty(path))
                    {
                        string unquoted = path.Trim().Trim('"');
                        if (File.Exists(unquoted))
                        {
                            return unquoted;
                        }
                    }
                }
            }
            catch (UnauthorizedAccessException)
            {
            }
            catch (System.Security.SecurityException)
            {
            }
            return null;
        }

        private static StringBuilder BuildCommandLine(string exePath, string[] args)
        {
            StringBuilder sb = new StringBuilder();
            AppendQuotedArg(sb, exePath);
            if (args != null)
            {
                for (int i = 0; i < args.Length; i++)
                {
                    sb.Append(' ');
                    AppendQuotedArg(sb, args[i]);
                }
            }
            return sb;
        }

        private static bool NeedsCommandLineQuotes(string arg)
        {
            if (arg.Length == 0)
            {
                return true;
            }
            for (int i = 0; i < arg.Length; i++)
            {
                char ch = arg[i];
                if (char.IsWhiteSpace(ch) || ch == '"')
                {
                    return true;
                }
            }
            return false;
        }

        private static void AppendQuotedArg(StringBuilder sb, string arg)
        {
            if (arg == null)
            {
                sb.Append("\"\"");
                return;
            }
            if (!NeedsCommandLineQuotes(arg))
            {
                sb.Append(arg);
                return;
            }

            sb.Append('"');
            int backslashes = 0;
            for (int i = 0; i < arg.Length; i++)
            {
                char ch = arg[i];
                if (ch == '\\')
                {
                    backslashes++;
                    continue;
                }
                if (ch == '"')
                {
                    sb.Append('\\', backslashes * 2 + 1);
                    sb.Append('"');
                    backslashes = 0;
                    continue;
                }
                if (backslashes > 0)
                {
                    sb.Append('\\', backslashes);
                    backslashes = 0;
                }
                sb.Append(ch);
            }
            if (backslashes > 0)
            {
                sb.Append('\\', backslashes * 2);
            }
            sb.Append('"');
        }
    }
}
