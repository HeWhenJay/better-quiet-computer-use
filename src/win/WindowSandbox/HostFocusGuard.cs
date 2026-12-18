using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using QuietComputerUse.Common;

namespace QuietComputerUse.WindowSandbox
{
    /// <summary>
    /// Zero-intrusion focus-restore and off-screen Agent window guard for everyday host browsers
    /// (host-cdp mode) on Windows. Uses out-of-context Win32 SetWinEventHook (EVENT_SYSTEM_FOREGROUND
    /// + EVENT_OBJECT_SHOW) for sub-millisecond suppression without DLL injection:
    /// - Confines ONLY agentWids (and brand-new windows spawned during an active ActionShield) into vdisplay,
    ///   never touching the user's own main-screen browser windows.
    /// - Intervenes ONLY when an ActionShieldLease is active and the user does not currently own the browser.
    /// - Detects both foreground theft and Z-order pop-over above lastUserFrontHwnd, restoring user focus
    ///   and clearing taskbar flash while 100% yielding to genuine user gestures.
    /// - Auto-exits cleanly when pinned PID exits or idle timeout expires.
    /// </summary>
    public static class HostFocusGuard
    {
        private sealed class GuardState
        {
            public string BundleId;
            public int TargetPid;
            public int LivePid;
            public bool PinnedPid;
            public SandboxBounds Vdisplay;
            public string ConfigPath;
            public long IdleExitMs;
            public int SelfPid;
            public readonly HashSet<long> AgentWids = new HashSet<long>();
            public readonly HashSet<long> KnownUserWids = new HashSet<long>();
            public DateTime LastConfigWriteUtc = DateTime.MinValue;
            public DateTime LastActivityUtc = DateTime.UtcNow;
            public DateTime LastRestoreUtc = DateTime.MinValue;
            public DateTime LastShellSwitchUtc = DateTime.MinValue;
            public IntPtr LastUserFrontHwnd = IntPtr.Zero;
            public bool UserOwnsHostBrowser;
        }

        public static int Run(
            string bundleId,
            int initialPid,
            bool pinnedPid,
            SandboxBounds initialVdisplay,
            string configPath,
            string pidFilePath,
            double idleExitSec)
        {
            if (!string.IsNullOrWhiteSpace(pidFilePath) && IsExistingGuardAlive(pidFilePath))
            {
                Utf8Stdio.WriteOutLine("guard-host already running for " + (bundleId ?? string.Empty));
                return 0;
            }

            int selfPid = Process.GetCurrentProcess().Id;
            if (!string.IsNullOrWhiteSpace(pidFilePath))
            {
                TryWritePidFile(pidFilePath, selfPid);
            }

            try
            {
                GuardState st = new GuardState();
                st.BundleId = bundleId ?? string.Empty;
                st.TargetPid = initialPid;
                st.PinnedPid = pinnedPid;
                st.Vdisplay = initialVdisplay;
                st.ConfigPath = configPath ?? string.Empty;
                st.IdleExitMs = (long)(Math.Max(60.0, idleExitSec) * 1000.0);
                st.SelfPid = selfPid;
                return RunEventLoop(st);
            }
            finally
            {
                if (!string.IsNullOrWhiteSpace(pidFilePath))
                {
                    TryCleanupOwnPidFile(pidFilePath, selfPid);
                }
            }
        }

