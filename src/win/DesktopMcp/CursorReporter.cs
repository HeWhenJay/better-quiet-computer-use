using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Windows;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    /// <summary>
    /// Reports silent window/element actions to the quiet-cursor overlay pipe without blocking callers.
    /// </summary>
    internal static class CursorReporter
    {
        public static void ReportWindowAction(
            string kind,
            int pid,
            IntPtr hWnd,
            string label)
        {
            Win32Native.RECT winRect;
            if (!TryGetWindowRectSafe(hWnd, out winRect))
            {
                return;
            }
            int cx = winRect.Left + (winRect.Width / 2);
            int cy = winRect.Top + (winRect.Height / 2);
            ReportCore(kind, pid, hWnd, cx, cy, null, winRect, label, null);
        }

        public static void ReportElementAction(
            string kind,
            int pid,
            IntPtr hWnd,
            Rect elementBounds,
            string label)
        {
            Win32Native.RECT winRect;
            if (!TryGetWindowRectSafe(hWnd, out winRect))
            {
                return;
            }

            if (IsValidRect(elementBounds))
            {
                int ex = (int)Math.Round(elementBounds.X);
                int ey = (int)Math.Round(elementBounds.Y);
                int ew = Math.Max(1, (int)Math.Round(elementBounds.Width));
                int eh = Math.Max(1, (int)Math.Round(elementBounds.Height));
                int cx = ex + (ew / 2);
                int cy = ey + (eh / 2);
                int[] rectArr = new int[] { ex, ey, ew, eh };
                ReportCore(kind, pid, hWnd, cx, cy, rectArr, winRect, label, null);
                return;
            }

            int fallbackX = winRect.Left + (winRect.Width / 2);
            int fallbackY = winRect.Top + (winRect.Height / 2);
            ReportCore(kind, pid, hWnd, fallbackX, fallbackY, null, winRect, label, null);
        }

        public static void ReportPointAction(
            string kind,
            int pid,
            IntPtr hWnd,
            int screenX,
            int screenY,
            int[] targetRect,
            string label)
        {
            Win32Native.RECT winRect;
            if (!TryGetWindowRectSafe(hWnd, out winRect))
            {
                return;
            }
            ReportCore(kind, pid, hWnd, screenX, screenY, targetRect, winRect, label, null);
        }

        public static void ReportDrag(
            int pid,
            IntPtr hWnd,
            int fromX,
            int fromY,
            int toX,
            int toY,
            int durationMs,
            string label,
            int holdMs = 0)
        {
            Win32Native.RECT winRect;
            if (!TryGetWindowRectSafe(hWnd, out winRect))
            {
                return;
            }

            Dictionary<string, object> extra = new Dictionary<string, object>();
            extra["fromX"] = fromX;
            extra["fromY"] = fromY;
            extra["duration"] = Math.Max(0.06, durationMs / 1000.0);
            if (holdMs > 0)
            {
                extra["hold"] = holdMs / 1000.0;
            }
            ReportCore("drag", pid, hWnd, toX, toY, null, winRect, label, extra);
        }

        public static bool IsWindowOffscreen(Win32Native.RECT winRect)
        {
            if (winRect.Width <= 0 || winRect.Height <= 0)
            {
                return false;
            }

            bool intersectsAny = false;
            Win32Native.EnumDisplayMonitors(
                IntPtr.Zero,
                IntPtr.Zero,
                delegate(IntPtr hMonitor, IntPtr hdcMonitor, ref Win32Native.RECT monitorRect, IntPtr dwData)
                {
                    int overlapW = Math.Min(winRect.Right, monitorRect.Right) - Math.Max(winRect.Left, monitorRect.Left);
                    int overlapH = Math.Min(winRect.Bottom, monitorRect.Bottom) - Math.Max(winRect.Top, monitorRect.Top);
                    if (overlapW > 0 && overlapH > 0)
                    {
                        intersectsAny = true;
                        return false;
                    }
                    return true;
                },
                IntPtr.Zero);

            return !intersectsAny;
        }

        private static void ReportCore(
            string kind,
            int pid,
            IntPtr hWnd,
            int x,
            int y,
            int[] elementRect,
            Win32Native.RECT winRect,
            string label,
            Dictionary<string, object> extraFields)
        {
            if (!QuietWinMcpMain.IsCursorEnabled)
            {
                return;
            }

            int effectivePid = pid > 0 ? pid : ResolvePidFromHwnd(hWnd);
            string procName = UiaTreeBuilder.GetProcessNameSafe(effectivePid);
            string winTitle = hWnd != IntPtr.Zero ? UiaTreeBuilder.OneLine(Win32Native.GetWindowTitle(hWnd)) : string.Empty;

            Dictionary<string, object> ev = new Dictionary<string, object>();
            ev["cmd"] = "event";
            ev["kind"] = string.IsNullOrEmpty(kind) ? "action" : kind;
            ev["pid"] = effectivePid;
            ev["wid"] = hWnd.ToInt64();
            ev["app"] = procName;
            ev["title"] = UiaTreeBuilder.Clamp(winTitle, 80);
            ev["x"] = x;
            ev["y"] = y;
            if (elementRect != null && elementRect.Length == 4)
            {
                ev["rect"] = elementRect;
            }
            ev["winRect"] = new int[] { winRect.Left, winRect.Top, winRect.Width, winRect.Height };
            ev["virtualDisplay"] = IsWindowOffscreen(winRect);
            ev["label"] = UiaTreeBuilder.Clamp(label ?? kind ?? string.Empty, 32);
            ev["source"] = "win";

            if (extraFields != null)
            {
                foreach (KeyValuePair<string, object> kvp in extraFields)
                {
                    ev[kvp.Key] = kvp.Value;
                }
            }

            CursorPipeClient.NotifyAsync(ev, true);
        }

        private static bool TryGetWindowRectSafe(IntPtr hWnd, out Win32Native.RECT winRect)
        {
            winRect = new Win32Native.RECT();
            if (hWnd == IntPtr.Zero || !Win32Native.IsWindow(hWnd))
            {
                return false;
            }
            return Win32Native.GetWindowRect(hWnd, out winRect);
        }

        private static int ResolvePidFromHwnd(IntPtr hWnd)
        {
            if (hWnd == IntPtr.Zero)
            {
                return 0;
            }
            uint pid;
            Win32Native.GetWindowThreadProcessId(hWnd, out pid);
            return (int)pid;
        }

        private static bool IsValidRect(Rect rect)
        {
            return !rect.IsEmpty
                && !double.IsInfinity(rect.X)
                && !double.IsInfinity(rect.Y)
                && !double.IsInfinity(rect.Width)
                && !double.IsInfinity(rect.Height)
                && rect.Width > 0
                && rect.Height > 0;
        }
    }
}
