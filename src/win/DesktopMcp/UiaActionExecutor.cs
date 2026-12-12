using System;
using System.Collections.Generic;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows;
using System.Windows.Automation;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    internal sealed class PressRequest
    {
        public string RefId;
        public string CaptureId;
        public string Action;
        public string Expect;
        public bool FallbackClick;
        public int Pid;
        public long WindowArg;
        public double? X;
        public double? Y;
        public string CoordSpace;
        public string Button;
        public int ClickCount;

        public PressRequest()
        {
            FallbackClick = true;
            CoordSpace = "window";
            Button = "left";
            ClickCount = 1;
        }
    }

    internal sealed class ScrollRequest
    {
        public string RefId;
        public int Pid;
        public long WindowArg;
        public double? ToNormalized;
        public string Direction;
        public string Mode;
        public string Axis;
        public double? Amount;
        public int? Pixels;
        public double? X;
        public double? Y;
        public string CoordSpace;

        public ScrollRequest()
        {
            Direction = "down";
            Mode = "uia";
            Axis = "vertical";
            CoordSpace = "window";
        }
    }

    internal sealed class UiaActionExecutor
    {
        private static readonly int[] SetValueVerifyDelaysMs = new int[] { 0, 30, 60, 100 };
        private readonly ElementRegistry _registry;

        public UiaActionExecutor(ElementRegistry registry)
        {
            _registry = registry;
        }

        public string Press(string refId, string action)
        {
            PressRequest req = new PressRequest();
            req.RefId = refId;
            req.Action = action;
            return Press(req);
        }

        public string Press(PressRequest req)
        {
            if (req == null)
            {
                return "ERROR: invalid press request";
            }

            string abortErr;
            if (!SafetyGuard.CheckAbortOrError("press", out abortErr))
            {
                return abortErr;
            }

            string reqAction = (req.Action ?? string.Empty).Trim();
            if (IsForbiddenFocusAction(reqAction))
            {
                return "ERROR: " + reqAction + " is blocked by silent-mode policy (never raise or focus windows)";
            }

            if (!string.IsNullOrWhiteSpace(req.CaptureId))
            {
                string capErr;
                CaptureRegistry.ValidateFresh(req.CaptureId, 30.0, out capErr);
                if (capErr != null)
                {
                    return capErr;
                }
            }

            if (string.IsNullOrWhiteSpace(req.RefId))
            {
                return PressByCoordinates(req);
            }

            VisualRegionEntry vEntry = VisualPerception.ResolveVisualRef(req.RefId);
            if (vEntry != null)
            {
                if (!string.IsNullOrWhiteSpace(vEntry.CaptureId))
                {
                    string vCapErr;
                    CaptureRegistry.ValidateFresh(vEntry.CaptureId, 60.0, out vCapErr);
                    if (vCapErr != null) return vCapErr;
                }
                int cx = vEntry.ScreenBounds.Left + (vEntry.ScreenBounds.Width / 2);
                int cy = vEntry.ScreenBounds.Top + (vEntry.ScreenBounds.Height / 2);
                PressRequest coordReq = new PressRequest();
                coordReq.Pid = vEntry.Pid;
                coordReq.WindowArg = vEntry.Hwnd != IntPtr.Zero ? vEntry.Hwnd.ToInt64() : req.WindowArg;
                coordReq.X = cx;
                coordReq.Y = cy;
                coordReq.CoordSpace = "screen";
                coordReq.Button = req.Button;
                coordReq.ClickCount = req.ClickCount;
                return PressByCoordinates(coordReq) + " [via " + vEntry.RefId + " " + vEntry.Source + "]";
            }

            ElementEntry entry = _registry.Resolve(req.RefId);
            if (entry == null)
            {
                return "ERROR: unknown ref " + req.RefId + " - call `tree`, `find`, or `perceive` first";
            }

            IntPtr rootHwnd = ResolveEntryWindowHwnd(entry);
            string guardErr;
            if (!SafetyGuard.CheckAllowedOrError(entry.Pid, rootHwnd, "press", out guardErr))
            {
                return guardErr;
            }
            string riskErr = RiskIsolationGuard.CheckMutatingAction(entry.Pid, rootHwnd, "press", entry.Description);
            if (riskErr != null)
            {
                return riskErr;
            }

            string expectErr = CheckExpectMatch(entry, req.Expect);
            if (expectErr != null)
            {
                return expectErr;
            }

            TryScrollIntoViewIfOffscreen(entry.Element);
            Rect bounds = BackgroundInputDispatcher.ReadElementBoundsSafe(entry.Element);

            if (string.Equals(reqAction, "click", StringComparison.OrdinalIgnoreCase))
            {
                return PressElementByClick(entry, rootHwnd, bounds, req.Button, req.ClickCount, "click");
            }

            string uiaErr;
            bool allowFallback = false;
            using (ForegroundFocusGuard pressGuard = ForegroundFocusGuard.Acquire(entry.Pid, rootHwnd, "quiet_win_uia_press", 140))
            {
                try
                {
                    string invokedName;
                    if (TryPerformPress(entry.Element, reqAction, out invokedName, out uiaErr))
                    {
                        CursorReporter.ReportElementAction("press", entry.Pid, rootHwnd, bounds, invokedName);
                        return string.Format("ok: {0} on {1} -> {2}", invokedName, entry.RefId, entry.Description);
                    }
                    allowFallback = true;
                }
                catch (ElementNotEnabledException ex)
                {
                    return "ERROR: element is disabled (" + ex.Message + ")";
                }
                catch (UnauthorizedAccessException)
                {
                    return "ERROR: access denied (target window appears to run elevated as Administrator; silent UIA control requires matching privileges)";
                }
                catch (InvalidOperationException ex)
                {
                    uiaErr = "ERROR: press operation invalid (" + ex.Message + ")";
                    allowFallback = true;
                }
                catch (COMException ex)
                {
                    if (IsAccessDeniedComError(ex))
                    {
                        return FormatComError("press", ex);
                    }
                    uiaErr = FormatComError("press", ex);
                    allowFallback = true;
                }
            }

            if (allowFallback && req.FallbackClick && rootHwnd != IntPtr.Zero)
            {
                string minimizedErr = CheckNotMinimizedForClick(rootHwnd);
                if (minimizedErr != null)
                {
                    return minimizedErr;
                }
                if (!BackgroundInputDispatcher.IsEmptyOrInvalid(bounds))
                {
                    return PressElementByClick(entry, rootHwnd, bounds, req.Button, req.ClickCount, "click-fallback");
                }
            }
            return uiaErr;
        }

        public string SetValue(string refId, string text)
        {
            return SetValue(refId, text, string.Empty);
        }

        public string SetValue(string refId, string text, string expect)
        {
            string abortErr;
            if (!SafetyGuard.CheckAbortOrError("set", out abortErr))
            {
                return abortErr;
            }

            ElementEntry entry = _registry.Resolve(refId);
            if (entry == null)
            {
                return "ERROR: unknown ref " + refId + " - call `tree` or `find` first";
            }

            IntPtr rootHwnd = ResolveEntryWindowHwnd(entry);
            string guardErr;
            if (!SafetyGuard.CheckAllowedOrError(entry.Pid, rootHwnd, "set", out guardErr))
            {
                return guardErr;
            }
            string riskErr = RiskIsolationGuard.CheckMutatingAction(entry.Pid, rootHwnd, "set", text);
            if (riskErr != null)
            {
                return riskErr;
            }

            string expectErr = CheckExpectMatch(entry, expect);
            if (expectErr != null)
            {
                return expectErr;
            }

            string safeText = text ?? string.Empty;
            Rect bounds = BackgroundInputDispatcher.ReadElementBoundsSafe(entry.Element);
            string result;
            using (ForegroundFocusGuard setGuard = ForegroundFocusGuard.Acquire(entry.Pid, rootHwnd, "quiet_win_set", 120))
            {
                try
                {
                    // Avoid UIAutomationCore's Win32 EDIT ValuePattern.SetValue proxy calling SetFocus and raising
                    // background windows: for native Win32/WinForms EDIT HWNDs in non-foreground windows, try
                    // pure WM_SETTEXT + WM_GETTEXT read-back first before falling back to ValuePattern.
                    int nativeEditHandle = 0;
                    try { nativeEditHandle = entry.Element.Current.NativeWindowHandle; } catch { nativeEditHandle = 0; }
                    bool triedNativeFirst = false;
                    result = string.Empty;
                    if (nativeEditHandle != 0 && (rootHwnd == IntPtr.Zero || rootHwnd != Win32Native.GetForegroundWindow()))
                    {
                        string editCls = Win32Native.GetWindowClassName(new IntPtr(nativeEditHandle));
                        if (!string.IsNullOrEmpty(editCls) && editCls.IndexOf("EDIT", StringComparison.OrdinalIgnoreCase) >= 0)
                        {
                            triedNativeFirst = true;
                            result = SetViaNativeHwnd(entry, safeText);
                        }
                    }

                    if (!triedNativeFirst || !result.StartsWith("ok:", StringComparison.Ordinal))
                    {
                        object patObj;
                        if (entry.Element.TryGetCurrentPattern(ValuePattern.Pattern, out patObj))
                        {
                            result = SetViaValuePattern(entry, (ValuePattern)patObj, safeText);
                        }
                        else if (!triedNativeFirst)
                        {
                            result = SetViaNativeHwnd(entry, safeText);
                        }
                    }
                }
                catch (ElementNotEnabledException ex)
                {
                    return "ERROR: element is disabled (" + ex.Message + ")";
                }
                catch (InvalidOperationException ex)
                {
                    return "ERROR: set operation invalid (" + ex.Message + ")";
                }
                catch (UnauthorizedAccessException)
                {
                    return "ERROR: access denied (target window appears to run elevated as Administrator; silent UIA write requires matching privileges)";
                }
                catch (COMException ex)
                {
                    return FormatComError("set", ex);
                }
            }

            if (result.StartsWith("ok:", StringComparison.Ordinal))
            {
                CursorReporter.ReportElementAction("set", entry.Pid, rootHwnd, bounds, "写入文本");
            }
            return result;
        }

        public string Menu(int pid, long windowArg, string clickPath)
        {
            string trimmed = (clickPath ?? string.Empty).Trim();
            if (trimmed.Length > 0)
            {
                string abortErr;
                if (!SafetyGuard.CheckAbortOrError("menu", out abortErr))
                {
                    return abortErr;
                }
            }

            int resolvedIdx;
            string error;
            IntPtr hWnd = UiaTreeBuilder.ResolveWindowHandle(pid, windowArg, out resolvedIdx, out error);
            if (hWnd == IntPtr.Zero)
            {
                return error;
            }

            int effectivePid = pid > 0 ? pid : ResolvePid(hWnd);
            if (trimmed.Length > 0)
            {
                string guardErr;
                if (!SafetyGuard.CheckAllowedOrError(effectivePid, hWnd, "menu", out guardErr))
                {
                    return guardErr;
                }
            }

            AutomationElement winEl;
            try
            {
                winEl = AutomationElement.FromHandle(hWnd);
            }
            catch (Exception ex)
            {
                return "ERROR: failed to attach UIA to window: " + ex.Message;
            }

            AutomationElement menuBar = FindAppMenuBar(winEl);
            if (menuBar == null)
            {
                return "ERROR: no MenuBar found in target window (wid=0x" + hWnd.ToInt64().ToString("X") + ")";
            }

            if (trimmed.Length == 0)
            {
                List<string> paths = new List<string>();
                CollectMenuPaths(menuBar, new List<string>(), 0, paths);
                return paths.Count == 0 ? "(no menu items found)" : string.Join("\n", paths.ToArray());
            }

            string[] parts = SplitMenuPath(trimmed);
            if (parts.Length == 0)
            {
                return "ERROR: invalid click_path";
            }

            try
            {
                string result;
                using (ForegroundFocusGuard menuGuard = ForegroundFocusGuard.Acquire(effectivePid, hWnd, "quiet_win_menu", 220))
                {
                    result = InvokeMenuPath(winEl, menuBar, parts);
                }
                if (result.StartsWith("ok:", StringComparison.Ordinal))
                {
                    CursorReporter.ReportWindowAction("menu", effectivePid, hWnd, "菜单: " + UiaTreeBuilder.Clamp(trimmed, 24));
                }
                return result;
            }
            catch (ElementNotEnabledException ex)
            {
                return "ERROR: menu item is disabled (" + ex.Message + ")";
            }
            catch (InvalidOperationException ex)
            {
                return "ERROR: menu action invalid (" + ex.Message + ")";
            }
            catch (UnauthorizedAccessException)
            {
                return "ERROR: access denied (target window appears to run elevated as Administrator)";
            }
            catch (COMException ex)
            {
                return FormatComError("menu", ex);
            }
        }

        public string Scroll(string refId, double? toNormalized, string direction)
        {
            ScrollRequest req = new ScrollRequest();
            req.RefId = refId;
            req.ToNormalized = toNormalized;
            if (!string.IsNullOrWhiteSpace(direction))
            {
                req.Direction = direction;
            }
            req.Mode = "uia";
            return Scroll(req);
        }

        public string Scroll(ScrollRequest req)
        {
            if (req == null)
            {
                return "ERROR: invalid scroll request";
            }

            string abortErr;
            if (!SafetyGuard.CheckAbortOrError("scroll", out abortErr))
            {
                return abortErr;
            }

            string mode = string.IsNullOrWhiteSpace(req.Mode) ? "uia" : req.Mode.Trim().ToLowerInvariant();
            string dir = string.IsNullOrWhiteSpace(req.Direction) ? "down" : req.Direction.Trim().ToLowerInvariant();
            string axis = string.IsNullOrWhiteSpace(req.Axis) ? "vertical" : req.Axis.Trim().ToLowerInvariant();

            if (mode != "uia" && mode != "wheel" && mode != "page_key")
            {
                return "ERROR: unsupported scroll mode '" + mode + "'; supported: uia, wheel, page_key";
            }

            ElementEntry entry = null;
            if (!string.IsNullOrWhiteSpace(req.RefId))
            {
                entry = _registry.Resolve(req.RefId);
                if (entry == null)
                {
                    return "ERROR: unknown ref " + req.RefId + " - call `tree` or `find` first";
                }
            }

            int effectivePid;
            IntPtr hWnd;
            string resolveErr;
            if (!TryResolveScrollWindow(req, entry, out effectivePid, out hWnd, out resolveErr))
            {
                return resolveErr;
            }

            string guardErr;
            if (!SafetyGuard.CheckAllowedOrError(effectivePid, hWnd, "scroll", out guardErr))
            {
                return guardErr;
            }

            if (string.Equals(dir, "visible", StringComparison.Ordinal))
            {
                return ScrollEntryIntoView(entry, effectivePid, hWnd);
            }

            if (mode == "uia")
            {
                if (entry == null)
                {
                    return "ERROR: ref is required for mode='uia' (or pass mode='wheel' / mode='page_key' with pid)";
                }
                return ScrollViaUiaMode(entry, effectivePid, hWnd, req.ToNormalized, dir, axis);
            }

            int screenX;
            int screenY;
            string ptErr;
            if (!TryResolveTargetPoint(req.X, req.Y, req.CoordSpace, entry, hWnd, out screenX, out screenY, out ptErr))
            {
                return ptErr;
            }

            if (mode == "wheel")
            {
                int signedDelta = ComputeWheelDelta(dir, axis, req.Amount, req.Pixels);
                string detail;
                if (!BackgroundInputDispatcher.PostWheel(hWnd, screenX, screenY, axis, signedDelta, out detail))
                {
                    return detail;
                }
                CursorReporter.ReportPointAction("scroll", effectivePid, hWnd, screenX, screenY, null, "滚轮 " + dir);
                return "ok: silent wheel scroll (" + detail + ")";
            }

            int repeatCount = req.Amount.HasValue
                ? Math.Max(1, Math.Min(20, (int)Math.Round(req.Amount.Value)))
                : 1;
            string pageDetail;
            if (!BackgroundInputDispatcher.PostPageKey(hWnd, screenX, screenY, dir, repeatCount, out pageDetail))
            {
                return pageDetail;
            }
            CursorReporter.ReportPointAction("scroll", effectivePid, hWnd, screenX, screenY, null, "翻页 " + dir);
            return "ok: silent page_key scroll (" + pageDetail + ")";
        }

        public string Drag(DragRequest req)
        {
            return BackgroundInputDispatcher.ExecuteDrag(_registry, req);
        }

        private string PressByCoordinates(PressRequest req)
        {
            if (req.Pid <= 0 && req.WindowArg < 65536L)
            {
                return "ERROR: provide `ref` or (`pid`, `x`, `y`) for `press`";
            }
            if (!req.X.HasValue || !req.Y.HasValue)
            {
                return "ERROR: `x` and `y` are required when omitting `ref`";
            }

            int resolvedIdx;
            string resolveErr;
            IntPtr hWnd = UiaTreeBuilder.ResolveWindowHandle(req.Pid, req.WindowArg, out resolvedIdx, out resolveErr);
            if (hWnd == IntPtr.Zero)
            {
                return resolveErr;
            }

            int effectivePid = req.Pid > 0 ? req.Pid : ResolvePid(hWnd);
            string guardErr;
            if (!SafetyGuard.CheckAllowedOrError(effectivePid, hWnd, "press", out guardErr))
            {
                return guardErr;
            }

            string minimizedErr = CheckNotMinimizedForClick(hWnd);
            if (minimizedErr != null)
            {
                return minimizedErr;
            }

            Win32Native.RECT winRect;
            if (!Win32Native.GetWindowRect(hWnd, out winRect))
            {
                return "ERROR: GetWindowRect failed for coordinate press";
            }

            int screenX;
            int screenY;
            BackgroundInputDispatcher.MapCoordToScreen(req.X.Value, req.Y.Value, req.CoordSpace, winRect, out screenX, out screenY);

            string detail;
            using (ForegroundFocusGuard clickGuard = ForegroundFocusGuard.Acquire(effectivePid, hWnd, "quiet_win_click", 220))
            {
                if (!BackgroundInputDispatcher.PostClick(hWnd, screenX, screenY, req.Button, req.ClickCount, out detail))
                {
                    return detail;
                }
            }

            CursorReporter.ReportPointAction("press", effectivePid, hWnd, screenX, screenY, null, "静默点击");
            return string.Format("ok: silent click at ({0},{1}) ({2})", screenX, screenY, detail);
        }

        private static string CheckNotMinimizedForClick(IntPtr hWnd)
        {
            if (hWnd != IntPtr.Zero && Win32Native.IsIconic(hWnd))
            {
                return "ERROR: target window is minimized (IsIconic) and has no valid client coordinates; restore it or wake via `quietwin moveinto` first";
            }
            return null;
        }

        private static string PressElementByClick(
            ElementEntry entry,
            IntPtr rootHwnd,
            Rect bounds,
            string button,
            int clickCount,
            string labelPrefix)
        {
            if (rootHwnd == IntPtr.Zero)
            {
                return "ERROR: cannot click " + entry.RefId + " (missing window handle)";
            }

            string minimizedErr = CheckNotMinimizedForClick(rootHwnd);
            if (minimizedErr != null)
            {
                return minimizedErr;
            }

            if (BackgroundInputDispatcher.IsEmptyOrInvalid(bounds))
            {
                return "ERROR: cannot click " + entry.RefId + " (missing BoundingRectangle)";
            }

            int cx = (int)Math.Round(bounds.X + (bounds.Width / 2.0));
            int cy = (int)Math.Round(bounds.Y + (bounds.Height / 2.0));
            string detail;
            using (ForegroundFocusGuard clickGuard = ForegroundFocusGuard.Acquire(entry.Pid, rootHwnd, "quiet_win_click", 220))
            {
                if (!BackgroundInputDispatcher.PostClick(rootHwnd, cx, cy, button, clickCount, out detail))
                {
                    return detail;
                }
            }

            CursorReporter.ReportElementAction("press", entry.Pid, rootHwnd, bounds, "点击");
            return string.Format("ok: {0} on {1} ({2}) -> {3}", labelPrefix, entry.RefId, detail, entry.Description);
        }

        private static string ScrollEntryIntoView(ElementEntry entry, int pid, IntPtr hWnd)
        {
            if (entry == null)
            {
                return "ERROR: `ref` is required for direction='visible'";
            }
            try
            {
                object itemPatObj;
                if (!entry.Element.TryGetCurrentPattern(ScrollItemPattern.Pattern, out itemPatObj))
                {
                    return "ERROR: element " + entry.RefId + " does not support ScrollItemPattern";
                }
                ((ScrollItemPattern)itemPatObj).ScrollIntoView();
                Rect bounds = BackgroundInputDispatcher.ReadElementBoundsSafe(entry.Element);
                CursorReporter.ReportElementAction("scroll", pid, hWnd, bounds, "滚动可见");
                return "ok: scrolled " + entry.RefId + " into view silently";
            }
            catch (InvalidOperationException ex)
            {
                return "ERROR: scroll into view failed (" + ex.Message + ")";
            }
            catch (UnauthorizedAccessException)
            {
                return "ERROR: access denied (target window appears to run elevated as Administrator)";
            }
            catch (COMException ex)
            {
                return FormatComError("scroll", ex);
            }
        }

        private static string ScrollViaUiaMode(
            ElementEntry entry,
            int pid,
            IntPtr hWnd,
            double? toNormalized,
            string dir,
            string axis)
        {
            try
            {
                object scrollPatObj;
                if (!entry.Element.TryGetCurrentPattern(ScrollPattern.Pattern, out scrollPatObj))
                {
                    return "ERROR: element " + entry.RefId + " does not support ScrollPattern (try mode='wheel' or direction='visible')";
                }
                string res = ScrollViaScrollPattern(entry.RefId, (ScrollPattern)scrollPatObj, toNormalized, dir, axis);
                if (res.StartsWith("ok:", StringComparison.Ordinal))
                {
                    Rect bounds = BackgroundInputDispatcher.ReadElementBoundsSafe(entry.Element);
                    CursorReporter.ReportElementAction("scroll", pid, hWnd, bounds, "UIA 滚动");
                }
                return res;
            }
            catch (InvalidOperationException ex)
            {
                return "ERROR: scroll failed (" + ex.Message + ")";
            }
            catch (UnauthorizedAccessException)
            {
                return "ERROR: access denied (target window appears to run elevated as Administrator)";
            }
            catch (COMException ex)
            {
                return FormatComError("scroll", ex);
            }
        }

        private static bool TryResolveScrollWindow(
            ScrollRequest req,
            ElementEntry entry,
            out int pid,
            out IntPtr hWnd,
            out string error)
        {
            pid = 0;
            hWnd = IntPtr.Zero;
            error = null;

            if (entry != null)
            {
                pid = entry.Pid;
                hWnd = ResolveEntryWindowHwnd(entry);
                if (hWnd != IntPtr.Zero)
                {
                    if (pid <= 0) pid = ResolvePid(hWnd);
                    return true;
                }
            }

            if (req.Pid <= 0 && req.WindowArg < 65536L)
            {
                error = "ERROR: provide `ref` or `pid` (with optional `window`) for `scroll`";
                return false;
            }

            int resolvedIdx;
            hWnd = UiaTreeBuilder.ResolveWindowHandle(req.Pid, req.WindowArg, out resolvedIdx, out error);
            if (hWnd == IntPtr.Zero)
            {
                return false;
            }
            pid = req.Pid > 0 ? req.Pid : ResolvePid(hWnd);
            return true;
        }

        private static bool TryResolveTargetPoint(
            double? optX,
            double? optY,
            string coordSpace,
            ElementEntry entry,
            IntPtr hWnd,
            out int screenX,
            out int screenY,
            out string error)
        {
            screenX = 0;
            screenY = 0;
            error = null;

            Win32Native.RECT winRect;
            if (!Win32Native.GetWindowRect(hWnd, out winRect))
            {
                error = "ERROR: GetWindowRect failed for scroll target";
                return false;
            }

            if (optX.HasValue && optY.HasValue)
            {
                BackgroundInputDispatcher.MapCoordToScreen(optX.Value, optY.Value, coordSpace, winRect, out screenX, out screenY);
                return true;
            }

            if (entry != null)
            {
                Rect bounds = BackgroundInputDispatcher.ReadElementBoundsSafe(entry.Element);
                if (!BackgroundInputDispatcher.IsEmptyOrInvalid(bounds))
                {
                    screenX = (int)Math.Round(bounds.X + (bounds.Width / 2.0));
                    screenY = (int)Math.Round(bounds.Y + (bounds.Height / 2.0));
                    return true;
                }
            }

            screenX = winRect.Left + (winRect.Width / 2);
            screenY = winRect.Top + (winRect.Height / 2);
            return true;
        }

        private static int ComputeWheelDelta(string dir, string axis, double? amount, int? pixels)
        {
            int magnitude;
            if (pixels.HasValue && Math.Abs(pixels.Value) > 0)
            {
                magnitude = Math.Max(30, Math.Abs(pixels.Value));
            }
            else if (dir == "top" || dir == "bottom")
            {
                double notches = amount.HasValue ? Math.Max(1.0, amount.Value) : 12.0;
                magnitude = (int)Math.Round(notches * Win32Native.WHEEL_DELTA);
            }
            else
            {
                double notches = amount.HasValue ? Math.Max(0.25, amount.Value) : 3.0;
                magnitude = Math.Max(30, (int)Math.Round(notches * Win32Native.WHEEL_DELTA));
            }

            bool isHorizontal = string.Equals(axis, "horizontal", StringComparison.OrdinalIgnoreCase)
                || dir == "left"
                || dir == "right";
            if (isHorizontal)
            {
                return (dir == "left") ? -magnitude : magnitude;
            }
            return (dir == "up" || dir == "top") ? magnitude : -magnitude;
        }

        private static string CheckExpectMatch(ElementEntry entry, string expect)
        {
            string trimmed = (expect ?? string.Empty).Trim();
            if (trimmed.Length == 0)
            {
                return null;
            }

            if (!string.IsNullOrEmpty(entry.Description)
                && entry.Description.IndexOf(trimmed, StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return null;
            }

            try
            {
                string liveName = entry.Element.Current.Name ?? string.Empty;
                if (liveName.IndexOf(trimmed, StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    return null;
                }
            }
            catch (Exception)
            {
            }

            return string.Format(
                "ERROR: expect guard rejected {0} (expected \"{1}\", got {2})",
                entry.RefId,
                trimmed,
                entry.Description);
        }

        private static void TryScrollIntoViewIfOffscreen(AutomationElement el)
        {
            try
            {
                if (!el.Current.IsOffscreen)
                {
                    return;
                }
                object itemPatObj;
                if (el.TryGetCurrentPattern(ScrollItemPattern.Pattern, out itemPatObj))
                {
                    ((ScrollItemPattern)itemPatObj).ScrollIntoView();
                }
            }
            catch (ElementNotAvailableException)
            {
            }
            catch (InvalidOperationException)
            {
            }
            catch (COMException)
            {
            }
        }

        private static IntPtr ResolveEntryWindowHwnd(ElementEntry entry)
        {
            if (entry == null)
            {
                return IntPtr.Zero;
            }
            if (entry.WindowHwnd != IntPtr.Zero && Win32Native.IsWindow(entry.WindowHwnd))
            {
                return entry.WindowHwnd;
            }

            try
            {
                int nativeHwnd = entry.Element.Current.NativeWindowHandle;
                if (nativeHwnd != 0)
                {
                    IntPtr hWnd = new IntPtr(nativeHwnd);
                    IntPtr root = Win32Native.GetAncestor(hWnd, Win32Native.GA_ROOT);
                    return root != IntPtr.Zero ? root : hWnd;
                }
            }
            catch (ElementNotAvailableException)
            {
            }
            catch (InvalidOperationException)
            {
            }
            catch (COMException)
            {
            }

            if (entry.Pid > 0)
            {
                List<WindowInfo> wins = UiaTreeBuilder.GetTopLevelWindows(entry.Pid);
                if (wins.Count > 0)
                {
                    return wins[0].Handle;
                }
            }
            return IntPtr.Zero;
        }

        private static bool TryPerformPress(AutomationElement el, string action, out string invokedName, out string error)
        {
            invokedName = string.Empty;
            error = null;

            string norm = action.ToLowerInvariant();
            bool explicitExpand = norm == "expand";
            bool explicitCollapse = norm == "collapse";
            bool explicitToggle = norm == "toggle";
            bool explicitSelect = norm == "select" || norm == "axpick";
            bool isDefault = norm.Length == 0 || norm == "axpress" || norm == "axconfirm" || norm == "invoke";

            if (!isDefault && !explicitExpand && !explicitCollapse && !explicitToggle && !explicitSelect)
            {
                error = string.Format("ERROR: unsupported action '{0}'; supported: AXPress/Invoke, click, Toggle, Select, Expand, Collapse", action);
                return false;
            }

            object pat;
            if (isDefault && el.TryGetCurrentPattern(InvokePattern.Pattern, out pat))
            {
                // Avoid UIAutomationCore's Win32 BUTTON proxy stealing foreground focus/raising background windows:
                // for native Win32/WinForms BUTTON HWNDs in non-foreground windows, send BM_CLICK directly with hard timeout.
                int nativeHandle = 0;
                try { nativeHandle = el.Current.NativeWindowHandle; } catch { nativeHandle = 0; }
                if (nativeHandle != 0)
                {
                    IntPtr btnHwnd = new IntPtr(nativeHandle);
                    string cls = Win32Native.GetWindowClassName(btnHwnd);
                    if (!string.IsNullOrEmpty(cls) && cls.IndexOf("BUTTON", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        IntPtr rootHwnd = Win32Native.GetAncestor(btnHwnd, Win32Native.GA_ROOT);
                        if (rootHwnd == IntPtr.Zero || rootHwnd != Win32Native.GetForegroundWindow())
                        {
                            IntPtr cmdRes;
                            IntPtr ok = Win32Native.SendMessageTimeoutW(
                                btnHwnd,
                                Win32Native.BM_CLICK,
                                IntPtr.Zero,
                                IntPtr.Zero,
                                Win32Native.SMTO_ABORTIFHUNG,
                                1500,
                                out cmdRes);
                            if (ok != IntPtr.Zero)
                            {
                                invokedName = "Invoke(BM_CLICK)";
                                return true;
                            }
                        }
                    }
                }
                ((InvokePattern)pat).Invoke();
                invokedName = "Invoke";
                return true;
            }
            if ((isDefault || explicitToggle) && el.TryGetCurrentPattern(TogglePattern.Pattern, out pat))
            {
                TogglePattern tp = (TogglePattern)pat;
                tp.Toggle();
                invokedName = "Toggle";
                return true;
            }
            if ((isDefault || explicitSelect) && el.TryGetCurrentPattern(SelectionItemPattern.Pattern, out pat))
            {
                ((SelectionItemPattern)pat).Select();
                invokedName = "Select";
                return true;
            }
            if ((isDefault || explicitExpand || explicitCollapse) && el.TryGetCurrentPattern(ExpandCollapsePattern.Pattern, out pat))
            {
                ExpandCollapsePattern ecp = (ExpandCollapsePattern)pat;
                if (explicitExpand)
                {
                    ecp.Expand();
                    invokedName = "Expand";
                }
                else if (explicitCollapse)
                {
                    ecp.Collapse();
                    invokedName = "Collapse";
                }
                else if (ecp.Current.ExpandCollapseState == ExpandCollapseState.Expanded)
                {
                    ecp.Collapse();
                    invokedName = "Collapse";
                }
                else
                {
                    ecp.Expand();
                    invokedName = "Expand";
                }
                return true;
            }

            error = "ERROR: element does not support Invoke, Toggle, SelectionItem, or ExpandCollapse pattern; supported: "
                + DescribeSupportedPatterns(el);
            return false;
        }

        private static string SetViaValuePattern(ElementEntry entry, ValuePattern vp, string text)
        {
            if (vp.Current.IsReadOnly)
            {
                return "ERROR: element ValuePattern is read-only";
            }

            vp.SetValue(text);
            string got = string.Empty;
            for (int i = 0; i < SetValueVerifyDelaysMs.Length; i++)
            {
                if (SetValueVerifyDelaysMs[i] > 0)
                {
                    Thread.Sleep(SetValueVerifyDelaysMs[i]);
                }
                got = vp.Current.Value ?? string.Empty;
                if (IsTextEquivalent(text, got))
                {
                    return string.Format("ok: {0} value set to {1} chars via ValuePattern (verified silently)", entry.RefId, text.Length);
                }
            }

            return string.Format("ERROR: value did not stick via ValuePattern (wrote {0} chars, read back {1} chars)", text.Length, got.Length);
        }

        private static string SetViaNativeHwnd(ElementEntry entry, string text)
        {
            int nativeHwnd = entry.Element.Current.NativeWindowHandle;
            if (nativeHwnd == 0)
            {
                return "ERROR: element does not support ValuePattern and has no NativeWindowHandle";
            }

            IntPtr hWnd = new IntPtr(nativeHwnd);
            IntPtr sendRes;
            IntPtr ok = Win32Native.SendMessageTimeoutW(
                hWnd,
                Win32Native.WM_SETTEXT,
                IntPtr.Zero,
                text,
                Win32Native.SMTO_ABORTIFHUNG,
                2000,
                out sendRes);

            if (ok == IntPtr.Zero)
            {
                int win32Err = Marshal.GetLastWin32Error();
                if (win32Err == Win32Native.ERROR_ACCESS_DENIED)
                {
                    return "ERROR: WM_SETTEXT access denied (target window appears to run elevated as Administrator)";
                }
                return "ERROR: WM_SETTEXT SendMessageTimeoutW failed (win32=" + win32Err + ")";
            }

            string readBack;
            if (!TryReadNativeWindowText(hWnd, out readBack))
            {
                return "ERROR: WM_SETTEXT sent, but WM_GETTEXT read-back failed";
            }

            if (!IsTextEquivalent(text, readBack))
            {
                return string.Format("ERROR: WM_SETTEXT value did not stick (wrote {0} chars, read back {1} chars)", text.Length, readBack.Length);
            }

            return string.Format("ok: {0} value set to {1} chars via WM_SETTEXT (verified silently)", entry.RefId, text.Length);
        }

        private static bool TryReadNativeWindowText(IntPtr hWnd, out string text)
        {
            text = string.Empty;
            IntPtr lenRes;
            IntPtr lenOk = Win32Native.SendMessageTimeoutW(
                hWnd,
                Win32Native.WM_GETTEXTLENGTH,
                IntPtr.Zero,
                (string)null,
                Win32Native.SMTO_ABORTIFHUNG,
                2000,
                out lenRes);

            if (lenOk == IntPtr.Zero)
            {
                return false;
            }

            int len = lenRes.ToInt32();
            if (len <= 0)
            {
                return true;
            }

            StringBuilder sb = new StringBuilder(len + 2);
            IntPtr getRes;
            IntPtr getOk = Win32Native.SendMessageTimeoutW(
                hWnd,
                Win32Native.WM_GETTEXT,
                new IntPtr(sb.Capacity),
                sb,
                Win32Native.SMTO_ABORTIFHUNG,
                2000,
                out getRes);

            if (getOk == IntPtr.Zero)
            {
                return false;
            }
            text = sb.ToString();
            return true;
        }

        private static string ScrollViaScrollPattern(
            string refId,
            ScrollPattern sp,
            double? toNormalized,
            string dir,
            string axis)
        {
            bool horizontal = string.Equals(axis, "horizontal", StringComparison.OrdinalIgnoreCase)
                || dir == "left"
                || dir == "right";

            if (horizontal)
            {
                if (!sp.Current.HorizontallyScrollable)
                {
                    return "ERROR: element " + refId + " is not horizontally scrollable";
                }
                double curH = Math.Max(0.0, sp.Current.HorizontalScrollPercent);
                double targetH = ComputeTargetPercent(curH, toNormalized, dir, true);
                sp.SetScrollPercent(targetH, ScrollPattern.NoScroll);
                return string.Format(
                    CultureInfo.InvariantCulture,
                    "ok: scrolled {0} horizontally {1:F1}% -> {2:F1}%",
                    refId,
                    curH,
                    targetH);
            }

            if (!sp.Current.VerticallyScrollable)
            {
                return "ERROR: element " + refId + " is not vertically scrollable";
            }

            double cur = Math.Max(0.0, sp.Current.VerticalScrollPercent);
            double target = ComputeTargetPercent(cur, toNormalized, dir, false);
            sp.SetScrollPercent(ScrollPattern.NoScroll, target);
            return string.Format(
                CultureInfo.InvariantCulture,
                "ok: scrolled {0} silently {1:F1}% -> {2:F1}%",
                refId,
                cur,
                target);
        }

        private static double ComputeTargetPercent(double current, double? toNormalized, string dir, bool horizontal)
        {
            if (toNormalized.HasValue)
            {
                double clamped = Math.Max(0.0, Math.Min(1.0, toNormalized.Value));
                return clamped * 100.0;
            }
            if (horizontal)
            {
                if (dir == "left") return Math.Max(0.0, current - 25.0);
                return Math.Min(100.0, current + 25.0);
            }
            if (dir == "top") return 0.0;
            if (dir == "bottom") return 100.0;
            if (dir == "up") return Math.Max(0.0, current - 25.0);
            return Math.Min(100.0, current + 25.0);
        }

        private static AutomationElement FindAppMenuBar(AutomationElement winEl)
        {
            AutomationElementCollection bars = winEl.FindAll(
                TreeScope.Descendants,
                new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.MenuBar));

            if (bars == null || bars.Count == 0)
            {
                return null;
            }

            AutomationElement bestBar = null;
            int bestMenuItemCount = -1;
            for (int i = 0; i < bars.Count; i++)
            {
                AutomationElement bar = bars[i];
                string name;
                string autoId;
                if (!TryReadMenuBarIdentity(bar, out name, out autoId) || IsSystemMenuBar(name, autoId))
                {
                    continue;
                }

                if (string.Equals(autoId, "MenuBar", StringComparison.OrdinalIgnoreCase))
                {
                    return bar;
                }

                int itemCount = CountDirectMenuItems(bar);
                if (itemCount > bestMenuItemCount)
                {
                    bestMenuItemCount = itemCount;
                    bestBar = bar;
                }
            }
            return bestBar;
        }

        private static bool TryReadMenuBarIdentity(AutomationElement bar, out string name, out string autoId)
        {
            name = string.Empty;
            autoId = string.Empty;
            if (bar == null)
            {
                return false;
            }
            try
            {
                name = (bar.Current.Name ?? string.Empty).Trim();
                autoId = (bar.Current.AutomationId ?? string.Empty).Trim();
                return true;
            }
            catch (ElementNotAvailableException)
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

        private static bool IsSystemMenuBar(string name, string autoId)
        {
            if (string.Equals(autoId, "SystemMenuBar", StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
            return string.Equals(name, "System", StringComparison.OrdinalIgnoreCase)
                || string.Equals(name, "系统", StringComparison.OrdinalIgnoreCase)
                || string.Equals(name, "系统菜单栏", StringComparison.OrdinalIgnoreCase)
                || string.Equals(name, "System Menu Bar", StringComparison.OrdinalIgnoreCase);
        }

        private static int CountDirectMenuItems(AutomationElement bar)
        {
            try
            {
                AutomationElementCollection items = bar.FindAll(
                    TreeScope.Children,
                    new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.MenuItem));
                return items != null ? items.Count : 0;
            }
            catch (ElementNotAvailableException)
            {
                return 0;
            }
            catch (InvalidOperationException)
            {
                return 0;
            }
            catch (COMException)
            {
                return 0;
            }
        }

        private static void CollectMenuPaths(AutomationElement container, List<string> prefix, int depth, List<string> outPaths)
        {
            if (depth > 5 || outPaths.Count >= 250 || container == null)
            {
                return;
            }

            AutomationElementCollection kids = container.FindAll(TreeScope.Children, Condition.TrueCondition);
            for (int i = 0; i < kids.Count; i++)
            {
                if (outPaths.Count >= 250) break;
                AutomationElement child = kids[i];
                ControlType ct = child.Current.ControlType;
                if (ct == ControlType.Menu)
                {
                    CollectMenuPaths(child, prefix, depth + 1, outPaths);
                    continue;
                }

                string title = CleanMenuTitle(child.Current.Name);
                if (string.IsNullOrEmpty(title)) continue;

                List<string> nextPrefix = new List<string>(prefix);
                nextPrefix.Add(title);

                AutomationElementCollection subKids = child.FindAll(TreeScope.Children, Condition.TrueCondition);
                if (subKids.Count == 0)
                {
                    string disabled = child.Current.IsEnabled ? string.Empty : " [disabled]";
                    outPaths.Add(string.Join(" > ", nextPrefix.ToArray()) + disabled);
                }
                else
                {
                    CollectMenuPaths(child, nextPrefix, depth + 1, outPaths);
                }
            }
        }

        private static string InvokeMenuPath(AutomationElement winEl, AutomationElement menuBar, string[] parts)
        {
            AutomationElement currentContainer = menuBar;
            AutomationElement targetItem = null;

            for (int i = 0; i < parts.Length; i++)
            {
                targetItem = FindMenuChildByName(currentContainer, parts[i]);
                if (targetItem == null && currentContainer != winEl)
                {
                    targetItem = FindPopupMenuChild(winEl, parts[i]);
                }
                if (targetItem == null)
                {
                    return "ERROR: menu path segment not found: " + parts[i] + " (full: " + string.Join(" > ", parts) + ")";
                }

                if (i < parts.Length - 1)
                {
                    object expObj;
                    if (targetItem.TryGetCurrentPattern(ExpandCollapsePattern.Pattern, out expObj))
                    {
                        ExpandCollapsePattern ecp = (ExpandCollapsePattern)expObj;
                        if (ecp.Current.ExpandCollapseState != ExpandCollapseState.Expanded)
                        {
                            ecp.Expand();
                            Thread.Sleep(60);
                        }
                    }
                    currentContainer = targetItem;
                }
            }

            object invObj;
            if (targetItem.TryGetCurrentPattern(InvokePattern.Pattern, out invObj))
            {
                ((InvokePattern)invObj).Invoke();
                return "ok: silently invoked menu '" + string.Join(" > ", parts) + "'";
            }
            object togObj;
            if (targetItem.TryGetCurrentPattern(TogglePattern.Pattern, out togObj))
            {
                ((TogglePattern)togObj).Toggle();
                return "ok: silently toggled menu '" + string.Join(" > ", parts) + "'";
            }
            object expFinal;
            if (targetItem.TryGetCurrentPattern(ExpandCollapsePattern.Pattern, out expFinal))
            {
                ((ExpandCollapsePattern)expFinal).Expand();
                return "ok: silently expanded menu '" + string.Join(" > ", parts) + "'";
            }
            return "ERROR: target menu item does not support InvokePattern or TogglePattern";
        }

        private static AutomationElement FindMenuChildByName(AutomationElement container, string targetName)
        {
            AutomationElementCollection items = container.FindAll(
                TreeScope.Descendants,
                new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.MenuItem));

            AutomationElement prefixMatch = null;
            for (int i = 0; i < items.Count; i++)
            {
                AutomationElement item = items[i];
                string rawName = item.Current.Name ?? string.Empty;
                string cleanName = CleanMenuTitle(rawName);
                if (string.Equals(cleanName, targetName, StringComparison.OrdinalIgnoreCase)
                    || string.Equals(rawName.Trim(), targetName, StringComparison.OrdinalIgnoreCase))
                {
                    return item;
                }
                if (prefixMatch == null && cleanName.StartsWith(targetName, StringComparison.OrdinalIgnoreCase))
                {
                    prefixMatch = item;
                }
            }
            return prefixMatch;
        }

        private static AutomationElement FindPopupMenuChild(AutomationElement winEl, string targetName)
        {
            AutomationElementCollection menus = winEl.FindAll(
                TreeScope.Children,
                new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Menu));

            for (int i = 0; i < menus.Count; i++)
            {
                AutomationElement found = FindMenuChildByName(menus[i], targetName);
                if (found != null)
                {
                    return found;
                }
            }
            return null;
        }

        private static string[] SplitMenuPath(string clickPath)
        {
            string[] raw = clickPath.Split('>');
            List<string> parts = new List<string>();
            for (int i = 0; i < raw.Length; i++)
            {
                string trimmed = raw[i].Trim();
                if (trimmed.Length > 0) parts.Add(trimmed);
            }
            return parts.ToArray();
        }

        private static string CleanMenuTitle(string raw)
        {
            if (string.IsNullOrEmpty(raw)) return string.Empty;
            string s = raw;
            int tabIdx = s.IndexOf('\t');
            if (tabIdx >= 0) s = s.Substring(0, tabIdx);
            s = s.Replace("&", string.Empty);
            return UiaTreeBuilder.OneLine(s);
        }

        private static bool IsForbiddenFocusAction(string action)
        {
            if (string.IsNullOrEmpty(action)) return false;
            return string.Equals(action, "AXRaise", StringComparison.OrdinalIgnoreCase)
                || string.Equals(action, "Focus", StringComparison.OrdinalIgnoreCase)
                || string.Equals(action, "SetFocus", StringComparison.OrdinalIgnoreCase);
        }

        private static bool IsTextEquivalent(string expected, string actual)
        {
            if (string.Equals(expected, actual, StringComparison.Ordinal))
            {
                return true;
            }
            return string.Equals(
                expected.Replace("\r\n", "\n"),
                actual.Replace("\r\n", "\n"),
                StringComparison.Ordinal);
        }

        private static string DescribeSupportedPatterns(AutomationElement el)
        {
            try
            {
                AutomationPattern[] patterns = el.GetSupportedPatterns();
                if (patterns == null || patterns.Length == 0) return "(none)";
                List<string> names = new List<string>();
                for (int i = 0; i < patterns.Length; i++)
                {
                    names.Add(patterns[i].ProgrammaticName);
                }
                return string.Join(", ", names.ToArray());
            }
            catch (Exception)
            {
                return "(unavailable)";
            }
        }

        private static int ResolvePid(IntPtr hWnd)
        {
            uint pid;
            Win32Native.GetWindowThreadProcessId(hWnd, out pid);
            return (int)pid;
        }

        private static bool IsAccessDeniedComError(COMException ex)
        {
            unchecked
            {
                return ex.ErrorCode == (int)0x80070005;
            }
        }

        private static string FormatComError(string op, COMException ex)
        {
            if (IsAccessDeniedComError(ex))
            {
                return "ERROR: access denied during " + op + " (target window appears to run elevated as Administrator)";
            }
            return string.Format("ERROR: {0} COM failure (0x{1:X8}): {2}", op, ex.ErrorCode, ex.Message);
        }
    }
}