        private static int RunEventLoop(GuardState st)
        {
            ReloadConfigIfChanged(st);
            st.LivePid = ResolveLiveTargetPid(st);
            if (st.LivePid <= 0)
            {
                Utf8Stdio.WriteOutLine("guard-host target not running, exiting");
                return 0;
            }

            SnapshotExistingUserWindows(st);

            IntPtr initFg = Win32Native.GetForegroundWindow();
            if (initFg != IntPtr.Zero && Win32Native.IsWindow(initFg))
            {
                int fgPid = WindowInspector.GetPidForHwnd(initFg);
                if (fgPid == st.LivePid)
                {
                    st.UserOwnsHostBrowser = true;
                }
                else if (fgPid > 0 && fgPid != st.SelfPid && !IsTaskbarOrSwitcherWindow(initFg))
                {
                    st.LastUserFrontHwnd = initFg;
                    st.UserOwnsHostBrowser = false;
                }
            }

            // Install out-of-context WinEvent hooks for sub-millisecond reaction to foreground changes & new windows
            Win32Native.WinEventDelegate eventProc = delegate(
                IntPtr hHook,
                uint eventType,
                IntPtr hwnd,
                int idObject,
                int idChild,
                uint dwEventThread,
                uint dwmsEventTime)
            {
                HandleWinEvent(st, eventType, hwnd, idObject);
            };

            uint flags = Win32Native.WINEVENT_OUTOFCONTEXT | Win32Native.WINEVENT_SKIPOWNPROCESS;
            IntPtr fgHook = Win32Native.SetWinEventHook(
                Win32Native.EVENT_SYSTEM_FOREGROUND,
                Win32Native.EVENT_SYSTEM_FOREGROUND,
                IntPtr.Zero,
                eventProc,
                0,
                0,
                flags);
            IntPtr showHook = Win32Native.SetWinEventHook(
                Win32Native.EVENT_OBJECT_SHOW,
                Win32Native.EVENT_OBJECT_SHOW,
                IntPtr.Zero,
                eventProc,
                (uint)st.LivePid,
                0,
                flags);
            int hookedShowPid = st.LivePid;

            Utf8Stdio.WriteOutLine(string.Format(
                CultureInfo.InvariantCulture,
                "guard-host started bundle={0} pid={1} idleExitSec={2} hooks={3}/{4}",
                st.BundleId,
                st.LivePid,
                (int)(st.IdleExitMs / 1000),
                fgHook != IntPtr.Zero,
                showHook != IntPtr.Zero));

            try
            {
                while (true)
                {
                    PumpPendingMessages();
                    ReloadConfigIfChanged(st);

                    st.LivePid = ResolveLiveTargetPid(st);
                    if (st.LivePid <= 0)
                    {
                        Utf8Stdio.WriteOutLine("guard-host target exited, stopping");
                        break;
                    }

                    if (st.LivePid != hookedShowPid)
                    {
                        if (showHook != IntPtr.Zero)
                        {
                            Win32Native.UnhookWinEvent(showHook);
                            showHook = IntPtr.Zero;
                        }
                        showHook = Win32Native.SetWinEventHook(
                            Win32Native.EVENT_OBJECT_SHOW,
                            Win32Native.EVENT_OBJECT_SHOW,
                            IntPtr.Zero,
                            eventProc,
                            (uint)st.LivePid,
                            0,
                            flags);
                        hookedShowPid = st.LivePid;
                    }

                    IntPtr fgHwnd = Win32Native.GetForegroundWindow();
                    int fgPid = (fgHwnd != IntPtr.Zero && Win32Native.IsWindow(fgHwnd))
                        ? WindowInspector.GetPidForHwnd(fgHwnd)
                        : 0;
                    bool fgIsTarget = fgPid == st.LivePid && st.LivePid > 0;
                    bool inShield = IpcPaths.IsActionShieldActive(st.LivePid);
                    if (inShield)
                    {
                        st.LastActivityUtc = DateTime.UtcNow;
                    }
                    else
                    {
                        // Refresh user-owned Chrome windows only when no Agent action shield is active
                        SnapshotExistingUserWindows(st);
                    }

                    if (!fgIsTarget && fgHwnd != IntPtr.Zero && fgPid > 0 && fgPid != st.SelfPid)
                    {
                        if (IsTaskbarOrSwitcherWindow(fgHwnd))
                        {
                            st.LastShellSwitchUtc = DateTime.UtcNow;
                        }
                        else if (Win32Native.IsWindowVisible(fgHwnd) && !Win32Native.IsIconic(fgHwnd))
                        {
                            st.UserOwnsHostBrowser = false;
                            st.LastUserFrontHwnd = fgHwnd;
                        }
                    }
                    else if (fgIsTarget && !inShield)
                    {
                        st.UserOwnsHostBrowser = true;
                    }

                    if (st.AgentWids.Count > 0 && st.Vdisplay != null)
                    {
                        ConfineAgentWidsIfNeeded(st);
                    }

                    if (inShield && !st.UserOwnsHostBrowser)
                    {
                        bool raisedAboveUser = false;
                        IntPtr offendingHwnd = IntPtr.Zero;
                        if (fgIsTarget)
                        {
                            raisedAboveUser = true;
                            offendingHwnd = fgHwnd;
                        }
                        else if (st.LastUserFrontHwnd != IntPtr.Zero
                            && Win32Native.IsWindow(st.LastUserFrontHwnd)
                            && Win32Native.IsWindowVisible(st.LastUserFrontHwnd))
                        {
                            offendingHwnd = FindTargetWindowAboveUser(st.LivePid, st.LastUserFrontHwnd, st.AgentWids);
                            if (offendingHwnd != IntPtr.Zero)
                            {
                                raisedAboveUser = true;
                            }
                        }

                        if (raisedAboveUser)
                        {
                            EvaluateAndSuppress(st, offendingHwnd, fgIsTarget ? "poll_frontmost" : "poll_zorder_popover");
                        }
                    }

                    if (!inShield)
                    {
                        double idleMs = (DateTime.UtcNow - st.LastActivityUtc).TotalMilliseconds;
                        if (idleMs > st.IdleExitMs)
                        {
                            Utf8Stdio.WriteOutLine("guard-host idle timeout reached, exiting cleanly");
                            break;
                        }
                    }

                    uint waitMs = inShield ? 12u : 180u;
                    Win32Native.MsgWaitForMultipleObjects(0, IntPtr.Zero, false, waitMs, Win32Native.QS_ALLINPUT);
                }
            }
            finally
            {
                if (fgHook != IntPtr.Zero) Win32Native.UnhookWinEvent(fgHook);
                if (showHook != IntPtr.Zero) Win32Native.UnhookWinEvent(showHook);
                GC.KeepAlive(eventProc);
            }

            return 0;
        }

