using System;
using System.Collections.Generic;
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

        public static ConfineResult ConfineTarget(string target, SandboxBounds bounds)
        {
            TargetResolution res = WindowInspector.ResolveTarget(target, true);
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

            return new ConfineResult(res.PrimaryPid, movedCount, lastError, hasTargetMatch);
        }

        public static int WatchDisplay(string target, SandboxBounds bounds, double intervalSec)
        {
            double clampedSec = intervalSec > 0 ? intervalSec : 0.5;
            int sleepMs = Math.Max(50, (int)(clampedSec * 1000.0));

            HashSet<long> trackedHwnds = new HashSet<long>();
            HashSet<int> trackedPids = new HashSet<int>();

            while (true)
            {
                TargetResolution res = WindowInspector.ResolveTarget(target, true);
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

                for (int i = 0; i < res.Windows.Count; i++)
                {
                    int winErr;
                    MoveWindowInto(res.Windows[i], bounds, out winErr);
                }

                bool anyValidWindow = HasAnyValidWindow(trackedHwnds);
                bool anyAliveProcess = HasAnyAliveProcess(target, res.IsExplicitHwndTarget, trackedPids);
                if (!anyAliveProcess && !anyValidWindow)
                {
                    return 0;
                }

                Thread.Sleep(sleepMs);
            }
        }

        public static void RestoreToMain(string target, out int primaryPid, out int restoredCount, out int lastError)
        {
            ScreenInfo main = DisplayTopology.GetMainScreen(DisplayTopology.GetScreens());
            int mainMidX = main.X + main.W / 2;
            int mainMidY = main.Y + main.H / 2;
            int destX = Math.Max(40, mainMidX - 500);
            int destY = Math.Max(60, mainMidY - 340);

            TargetResolution res = WindowInspector.ResolveTarget(target, true, true);
            primaryPid = res.PrimaryPid;
            restoredCount = 0;
            lastError = 0;

            uint flags = Win32Native.SWP_NOSIZE
                | Win32Native.SWP_NOACTIVATE
                | Win32Native.SWP_NOZORDER
                | Win32Native.SWP_NOOWNERZORDER
                | Win32Native.SWP_NOSENDCHANGING
                | Win32Native.SWP_ASYNCWINDOWPOS
                | Win32Native.SWP_SHOWWINDOW;

            for (int i = 0; i < res.Windows.Count; i++)
            {
                IntPtr hWnd = res.Windows[i];
                if (!Win32Native.IsWindow(hWnd))
                {
                    continue;
                }

                if (Win32Native.IsIconic(hWnd))
                {
                    Win32Native.ShowWindowAsync(hWnd, Win32Native.SW_SHOWNOACTIVATE);
                }

                if (Win32Native.SetWindowPos(hWnd, IntPtr.Zero, destX, destY, 0, 0, flags))
                {
                    restoredCount++;
                    continue;
                }

                int err = Marshal.GetLastWin32Error();
                if (err == Win32Native.ERROR_ACCESS_DENIED)
                {
                    lastError = Win32Native.ERROR_ACCESS_DENIED;
                }
            }
        }

        public static void HideTarget(string target, out int primaryPid, out int hiddenCount)
        {
            TargetResolution res = WindowInspector.ResolveTarget(target, true);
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
