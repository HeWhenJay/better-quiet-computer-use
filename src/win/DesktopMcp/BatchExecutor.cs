using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Text;
using System.Threading;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    /// <summary>
    /// Executes up to 50 sequential UIA/silent-input steps in one MCP round-trip with $var binding and abort checks.
    /// </summary>
    internal static class BatchExecutor
    {
        private const int MaxBatchSteps = 50;

        public static string ExecuteBatch(
            Dictionary<string, object> args,
            UiaTreeBuilder treeBuilder,
            UiaActionExecutor actionExecutor,
            ElementRegistry registry,
            out bool hasFailure)
        {
            hasFailure = false;

            List<Dictionary<string, object>> steps = ExtractSteps(args);
            if (steps.Count == 0)
            {
                hasFailure = true;
                return "ERROR: steps array is empty or missing";
            }
            if (steps.Count > MaxBatchSteps)
            {
                hasFailure = true;
                return string.Format("ERROR: max {0} steps per batch call (got {1})", MaxBatchSteps, steps.Count);
            }

            bool stopOnError = McpStdioServer.GetBool(args, "stop_on_error", true);
            int stepDelayMs = Math.Max(0, Math.Min(McpStdioServer.GetInt(args, "step_delay_ms", 60), 2000));
            int defaultPid = McpStdioServer.GetInt(args, "pid", 0);
            long defaultWindow = McpStdioServer.GetLong(args, "window", 0);

            Stopwatch sw = Stopwatch.StartNew();
            Dictionary<string, string> batchVars = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            List<string> lines = new List<string>();
            int okCount = 0;
            int failCount = 0;

            try
            {
                for (int i = 0; i < steps.Count; i++)
                {
                    string abortReason;
                    string abortSource;
                    if (IpcPaths.IsAbortActive(out abortReason, out abortSource))
                    {
                        batchVars.Clear();
                        lines.Add(string.Format(
                            "[{0}/{1}] ABORTED: EMERGENCY_STOP active ({2}). Call control(action:'resume') to clear.",
                            i + 1,
                            steps.Count,
                            abortReason));
                        failCount++;
                        break;
                    }

                    Dictionary<string, object> step = steps[i];
                    string op = McpStdioServer.GetString(step, "op", string.Empty).Trim().ToLowerInvariant();
                    int curPid = ResolveStepPid(step, defaultPid);
                    SendBatchStatus(i + 1, steps.Count, op, curPid);

                    string stepResult = ExecuteSingleStep(
                        op,
                        step,
                        defaultPid,
                        defaultWindow,
                        batchVars,
                        treeBuilder,
                        actionExecutor,
                        registry);

                    bool isErr = stepResult.StartsWith("ERROR:", StringComparison.Ordinal);
                    if (isErr)
                    {
                        failCount++;
                    }
                    else
                    {
                        okCount++;
                    }

                    lines.Add(string.Format("[{0}/{1}] {2}: {3}", i + 1, steps.Count, op, stepResult));
                    if (isErr && stopOnError)
                    {
                        break;
                    }

                    if (stepDelayMs > 0 && i + 1 < steps.Count)
                    {
                        string delayAbort;
                        if (!SleepWithAbortCheck(stepDelayMs, out delayAbort))
                        {
                            batchVars.Clear();
                            lines.Add(string.Format("[{0}/{1}] ABORTED: {2}", i + 1, steps.Count, delayAbort));
                            failCount++;
                            break;
                        }
                    }
                }
            }
            finally
            {
                batchVars.Clear();
            }

            hasFailure = failCount > 0;
            lines.Add(string.Format(
                "batch summary: ok={0} failed={1} elapsed={2}ms",
                okCount,
                failCount,
                sw.ElapsedMilliseconds));
            return string.Join("\n", lines.ToArray());
        }

        private static string ExecuteSingleStep(
            string op,
            Dictionary<string, object> step,
            int defaultPid,
            long defaultWindow,
            Dictionary<string, string> batchVars,
            UiaTreeBuilder treeBuilder,
            UiaActionExecutor actionExecutor,
            ElementRegistry registry)
        {
            switch (op)
            {
                case "press":
                    return RunPressStep(step, defaultPid, defaultWindow, batchVars, actionExecutor);
                case "set":
                    return RunSetStep(step, batchVars, actionExecutor);
                case "scroll":
                    return RunScrollStep(step, defaultPid, defaultWindow, batchVars, actionExecutor);
                case "drag":
                    return RunDragStep(step, defaultPid, defaultWindow, batchVars, actionExecutor);
                case "menu":
                    return RunMenuStep(step, defaultPid, defaultWindow, actionExecutor);
                case "wait":
                    return RunWaitStep(step);
                case "find":
                    return RunFindStep(step, defaultPid, defaultWindow, batchVars, treeBuilder);
                case "find_and_press":
                    return RunFindAndPressStep(step, defaultPid, defaultWindow, treeBuilder, actionExecutor);
                case "find_and_set":
                    return RunFindAndSetStep(step, defaultPid, defaultWindow, treeBuilder, actionExecutor);
                case "ocr_find":
                    return RunOcrFindStep(step, defaultPid, defaultWindow, batchVars, registry);
                case "assert":
                    return RunAssertStep(step, defaultPid, defaultWindow, batchVars, treeBuilder, registry);
                case "shot":
                    return RunShotStep(step, defaultPid, defaultWindow);
                case "key":
                case "press_key":
                case "hotkey":
                {
                    Dictionary<string, object> sArgs = MergeStepPidWindow(step, defaultPid, defaultWindow, batchVars);
                    return InputObserveTools.ExecuteKey(registry, sArgs);
                }
                case "hover":
                case "move_cursor":
                {
                    Dictionary<string, object> sArgs = MergeStepPidWindow(step, defaultPid, defaultWindow, batchVars);
                    return InputObserveTools.ExecuteHover(registry, sArgs);
                }
                case "clipboard":
                    return InputObserveTools.ExecuteClipboard(step);
                case "observe":
                case "get_window_state":
                {
                    Dictionary<string, object> sArgs = MergeStepPidWindow(step, defaultPid, defaultWindow, batchVars);
                    return InputObserveTools.ExecuteObserve(treeBuilder, sArgs);
                }
                case "perceive":
                case "parse_visual_regions":
                {
                    Dictionary<string, object> sArgs = MergeStepPidWindow(step, defaultPid, defaultWindow, batchVars);
                    return VisualPerception.ExecutePerceive(treeBuilder, registry, sArgs);
                }
                default:
                    return "ERROR: unknown batch op '" + op + "'";
            }
        }

        private static string RunPressStep(
            Dictionary<string, object> step,
            int defaultPid,
            long defaultWindow,
            Dictionary<string, string> batchVars,
            UiaActionExecutor actionExecutor)
        {
            PressRequest req = new PressRequest();
            req.RefId = ResolveVarRef(McpStdioServer.GetString(step, "ref", string.Empty), batchVars);
            req.Action = McpStdioServer.GetString(step, "action", string.Empty);
            req.Expect = McpStdioServer.GetString(step, "expect", string.Empty);
            req.FallbackClick = McpStdioServer.GetBool(step, "fallback_click", true);
            req.Pid = ResolveStepPid(step, defaultPid);
            req.WindowArg = ResolveStepWindow(step, defaultWindow);
            req.X = McpStdioServer.GetNullableDouble(step, "x");
            req.Y = McpStdioServer.GetNullableDouble(step, "y");
            req.CoordSpace = McpStdioServer.GetString(step, "coord_space", "window");
            req.Button = McpStdioServer.GetString(step, "button", "left");
            req.ClickCount = McpStdioServer.GetInt(step, "click_count", 1);
            return actionExecutor.Press(req);
        }

        private static string RunSetStep(
            Dictionary<string, object> step,
            Dictionary<string, string> batchVars,
            UiaActionExecutor actionExecutor)
        {
            string refId = ResolveVarRef(McpStdioServer.GetString(step, "ref", string.Empty), batchVars);
            string text = McpStdioServer.GetString(step, "text", string.Empty);
            string expect = McpStdioServer.GetString(step, "expect", string.Empty);
            return actionExecutor.SetValue(refId, text, expect);
        }

        private static string RunScrollStep(
            Dictionary<string, object> step,
            int defaultPid,
            long defaultWindow,
            Dictionary<string, string> batchVars,
            UiaActionExecutor actionExecutor)
        {
            ScrollRequest req = new ScrollRequest();
            req.RefId = ResolveVarRef(McpStdioServer.GetString(step, "ref", string.Empty), batchVars);
            req.Pid = ResolveStepPid(step, defaultPid);
            req.WindowArg = ResolveStepWindow(step, defaultWindow);
            req.ToNormalized = McpStdioServer.GetNullableDouble(step, "to");
            req.Direction = McpStdioServer.GetString(step, "direction", "down");
            req.Mode = McpStdioServer.GetString(step, "mode", "uia");
            req.Axis = McpStdioServer.GetString(step, "axis", "vertical");
            req.Amount = McpStdioServer.GetNullableDouble(step, "amount");
            if (!req.Amount.HasValue)
            {
                req.Amount = McpStdioServer.GetNullableDouble(step, "pages");
            }
            double? pxVal = McpStdioServer.GetNullableDouble(step, "pixels");
            if (pxVal.HasValue)
            {
                req.Pixels = (int)Math.Round(pxVal.Value);
            }
            req.X = McpStdioServer.GetNullableDouble(step, "x");
            req.Y = McpStdioServer.GetNullableDouble(step, "y");
            req.CoordSpace = McpStdioServer.GetString(step, "coord_space", "window");
            return actionExecutor.Scroll(req);
        }

        private static string RunDragStep(
            Dictionary<string, object> step,
            int defaultPid,
            long defaultWindow,
            Dictionary<string, string> batchVars,
            UiaActionExecutor actionExecutor)
        {
            DragRequest req = new DragRequest();
            req.Pid = ResolveStepPid(step, defaultPid);
            req.WindowArg = ResolveStepWindow(step, defaultWindow);
            req.FromRef = ResolveVarRef(McpStdioServer.GetString(step, "from_ref", string.Empty), batchVars);
            req.ToRef = ResolveVarRef(McpStdioServer.GetString(step, "to_ref", string.Empty), batchVars);
            req.FromX = McpStdioServer.GetNullableDouble(step, "from_x");
            req.FromY = McpStdioServer.GetNullableDouble(step, "from_y");
            req.ToX = McpStdioServer.GetNullableDouble(step, "to_x");
            req.ToY = McpStdioServer.GetNullableDouble(step, "to_y");
            req.DeltaX = McpStdioServer.GetNullableDouble(step, "dx");
            req.DeltaY = McpStdioServer.GetNullableDouble(step, "dy");
            req.CoordSpace = McpStdioServer.GetString(step, "coord_space", "window");
            req.Button = McpStdioServer.GetString(step, "button", "left");
            req.HoldMs = McpStdioServer.GetInt(step, "hold_ms", 40);
            req.DurationMs = McpStdioServer.GetInt(step, "duration_ms", 260);
            req.Steps = McpStdioServer.GetInt(step, "steps", 12);
            return actionExecutor.Drag(req);
        }

        private static string RunMenuStep(
            Dictionary<string, object> step,
            int defaultPid,
            long defaultWindow,
            UiaActionExecutor actionExecutor)
        {
            int pid = ResolveStepPid(step, defaultPid);
            long windowArg = ResolveStepWindow(step, defaultWindow);
            if (pid <= 0 && windowArg < 65536L)
            {
                return "ERROR: pid is required for menu (pass step.pid or batch.pid)";
            }
            string clickPath = McpStdioServer.GetString(step, "click_path", string.Empty);
            return actionExecutor.Menu(pid, windowArg, clickPath);
        }

        private static string RunWaitStep(Dictionary<string, object> step)
        {
            int rawMs = McpStdioServer.GetInt(step, "ms", 250);
            int ms = Math.Max(0, Math.Min(rawMs, 10000));
            string abortErr;
            if (!SleepWithAbortCheck(ms, out abortErr))
            {
                return abortErr;
            }
            return string.Format("ok: waited {0}ms", ms);
        }

        private static string RunFindStep(
            Dictionary<string, object> step,
            int defaultPid,
            long defaultWindow,
            Dictionary<string, string> batchVars,
            UiaTreeBuilder treeBuilder)
        {
            int pid = ResolveStepPid(step, defaultPid);
            long windowArg = ResolveStepWindow(step, defaultWindow);
            if (pid <= 0 && windowArg < 65536L)
            {
                return "ERROR: pid is required for find (pass step.pid or batch.pid)";
            }

            string query = McpStdioServer.GetString(step, "query", string.Empty);
            string role = McpStdioServer.GetString(step, "role", string.Empty);
            int limit = McpStdioServer.GetInt(step, "limit", 5);
            bool resetRefs = McpStdioServer.GetBool(step, "reset_refs", false);
            bool actionableOnly = McpStdioServer.GetBool(step, "actionable", false);

            FindResultData found = treeBuilder.FindElementsStructured(
                pid,
                windowArg,
                new FindElementsQuery(query, role, limit, resetRefs, actionableOnly),
                true);

            if (!string.IsNullOrEmpty(found.Error))
            {
                return found.Error;
            }
            if (found.Items.Count == 0)
            {
                return string.Format("ERROR: find matched 0 elements (query=\"{0}\", role=\"{1}\")", query, role);
            }

            FindMatchItem first = found.Items[0];
            string varName = ReadSaveVarName(step);
            if (!string.IsNullOrEmpty(varName))
            {
                batchVars[varName] = first.RefId;
                return string.Format("ok: found {0} -> ${1} ({2})", first.RefId, varName, first.Description);
            }
            return string.Format("ok: found {0} ({1})", first.RefId, first.Description);
        }

        private static string RunFindAndPressStep(
            Dictionary<string, object> step,
            int defaultPid,
            long defaultWindow,
            UiaTreeBuilder treeBuilder,
            UiaActionExecutor actionExecutor)
        {
            int pid = ResolveStepPid(step, defaultPid);
            long windowArg = ResolveStepWindow(step, defaultWindow);
            if (pid <= 0 && windowArg < 65536L)
            {
                return "ERROR: pid is required for find_and_press";
            }

            string query = McpStdioServer.GetString(step, "query", string.Empty);
            string role = McpStdioServer.GetString(step, "role", string.Empty);
            FindResultData found = treeBuilder.FindElementsStructured(
                pid,
                windowArg,
                new FindElementsQuery(query, role, 3, false, true),
                false);

            if (!string.IsNullOrEmpty(found.Error))
            {
                return found.Error;
            }
            if (found.Items.Count == 0)
            {
                return string.Format("ERROR: find_and_press matched 0 actionable elements (query=\"{0}\", role=\"{1}\")", query, role);
            }

            PressRequest req = new PressRequest();
            req.RefId = found.Items[0].RefId;
            req.Action = McpStdioServer.GetString(step, "action", string.Empty);
            req.FallbackClick = McpStdioServer.GetBool(step, "fallback_click", true);
            req.Button = McpStdioServer.GetString(step, "button", "left");
            req.ClickCount = McpStdioServer.GetInt(step, "click_count", 1);
            return actionExecutor.Press(req);
        }

        private static string RunFindAndSetStep(
            Dictionary<string, object> step,
            int defaultPid,
            long defaultWindow,
            UiaTreeBuilder treeBuilder,
            UiaActionExecutor actionExecutor)
        {
            int pid = ResolveStepPid(step, defaultPid);
            long windowArg = ResolveStepWindow(step, defaultWindow);
            if (pid <= 0 && windowArg < 65536L)
            {
                return "ERROR: pid is required for find_and_set";
            }

            string query = McpStdioServer.GetString(step, "query", string.Empty);
            string role = McpStdioServer.GetString(step, "role", string.Empty);
            string text = McpStdioServer.GetString(step, "text", string.Empty);

            FindResultData found = treeBuilder.FindElementsStructured(
                pid,
                windowArg,
                new FindElementsQuery(query, role, 5, false, true),
                false);

            if (!string.IsNullOrEmpty(found.Error))
            {
                return found.Error;
            }
            if (found.Items.Count == 0)
            {
                return string.Format("ERROR: find_and_set matched 0 elements (query=\"{0}\", role=\"{1}\")", query, role);
            }

            FindMatchItem target = found.Items[0];
            for (int i = 0; i < found.Items.Count; i++)
            {
                if (found.Items[i].IsSettable)
                {
                    target = found.Items[i];
                    break;
                }
            }
            return actionExecutor.SetValue(target.RefId, text);
        }

        private static string RunOcrFindStep(
            Dictionary<string, object> step,
            int defaultPid,
            long defaultWindow,
            Dictionary<string, string> batchVars,
            ElementRegistry registry)
        {
            int pid = ResolveStepPid(step, defaultPid);
            long windowArg = ResolveStepWindow(step, defaultWindow);
            if (pid <= 0 && windowArg < 65536L)
            {
                return "ERROR: pid is required for ocr_find";
            }

            string query = McpStdioServer.GetString(step, "query", string.Empty);
            int matchIndex = McpStdioServer.GetInt(step, "match_index", 0);
            bool resolveAx = McpStdioServer.GetBool(step, "resolve_ax", true);
            bool highlight = McpStdioServer.GetBool(step, "highlight", true);
            int limit = McpStdioServer.GetInt(step, "limit", 5);

            OcrFindOutcome outcome = LocalOcrRecognizer.ExecuteOcrFind(
                registry,
                pid,
                windowArg,
                query,
                matchIndex,
                resolveAx,
                highlight,
                limit);

            if (!string.IsNullOrEmpty(outcome.Error))
            {
                return outcome.Error;
            }

            string varName = ReadSaveVarName(step);
            if (!string.IsNullOrEmpty(varName) && !string.IsNullOrEmpty(outcome.FirstRef))
            {
                batchVars[varName] = outcome.FirstRef;
                return string.Format("ok: ocr_find -> {0} (${1})", outcome.FirstRef, varName);
            }
            return "ok: " + UiaTreeBuilder.OneLine(outcome.Text);
        }

        private static string RunAssertStep(
            Dictionary<string, object> step,
            int defaultPid,
            long defaultWindow,
            Dictionary<string, string> batchVars,
            UiaTreeBuilder treeBuilder,
            ElementRegistry registry)
        {
            string rawRef = McpStdioServer.GetString(step, "ref", string.Empty);
            string refId = ResolveVarRef(rawRef, batchVars);
            string contains = McpStdioServer.GetString(step, "contains", string.Empty).Trim();

            if (!string.IsNullOrWhiteSpace(refId))
            {
                ElementEntry entry = registry.Resolve(refId);
                if (entry == null)
                {
                    return "ERROR: assert unknown ref " + refId;
                }
                if (string.IsNullOrEmpty(contains))
                {
                    return string.Format("ok: assert exists {0} ({1})", entry.RefId, UiaTreeBuilder.Clamp(entry.Description, 60));
                }

                string descMatch = entry.Description ?? string.Empty;
                string liveName = string.Empty;
                try
                {
                    liveName = entry.Element.Current.Name ?? string.Empty;
                }
                catch (Exception)
                {
                }

                if (descMatch.IndexOf(contains, StringComparison.OrdinalIgnoreCase) >= 0
                    || liveName.IndexOf(contains, StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    return string.Format("ok: assert passed on {0} ({1})", entry.RefId, UiaTreeBuilder.Clamp(descMatch, 60));
                }
                return string.Format("ERROR: assert failed on {0}; expected '{1}', got '{2}'", entry.RefId, contains, UiaTreeBuilder.Clamp(descMatch, 80));
            }

            int pid = ResolveStepPid(step, defaultPid);
            long windowArg = ResolveStepWindow(step, defaultWindow);
            string query = McpStdioServer.GetString(step, "query", contains);
            string role = McpStdioServer.GetString(step, "role", string.Empty);
            if ((pid <= 0 && windowArg < 65536L) || (string.IsNullOrWhiteSpace(query) && string.IsNullOrWhiteSpace(role)))
            {
                return "ERROR: assert requires `ref` or (`pid` + `query`/`role`)";
            }

            FindResultData found = treeBuilder.FindElementsStructured(
                pid,
                windowArg,
                new FindElementsQuery(query, role, 1, false, false),
                false);
            if (!string.IsNullOrEmpty(found.Error))
            {
                return found.Error;
            }
            if (found.Items.Count == 0)
            {
                return string.Format("ERROR: assert failed; element not found (query=\"{0}\", role=\"{1}\")", query, role);
            }
            return string.Format("ok: assert matched {0} ({1})", found.Items[0].RefId, found.Items[0].Description);
        }

        private static Dictionary<string, object> MergeStepPidWindow(
            Dictionary<string, object> step,
            int defaultPid,
            long defaultWindow,
            Dictionary<string, string> batchVars)
        {
            Dictionary<string, object> copy = new Dictionary<string, object>();
            if (step != null)
            {
                foreach (KeyValuePair<string, object> kv in step) copy[kv.Key] = kv.Value;
            }
            if (!copy.ContainsKey("pid") && defaultPid > 0) copy["pid"] = defaultPid;
            if (!copy.ContainsKey("window") && defaultWindow != 0) copy["window"] = defaultWindow;
            string rawRef = McpStdioServer.GetString(copy, "ref", string.Empty);
            if (!string.IsNullOrEmpty(rawRef)) copy["ref"] = ResolveVarRef(rawRef, batchVars);
            return copy;
        }

        private static string RunShotStep(Dictionary<string, object> step, int defaultPid, long defaultWindow)
        {
            string scope = McpStdioServer.GetString(step, "scope", "window").Trim().ToLowerInvariant();
            if (scope == "desktop")
            {
                return InputObserveTools.ExecuteShotDesktop(step);
            }
            int pid = ResolveStepPid(step, defaultPid);
            long windowArg = ResolveStepWindow(step, defaultWindow);
            if (pid <= 0 && windowArg < 65536L)
            {
                return "ERROR: pid is required for shot";
            }

            int resolvedIdx;
            string error;
            IntPtr hWnd = UiaTreeBuilder.ResolveWindowHandle(pid, windowArg, out resolvedIdx, out error);
            if (hWnd == IntPtr.Zero)
            {
                return error;
            }

            int effectivePid = pid > 0 ? pid : ResolvePid(hWnd);
            string customPath = McpStdioServer.GetString(step, "path", string.Empty);
            bool runOcr = McpStdioServer.GetBool(step, "ocr", false);
            bool runOcrBoxes = McpStdioServer.GetBool(step, "ocr_boxes", false);

            CaptureResult capture = WindowCapturer.CaptureWindow(hWnd, effectivePid, customPath);
            if (!capture.Ok)
            {
                return capture.Error;
            }

            CursorReporter.ReportWindowAction("shot", effectivePid, hWnd, "静默截图");
            string summary = string.Format("saved: {0} ({1}x{2})", capture.SavedPath, capture.Width, capture.Height);
            if (!runOcr && !runOcrBoxes)
            {
                return summary;
            }

            Win32Native.RECT winRect;
            Win32Native.GetWindowRect(hWnd, out winRect);
            string ocrErr;
            List<OcrBox> boxes = LocalOcrRecognizer.RecognizeBoxesBgra(
                capture.BgraPixels,
                capture.Width,
                capture.Height,
                winRect.Left,
                winRect.Top,
                out ocrErr);
            if (!string.IsNullOrEmpty(ocrErr))
            {
                return summary + "\n" + ocrErr;
            }
            if (runOcrBoxes)
            {
                return summary + "\n--- OCR BOXES ---\n" + LocalOcrRecognizer.FormatBoxes(boxes);
            }
            return summary + "\n--- OCR ---\n" + LocalOcrRecognizer.RecognizeBgra(capture.BgraPixels, capture.Width, capture.Height);
        }

        private static List<Dictionary<string, object>> ExtractSteps(Dictionary<string, object> args)
        {
            List<Dictionary<string, object>> result = new List<Dictionary<string, object>>();
            object rawSteps;
            if (args == null || !args.TryGetValue("steps", out rawSteps) || rawSteps == null)
            {
                return result;
            }

            IEnumerable items = rawSteps as IEnumerable;
            if (items == null)
            {
                return result;
            }
            foreach (object item in items)
            {
                Dictionary<string, object> dict = item as Dictionary<string, object>;
                if (dict != null)
                {
                    result.Add(dict);
                }
            }
            return result;
        }

        private static int ResolveStepPid(Dictionary<string, object> step, int defaultPid)
        {
            int stepPid = McpStdioServer.GetInt(step, "pid", 0);
            return stepPid > 0 ? stepPid : defaultPid;
        }

        private static long ResolveStepWindow(Dictionary<string, object> step, long defaultWindow)
        {
            object rawWin;
            if (step != null && step.TryGetValue("window", out rawWin) && rawWin != null)
            {
                return McpStdioServer.GetLong(step, "window", defaultWindow);
            }
            return defaultWindow;
        }

        private static string ReadSaveVarName(Dictionary<string, object> step)
        {
            string raw = McpStdioServer.GetString(step, "save_as", string.Empty);
            if (string.IsNullOrWhiteSpace(raw))
            {
                raw = McpStdioServer.GetString(step, "as", string.Empty);
            }
            string trimmed = raw.Trim();
            if (trimmed.StartsWith("$", StringComparison.Ordinal))
            {
                trimmed = trimmed.Substring(1);
            }
            return trimmed;
        }

        private static string ResolveVarRef(string raw, Dictionary<string, string> batchVars)
        {
            string trimmed = (raw ?? string.Empty).Trim();
            if (!trimmed.StartsWith("$", StringComparison.Ordinal))
            {
                return trimmed;
            }
            string key = trimmed.Substring(1);
            string bound;
            if (batchVars.TryGetValue(key, out bound))
            {
                return bound;
            }
            return trimmed;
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
                    error = "EMERGENCY_STOP active (" + abortReason + ")";
                    return false;
                }
                int slice = Math.Min(50, totalMs - elapsed);
                Thread.Sleep(slice);
                elapsed += slice;
            }
            return true;
        }

        private static void SendBatchStatus(int index, int total, string op, int pid)
        {
            Dictionary<string, object> cmd = new Dictionary<string, object>();
            cmd["cmd"] = "status_bar";
            cmd["text"] = string.Format("AI 批处理 · 步骤 {0}/{1} · {2}", index, total, op);
            cmd["state"] = "active";
            cmd["hold"] = 3.5;
            if (pid > 0)
            {
                cmd["pid"] = pid;
                cmd["app"] = UiaTreeBuilder.GetProcessNameSafe(pid);
            }
            CursorPipeClient.NotifyAsync(cmd, false);
        }

        private static int ResolvePid(IntPtr hWnd)
        {
            uint pid;
            Win32Native.GetWindowThreadProcessId(hWnd, out pid);
            return (int)pid;
        }
    }
}