        private static void HandleWinEvent(GuardState st, uint eventType, IntPtr hwnd, int idObject)
        {
            if (hwnd == IntPtr.Zero || idObject != Win32Native.OBJID_WINDOW || !Win32Native.IsWindow(hwnd))
            {
                return;
            }

            int pid = WindowInspector.GetPidForHwnd(hwnd);
            if (pid <= 0 || pid == st.SelfPid)
            {
                return;
            }

            if (eventType == Win32Native.EVENT_SYSTEM_FOREGROUND)
            {
                if (pid != st.LivePid)
                {
                    if (IsTaskbarOrSwitcherWindow(hwnd))
                    {
                        st.LastShellSwitchUtc = DateTime.UtcNow;
                    }
                    else if (Win32Native.IsWindowVisible(hwnd) && !Win32Native.IsIconic(hwnd))
                    {
                        st.UserOwnsHostBrowser = false;
                        st.LastUserFrontHwnd = hwnd;
                    }
                    return;
                }

                // Target browser just became foreground!
                if (st.UserOwnsHostBrowser)
                {
                    return;
                }

                if (IpcPaths.IsActionShieldActive(st.LivePid))
                {
                    st.LastActivityUtc = DateTime.UtcNow;
                    // If this foreground window is brand new (not a user Chrome window), park it immediately!
                    long wid = hwnd.ToInt64();
                    if (st.Vdisplay != null && !st.KnownUserWids.Contains(wid))
                    {
                        st.AgentWids.Add(wid);
                        int moveErr;
                        WindowConfiner.MoveWindowInto(hwnd, st.Vdisplay, out moveErr);
                    }
                    EvaluateAndSuppress(st, hwnd, "winevent_foreground");
                }
                else
                {
                    st.UserOwnsHostBrowser = true;
                }
                return;
            }

            if (eventType == Win32Native.EVENT_OBJECT_SHOW && pid == st.LivePid)
            {
                if (st.UserOwnsHostBrowser || !IpcPaths.IsActionShieldActive(st.LivePid))
                {
                    return;
                }

                // Top-level window of target browser just became visible during an active ActionShield!
                IntPtr root = Win32Native.GetAncestor(hwnd, Win32Native.GA_ROOT);
                if (root != IntPtr.Zero && root != hwnd)
                {
                    return;
                }
                long wid = hwnd.ToInt64();
                if (st.KnownUserWids.Contains(wid))
                {
                    return;
                }

                Win32Native.RECT rect;
                if (!Win32Native.GetWindowRect(hwnd, out rect) || rect.Width < 120 || rect.Height < 80)
                {
                    return;
                }

                st.LastActivityUtc = DateTime.UtcNow;
                if (st.Vdisplay != null)
                {
                    st.AgentWids.Add(wid);
                    int moveErr;
                    WindowConfiner.MoveWindowInto(hwnd, st.Vdisplay, out moveErr);
                }
                EvaluateAndSuppress(st, hwnd, "winevent_show");
            }
        }

