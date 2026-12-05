using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Principal;
using System.Text;
using System.Windows.Automation;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    internal static class QuietWinMcpMain
    {
        private static readonly ElementRegistry Registry = new ElementRegistry();
        private static readonly UiaTreeBuilder TreeBuilder = new UiaTreeBuilder(Registry);
        private static readonly UiaActionExecutor ActionExecutor = new UiaActionExecutor(Registry);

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
                "2.1.0",
                "Zero-intrusion Windows UI Automation MCP. Loop: apps -> windows -> tree/find -> press/set/menu/scroll/shot. Never raises windows, steals focus, or touches physical mouse/keyboard.",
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
                case "press":
                    return HandlePress(args);
                case "set":
                    return HandleSet(args);
                case "menu":
                    return HandleMenu(args);
                case "scroll":
                    return HandleScroll(args);
                case "shot":
                    return HandleShot(args);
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
            int depth = McpStdioServer.GetInt(args, "depth", 12);
            string res = TreeBuilder.BuildTree(pid, windowArg, limit, depth);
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
            string res = TreeBuilder.FindElements(pid, windowArg, new FindElementsQuery(query, role, limit));
            return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
        }

        private static Dictionary<string, object> HandlePress(Dictionary<string, object> args)
        {
            string refId = McpStdioServer.GetString(args, "ref", string.Empty);
            string action = McpStdioServer.GetString(args, "action", string.Empty);
            string res = ActionExecutor.Press(refId, action);
            return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
        }

        private static Dictionary<string, object> HandleSet(Dictionary<string, object> args)
        {
            string refId = McpStdioServer.GetString(args, "ref", string.Empty);
            string text = McpStdioServer.GetString(args, "text", string.Empty);
            string res = ActionExecutor.SetValue(refId, text);
            return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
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
            string refId = McpStdioServer.GetString(args, "ref", string.Empty);
            double? toVal = McpStdioServer.GetNullableDouble(args, "to");
            string direction = McpStdioServer.GetString(args, "direction", string.Empty);
            string res = ActionExecutor.Scroll(refId, toVal, direction);
            return McpStdioServer.TextResult(res, res.StartsWith("ERROR:", StringComparison.Ordinal));
        }

        private static Dictionary<string, object> HandleShot(Dictionary<string, object> args)
        {
            int pid = McpStdioServer.GetInt(args, "pid", 0);
            long windowArg = McpStdioServer.GetLong(args, "window", 0);
            if (pid <= 0 && windowArg < 65536L)
            {
                return McpStdioServer.TextResult("ERROR: pid is required", true);
            }

            int resolvedIdx;
            string error;
            IntPtr hWnd = UiaTreeBuilder.ResolveWindowHandle(pid, windowArg, out resolvedIdx, out error);
            if (hWnd == IntPtr.Zero)
            {
                return McpStdioServer.TextResult(error, true);
            }

            string customPath = McpStdioServer.GetString(args, "path", string.Empty);
            bool runOcr = McpStdioServer.GetBool(args, "ocr", false);

            CaptureResult capture = WindowCapturer.CaptureWindow(hWnd, pid, customPath);
            if (!capture.Ok)
            {
                return McpStdioServer.TextResult(capture.Error, true);
            }

            string summary = string.Format(
                "saved: {0} (wid={1} 0x{2:X}, {3}x{4}, silent, not raised)",
                capture.SavedPath,
                hWnd.ToInt64(),
                hWnd.ToInt64(),
                capture.Width,
                capture.Height);

            if (runOcr)
            {
                string extracted = LocalOcrRecognizer.RecognizeBgra(capture.BgraPixels, capture.Width, capture.Height);
                return McpStdioServer.TextResult(summary + "\n--- OCR ---\n" + extracted, false);
            }
            return McpStdioServer.TextResult(summary, false);
        }

        private static string ToolInfo()
        {
            Process current = Process.GetCurrentProcess();
            string binPath = string.Empty;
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

        private static List<Dictionary<string, object>> BuildToolSchemas()
        {
            List<Dictionary<string, object>> list = new List<Dictionary<string, object>>();

            list.Add(MakeTool("info",
                "Check Windows UI Automation status, binary path, OS version, elevation, and local WinRT OCR language.",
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
                "Compact text dump of an app window's UI Automation tree with @aN refs. Never raises or steals focus. Refs are consumed by `press`, `set`, and `scroll`.",
                Props(
                    Prop("pid", "number", "Process id from `apps`"),
                    PropWindow(),
                    Prop("limit", "number", "Max elements, default 300"),
                    Prop("depth", "number", "Max nesting depth, default 12")),
                new string[] { "pid" }));

            list.Add(MakeTool("find",
                "Search a window's UIA subtree by Name, AutomationId, or ControlType role (e.g. Button, Edit, MenuItem). Returns visible exact matches first as @aN refs with coordinates.",
                Props(
                    Prop("pid", "number", "Process id from `apps`"),
                    PropWindow(),
                    Prop("query", "string", "Text to match against Name, AutomationId, or ControlType"),
                    Prop("role", "string", "Optional ControlType filter such as Button, Edit, MenuItem, CheckBox"),
                    Prop("limit", "number", "Max results to return, default 30")),
                new string[] { "pid" }));

            list.Add(MakeTool("press",
                "Invoke a UIA pattern action on an @aN ref (Invoke/Toggle/Select/ExpandCollapse) in-place on background windows without raising or focusing them.",
                Props(
                    Prop("ref", "string", "Ref such as a12 or @a12"),
                    Prop("action", "string", "Optional: AXPress/Invoke (default), Toggle, Select, Expand, Collapse")),
                new string[] { "ref" }));

            list.Add(MakeTool("set",
                "Write text directly into an element via ValuePattern or WM_SETTEXT without generating keyboard events or changing focus. Reads back and verifies the written value.",
                Props(
                    Prop("ref", "string", "Ref of a text field/control from `tree` or `find`"),
                    Prop("text", "string", "Text to write (empty string clears it)")),
                new string[] { "ref", "text" }));

            list.Add(MakeTool("menu",
                "List or silently trigger MenuBar items of a window in the background without activating it. Pass `click_path` like 'File > Save' or '文件 > 保存' to invoke, or omit to list menu paths.",
                Props(
                    Prop("pid", "number", "Process id from `apps`"),
                    PropWindow(),
                    Prop("click_path", "string", "Optional '>' separated menu path to invoke, e.g. 'File > Save'")),
                new string[] { "pid" }));

            list.Add(MakeTool("scroll",
                "Silently scroll a container (@aN ref from `tree` or `find`) via ScrollPattern (0.0 top to 1.0 bottom, or direction) or ScrollItemPattern (direction='visible') without sending mouse wheel events.",
                Props(
                    Prop("ref", "string", "Ref of scrollable element or item from `tree` or `find`"),
                    Prop("to", "number", "Target normalized vertical scroll position between 0.0 and 1.0"),
                    Prop("direction", "string", "down | up | top | bottom | visible (used if `to` is omitted)")),
                new string[] { "ref" }));

            list.Add(MakeTool("shot",
                "Silently capture a single background or virtual-desktop window by index or `wid` HWND via PrintWindow without raising it. Optionally runs local WinRT OCR on the captured pixels.",
                Props(
                    Prop("pid", "number", "Process id from `apps`"),
                    PropWindow(),
                    Prop("path", "string", "Optional PNG output path, default %TEMP%\\quiet-win-<pid>-<wid>.png"),
                    Prop("ocr", "boolean", "If true, runs local Windows WinRT OCR on the captured window and returns extracted text.")),
                new string[] { "pid" }));

            return list;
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
