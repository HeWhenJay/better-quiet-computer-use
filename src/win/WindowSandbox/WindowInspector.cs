using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using QuietComputerUse.Common;

namespace QuietComputerUse.WindowSandbox
{
    public sealed class WindowRecord
    {
        public IntPtr HWnd { get; set; }
        public int Pid { get; set; }
        public string Title { get; set; }
        public bool IsVisible { get; set; }
        public bool IsIconic { get; set; }
        public bool IsCloaked { get; set; }
        public Win32Native.RECT Bounds { get; set; }
    }

    public sealed class ProcessEntry
    {
        public int Pid { get; set; }
        public string Name { get; set; }
    }

    public sealed class FrontmostInfo
    {
        public string Name { get; set; }
        public string BundleId { get; set; }
        public int Pid { get; set; }
        public bool AccessibilityTrusted { get; set; }

        public Dictionary<string, object> ToJsonObject()
        {
            Dictionary<string, object> obj = new Dictionary<string, object>();
            obj["name"] = Name ?? "-";
            obj["bundleId"] = BundleId ?? string.Empty;
            obj["pid"] = Pid;
            obj["accessibilityTrusted"] = AccessibilityTrusted;
            return obj;
        }
    }

    public sealed class TargetResolution
    {
        public int PrimaryPid { get; set; }
        public List<IntPtr> Windows { get; set; }
        public List<IntPtr> ExplicitHwnds { get; set; }
        public bool IsExplicitHwndTarget { get; set; }
        public List<int> MatchedPids { get; set; }

        public TargetResolution()
        {
            Windows = new List<IntPtr>();
            ExplicitHwnds = new List<IntPtr>();
            MatchedPids = new List<int>();
        }
    }

    public static class WindowInspector
    {
        private const int MinWindowWidth = 81;
        private const int MinWindowHeight = 51;
        private const int MinOwnedPopupDim = 40;
        private const long MinValidHwndValue = 65536L;
        private const long WS_CAPTION = 0x00C00000L;
        private const long WS_THICKFRAME = 0x00040000L;