        private static void EvaluateAndSuppress(GuardState st, IntPtr offendingHwnd, string reason)
        {
            if (IsGenuineUserSwitchGesture(st.LivePid, st.LastShellSwitchUtc))
            {
                st.UserOwnsHostBrowser = true;
                return;
            }

            double sinceLastRestore = (DateTime.UtcNow - st.LastRestoreUtc).TotalMilliseconds;
            if (sinceLastRestore < 20.0)
            {
                return;
            }
            st.LastRestoreUtc = DateTime.UtcNow;
            SuppressHostIntrusion(st, offendingHwnd, reason);
        }

        private static void PumpPendingMessages()
        {
            Win32Native.MSG msg;
            int guard = 0;
            while (guard < 64 && Win32Native.PeekMessageW(out msg, IntPtr.Zero, 0, 0, Win32Native.PM_REMOVE))
            {
                guard++;
                Win32Native.TranslateMessage(ref msg);
                Win32Native.DispatchMessageW(ref msg);
            }
        }

        private static void SnapshotExistingUserWindows(GuardState st)
        {
            if (st.LivePid <= 0) return;
            List<WindowRecord> wins = WindowInspector.GetTopLevelWindows(true, false);
            for (int i = 0; i < wins.Count; i++)
            {
                WindowRecord w = wins[i];
                if (w.Pid != st.LivePid) continue;
                long wid = w.HWnd.ToInt64();
                if (wid <= 0 || st.AgentWids.Contains(wid)) continue;
                if (st.Vdisplay != null)
                {
                    int px = w.Bounds.Left + 8;
                    int py = w.Bounds.Top + 8;
                    bool inVdisp = px >= st.Vdisplay.X && px < (st.Vdisplay.X + st.Vdisplay.Width)
                        && py >= st.Vdisplay.Y && py < (st.Vdisplay.Y + st.Vdisplay.Height);
                    if (inVdisp) continue;
                }
                st.KnownUserWids.Add(wid);
            }
        }

        private static void ConfineAgentWidsIfNeeded(GuardState st)
        {
            List<long> stale = null;
            foreach (long raw in st.AgentWids)
            {
                if (raw <= 0) continue;
                IntPtr hWnd = new IntPtr(raw);
                if (!Win32Native.IsWindow(hWnd))
                {
                    if (stale == null) stale = new List<long>();
                    stale.Add(raw);
                    continue;
                }
                int ownerPid = WindowInspector.GetPidForHwnd(hWnd);
                if (st.LivePid > 0 && ownerPid > 0 && ownerPid != st.LivePid)
                {
                    continue;
                }
                int moveErr;
                WindowConfiner.MoveWindowInto(hWnd, st.Vdisplay, out moveErr);
            }

            if (stale != null)
            {
                for (int i = 0; i < stale.Count; i++)
                {
                    st.AgentWids.Remove(stale[i]);
                }
            }
        }

        private static IntPtr FindTargetWindowAboveUser(int targetPid, IntPtr userHwnd, HashSet<long> agentWids)
        {
            if (targetPid <= 0 || userHwnd == IntPtr.Zero) return IntPtr.Zero;
            List<ScreenInfo> screens = DisplayTopology.GetScreens();
            IntPtr cursor = Win32Native.GetWindow(userHwnd, Win32Native.GW_HWNDPREV);
            int guard = 0;
            while (cursor != IntPtr.Zero && guard < 200)
            {
                guard++;
                if (Win32Native.IsWindowVisible(cursor) && !Win32Native.IsIconic(cursor) && !Win32Native.IsWindowCloaked(cursor))
                {
                    int pid = WindowInspector.GetPidForHwnd(cursor);
                    if (pid == targetPid)
                    {
                        Win32Native.RECT rect;
                        if (Win32Native.GetWindowRect(cursor, out rect) && rect.Width >= 120 && rect.Height >= 80)
                        {
                            long wid = cursor.ToInt64();
                            if (agentWids.Contains(wid) || IntersectsPhysicalScreen(rect, screens))
                            {
                                return cursor;
                            }
                        }
                    }
                }
                cursor = Win32Native.GetWindow(cursor, Win32Native.GW_HWNDPREV);
            }
            return IntPtr.Zero;
        }

