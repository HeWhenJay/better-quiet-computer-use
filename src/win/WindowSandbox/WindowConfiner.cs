using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Threading;
using QuietComputerUse.Common;

namespace QuietComputerUse.WindowSandbox
{
    public sealed class ConfineResult
    {
        private readonly int _primaryPid;
        private readonly int _movedCount;
        private readonly int _lastError;
        private readonly bool _hasTargetMatch;

        public ConfineResult(int primaryPid, int movedCount, int lastError, bool hasTargetMatch)
        {
            _primaryPid = primaryPid;
            _movedCount = movedCount;
            _lastError = lastError;
            _hasTargetMatch = hasTargetMatch;
        }

        public int PrimaryPid { get { return _primaryPid; } }
        public int MovedCount { get { return _movedCount; } }
        public int LastError { get { return _lastError; } }
        public bool HasTargetMatch { get { return _hasTargetMatch; } }
    }

    public static class WindowConfiner
    {
        private const int SandboxPad = 24;
        private const int MinWindowDim = 200;
        private const double StartupGraceSeconds = 1.2;

        private sealed class WatchEdgeTracker
        {
            private readonly Dictionary<long, bool> _prevForeground = new Dictionary<long, bool>();
            private readonly Dictionary<long, bool> _prevIconic = new Dictionary<long, bool>();
            private readonly HashSet<long> _knownConfinedHwnds = new HashSet<long>();
            private bool _hasSeenNonTargetForeground;
            private bool _wasPaused;
            private DateTime _graceBaselineUtc = DateTime.UtcNow;
            private DateTime? _firstConfinedUtc;
            private IntPtr _lastUserForegroundHwnd = IntPtr.Zero;
            private DateTime _lastShellSwitchUtc = DateTime.MinValue;

            public IntPtr LastUserForegroundHwnd
            {
                get { return _lastUserForegroundHwnd; }
            }

            public void MarkPaused()
            {
                _wasPaused = true;
                ResetEdgeState();
            }

            public void OnUnpausedTick(int windowCount)
            {
                if (_wasPaused)
                {
                    _wasPaused = false;
                    _graceBaselineUtc = DateTime.UtcNow;
                    ResetEdgeState();
                }

                if (windowCount > 0 && !_firstConfinedUtc.HasValue)
                {
                    DateTime now = DateTime.UtcNow;
                    _firstConfinedUtc = now;
                    if (now > _graceBaselineUtc)
                    {
                        _graceBaselineUtc = now;
                    }
                }
            }

            public bool IsInGracePeriod()
            {
                if (!_firstConfinedUtc.HasValue)
                {
                    return true;
                }
                return (DateTime.UtcNow - _graceBaselineUtc).TotalSeconds < StartupGraceSeconds;
            }

