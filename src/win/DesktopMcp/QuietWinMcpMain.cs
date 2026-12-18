using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Principal;
using System.Text;
using System.Web.Script.Serialization;
using System.Windows.Automation;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    internal static class QuietWinMcpMain
    {
        private static readonly ElementRegistry Registry = new ElementRegistry();
        private static readonly UiaTreeBuilder TreeBuilder = new UiaTreeBuilder(Registry);
        private static readonly UiaActionExecutor ActionExecutor = new UiaActionExecutor(Registry);
        private static bool _cursorEnabled = true;

        internal static bool IsCursorEnabled { get { return _cursorEnabled; } }

        [STAThread]
        public static int Main(string[] args)
        {
            if (HasArg(args, "--selftest"))
            {
                Utf8Stdio.WriteOutLine(ToolInfo());
                Utf8Stdio.WriteOutLine("---");
                Utf8Stdio.WriteOutLine(UiaTreeBuilder.FormatAppsList());
                return 0;
            }

            List<Dictionary<string, object>> tools = BuildToolSchemas();
            McpStdioServer server = new McpStdioServer(
                "quiet-win",
                "2.3.0",
                "Zero-intrusion Windows UI Automation MCP. Loop: apps -> windows -> observe/perceive/tree -> press/set/key/hover/menu/scroll/drag/clipboard/shot/record/replay. Never raises windows, steals focus, or touches physical mouse/keyboard.",
                tools,
                DispatchTool);

            Utf8Stdio.WriteErrLine("[quiet-win] ready (pid=" + Process.GetCurrentProcess().Id + ")");
            server.Run();
            return 0;
        }

        private static bool HasArg(string[] args, string target)
        {
            if (args == null) return false;
            for (int i = 0; i < args.Length; i++)
            {
                if (string.Equals(args[i], target, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
            return false;
        }

        private static Dictionary<string, object> DispatchTool(string name, Dictionary<string, object> args)
        {
            Stopwatch sw = TrajectoryRecorder.IsRecording ? Stopwatch.StartNew() : null;
            Dictionary<string, object> res = DispatchCoreTool(name, args);
            if (sw != null && TrajectoryRecorder.IsRecording)
            {
                sw.Stop();
                bool isErr = McpStdioServer.GetBool(res, "isError", false);
                string preview = ExtractFirstContentText(res);
                TrajectoryRecorder.RecordExecution(name, args, preview, isErr, (int)sw.ElapsedMilliseconds);
            }
            return res;
        }

        private static string ExtractFirstContentText(Dictionary<string, object> res)
        {
            object cObj;
            if (res != null && res.TryGetValue("content", out cObj) && cObj is System.Collections.IEnumerable)
            {
                foreach (object item in (System.Collections.IEnumerable)cObj)
                {
                    Dictionary<string, object> d = item as Dictionary<string, object>;
                    if (d != null) return McpStdioServer.GetString(d, "text", string.Empty);
                }
            }
            return string.Empty;
        }

        internal static Dictionary<string, object> DispatchCoreTool(string name, Dictionary<string, object> args)
        {
            switch (name)
            {
                case "info":
                    return McpStdioServer.TextResult(ToolInfo(), false);
                case "apps":
                    return McpStdioServer.TextResult(UiaTreeBuilder.FormatAppsList(), false);
                case "windows":
                    return HandleWindows(args);
                case "tree":
                    return HandleTree(args);
                case "find":
                    return HandleFind(args);
                case "batch":
                    return HandleBatch(args);
                case "ocr_find":
                    return HandleOcrFind(args);
                case "press":
                    return HandlePress(args);
                case "set":
                    return HandleSet(args);
                case "menu":
                    return HandleMenu(args);
                case "scroll":
                    return HandleScroll(args);
                case "drag":
                    return HandleDrag(args);
                case "shot":
                    return HandleShot(args);
                case "cursor":
                    return HandleCursor(args);
                case "control":
                    return HandleControl(args);
                case "pip":
                    return HandlePip(args);
                case "key":
                {
                    string res = InputObserveTools.ExecuteKey(Registry, args);
                    bool isErr = res.StartsWith("ERROR:", StringComparison.Ordinal);
                    if (!isErr && McpStdioServer.GetBool(args, "delta", false))
                    {
                        int kPid = McpStdioServer.GetInt(args, "pid", 0);
                        long kWin = McpStdioServer.GetLong(args, "window", 0);
                        if (kPid <= 0 && kWin < 65536L)
                        {
                            string kRef = McpStdioServer.GetString(args, "ref", string.Empty);
                            ElementEntry entry = Registry.Resolve(kRef);
                            if (entry != null)
                            {
                                kPid = entry.Pid;
                                if (entry.WindowHwnd != IntPtr.Zero) kWin = entry.WindowHwnd.ToInt64();
                            }
                            else
                            {
                                VisualRegionEntry vEntry = VisualPerception.ResolveVisualRef(kRef);
                                if (vEntry != null)
                                {
                                    kPid = vEntry.Pid;
                                    if (vEntry.Hwnd != IntPtr.Zero) kWin = vEntry.Hwnd.ToInt64();
                                }
                            }
                        }
                        string d = DualChannelDeltaEngine.FormatDelta(TreeBuilder, kPid, kWin);
                        if (!string.IsNullOrEmpty(d)) res = res + "\n" + d;
                    }
                    return McpStdioServer.TextResult(res, isErr);
                }
                case "clipboard":
                {
                    string res = InputObserveTools.ExecuteClipboard(args);
                    return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
                }
                case "hover":
                {
                    string res = InputObserveTools.ExecuteHover(Registry, args);
                    return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
                }
                case "observe":
                {
                    string res = InputObserveTools.ExecuteObserve(TreeBuilder, args);
                    return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
                }
                case "perceive":
                {
                    string res = VisualPerception.ExecutePerceive(TreeBuilder, Registry, args);
                    return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
                }
                case "record":
                {
                    string res = TrajectoryRecorder.ExecuteRecord(args);
                    return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
                }
                case "replay":
                {
                    string res = TrajectoryRecorder.ExecuteReplay(args, DispatchCoreTool);
                    return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
                }
                default:
                    return McpStdioServer.TextResult("ERROR: unknown tool " + name, true);
            }
        }

        private static Dictionary<string, object> HandleWindows(Dictionary<string, object> args)
        {
            int pid = McpStdioServer.GetInt(args, "pid", 0);
            if (pid <= 0)
            {
                return McpStdioServer.TextResult("ERROR: pid is required (see `apps`)", true);
            }
            return McpStdioServer.TextResult(UiaTreeBuilder.FormatWindowsList(pid), false);
        }

        private static Dictionary<string, object> HandleTree(Dictionary<string, object> args)
        {
            int pid = McpStdioServer.GetInt(args, "pid", 0);
            long windowArg = McpStdioServer.GetLong(args, "window", 0);
            if (pid <= 0 && windowArg < 65536L)
            {
                return McpStdioServer.TextResult("ERROR: pid is required (see `apps`)", true);
            }
            int limit = McpStdioServer.GetInt(args, "limit", 300);
            int depth = McpStdioServer.GetInt(args, "max_depth", 0);
            if (depth <= 0)
            {
                depth = McpStdioServer.GetInt(args, "depth", 12);
            }
            bool interactiveOnly = McpStdioServer.GetBool(args, "interactive_only", false);
            string res = TreeBuilder.BuildTree(pid, windowArg, limit, depth, interactiveOnly);
            return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
        }

        private static Dictionary<string, object> HandleFind(Dictionary<string, object> args)
        {
            int pid = McpStdioServer.GetInt(args, "pid", 0);
            long windowArg = McpStdioServer.GetLong(args, "window", 0);
            if (pid <= 0 && windowArg < 65536L)
            {
                return McpStdioServer.TextResult("ERROR: pid is required (see `apps`)", true);
            }
            string query = McpStdioServer.GetString(args, "query", string.Empty);
            string role = McpStdioServer.GetString(args, "role", string.Empty);
            int limit = McpStdioServer.GetInt(args, "limit", 30);
            bool resetRefs = McpStdioServer.GetBool(args, "reset_refs", true);
            bool actionable = McpStdioServer.GetBool(args, "actionable", false);

            string res = TreeBuilder.FindElements(
                pid,
                windowArg,
                new FindElementsQuery(query, role, limit, resetRefs, actionable));
            return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
        }

        private static Dictionary<string, object> HandleBatch(Dictionary<string, object> args)
        {
            bool hasFailure;
            string res = BatchExecutor.ExecuteBatch(args, TreeBuilder, ActionExecutor, Registry, out hasFailure);
            return McpStdioServer.TextResult(res, hasFailure);
        }

        private static Dictionary<string, object> HandleOcrFind(Dictionary<string, object> args)
        {
            int pid = McpStdioServer.GetInt(args, "pid", 0);
            long windowArg = McpStdioServer.GetLong(args, "window", 0);
            if (pid <= 0 && windowArg < 65536L)
            {
                return McpStdioServer.TextResult("ERROR: pid is required (see `apps`)", true);
            }

            string query = McpStdioServer.GetString(args, "query", string.Empty);
            int matchIndex = McpStdioServer.GetInt(args, "match_index", 0);
            bool resolveAx = McpStdioServer.GetBool(args, "resolve_ax", true);
            bool highlight = McpStdioServer.GetBool(args, "highlight", true);
            int limit = McpStdioServer.GetInt(args, "limit", 15);
            bool fast = McpStdioServer.GetBool(args, "fast", true);

            OcrFindOutcome outcome = LocalOcrRecognizer.ExecuteOcrFind(
                Registry,
                pid,
                windowArg,
                query,
                matchIndex,
                resolveAx,
                highlight,
                limit,
                fast);

            if (!string.IsNullOrEmpty(outcome.Error))
            {
                return McpStdioServer.TextResult(outcome.Error, true);
            }
            return McpStdioServer.TextResult(outcome.Text, false);
        }

        private static Dictionary<string, object> HandlePress(Dictionary<string, object> args)
        {
            PressRequest req = new PressRequest();
            req.RefId = McpStdioServer.GetString(args, "ref", string.Empty);
            req.CaptureId = McpStdioServer.GetString(args, "capture_id", string.Empty);
            req.Action = McpStdioServer.GetString(args, "action", string.Empty);
            req.Expect = McpStdioServer.GetString(args, "expect", string.Empty);
            req.FallbackClick = McpStdioServer.GetBool(args, "fallback_click", true);
            req.Pid = McpStdioServer.GetInt(args, "pid", 0);
            req.WindowArg = McpStdioServer.GetLong(args, "window", 0);
            req.X = McpStdioServer.GetNullableDouble(args, "x");
            req.Y = McpStdioServer.GetNullableDouble(args, "y");
            req.CoordSpace = McpStdioServer.GetString(args, "coord_space", "window");
            req.Button = McpStdioServer.GetString(args, "button", "left");
            req.ClickCount = McpStdioServer.GetInt(args, "click_count", 1);

            string res = ActionExecutor.Press(req);
            bool isErr = res.StartsWith("ERROR:", StringComparison.Ordinal);
            if (!isErr && McpStdioServer.GetBool(args, "delta", false))
            {
                int dPid = req.Pid;
                long dWin = req.WindowArg;
                if (dPid <= 0 && dWin < 65536L && !string.IsNullOrWhiteSpace(req.RefId))
                {
                    ElementEntry entry = Registry.Resolve(req.RefId);
                    if (entry != null)
                    {
                        dPid = entry.Pid;
                        if (entry.WindowHwnd != IntPtr.Zero) dWin = entry.WindowHwnd.ToInt64();
                    }
                    else
                    {
                        VisualRegionEntry vEntry = VisualPerception.ResolveVisualRef(req.RefId);
                        if (vEntry != null)
                        {
                            dPid = vEntry.Pid;
                            if (vEntry.Hwnd != IntPtr.Zero) dWin = vEntry.Hwnd.ToInt64();
                        }
                    }
                }
                string d = DualChannelDeltaEngine.FormatDelta(TreeBuilder, dPid, dWin);
                if (!string.IsNullOrEmpty(d)) res = res + "\n" + d;
            }
            return McpStdioServer.TextResult(res, isErr);
        }

        private static Dictionary<string, object> HandleSet(Dictionary<string, object> args)
        {
            string refId = McpStdioServer.GetString(args, "ref", string.Empty);
            string text = McpStdioServer.GetString(args, "text", string.Empty);
            string expect = McpStdioServer.GetString(args, "expect", string.Empty);
            string res = ActionExecutor.SetValue(refId, text, expect);
            bool isErr = res.StartsWith("ERROR:", StringComparison.Ordinal);
            if (!isErr && McpStdioServer.GetBool(args, "delta", false))
            {
                ElementEntry entry = Registry.Resolve(refId);
                if (entry != null)
                {
                    long dWin = entry.WindowHwnd != IntPtr.Zero ? entry.WindowHwnd.ToInt64() : 0;
                    string d = DualChannelDeltaEngine.FormatDelta(TreeBuilder, entry.Pid, dWin);
                    if (!string.IsNullOrEmpty(d)) res = res + "\n" + d;
                }
            }
            return McpStdioServer.TextResult(res, isErr);
        }

        private static Dictionary<string, object> HandleMenu(Dictionary<string, object> args)
        {
            int pid = McpStdioServer.GetInt(args, "pid", 0);
            long windowArg = McpStdioServer.GetLong(args, "window", 0);
            if (pid <= 0 && windowArg < 65536L)
            {
                return McpStdioServer.TextResult("ERROR: pid is required", true);
            }
            string clickPath = McpStdioServer.GetString(args, "click_path", string.Empty);
            string res = ActionExecutor.Menu(pid, windowArg, clickPath);
            return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
        }

        private static Dictionary<string, object> HandleScroll(Dictionary<string, object> args)
        {
            ScrollRequest req = new ScrollRequest();
            req.RefId = McpStdioServer.GetString(args, "ref", string.Empty);
            req.Pid = McpStdioServer.GetInt(args, "pid", 0);
            req.WindowArg = McpStdioServer.GetLong(args, "window", 0);
            req.ToNormalized = McpStdioServer.GetNullableDouble(args, "to");
            req.Direction = McpStdioServer.GetString(args, "direction", "down");
            req.Mode = McpStdioServer.GetString(args, "mode", "uia");
            req.Axis = McpStdioServer.GetString(args, "axis", "vertical");
            req.Amount = McpStdioServer.GetNullableDouble(args, "amount");
            if (!req.Amount.HasValue)
            {
                req.Amount = McpStdioServer.GetNullableDouble(args, "pages");
            }
            double? pxVal = McpStdioServer.GetNullableDouble(args, "pixels");
            if (pxVal.HasValue)
            {
                req.Pixels = (int)Math.Round(pxVal.Value);
            }
            req.X = McpStdioServer.GetNullableDouble(args, "x");
            req.Y = McpStdioServer.GetNullableDouble(args, "y");
            req.CoordSpace = McpStdioServer.GetString(args, "coord_space", "window");

            string res = ActionExecutor.Scroll(req);
            return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
        }

        private static Dictionary<string, object> HandleDrag(Dictionary<string, object> args)
        {
            DragRequest req = new DragRequest();
            req.Pid = McpStdioServer.GetInt(args, "pid", 0);
            req.WindowArg = McpStdioServer.GetLong(args, "window", 0);
            req.FromRef = McpStdioServer.GetString(args, "from_ref", string.Empty);
            req.ToRef = McpStdioServer.GetString(args, "to_ref", string.Empty);
            req.FromX = McpStdioServer.GetNullableDouble(args, "from_x");
            req.FromY = McpStdioServer.GetNullableDouble(args, "from_y");
            req.ToX = McpStdioServer.GetNullableDouble(args, "to_x");
            req.ToY = McpStdioServer.GetNullableDouble(args, "to_y");
            req.DeltaX = McpStdioServer.GetNullableDouble(args, "dx");
            req.DeltaY = McpStdioServer.GetNullableDouble(args, "dy");
            req.CoordSpace = McpStdioServer.GetString(args, "coord_space", "window");
            req.Button = McpStdioServer.GetString(args, "button", "left");
            req.HoldMs = McpStdioServer.GetInt(args, "hold_ms", 40);
            req.DurationMs = McpStdioServer.GetInt(args, "duration_ms", 260);
            req.Steps = McpStdioServer.GetInt(args, "steps", 12);

            string res = ActionExecutor.Drag(req);
            return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
        }

        private static Dictionary<string, object> HandleShot(Dictionary<string, object> args)
        {
            string scope = McpStdioServer.GetString(args, "scope", "window").Trim().ToLowerInvariant();
            if (scope == "desktop")
            {
                string desktopRes = InputObserveTools.ExecuteShotDesktop(args);
                return McpStdioServer.TextResult(desktopRes, desktopRes.StartsWith("ERROR:", StringComparison.Ordinal));
            }

            int pid = McpStdioServer.GetInt(args, "pid", 0);
            long windowArg = McpStdioServer.GetLong(args, "window", 0);
            if (pid <= 0 && windowArg < 65536L)
            {
                return McpStdioServer.TextResult("ERROR: pid is required when scope='window'", true);
            }

            int resolvedIdx;
            string error;
            IntPtr hWnd = UiaTreeBuilder.ResolveWindowHandle(pid, windowArg, out resolvedIdx, out error);
            if (hWnd == IntPtr.Zero)
            {
                return McpStdioServer.TextResult(error, true);
            }

            int effectivePid = pid > 0 ? pid : ResolvePidFromHwnd(hWnd);
            string customPath = McpStdioServer.GetString(args, "path", string.Empty);
            bool runOcrBoxes = McpStdioServer.GetBool(args, "ocr_boxes", false);
            bool runOcr = McpStdioServer.GetBool(args, "ocr", false) || runOcrBoxes;
            bool fastOcr = McpStdioServer.GetBool(args, "fast_ocr", true);

            CaptureResult capture = WindowCapturer.CaptureWindow(hWnd, effectivePid, customPath);
            if (!capture.Ok)
            {
                return McpStdioServer.TextResult(capture.Error, true);
            }

            Win32Native.RECT winRectCap;
            Win32Native.GetWindowRect(hWnd, out winRectCap);
            RegisteredCapture regCap = CaptureRegistry.Register(
                "window",
                effectivePid,
                hWnd,
                new System.Drawing.Rectangle(winRectCap.Left, winRectCap.Top, capture.Width, capture.Height),
                capture.SavedPath);

            CursorReporter.ReportWindowAction("shot", effectivePid, hWnd, "静默截图");
            string summary = string.Format(
                "saved: {0} (wid={1} 0x{2:X}, {3}x{4}, capture_id={5}, silent, not raised)",
                capture.SavedPath,
                hWnd.ToInt64(),
                hWnd.ToInt64(),
                capture.Width,
                capture.Height,
                regCap.CaptureId);

            if (!runOcr)
            {
                return McpStdioServer.TextResult(summary, false);
            }

            if (runOcrBoxes)
            {
                Win32Native.RECT winRect;
                Win32Native.GetWindowRect(hWnd, out winRect);
                string ocrErr;
                List<OcrBox> boxes = LocalOcrRecognizer.RecognizeBoxesBgra(
                    capture.BgraPixels,
                    capture.Width,
                    capture.Height,
                    winRect.Left,
                    winRect.Top,
                    fastOcr,
                    out ocrErr);
                string boxText = string.IsNullOrEmpty(ocrErr)
                    ? LocalOcrRecognizer.FormatBoxes(boxes)
                    : ocrErr;
                return McpStdioServer.TextResult(summary + "\n--- OCR BOXES ---\n" + boxText, false);
            }

            string extracted = LocalOcrRecognizer.RecognizeBgra(capture.BgraPixels, capture.Width, capture.Height, fastOcr);
            return McpStdioServer.TextResult(summary + "\n--- OCR ---\n" + extracted, false);
        }

        private static Dictionary<string, object> HandleCursor(Dictionary<string, object> args)
        {
            string action = McpStdioServer.GetString(args, "action", "status").Trim().ToLowerInvariant();
            if (string.IsNullOrEmpty(action))
            {
                action = "status";
            }

            switch (action)
            {
                case "on":
                case "enable":
                {
                    _cursorEnabled = true;
                    Dictionary<string, object> cmd = new Dictionary<string, object>();
                    cmd["cmd"] = "config";
                    cmd["enabled"] = true;
                    Dictionary<string, object> reply = CursorPipeClient.SendCommand(cmd, true);
                    return McpStdioServer.TextResult(
                        "ok: visual cursor enabled; daemon=" + FormatPipeReply(reply, "unavailable"),
                        false);
                }
                case "off":
                case "disable":
                {
                    _cursorEnabled = false;
                    Dictionary<string, object> cmd = new Dictionary<string, object>();
                    cmd["cmd"] = "config";
                    cmd["enabled"] = false;
                    Dictionary<string, object> reply = CursorPipeClient.SendCommand(cmd, false);
                    return McpStdioServer.TextResult(
                        "ok: visual cursor disabled; daemon=" + FormatPipeReply(reply, "not running"),
                        false);
                }
                case "hide":
                {
                    Dictionary<string, object> cmd = new Dictionary<string, object>();
                    cmd["cmd"] = "hide";
                    Dictionary<string, object> reply = CursorPipeClient.SendCommand(cmd, false);
                    return McpStdioServer.TextResult(
                        "ok: visual cursor hidden; daemon=" + FormatPipeReply(reply, "not running"),
                        false);
                }
                case "quit":
                case "stop":
                {
                    Dictionary<string, object> cmd = new Dictionary<string, object>();
                    cmd["cmd"] = "quit";
                    Dictionary<string, object> reply = CursorPipeClient.SendCommand(cmd, false);
                    return McpStdioServer.TextResult(
                        "ok: visual cursor daemon stopped; reply=" + FormatPipeReply(reply, "not running"),
                        false);
                }
                case "config":
                {
                    Dictionary<string, object> cmd = BuildCursorConfigCommand(args);
                    Dictionary<string, object> reply = CursorPipeClient.SendCommand(cmd, true);
                    return McpStdioServer.TextResult(
                        "ok: cursor config updated; daemon=" + FormatPipeReply(reply, "unavailable"),
                        false);
                }
                case "status":
                {
                    Dictionary<string, object> ping = new Dictionary<string, object>();
                    ping["cmd"] = "ping";
                    Dictionary<string, object> reply = CursorPipeClient.SendCommand(ping, false);
                    string text = string.Format(
                        "enabled: {0}\npipe: {1}\ndaemon: {2}",
                        _cursorEnabled,
                        IpcPaths.GetCursorPipeFullPath(),
                        FormatPipeReply(reply, "not running"));
                    return McpStdioServer.TextResult(text, false);
                }
                default:
                    return McpStdioServer.TextResult(
                        "ERROR: unknown cursor action '" + action + "'; supported: status, on, off, hide, config, quit",
                        true);
            }
        }

        private static Dictionary<string, object> BuildCursorConfigCommand(Dictionary<string, object> args)
        {
            Dictionary<string, object> cmd = new Dictionary<string, object>();
            cmd["cmd"] = "config";

            string color = McpStdioServer.GetString(args, "color", string.Empty).Trim();
            if (string.IsNullOrEmpty(color))
            {
                color = McpStdioServer.GetString(args, "accentHex", string.Empty).Trim();
            }
            if (!string.IsNullOrEmpty(color)) cmd["color"] = color;

            CopyBoolArg(args, "show_label", cmd, "showLabel");
            CopyBoolArg(args, "show_trail", cmd, "showTrail");
            CopyBoolArg(args, "show_box", cmd, "showBox");
            CopyBoolArg(args, "show_status", cmd, "showStatus");
            CopyBoolArg(args, "reset_status_position", cmd, "resetStatusPosition");
            CopyBoolArg(args, "esc_abort", cmd, "escAbort");

            string layerMode = McpStdioServer.GetString(args, "layer_mode", string.Empty).Trim();
            if (!string.IsNullOrEmpty(layerMode)) cmd["layerMode"] = layerMode;

            double? idleTimeout = McpStdioServer.GetNullableDouble(args, "idle_timeout");
            if (idleTimeout.HasValue) cmd["idleTimeout"] = idleTimeout.Value;

            return cmd;
        }

        private static Dictionary<string, object> HandleControl(Dictionary<string, object> args)
        {
            string res = SafetyGuard.ExecuteControlTool(args);
            return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
        }

        private static Dictionary<string, object> HandlePip(Dictionary<string, object> args)
        {
            string action = McpStdioServer.GetString(args, "action", "status").Trim().ToLowerInvariant();
            if (string.IsNullOrEmpty(action))
            {
                action = "status";
            }

            Dictionary<string, object> cmd = new Dictionary<string, object>();
            cmd["cmd"] = "pip";
            cmd["action"] = action;

            string mode = McpStdioServer.GetString(args, "mode", string.Empty).Trim();
            if (!string.IsNullOrEmpty(mode)) cmd["mode"] = mode;

            string layout = McpStdioServer.GetString(args, "layout", string.Empty).Trim();
            if (!string.IsNullOrEmpty(layout)) cmd["layout"] = layout;

            string size = McpStdioServer.GetString(args, "size", string.Empty).Trim();
            if (!string.IsNullOrEmpty(size)) cmd["size"] = size;

            string corner = McpStdioServer.GetString(args, "corner", string.Empty).Trim();
            if (!string.IsNullOrEmpty(corner)) cmd["corner"] = corner;

            long wid = McpStdioServer.GetLong(args, "wid", 0);
            if (wid > 0) cmd["wid"] = wid;

            double? fps = McpStdioServer.GetNullableDouble(args, "fps");
            if (fps.HasValue) cmd["fps"] = fps.Value;

            double? idleTimeout = McpStdioServer.GetNullableDouble(args, "idle_timeout");
            if (idleTimeout.HasValue) cmd["idleTimeout"] = idleTimeout.Value;

            CopyBoolArg(args, "pinned", cmd, "pinned");
            CopyBoolArg(args, "auto_follow", cmd, "autoFollow");

            bool shouldLaunch = action != "status"
                && action != "hide"
                && action != "off"
                && action != "clear";

            Dictionary<string, object> reply = CursorPipeClient.SendCommand(cmd, shouldLaunch);
            if (reply == null)
            {
                return McpStdioServer.TextResult(
                    "pip: daemon not running (call `pip(action:\"show\")` or run any window action to start quiet-cursor)",
                    false);
            }
            return McpStdioServer.TextResult(FormatPipeReply(reply, "ok"), false);
        }

        private static void CopyBoolArg(
            Dictionary<string, object> src,
            string srcKey,
            Dictionary<string, object> dst,
            string dstKey)
        {
            object val;
            if (src != null && src.TryGetValue(srcKey, out val) && val != null)
            {
                dst[dstKey] = McpStdioServer.GetBool(src, srcKey, false);
            }
        }

        private static string FormatPipeReply(Dictionary<string, object> reply, string fallback)
        {
            if (reply == null)
            {
                return fallback;
            }
            JavaScriptSerializer serializer = IpcPaths.CreateSerializer();
            return serializer.Serialize(reply);
        }

        private static string ToolInfo()
        {
            Process current = Process.GetCurrentProcess();
            string binPath;
            try
            {
                binPath = current.MainModule.FileName;
            }
            catch (Win32Exception)
            {
                binPath = Environment.CommandLine;
            }
            catch (InvalidOperationException)
            {
                binPath = Environment.CommandLine;
            }
            catch (NotSupportedException)
            {
                binPath = Environment.CommandLine;
            }

            bool uiaReady = false;
            try
            {
                uiaReady = (AutomationElement.RootElement != null);
            }
            catch (ElementNotAvailableException)
            {
                uiaReady = false;
            }
            catch (InvalidOperationException)
            {
                uiaReady = false;
            }
            catch (COMException)
            {
                uiaReady = false;
            }

            StringBuilder sb = new StringBuilder();
            sb.AppendLine("uia: " + (uiaReady ? "ready" : "unavailable"));
            sb.AppendLine("binary: " + binPath);
            sb.AppendLine(string.Format("process: {0} pid={1} elevated={2}",
                current.ProcessName, current.Id, IsCurrentProcessElevated()));
            sb.AppendLine("os: " + Environment.OSVersion.VersionString);
            sb.AppendLine("cursor_pipe: " + IpcPaths.GetCursorPipeFullPath());
            sb.Append("ocr: " + LocalOcrRecognizer.GetActiveOcrLanguageInfo());
            return sb.ToString();
        }

        private static bool IsCurrentProcessElevated()
        {
            try
            {
                using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
                {
                    WindowsPrincipal principal = new WindowsPrincipal(identity);
                    return principal.IsInRole(WindowsBuiltInRole.Administrator);
                }
            }
            catch (SecurityException)
            {
                return false;
            }
            catch (UnauthorizedAccessException)
            {
                return false;
            }
            catch (InvalidOperationException)
            {
                return false;
            }
            catch (Win32Exception)
            {
                return false;
            }
        }

        private static int ResolvePidFromHwnd(IntPtr hWnd)
        {
            uint pid;
            Win32Native.GetWindowThreadProcessId(hWnd, out pid);
            return (int)pid;
        }

        private static List<Dictionary<string, object>> BuildToolSchemas()
        {
            List<Dictionary<string, object>> list = new List<Dictionary<string, object>>();

            list.Add(MakeTool("info",
                "Check Windows UI Automation status, binary path, OS version, elevation, cursor pipe, and local WinRT OCR language.",
                Props(Prop("prompt", "boolean", "Ignored on Windows (kept for cross-platform schema compatibility).")),
                new string[0]));

            list.Add(MakeTool("apps",
                "List running Windows GUI apps with pid, process name, window count, and foreground indicator. Never activates or raises anything.",
                new Dictionary<string, object>(),
                new string[0]));

            list.Add(MakeTool("windows",
                "List visible top-level windows of an app by pid sorted by HWND: index, title, size, position, wid (decimal & hex). Reading never raises or focuses them.",
                Props(Prop("pid", "number", "Process id from `apps`")),
                new string[] { "pid" }));

            list.Add(MakeTool("tree",
                "Compact text dump of an app window's UI Automation tree with @aN refs. Never raises or steals focus. Refs are consumed by `press`, `set`, `scroll`, `drag`, and `batch`.",
                Props(
                    Prop("pid", "number", "Process id from `apps`"),
                    PropWindow(),
                    Prop("limit", "number", "Max elements, default 300"),
                    Prop("depth", "number", "Max nesting depth, default 12"),
                    Prop("max_depth", "number", "Alias for depth (max nesting depth, default 12)"),
                    Prop("interactive_only", "boolean", "If true, outputs only interactive controls and their necessary ancestor hierarchy")),
                new string[] { "pid" }));

            list.Add(MakeTool("find",
                "Search a window's UIA subtree by Name, AutomationId, or ControlType role (e.g. Button, Edit, MenuItem). Returns visible exact matches first as @aN refs with coordinates.",
                Props(
                    Prop("pid", "number", "Process id from `apps`"),
                    PropWindow(),
                    Prop("query", "string", "Text to match against Name, AutomationId, or ControlType"),
                    Prop("role", "string", "Optional ControlType filter such as Button, Edit, MenuItem, CheckBox"),
                    Prop("limit", "number", "Max results to return, default 30"),
                    Prop("actionable", "boolean", "If true, filter to interactive or ValuePattern controls"),
                    Prop("reset_refs", "boolean", "If true (default), resets @aN registry before registering matches; set false to preserve prior refs")),
                new string[] { "pid" }));

            list.Add(MakeTool("batch",
                "Execute up to 50 sequential silent Windows macro actions in ONE MCP round-trip (`press`, `set`, `scroll`, `drag`, `menu`, `wait`, `wait_change`, `wait_text`, `if_found`, `find`, `find_and_press`, `find_and_set`, `ocr_find`, `assert`, `shot`, `key`, `hover`, `clipboard`, `observe`, `perceive`). Supports `$var` binding, conditional `if_found` branching (max depth 3), final dual-channel delta, and emergency-stop checks.",
                Props(
                    Prop("pid", "number", "Optional default process id inherited by steps that omit `pid`"),
                    PropWindow(),
                    PropSteps(),
                    Prop("stop_on_error", "boolean", "Abort remaining steps on first error (default true)"),
                    Prop("step_delay_ms", "number", "Delay between steps in ms (default 25, max 2000)"),
                    Prop("final_delta", "boolean", "Append compact dual-channel UI delta at the end of batch when target is known (default true)")),
                new string[] { "steps" }));

            list.Add(MakeTool("ocr_find",
                "Silently capture a window in RAM (zero temp PNG disk IO) and run local WinRT OCR bounding-box search (with whitespace/punctuation-tolerant matching), optionally resolving the matched center coordinate via UIA AutomationElement.FromPoint into an actionable @aN ref.",
                Props(
                    Prop("pid", "number", "Process id from `apps`"),
                    PropWindow(),
                    Prop("query", "string", "Case-insensitive text to locate (omit to list all OCR lines with screen coordinates)"),
                    Prop("match_index", "number", "0-based match index to select when multiple matches exist (default 0)"),
                    Prop("resolve_ax", "boolean", "If true (default), calls AutomationElement.FromPoint at match center to register an @aN ref"),
                    Prop("highlight", "boolean", "If true (default), emits a highlight event to quiet-cursor"),
                    Prop("limit", "number", "Max matches to return, default 15"),
                    Prop("fast", "boolean", "Use fast in-memory hot-frame + capped-resolution OCR (default true)")),
                new string[] { "pid" }));

            list.Add(MakeTool("press",
                "Silently invoke or click a control by @aN or @vN ref or background window coordinates `(pid, x, y)` without raising windows or moving the physical mouse. Supports optional `capture_id` freshness guard and `delta:true`.",
                Props(
                    Prop("ref", "string", "Ref such as a12/@a12 (from `tree`/`find`) or @v5 (from `perceive`), optional when `pid`, `x`, `y` are given"),
                    Prop("capture_id", "string", "Optional freshness capture_id from `observe`/`perceive`/`shot` to reject stale visual clicks"),
                    Prop("pid", "number", "Process id for direct coordinate click when omitting `ref`"),
                    PropWindow(),
                    Prop("x", "number", "Target X coordinate when omitting `ref` (window-local by default)"),
                    Prop("y", "number", "Target Y coordinate when omitting `ref` (window-local by default)"),
                    Prop("coord_space", "string", "window (default: offset from window top-left) | screen (physical screen coordinates)"),
                    Prop("action", "string", "Optional: AXPress/Invoke (default), click (force PostMessageW click at @ref center), Toggle, Select, Expand, Collapse"),
                    Prop("button", "string", "left (default) | right | middle"),
                    Prop("click_count", "number", "1 (default single click) | 2 (double-click) | 3 (triple-click)"),
                    Prop("fallback_click", "boolean", "Fallback to silent PostMessageW click when UIA pattern fails (default true)"),
                    Prop("expect", "string", "Optional case-insensitive substring expected in target element description; refuses action if mismatched"),
                    Prop("delta", "boolean", "Append compact dual-channel UI delta after click (default false)")),
                new string[0]));

            list.Add(MakeTool("set",
                "Write text directly into an element via ValuePattern or WM_SETTEXT without generating keyboard events or changing focus. Reads back and verifies the written value.",
                Props(
                    Prop("ref", "string", "Ref of a text field/control from `tree`, `find`, or `ocr_find`"),
                    Prop("text", "string", "Text to write (empty string clears it)"),
                    Prop("expect", "string", "Optional case-insensitive substring expected in target element description; refuses write if mismatched"),
                    Prop("delta", "boolean", "Append compact dual-channel UI delta after write (default false)")),
                new string[] { "ref", "text" }));

            list.Add(MakeTool("menu",
                "List or silently trigger MenuBar items of a window in the background without activating it. Pass `click_path` like 'File > Save' or '文件 > 保存' to invoke, or omit to list menu paths.",
                Props(
                    Prop("pid", "number", "Process id from `apps`"),
                    PropWindow(),
                    Prop("click_path", "string", "Optional '>' separated menu path to invoke, e.g. 'File > Save'")),
                new string[] { "pid" }));

            list.Add(MakeTool("scroll",
                "Silently scroll via UIA ScrollPattern (`mode:'uia'`, default), background `WM_MOUSEWHEEL`/`WM_MOUSEHWHEEL` (`mode:'wheel'`), or `VK_NEXT`/`VK_PRIOR`/`VK_HOME`/`VK_END` (`mode:'page_key'`). Supports `direction:'visible'` (`ScrollIntoView`) on `@ref`, or `(pid, window?, x?, y?, direction, amount?/pixels?, mode)` without needing a ref.",
                Props(
                    Prop("ref", "string", "Optional @aN ref (required for mode='uia' or direction='visible')"),
                    Prop("pid", "number", "Process id from `apps` (required when omitting `ref`)"),
                    PropWindow(),
                    Prop("mode", "string", "uia (default: ScrollPattern) | wheel (PostMessageW WM_MOUSEWHEEL/HWHEEL) | page_key (PostMessageW PageDown/PageUp/Home/End)"),
                    Prop("direction", "string", "down (default) | up | left | right | top | bottom | visible"),
                    Prop("axis", "string", "vertical (default) | horizontal"),
                    Prop("to", "number", "Target normalized scroll position 0.0..1.0 (for mode='uia')"),
                    Prop("amount", "number", "Wheel notches (default 3) or page_key repeat count (default 1)"),
                    Prop("pages", "number", "Alias for `amount` (cross-platform compatibility with quiet-mac)"),
                    Prop("pixels", "number", "Explicit wheel scroll delta magnitude (overrides `amount` in wheel mode)"),
                    Prop("x", "number", "Optional target X coordinate inside scrollable pane"),
                    Prop("y", "number", "Optional target Y coordinate inside scrollable pane"),
                    Prop("coord_space", "string", "window (default) | screen")),
                new string[0]));

            list.Add(MakeTool("drag",
                "Silently drag sliders (via RangeValuePattern when supported) or custom canvases via background PostMessageW (`WM_LBUTTONDOWN` -> interpolated `WM_MOUSEMOVE` -> `WM_LBUTTONUP`) without stealing focus or moving the physical cursor. Note: PostMessageW drag only works for canvases that do not depend on SetCapture or global cursor checks; for web pages use `quiet-browser`.",
                Props(
                    Prop("pid", "number", "Process id from `apps` (required when omitting `from_ref`)"),
                    PropWindow(),
                    Prop("from_ref", "string", "Optional start element @aN ref"),
                    Prop("to_ref", "string", "Optional end element @aN ref"),
                    Prop("dx", "number", "Optional horizontal drag delta in pixels from start point"),
                    Prop("dy", "number", "Optional vertical drag delta in pixels from start point"),
                    Prop("from_x", "number", "Start X coordinate (window-local by default)"),
                    Prop("from_y", "number", "Start Y coordinate (window-local by default)"),
                    Prop("to_x", "number", "End X coordinate (window-local by default)"),
                    Prop("to_y", "number", "End Y coordinate (window-local by default)"),
                    Prop("coord_space", "string", "window (default) | screen"),
                    Prop("button", "string", "left (default) | right"),
                    Prop("hold_ms", "number", "Pause after button down before moving in ms (default 40)"),
                    Prop("duration_ms", "number", "Total drag duration in ms (default 260, range 60-4000)"),
                    Prop("steps", "number", "Interpolation steps (default 12, range 2-60)")),
                new string[0]));

            list.Add(MakeTool("shot",
                "Silently capture a single background/sandbox window (`scope:'window'`, default, via PrintWindow) or the full primary desktop (`scope:'desktop'`). Registers a fresh `capture_id` and optionally runs local Windows WinRT OCR (`ocr:true` or `ocr_boxes:true`).",
                Props(
                    Prop("scope", "string", "window (default: single window by pid) | desktop (full primary display)"),
                    Prop("pid", "number", "Process id from `apps` (required when scope='window')"),
                    PropWindow(),
                    Prop("path", "string", "Optional PNG output path, default %TEMP%\\quiet-win-<pid>-<wid>.png"),
                    Prop("ocr", "boolean", "If true, runs local Windows WinRT OCR on the captured window and returns extracted text."),
                    Prop("ocr_boxes", "boolean", "If true, enables OCR and outputs each line with physical screen bounding box [screenX,screenY,w,h]."),
                    Prop("fast_ocr", "boolean", "Use fast resolution-capped WinRT OCR when ocr/ocr_boxes is enabled (default true).")),
                new string[0]));

            list.Add(MakeTool("cursor",
                "Control the zero-intrusion dedicated AI visual cursor & status capsule overlay (`quiet-cursor`): check status, turn on/off, hide, configure appearance/layers, or quit the daemon.",
                Props(
                    Prop("action", "string", "status (default) | on | off | hide | config | quit"),
                    Prop("color", "string", "Hex accent color such as #339CFF, #22C55E, #A855F7"),
                    Prop("show_label", "boolean", "Show short floating action badge beside the AI cursor"),
                    Prop("show_trail", "boolean", "Show fading trajectory ribbon behind AI cursor motion"),
                    Prop("show_box", "boolean", "Show target element highlight box"),
                    Prop("show_status", "boolean", "Show compact floating status capsule with locate, PiP, emergency-stop, and hide buttons (freely draggable, one-click/right-click hide, auto-hides when idle)"),
                    Prop("reset_status_position", "boolean", "Reset the floating status capsule back to its default top-center position"),
                    Prop("esc_abort", "boolean", "Enable passive double-ESC emergency stop while AI is active"),
                    Prop("layer_mode", "string", "window (default: above target window, auto-hidden when occluded or off-screen) | always_top"),
                    Prop("idle_timeout", "number", "Seconds before idle cursor auto-fades out (0.3-30.0)")),
                new string[0]));

            list.Add(MakeTool("control",
                "Manage safety controls: check status, trigger/clear cross-process emergency stop (`abort` / `resume`), manage sensitive-app guard (`allow_app` / `block_app` / `guard_on` / `guard_off`), or manage the high-risk VM/Sandbox isolation gate (`risk_status` / `confirm_risk` / `clear_risk_grants` / `risk_guard_on` / `risk_guard_off`).",
                Props(
                    Prop("action", "string", "status (default) | abort | resume | allow_app | block_app | guard_on | guard_off | risk_status | confirm_risk | clear_risk_grants | risk_guard_on | risk_guard_off"),
                    Prop("reason", "string", "Optional reason when action=abort or confirm_risk"),
                    Prop("target", "string", "Process name or title keyword when action=allow_app or block_app"),
                    Prop("decision", "string", "User decision when action=confirm_risk: host | vm"),
                    Prop("scope", "string", "Risk scope when action=confirm_risk: installer | system_settings | terminal_exec | all"),
                    Prop("ttl_minutes", "number", "Grant validity in minutes for action=confirm_risk (default 60)")),
                new string[0]));

            list.Add(MakeTool("pip",
                "Control the zero-intrusion Picture-in-Picture (PiP) live preview (`quiet-cursor`) for watched windows (including occluded and off-screen sandbox windows).",
                Props(
                    Prop("action", "string", "status (default) | show | hide | toggle | grid | focus | pin | unpin | select | remove | clear | bring_to_main | send_to_virtual | config"),
                    Prop("mode", "string", "auto (default: show on activity unless user dismissed) | always | manual | off"),
                    Prop("layout", "string", "auto (default) | focus | grid"),
                    Prop("size", "string", "compact | medium (default) | large"),
                    Prop("corner", "string", "bottom_right (default) | bottom_left | top_right | top_left"),
                    Prop("wid", "number", "Window HWND integer for action=select or action=remove"),
                    Prop("fps", "number", "Live capture refresh rate when active (0.5-4.0, default 2.0)"),
                    Prop("idle_timeout", "number", "Seconds of inactivity before auto-hiding in mode=auto (default 35)"),
                    Prop("pinned", "boolean", "Keep PiP open without idle auto-hide"),
                    Prop("auto_follow", "boolean", "Automatically switch Focus preview to the most recently operated window")),
                new string[0]));

            // 7 Cua-parity tools matching quiet-mac 23-tool schema
            list.Add(MakeTool("key",
                "Silently send a key press, modifier hotkey chord (e.g. `ctrl+s`, `ctrl+shift+p`), or background Unicode text directly to a target window via PostMessageW (0 focus stolen, 0 physical keyboard hijack). Strictly never raises or activates windows.",
                Props(
                    Prop("pid", "number", "Process id from `apps` (optional if `ref` is provided)"),
                    Prop("ref", "string", "Optional @aN or @vN ref to infer target pid/window"),
                    PropWindow(),
                    Prop("key", "string", "Single key name (enter/return, escape, tab, space, backspace/delete, up/down/left/right, pageup/pagedown, home, end, f1..f12, a..z, 0..9, or hex 0x..)"),
                    Prop("hotkey", "string", "Shorthand chord string such as 'ctrl+s' or 'ctrl+shift+p' (cmd automatically maps to ctrl on Windows)"),
                    Prop("modifiers", "array", "Optional modifier list: ctrl, shift, alt, win"),
                    Prop("text", "string", "Optional background Unicode text to type silently via chunked WM_CHAR"),
                    Prop("count", "number", "Repeat count (1-20, default 1)"),
                    Prop("hold_ms", "number", "Key hold duration in ms (default 20)"),
                    Prop("delta", "boolean", "Append compact dual-channel UI delta after key press (default false)")),
                new string[0]));

            list.Add(MakeTool("clipboard",
                "Read, write, inspect, or atomically snapshot/restore the Windows system clipboard (text, image files, and file drop lists) without disturbing active windows.",
                Props(
                    Prop("action", "string", "read (default) | write | types | snapshot | restore | clear"),
                    Prop("text", "string", "Plain text to write when action=write"),
                    Prop("image_path", "string", "Absolute local image path to write when action=write"),
                    Prop("file_path", "string", "Absolute local file path to write as file drop when action=write"),
                    Prop("auto_snapshot", "boolean", "If true on action=write, automatically captures previous clipboard snapshot so action=restore recovers it"),
                    Prop("max_chars", "number", "Maximum text chars to return on action=read (default 16000)")),
                new string[0]));

            list.Add(MakeTool("hover",
                "Silently hover over an `@aN`/`@vN` element or window coordinates without moving the physical mouse cursor or raising the window via PostMessageW WM_MOUSEMOVE + WM_MOUSEHOVER.",
                Props(
                    Prop("ref", "string", "Element ref from `tree`/`find`/`observe`/`perceive`"),
                    Prop("pid", "number", "Target process id when hovering by coordinates"),
                    PropWindow(),
                    Prop("x", "number", "Hover X coordinate (window-local by default, or screen when coord_space='screen')"),
                    Prop("y", "number", "Hover Y coordinate"),
                    Prop("coord_space", "string", "window (default) | screen"),
                    Prop("dwell_ms", "number", "Hover dwell duration in ms (default 120)"),
                    Prop("reveal_alternate_ui", "boolean", "Keep parity with quiet-mac hover contract (default true)")),
                new string[0]));

            list.Add(MakeTool("observe",
                "Dual-channel high-speed window observation: probes the compact UI Automation tree first (~15ms) and automatically routes between `semantic_uia` (rich UIA controls) and `visual_stream` (in-memory hot frame + 32x18 pixel diff + fast WinRT OCR for sparse-UIA / canvas / Electron / WPS windows).",
                Props(
                    Prop("pid", "number", "Process id from `apps`"),
                    PropWindow(),
                    Prop("mode", "string", "auto (default: auto-route semantic_uia vs visual_stream) | semantic (UIA-only ultra-fast, no screenshot) | visual (force hot frame + pixel diff + fast OCR) | full (always screenshot + UIA)"),
                    Prop("limit", "number", "Max UIA nodes (default 160)"),
                    Prop("depth", "number", "Max UIA tree depth (default 10)"),
                    Prop("bounds", "boolean", "Include element bounding boxes (default true)"),
                    Prop("include_screenshot", "boolean", "Capture silent window PNG and mint capture_id (default true; ignored when mode='semantic')"),
                    Prop("include_ocr", "boolean", "Also run offline WinRT OCR on the captured window (default false; auto-enabled when UIA is sparse)"),
                    Prop("path", "string", "Optional PNG path for the captured screenshot")),
                new string[] { "pid" }));

            list.Add(MakeTool("perceive",
                "Zero-dependency native visual & icon region detector for Windows. Fuses WinRT OCR, native luminance-gradient icon/button clusters, and actionable UIA controls into numbered `@v1..@vN` regions, mints a fresh `capture_id`, and optionally saves a Set-of-Mark (SoM) annotated PNG. Pass `fast:true` for sub-150ms RAM-only perception.",
                Props(
                    Prop("scope", "string", "window (default) | desktop"),
                    Prop("pid", "number", "Process id from `apps` (required when scope='window')"),
                    PropWindow(),
                    Prop("path", "string", "Optional output PNG path"),
                    Prop("fast", "boolean", "Fast in-memory mode: skips icon flood-fill & SoM PNG rendering unless explicitly enabled (default false)"),
                    Prop("include_icons", "boolean", "Detect icon/button visual regions via native luminance gradient clusters (default true; false when fast=true)"),
                    Prop("include_ax", "boolean", "Fuse actionable UIA control bounds with visual detections (default true)"),
                    Prop("annotate", "boolean", "Draw high-contrast Set-of-Mark numbered boxes onto output PNG (default true; false when fast=true)"),
                    Prop("max_regions", "number", "Max fused regions to return (10-150, default 60)"),
                    Prop("backend", "string", "native (default) | hybrid | external (uses QUIET_PERCEPTION_ENDPOINT)"),
                    Prop("endpoint", "string", "Optional external detector HTTP endpoint override")),
                new string[0]));

            list.Add(MakeTool("record",
                "Opt-in trajectory recorder with automatic privacy redaction and automatic periodic retention cleanup (TTL expiration + disk/session-count budget pruning). Default OFF (zero runtime overhead).",
                Props(
                    Prop("action", "string", "status (default) | start | stop | list | inspect | export | config | prune | delete"),
                    Prop("name", "string", "Optional human-readable recording name for action=start"),
                    Prop("session_id", "string", "Target recording session id (or 'all' for action=delete)"),
                    Prop("capture_screenshots", "boolean", "Save silent window PNG after each mutating action (default false)"),
                    Prop("ttl_days", "number", "Auto-expiration TTL in days (default 7)"),
                    Prop("ttl_hours", "number", "Optional fine-grained auto-expiration TTL in hours"),
                    Prop("max_sessions", "number", "Max stored sessions for action=config (default 100)"),
                    Prop("max_total_mb", "number", "Disk budget cap in MB for action=config (default 500)"),
                    Prop("limit", "number", "Max steps shown for action=inspect (default 40)")),
                new string[0]));

            list.Add(MakeTool("replay",
                "Replay a recorded trajectory session step-by-step with configurable speed, emergency-stop checking, redacted-secret skipping, and optional PID remapping (`target_pid`).",
                Props(
                    Prop("session_id", "string", "Session id from `record(action:'list')`"),
                    Prop("dry_run", "boolean", "If true, preview recorded steps without executing them"),
                    Prop("speed", "number", "Playback speed multiplier (0.25-20.0, default 2.0)"),
                    Prop("stop_on_error", "boolean", "Stop replay on first failed step (default true)"),
                    Prop("target_pid", "number", "Optional new PID to remap recorded actions onto a restarted app instance")),
                new string[] { "session_id" }));

            return list;
        }

        private static KeyValuePair<string, object> PropSteps()
        {
            Dictionary<string, object> itemSchema = new Dictionary<string, object>();
            itemSchema["type"] = "object";

            Dictionary<string, object> body = new Dictionary<string, object>();
            body["type"] = "array";
            body["description"] = "Ordered array of step objects (max 50), each with `op` (`press`|`set`|`scroll`|`drag`|`menu`|`wait`|`wait_change`|`wait_text`|`if_found`|`find`|`find_and_press`|`find_and_set`|`ocr_find`|`assert`|`shot`|`key`|`hover`|`clipboard`|`observe`|`perceive`).";
            body["items"] = itemSchema;
            return new KeyValuePair<string, object>("steps", body);
        }

        private static Dictionary<string, object> MakeTool(
            string name,
            string description,
            Dictionary<string, object> properties,
            string[] required)
        {
            Dictionary<string, object> schema = new Dictionary<string, object>();
            schema["type"] = "object";
            schema["properties"] = properties;
            if (required != null && required.Length > 0)
            {
                schema["required"] = required;
            }

            Dictionary<string, object> tool = new Dictionary<string, object>();
            tool["name"] = name;
            tool["description"] = description;
            tool["inputSchema"] = schema;
            return tool;
        }

        private static Dictionary<string, object> Props(params KeyValuePair<string, object>[] items)
        {
            Dictionary<string, object> dict = new Dictionary<string, object>();
            for (int i = 0; i < items.Length; i++)
            {
                dict[items[i].Key] = items[i].Value;
            }
            return dict;
        }

        private static KeyValuePair<string, object> Prop(string name, object typeObj, string desc)
        {
            Dictionary<string, object> body = new Dictionary<string, object>();
            body["type"] = typeObj;
            body["description"] = desc;
            return new KeyValuePair<string, object>(name, body);
        }

        private static KeyValuePair<string, object> PropWindow()
        {
            return Prop(
                "window",
                new string[] { "number", "string" },
                "Window index from `windows` (default 0) or `wid` HWND (integer >= 65536 or hex string like '0x1A2B3C')");
        }
    }
}