        private static void SuppressHostIntrusion(GuardState st, IntPtr offendingHwnd, string reason)
        {
            if (st.AgentWids.Count > 0 && st.Vdisplay != null)
            {
                ConfineAgentWidsIfNeeded(st);
            }

            if (offendingHwnd != IntPtr.Zero && Win32Native.IsWindow(offendingHwnd))
            {
                Win32Native.SetWindowPos(
                    offendingHwnd,
                    Win32Native.HWND_BOTTOM,
                    0,
                    0,
                    0,
                    0,
                    Win32Native.SWP_NOMOVE | Win32Native.SWP_NOSIZE | Win32Native.SWP_NOACTIVATE | Win32Native.SWP_ASYNCWINDOWPOS);

                Win32Native.FLASHWINFO fwi = new Win32Native.FLASHWINFO();
                fwi.cbSize = (uint)Marshal.SizeOf(typeof(Win32Native.FLASHWINFO));
                fwi.hwnd = offendingHwnd;
                fwi.dwFlags = Win32Native.FLASHW_STOP;
                fwi.uCount = 0;
                fwi.dwTimeout = 0;
                Win32Native.FlashWindowEx(ref fwi);
            }

            if (st.LastUserFrontHwnd != IntPtr.Zero
                && st.LastUserFrontHwnd != offendingHwnd
                && Win32Native.IsWindow(st.LastUserFrontHwnd)
                && Win32Native.IsWindowVisible(st.LastUserFrontHwnd)
                && !Win32Native.IsIconic(st.LastUserFrontHwnd))
            {
                RestoreForegroundWindowSafely(st.LastUserFrontHwnd);
            }

            Utf8Stdio.WriteOutLine(string.Format(
                CultureInfo.InvariantCulture,
                "guard-host suppressed pid={0} via {1}; restored hwnd={2}",
                st.LivePid,
                reason,
                st.LastUserFrontHwnd.ToInt64()));
        }

        private static void RestoreForegroundWindowSafely(IntPtr targetUserHwnd)
        {
            IntPtr fgHwnd = Win32Native.GetForegroundWindow();
            if (fgHwnd == targetUserHwnd) return;

            IntPtr probeRes;
            IntPtr alive = fgHwnd != IntPtr.Zero
                ? Win32Native.SendMessageTimeoutW(
                    fgHwnd,
                    Win32Native.WM_NULL,
                    IntPtr.Zero,
                    IntPtr.Zero,
                    Win32Native.SMTO_ABORTIFHUNG,
                    30,
                    out probeRes)
                : new IntPtr(1);
            if (alive == IntPtr.Zero) return;

            uint curTid = Win32Native.GetCurrentThreadId();
            uint fgPid;
            uint fgTid = fgHwnd != IntPtr.Zero ? Win32Native.GetWindowThreadProcessId(fgHwnd, out fgPid) : 0;
            bool attached = false;
            if (fgTid != 0 && fgTid != curTid)
            {
                attached = Win32Native.AttachThreadInput(curTid, fgTid, true);
            }
            try
            {
                Win32Native.SetForegroundWindow(targetUserHwnd);
            }
            finally
            {
                if (attached)
                {
                    Win32Native.AttachThreadInput(curTid, fgTid, false);
                }
            }
        }