            public bool IsGenuineUserRecallGesture()
            {
                // Gate 1: Require recent physical HID input (CDP Input.dispatchMouseEvent does NOT update GetLastInputInfo)
                Win32Native.LASTINPUTINFO lii = new Win32Native.LASTINPUTINFO();
                lii.cbSize = (uint)Marshal.SizeOf(typeof(Win32Native.LASTINPUTINFO));
                if (Win32Native.GetLastInputInfo(ref lii))
                {
                    uint nowTick = Win32Native.GetTickCount();
                    uint idleMs = unchecked(nowTick - lii.dwTime);
                    if (idleMs > 600)
                    {
                        return false;
                    }
                }

                // Gate 2: Keyboard window-switching modifiers (Alt+Tab / Alt+Esc / Win+Tab / Win+Number)
                bool altDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_MENU) & 0x8000) != 0;
                bool lwinDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_LWIN) & 0x8000) != 0;
                bool rwinDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_RWIN) & 0x8000) != 0;
                if (altDown || lwinDown || rwinDown)
                {
                    return true;
                }

                // Gate 3: Just switched from Windows Taskbar / Alt+Tab / Win+Tab / Start Search shell UI
                if (_lastShellSwitchUtc != DateTime.MinValue
                    && (DateTime.UtcNow - _lastShellSwitchUtc).TotalMilliseconds < 950)
                {
                    return true;
                }

                // Gate 4: Physical mouse cursor is on Taskbar / Win11 thumbnail preview island
                Win32Native.POINT pt;
                if (Win32Native.GetCursorPos(out pt))
                {
                    IntPtr hoverHwnd = Win32Native.WindowFromPoint(pt);
                    if (hoverHwnd != IntPtr.Zero)
                    {
                        IntPtr rootHwnd = Win32Native.GetAncestor(hoverHwnd, Win32Native.GA_ROOT);
                        if (rootHwnd == IntPtr.Zero)
                        {
                            rootHwnd = hoverHwnd;
                        }
                        if (IsTaskbarOrSwitcherWindow(rootHwnd) || IsTaskbarOrSwitcherWindow(hoverHwnd))
                        {
                            return true;
                        }
                    }
                }

                return false;
            }

            public int DetectUserManualMoveOutOfSandbox(List<IntPtr> windows, SandboxBounds bounds, out IntPtr movedHwnd)
            {
                movedHwnd = IntPtr.Zero;
                if (windows == null || windows.Count == 0 || bounds == null || _knownConfinedHwnds.Count == 0)
                {
                    return 0;
                }

                bool leftDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_LBUTTON) & 0x8000) != 0;
                uint idleMs = uint.MaxValue;
                Win32Native.LASTINPUTINFO lii = new Win32Native.LASTINPUTINFO();
                lii.cbSize = (uint)Marshal.SizeOf(typeof(Win32Native.LASTINPUTINFO));
                if (Win32Native.GetLastInputInfo(ref lii))
                {
                    idleMs = unchecked(Win32Native.GetTickCount() - lii.dwTime);
                }

                bool recentPhysical = leftDown || idleMs <= 1350;
                bool recentShellSwitch = _lastShellSwitchUtc != DateTime.MinValue
                    && (DateTime.UtcNow - _lastShellSwitchUtc).TotalMilliseconds < 2500;
                if (!recentPhysical && !recentShellSwitch)
                {
                    return 0;
                }

                Win32Native.POINT cursorPt;
                bool hasCursor = Win32Native.GetCursorPos(out cursorPt);
                IntPtr topAtCursor = IntPtr.Zero;
                if (hasCursor)
                {
                    IntPtr rawHit = Win32Native.WindowFromPoint(cursorPt);
                    if (rawHit != IntPtr.Zero)
                    {
                        IntPtr rootHit = Win32Native.GetAncestor(rawHit, Win32Native.GA_ROOT);
                        topAtCursor = rootHit != IntPtr.Zero ? rootHit : rawHit;
                    }
                }
                IntPtr fgHwnd = Win32Native.GetForegroundWindow();
                List<ScreenInfo> screens = DisplayTopology.GetScreens();

                bool sawDragging = false;
                for (int i = 0; i < windows.Count; i++)
                {
                    IntPtr hWnd = windows[i];
                    if (!Win32Native.IsWindow(hWnd) || Win32Native.IsIconic(hWnd))
                    {
                        continue;
                    }
                    long key = hWnd.ToInt64();
                    if (!_knownConfinedHwnds.Contains(key))
                    {
                        continue;
                    }

                    Win32Native.RECT rect;
                    if (!Win32Native.GetWindowRect(hWnd, out rect))
                    {
                        continue;
                    }

                    int probeX = rect.Left + 8;
                    int probeY = rect.Top + 8;
                    bool insideSandbox = probeX >= bounds.X && probeX < (bounds.X + bounds.Width)
                        && probeY >= bounds.Y && probeY < (bounds.Y + bounds.Height);
                    if (insideSandbox)
                    {
                        continue;
                    }

                    bool cursorNearWindow = hasCursor
                        && cursorPt.X >= (rect.Left - 36) && cursorPt.X <= (rect.Right + 36)
                        && cursorPt.Y >= (rect.Top - 36) && cursorPt.Y <= (rect.Bottom + 36);
                    bool userOwnsTargetUnderCursor = cursorNearWindow && (topAtCursor == hWnd || fgHwnd == hWnd);
                    bool onPhysical = IntersectsPhysicalScreen(rect, screens);

                    if (leftDown && (userOwnsTargetUnderCursor || recentShellSwitch))
                    {
                        sawDragging = true;
                    }
                    else if (onPhysical && ((recentPhysical && userOwnsTargetUnderCursor) || recentShellSwitch))
                    {
                        movedHwnd = hWnd;
                        return 2;
                    }
                }

                return sawDragging ? 1 : 0;
            }

            public void RecordConfinedWindows(List<IntPtr> windows, SandboxBounds bounds)
            {
                if (windows == null || bounds == null)
                {
                    return;
                }
                for (int i = 0; i < windows.Count; i++)
                {
                    IntPtr hWnd = windows[i];
                    if (!Win32Native.IsWindow(hWnd))
                    {
                        continue;
                    }
                    Win32Native.RECT rect;
                    if (!Win32Native.GetWindowRect(hWnd, out rect))
                    {
                        continue;
                    }
                    int probeX = rect.Left + 8;
                    int probeY = rect.Top + 8;
                    bool insideSandbox = probeX >= bounds.X && probeX < (bounds.X + bounds.Width)
                        && probeY >= bounds.Y && probeY < (bounds.Y + bounds.Height);
                    if (insideSandbox)
                    {
                        _knownConfinedHwnds.Add(hWnd.ToInt64());
                    }
                }
            }

            public IntPtr DetectRecallWindow(List<IntPtr> windows, int primaryPid, out IntPtr suppressedSelfActivationHwnd)
            {
                suppressedSelfActivationHwnd = IntPtr.Zero;
                if (windows == null || windows.Count == 0)
                {
                    return IntPtr.Zero;
                }

                bool inGrace = IsInGracePeriod();
                bool shieldActive = IpcPaths.IsActionShieldActive(primaryPid);
                IntPtr foreground = Win32Native.GetForegroundWindow();

                for (int i = 0; i < windows.Count; i++)
                {
                    IntPtr hWnd = windows[i];
                    if (!Win32Native.IsWindow(hWnd))
                    {
                        continue;
                    }

                    long key = hWnd.ToInt64();
                    bool wasForeground;
                    bool hadFg = _prevForeground.TryGetValue(key, out wasForeground);
                    bool isForeground = foreground == hWnd;

                    if (isForeground)
                    {
                        bool isRisingEdge = hadFg && _hasSeenNonTargetForeground && !wasForeground;
                        bool genuineRecall = !inGrace && IsGenuineUserRecallGesture();
                        if (isRisingEdge && genuineRecall)
                        {
                            return hWnd;
                        }
                        if (inGrace || shieldActive || !genuineRecall)
                        {
                            suppressedSelfActivationHwnd = hWnd;
                            return IntPtr.Zero;
                        }
                    }

                    bool wasIconic;
                    bool hadIconic = _prevIconic.TryGetValue(key, out wasIconic);
                    bool isIconic = Win32Native.IsIconic(hWnd);
                    if (!inGrace && !shieldActive && hadIconic && !wasIconic && isIconic && IsGenuineUserRecallGesture())
                    {
                        return hWnd;
                    }
                }

                return IntPtr.Zero;
            }

            public void UpdateSnapshot(List<IntPtr> windows)
            {
                IntPtr foreground = Win32Native.GetForegroundWindow();
                bool foregroundIsTarget = false;
                HashSet<long> activeKeys = new HashSet<long>();

                for (int i = 0; i < windows.Count; i++)
                {
                    IntPtr hWnd = windows[i];
                    if (!Win32Native.IsWindow(hWnd))
                    {
                        continue;
                    }

                    long key = hWnd.ToInt64();
                    activeKeys.Add(key);
                    bool isForeground = foreground == hWnd;
                    if (isForeground)
                    {
                        foregroundIsTarget = true;
                    }
                    _prevForeground[key] = isForeground;
                    _prevIconic[key] = Win32Native.IsIconic(hWnd);
                }

                if (foreground != IntPtr.Zero && !foregroundIsTarget)
                {
                    if (windows.Count > 0)
                    {
                        _hasSeenNonTargetForeground = true;
                    }
                    if (IsTaskbarOrSwitcherWindow(foreground))
                    {
                        _lastShellSwitchUtc = DateTime.UtcNow;
                    }
                    else if (Win32Native.IsWindow(foreground) && Win32Native.IsWindowVisible(foreground) && !Win32Native.IsIconic(foreground))
                    {
                        _lastUserForegroundHwnd = foreground;
                    }
                }

                PruneClosedWindows(activeKeys);
            }

            private static bool IsTaskbarOrSwitcherWindow(IntPtr hWnd)
            {
                if (hWnd == IntPtr.Zero || !Win32Native.IsWindow(hWnd))
                {
                    return false;
                }

                string cls = Win32Native.GetWindowClassName(hWnd);
                if (string.Equals(cls, "Shell_TrayWnd", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(cls, "Shell_SecondaryTrayWnd", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(cls, "MSTaskSwWClass", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(cls, "MSTaskListWClass", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(cls, "MultitaskingViewFrame", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(cls, "TaskListThumbnailWnd", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(cls, "XamlExplorerHostIslandWindow", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(cls, "Windows.UI.Core.CoreWindow", StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }

                // Fallback for future Win11 shell islands hosted by explorer.exe (excluding desktop & File Explorer)
                if (string.Equals(cls, "Progman", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(cls, "WorkerW", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(cls, "CabinetWClass", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(cls, "ExploreWClass", StringComparison.OrdinalIgnoreCase))
                {
                    return false;
                }

                uint pid;
                Win32Native.GetWindowThreadProcessId(hWnd, out pid);
                if (pid > 0)
                {
                    try
                    {
                        using (Process proc = Process.GetProcessById((int)pid))
                        {
                            if (string.Equals(proc.ProcessName, "explorer", StringComparison.OrdinalIgnoreCase)
                                || string.Equals(proc.ProcessName, "quiet-cursor", StringComparison.OrdinalIgnoreCase))
                            {
                                return true;
                            }
                        }
                    }
                    catch
                    {
                    }
                }

                return false;
            }

            private void ResetEdgeState()
            {
                _prevForeground.Clear();
                _prevIconic.Clear();
                _knownConfinedHwnds.Clear();
                _hasSeenNonTargetForeground = false;
            }

            private void PruneClosedWindows(HashSet<long> activeKeys)
            {
                List<long> staleKeys = null;
                foreach (long key in _prevForeground.Keys)
                {
                    if (!activeKeys.Contains(key))
                    {
                        if (staleKeys == null)
                        {
                            staleKeys = new List<long>();
                        }
                        staleKeys.Add(key);
                    }
                }

                if (staleKeys == null)
                {
                    return;
                }

                for (int i = 0; i < staleKeys.Count; i++)
                {
                    _prevForeground.Remove(staleKeys[i]);
                    _prevIconic.Remove(staleKeys[i]);
                }
            }
        }

        public static bool MoveWindowInto(IntPtr hWnd, SandboxBounds bounds, out int lastError)
        {
            lastError = 0;
            if (bounds == null || hWnd == IntPtr.Zero || !Win32Native.IsWindow(hWnd))
            {
                return false;
            }

            bool changed = ResetWindowPlacementIfNeeded(hWnd, bounds, out lastError);
            if (lastError == Win32Native.ERROR_ACCESS_DENIED)
            {
                return false;
            }

            int posErr;
            bool moved = ApplyWindowPosition(hWnd, bounds, out posErr);
            if (posErr == Win32Native.ERROR_ACCESS_DENIED)
            {
                lastError = Win32Native.ERROR_ACCESS_DENIED;
                return changed;
            }

            return changed || moved;
        }

        private static int GetMaxWindowWidth(SandboxBounds bounds)
        {
            return Math.Max(MinWindowDim, bounds.Width - SandboxPad * 2);
        }

        private static int GetMaxWindowHeight(SandboxBounds bounds)
        {
            return Math.Max(MinWindowDim, bounds.Height - SandboxPad * 2);
        }

        private static bool ResetWindowPlacementIfNeeded(IntPtr hWnd, SandboxBounds bounds, out int lastError)
        {
            lastError = 0;
            Win32Native.WINDOWPLACEMENT placement = new Win32Native.WINDOWPLACEMENT();
            placement.length = Marshal.SizeOf(typeof(Win32Native.WINDOWPLACEMENT));
            if (!Win32Native.GetWindowPlacement(hWnd, ref placement))
            {
                return false;
            }

            bool needsStateReset = placement.showCmd == Win32Native.SW_SHOWMAXIMIZED
                || placement.showCmd == Win32Native.SW_SHOWMINIMIZED
                || Win32Native.IsIconic(hWnd)
                || Win32Native.IsZoomed(hWnd);
            if (!needsStateReset)
            {
                return false;
            }

            int maxW = GetMaxWindowWidth(bounds);
            int maxH = GetMaxWindowHeight(bounds);
            int normW = placement.rcNormalPosition.Width;
            int normH = placement.rcNormalPosition.Height;
            int targetW = Math.Min(Math.Max(MinWindowDim, normW > 0 ? normW : maxW), maxW);
            int targetH = Math.Min(Math.Max(MinWindowDim, normH > 0 ? normH : maxH), maxH);
            int targetX = bounds.X + SandboxPad;
            int targetY = bounds.Y + SandboxPad;

            placement.showCmd = Win32Native.SW_SHOWNOACTIVATE;
            placement.rcNormalPosition.Left = targetX;
            placement.rcNormalPosition.Top = targetY;
            placement.rcNormalPosition.Right = targetX + targetW;
            placement.rcNormalPosition.Bottom = targetY + targetH;

            if (!Win32Native.SetWindowPlacement(hWnd, ref placement))
            {
                if (Marshal.GetLastWin32Error() == Win32Native.ERROR_ACCESS_DENIED)
                {
                    lastError = Win32Native.ERROR_ACCESS_DENIED;
                }
                return false;
            }

            return true;
        }

        private static bool ApplyWindowPosition(IntPtr hWnd, SandboxBounds bounds, out int lastError)
        {
            lastError = 0;
            Win32Native.RECT rect;
            if (!Win32Native.GetWindowRect(hWnd, out rect))
            {
                return false;
            }

            int maxW = GetMaxWindowWidth(bounds);
            int maxH = GetMaxWindowHeight(bounds);
            int curW = rect.Width;
            int curH = rect.Height;
            int newW = Math.Min(Math.Max(MinWindowDim, curW), maxW);
            int newH = Math.Min(Math.Max(MinWindowDim, curH), maxH);

            int probeX = rect.Left + 8;
            int probeY = rect.Top + 8;
            bool insideBounds = probeX >= bounds.X && probeX < (bounds.X + bounds.Width)
                && probeY >= bounds.Y && probeY < (bounds.Y + bounds.Height);
            bool sizeWithinLimit = curW <= maxW && curH <= maxH;
            if (insideBounds && sizeWithinLimit)
            {
                return false;
            }

            uint flags = Win32Native.SWP_NOACTIVATE
                | Win32Native.SWP_NOZORDER
                | Win32Native.SWP_NOOWNERZORDER
                | Win32Native.SWP_NOSENDCHANGING
                | Win32Native.SWP_ASYNCWINDOWPOS;

            if (!Win32Native.SetWindowPos(hWnd, IntPtr.Zero, bounds.X + SandboxPad, bounds.Y + SandboxPad, newW, newH, flags))
            {
                if (Marshal.GetLastWin32Error() == Win32Native.ERROR_ACCESS_DENIED)
                {
                    lastError = Win32Native.ERROR_ACCESS_DENIED;
                }
                return false;
            }

            return true;
        }

        public static string NormalizeTargetForResolve(string target)
        {
            if (string.IsNullOrWhiteSpace(target))
            {
                return string.Empty;
            }

            string trimmed = target.Trim();
            if (trimmed.StartsWith("wid:", StringComparison.OrdinalIgnoreCase))
            {
                return "hwnd:" + trimmed.Substring(4).Trim();
            }
            if (trimmed.IndexOf(',') >= 0)
            {
                string[] parts = trimmed.Split(',');
                for (int i = 0; i < parts.Length; i++)
                {
                    string part = parts[i].Trim();
                    if (part.StartsWith("wid:", StringComparison.OrdinalIgnoreCase))
                    {
                        parts[i] = "hwnd:" + part.Substring(4).Trim();
                    }
                }
                return string.Join(",", parts);
            }
            return trimmed;
        }

        public static long ExtractExplicitWid(string target)
        {
            if (string.IsNullOrWhiteSpace(target))
            {
                return 0;
            }

            string trimmed = target.Trim();
            if (trimmed.StartsWith("wid:", StringComparison.OrdinalIgnoreCase))
            {
                long widVal;
                if (long.TryParse(trimmed.Substring(4).Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out widVal) && widVal > 0)
                {
                    return widVal;
                }
                return 0;
            }
            if (trimmed.StartsWith("hwnd:", StringComparison.OrdinalIgnoreCase))
            {
                long hwndVal;
                string firstToken = trimmed.Substring(5).Split(',')[0].Trim();
                if (long.TryParse(firstToken, NumberStyles.Integer, CultureInfo.InvariantCulture, out hwndVal) && hwndVal > 0)
                {
                    return hwndVal;
                }
                return 0;
            }

            long numericVal;
            if (long.TryParse(trimmed, NumberStyles.Integer, CultureInfo.InvariantCulture, out numericVal)
                && numericVal >= 65536L
                && Win32Native.IsWindow(new IntPtr(numericVal)))
            {
                return numericVal;
            }
            return 0;
        }

        public static void ClearPauseMarkersForTarget(string rawTarget, TargetResolution res)
        {
            long explicitWid = ExtractExplicitWid(rawTarget);
            int primaryPid = res != null ? res.PrimaryPid : 0;

            InspectAndClearPauseKey(rawTarget);
            string normalized = NormalizeTargetForResolve(rawTarget);
            if (!string.Equals(normalized, rawTarget, StringComparison.Ordinal))
            {
                InspectAndClearPauseKey(normalized);
            }
            if (primaryPid > 0)
            {
                InspectAndClearPauseKey(primaryPid.ToString(CultureInfo.InvariantCulture));
            }
            if (explicitWid > 0)
            {
                InspectAndClearPauseKey("wid_" + explicitWid.ToString(CultureInfo.InvariantCulture));
            }

            if (res != null)
            {
                for (int i = 0; i < res.MatchedPids.Count; i++)
                {
                    int pid = res.MatchedPids[i];
                    if (pid > 0)
                    {
                        InspectAndClearPauseKey(pid.ToString(CultureInfo.InvariantCulture));
                    }
                }
                for (int i = 0; i < res.Windows.Count; i++)
                {
                    long wid = res.Windows[i].ToInt64();
                    if (wid > 0)
                    {
                        InspectAndClearPauseKey("wid_" + wid.ToString(CultureInfo.InvariantCulture));
                    }
                }
            }

            IpcPaths.ClearPauseMarkers(rawTarget, primaryPid, explicitWid);
        }

        public static ConfineResult ConfineTarget(string target, SandboxBounds bounds)
        {
            string resolvedTarget = NormalizeTargetForResolve(target);
            TargetResolution res = WindowInspector.ResolveTarget(resolvedTarget, true);
            bool hasTargetMatch = res.MatchedPids.Count > 0 || res.Windows.Count > 0;
            int movedCount = 0;
            int lastError = 0;

            for (int i = 0; i < res.Windows.Count; i++)
            {
                int winErr;
                if (MoveWindowInto(res.Windows[i], bounds, out winErr))
                {
                    movedCount++;
                }
                if (winErr == Win32Native.ERROR_ACCESS_DENIED)
                {
                    lastError = Win32Native.ERROR_ACCESS_DENIED;
                }
            }

            if (hasTargetMatch && lastError != Win32Native.ERROR_ACCESS_DENIED)
            {
                ConfineOwnedPopups(res, bounds, null);
                ClearPauseMarkersForTarget(target, res);
            }

            return new ConfineResult(res.PrimaryPid, movedCount, lastError, hasTargetMatch);
        }

        public static void ConfineOwnedPopups(TargetResolution res, SandboxBounds bounds, HashSet<long> sandboxHiddenPopups)
        {
            if (res == null || bounds == null)
            {
                return;
            }

            HashSet<long> ownerHwnds;
            HashSet<int> ownerPids;
            CollectOwnerSets(res, out ownerHwnds, out ownerPids);

            List<IntPtr> popups = WindowInspector.GetOwnedPopupWindows(ownerHwnds, ownerPids);
            if (popups.Count == 0)
            {
                return;
            }

            List<ScreenInfo> physicalScreens = DisplayTopology.GetScreens();
            for (int i = 0; i < popups.Count; i++)
            {
                IntPtr popupHwnd = popups[i];
                if (!Win32Native.IsWindow(popupHwnd))
                {
                    continue;
                }

                uint popupFlags = Win32Native.SWP_NOSIZE
                    | Win32Native.SWP_NOZORDER
                    | Win32Native.SWP_NOACTIVATE
                    | Win32Native.SWP_NOOWNERZORDER
                    | Win32Native.SWP_NOSENDCHANGING
                    | Win32Native.SWP_ASYNCWINDOWPOS;
                bool moved = Win32Native.SetWindowPos(
                    popupHwnd,
                    IntPtr.Zero,
                    bounds.X + SandboxPad,
                    bounds.Y + SandboxPad,
                    0,
                    0,
                    popupFlags);
                if (!moved && Marshal.GetLastWin32Error() == Win32Native.ERROR_ACCESS_DENIED)
                {
                    continue;
                }

                Win32Native.RECT rect;
                if (!Win32Native.GetWindowRect(popupHwnd, out rect))
                {
                    continue;
                }

                if (moved && IntersectsPhysicalScreen(rect, physicalScreens))
                {
                    WaitForAsyncWindowMove(popupHwnd);
                    if (!Win32Native.GetWindowRect(popupHwnd, out rect))
                    {
                        continue;
                    }
                }

                if (IntersectsPhysicalScreen(rect, physicalScreens))
                {
                    Win32Native.ShowWindowAsync(popupHwnd, Win32Native.SW_HIDE);
                    long popupKey = popupHwnd.ToInt64();
                    if (sandboxHiddenPopups != null)
                    {
                        sandboxHiddenPopups.Add(popupKey);
                    }
                    IpcPaths.RecordHiddenPopup(popupKey);
                }
            }
        }

        public static int WatchDisplay(string target, SandboxBounds bounds, double intervalSec)
        {
            double clampedSec = intervalSec > 0 ? intervalSec : 0.5;
            int sleepMs = Math.Max(50, (int)(clampedSec * 1000.0));
            string resolvedTarget = NormalizeTargetForResolve(target);

            HashSet<long> trackedHwnds = new HashSet<long>();
            HashSet<int> trackedPids = new HashSet<int>();
            HashSet<long> sandboxHiddenPopups = new HashSet<long>();
            WatchEdgeTracker edgeTracker = new WatchEdgeTracker();

            while (true)
            {
                TargetResolution res = WindowInspector.ResolveTarget(resolvedTarget, true);
                CollectTrackedTargets(res, trackedHwnds, trackedPids);

                if (IsTargetOrWindowPaused(target, resolvedTarget, res))
                {
                    RestoreSandboxHiddenPopups(res, sandboxHiddenPopups);
                    edgeTracker.MarkPaused();
                }
                else
                {
                    HandleUnpausedWatchTick(target, resolvedTarget, bounds, res, edgeTracker, sandboxHiddenPopups);
                }

                bool anyValidWindow = HasAnyValidWindow(trackedHwnds);
                bool anyAliveProcess = HasAnyAliveProcess(resolvedTarget, res.IsExplicitHwndTarget, trackedPids);
                if (!anyAliveProcess && !anyValidWindow)
                {
                    return 0;
                }

                bool shieldActive = IpcPaths.IsActionShieldActive(res.PrimaryPid);
                int effectiveSleepMs = shieldActive ? Math.Min(sleepMs, 35) : sleepMs;
                Thread.Sleep(effectiveSleepMs);
            }
        }

        public static void RestoreToMain(string target, out int primaryPid, out int restoredCount, out int lastError)
        {
            RestoreToMain(target, null, out primaryPid, out restoredCount, out lastError);
        }

        public static void RestoreToMain(
            string target,
            HashSet<long> sandboxHiddenPopups,
            out int primaryPid,
            out int restoredCount,
            out int lastError)
        {
            ScreenInfo main = DisplayTopology.GetMainScreen(DisplayTopology.GetScreens());
            string resolvedTarget = NormalizeTargetForResolve(target);
            TargetResolution res = WindowInspector.ResolveTarget(resolvedTarget, true, true);
            primaryPid = res.PrimaryPid;
            restoredCount = 0;
            lastError = 0;

            uint flags = BuildRestoreWindowFlags();
            IntPtr restoredIconicHwnd = IntPtr.Zero;

            for (int i = 0; i < res.Windows.Count; i++)
            {
                IntPtr hWnd = res.Windows[i];
                if (restoredIconicHwnd == IntPtr.Zero && Win32Native.IsWindow(hWnd) && Win32Native.IsIconic(hWnd))
                {
                    restoredIconicHwnd = hWnd;
                }
                RestoreSingleWindowToMain(hWnd, main, flags, ref restoredCount, ref lastError);
            }

            if (restoredIconicHwnd != IntPtr.Zero)
            {
                WaitForAsyncWindowMove(restoredIconicHwnd);
            }

            List<long> cleanedOrRestoredHwnds;
            List<IntPtr> popupsToRestore = CollectPopupsForRestore(res, sandboxHiddenPopups, out cleanedOrRestoredHwnds);
            for (int i = 0; i < popupsToRestore.Count; i++)
            {
                RestoreSingleWindowToMain(popupsToRestore[i], main, flags, ref restoredCount, ref lastError);
            }

            if (cleanedOrRestoredHwnds.Count > 0)
            {
                IpcPaths.RemoveHiddenPopups(cleanedOrRestoredHwnds);
            }

            if (sandboxHiddenPopups != null)
            {
                sandboxHiddenPopups.Clear();
            }
        }

        public static void HideTarget(string target, out int primaryPid, out int hiddenCount)
        {
            string resolvedTarget = NormalizeTargetForResolve(target);
            TargetResolution res = WindowInspector.ResolveTarget(resolvedTarget, true);
            primaryPid = res.PrimaryPid;
            hiddenCount = 0;

            for (int i = 0; i < res.Windows.Count; i++)
            {
                IntPtr hWnd = res.Windows[i];
                if (!Win32Native.IsWindow(hWnd))
                {
                    continue;
                }
                if (Win32Native.ShowWindowAsync(hWnd, Win32Native.SW_HIDE))
                {
                    hiddenCount++;
                }
            }
        }

        private static void SuppressSelfActivation(IntPtr targetHwnd, IntPtr lastUserHwnd, SandboxBounds bounds)
        {
            if (targetHwnd == IntPtr.Zero || !Win32Native.IsWindow(targetHwnd))
            {
                return;
            }

            // 1. Return foreground focus to the user's previous active window via AttachThreadInput
            //    (with a 30ms WM_NULL liveness probe to prevent deadlock if target window hangs)
            if (lastUserHwnd != IntPtr.Zero
                && lastUserHwnd != targetHwnd
                && Win32Native.IsWindow(lastUserHwnd)
                && Win32Native.IsWindowVisible(lastUserHwnd)
                && !Win32Native.IsIconic(lastUserHwnd))
            {
                IntPtr fgHwnd = Win32Native.GetForegroundWindow();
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
                    : IntPtr.Zero;
                if (alive != IntPtr.Zero)
                {
                    uint curTid = Win32Native.GetCurrentThreadId();
                    uint fgPid;
                    uint fgTid = Win32Native.GetWindowThreadProcessId(fgHwnd, out fgPid);
                    bool attached = false;
                    if (fgTid != 0 && fgTid != curTid)
                    {
                        attached = Win32Native.AttachThreadInput(curTid, fgTid, true);
                    }
                    try
                    {
                        Win32Native.SetForegroundWindow(lastUserHwnd);
                    }
                    finally
                    {
                        if (attached)
                        {
                            Win32Native.AttachThreadInput(curTid, fgTid, false);
                        }
                    }
                }
            }

            // 2. Push the self-activated window to the bottom of the Z-order without activating it
            Win32Native.SetWindowPos(
                targetHwnd,
                Win32Native.HWND_BOTTOM,
                0,
                0,
                0,
                0,
                Win32Native.SWP_NOMOVE | Win32Native.SWP_NOSIZE | Win32Native.SWP_NOACTIVATE | Win32Native.SWP_ASYNCWINDOWPOS);

            // 3. Stop orange taskbar flashing caused by blocked foreground activation
            Win32Native.FLASHWINFO fwi = new Win32Native.FLASHWINFO();
            fwi.cbSize = (uint)Marshal.SizeOf(typeof(Win32Native.FLASHWINFO));
            fwi.hwnd = targetHwnd;
            fwi.dwFlags = Win32Native.FLASHW_STOP;
            fwi.uCount = 0;
            fwi.dwTimeout = 0;
            Win32Native.FlashWindowEx(ref fwi);

            int moveErr;
            MoveWindowInto(targetHwnd, bounds, out moveErr);
        }

        private static void HandleUnpausedWatchTick(
            string rawTarget,
            string resolvedTarget,
            SandboxBounds bounds,
            TargetResolution res,
            WatchEdgeTracker edgeTracker,
            HashSet<long> sandboxHiddenPopups)
        {
            edgeTracker.OnUnpausedTick(res.Windows.Count);

            if (!edgeTracker.IsInGracePeriod())
            {
                IntPtr userMovedHwnd;
                int moveState = edgeTracker.DetectUserManualMoveOutOfSandbox(res.Windows, bounds, out userMovedHwnd);
                if (moveState == 1)
                {
                    // User is actively dragging the window out with the physical mouse -> yield without tug-of-war
                    return;
                }
                if (moveState == 2 && userMovedHwnd != IntPtr.Zero)
                {
                    int dragPid = res.PrimaryPid > 0 ? res.PrimaryPid : GetWindowProcessId(userMovedHwnd);
                    long dragWid = userMovedHwnd.ToInt64();
                    IpcPaths.WritePauseMarker(rawTarget, dragPid, dragWid, "user_drag_recall");
                    RestoreSandboxHiddenPopups(res, sandboxHiddenPopups);
                    NotifyPipRecalledAsync(dragPid, dragWid);
                    edgeTracker.MarkPaused();
                    return;
                }
            }

            IntPtr suppressedHwnd;
            IntPtr recalledHwnd = edgeTracker.DetectRecallWindow(res.Windows, res.PrimaryPid, out suppressedHwnd);
            if (suppressedHwnd != IntPtr.Zero)
            {
                SuppressSelfActivation(suppressedHwnd, edgeTracker.LastUserForegroundHwnd, bounds);
            }
            if (recalledHwnd != IntPtr.Zero)
            {
                int notifyPid = res.PrimaryPid > 0 ? res.PrimaryPid : GetWindowProcessId(recalledHwnd);
                long wid = recalledHwnd.ToInt64();
                IpcPaths.WritePauseMarker(rawTarget, notifyPid, wid, "taskbar_recall");

                int restoredPid;
                int restoredCount;
                int restoreErr;
                RestoreToMain(resolvedTarget, sandboxHiddenPopups, out restoredPid, out restoredCount, out restoreErr);
                if (notifyPid <= 0)
                {
                    notifyPid = restoredPid;
                }

                NotifyPipRecalledAsync(notifyPid, wid);
                edgeTracker.MarkPaused();
                return;
            }

            for (int i = 0; i < res.Windows.Count; i++)
            {
                int winErr;
                MoveWindowInto(res.Windows[i], bounds, out winErr);
            }

            edgeTracker.RecordConfinedWindows(res.Windows, bounds);
            ConfineOwnedPopups(res, bounds, sandboxHiddenPopups);
            edgeTracker.UpdateSnapshot(res.Windows);
        }

        private static void CollectOwnerSets(TargetResolution res, out HashSet<long> ownerHwnds, out HashSet<int> ownerPids)
        {
            ownerHwnds = new HashSet<long>();
            ownerPids = new HashSet<int>();
            if (res == null)
            {
                return;
            }

            for (int i = 0; i < res.Windows.Count; i++)
            {
                long wid = res.Windows[i].ToInt64();
                if (wid > 0)
                {
                    ownerHwnds.Add(wid);
                }
            }
            for (int i = 0; i < res.ExplicitHwnds.Count; i++)
            {
                long wid = res.ExplicitHwnds[i].ToInt64();
                if (wid > 0)
                {
                    ownerHwnds.Add(wid);
                }
            }
            if (res.PrimaryPid > 0)
            {
                ownerPids.Add(res.PrimaryPid);
            }
            for (int i = 0; i < res.MatchedPids.Count; i++)
            {
                if (res.MatchedPids[i] > 0)
                {
                    ownerPids.Add(res.MatchedPids[i]);
                }
            }
        }

        private static bool IntersectsPhysicalScreen(Win32Native.RECT rect, List<ScreenInfo> screens)
        {
            if (screens == null || rect.Right <= rect.Left || rect.Bottom <= rect.Top)
            {
                return false;
            }

            for (int i = 0; i < screens.Count; i++)
            {
                ScreenInfo s = screens[i];
                if (s.IsVirtual || s.W <= 0 || s.H <= 0)
                {
                    continue;
                }

                int sRight = s.X + s.W;
                int sBottom = s.Y + s.H;
                if (rect.Left < sRight && rect.Right > s.X && rect.Top < sBottom && rect.Bottom > s.Y)
                {
                    return true;
                }
            }
            return false;
        }

        private static void WaitForAsyncWindowMove(IntPtr hWnd)
        {
            IntPtr dummy;
            Win32Native.SendMessageTimeoutW(
                hWnd,
                0,
                IntPtr.Zero,
                IntPtr.Zero,
                Win32Native.SMTO_ABORTIFHUNG,
                60,
                out dummy);
            Thread.Sleep(25);
        }

        private static uint BuildRestoreWindowFlags()
        {
            return Win32Native.SWP_NOSIZE
                | Win32Native.SWP_NOACTIVATE
                | Win32Native.SWP_NOZORDER
                | Win32Native.SWP_NOOWNERZORDER
                | Win32Native.SWP_NOSENDCHANGING
                | Win32Native.SWP_ASYNCWINDOWPOS
                | Win32Native.SWP_SHOWWINDOW;
        }

        private sealed class HiddenPopupRestorePlan
        {
            public readonly List<IntPtr> PopupsToRestore = new List<IntPtr>();
            public readonly HashSet<long> SeenPopups = new HashSet<long>();
            public readonly List<long> CleanedHwnds = new List<long>();
        }

        private static bool IsPopupOwnedByTarget(
            IntPtr popupHwnd,
            HashSet<long> ownerHwnds,
            HashSet<int> ownerPids)
        {
            IntPtr owner = Win32Native.GetWindow(popupHwnd, Win32Native.GW_OWNER);
            if (owner != IntPtr.Zero && ownerHwnds.Contains(owner.ToInt64()))
            {
                return true;
            }

            int popupPid = GetWindowProcessId(popupHwnd);
            return popupPid > 0 && ownerPids.Contains(popupPid);
        }

        private static HiddenPopupRestorePlan CollectSandboxHiddenPopups(
            TargetResolution res,
            HashSet<long> sandboxHiddenPopups)
        {
            HiddenPopupRestorePlan plan = new HiddenPopupRestorePlan();

            if (sandboxHiddenPopups != null && sandboxHiddenPopups.Count > 0)
            {
                foreach (long wid in sandboxHiddenPopups)
                {
                    if (wid <= 0)
                    {
                        continue;
                    }
                    IntPtr popupHwnd = new IntPtr(wid);
                    if (!Win32Native.IsWindow(popupHwnd))
                    {
                        plan.CleanedHwnds.Add(wid);
                        continue;
                    }
                    Win32Native.ShowWindowAsync(popupHwnd, Win32Native.SW_SHOWNOACTIVATE);
                    plan.CleanedHwnds.Add(wid);
                    if (plan.SeenPopups.Add(wid))
                    {
                        plan.PopupsToRestore.Add(popupHwnd);
                    }
                }
            }

            HashSet<long> persisted = IpcPaths.ReadHiddenPopups();
            if (persisted.Count > 0)
            {
                HashSet<long> ownerHwnds;
                HashSet<int> ownerPids;
                CollectOwnerSets(res, out ownerHwnds, out ownerPids);

                foreach (long wid in persisted)
                {
                    if (wid == 0)
                    {
                        continue;
                    }
                    IntPtr popupHwnd = new IntPtr(wid);
                    if (!Win32Native.IsWindow(popupHwnd))
                    {
                        plan.CleanedHwnds.Add(wid);
                        continue;
                    }
                    if (plan.SeenPopups.Contains(wid))
                    {
                        plan.CleanedHwnds.Add(wid);
                        continue;
                    }
                    if (IsPopupOwnedByTarget(popupHwnd, ownerHwnds, ownerPids))
                    {
                        Win32Native.ShowWindowAsync(popupHwnd, Win32Native.SW_SHOWNOACTIVATE);
                        plan.CleanedHwnds.Add(wid);
                        if (plan.SeenPopups.Add(wid))
                        {
                            plan.PopupsToRestore.Add(popupHwnd);
                        }
                    }
                }
            }

            return plan;
        }

        private static List<IntPtr> CollectPopupsForRestore(
            TargetResolution res,
            HashSet<long> sandboxHiddenPopups,
            out List<long> cleanedHwnds)
        {
            HiddenPopupRestorePlan plan = CollectSandboxHiddenPopups(res, sandboxHiddenPopups);
            cleanedHwnds = plan.CleanedHwnds;

            HashSet<long> ownerHwnds;
            HashSet<int> ownerPids;
            CollectOwnerSets(res, out ownerHwnds, out ownerPids);
            List<IntPtr> visiblePopups = WindowInspector.GetOwnedPopupWindows(ownerHwnds, ownerPids);
            for (int i = 0; i < visiblePopups.Count; i++)
            {
                IntPtr popupHwnd = visiblePopups[i];
                long wid = popupHwnd.ToInt64();
                if (wid > 0 && Win32Native.IsWindow(popupHwnd) && plan.SeenPopups.Add(wid))
                {
                    plan.PopupsToRestore.Add(popupHwnd);
                }
            }

            return plan.PopupsToRestore;
        }

        private static void RestoreSandboxHiddenPopups(TargetResolution res, HashSet<long> sandboxHiddenPopups)
        {
            HiddenPopupRestorePlan plan = CollectSandboxHiddenPopups(res, sandboxHiddenPopups);
            if (plan.PopupsToRestore.Count > 0)
            {
                ScreenInfo main = DisplayTopology.GetMainScreen(DisplayTopology.GetScreens());
                uint flags = BuildRestoreWindowFlags();
                int restoredCount = 0;
                int lastError = 0;

                for (int i = 0; i < plan.PopupsToRestore.Count; i++)
                {
                    RestoreSingleWindowToMain(plan.PopupsToRestore[i], main, flags, ref restoredCount, ref lastError);
                }
            }

            if (plan.CleanedHwnds.Count > 0)
            {
                IpcPaths.RemoveHiddenPopups(plan.CleanedHwnds);
            }

            if (sandboxHiddenPopups != null)
            {
                sandboxHiddenPopups.Clear();
            }
        }

        private static void RestoreSingleWindowToMain(
            IntPtr hWnd,
            ScreenInfo main,
            uint flags,
            ref int restoredCount,
            ref int lastError)
        {
            if (!Win32Native.IsWindow(hWnd))
            {
                return;
            }

            int destX;
            int destY;
            ComputeCenteredMainPosition(hWnd, main, restoredCount, out destX, out destY);

            if (Win32Native.IsIconic(hWnd))
            {
                UpdateIconicNormalPosition(hWnd, destX, destY);
                Win32Native.ShowWindowAsync(hWnd, Win32Native.SW_SHOWNOACTIVATE);
            }

            if (Win32Native.SetWindowPos(hWnd, IntPtr.Zero, destX, destY, 0, 0, flags))
            {
                restoredCount++;
                return;
            }

            int err = Marshal.GetLastWin32Error();
            if (err == Win32Native.ERROR_ACCESS_DENIED)
            {
                lastError = Win32Native.ERROR_ACCESS_DENIED;
            }
        }

        private static void CollectTrackedTargets(TargetResolution res, HashSet<long> trackedHwnds, HashSet<int> trackedPids)
        {
            for (int i = 0; i < res.ExplicitHwnds.Count; i++)
            {
                trackedHwnds.Add(res.ExplicitHwnds[i].ToInt64());
            }
            for (int i = 0; i < res.Windows.Count; i++)
            {
                trackedHwnds.Add(res.Windows[i].ToInt64());
            }
            for (int i = 0; i < res.MatchedPids.Count; i++)
            {
                trackedPids.Add(res.MatchedPids[i]);
            }
        }

        private static bool IsTargetOrWindowPaused(string rawTarget, string resolvedTarget, TargetResolution res)
        {
            if (IpcPaths.IsTargetPaused(rawTarget, res.PrimaryPid))
            {
                return true;
            }
            if (!string.Equals(resolvedTarget, rawTarget, StringComparison.Ordinal)
                && IpcPaths.IsTargetPaused(resolvedTarget, 0))
            {
                return true;
            }
            for (int i = 0; i < res.MatchedPids.Count; i++)
            {
                if (IpcPaths.IsTargetPaused(null, res.MatchedPids[i]))
                {
                    return true;
                }
            }
            for (int i = 0; i < res.Windows.Count; i++)
            {
                long wid = res.Windows[i].ToInt64();
                if (wid > 0 && IpcPaths.IsTargetPaused("wid_" + wid.ToString(CultureInfo.InvariantCulture), 0))
                {
                    return true;
                }
            }
            return false;
        }

        private static void InspectAndClearPauseKey(string key)
        {
            if (string.IsNullOrWhiteSpace(key))
            {
                return;
            }

            string pausePath = IpcPaths.GetPauseFilePath(key);
            Dictionary<string, object> saved = IpcPaths.ReadJsonDictionary(pausePath);
            if (saved != null)
            {
                string savedTarget = ReadDictString(saved, "target");
                int savedPid = (int)ReadDictLong(saved, "pid");
                long savedWid = ReadDictLong(saved, "wid");
                IpcPaths.ClearPauseMarkers(savedTarget, savedPid, savedWid);
            }
            IpcPaths.DeleteFileSafe(pausePath);
        }

        private static string ReadDictString(Dictionary<string, object> dict, string key)
        {
            object val;
            if (dict != null && dict.TryGetValue(key, out val) && val != null)
            {
                return Convert.ToString(val);
            }
            return string.Empty;
        }

        private static long ReadDictLong(Dictionary<string, object> dict, string key)
        {
            object val;
            if (dict == null || !dict.TryGetValue(key, out val) || val == null)
            {
                return 0;
            }
            try
            {
                return Convert.ToInt64(val, CultureInfo.InvariantCulture);
            }
            catch (Exception)
            {
                return 0;
            }
        }

        private static int GetWindowProcessId(IntPtr hWnd)
        {
            if (hWnd == IntPtr.Zero)
            {
                return 0;
            }
            uint rawPid = 0;
            Win32Native.GetWindowThreadProcessId(hWnd, out rawPid);
            return (int)rawPid;
        }

        private static void NotifyPipRecalledAsync(int primaryPid, long wid)
        {
            Dictionary<string, object> payload = new Dictionary<string, object>();
            payload["cmd"] = "pip";
            payload["action"] = "recalled";
            payload["pid"] = primaryPid;
            payload["wid"] = wid;
            CursorPipeClient.NotifyAsync(payload, false);
        }

        private static void ComputeCenteredMainPosition(IntPtr hWnd, ScreenInfo main, int cascadeIndex, out int destX, out int destY)
        {
            int winW = 1000;
            int winH = 680;
            if (!Win32Native.IsIconic(hWnd))
            {
                Win32Native.RECT rect;
                if (Win32Native.GetWindowRect(hWnd, out rect) && rect.Width > 0 && rect.Height > 0)
                {
                    winW = rect.Width;
                    winH = rect.Height;
                }
            }
            else
            {
                Win32Native.WINDOWPLACEMENT placement = new Win32Native.WINDOWPLACEMENT();
                placement.length = Marshal.SizeOf(typeof(Win32Native.WINDOWPLACEMENT));
                if (Win32Native.GetWindowPlacement(hWnd, ref placement)
                    && placement.rcNormalPosition.Width > 0
                    && placement.rcNormalPosition.Height > 0)
                {
                    winW = placement.rcNormalPosition.Width;
                    winH = placement.rcNormalPosition.Height;
                }
            }

            int clampedW = Math.Min(winW, Math.Max(320, main.W - 80));
            int clampedH = Math.Min(winH, Math.Max(240, main.H - 120));
            int cascade = (cascadeIndex % 6) * 28;
            int rawX = main.X + Math.Max(40, (main.W - clampedW) / 2) + cascade;
            int rawY = main.Y + Math.Max(40, (main.H - clampedH) / 2) + cascade;

            int maxRightBound = main.X + Math.Max(80, main.W - 240);
            int maxBottomBound = main.Y + Math.Max(80, main.H - 180);
            destX = rawX <= maxRightBound ? rawX : main.X + 40 + (cascadeIndex % 3) * 24;
            destY = rawY <= maxBottomBound ? rawY : main.Y + 40 + (cascadeIndex % 3) * 24;
        }

        private static void UpdateIconicNormalPosition(IntPtr hWnd, int destX, int destY)
        {
            Win32Native.WINDOWPLACEMENT placement = new Win32Native.WINDOWPLACEMENT();
            placement.length = Marshal.SizeOf(typeof(Win32Native.WINDOWPLACEMENT));
            if (!Win32Native.GetWindowPlacement(hWnd, ref placement))
            {
                return;
            }

            int normW = placement.rcNormalPosition.Width > 0 ? placement.rcNormalPosition.Width : 1000;
            int normH = placement.rcNormalPosition.Height > 0 ? placement.rcNormalPosition.Height : 680;
            placement.rcNormalPosition.Left = destX;
            placement.rcNormalPosition.Top = destY;
            placement.rcNormalPosition.Right = destX + normW;
            placement.rcNormalPosition.Bottom = destY + normH;
            Win32Native.SetWindowPlacement(hWnd, ref placement);
        }

        private static bool HasAnyValidWindow(HashSet<long> hwnds)
        {
            foreach (long raw in hwnds)
            {
                if (raw > 0 && Win32Native.IsWindow(new IntPtr(raw)))
                {
                    return true;
                }
            }
            return false;
        }

        private static bool HasAnyAliveProcess(string target, bool isExplicitHwndTarget, HashSet<int> trackedPids)
        {
            if (isExplicitHwndTarget)
            {
                return false;
            }

            if (trackedPids.Count > 0)
            {
                foreach (int pid in trackedPids)
                {
                    if (WindowInspector.IsProcessAlive(pid))
                    {
                        return true;
                    }
                }
                return false;
            }

            return WindowInspector.IsAnyProcessMatchingAlive(target);
        }
    }
}
