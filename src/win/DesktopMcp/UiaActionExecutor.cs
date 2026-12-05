using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Automation;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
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
            string reqAction = (action ?? string.Empty).Trim();
            if (IsForbiddenFocusAction(reqAction))
            {
                return "ERROR: " + reqAction + " is blocked by silent-mode policy (never raise or focus windows)";
            }

            ElementEntry entry = _registry.Resolve(refId);
            if (entry == null)
            {
                return "ERROR: unknown ref " + refId + " - call `tree` or `find` first";
            }

            try
            {
                string invokedName;
                string err;
                if (TryPerformPress(entry.Element, reqAction, out invokedName, out err))
                {
                    return string.Format("ok: {0} on {1} -> {2}", invokedName, entry.RefId, entry.Description);
                }
                return err;
            }
            catch (ElementNotEnabledException ex)
            {
                return "ERROR: element is disabled (" + ex.Message + ")";
            }
            catch (InvalidOperationException ex)
            {
                return "ERROR: press operation invalid (" + ex.Message + ")";
            }
            catch (UnauthorizedAccessException)
            {
                return "ERROR: access denied (target window appears to run elevated as Administrator; silent UIA control requires matching privileges)";
            }
            catch (COMException ex)
            {
                return FormatComError("press", ex);
            }
        }

        public string SetValue(string refId, string text)
        {
            ElementEntry entry = _registry.Resolve(refId);
            if (entry == null)
            {
                return "ERROR: unknown ref " + refId + " - call `tree` or `find` first";
            }

            string safeText = text ?? string.Empty;
            try
            {
                object patObj;
                if (entry.Element.TryGetCurrentPattern(ValuePattern.Pattern, out patObj))
                {
                    return SetViaValuePattern(entry, (ValuePattern)patObj, safeText);
                }
                return SetViaNativeHwnd(entry, safeText);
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

        public string Menu(int pid, long windowArg, string clickPath)
        {
            int resolvedIdx;
            string error;
            IntPtr hWnd = UiaTreeBuilder.ResolveWindowHandle(pid, windowArg, out resolvedIdx, out error);
            if (hWnd == IntPtr.Zero)
            {
                return error;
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

            string trimmed = (clickPath ?? string.Empty).Trim();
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
                return InvokeMenuPath(winEl, menuBar, parts);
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
            ElementEntry entry = _registry.Resolve(refId);
            if (entry == null)
            {
                return "ERROR: unknown ref " + refId + " - call `tree` or `find` first";
            }

            string dir = (direction ?? string.Empty).Trim().ToLowerInvariant();
            try
            {
                if (string.Equals(dir, "visible", StringComparison.Ordinal))
                {
                    object itemPatObj;
                    if (!entry.Element.TryGetCurrentPattern(ScrollItemPattern.Pattern, out itemPatObj))
                    {
                        return "ERROR: element " + entry.RefId + " does not support ScrollItemPattern";
                    }
                    ((ScrollItemPattern)itemPatObj).ScrollIntoView();
                    return "ok: scrolled " + entry.RefId + " into view silently";
                }

                object scrollPatObj;
                if (entry.Element.TryGetCurrentPattern(ScrollPattern.Pattern, out scrollPatObj))
                {
                    return ScrollViaScrollPattern(entry.RefId, (ScrollPattern)scrollPatObj, toNormalized, dir);
                }

                return "ERROR: element " + entry.RefId + " does not support ScrollPattern (or use direction='visible' on a ScrollItem)";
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
                error = string.Format("ERROR: unsupported action '{0}'; supported: AXPress/Invoke, Toggle, Select, Expand, Collapse", action);
                return false;
            }

            object pat;
            if (isDefault && el.TryGetCurrentPattern(InvokePattern.Pattern, out pat))
            {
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

        private static string ScrollViaScrollPattern(string refId, ScrollPattern sp, double? toNormalized, string dir)
        {
            if (!sp.Current.VerticallyScrollable)
            {
                return "ERROR: element " + refId + " is not vertically scrollable";
            }

            double cur = sp.Current.VerticalScrollPercent;
            if (cur < 0) cur = 0.0;

            double target;
            if (toNormalized.HasValue)
            {
                double clamped = Math.Max(0.0, Math.Min(1.0, toNormalized.Value));
                target = clamped * 100.0;
            }
            else if (dir == "top")
            {
                target = 0.0;
            }
            else if (dir == "bottom")
            {
                target = 100.0;
            }
            else if (dir == "up")
            {
                target = Math.Max(0.0, cur - 25.0);
            }
            else
            {
                target = Math.Min(100.0, cur + 25.0);
            }

            sp.SetScrollPercent(ScrollPattern.NoScroll, target);
            return string.Format(
                System.Globalization.CultureInfo.InvariantCulture,
                "ok: scrolled {0} silently {1:F1}% -> {2:F1}%",
                refId,
                cur,
                target);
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

        private static string FormatComError(string op, COMException ex)
        {
            unchecked
            {
                if (ex.ErrorCode == (int)0x80070005)
                {
                    return "ERROR: access denied during " + op + " (target window appears to run elevated as Administrator)";
                }
            }
            return string.Format("ERROR: {0} COM failure (0x{1:X8}): {2}", op, ex.ErrorCode, ex.Message);
        }
    }
}