        private static bool IsGenuineUserSwitchGesture(int targetPid, DateTime lastShellSwitchUtc)
        {
            Win32Native.LASTINPUTINFO lii = new Win32Native.LASTINPUTINFO();
            lii.cbSize = (uint)Marshal.SizeOf(typeof(Win32Native.LASTINPUTINFO));
            if (Win32Native.GetLastInputInfo(ref lii))
            {
                uint idleMs = unchecked(Win32Native.GetTickCount() - lii.dwTime);
                if (idleMs > 600) return false;
            }

            bool altDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_MENU) & 0x8000) != 0;
            bool lwinDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_LWIN) & 0x8000) != 0;
            bool rwinDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_RWIN) & 0x8000) != 0;
            if (altDown || lwinDown || rwinDown) return true;

            if (lastShellSwitchUtc != DateTime.MinValue
                && (DateTime.UtcNow - lastShellSwitchUtc).TotalMilliseconds < 950.0)
            {
                return true;
            }

            Win32Native.POINT pt;
            if (Win32Native.GetCursorPos(out pt))
            {
                IntPtr hoverHwnd = Win32Native.WindowFromPoint(pt);
                if (hoverHwnd != IntPtr.Zero)
                {
                    IntPtr rootHwnd = Win32Native.GetAncestor(hoverHwnd, Win32Native.GA_ROOT);
                    if (rootHwnd == IntPtr.Zero) rootHwnd = hoverHwnd;
                    if (IsTaskbarOrSwitcherWindow(rootHwnd) || IsTaskbarOrSwitcherWindow(hoverHwnd))
                    {
                        return true;
                    }
                    bool leftDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_LBUTTON) & 0x8000) != 0;
                    if (leftDown && targetPid > 0 && WindowInspector.GetPidForHwnd(rootHwnd) == targetPid)
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        private static bool IsTaskbarOrSwitcherWindow(IntPtr hWnd)
        {
            if (hWnd == IntPtr.Zero || !Win32Native.IsWindow(hWnd)) return false;

            string cls = Win32Native.GetWindowClassName(hWnd);
            return string.Equals(cls, "Shell_TrayWnd", StringComparison.OrdinalIgnoreCase)
                || string.Equals(cls, "Shell_SecondaryTrayWnd", StringComparison.OrdinalIgnoreCase)
                || string.Equals(cls, "MSTaskSwWClass", StringComparison.OrdinalIgnoreCase)
                || string.Equals(cls, "MSTaskListWClass", StringComparison.OrdinalIgnoreCase)
                || string.Equals(cls, "MultitaskingViewFrame", StringComparison.OrdinalIgnoreCase)
                || string.Equals(cls, "TaskListThumbnailWnd", StringComparison.OrdinalIgnoreCase)
                || string.Equals(cls, "XamlExplorerHostIslandWindow", StringComparison.OrdinalIgnoreCase)
                || string.Equals(cls, "Windows.UI.Core.CoreWindow", StringComparison.OrdinalIgnoreCase);
        }

        private static bool IntersectsPhysicalScreen(Win32Native.RECT rect, List<ScreenInfo> screens)
        {
            if (screens == null || rect.Right <= rect.Left || rect.Bottom <= rect.Top) return false;
            for (int i = 0; i < screens.Count; i++)
            {
                ScreenInfo s = screens[i];
                if (s.IsVirtual || s.W <= 0 || s.H <= 0) continue;
                int sRight = s.X + s.W;
                int sBottom = s.Y + s.H;
                if (rect.Left < sRight && rect.Right > s.X && rect.Top < sBottom && rect.Bottom > s.Y)
                {
                    return true;
                }
            }
            return false;
        }

        private static int ResolveLiveTargetPid(GuardState st)
        {
            if (st.TargetPid > 0)
            {
                if (WindowInspector.IsProcessAlive(st.TargetPid))
                {
                    return st.TargetPid;
                }
                if (st.PinnedPid)
                {
                    return 0;
                }
                st.TargetPid = 0;
            }

            if (string.IsNullOrWhiteSpace(st.BundleId)) return 0;

            string procQuery = MapBundleIdToProcessName(st.BundleId);
            TargetResolution res = WindowInspector.ResolveTarget(procQuery, true, false);
            if (res.PrimaryPid > 0)
            {
                st.TargetPid = res.PrimaryPid;
                return st.TargetPid;
            }
            return 0;
        }

        private static string MapBundleIdToProcessName(string bundleId)
        {
            string lower = (bundleId ?? string.Empty).Trim().ToLowerInvariant();
            if (lower.Contains("edge")) return "msedge";
            if (lower.Contains("brave")) return "brave";
            if (lower.Contains("chrome")) return "chrome";
            return lower;
        }

        private static void ReloadConfigIfChanged(GuardState st)
        {
            if (string.IsNullOrWhiteSpace(st.ConfigPath) || !File.Exists(st.ConfigPath)) return;

            DateTime curWrite;
            try
            {
                curWrite = File.GetLastWriteTimeUtc(st.ConfigPath);
            }
            catch
            {
                return;
            }

            if (curWrite <= st.LastConfigWriteUtc) return;
            st.LastConfigWriteUtc = curWrite;

            Dictionary<string, object> cfg = IpcPaths.ReadJsonDictionary(st.ConfigPath);
            if (cfg == null) return;

            if (!st.PinnedPid)
            {
                int cfgPid = ReadInt(cfg, "pid", 0);
                if (cfgPid > 0) st.TargetPid = cfgPid;
            }

            object vObj;
            if (cfg.TryGetValue("vdisplay", out vObj))
            {
                Dictionary<string, object> vd = vObj as Dictionary<string, object>;
                if (vd != null)
                {
                    int x = ReadInt(vd, "x", 0);
                    int y = ReadInt(vd, "y", 0);
                    int w = ReadInt(vd, "w", 0);
                    int h = ReadInt(vd, "h", 0);
                    if (w >= 200 && h >= 150)
                    {
                        st.Vdisplay = new SandboxBounds(x, y, w, h);
                    }
                }
            }

            object widsObj;
            if (cfg.TryGetValue("agentWids", out widsObj) && widsObj is System.Collections.IEnumerable)
            {
                foreach (object item in (System.Collections.IEnumerable)widsObj)
                {
                    if (item == null) continue;
                    long val;
                    if (long.TryParse(Convert.ToString(item, CultureInfo.InvariantCulture), NumberStyles.Integer, CultureInfo.InvariantCulture, out val) && val > 0)
                    {
                        st.AgentWids.Add(val);
                        st.KnownUserWids.Remove(val);
                    }
                }
            }

            st.LastActivityUtc = DateTime.UtcNow;
        }

        private static int ReadInt(Dictionary<string, object> dict, string key, int fallback)
        {
            object raw;
            if (dict == null || !dict.TryGetValue(key, out raw) || raw == null) return fallback;
            try
            {
                return Convert.ToInt32(raw, CultureInfo.InvariantCulture);
            }
            catch
            {
                return fallback;
            }
        }

        private static bool IsExistingGuardAlive(string pidFilePath)
        {
            try
            {
                if (!File.Exists(pidFilePath)) return false;
                string raw = File.ReadAllText(pidFilePath, Encoding.UTF8).Trim();
                int oldPid;
                if (!int.TryParse(raw, NumberStyles.Integer, CultureInfo.InvariantCulture, out oldPid)) return false;
                if (oldPid <= 1 || oldPid == Process.GetCurrentProcess().Id) return false;
                using (Process proc = Process.GetProcessById(oldPid))
                {
                    if (proc.HasExited) return false;
                    return proc.ProcessName.IndexOf("quietwin", StringComparison.OrdinalIgnoreCase) >= 0;
                }
            }
            catch
            {
                return false;
            }
        }

        private static void TryWritePidFile(string pidFilePath, int pid)
        {
            try
            {
                string dir = Path.GetDirectoryName(pidFilePath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
                {
                    Directory.CreateDirectory(dir);
                }
                File.WriteAllText(pidFilePath, pid.ToString(CultureInfo.InvariantCulture) + "\n", new UTF8Encoding(false));
            }
            catch
            {
            }
        }

        private static void TryCleanupOwnPidFile(string pidFilePath, int selfPid)
        {
            try
            {
                if (!File.Exists(pidFilePath)) return;
                string raw = File.ReadAllText(pidFilePath, Encoding.UTF8).Trim();
                if (string.Equals(raw, selfPid.ToString(CultureInfo.InvariantCulture), StringComparison.Ordinal))
                {
                    File.Delete(pidFilePath);
                }
            }
            catch
            {
            }
        }
    }
}
