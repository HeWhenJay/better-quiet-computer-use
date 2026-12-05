using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows;
using System.Windows.Automation;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    internal sealed class WindowInfo
    {
        public IntPtr Handle;
        public int Pid;
        public string Title;
        public int X;
        public int Y;
        public int Width;
        public int Height;
        public bool IsMinimized;
        public bool IsCloaked;
    }

    internal sealed class AppSummary
    {
        public int Pid;
        public string ProcessName;
        public int WindowCount;
        public string PrimaryTitle;
        public bool IsForeground;
    }

    internal sealed class FindElementsQuery
    {
        public string Query { get; private set; }
        public string RoleFilter { get; private set; }
        public int Limit { get; private set; }
        public bool ResetRefs { get; private set; }
        public bool ActionableOnly { get; private set; }

        public FindElementsQuery(string query, string roleFilter, int limit)
            : this(query, roleFilter, limit, true, false)
        {
        }

        public FindElementsQuery(string query, string roleFilter, int limit, bool resetRefs, bool actionableOnly)
        {
            Query = query ?? string.Empty;
            RoleFilter = roleFilter ?? string.Empty;
            Limit = limit;
            ResetRefs = resetRefs;
            ActionableOnly = actionableOnly;
        }
    }

    internal sealed class FindMatchItem
    {
        public string RefId;
        public string Description;
        public string Coords;
        public bool IsExact;
        public bool IsSettable;
    }

    internal sealed class FindResultData
    {
        public string Text;
        public string Error;
        public readonly List<FindMatchItem> Items = new List<FindMatchItem>();
    }

    internal sealed class UiaTreeBuilder
    {
        private sealed class FindCandidate
        {
            public AutomationElement Element;
            public string Desc;
            public string Coords;
            public bool IsOffscreen;
            public bool IsSettable;
            public int MatchRank;
            public bool IsExact;
            public int Order;
        }

        private sealed class TreeWalkState
        {
            public readonly int Pid;
            public readonly IntPtr WindowHwnd;
            public readonly int MaxDepth;
            public readonly CacheRequest Cache;
            public readonly List<string> Lines;
            public readonly bool InteractiveOnly;
            public int Budget;

            public TreeWalkState(int pid, IntPtr windowHwnd, int maxDepth, int budget, CacheRequest cache, bool interactiveOnly)
            {
                Pid = pid;
                WindowHwnd = windowHwnd;
                MaxDepth = maxDepth;
                Budget = budget;
                Cache = cache;
                InteractiveOnly = interactiveOnly;
                Lines = new List<string>();
            }
        }

        private sealed class FindFilterState
        {
            public readonly int MaxDepth;
            public readonly CacheRequest Cache;
            public readonly string Query;
            public readonly string RoleFilter;
            public readonly bool ActionableOnly;
            public readonly List<FindCandidate> Matches;
            public int VisitBudget;
            public int OrderCounter;

            public FindFilterState(CacheRequest cache, string query, string roleFilter, int maxDepth, bool actionableOnly)
            {
                Cache = cache;
                Query = query;
                RoleFilter = roleFilter;
                MaxDepth = maxDepth;
                ActionableOnly = actionableOnly;
                VisitBudget = 5000;
                Matches = new List<FindCandidate>();
            }
        }

        private struct CachedElementInfo
        {
            public ControlType ControlType;
            public string ShortRole;
            public string Name;
            public string AutoId;
            public bool IsEnabled;
            public bool IsOffscreen;
            public bool HasValuePattern;
            public string Value;
            public Rect Bounds;
        }

        private readonly ElementRegistry _registry;

        public UiaTreeBuilder(ElementRegistry registry)
        {
            _registry = registry;
        }

        public static List<WindowInfo> GetTopLevelWindows(int filterPid)
        {
            List<WindowInfo> results = new List<WindowInfo>();
            Win32Native.EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
            {
                uint rawPid;
                Win32Native.GetWindowThreadProcessId(hWnd, out rawPid);
                int pid = (int)rawPid;
                if (filterPid > 0 && pid != filterPid)
                {
                    return true;
                }
                WindowInfo info;
                if (TryBuildWindowInfo(hWnd, pid, out info))
                {
                    results.Add(info);
                }
                return true;
            }, IntPtr.Zero);

            results.Sort(delegate(WindowInfo left, WindowInfo right)
            {
                return left.Handle.ToInt64().CompareTo(right.Handle.ToInt64());
            });
            return results;
        }

        public static List<AppSummary> ListGuiApps()
        {
            List<WindowInfo> allWindows = GetTopLevelWindows(0);
            Dictionary<int, List<WindowInfo>> byPid = new Dictionary<int, List<WindowInfo>>();
            for (int i = 0; i < allWindows.Count; i++)
            {
                WindowInfo w = allWindows[i];
                List<WindowInfo> list;
                if (!byPid.TryGetValue(w.Pid, out list))
                {
                    list = new List<WindowInfo>();
                    byPid[w.Pid] = list;
                }
                list.Add(w);
            }

            IntPtr fgHwnd = Win32Native.GetForegroundWindow();
            uint fgPidRaw = 0;
            if (fgHwnd != IntPtr.Zero)
            {
                Win32Native.GetWindowThreadProcessId(fgHwnd, out fgPidRaw);
            }
            int fgPid = (int)fgPidRaw;

            List<AppSummary> apps = new List<AppSummary>();
            foreach (KeyValuePair<int, List<WindowInfo>> kvp in byPid)
            {
                AppSummary summary = new AppSummary();
                summary.Pid = kvp.Key;
                summary.ProcessName = GetProcessNameSafe(kvp.Key);
                summary.WindowCount = kvp.Value.Count;
                summary.PrimaryTitle = kvp.Value[0].Title;
                summary.IsForeground = (kvp.Key == fgPid);
                apps.Add(summary);
            }

            apps.Sort(delegate(AppSummary left, AppSummary right)
            {
                int cmp = string.Compare(left.ProcessName, right.ProcessName, StringComparison.OrdinalIgnoreCase);
                return cmp != 0 ? cmp : left.Pid.CompareTo(right.Pid);
            });
            return apps;
        }

        public static string FormatAppsList()
        {
            List<AppSummary> apps = ListGuiApps();
            if (apps.Count == 0)
            {
                return "(no visible GUI apps found)";
            }
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < apps.Count; i++)
            {
                AppSummary app = apps[i];
                if (i > 0) sb.Append('\n');
                sb.Append(app.Pid);
                sb.Append('\t');
                sb.Append(app.ProcessName);
                sb.Append('\t');
                sb.Append("windows=");
                sb.Append(app.WindowCount);
                if (app.IsForeground)
                {
                    sb.Append(" [foreground]");
                }
                if (!string.IsNullOrEmpty(app.PrimaryTitle))
                {
                    sb.Append(" \"");
                    sb.Append(Clamp(OneLine(app.PrimaryTitle), 80));
                    sb.Append('"');
                }
            }
            return sb.ToString();
        }

        public static string FormatWindowsList(int pid)
        {
            List<WindowInfo> wins = GetTopLevelWindows(pid);
            if (wins.Count == 0)
            {
                return "no visible top-level windows for pid " + pid + " (" + GetProcessNameSafe(pid) + ")";
            }
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < wins.Count; i++)
            {
                WindowInfo w = wins[i];
                if (i > 0) sb.Append('\n');
                sb.Append(i);
                sb.Append('\t');
                sb.Append(OneLine(w.Title));
                sb.Append(' ');
                sb.Append(w.Width);
                sb.Append('x');
                sb.Append(w.Height);
                sb.Append(" @");
                sb.Append(w.X);
                sb.Append(',');
                sb.Append(w.Y);
                sb.Append(" wid=");
                sb.Append(w.Handle.ToInt64());
                sb.Append(" (0x");
                sb.Append(w.Handle.ToInt64().ToString("X"));
                sb.Append(')');
                if (w.IsMinimized) sb.Append(" [minimized]");
                if (w.IsCloaked) sb.Append(" [cloaked]");
            }
            return sb.ToString();
        }

        public static IntPtr ResolveWindowHandle(int pid, long windowArg, out int resolvedIndex, out string error)
        {
            resolvedIndex = -1;
            error = null;

            if (windowArg >= 65536L)
            {
                IntPtr directHwnd = new IntPtr(windowArg);
                if (!Win32Native.IsWindow(directHwnd))
                {
                    error = "ERROR: invalid window handle " + windowArg + " (0x" + windowArg.ToString("X") + ")";
                    return IntPtr.Zero;
                }
                return directHwnd;
            }

            if (pid <= 0)
            {
                error = "ERROR: pid is required when window is specified by index";
                return IntPtr.Zero;
            }

            List<WindowInfo> wins = GetTopLevelWindows(pid);
            if (wins.Count == 0)
            {
                error = "ERROR: no visible top-level windows for pid " + pid + " (" + GetProcessNameSafe(pid) + ")";
                return IntPtr.Zero;
            }

            int idx = windowArg < 0 ? 0 : (int)windowArg;
            if (idx >= wins.Count)
            {
                error = string.Format("ERROR: window index {0} out of range (0..{1}) for pid {2}", idx, wins.Count - 1, pid);
                return IntPtr.Zero;
            }
            resolvedIndex = idx;
            return wins[idx].Handle;
        }

        public string BuildTree(int pid, long windowArg, int limit, int maxDepth)
        {
            return BuildTree(pid, windowArg, limit, maxDepth, false);
        }

        public string BuildTree(int pid, long windowArg, int limit, int maxDepth, bool interactiveOnly)
        {
            int resolvedIdx;
            string error;
            IntPtr hWnd = ResolveWindowHandle(pid, windowArg, out resolvedIdx, out error);
            if (hWnd == IntPtr.Zero)
            {
                return error;
            }

            int clampedLimit = Math.Max(20, Math.Min(limit, 3000));
            int clampedDepth = Math.Max(2, Math.Min(maxDepth, 40));
            int effectivePid = pid > 0 ? pid : GetPidForWindow(hWnd);

            _registry.Reset();
            CacheRequest cr = CreateElementCacheRequest();

            AutomationElement root;
            string rootError;
            if (!TryGetCachedRoot(hWnd, cr, out root, out rootError))
            {
                return rootError;
            }

            TreeWalkState state = new TreeWalkState(effectivePid, hWnd, clampedDepth, clampedLimit, cr, interactiveOnly);
            string title = OneLine(Win32Native.GetWindowTitle(hWnd));
            string winLabel = resolvedIdx >= 0 ? ("window " + resolvedIdx) : ("wid=0x" + hWnd.ToInt64().ToString("X"));
            state.Lines.Add(string.Format("app: {0} ({1}) {2}: {3}", GetProcessNameSafe(effectivePid), effectivePid, winLabel, title));

            if (interactiveOnly)
            {
                List<string> filteredLines = WalkTreeInteractive(root, 0, state);
                state.Lines.AddRange(filteredLines);
            }
            else
            {
                WalkTree(root, 0, state);
            }

            if (state.Budget <= 0)
            {
                state.Lines.Add(string.Format("... (truncated at {0} elements; increase `limit` or `depth` if needed)", clampedLimit));
            }

            CursorReporter.ReportWindowAction("tree", effectivePid, hWnd, "读取控件树");
            return string.Join("\n", state.Lines.ToArray());
        }

        public string FindElements(int pid, long windowArg, FindElementsQuery options)
        {
            FindResultData data = FindElementsStructured(pid, windowArg, options, true);
            return string.IsNullOrEmpty(data.Error) ? data.Text : data.Error;
        }

        public FindResultData FindElementsStructured(
            int pid,
            long windowArg,
            FindElementsQuery options,
            bool reportCursorEvent)
        {
            FindResultData result = new FindResultData();
            FindElementsQuery effectiveOptions = options ?? new FindElementsQuery(string.Empty, string.Empty, 30, true, false);
            string normQuery = effectiveOptions.Query.Trim();
            string normRole = StripPrefix(effectiveOptions.RoleFilter.Trim(), "ControlType.");
            if (normQuery.Length == 0 && normRole.Length == 0)
            {
                result.Error = "ERROR: query or role is required";
                return result;
            }

            int resolvedIdx;
            string error;
            IntPtr hWnd = ResolveWindowHandle(pid, windowArg, out resolvedIdx, out error);
            if (hWnd == IntPtr.Zero)
            {
                result.Error = error;
                return result;
            }

            int effectivePid = pid > 0 ? pid : GetPidForWindow(hWnd);
            int clampedLimit = Math.Max(1, Math.Min(effectiveOptions.Limit <= 0 ? 30 : effectiveOptions.Limit, 200));
            CacheRequest cr = CreateElementCacheRequest();

            AutomationElement root;
            string rootError;
            if (!TryGetCachedRoot(hWnd, cr, out root, out rootError))
            {
                result.Error = rootError;
                return result;
            }

            FindFilterState state = new FindFilterState(cr, normQuery, normRole, 20, effectiveOptions.ActionableOnly);
            CollectMatches(root, 0, state);
            List<FindCandidate> matches = state.Matches;

            if (matches.Count == 0)
            {
                result.Text = string.Format("no matching elements found (query=\"{0}\", role=\"{1}\")", normQuery, normRole);
                return result;
            }

            matches.Sort(delegate(FindCandidate left, FindCandidate right)
            {
                int visCmp = (left.IsOffscreen ? 1 : 0).CompareTo(right.IsOffscreen ? 1 : 0);
                if (visCmp != 0) return visCmp;
                int rankCmp = left.MatchRank.CompareTo(right.MatchRank);
                if (rankCmp != 0) return rankCmp;
                return left.Order.CompareTo(right.Order);
            });

            if (effectiveOptions.ResetRefs)
            {
                _registry.Reset();
            }

            int count = Math.Min(clampedLimit, matches.Count);
            List<string> lines = new List<string>();
            lines.Add(string.Format("found {0} match(es), showing top {1}:", matches.Count, count));
            for (int i = 0; i < count; i++)
            {
                FindCandidate c = matches[i];
                string refId = _registry.Register(c.Element, c.Desc, effectivePid, hWnd);
                string exactTag = c.IsExact ? " [exact]" : string.Empty;
                lines.Add(string.Format("{0} {1}{2} {3}", refId, c.Desc, exactTag, c.Coords));

                FindMatchItem item = new FindMatchItem();
                item.RefId = refId;
                item.Description = c.Desc;
                item.Coords = c.Coords;
                item.IsExact = c.IsExact;
                item.IsSettable = c.IsSettable;
                result.Items.Add(item);
            }

            if (reportCursorEvent)
            {
                string label = string.IsNullOrEmpty(normQuery) ? ("查找 " + normRole) : ("查找 " + Clamp(normQuery, 20));
                CursorReporter.ReportWindowAction("find", effectivePid, hWnd, label);
            }

            result.Text = string.Join("\n", lines.ToArray());
            return result;
        }

        private void WalkTree(AutomationElement el, int depth, TreeWalkState state)
        {
            if (state.Budget <= 0 || el == null)
            {
                return;
            }
            state.Budget--;

            AutomationElementCollection kids = null;
            if (depth < state.MaxDepth)
            {
                AutomationElement nodeWithKids = (depth == 0) ? el : SafeGetUpdatedCache(el, state.Cache);
                if (nodeWithKids != null)
                {
                    el = nodeWithKids;
                    kids = SafeGetCachedChildren(nodeWithKids);
                }
            }

            string desc;
            bool interesting;
            bool isInteractive;
            DescribeCachedElement(el, out desc, out interesting, out isInteractive);
            int kidCount = kids != null ? kids.Count : 0;
            bool skip = !interesting && kidCount == 1 && depth > 0;

            if (!skip)
            {
                string refId = _registry.Register(el, desc, state.Pid, state.WindowHwnd);
                string pad = new string(' ', depth * 2);
                string more = kidCount > 0 ? string.Format(" ({0})", kidCount) : string.Empty;
                state.Lines.Add(string.Format("{0}{1} {2}{3}", pad, refId, desc, more));
            }

            if (depth >= state.MaxDepth || kids == null || kidCount == 0)
            {
                return;
            }

            int nextDepth = skip ? depth : depth + 1;
            for (int i = 0; i < kidCount; i++)
            {
                if (state.Budget <= 0) break;
                WalkTree(kids[i], nextDepth, state);
            }
        }

        private List<string> WalkTreeInteractive(AutomationElement el, int depth, TreeWalkState state)
        {
            List<string> lines = new List<string>();
            if (state.Budget <= 0 || el == null)
            {
                return lines;
            }
            state.Budget--;

            AutomationElementCollection kids = null;
            if (depth < state.MaxDepth)
            {
                AutomationElement nodeWithKids = (depth == 0) ? el : SafeGetUpdatedCache(el, state.Cache);
                if (nodeWithKids != null)
                {
                    el = nodeWithKids;
                    kids = SafeGetCachedChildren(nodeWithKids);
                }
            }

            string desc;
            bool interesting;
            bool isInteractive;
            DescribeCachedElement(el, out desc, out interesting, out isInteractive);
            int kidCount = kids != null ? kids.Count : 0;

            List<string> childLines = new List<string>();
            if (depth < state.MaxDepth && kids != null && kidCount > 0)
            {
                for (int i = 0; i < kidCount; i++)
                {
                    if (state.Budget <= 0) break;
                    childLines.AddRange(WalkTreeInteractive(kids[i], depth + 1, state));
                }
            }

            if (depth == 0 || isInteractive || childLines.Count > 0)
            {
                string refId = _registry.Register(el, desc, state.Pid, state.WindowHwnd);
                string pad = new string(' ', depth * 2);
                string more = kidCount > 0 ? string.Format(" ({0})", kidCount) : string.Empty;
                lines.Add(string.Format("{0}{1} {2}{3}", pad, refId, desc, more));
                lines.AddRange(childLines);
            }
            return lines;
        }

        private void CollectMatches(AutomationElement el, int depth, FindFilterState state)
        {
            if (state.VisitBudget <= 0 || el == null)
            {
                return;
            }
            state.VisitBudget--;

            TryAddCandidate(el, state);

            if (depth >= state.MaxDepth)
            {
                return;
            }

            AutomationElement nodeWithKids = (depth == 0) ? el : SafeGetUpdatedCache(el, state.Cache);
            AutomationElementCollection kids = SafeGetCachedChildren(nodeWithKids);
            if (kids == null)
            {
                return;
            }

            for (int i = 0; i < kids.Count; i++)
            {
                if (state.VisitBudget <= 0) break;
                CollectMatches(kids[i], depth + 1, state);
            }
        }

        private static void TryAddCandidate(AutomationElement el, FindFilterState state)
        {
            CachedElementInfo info;
            if (!TryReadCachedElement(el, true, out info))
            {
                return;
            }

            if (state.ActionableOnly && !IsInteractiveControlType(info.ControlType) && !info.HasValuePattern)
            {
                return;
            }

            if (state.RoleFilter.Length > 0 && !string.Equals(info.ShortRole, state.RoleFilter, StringComparison.OrdinalIgnoreCase))
            {
                return;
            }

            int matchRank;
            bool isExact;
            if (!EvaluateQueryMatch(state.Query, info, out matchRank, out isExact))
            {
                return;
            }

            string desc;
            bool unusedInteresting;
            bool unusedInteractive;
            FormatElementDescription(info, out desc, out unusedInteresting, out unusedInteractive);

            FindCandidate candidate = new FindCandidate();
            candidate.Element = el;
            candidate.Desc = desc;
            candidate.Coords = FormatBoundingRect(info.Bounds);
            candidate.IsOffscreen = info.IsOffscreen;
            candidate.IsSettable = info.HasValuePattern || info.ControlType == ControlType.Edit;
            candidate.MatchRank = matchRank;
            candidate.IsExact = isExact;
            candidate.Order = state.OrderCounter++;
            state.Matches.Add(candidate);
        }

        private static bool EvaluateQueryMatch(
            string query,
            CachedElementInfo info,
            out int matchRank,
            out bool isExact)
        {
            matchRank = 1;
            isExact = false;
            if (string.IsNullOrEmpty(query))
            {
                return true;
            }

            if (string.Equals(info.Name, query, StringComparison.OrdinalIgnoreCase)
                || string.Equals(info.AutoId, query, StringComparison.OrdinalIgnoreCase))
            {
                matchRank = 0;
                isExact = true;
                return true;
            }

            if (info.Name.IndexOf(query, StringComparison.OrdinalIgnoreCase) >= 0
                || info.AutoId.IndexOf(query, StringComparison.OrdinalIgnoreCase) >= 0)
            {
                matchRank = 1;
                return true;
            }

            if (info.ShortRole.IndexOf(query, StringComparison.OrdinalIgnoreCase) >= 0)
            {
                matchRank = 2;
                return true;
            }

            return false;
        }

        private static void DescribeCachedElement(
            AutomationElement el,
            out string text,
            out bool interesting,
            out bool isInteractive)
        {
            CachedElementInfo info;
            if (!TryReadCachedElement(el, false, out info))
            {
                text = "?";
                interesting = false;
                isInteractive = false;
                return;
            }
            FormatElementDescription(info, out text, out interesting, out isInteractive);
        }

        private static bool TryReadCachedElement(AutomationElement el, bool readBounds, out CachedElementInfo info)
        {
            info = new CachedElementInfo();
            info.ShortRole = "?";
            info.Name = string.Empty;
            info.AutoId = string.Empty;
            info.IsEnabled = true;
            info.Value = string.Empty;
            info.Bounds = Rect.Empty;

            if (el == null)
            {
                return false;
            }

            try
            {
                info.ControlType = el.Cached.ControlType;
                if (info.ControlType != null)
                {
                    info.ShortRole = StripPrefix(info.ControlType.ProgrammaticName, "ControlType.");
                }
                info.Name = el.Cached.Name ?? string.Empty;
                info.AutoId = el.Cached.AutomationId ?? string.Empty;
                info.IsEnabled = el.Cached.IsEnabled;
                info.IsOffscreen = el.Cached.IsOffscreen;
                if (readBounds)
                {
                    info.Bounds = el.Cached.BoundingRectangle;
                }

                object rawVal = el.GetCachedPropertyValue(ValuePattern.ValueProperty, true);
                if (rawVal != null && rawVal != AutomationElement.NotSupported)
                {
                    info.HasValuePattern = true;
                    string s = rawVal as string;
                    if (s != null && !string.Equals(s, info.Name, StringComparison.Ordinal))
                    {
                        info.Value = OneLine(s);
                    }
                }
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
            catch (ArgumentException)
            {
                return false;
            }
        }

        private static void FormatElementDescription(
            CachedElementInfo info,
            out string text,
            out bool interesting,
            out bool isInteractive)
        {
            List<string> parts = new List<string>();
            parts.Add(info.ShortRole);

            string cleanName = OneLine(info.Name);
            if (!string.IsNullOrEmpty(cleanName))
            {
                parts.Add("\"" + Clamp(cleanName, 80) + "\"");
            }
            if (!string.IsNullOrEmpty(info.Value))
            {
                parts.Add("value=\"" + Clamp(info.Value, 60) + "\"");
            }
            string cleanId = OneLine(info.AutoId);
            if (!string.IsNullOrEmpty(cleanId) && !string.Equals(cleanId, cleanName, StringComparison.Ordinal))
            {
                parts.Add("id=\"" + Clamp(cleanId, 48) + "\"");
            }

            List<string> flags = new List<string>();
            if (!info.IsEnabled) flags.Add("disabled");
            if (info.IsOffscreen) flags.Add("offscreen");
            if (flags.Count > 0)
            {
                parts.Add("[" + string.Join(" ", flags.ToArray()) + "]");
            }

            isInteractive = IsInteractiveControlType(info.ControlType);
            interesting = !string.IsNullOrEmpty(cleanName)
                || !string.IsNullOrEmpty(info.Value)
                || !info.IsEnabled
                || isInteractive;
            text = string.Join(" ", parts.ToArray());
        }

        private static bool IsInteractiveControlType(ControlType ct)
        {
            if (ct == null) return false;
            return ct == ControlType.Button
                || ct == ControlType.Edit
                || ct == ControlType.CheckBox
                || ct == ControlType.RadioButton
                || ct == ControlType.ComboBox
                || ct == ControlType.ListItem
                || ct == ControlType.MenuItem
                || ct == ControlType.TabItem
                || ct == ControlType.Slider
                || ct == ControlType.ScrollBar
                || ct == ControlType.Hyperlink
                || ct == ControlType.SplitButton
                || ct == ControlType.Spinner;
        }

        private static CacheRequest CreateElementCacheRequest()
        {
            CacheRequest cr = new CacheRequest();
            cr.TreeScope = TreeScope.Element | TreeScope.Children;
            cr.Add(AutomationElement.NameProperty);
            cr.Add(AutomationElement.ControlTypeProperty);
            cr.Add(AutomationElement.AutomationIdProperty);
            cr.Add(AutomationElement.BoundingRectangleProperty);
            cr.Add(AutomationElement.IsEnabledProperty);
            cr.Add(AutomationElement.IsOffscreenProperty);
            cr.Add(ValuePattern.Pattern);
            cr.Add(ValuePattern.ValueProperty);
            return cr;
        }

        private static bool TryGetCachedRoot(IntPtr hWnd, CacheRequest cr, out AutomationElement root, out string error)
        {
            root = null;
            error = null;
            try
            {
                AutomationElement raw = AutomationElement.FromHandle(hWnd);
                if (raw == null)
                {
                    error = "ERROR: failed to access UIA tree for window 0x" + hWnd.ToInt64().ToString("X") + ": element not found";
                    return false;
                }
                root = raw.GetUpdatedCache(cr);
                if (root == null)
                {
                    error = "ERROR: failed to access UIA tree for window 0x" + hWnd.ToInt64().ToString("X") + ": empty root";
                    return false;
                }
                return true;
            }
            catch (ElementNotAvailableException ex)
            {
                error = FormatUiaRootError(hWnd, ex);
                return false;
            }
            catch (InvalidOperationException ex)
            {
                error = FormatUiaRootError(hWnd, ex);
                return false;
            }
            catch (COMException ex)
            {
                error = FormatUiaRootError(hWnd, ex);
                return false;
            }
            catch (ArgumentException ex)
            {
                error = FormatUiaRootError(hWnd, ex);
                return false;
            }
        }

        private static string FormatUiaRootError(IntPtr hWnd, Exception ex)
        {
            return "ERROR: failed to access UIA tree for window 0x" + hWnd.ToInt64().ToString("X") + ": " + ex.Message;
        }

        private static AutomationElement SafeGetUpdatedCache(AutomationElement el, CacheRequest cr)
        {
            if (el == null) return null;
            try
            {
                return el.GetUpdatedCache(cr);
            }
            catch (ElementNotAvailableException)
            {
                return null;
            }
            catch (InvalidOperationException)
            {
                return null;
            }
            catch (COMException)
            {
                return null;
            }
            catch (ArgumentException)
            {
                return null;
            }
        }

        private static AutomationElementCollection SafeGetCachedChildren(AutomationElement el)
        {
            if (el == null) return null;
            try
            {
                return el.CachedChildren;
            }
            catch (ElementNotAvailableException)
            {
                return null;
            }
            catch (InvalidOperationException)
            {
                return null;
            }
            catch (COMException)
            {
                return null;
            }
            catch (ArgumentException)
            {
                return null;
            }
        }

        private static bool TryBuildWindowInfo(IntPtr hWnd, int pid, out WindowInfo info)
        {
            info = null;
            if (!Win32Native.IsWindowVisible(hWnd))
            {
                return false;
            }

            IntPtr owner = Win32Native.GetWindow(hWnd, Win32Native.GW_OWNER);
            if (owner != IntPtr.Zero && Win32Native.IsWindowVisible(owner))
            {
                return false;
            }

            long exStyle = Win32Native.GetWindowLongValue(hWnd, Win32Native.GWL_EXSTYLE);
            if ((exStyle & Win32Native.WS_EX_TOOLWINDOW) != 0)
            {
                return false;
            }

            Win32Native.RECT rect;
            if (!Win32Native.GetWindowRect(hWnd, out rect))
            {
                return false;
            }

            bool isMinimized = Win32Native.IsIconic(hWnd);
            Win32Native.RECT sizeRect = rect;
            if (isMinimized)
            {
                Win32Native.WINDOWPLACEMENT wp = new Win32Native.WINDOWPLACEMENT();
                wp.length = Marshal.SizeOf(typeof(Win32Native.WINDOWPLACEMENT));
                if (Win32Native.GetWindowPlacement(hWnd, ref wp))
                {
                    sizeRect = wp.rcNormalPosition;
                }
            }

            if (sizeRect.Width <= 80 || sizeRect.Height <= 50)
            {
                return false;
            }

            info = new WindowInfo();
            info.Handle = hWnd;
            info.Pid = pid;
            info.Title = Win32Native.GetWindowTitle(hWnd);
            info.X = sizeRect.Left;
            info.Y = sizeRect.Top;
            info.Width = sizeRect.Width;
            info.Height = sizeRect.Height;
            info.IsMinimized = isMinimized;
            info.IsCloaked = Win32Native.IsWindowCloaked(hWnd);
            return true;
        }

        private static string FormatBoundingRect(Rect rect)
        {
            if (rect.IsEmpty || double.IsInfinity(rect.Width) || double.IsInfinity(rect.Height))
            {
                return "@(?,?)";
            }
            return string.Format("@({0},{1} {2}x{3})",
                (int)Math.Round(rect.X),
                (int)Math.Round(rect.Y),
                (int)Math.Round(rect.Width),
                (int)Math.Round(rect.Height));
        }

        private static int GetPidForWindow(IntPtr hWnd)
        {
            uint pid;
            Win32Native.GetWindowThreadProcessId(hWnd, out pid);
            return (int)pid;
        }

        public static string GetProcessNameSafe(int pid)
        {
            try
            {
                using (Process p = Process.GetProcessById(pid))
                {
                    return p.ProcessName;
                }
            }
            catch (ArgumentException)
            {
                return "?";
            }
            catch (InvalidOperationException)
            {
                return "?";
            }
            catch (Win32Exception)
            {
                return "?";
            }
        }

        public static string OneLine(string s)
        {
            if (string.IsNullOrEmpty(s)) return string.Empty;
            return s.Replace('\r', ' ').Replace('\n', ' ').Replace('\t', ' ').Trim();
        }

        public static string Clamp(string s, int maxLen)
        {
            if (string.IsNullOrEmpty(s) || s.Length <= maxLen) return s ?? string.Empty;
            return s.Substring(0, maxLen) + "...";
        }

        private static string StripPrefix(string text, string prefix)
        {
            if (string.IsNullOrEmpty(text)) return string.Empty;
            if (text.StartsWith(prefix, StringComparison.Ordinal))
            {
                return text.Substring(prefix.Length);
            }
            return text;
        }
    }
}
