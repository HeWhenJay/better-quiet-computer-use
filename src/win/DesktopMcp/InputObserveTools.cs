using System;
using System.Collections;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Forms;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    internal sealed class RegisteredCapture
    {
        public string CaptureId;
        public string Scope; // "window" | "desktop"
        public int Pid;
        public IntPtr Hwnd;
        public Rectangle ScreenBounds;
        public string Path;
        public DateTime CreatedUtc;
    }

    /// <summary>
    /// Tracks recent window/desktop captures under Cua-style `capture_id` tokens for freshness checks.
    /// </summary>
    internal static class CaptureRegistry
    {
        private static readonly object SyncRoot = new object();
        private static readonly Dictionary<string, RegisteredCapture> Entries =
            new Dictionary<string, RegisteredCapture>(StringComparer.OrdinalIgnoreCase);
        private static readonly List<string> Order = new List<string>();
        private static int _seq;
        private const int MaxEntries = 32;

        public static RegisteredCapture Register(string scope, int pid, IntPtr hWnd, Rectangle bounds, string path)
        {
            lock (SyncRoot)
            {
                _seq++;
                long epoch = (long)(DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalSeconds;
                string cid = string.Format("cap_{0}_{1}", epoch, _seq);
                RegisteredCapture item = new RegisteredCapture();
                item.CaptureId = cid;
                item.Scope = scope;
                item.Pid = pid;
                item.Hwnd = hWnd;
                item.ScreenBounds = bounds;
                item.Path = path;
                item.CreatedUtc = DateTime.UtcNow;

                Entries[cid] = item;
                Order.Add(cid);
                while (Order.Count > MaxEntries)
                {
                    string oldest = Order[0];
                    Order.RemoveAt(0);
                    Entries.Remove(oldest);
                }
                return item;
            }
        }

        public static RegisteredCapture ValidateFresh(string captureId, double maxAgeSeconds, out string error)
        {
            error = null;
            if (string.IsNullOrWhiteSpace(captureId))
            {
                return null;
            }
            lock (SyncRoot)
            {
                RegisteredCapture item;
                if (!Entries.TryGetValue(captureId.Trim(), out item))
                {
                    error = "ERROR: unknown or expired capture_id '" + captureId + "'. Re-run `observe`, `perceive`, or `shot` first.";
                    return null;
                }
                double age = (DateTime.UtcNow - item.CreatedUtc).TotalSeconds;
                if (age > maxAgeSeconds)
                {
                    error = string.Format(
                        CultureInfo.InvariantCulture,
                        "ERROR: stale capture_id '{0}' (age {1:F1}s > {2:F0}s). Re-capture before clicking.",
                        captureId,
                        age,
                        maxAgeSeconds);
                    return null;
                }
                return item;
            }
        }
    }

    /// <summary>
    /// Zero-intrusion Windows implementations of macOS Cua-parity tools:
    /// `key` (silent PostMessageW key/hotkey/text), `clipboard` (atomic STA snapshot/restore),
    /// `hover` (silent WM_MOUSEMOVE + WM_MOUSEHOVER), `observe` (tree + screenshot + OCR),
    /// and desktop-scope `shot`.
    /// </summary>
    internal static class InputObserveTools
    {
        private sealed class ClipboardSnapshot
        {
            public string Text;
            public bool HasText;
            public string[] FileDrops;
            public byte[] PngImageBytes;
            public List<string> Formats = new List<string>();
            public DateTime CapturedUtc;
        }

        private static ClipboardSnapshot _savedClipboard;

        private static readonly Dictionary<string, int> KeyMap =
            new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase)
            {
                { "return", 0x0D }, { "enter", 0x0D },
                { "tab", 0x09 },
                { "space", 0x20 }, { "spacebar", 0x20 },
                { "delete", 0x08 }, { "backspace", 0x08 },
                { "forwarddelete", 0x2E }, { "del", 0x2E },
                { "escape", 0x1B }, { "esc", 0x1B },
                { "left", 0x25 }, { "arrowleft", 0x25 },
                { "up", 0x26 }, { "arrowup", 0x26 },
                { "right", 0x27 }, { "arrowright", 0x27 },
                { "down", 0x28 }, { "arrowdown", 0x28 },
                { "pageup", 0x21 }, { "pgup", 0x21 }, { "prior", 0x21 },
                { "pagedown", 0x22 }, { "pgdn", 0x22 }, { "next", 0x22 },
                { "end", 0x23 },
                { "home", 0x24 },
                { "insert", 0x2D }, { "ins", 0x2D },
                { "f1", 0x70 }, { "f2", 0x71 }, { "f3", 0x72 }, { "f4", 0x73 },
                { "f5", 0x74 }, { "f6", 0x75 }, { "f7", 0x76 }, { "f8", 0x77 },
                { "f9", 0x78 }, { "f10", 0x79 }, { "f11", 0x7A }, { "f12", 0x7B },
                { "minus", 0xBD }, { "-", 0xBD },
                { "equal", 0xBB }, { "=", 0xBB },
                { "lbracket", 0xDB }, { "[", 0xDB },
                { "rbracket", 0xDD }, { "]", 0xDD },
                { "backslash", 0xDC }, { "\\", 0xDC },
                { "semicolon", 0xBA }, { ";", 0xBA },
                { "quote", 0xDE }, { "'", 0xDE },
                { "comma", 0xBC }, { ",", 0xBC },
                { "period", 0xBE }, { ".", 0xBE },
                { "slash", 0xBF }, { "/", 0xBF },
                { "grave", 0xC0 }, { "`", 0xC0 }
            };

        private static bool TryResolveVirtualKey(string name, out int vk)
        {
            vk = 0;
            if (string.IsNullOrWhiteSpace(name)) return false;
            string s = name.Trim().ToLowerInvariant();
            if (KeyMap.TryGetValue(s, out vk)) return true;
            if (s.Length == 1)
            {
                char ch = s[0];
                if (ch >= 'a' && ch <= 'z')
                {
                    vk = (int)char.ToUpperInvariant(ch);
                    return true;
                }
                if (ch >= '0' && ch <= '9')
                {
                    vk = (int)ch;
                    return true;
                }
                short scanned = Win32Native.VkKeyScanW(ch);
                if (scanned != -1)
                {
                    vk = scanned & 0xFF;
                    return true;
                }
            }
            if (s.StartsWith("0x", StringComparison.Ordinal))
            {
                return int.TryParse(s.Substring(2), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out vk);
            }
            return false;
        }

        private static int ResolveModifierVk(string mod)
        {
            string m = (mod ?? string.Empty).Trim().ToLowerInvariant();
            if (m == "ctrl" || m == "control" || m == "cmd" || m == "command" || m == "meta")
            {
                return Win32Native.VK_CONTROL;
            }
            if (m == "shift") return Win32Native.VK_SHIFT;
            if (m == "alt" || m == "opt" || m == "option") return Win32Native.VK_MENU;
            if (m == "win" || m == "super") return Win32Native.VK_LWIN;
            return 0;
        }

        private static IntPtr MakeKeyLParam(int vk, bool isKeyUp, bool isAlt)
        {
            uint scan = Win32Native.MapVirtualKeyW((uint)vk, 0) & 0xFF;
            uint lParam = 1u | (scan << 16);
            if (isAlt) lParam |= (1u << 29);
            if (isKeyUp) lParam |= (1u << 30) | (1u << 31);
            return new IntPtr(unchecked((int)lParam));
        }

        public static string ExecuteKey(ElementRegistry registry, Dictionary<string, object> args)
        {
            string abortErr;
            if (!SafetyGuard.CheckAbortOrError("key", out abortErr)) return abortErr;

            string refId = McpStdioServer.GetString(args, "ref", string.Empty).Trim();
            int pid = McpStdioServer.GetInt(args, "pid", 0);
            long windowArg = McpStdioServer.GetLong(args, "window", 0);
            IntPtr targetHwnd = IntPtr.Zero;
            IntPtr rootHwnd = IntPtr.Zero;

            if (!string.IsNullOrEmpty(refId))
            {
                VisualRegionEntry vEntry = VisualPerception.ResolveVisualRef(refId);
                if (vEntry != null)
                {
                    if (pid <= 0) pid = vEntry.Pid;
                    rootHwnd = vEntry.Hwnd;
                    if (rootHwnd != IntPtr.Zero)
                    {
                        Win32Native.POINT cpt;
                        targetHwnd = Win32Native.ResolveDeepChildFromScreenPoint(
                            rootHwnd,
                            vEntry.ScreenBounds.Left + (vEntry.ScreenBounds.Width / 2),
                            vEntry.ScreenBounds.Top + (vEntry.ScreenBounds.Height / 2),
                            out cpt);
                    }
                }
                else
                {
                    ElementEntry entry = registry.Resolve(refId);
                    if (entry == null)
                    {
                        return "ERROR: unknown ref " + refId + " (call `tree`, `find`, or `perceive` first)";
                    }
                    if (pid <= 0) pid = entry.Pid;
                    rootHwnd = entry.WindowHwnd;
                    try
                    {
                        int nativeH = entry.Element.Current.NativeWindowHandle;
                        if (nativeH != 0) targetHwnd = new IntPtr(nativeH);
                    }
                    catch { }
                    if (targetHwnd == IntPtr.Zero && rootHwnd != IntPtr.Zero)
                    {
                        Rect b = BackgroundInputDispatcher.ReadElementBoundsSafe(entry.Element);
                        if (!BackgroundInputDispatcher.IsEmptyOrInvalid(b))
                        {
                            Win32Native.POINT cpt;
                            targetHwnd = Win32Native.ResolveDeepChildFromScreenPoint(
                                rootHwnd,
                                (int)Math.Round(b.X + (b.Width / 2.0)),
                                (int)Math.Round(b.Y + (b.Height / 2.0)),
                                out cpt);
                        }
                    }
                }
            }

            if (rootHwnd == IntPtr.Zero)
            {
                if (pid <= 0 && windowArg < 65536L)
                {
                    return "ERROR: pid (or valid ref) is required for `key`";
                }
                int idx;
                string resolveErr;
                rootHwnd = UiaTreeBuilder.ResolveWindowHandle(pid, windowArg, out idx, out resolveErr);
                if (rootHwnd == IntPtr.Zero) return resolveErr;
            }
            if (pid <= 0)
            {
                uint p;
                Win32Native.GetWindowThreadProcessId(rootHwnd, out p);
                pid = (int)p;
            }

            string guardErr;
            if (!SafetyGuard.CheckAllowedOrError(pid, rootHwnd, "key", out guardErr)) return guardErr;

            string textPayload = McpStdioServer.GetString(args, "text", string.Empty);
            string keyName = McpStdioServer.GetString(args, "key", string.Empty).Trim();
            string hotkey = McpStdioServer.GetString(args, "hotkey", string.Empty).Trim();

            string riskErr = RiskIsolationGuard.CheckMutatingAction(
                pid, rootHwnd, "key",
                !string.IsNullOrEmpty(textPayload) ? textPayload : (!string.IsNullOrEmpty(hotkey) ? hotkey : keyName));
            if (riskErr != null) return riskErr;

            if (targetHwnd == IntPtr.Zero)
            {
                // Resolve inner client area center child (e.g., EDIT / RichEditD2DPT / Scintilla)
                Win32Native.RECT wr;
                if (Win32Native.GetWindowRect(rootHwnd, out wr) && wr.Width > 0 && wr.Height > 0)
                {
                    Win32Native.POINT cpt;
                    targetHwnd = Win32Native.ResolveDeepChildFromScreenPoint(
                        rootHwnd,
                        wr.Left + (wr.Width / 2),
                        wr.Top + (wr.Height / 2),
                        out cpt);
                }
                else
                {
                    targetHwnd = rootHwnd;
                }
            }

            int count = Math.Max(1, Math.Min(20, McpStdioServer.GetInt(args, "count", 1)));
            int holdMs = Math.Max(5, Math.Min(500, McpStdioServer.GetInt(args, "hold_ms", 20)));

            // 1. Unicode text mode via silent WM_CHAR (chunked, abort-checked, zero focus theft)
            if (!string.IsNullOrEmpty(textPayload))
            {
                CursorReporter.ReportWindowAction("key", pid, rootHwnd, "静默输入 · " + textPayload.Length + "字");
                using (ForegroundFocusGuard textGuard = ForegroundFocusGuard.Acquire(pid, rootHwnd, "quiet_win_text", 120))
                {
                    for (int i = 0; i < textPayload.Length; i++)
                    {
                        if ((i % 20) == 0 && !SafetyGuard.CheckAbortOrError("key", out abortErr))
                        {
                            return abortErr;
                        }
                        char ch = textPayload[i];
                        if (ch == '\r') continue;
                        if (ch == '\n')
                        {
                            Win32Native.PostMessageW(targetHwnd, Win32Native.WM_KEYDOWN, new IntPtr(Win32Native.VK_RETURN), MakeKeyLParam(Win32Native.VK_RETURN, false, false));
                            Win32Native.PostMessageW(targetHwnd, Win32Native.WM_CHAR, new IntPtr('\r'), MakeKeyLParam(Win32Native.VK_RETURN, false, false));
                            Win32Native.PostMessageW(targetHwnd, Win32Native.WM_KEYUP, new IntPtr(Win32Native.VK_RETURN), MakeKeyLParam(Win32Native.VK_RETURN, true, false));
                        }
                        else
                        {
                            if (!Win32Native.PostMessageW(targetHwnd, Win32Native.WM_CHAR, new IntPtr((int)ch), new IntPtr(1)))
                            {
                                return "ERROR: PostMessageW WM_CHAR failed (win32=" + Marshal.GetLastWin32Error() + ")";
                            }
                        }
                        if ((i % 20) == 19) Thread.Sleep(12);
                    }
                }
                return string.Format("ok: silently typed {0} chars to pid={1} child=0x{2:X} (0 focus stolen)", textPayload.Length, pid, targetHwnd.ToInt64());
            }

            // 2. Parse modifiers & main key from `hotkey` or (`key` + `modifiers`)
            List<int> modVks = new List<int>();
            List<string> modNames = new List<string>();
            bool hasAlt = false;

            if (!string.IsNullOrEmpty(hotkey))
            {
                string[] parts = hotkey.Split(new char[] { '+' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = 0; i < parts.Length; i++)
                {
                    string tok = parts[i].Trim();
                    if (i + 1 < parts.Length)
                    {
                        int mvk = ResolveModifierVk(tok);
                        if (mvk != 0)
                        {
                            modVks.Add(mvk);
                            modNames.Add(tok.ToLowerInvariant());
                            if (mvk == Win32Native.VK_MENU) hasAlt = true;
                            continue;
                        }
                    }
                    keyName = tok;
                }
            }

            object rawMods;
            if (args != null && args.TryGetValue("modifiers", out rawMods) && rawMods is IEnumerable && !(rawMods is string))
            {
                foreach (object m in (IEnumerable)rawMods)
                {
                    string ms = Convert.ToString(m);
                    int mvk = ResolveModifierVk(ms);
                    if (mvk != 0 && !modVks.Contains(mvk))
                    {
                        modVks.Add(mvk);
                        modNames.Add(ms.ToLowerInvariant());
                        if (mvk == Win32Native.VK_MENU) hasAlt = true;
                    }
                }
            }

            int mainVk;
            if (!TryResolveVirtualKey(keyName, out mainVk))
            {
                return "ERROR: unknown or missing key '" + keyName + "' (provide `key`, `hotkey`, or `text`)";
            }

            string label = modNames.Count > 0
                ? string.Join("+", modNames.ToArray()) + "+" + keyName
                : keyName;
            CursorReporter.ReportWindowAction("key", pid, rootHwnd, "静默按键 · " + label);

            uint downMsg = hasAlt ? Win32Native.WM_SYSKEYDOWN : Win32Native.WM_KEYDOWN;
            uint upMsg = hasAlt ? Win32Native.WM_SYSKEYUP : Win32Native.WM_KEYUP;

            using (ForegroundFocusGuard keyGuard = ForegroundFocusGuard.Acquire(pid, rootHwnd, "quiet_win_key", 160))
            {
                for (int c = 0; c < count; c++)
                {
                    if (!SafetyGuard.CheckAbortOrError("key", out abortErr)) return abortErr;

                    for (int m = 0; m < modVks.Count; m++)
                    {
                        Win32Native.PostMessageW(targetHwnd, Win32Native.WM_KEYDOWN, new IntPtr(modVks[m]), MakeKeyLParam(modVks[m], false, false));
                    }

                    if (!Win32Native.PostMessageW(targetHwnd, downMsg, new IntPtr(mainVk), MakeKeyLParam(mainVk, false, hasAlt)))
                    {
                        return "ERROR: PostMessageW keydown failed (win32=" + Marshal.GetLastWin32Error() + ")";
                    }
                    Thread.Sleep(holdMs);
                    Win32Native.PostMessageW(targetHwnd, upMsg, new IntPtr(mainVk), MakeKeyLParam(mainVk, true, hasAlt));

                    for (int m = modVks.Count - 1; m >= 0; m--)
                    {
                        Win32Native.PostMessageW(targetHwnd, Win32Native.WM_KEYUP, new IntPtr(modVks[m]), MakeKeyLParam(modVks[m], true, false));
                    }

                    if (c + 1 < count) Thread.Sleep(35);
                }
            }

            return string.Format(
                "ok: silently sent {0} x{1} to pid={2} child=0x{3:X} (PostMessageW, 0 focus stolen)",
                label, count, pid, targetHwnd.ToInt64());
        }

        private static ClipboardSnapshot CaptureClipboardSnapshot()
        {
            ClipboardSnapshot snap = new ClipboardSnapshot();
            snap.CapturedUtc = DateTime.UtcNow;
            try
            {
                IDataObject obj = System.Windows.Forms.Clipboard.GetDataObject();
                if (obj != null)
                {
                    string[] fmts = obj.GetFormats();
                    if (fmts != null) snap.Formats.AddRange(fmts);
                }
                if (System.Windows.Forms.Clipboard.ContainsText())
                {
                    snap.HasText = true;
                    snap.Text = System.Windows.Forms.Clipboard.GetText();
                }
                if (System.Windows.Forms.Clipboard.ContainsFileDropList())
                {
                    StringCollection sc = System.Windows.Forms.Clipboard.GetFileDropList();
                    if (sc != null && sc.Count > 0)
                    {
                        snap.FileDrops = new string[sc.Count];
                        sc.CopyTo(snap.FileDrops, 0);
                    }
                }
                if (System.Windows.Forms.Clipboard.ContainsImage())
                {
                    using (Image img = System.Windows.Forms.Clipboard.GetImage())
                    {
                        if (img != null)
                        {
                            using (MemoryStream ms = new MemoryStream())
                            {
                                img.Save(ms, ImageFormat.Png);
                                snap.PngImageBytes = ms.ToArray();
                            }
                        }
                    }
                }
            }
            catch { }
            return snap;
        }

        private static void RestoreClipboardSnapshot(ClipboardSnapshot snap)
        {
            System.Windows.Forms.Clipboard.Clear();
            if (snap == null) return;
            if (snap.FileDrops != null && snap.FileDrops.Length > 0)
            {
                StringCollection sc = new StringCollection();
                sc.AddRange(snap.FileDrops);
                System.Windows.Forms.Clipboard.SetFileDropList(sc);
            }
            else if (snap.PngImageBytes != null && snap.PngImageBytes.Length > 0)
            {
                using (MemoryStream ms = new MemoryStream(snap.PngImageBytes))
                using (Image img = Image.FromStream(ms))
                {
                    System.Windows.Forms.Clipboard.SetImage(img);
                }
            }
            else if (snap.HasText)
            {
                System.Windows.Forms.Clipboard.SetText(snap.Text ?? string.Empty);
            }
        }

        public static string ExecuteClipboard(Dictionary<string, object> args)
        {
            string action = McpStdioServer.GetString(args, "action", "read").Trim().ToLowerInvariant();
            if (string.IsNullOrEmpty(action)) action = "read";

            try
            {
                switch (action)
                {
                    case "types":
                    {
                        IDataObject obj = System.Windows.Forms.Clipboard.GetDataObject();
                        string[] fmts = obj != null ? obj.GetFormats() : new string[0];
                        return "clipboard formats (" + fmts.Length + "): " + (fmts.Length > 0 ? string.Join(", ", fmts) : "(empty)");
                    }
                    case "snapshot":
                    {
                        _savedClipboard = CaptureClipboardSnapshot();
                        return string.Format("ok: captured clipboard snapshot ({0} formats, text={1}, image={2}, files={3})",
                            _savedClipboard.Formats.Count,
                            _savedClipboard.HasText,
                            _savedClipboard.PngImageBytes != null,
                            _savedClipboard.FileDrops != null ? _savedClipboard.FileDrops.Length : 0);
                    }
                    case "restore":
                    {
                        if (_savedClipboard == null)
                        {
                            return "ERROR: no saved clipboard snapshot; call clipboard(action:'snapshot') first";
                        }
                        RestoreClipboardSnapshot(_savedClipboard);
                        return "ok: restored clipboard snapshot";
                    }
                    case "clear":
                    {
                        System.Windows.Forms.Clipboard.Clear();
                        return "ok: clipboard cleared";
                    }
                    case "write":
                    {
                        string abortErr;
                        if (!SafetyGuard.CheckAbortOrError("clipboard", out abortErr)) return abortErr;

                        bool autoSnap = McpStdioServer.GetBool(args, "auto_snapshot", false);
                        if (autoSnap)
                        {
                            _savedClipboard = CaptureClipboardSnapshot();
                        }

                        string imagePath = McpStdioServer.GetString(args, "image_path", string.Empty).Trim();
                        string filePath = McpStdioServer.GetString(args, "file_path", string.Empty).Trim();
                        object textObj = null;
                        bool hasTextArg = args != null && args.TryGetValue("text", out textObj) && textObj != null;

                        if (!string.IsNullOrEmpty(imagePath))
                        {
                            if (!File.Exists(imagePath)) return "ERROR: image_path not found: " + imagePath;
                            using (Image img = Image.FromFile(imagePath))
                            {
                                System.Windows.Forms.Clipboard.SetImage(img);
                            }
                            return "ok: wrote image to clipboard from " + imagePath + (autoSnap ? " (previous snapshot saved)" : "");
                        }
                        if (!string.IsNullOrEmpty(filePath))
                        {
                            if (!File.Exists(filePath) && !Directory.Exists(filePath))
                                return "ERROR: file_path not found: " + filePath;
                            StringCollection sc = new StringCollection();
                            sc.Add(Path.GetFullPath(filePath));
                            System.Windows.Forms.Clipboard.SetFileDropList(sc);
                            return "ok: wrote file path to clipboard: " + filePath + (autoSnap ? " (previous snapshot saved)" : "");
                        }
                        if (hasTextArg)
                        {
                            string t = Convert.ToString(textObj) ?? string.Empty;
                            if (t.Length == 0)
                            {
                                System.Windows.Forms.Clipboard.Clear();
                            }
                            else
                            {
                                System.Windows.Forms.Clipboard.SetText(t);
                            }
                            return string.Format("ok: wrote {0} chars to clipboard{1}", t.Length, autoSnap ? " (previous snapshot saved)" : "");
                        }
                        return "ERROR: clipboard write requires `text`, `image_path`, or `file_path`";
                    }
                    case "read":
                    default:
                    {
                        int maxChars = Math.Max(64, Math.Min(200000, McpStdioServer.GetInt(args, "max_chars", 16000)));
                        if (System.Windows.Forms.Clipboard.ContainsText())
                        {
                            string txt = System.Windows.Forms.Clipboard.GetText() ?? string.Empty;
                            bool truncated = txt.Length > maxChars;
                            string slice = truncated ? txt.Substring(0, maxChars) : txt;
                            return string.Format("clipboard_text (len={0}{1}):\n{2}",
                                txt.Length,
                                truncated ? ", truncated=" + maxChars : "",
                                slice);
                        }
                        if (System.Windows.Forms.Clipboard.ContainsFileDropList())
                        {
                            StringCollection sc = System.Windows.Forms.Clipboard.GetFileDropList();
                            List<string> paths = new List<string>();
                            foreach (string p in sc) paths.Add(p);
                            return "clipboard_files (" + paths.Count + "):\n" + string.Join("\n", paths.ToArray());
                        }
                        if (System.Windows.Forms.Clipboard.ContainsImage())
                        {
                            using (Image img = System.Windows.Forms.Clipboard.GetImage())
                            {
                                return string.Format("clipboard_image ({0}x{1})", img != null ? img.Width : 0, img != null ? img.Height : 0);
                            }
                        }
                        return "clipboard: (empty)";
                    }
                }
            }
            catch (Exception ex)
            {
                return "ERROR: clipboard " + action + " failed: " + ex.Message;
            }
        }

        public static string ExecuteHover(ElementRegistry registry, Dictionary<string, object> args)
        {
            string abortErr;
            if (!SafetyGuard.CheckAbortOrError("hover", out abortErr)) return abortErr;

            string refId = McpStdioServer.GetString(args, "ref", string.Empty).Trim();
            int pid = McpStdioServer.GetInt(args, "pid", 0);
            long windowArg = McpStdioServer.GetLong(args, "window", 0);
            double? xArg = McpStdioServer.GetNullableDouble(args, "x");
            double? yArg = McpStdioServer.GetNullableDouble(args, "y");
            string coordSpace = McpStdioServer.GetString(args, "coord_space", "window");
            int dwellMs = Math.Max(10, Math.Min(2000, McpStdioServer.GetInt(args, "dwell_ms", 120)));

            IntPtr rootHwnd = IntPtr.Zero;
            int screenX = 0;
            int screenY = 0;
            string targetDesc = string.Empty;
            Rect highlightBounds = Rect.Empty;

            if (!string.IsNullOrEmpty(refId))
            {
                VisualRegionEntry vEntry = VisualPerception.ResolveVisualRef(refId);
                if (vEntry != null)
                {
                    pid = vEntry.Pid;
                    rootHwnd = vEntry.Hwnd;
                    screenX = vEntry.ScreenBounds.Left + (vEntry.ScreenBounds.Width / 2);
                    screenY = vEntry.ScreenBounds.Top + (vEntry.ScreenBounds.Height / 2);
                    highlightBounds = new Rect(vEntry.ScreenBounds.Left, vEntry.ScreenBounds.Top, vEntry.ScreenBounds.Width, vEntry.ScreenBounds.Height);
                    targetDesc = vEntry.RefId + " (" + vEntry.Label + ")";
                }
                else
                {
                    ElementEntry entry = registry.Resolve(refId);
                    if (entry == null)
                    {
                        return "ERROR: unknown ref " + refId + " (call `tree`, `find`, or `perceive` first)";
                    }
                    pid = entry.Pid;
                    rootHwnd = entry.WindowHwnd;
                    Rect b = BackgroundInputDispatcher.ReadElementBoundsSafe(entry.Element);
                    if (BackgroundInputDispatcher.IsEmptyOrInvalid(b))
                    {
                        return "ERROR: ref " + refId + " has empty BoundingRectangle";
                    }
                    screenX = (int)Math.Round(b.X + (b.Width / 2.0));
                    screenY = (int)Math.Round(b.Y + (b.Height / 2.0));
                    highlightBounds = b;
                    targetDesc = entry.RefId + " (" + entry.Description + ")";
                }
            }
            else
            {
                if ((pid <= 0 && windowArg < 65536L) || !xArg.HasValue || !yArg.HasValue)
                {
                    return "ERROR: provide `ref` or (`pid`, `x`, `y`) for `hover`";
                }
                int idx;
                string resolveErr;
                rootHwnd = UiaTreeBuilder.ResolveWindowHandle(pid, windowArg, out idx, out resolveErr);
                if (rootHwnd == IntPtr.Zero) return resolveErr;
                if (pid <= 0)
                {
                    uint p;
                    Win32Native.GetWindowThreadProcessId(rootHwnd, out p);
                    pid = (int)p;
                }
                Win32Native.RECT wr;
                if (!Win32Native.GetWindowRect(rootHwnd, out wr))
                {
                    return "ERROR: GetWindowRect failed for hover target";
                }
                BackgroundInputDispatcher.MapCoordToScreen(xArg.Value, yArg.Value, coordSpace, wr, out screenX, out screenY);
                highlightBounds = new Rect(screenX - 12, screenY - 12, 24, 24);
                targetDesc = string.Format("({0},{1})", screenX, screenY);
            }

            if (rootHwnd == IntPtr.Zero)
            {
                return "ERROR: could not resolve window handle for hover";
            }

            string guardErr;
            if (!SafetyGuard.CheckAllowedOrError(pid, rootHwnd, "hover", out guardErr)) return guardErr;

            Win32Native.POINT clientPt;
            IntPtr childHwnd = Win32Native.ResolveDeepChildFromScreenPoint(rootHwnd, screenX, screenY, out clientPt);
            IntPtr lParam = Win32Native.MakeLParam(clientPt.X, clientPt.Y);

            CursorReporter.ReportElementAction("hover", pid, rootHwnd, highlightBounds, "静默悬停");

            // Send subtle entry + dwell WM_MOUSEMOVE + WM_MOUSEHOVER without touching physical mouse
            Win32Native.PostMessageW(childHwnd, Win32Native.WM_MOUSEMOVE, IntPtr.Zero, Win32Native.MakeLParam(Math.Max(0, clientPt.X - 2), clientPt.Y));
            Thread.Sleep(20);
            Win32Native.PostMessageW(childHwnd, Win32Native.WM_MOUSEMOVE, IntPtr.Zero, lParam);
            Win32Native.PostMessageW(childHwnd, Win32Native.WM_MOUSEHOVER, IntPtr.Zero, lParam);
            Thread.Sleep(dwellMs);

            return string.Format(
                "ok: silent hover on {0} at screen=({1},{2}) child=0x{3:X} dwell={4}ms (0 focus stolen, 0 mouse hijack)",
                targetDesc, screenX, screenY, childHwnd.ToInt64(), dwellMs);
        }

        public static string ExecuteShotDesktop(Dictionary<string, object> args)
        {
            string customPath = McpStdioServer.GetString(args, "path", string.Empty).Trim();
            bool runOcrBoxes = McpStdioServer.GetBool(args, "ocr_boxes", false);
            bool runOcr = McpStdioServer.GetBool(args, "ocr", false) || runOcrBoxes;
            bool fastOcr = McpStdioServer.GetBool(args, "fast_ocr", true);

            Rectangle bounds = Screen.PrimaryScreen != null
                ? Screen.PrimaryScreen.Bounds
                : new Rectangle(0, 0, 1920, 1080);

            string outPath = string.IsNullOrEmpty(customPath)
                ? Path.Combine(Path.GetTempPath(), "quiet-win-desktop-" + DateTime.UtcNow.Ticks + ".png")
                : customPath;

            CaptureResult cap = CaptureScreenBounds(bounds, outPath);
            if (!cap.Ok) return cap.Error;

            RegisteredCapture reg = CaptureRegistry.Register("desktop", 0, IntPtr.Zero, bounds, cap.SavedPath);
            string summary = string.Format(
                "saved: {0} (scope=desktop, {1}x{2}, capture_id={3}, silent)",
                cap.SavedPath, cap.Width, cap.Height, reg.CaptureId);

            if (!runOcr) return summary;

            if (runOcrBoxes)
            {
                string ocrErr;
                List<OcrBox> boxes = LocalOcrRecognizer.RecognizeBoxesBgra(
                    cap.BgraPixels, cap.Width, cap.Height, bounds.Left, bounds.Top, fastOcr, out ocrErr);
                return summary + "\n--- OCR BOXES ---\n" + (string.IsNullOrEmpty(ocrErr) ? LocalOcrRecognizer.FormatBoxes(boxes) : ocrErr);
            }

            string text = LocalOcrRecognizer.RecognizeBgra(cap.BgraPixels, cap.Width, cap.Height, fastOcr);
            return summary + "\n--- OCR ---\n" + text;
        }

        public static CaptureResult CaptureScreenBounds(Rectangle bounds, string savePath)
        {
            try
            {
                string dir = Path.GetDirectoryName(savePath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
                {
                    Directory.CreateDirectory(dir);
                }

                using (Bitmap bmp = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppArgb))
                {
                    using (Graphics g = Graphics.FromImage(bmp))
                    {
                        g.CopyFromScreen(bounds.Left, bounds.Top, 0, 0, bounds.Size, CopyPixelOperation.SourceCopy);
                    }
                    bmp.Save(savePath, ImageFormat.Png);

                    int totalBytes = bounds.Width * bounds.Height * 4;
                    byte[] pixels = new byte[totalBytes];
                    Rectangle lockRect = new Rectangle(0, 0, bounds.Width, bounds.Height);
                    BitmapData data = bmp.LockBits(lockRect, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
                    try
                    {
                        int rowBytes = bounds.Width * 4;
                        if (data.Stride == rowBytes)
                        {
                            Marshal.Copy(data.Scan0, pixels, 0, totalBytes);
                        }
                        else
                        {
                            for (int y = 0; y < bounds.Height; y++)
                            {
                                IntPtr rowPtr = new IntPtr(data.Scan0.ToInt64() + ((long)y * data.Stride));
                                Marshal.Copy(rowPtr, pixels, y * rowBytes, rowBytes);
                            }
                        }
                    }
                    finally
                    {
                        bmp.UnlockBits(data);
                    }
                    return CaptureResult.Success(pixels, bounds.Width, bounds.Height, savePath);
                }
            }
            catch (Exception ex)
            {
                return CaptureResult.Fail("ERROR: desktop capture failed: " + ex.Message);
            }
        }

        public static string ExecuteObserve(UiaTreeBuilder treeBuilder, Dictionary<string, object> args)
        {
            string abortErr;
            if (!SafetyGuard.CheckAbortOrError("observe", out abortErr)) return abortErr;

            int pid = McpStdioServer.GetInt(args, "pid", 0);
            long windowArg = McpStdioServer.GetLong(args, "window", 0);
            if (pid <= 0 && windowArg < 65536L)
            {
                return "ERROR: pid is required for `observe` (see `apps`)";
            }

            Stopwatch sw = Stopwatch.StartNew();
            int limit = Math.Max(20, Math.Min(400, McpStdioServer.GetInt(args, "limit", 160)));
            int depth = Math.Max(2, Math.Min(24, McpStdioServer.GetInt(args, "depth", 10)));
            string mode = McpStdioServer.GetString(args, "mode", "auto").Trim().ToLowerInvariant();
            if (string.IsNullOrEmpty(mode)) mode = "auto";
            bool includeShotArg = McpStdioServer.GetBool(args, "include_screenshot", true);
            bool includeOcrArg = McpStdioServer.GetBool(args, "include_ocr", false);
            string customPath = McpStdioServer.GetString(args, "path", string.Empty).Trim();

            int resolvedIdx;
            string resolveErr;
            IntPtr hWnd = UiaTreeBuilder.ResolveWindowHandle(pid, windowArg, out resolvedIdx, out resolveErr);
            if (hWnd == IntPtr.Zero) return resolveErr;
            int effectivePid = pid > 0 ? pid : ResolvePid(hWnd);

            string guardErr;
            if (!SafetyGuard.CheckAllowedOrError(effectivePid, hWnd, "observe", out guardErr)) return guardErr;

            Win32Native.RECT wr;
            Win32Native.GetWindowRect(hWnd, out wr);
            string title = UiaTreeBuilder.OneLine(Win32Native.GetWindowTitle(hWnd));
            bool isFg = (Win32Native.GetForegroundWindow() == hWnd);

            // Dual-channel auto routing: probe UIA tree first (~12-30ms)
            string treeText = treeBuilder.BuildTree(effectivePid, hWnd.ToInt64(), limit, depth, false);
            int axNodes = CountActionableTreeLines(treeText);
            bool sparseAx = axNodes < 6;
            string channel = (mode == "visual" || (mode == "auto" && sparseAx)) ? "visual_stream" : "semantic_uia";

            bool wantShot;
            if (mode == "semantic") wantShot = false;
            else if (mode == "visual" || mode == "full") wantShot = true;
            else wantShot = includeShotArg;

            bool wantOcr = includeOcrArg || mode == "visual" || (mode == "auto" && sparseAx);

            List<string> sections = new List<string>();
            string captureId = string.Empty;
            string shotPath = string.Empty;
            string dirtySummary = string.Empty;
            string capMethod = string.Empty;

            if (wantShot || wantOcr)
            {
                HotFrameResult hot = FastFrameCache.CaptureHotFrame(hWnd, effectivePid, 80);
                if (hot.Ok && hot.BgraPixels != null)
                {
                    capMethod = hot.Method ?? "printwindow_ram";
                    HotFrameDiff diff = FastFrameCache.DiffAgainstBaseline(hot.Wid, hot.LumaGrid, true);
                    if (diff.HasBaseline)
                    {
                        dirtySummary = string.Format(CultureInfo.InvariantCulture, " changed={0:F1}%", diff.ChangedRatio * 100.0);
                    }
                    CursorReporter.ReportWindowAction("observe", effectivePid, hWnd, "静默观测");

                    if (wantShot)
                    {
                        string outPath = string.IsNullOrEmpty(customPath)
                            ? Path.Combine(Path.GetTempPath(), string.Format("quiet-win-observe-{0}-{1}.png", effectivePid, hWnd.ToInt64()))
                            : customPath;
                        string saveErr = WindowCapturer.SaveBgraAsPng(hot.BgraPixels, hot.Width, hot.Height, outPath);
                        if (saveErr == null)
                        {
                            shotPath = outPath;
                            Rectangle r = new Rectangle(wr.Left, wr.Top, hot.Width, hot.Height);
                            RegisteredCapture reg = CaptureRegistry.Register("window", effectivePid, hWnd, r, outPath);
                            captureId = reg.CaptureId;
                            sections.Add(string.Format("screenshot: {0} ({1}x{2}, capture_id={3})", outPath, hot.Width, hot.Height, captureId));
                        }
                        else
                        {
                            sections.Add("screenshot: " + saveErr);
                        }
                    }

                    if (wantOcr)
                    {
                        string ocrErr;
                        List<OcrBox> boxes = LocalOcrRecognizer.RecognizeBoxesBgra(
                            hot.BgraPixels, hot.Width, hot.Height, wr.Left, wr.Top, true, out ocrErr);
                        if (!string.IsNullOrEmpty(ocrErr))
                        {
                            sections.Add("--- OCR ---\n" + ocrErr);
                        }
                        else if (channel == "visual_stream")
                        {
                            StringBuilder ocrSb = new StringBuilder();
                            ocrSb.AppendFormat("--- FAST VISUAL OCR ({0} boxes, window-local centers) ---", boxes.Count);
                            if (boxes.Count == 0)
                            {
                                ocrSb.Append("\n(no text)");
                            }
                            else
                            {
                                int show = Math.Min(40, boxes.Count);
                                for (int i = 0; i < show; i++)
                                {
                                    OcrBox b = boxes[i];
                                    int mx = b.WinX + (b.Width / 2);
                                    int my = b.WinY + (b.Height / 2);
                                    ocrSb.AppendFormat(
                                        CultureInfo.InvariantCulture,
                                        "\n\"{0}\" @{1},{2}",
                                        UiaTreeBuilder.OneLine(UiaTreeBuilder.Clamp(b.Text, 56)),
                                        mx,
                                        my);
                                }
                            }
                            sections.Add(ocrSb.ToString());
                        }
                        else
                        {
                            StringBuilder ocrSb = new StringBuilder();
                            for (int i = 0; i < boxes.Count; i++)
                            {
                                if (i > 0) ocrSb.Append('\n');
                                ocrSb.Append(boxes[i].Text);
                            }
                            string txt = ocrSb.Length > 0 ? ocrSb.ToString() : "(no text recognized)";
                            sections.Add("--- OCR ---\n" + UiaTreeBuilder.Clamp(txt, 4000));
                        }
                    }
                }
                else if (!string.IsNullOrEmpty(hot.Error))
                {
                    sections.Add("screenshot: " + hot.Error);
                }
            }

            sw.Stop();
            StringBuilder sb = new StringBuilder();
            sb.AppendFormat(
                CultureInfo.InvariantCulture,
                "observe: {0} (pid={1}) wid={2} (0x{3:X}) channel={4} ax_nodes={5}{6}{7} elapsed={8}ms title=\"{9}\" bounds=@{10},{11} {12}x{13} foreground={14}{15}\n",
                UiaTreeBuilder.GetProcessNameSafe(effectivePid),
                effectivePid,
                hWnd.ToInt64(),
                hWnd.ToInt64(),
                channel,
                axNodes,
                string.IsNullOrEmpty(capMethod) ? string.Empty : (" method=" + capMethod),
                dirtySummary,
                sw.ElapsedMilliseconds,
                UiaTreeBuilder.Clamp(title, 80),
                wr.Left, wr.Top, wr.Width, wr.Height,
                isFg,
                string.IsNullOrEmpty(captureId) ? string.Empty : (" capture_id=" + captureId));

            for (int i = 0; i < sections.Count; i++)
            {
                sb.AppendLine(sections[i]);
            }
            sb.AppendLine("--- UIA TREE ---");
            sb.Append(treeText);
            return sb.ToString();
        }

        private static int CountActionableTreeLines(string treeText)
        {
            if (string.IsNullOrEmpty(treeText)) return 0;
            int count = 0;
            int idx = 0;
            while ((idx = treeText.IndexOf("@a", idx, StringComparison.Ordinal)) >= 0)
            {
                count++;
                idx += 2;
            }
            return count;
        }

        private static int ResolvePid(IntPtr hWnd)
        {
            uint p;
            Win32Native.GetWindowThreadProcessId(hWnd, out p);
            return (int)p;
        }
    }
}
