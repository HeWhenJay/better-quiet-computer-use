using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    /// <summary>
    /// RAII focus-theft guard for Windows native desktop actions (Press / Set / Menu / Drag / Key).
    /// Writes the cross-process action shield lease, monitors foreground changes caused by Qt6/Electron/UIA
    /// self-activation, and returns focus safely even across UIPI elevation boundaries without deadlocking.
    /// Strictly C# 5.0 compatible (.NET Framework 4.x built-in csc.exe).
    /// </summary>
    internal sealed class ForegroundFocusGuard : IDisposable
    {
        private readonly int _targetPid;
        private readonly string _targetProcName;
        private readonly IntPtr _targetRootOwner;
        private readonly string _reason;
        private readonly int _settleMs;
        private readonly bool _alreadyForeground;
        private readonly IntPtr _beforeFgHwnd;
        private bool _disposed;

        private ForegroundFocusGuard(
            int targetPid,
            string targetProcName,
            IntPtr targetRootOwner,
            string reason,
            int settleMs,
            bool alreadyForeground,
            IntPtr beforeFgHwnd)
        {
            _targetPid = targetPid;
            _targetProcName = targetProcName;
            _targetRootOwner = targetRootOwner;
            _reason = reason;
            _settleMs = settleMs;
            _alreadyForeground = alreadyForeground;
            _beforeFgHwnd = beforeFgHwnd;
        }

        public static ForegroundFocusGuard Acquire(int targetPid, IntPtr targetHwnd, string reason, int settleMs)
        {
            int effectivePid = targetPid;
            if (effectivePid <= 0 && targetHwnd != IntPtr.Zero)
            {
                uint rawPid;
                Win32Native.GetWindowThreadProcessId(targetHwnd, out rawPid);
                effectivePid = (int)rawPid;
            }

            IpcPaths.WriteActionShieldLease(effectivePid, Math.Max(1800, settleMs + 1200), reason);

            IntPtr targetRoot = ResolveRootOwner(targetHwnd);
            string targetProcName = ResolveProcessName(effectivePid);
            IntPtr beforeFg = Win32Native.GetForegroundWindow();

            bool alreadyFg = false;
            if (beforeFg == IntPtr.Zero || (effectivePid <= 0 && targetRoot == IntPtr.Zero))
            {
                alreadyFg = true;
            }
            else if (BelongsToTargetFamily(beforeFg, effectivePid, targetProcName, targetRoot))
            {
                alreadyFg = true;
            }

            return new ForegroundFocusGuard(
                effectivePid,
                targetProcName,
                targetRoot,
                reason,
                settleMs,
                alreadyFg,
                alreadyFg ? IntPtr.Zero : beforeFg);
        }

        public void Dispose()
        {
            if (_disposed)
            {
                return;
            }
            _disposed = true;

            IpcPaths.WriteActionShieldLease(_targetPid, 1000, _reason + "_post");

            if (_alreadyForeground || _beforeFgHwnd == IntPtr.Zero || _settleMs <= 0)
            {
                return;
            }

            int startTick = Environment.TickCount;
            int deadlineTick = unchecked(startTick + _settleMs);
            int maxTick = unchecked(startTick + Math.Max(_settleMs, 520));
            int restored = 0;

            while (unchecked(Environment.TickCount - deadlineTick) < 0
                && unchecked(Environment.TickCount - maxTick) < 0)
            {
                IntPtr curFg = Win32Native.GetForegroundWindow();
                if (curFg != IntPtr.Zero
                    && curFg != _beforeFgHwnd
                    && BelongsToTargetFamily(curFg, _targetPid, _targetProcName, _targetRootOwner))
                {
                    if (IsExplicitUserWindowSwitch())
                    {
                        break;
                    }
                    RestoreUserForeground(curFg, _beforeFgHwnd);
                    restored++;
                    int extTick = unchecked(Environment.TickCount + 120);
                    if (unchecked(extTick - deadlineTick) > 0)
                    {
                        deadlineTick = extTick;
                    }
                }
                Thread.Sleep(12);
            }

            if (restored > 0 && _targetRootOwner != IntPtr.Zero && Win32Native.IsWindow(_targetRootOwner))
            {
                StopTaskbarFlash(_targetRootOwner);
            }
        }

        private static IntPtr ResolveRootOwner(IntPtr hWnd)
        {
            if (hWnd == IntPtr.Zero || !Win32Native.IsWindow(hWnd))
            {
                return IntPtr.Zero;
            }
            IntPtr rootOwner = Win32Native.GetAncestor(hWnd, Win32Native.GA_ROOTOWNER);
            if (rootOwner != IntPtr.Zero)
            {
                return rootOwner;
            }
            IntPtr root = Win32Native.GetAncestor(hWnd, Win32Native.GA_ROOT);
            return root != IntPtr.Zero ? root : hWnd;
        }

        private static string ResolveProcessName(int pid)
        {
            if (pid <= 0)
            {
                return string.Empty;
            }
            try
            {
                using (Process p = Process.GetProcessById(pid))
                {
                    return p.ProcessName ?? string.Empty;
                }
            }
            catch
            {
                return string.Empty;
            }
        }

        private static bool BelongsToTargetFamily(IntPtr hWnd, int targetPid, string targetProcName, IntPtr targetRootOwner)
        {
            if (hWnd == IntPtr.Zero || !Win32Native.IsWindow(hWnd))
            {
                return false;
            }
            IntPtr root = ResolveRootOwner(hWnd);
            if (targetRootOwner != IntPtr.Zero && (hWnd == targetRootOwner || root == targetRootOwner))
            {
                return true;
            }

            uint fgPid;
            Win32Native.GetWindowThreadProcessId(hWnd, out fgPid);
            if (targetPid > 0 && (int)fgPid == targetPid)
            {
                return true;
            }

            if (!string.IsNullOrEmpty(targetProcName) && fgPid > 0)
            {
                string fgName = ResolveProcessName((int)fgPid);
                if (!string.IsNullOrEmpty(fgName)
                    && string.Equals(fgName, targetProcName, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
            return false;
        }

        private static bool IsExplicitUserWindowSwitch()
        {
            // Never use raw GetLastInputInfo() alone because normal typing in VS Code/browser refreshes it!
            // Only treat explicit Alt/Win switcher chords or cursor hovering over Taskbar shell islands as user switch.
            bool altDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_MENU) & 0x8000) != 0;
            bool lwinDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_LWIN) & 0x8000) != 0;
            bool rwinDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_RWIN) & 0x8000) != 0;
            if (altDown || lwinDown || rwinDown)
            {
                return true;
            }

            Win32Native.POINT pt;
            if (Win32Native.GetCursorPos(out pt))
            {
                IntPtr hover = Win32Native.WindowFromPoint(pt);
                if (hover != IntPtr.Zero)
                {
                    IntPtr root = Win32Native.GetAncestor(hover, Win32Native.GA_ROOT);
                    string cls = Win32Native.GetWindowClassName(root != IntPtr.Zero ? root : hover);
                    if (string.Equals(cls, "Shell_TrayWnd", StringComparison.OrdinalIgnoreCase)
                        || string.Equals(cls, "Shell_SecondaryTrayWnd", StringComparison.OrdinalIgnoreCase)
                        || string.Equals(cls, "MultitaskingViewFrame", StringComparison.OrdinalIgnoreCase)
                        || string.Equals(cls, "XamlExplorerHostIslandWindow", StringComparison.OrdinalIgnoreCase))
                    {
                        return true;
                    }
                }
            }
            return false;
        }

        private static void RestoreUserForeground(IntPtr hijackerHwnd, IntPtr beforeFgHwnd)
        {
            if (beforeFgHwnd == IntPtr.Zero
                || !Win32Native.IsWindow(beforeFgHwnd)
                || !Win32Native.IsWindowVisible(beforeFgHwnd)
                || Win32Native.IsIconic(beforeFgHwnd))
            {
                return;
            }

            // Probe hijacker window liveness (30ms hard timeout) to prevent AttachThreadInput deadlock if target hangs
            IntPtr probeRes;
            IntPtr alive = Win32Native.SendMessageTimeoutW(
                hijackerHwnd,
                Win32Native.WM_NULL,
                IntPtr.Zero,
                IntPtr.Zero,
                Win32Native.SMTO_ABORTIFHUNG,
                30,
                out probeRes);

            if (alive != IntPtr.Zero)
            {
                // Attach ONLY to the hijacker's thread (Medium IL), never directly to beforeFgHwnd's thread
                // (which may be elevated/Admin under UIPI). Sharing the current foreground thread allows
                // handing foreground rights back to elevated user windows cleanly!
                uint curTid = Win32Native.GetCurrentThreadId();
                uint fgPid;
                uint hijackerTid = Win32Native.GetWindowThreadProcessId(hijackerHwnd, out fgPid);
                bool attached = false;
                if (hijackerTid != 0 && hijackerTid != curTid)
                {
                    attached = Win32Native.AttachThreadInput(curTid, hijackerTid, true);
                }
                try
                {
                    Win32Native.SetForegroundWindow(beforeFgHwnd);
                }
                finally
                {
                    if (attached)
                    {
                        Win32Native.AttachThreadInput(curTid, hijackerTid, false);
                    }
                }
            }

            // Lossless Z-order pushback: place hijacker directly behind beforeFgHwnd rather than HWND_BOTTOM
            IntPtr hijackerRoot = ResolveRootOwner(hijackerHwnd);
            if (hijackerRoot != IntPtr.Zero && hijackerRoot != beforeFgHwnd)
            {
                Win32Native.SetWindowPos(
                    hijackerRoot,
                    beforeFgHwnd,
                    0,
                    0,
                    0,
                    0,
                    Win32Native.SWP_NOMOVE | Win32Native.SWP_NOSIZE | Win32Native.SWP_NOACTIVATE | Win32Native.SWP_ASYNCWINDOWPOS);
                StopTaskbarFlash(hijackerRoot);
            }
        }

        private static void StopTaskbarFlash(IntPtr hWnd)
        {
            if (hWnd == IntPtr.Zero || !Win32Native.IsWindow(hWnd))
            {
                return;
            }
            Win32Native.FLASHWINFO fwi = new Win32Native.FLASHWINFO();
            fwi.cbSize = (uint)Marshal.SizeOf(typeof(Win32Native.FLASHWINFO));
            fwi.hwnd = hWnd;
            fwi.dwFlags = Win32Native.FLASHW_STOP;
            fwi.uCount = 0;
            fwi.dwTimeout = 0;
            Win32Native.FlashWindowEx(ref fwi);
        }
    }
}
