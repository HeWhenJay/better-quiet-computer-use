using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows;
using System.Windows.Automation;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    internal sealed class DragRequest
    {
        public int Pid;
        public long WindowArg;
        public string FromRef;
        public string ToRef;
        public double? FromX;
        public double? FromY;
        public double? ToX;
        public double? ToY;
        public double? DeltaX;
        public double? DeltaY;
        public string CoordSpace;
        public string Button;
        public int HoldMs;
        public int DurationMs;
        public int Steps;
    }

    /// <summary>
    /// Zero-focus-stealing window-targeted PostMessageW input dispatcher for clicks, wheel/page scrolling, and drags.
    /// </summary>
    internal static class BackgroundInputDispatcher
    {
        private struct ButtonMessages
        {
            public uint Down;
            public uint DoubleClick;
            public uint Up;
            public int KeyFlag;
            public string NormalizedName;
        }

        private struct DragTarget
        {
            public int Pid;
            public IntPtr RootHwnd;
            public ElementEntry FromEntry;
            public int StartX;
            public int StartY;
            public int EndX;
            public int EndY;
        }

        public static bool PostClick(
            IntPtr rootHwnd,
            int screenX,
            int screenY,
            string button,
            int clickCount,
            out string detail)
        {
            detail = string.Empty;
            if (rootHwnd == IntPtr.Zero || !Win32Native.IsWindow(rootHwnd))
            {
                detail = "ERROR: invalid window handle";
                return false;
            }

            ButtonMessages msgs = ResolveMouseButton(button);
            int clicks = Math.Max(1, Math.Min(clickCount, 3));

            Win32Native.POINT clientPt;
            IntPtr targetHwnd = Win32Native.ResolveDeepChildFromScreenPoint(rootHwnd, screenX, screenY, out clientPt);
            IntPtr lParam = Win32Native.MakeLParam(clientPt.X, clientPt.Y);

            Win32Native.PostMessageW(targetHwnd, Win32Native.WM_MOUSEMOVE, IntPtr.Zero, lParam);

            for (int c = 1; c <= clicks; c++)
            {
                string abortReason;
                string abortSource;
                if (IpcPaths.IsAbortActive(out abortReason, out abortSource))
                {
                    detail = "ERROR: EMERGENCY_STOP active (" + abortReason + ") during click";
                    return false;
                }

                uint downMsg = (c == 2) ? msgs.DoubleClick : msgs.Down;
                if (!Win32Native.PostMessageW(targetHwnd, downMsg, new IntPtr(msgs.KeyFlag), lParam))
                {
                    detail = FormatPostMessageError(targetHwnd, "click down");
                    return false;
                }
                Thread.Sleep(20);
                if (!Win32Native.PostMessageW(targetHwnd, msgs.Up, IntPtr.Zero, lParam))
                {
                    detail = FormatPostMessageError(targetHwnd, "click up");
                    return false;
                }
                if (c < clicks)
                {
                    Thread.Sleep(40);
                }
            }

            detail = string.Format(
                "child=0x{0:X} client=({1},{2}) button={3} clicks={4}",
                targetHwnd.ToInt64(),
                clientPt.X,
                clientPt.Y,
                msgs.NormalizedName,
                clicks);
            return true;
        }

        public static bool PostWheel(
            IntPtr rootHwnd,
            int screenX,
            int screenY,
            string axis,
            int totalDelta,
            out string detail)
        {
            detail = string.Empty;
            if (rootHwnd == IntPtr.Zero || !Win32Native.IsWindow(rootHwnd))
            {
                detail = "ERROR: invalid window handle";
                return false;
            }
            if (totalDelta == 0)
            {
                detail = "ERROR: wheel delta cannot be zero";
                return false;
            }

            Win32Native.POINT clientPt;
            IntPtr targetHwnd = Win32Native.ResolveDeepChildFromScreenPoint(rootHwnd, screenX, screenY, out clientPt);
            bool isHorizontal = string.Equals(axis, "horizontal", StringComparison.OrdinalIgnoreCase);
            uint wheelMsg = isHorizontal ? Win32Native.WM_MOUSEHWHEEL : Win32Native.WM_MOUSEWHEEL;
            IntPtr screenLParam = Win32Native.MakeLParam(screenX, screenY);

            int remaining = totalDelta;
            int sign = totalDelta > 0 ? 1 : -1;
            int stepsSent = 0;
            int maxSteps = 60;

            while (remaining != 0 && stepsSent < maxSteps)
            {
                string abortReason;
                string abortSource;
                if (IpcPaths.IsAbortActive(out abortReason, out abortSource))
                {
                    detail = "ERROR: EMERGENCY_STOP active (" + abortReason + ") during wheel scroll";
                    return false;
                }

                int stepDelta = Math.Abs(remaining) > Win32Native.WHEEL_DELTA
                    ? sign * Win32Native.WHEEL_DELTA
                    : remaining;

                IntPtr wParam = Win32Native.MakeWheelWParam(stepDelta, 0);
                if (!Win32Native.PostMessageW(targetHwnd, wheelMsg, wParam, screenLParam))
                {
                    detail = FormatPostMessageError(targetHwnd, "wheel");
                    return false;
                }

                remaining -= stepDelta;
                stepsSent++;
                if (remaining != 0 && stepsSent < maxSteps)
                {
                    Thread.Sleep(15);
                }
            }

            detail = string.Format(
                "child=0x{0:X} screen=({1},{2}) axis={3} delta={4} steps={5}",
                targetHwnd.ToInt64(),
                screenX,
                screenY,
                isHorizontal ? "horizontal" : "vertical",
                totalDelta,
                stepsSent);
            return true;
        }

        public static bool PostPageKey(
            IntPtr rootHwnd,
            int screenX,
            int screenY,
            string direction,
            int repeatCount,
            out string detail)
        {
            detail = string.Empty;
            if (rootHwnd == IntPtr.Zero || !Win32Native.IsWindow(rootHwnd))
            {
                detail = "ERROR: invalid window handle";
                return false;
            }

            int vk;
            string keyLabel;
            if (!TryResolvePageKey(direction, out vk, out keyLabel))
            {
                detail = "ERROR: unsupported page_key direction '" + direction + "' (use down, up, top, or bottom)";
                return false;
            }

            Win32Native.POINT clientPt;
            IntPtr targetHwnd = Win32Native.ResolveDeepChildFromScreenPoint(rootHwnd, screenX, screenY, out clientPt);
            int repeats = Math.Max(1, Math.Min(repeatCount, 20));
            IntPtr keyUpLParam = new IntPtr(unchecked((int)0xC0000001));

            for (int i = 0; i < repeats; i++)
            {
                string abortReason;
                string abortSource;
                if (IpcPaths.IsAbortActive(out abortReason, out abortSource))
                {
                    detail = "ERROR: EMERGENCY_STOP active (" + abortReason + ") during page_key scroll";
                    return false;
                }

                if (!Win32Native.PostMessageW(targetHwnd, Win32Native.WM_KEYDOWN, new IntPtr(vk), new IntPtr(1)))
                {
                    detail = FormatPostMessageError(targetHwnd, "page_key down");
                    return false;
                }
                Thread.Sleep(15);
                if (!Win32Native.PostMessageW(targetHwnd, Win32Native.WM_KEYUP, new IntPtr(vk), keyUpLParam))
                {
                    detail = FormatPostMessageError(targetHwnd, "page_key up");
                    return false;
                }
                if (i + 1 < repeats)
                {
                    Thread.Sleep(35);
                }
            }

            detail = string.Format(
                "child=0x{0:X} key={1} repeats={2}",
                targetHwnd.ToInt64(),
                keyLabel,
                repeats);
            return true;
        }

        public static string ExecuteDrag(ElementRegistry registry, DragRequest req)
        {
            if (req == null)
            {
                return "ERROR: invalid drag request";
            }

            string abortErr;
            if (!SafetyGuard.CheckAbortOrError("drag", out abortErr))
            {
                return abortErr;
            }

            DragTarget target;
            string resolveErr;
            if (!TryResolveDragTarget(registry, req, out target, out resolveErr))
            {
                return resolveErr;
            }

            string guardErr;
            if (!SafetyGuard.CheckAllowedOrError(target.Pid, target.RootHwnd, "drag", out guardErr))
            {
                return guardErr;
            }
            string riskErr = RiskIsolationGuard.CheckMutatingAction(target.Pid, target.RootHwnd, "drag", string.Empty);
            if (riskErr != null)
            {
                return riskErr;
            }

            double dist = Math.Sqrt(
                Math.Pow(target.EndX - target.StartX, 2) +
                Math.Pow(target.EndY - target.StartY, 2));
            if (dist < 3.0)
            {
                return string.Format(
                    CultureInfo.InvariantCulture,
                    "ERROR: drag distance is < 3px ({0:F1}px) — use `press` for clicks instead",
                    dist);
            }

            using (ForegroundFocusGuard dragGuard = ForegroundFocusGuard.Acquire(target.Pid, target.RootHwnd, "quiet_win_drag", 220))
            {
                string sliderResult;
                if (TryDragSliderViaRangeValue(target, out sliderResult))
                {
                    CursorReporter.ReportDrag(
                        target.Pid,
                        target.RootHwnd,
                        target.StartX,
                        target.StartY,
                        target.EndX,
                        target.EndY,
                        120,
                        "滑块拖动");
                    return sliderResult;
                }

                return PostStepDrag(target, req, dist);
            }
        }

        private static bool TryResolveDragTarget(
            ElementRegistry registry,
            DragRequest req,
            out DragTarget target,
            out string error)
        {
            target = new DragTarget();
            error = null;

            ElementEntry fromEntry = null;
            VisualRegionEntry fromVisual = null;
            if (!string.IsNullOrWhiteSpace(req.FromRef))
            {
                fromVisual = VisualPerception.ResolveVisualRef(req.FromRef);
                if (fromVisual == null)
                {
                    fromEntry = registry.Resolve(req.FromRef);
                    if (fromEntry == null)
                    {
                        error = "ERROR: unknown from_ref " + req.FromRef;
                        return false;
                    }
                }
            }

            ElementEntry toEntry = null;
            VisualRegionEntry toVisual = null;
            if (!string.IsNullOrWhiteSpace(req.ToRef))
            {
                toVisual = VisualPerception.ResolveVisualRef(req.ToRef);
                if (toVisual == null)
                {
                    toEntry = registry.Resolve(req.ToRef);
                    if (toEntry == null)
                    {
                        error = "ERROR: unknown to_ref " + req.ToRef;
                        return false;
                    }
                }
            }

            int pid = (fromEntry != null && fromEntry.Pid > 0)
                ? fromEntry.Pid
                : ((fromVisual != null && fromVisual.Pid > 0) ? fromVisual.Pid : req.Pid);
            long windowArg = (fromEntry != null && fromEntry.WindowHwnd != IntPtr.Zero && req.WindowArg < 65536L)
                ? fromEntry.WindowHwnd.ToInt64()
                : ((fromVisual != null && fromVisual.Hwnd != IntPtr.Zero && req.WindowArg < 65536L)
                    ? fromVisual.Hwnd.ToInt64()
                    : req.WindowArg);

            if (pid <= 0 && windowArg < 65536L)
            {
                error = "ERROR: pass `pid` (with from_x/from_y/to_x/to_y) or a valid `from_ref`";
                return false;
            }

            int resolvedIdx;
            IntPtr rootHwnd = UiaTreeBuilder.ResolveWindowHandle(pid, windowArg, out resolvedIdx, out error);
            if (rootHwnd == IntPtr.Zero)
            {
                return false;
            }

            Win32Native.RECT winRect;
            if (!Win32Native.GetWindowRect(rootHwnd, out winRect))
            {
                error = "ERROR: GetWindowRect failed for drag target";
                return false;
            }

            int startX;
            int startY;
            if (fromVisual != null)
            {
                startX = fromVisual.ScreenBounds.Left + (fromVisual.ScreenBounds.Width / 2);
                startY = fromVisual.ScreenBounds.Top + (fromVisual.ScreenBounds.Height / 2);
            }
            else if (fromEntry != null)
            {
                Rect bounds = ReadElementBoundsSafe(fromEntry.Element);
                if (IsEmptyOrInvalid(bounds))
                {
                    error = "ERROR: from_ref " + fromEntry.RefId + " has empty BoundingRectangle";
                    return false;
                }
                startX = (int)Math.Round(bounds.X + (bounds.Width / 2.0));
                startY = (int)Math.Round(bounds.Y + (bounds.Height / 2.0));
            }
            else if (req.FromX.HasValue && req.FromY.HasValue)
            {
                MapCoordToScreen(req.FromX.Value, req.FromY.Value, req.CoordSpace, winRect, out startX, out startY);
            }
            else
            {
                error = "ERROR: provide `from_ref` or (`from_x`, `from_y`)";
                return false;
            }

            int endX;
            int endY;
            if (toVisual != null)
            {
                endX = toVisual.ScreenBounds.Left + (toVisual.ScreenBounds.Width / 2);
                endY = toVisual.ScreenBounds.Top + (toVisual.ScreenBounds.Height / 2);
            }
            else if (toEntry != null)
            {
                Rect toBounds = ReadElementBoundsSafe(toEntry.Element);
                if (IsEmptyOrInvalid(toBounds))
                {
                    error = "ERROR: to_ref " + toEntry.RefId + " has empty BoundingRectangle";
                    return false;
                }
                endX = (int)Math.Round(toBounds.X + (toBounds.Width / 2.0));
                endY = (int)Math.Round(toBounds.Y + (toBounds.Height / 2.0));
            }
            else if (req.ToX.HasValue && req.ToY.HasValue)
            {
                MapCoordToScreen(req.ToX.Value, req.ToY.Value, req.CoordSpace, winRect, out endX, out endY);
            }
            else if (req.DeltaX.HasValue || req.DeltaY.HasValue)
            {
                endX = startX + (int)Math.Round(req.DeltaX.HasValue ? req.DeltaX.Value : 0.0);
                endY = startY + (int)Math.Round(req.DeltaY.HasValue ? req.DeltaY.Value : 0.0);
            }
            else
            {
                error = "ERROR: provide `to_ref`, (`to_x`, `to_y`), or (`dx`, `dy`)";
                return false;
            }

            target.Pid = pid > 0 ? pid : ResolvePid(rootHwnd);
            target.RootHwnd = rootHwnd;
            target.FromEntry = fromEntry;
            target.StartX = startX;
            target.StartY = startY;
            target.EndX = endX;
            target.EndY = endY;
            return true;
        }

        private static bool TryDragSliderViaRangeValue(DragTarget target, out string result)
        {
            result = null;
            if (target.FromEntry == null || target.FromEntry.Element == null)
            {
                return false;
            }

            try
            {
                object patObj;
                if (!target.FromEntry.Element.TryGetCurrentPattern(RangeValuePattern.Pattern, out patObj))
                {
                    return false;
                }

                RangeValuePattern rangePat = (RangeValuePattern)patObj;
                if (rangePat.Current.IsReadOnly)
                {
                    return false;
                }

                Rect bounds = ReadElementBoundsSafe(target.FromEntry.Element);
                if (IsEmptyOrInvalid(bounds))
                {
                    return false;
                }

                double minVal = rangePat.Current.Minimum;
                double maxVal = rangePat.Current.Maximum;
                double curVal = rangePat.Current.Value;
                if (maxVal <= minVal)
                {
                    return false;
                }

                bool horizontal = bounds.Width >= bounds.Height;
                double ratio = horizontal
                    ? (target.EndX - target.StartX) / bounds.Width
                    : (target.EndY - target.StartY) / bounds.Height;

                double nextVal = curVal + (ratio * (maxVal - minVal));
                nextVal = Math.Max(minVal, Math.Min(maxVal, nextVal));
                rangePat.SetValue(nextVal);

                result = string.Format(
                    CultureInfo.InvariantCulture,
                    "ok: slider {0} updated via RangeValuePattern ({1:F2} -> {2:F2})",
                    target.FromEntry.RefId,
                    curVal,
                    nextVal);
                return true;
            }
            catch (ElementNotEnabledException)
            {
                return false;
            }
            catch (InvalidOperationException)
            {
                return false;
            }
            catch (COMException)
            {
                return false;
            }
        }

        private static string PostStepDrag(DragTarget target, DragRequest req, double dist)
        {
            ButtonMessages msgs = ResolveMouseButton(req.Button);
            int durationMs = Math.Max(60, Math.Min(req.DurationMs <= 0 ? 260 : req.DurationMs, 4000));
            int steps = Math.Max(2, Math.Min(req.Steps <= 0 ? 12 : req.Steps, 60));
            int holdMs = Math.Max(0, Math.Min(req.HoldMs, 1000));

            Win32Native.POINT startClient;
            IntPtr childHwnd = Win32Native.ResolveDeepChildFromScreenPoint(
                target.RootHwnd,
                target.StartX,
                target.StartY,
                out startClient);

            Win32Native.POINT endClient;
            endClient.X = target.EndX;
            endClient.Y = target.EndY;
            Win32Native.ScreenToClient(childHwnd, ref endClient);

            CursorReporter.ReportDrag(
                target.Pid,
                target.RootHwnd,
                target.StartX,
                target.StartY,
                target.EndX,
                target.EndY,
                durationMs,
                string.Format("静默拖拽 {0}px", (int)Math.Round(dist)),
                holdMs);

            IntPtr startLParam = Win32Native.MakeLParam(startClient.X, startClient.Y);
            IntPtr lastLParam = startLParam;

            if (!Win32Native.PostMessageW(childHwnd, msgs.Down, new IntPtr(msgs.KeyFlag), startLParam))
            {
                return FormatPostMessageError(childHwnd, "drag down");
            }

            if (holdMs > 0)
            {
                string holdAbortErr;
                if (!SleepWithAbortCheck(holdMs, out holdAbortErr))
                {
                    Win32Native.PostMessageW(childHwnd, msgs.Up, IntPtr.Zero, lastLParam);
                    return holdAbortErr;
                }
            }

            // Pace drag steps against wall-clock Stopwatch so real widget movement matches
            // quiet-cursor's smoothstep animation timeline (avoiding Thread.Sleep 15.6ms drift).
            Stopwatch dragClock = Stopwatch.StartNew();
            for (int i = 1; i <= steps; i++)
            {
                string abortReason;
                string abortSource;
                if (IpcPaths.IsAbortActive(out abortReason, out abortSource))
                {
                    Win32Native.PostMessageW(childHwnd, msgs.Up, IntPtr.Zero, lastLParam);
                    return "ERROR: EMERGENCY_STOP active (" + abortReason + ") during drag; released mouse button";
                }

                double rawT = (double)i / steps;
                long targetElapsedMs = (long)Math.Round(rawT * durationMs);
                long remainMs = targetElapsedMs - dragClock.ElapsedMilliseconds;
                if (remainMs > 2)
                {
                    Thread.Sleep((int)remainMs);
                }

                double easedT = rawT * rawT * (3.0 - (2.0 * rawT));
                int cx = (int)Math.Round(startClient.X + ((endClient.X - startClient.X) * easedT));
                int cy = (int)Math.Round(startClient.Y + ((endClient.Y - startClient.Y) * easedT));
                lastLParam = Win32Native.MakeLParam(cx, cy);

                if (!Win32Native.PostMessageW(childHwnd, Win32Native.WM_MOUSEMOVE, new IntPtr(msgs.KeyFlag), lastLParam))
                {
                    Win32Native.PostMessageW(childHwnd, msgs.Up, IntPtr.Zero, lastLParam);
                    return FormatPostMessageError(childHwnd, "drag move");
                }
            }

            IntPtr endLParam = Win32Native.MakeLParam(endClient.X, endClient.Y);
            if (!Win32Native.PostMessageW(childHwnd, msgs.Up, IntPtr.Zero, endLParam))
            {
                return FormatPostMessageError(childHwnd, "drag up");
            }

            return string.Format(
                "ok: silent drag ({0},{1}) -> ({2},{3}) ({4}px, {5} steps, child=0x{6:X}, button={7})",
                target.StartX,
                target.StartY,
                target.EndX,
                target.EndY,
                (int)Math.Round(dist),
                steps,
                childHwnd.ToInt64(),
                msgs.NormalizedName);
        }

        private static bool SleepWithAbortCheck(int totalMs, out string error)
        {
            error = null;
            int elapsed = 0;
            while (elapsed < totalMs)
            {
                string abortReason;
                string abortSource;
                if (IpcPaths.IsAbortActive(out abortReason, out abortSource))
                {
                    error = "ERROR: EMERGENCY_STOP active (" + abortReason + ") during drag hold; released mouse button";
                    return false;
                }
                int slice = Math.Min(40, totalMs - elapsed);
                Thread.Sleep(slice);
                elapsed += slice;
            }
            return true;
        }

        private static ButtonMessages ResolveMouseButton(string rawButton)
        {
            string norm = (rawButton ?? string.Empty).Trim().ToLowerInvariant();
            ButtonMessages msgs = new ButtonMessages();
            if (norm == "right" || norm == "r")
            {
                msgs.Down = Win32Native.WM_RBUTTONDOWN;
                msgs.DoubleClick = Win32Native.WM_RBUTTONDBLCLK;
                msgs.Up = Win32Native.WM_RBUTTONUP;
                msgs.KeyFlag = Win32Native.MK_RBUTTON;
                msgs.NormalizedName = "right";
                return msgs;
            }
            if (norm == "middle" || norm == "m")
            {
                msgs.Down = Win32Native.WM_MBUTTONDOWN;
                msgs.DoubleClick = Win32Native.WM_MBUTTONDBLCLK;
                msgs.Up = Win32Native.WM_MBUTTONUP;
                msgs.KeyFlag = Win32Native.MK_MBUTTON;
                msgs.NormalizedName = "middle";
                return msgs;
            }
            msgs.Down = Win32Native.WM_LBUTTONDOWN;
            msgs.DoubleClick = Win32Native.WM_LBUTTONDBLCLK;
            msgs.Up = Win32Native.WM_LBUTTONUP;
            msgs.KeyFlag = Win32Native.MK_LBUTTON;
            msgs.NormalizedName = "left";
            return msgs;
        }

        private static bool TryResolvePageKey(string direction, out int vk, out string keyLabel)
        {
            string norm = (direction ?? string.Empty).Trim().ToLowerInvariant();
            if (string.IsNullOrEmpty(norm) || norm == "down" || norm == "pagedown" || norm == "next")
            {
                vk = Win32Native.VK_NEXT;
                keyLabel = "PageDown";
                return true;
            }
            if (norm == "up" || norm == "pageup" || norm == "prior")
            {
                vk = Win32Native.VK_PRIOR;
                keyLabel = "PageUp";
                return true;
            }
            if (norm == "top" || norm == "home")
            {
                vk = Win32Native.VK_HOME;
                keyLabel = "Home";
                return true;
            }
            if (norm == "bottom" || norm == "end")
            {
                vk = Win32Native.VK_END;
                keyLabel = "End";
                return true;
            }
            vk = 0;
            keyLabel = string.Empty;
            return false;
        }

        public static void MapCoordToScreen(
            double x,
            double y,
            string coordSpace,
            Win32Native.RECT winRect,
            out int screenX,
            out int screenY)
        {
            string space = (coordSpace ?? string.Empty).Trim().ToLowerInvariant();
            if (space == "screen")
            {
                screenX = (int)Math.Round(x);
                screenY = (int)Math.Round(y);
                return;
            }
            screenX = winRect.Left + (int)Math.Round(x);
            screenY = winRect.Top + (int)Math.Round(y);
        }

        public static Rect ReadElementBoundsSafe(AutomationElement el)
        {
            if (el == null)
            {
                return Rect.Empty;
            }
            try
            {
                return el.Current.BoundingRectangle;
            }
            catch (ElementNotAvailableException)
            {
                return Rect.Empty;
            }
            catch (InvalidOperationException)
            {
                return Rect.Empty;
            }
            catch (COMException)
            {
                return Rect.Empty;
            }
        }

        public static bool IsEmptyOrInvalid(Rect rect)
        {
            return rect.IsEmpty
                || double.IsInfinity(rect.Width)
                || double.IsInfinity(rect.Height)
                || rect.Width <= 0
                || rect.Height <= 0;
        }

        private static int ResolvePid(IntPtr hWnd)
        {
            uint pid;
            Win32Native.GetWindowThreadProcessId(hWnd, out pid);
            return (int)pid;
        }

        private static string FormatPostMessageError(IntPtr hWnd, string op)
        {
            int win32Err = Marshal.GetLastWin32Error();
            if (win32Err == Win32Native.ERROR_ACCESS_DENIED)
            {
                return "ERROR: PostMessageW " + op + " access denied (UIPI: target window appears elevated as Administrator)";
            }
            return string.Format(
                "ERROR: PostMessageW {0} failed on 0x{1:X} (win32={2})",
                op,
                hWnd.ToInt64(),
                win32Err);
        }
    }
}