        [StructLayout(LayoutKind.Sequential)]
        private struct MIB_TCPROW_OWNER_PID
        {
            public uint dwState;
            public uint dwLocalAddr;
            public uint dwLocalPort;
            public uint dwRemoteAddr;
            public uint dwRemotePort;
            public uint dwOwningPid;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct MIB_TCP6ROW_OWNER_PID
        {
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 16)]
            public byte[] ucLocalAddr;
            public uint dwLocalScopeId;
            public uint dwLocalPort;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 16)]
            public byte[] ucRemoteAddr;
            public uint dwRemoteScopeId;
            public uint dwRemotePort;
            public uint dwState;
            public uint dwOwningPid;
        }

        public static List<WindowRecord> GetTopLevelWindows(bool includeMinimized)
        {
            return GetTopLevelWindows(includeMinimized, false);
        }

        public static List<WindowRecord> GetTopLevelWindows(bool includeMinimized, bool includeHidden)
        {
            List<WindowRecord> results = new List<WindowRecord>();

            Win32Native.EnumWindowsProc callback = delegate(IntPtr hWnd, IntPtr lParam)
            {
                if (!Win32Native.IsWindow(hWnd))
                {
                    return true;
                }

                bool visible = Win32Native.IsWindowVisible(hWnd);
                bool iconic = Win32Native.IsIconic(hWnd);
                if (!visible && !(includeMinimized && iconic))
                {
                    if (!includeHidden || !IsLikelyHiddenAppWindow(hWnd))
                    {
                        return true;
                    }
                }
                if (!includeMinimized && iconic)
                {
                    return true;
                }

                IntPtr owner = Win32Native.GetWindow(hWnd, Win32Native.GW_OWNER);
                if (owner != IntPtr.Zero && Win32Native.IsWindowVisible(owner))
                {
                    return true;
                }

                long exStyle = Win32Native.GetWindowLongValue(hWnd, Win32Native.GWL_EXSTYLE);
                if ((exStyle & Win32Native.WS_EX_TOOLWINDOW) != 0)
                {
                    return true;
                }

                Win32Native.RECT bounds;
                if (!Win32Native.GetWindowRect(hWnd, out bounds))
                {
                    return true;
                }

                int measureW = bounds.Width;
                int measureH = bounds.Height;
                if (iconic)
                {
                    Win32Native.WINDOWPLACEMENT placement = new Win32Native.WINDOWPLACEMENT();
                    placement.length = Marshal.SizeOf(typeof(Win32Native.WINDOWPLACEMENT));
                    if (!Win32Native.GetWindowPlacement(hWnd, ref placement))
                    {
                        return true;
                    }
                    measureW = placement.rcNormalPosition.Width;
                    measureH = placement.rcNormalPosition.Height;
                }

                if (measureW < MinWindowWidth || measureH < MinWindowHeight)
                {
                    return true;
                }

                uint rawPid = 0;
                Win32Native.GetWindowThreadProcessId(hWnd, out rawPid);

                WindowRecord rec = new WindowRecord();
                rec.HWnd = hWnd;
                rec.Pid = (int)rawPid;
                rec.Title = Win32Native.GetWindowTitle(hWnd);
                rec.IsVisible = visible;
                rec.IsIconic = iconic;
                rec.IsCloaked = Win32Native.IsWindowCloaked(hWnd);
                rec.Bounds = bounds;
                results.Add(rec);
                return true;
            };

            Win32Native.EnumWindows(callback, IntPtr.Zero);
            return results;
        }

        public static List<IntPtr> GetOwnedPopupWindows(HashSet<long> ownerHwnds, HashSet<int> ownerPids)
        {
            List<IntPtr> results = new List<IntPtr>();
            bool hasHwnds = ownerHwnds != null && ownerHwnds.Count > 0;
            bool hasPids = ownerPids != null && ownerPids.Count > 0;
            if (!hasHwnds && !hasPids)
            {
                return results;
            }

            Win32Native.EnumWindowsProc callback = delegate(IntPtr hWnd, IntPtr lParam)
            {
                if (!Win32Native.IsWindow(hWnd) || !Win32Native.IsWindowVisible(hWnd))
                {
                    return true;
                }

                if (hasHwnds && ownerHwnds.Contains(hWnd.ToInt64()))
                {
                    return true;
                }

                IntPtr owner = Win32Native.GetWindow(hWnd, Win32Native.GW_OWNER);
                if (owner == IntPtr.Zero)
                {
                    return true;
                }

                if (Win32Native.IsWindowCloaked(hWnd))
                {
                    return true;
                }

                long exStyle = Win32Native.GetWindowLongValue(hWnd, Win32Native.GWL_EXSTYLE);
                if ((exStyle & Win32Native.WS_EX_TRANSPARENT) != 0)
                {
                    return true;
                }

                Win32Native.RECT bounds;
                if (!Win32Native.GetWindowRect(hWnd, out bounds))
                {
                    return true;
                }
                if (bounds.Width < MinOwnedPopupDim || bounds.Height < MinOwnedPopupDim)
                {
                    return true;
                }

                uint rawPid = 0;
                Win32Native.GetWindowThreadProcessId(hWnd, out rawPid);
                int pid = (int)rawPid;

                bool matchesOwner = hasHwnds && ownerHwnds.Contains(owner.ToInt64());
                bool matchesPid = hasPids && pid > 0 && ownerPids.Contains(pid);
                if (matchesOwner || matchesPid)
                {
                    results.Add(hWnd);
                }
                return true;
            };

            Win32Native.EnumWindows(callback, IntPtr.Zero);
            return results;
        }

        public static List<ProcessEntry> ListProcessesWithWindows()
        {
            List<WindowRecord> windows = GetTopLevelWindows(true);
            Dictionary<int, string> procNames;
            Dictionary<int, string> unusedTitles;
            CollectProcessMaps(false, out procNames, out unusedTitles);
            HashSet<int> seen = new HashSet<int>();
            List<ProcessEntry> entries = new List<ProcessEntry>();

            for (int i = 0; i < windows.Count; i++)
            {
                int pid = windows[i].Pid;
                if (pid <= 0 || seen.Contains(pid))
                {
                    continue;
                }
                seen.Add(pid);

                string name;
                if (!procNames.TryGetValue(pid, out name) || string.IsNullOrEmpty(name))
                {
                    name = string.IsNullOrEmpty(windows[i].Title) ? pid.ToString(CultureInfo.InvariantCulture) : windows[i].Title;
                }

                ProcessEntry entry = new ProcessEntry();
                entry.Pid = pid;
                entry.Name = name;
                entries.Add(entry);
            }

            return entries;
        }

        public static TargetResolution ResolveTarget(string target, bool includeMinimized)
        {
            return ResolveTarget(target, includeMinimized, false);
        }

        public static TargetResolution ResolveTarget(string target, bool includeMinimized, bool includeHidden)
        {
            TargetResolution res = new TargetResolution();
            if (string.IsNullOrWhiteSpace(target))
            {
                return res;
            }

            string trimmed = target.Trim();
            if (trimmed.IndexOf(',') >= 0 || trimmed.StartsWith("hwnd:", StringComparison.OrdinalIgnoreCase))
            {
                ResolveExplicitHwndList(trimmed, res);
                return res;
            }

            long numericVal;
            if (long.TryParse(trimmed, NumberStyles.Integer, CultureInfo.InvariantCulture, out numericVal))
            {
                if (numericVal >= MinValidHwndValue)
                {
                    IntPtr candidateHwnd = new IntPtr(numericVal);
                    if (Win32Native.IsWindow(candidateHwnd))
                    {
                        res.IsExplicitHwndTarget = true;
                        res.ExplicitHwnds.Add(candidateHwnd);
                        res.Windows.Add(candidateHwnd);
                        res.PrimaryPid = GetPidForHwnd(candidateHwnd);
                        if (res.PrimaryPid > 0)
                        {
                            res.MatchedPids.Add(res.PrimaryPid);
                        }
                        return res;
                    }
                }

                int targetPid = (int)numericVal;
                res.PrimaryPid = targetPid;
                if (targetPid > 0)
                {
                    res.MatchedPids.Add(targetPid);
                    List<WindowRecord> allWins = GetTopLevelWindows(includeMinimized, includeHidden);
                    for (int i = 0; i < allWins.Count; i++)
                    {
                        if (allWins[i].Pid == targetPid)
                        {
                            res.Windows.Add(allWins[i].HWnd);
                        }
                    }
                }
                return res;
            }

            ResolveByNameOrTitle(trimmed, includeMinimized, includeHidden, res);
            return res;
        }

        public static FrontmostInfo GetFrontmost()
        {
            FrontmostInfo info = new FrontmostInfo();
            info.Name = "-";
            info.BundleId = string.Empty;
            info.Pid = -1;
            info.AccessibilityTrusted = true;

            IntPtr fg = Win32Native.GetForegroundWindow();
            if (fg == IntPtr.Zero)
            {
                return info;
            }

            uint rawPid = 0;
            Win32Native.GetWindowThreadProcessId(fg, out rawPid);
            if (rawPid == 0)
            {
                return info;
            }

            info.Pid = (int)rawPid;
            try
            {
                using (Process proc = Process.GetProcessById((int)rawPid))
                {
                    string procName = proc.ProcessName ?? string.Empty;
                    info.Name = string.IsNullOrEmpty(procName) ? Win32Native.GetWindowTitle(fg) : procName;
                    info.BundleId = TryGetModuleFileName(proc, procName);
                }
            }
            catch (ArgumentException)
            {
                info.Name = Win32Native.GetWindowTitle(fg);
            }
            catch (InvalidOperationException)
            {
                info.Name = Win32Native.GetWindowTitle(fg);
            }

            if (string.IsNullOrEmpty(info.Name))
            {
                info.Name = "-";
            }
            return info;
        }

        public static string FormatWindowLine(IntPtr hWnd)
        {
            bool visible = Win32Native.IsWindowVisible(hWnd);
            bool iconic = Win32Native.IsIconic(hWnd);
            bool onscreen = visible && !iconic;
            bool cloaked = Win32Native.IsWindowCloaked(hWnd);

            Win32Native.RECT rect;
            if (!Win32Native.GetWindowRect(hWnd, out rect))
            {
                rect = new Win32Native.RECT();
            }

            return string.Format(
                CultureInfo.InvariantCulture,
                "wid={0}  layer=0  onscreen={1}  cloaked={2}  pos={3},{4}  size={5}x{6}",
                hWnd.ToInt64(),
                onscreen ? "yes" : "no",
                cloaked ? "yes" : "no",
                rect.Left,
                rect.Top,
                rect.Width,
                rect.Height);
        }

        public static int FindPidByLocalPort(int port)
        {
            if (port <= 0 || port > 65535)
            {
                return 0;
            }

            int pidV4 = FindPidInTcpTable(Win32Native.AF_INET, port);
            if (pidV4 > 0)
            {
                return pidV4;
            }

            return FindPidInTcpTable(Win32Native.AF_INET6, port);
        }

        public static bool IsProcessAlive(int pid)
        {
            if (pid <= 0)
            {
                return false;
            }
            try
            {
                using (Process proc = Process.GetProcessById(pid))
                {
                    return !proc.HasExited;
                }
            }
            catch (ArgumentException)
            {
                return false;
            }
            catch (InvalidOperationException)
            {
                return false;
            }
            catch (Win32Exception)
            {
                return true;
            }
        }

        public static bool IsAnyProcessMatchingAlive(string target)
        {
            if (string.IsNullOrWhiteSpace(target))
            {
                return false;
            }

            Process[] all = Process.GetProcesses();
            try
            {
                for (int i = 0; i < all.Length; i++)
                {
                    Process p = all[i];
                    if (IsProcessMatch(p, target) && IsProcessInstanceAlive(p))
                    {
                        return true;
                    }
                }
            }
            finally
            {
                DisposeProcesses(all);
            }
            return false;
        }

        private static bool IsProcessMatch(Process proc, string target)
        {
            try
            {
                if (ContainsIgnoreCase(proc.ProcessName, target))
                {
                    return true;
                }
                return ContainsIgnoreCase(proc.MainWindowTitle, target);
            }
            catch (InvalidOperationException)
            {
                return false;
            }
            catch (Win32Exception)
            {
                return false;
            }
        }

        private static bool IsProcessInstanceAlive(Process proc)
        {
            try
            {
                return !proc.HasExited;
            }
            catch (Win32Exception)
            {
                return true;
            }
            catch (InvalidOperationException)
            {
                return true;
            }
        }

        public static int GetPidForHwnd(IntPtr hWnd)
        {
            if (hWnd == IntPtr.Zero || !Win32Native.IsWindow(hWnd))
            {
                return 0;
            }
            uint pid = 0;
            Win32Native.GetWindowThreadProcessId(hWnd, out pid);
            return (int)pid;
        }

        private static void ResolveExplicitHwndList(string rawList, TargetResolution res)
        {
            res.IsExplicitHwndTarget = true;
            HashSet<long> seenHwnds = new HashSet<long>();
            HashSet<int> seenPids = new HashSet<int>();
            string[] parts = rawList.Split(',');

            for (int i = 0; i < parts.Length; i++)
            {
                string token = parts[i].Trim();
                if (token.Length == 0)
                {
                    continue;
                }
                if (token.StartsWith("hwnd:", StringComparison.OrdinalIgnoreCase))
                {
                    token = token.Substring(5).Trim();
                }

                long val;
                if (!long.TryParse(token, NumberStyles.Integer, CultureInfo.InvariantCulture, out val) || val <= 0)
                {
                    continue;
                }
                if (seenHwnds.Contains(val))
                {
                    continue;
                }
                seenHwnds.Add(val);

                IntPtr hWnd = new IntPtr(val);
                res.ExplicitHwnds.Add(hWnd);
                if (!Win32Native.IsWindow(hWnd))
                {
                    continue;
                }

                res.Windows.Add(hWnd);
                int pid = GetPidForHwnd(hWnd);
                if (pid > 0)
                {
                    if (res.PrimaryPid == 0)
                    {
                        res.PrimaryPid = pid;
                    }
                    if (!seenPids.Contains(pid))
                    {
                        seenPids.Add(pid);
                        res.MatchedPids.Add(pid);
                    }
                }
            }
        }

        private static bool IsLikelyHiddenAppWindow(IntPtr hWnd)
        {
            if (Win32Native.IsWindowCloaked(hWnd))
            {
                return false;
            }
            long style = Win32Native.GetWindowLongValue(hWnd, Win32Native.GWL_STYLE);
            long exStyle = Win32Native.GetWindowLongValue(hWnd, Win32Native.GWL_EXSTYLE);
            return (style & (WS_CAPTION | WS_THICKFRAME)) != 0
                || (exStyle & Win32Native.WS_EX_APPWINDOW) != 0;
        }

        private static void ResolveByNameOrTitle(string query, bool includeMinimized, bool includeHidden, TargetResolution res)
        {
            Dictionary<int, string> procNames;
            Dictionary<int, string> mainTitles;
            CollectProcessMaps(true, out procNames, out mainTitles);
            HashSet<int> matchedPids = new HashSet<int>();

            foreach (KeyValuePair<int, string> kv in procNames)
            {
                string title;
                mainTitles.TryGetValue(kv.Key, out title);
                if (ContainsIgnoreCase(kv.Value, query) || ContainsIgnoreCase(title, query))
                {
                    matchedPids.Add(kv.Key);
                }
            }

            List<WindowRecord> allWins = GetTopLevelWindows(includeMinimized, includeHidden);
            for (int i = 0; i < allWins.Count; i++)
            {
                WindowRecord w = allWins[i];
                string procName;
                procNames.TryGetValue(w.Pid, out procName);

                bool matches = matchedPids.Contains(w.Pid)
                    || ContainsIgnoreCase(procName, query)
                    || ContainsIgnoreCase(w.Title, query);
                if (!matches)
                {
                    continue;
                }

                res.Windows.Add(w.HWnd);
                if (w.Pid > 0)
                {
                    matchedPids.Add(w.Pid);
                    if (res.PrimaryPid == 0)
                    {
                        res.PrimaryPid = w.Pid;
                    }
                }
            }

            foreach (int pid in matchedPids)
            {
                res.MatchedPids.Add(pid);
                if (res.PrimaryPid == 0)
                {
                    res.PrimaryPid = pid;
                }
            }
        }

        private static int FindPidInTcpTable(int addressFamily, int targetPort)
        {
            int bufferSize = 0;
            uint firstStatus = Win32Native.GetExtendedTcpTable(
                IntPtr.Zero,
                ref bufferSize,
                true,
                addressFamily,
                Win32Native.TCP_TABLE_OWNER_PID_LISTENER,
                0);

            if (firstStatus != Win32Native.ERROR_INSUFFICIENT_BUFFER && firstStatus != 0)
            {
                return 0;
            }
            if (bufferSize <= 4)
            {
                return 0;
            }

            IntPtr buffer = Marshal.AllocHGlobal(bufferSize);
            try
            {
                uint status = Win32Native.GetExtendedTcpTable(
                    buffer,
                    ref bufferSize,
                    true,
                    addressFamily,
                    Win32Native.TCP_TABLE_OWNER_PID_LISTENER,
                    0);
                if (status != 0)
                {
                    return 0;
                }

                int rowCount = Marshal.ReadInt32(buffer);
                IntPtr rowPtr = new IntPtr(buffer.ToInt64() + sizeof(int));

                if (addressFamily == Win32Native.AF_INET)
                {
                    int rowSize = Marshal.SizeOf(typeof(MIB_TCPROW_OWNER_PID));
                    for (int i = 0; i < rowCount; i++)
                    {
                        MIB_TCPROW_OWNER_PID row = (MIB_TCPROW_OWNER_PID)Marshal.PtrToStructure(rowPtr, typeof(MIB_TCPROW_OWNER_PID));
                        int localPort = DecodeNetworkPort(row.dwLocalPort);
                        if (localPort == targetPort && row.dwOwningPid > 0)
                        {
                            return (int)row.dwOwningPid;
                        }
                        rowPtr = new IntPtr(rowPtr.ToInt64() + rowSize);
                    }
                }
                else
                {
                    int rowSize = Marshal.SizeOf(typeof(MIB_TCP6ROW_OWNER_PID));
                    for (int i = 0; i < rowCount; i++)
                    {
                        MIB_TCP6ROW_OWNER_PID row = (MIB_TCP6ROW_OWNER_PID)Marshal.PtrToStructure(rowPtr, typeof(MIB_TCP6ROW_OWNER_PID));
                        int localPort = DecodeNetworkPort(row.dwLocalPort);
                        if (localPort == targetPort && row.dwOwningPid > 0)
                        {
                            return (int)row.dwOwningPid;
                        }
                        rowPtr = new IntPtr(rowPtr.ToInt64() + rowSize);
                    }
                }
            }
            finally
            {
                Marshal.FreeHGlobal(buffer);
            }

            return 0;
        }

        private static int DecodeNetworkPort(uint rawPort)
        {
            return (int)(((rawPort & 0xFF) << 8) | ((rawPort >> 8) & 0xFF));
        }

        private static string TryGetModuleFileName(Process proc, string fallbackName)
        {
            try
            {
                ProcessModule mainMod = proc.MainModule;
                if (mainMod != null && !string.IsNullOrEmpty(mainMod.FileName))
                {
                    return Path.GetFileName(mainMod.FileName);
                }
            }
            catch (Win32Exception)
            {
            }
            catch (InvalidOperationException)
            {
            }
            return fallbackName ?? string.Empty;
        }

        private static void CollectProcessMaps(
            bool includeMainTitles,
            out Dictionary<int, string> procNames,
            out Dictionary<int, string> mainTitles)
        {
            procNames = new Dictionary<int, string>();
            mainTitles = includeMainTitles ? new Dictionary<int, string>() : null;
            Process[] all = Process.GetProcesses();
            try
            {
                for (int i = 0; i < all.Length; i++)
                {
                    Process p = all[i];
                    try
                    {
                        int pid = p.Id;
                        procNames[pid] = p.ProcessName;
                        if (includeMainTitles && !string.IsNullOrEmpty(p.MainWindowTitle))
                        {
                            mainTitles[pid] = p.MainWindowTitle;
                        }
                    }
                    catch (InvalidOperationException)
                    {
                    }
                    catch (Win32Exception)
                    {
                    }
                }
            }
            finally
            {
                DisposeProcesses(all);
            }
        }

        private static void DisposeProcesses(Process[] processes)
        {
            for (int i = 0; i < processes.Length; i++)
            {
                processes[i].Dispose();
            }
        }

        private static bool ContainsIgnoreCase(string source, string value)
        {
            if (string.IsNullOrEmpty(source) || string.IsNullOrEmpty(value))
            {
                return false;
            }
            return source.IndexOf(value, StringComparison.OrdinalIgnoreCase) >= 0;
        }
    }
}
