using System;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Runtime.InteropServices;
using QuietComputerUse.Common;

namespace QuietComputerUse.Overlay
{
    public sealed class CursorConfig
    {
        public bool Enabled;
        public string AccentHex;
        public string LayerMode;
        public bool ShowLabel;
        public bool ShowTrail;
        public bool ShowBox;
        public bool ShowStatus;
        public bool EscAbort;
        public double IdleTimeout;

        public CursorConfig()
        {
            Enabled = true;
            AccentHex = "#339CFF";
            LayerMode = "window";
            ShowLabel = true;
            ShowTrail = true;
            ShowBox = true;
            ShowStatus = true;
            EscAbort = true;
            IdleTimeout = 2.8;

            string statusEnv = Environment.GetEnvironmentVariable("QUIET_STATUS_BAR");
            if (!string.IsNullOrWhiteSpace(statusEnv))
            {
                string trimmed = statusEnv.Trim();
                if (string.Equals(trimmed, "0", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(trimmed, "false", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(trimmed, "off", StringComparison.OrdinalIgnoreCase))
                {
                    ShowStatus = false;
                }
            }
        }

        public Color GetAccentColor()
        {
            return OverlayHelpers.ParseHexColor(AccentHex, Color.FromArgb(51, 156, 255));
        }

        public void ApplyFrom(Dictionary<string, object> dict)
        {
            if (dict == null)
            {
                return;
            }

            bool bVal;
            if (OverlayHelpers.TryGetBool(dict, "enabled", out bVal))
            {
                Enabled = bVal;
            }
            string sVal;
            if (OverlayHelpers.TryGetString(dict, "color", out sVal) ||
                OverlayHelpers.TryGetString(dict, "accentHex", out sVal) ||
                OverlayHelpers.TryGetString(dict, "accent", out sVal))
            {
                if (!string.IsNullOrWhiteSpace(sVal))
                {
                    AccentHex = sVal.Trim();
                }
            }
            if (OverlayHelpers.TryGetString(dict, "layerMode", out sVal) ||
                OverlayHelpers.TryGetString(dict, "layer", out sVal))
            {
                if (sVal == "visible_only")
                {
                    LayerMode = "window";
                }
                else if (sVal == "window" || sVal == "always_top")
                {
                    LayerMode = sVal;
                }
            }
            if (OverlayHelpers.TryGetBool(dict, "showLabel", out bVal))
            {
                ShowLabel = bVal;
            }
            if (OverlayHelpers.TryGetBool(dict, "showTrail", out bVal))
            {
                ShowTrail = bVal;
            }
            if (OverlayHelpers.TryGetBool(dict, "showBox", out bVal))
            {
                ShowBox = bVal;
            }
            if (OverlayHelpers.TryGetBool(dict, "showStatus", out bVal))
            {
                ShowStatus = bVal;
            }
            if (OverlayHelpers.TryGetBool(dict, "escAbort", out bVal))
            {
                EscAbort = bVal;
            }
            double dVal;
            if (OverlayHelpers.TryGetDouble(dict, "idleTimeout", out dVal) && dVal >= 0.5 && dVal <= 30.0)
            {
                IdleTimeout = dVal;
            }
        }

        public Dictionary<string, object> ToDictionary()
        {
            Dictionary<string, object> dict = new Dictionary<string, object>();
            dict["enabled"] = Enabled;
            dict["color"] = AccentHex;
            dict["accentHex"] = AccentHex;
            dict["layerMode"] = LayerMode;
            dict["showLabel"] = ShowLabel;
            dict["showTrail"] = ShowTrail;
            dict["showBox"] = ShowBox;
            dict["showStatus"] = ShowStatus;
            dict["escAbort"] = EscAbort;
            dict["idleTimeout"] = IdleTimeout;
            return dict;
        }
    }

    public sealed class PipConfig
    {
        public string Mode;
        public string Layout;
        public string SizePreset;
        public string Corner;
        public double Fps;
        public double IdleTimeout;
        public bool Pinned;
        public bool AutoFollow;
        public int MaxTrackedWindows;

        public PipConfig()
        {
            Mode = "auto";
            Layout = "auto";
            SizePreset = "medium";
            Corner = "bottom_right";
            Fps = 2.0;
            IdleTimeout = 35.0;
            Pinned = false;
            AutoFollow = true;
            MaxTrackedWindows = 6;
        }

        public int GetSingleCardWidth()
        {
            if (SizePreset == "compact")
            {
                return 320;
            }
            if (SizePreset == "large")
            {
                return 496;
            }
            return 392;
        }

        public bool ApplyFrom(Dictionary<string, object> dict, out bool cornerChanged)
        {
            cornerChanged = false;
            if (dict == null)
            {
                return false;
            }

            bool changed = false;
            string sVal;
            if (OverlayHelpers.TryGetString(dict, "mode", out sVal))
            {
                if (sVal == "auto" || sVal == "always" || sVal == "manual" || sVal == "off")
                {
                    Mode = sVal;
                    changed = true;
                }
            }
            if (OverlayHelpers.TryGetString(dict, "layout", out sVal))
            {
                if (sVal == "auto" || sVal == "focus" || sVal == "grid")
                {
                    Layout = sVal;
                    changed = true;
                }
            }
            if (OverlayHelpers.TryGetString(dict, "size", out sVal) ||
                OverlayHelpers.TryGetString(dict, "sizePreset", out sVal))
            {
                if (sVal == "compact" || sVal == "medium" || sVal == "large")
                {
                    SizePreset = sVal;
                    changed = true;
                }
            }
            if (OverlayHelpers.TryGetString(dict, "corner", out sVal))
            {
                if (sVal == "bottom_right" || sVal == "bottom_left" || sVal == "top_right" || sVal == "top_left")
                {
                    if (Corner != sVal)
                    {
                        Corner = sVal;
                        cornerChanged = true;
                    }
                    changed = true;
                }
            }

            double dVal;
            if (OverlayHelpers.TryGetDouble(dict, "fps", out dVal) && dVal >= 0.5 && dVal <= 4.0)
            {
                Fps = dVal;
                changed = true;
            }
            if (OverlayHelpers.TryGetDouble(dict, "idleTimeout", out dVal) && dVal >= 5.0 && dVal <= 600.0)
            {
                IdleTimeout = dVal;
                changed = true;
            }

            bool bVal;
            if (OverlayHelpers.TryGetBool(dict, "pinned", out bVal))
            {
                Pinned = bVal;
                changed = true;
            }
            if (OverlayHelpers.TryGetBool(dict, "autoFollow", out bVal))
            {
                AutoFollow = bVal;
                changed = true;
            }

            return changed;
        }
    }

    public sealed class TrackedWindowEntry
    {
        public long Wid;
        public int Pid;
        public string AppName;
        public string WindowTitle;
        public Win32Native.RECT WindowBounds;
        public bool IsVirtualDisplay;
        public bool WasVirtualDisplay;
        public bool IsRecalled;
        public bool IsBrowser;
        public string LastActionKind;
        public string LastActionLabel;
        public DateTime LastActionUtc;
        public double NormX;
        public double NormY;
        public bool HasNormPoint;
        public double NormFromX;
        public double NormFromY;
        public bool HasNormFromPoint;
        public RectangleF NormRect;
        public bool HasNormRect;
        public Bitmap LastFrame;
        public DateTime LastCaptureUtc;
        public int CaptureFailures;
        public int ConsecutiveTimeouts;
        public DateTime BackoffUntilUtc;
        public bool IsBlackSurface;
        public string StatusHint;
        internal Action<TrackedWindowEntry, Bitmap, bool> FrameMarshaler;

        public TrackedWindowEntry()
        {
            AppName = string.Empty;
            WindowTitle = string.Empty;
            LastActionKind = string.Empty;
            LastActionLabel = string.Empty;
            LastActionUtc = DateTime.UtcNow;
            LastCaptureUtc = DateTime.MinValue;
            BackoffUntilUtc = DateTime.MinValue;
            StatusHint = "正在获取窗口画面";
        }

        public void ReplaceFrame(Bitmap nextFrame, bool isBlack)
        {
            Action<TrackedWindowEntry, Bitmap, bool> marshaler = FrameMarshaler;
            if (marshaler != null)
            {
                marshaler(this, nextFrame, isBlack);
                return;
            }
            ReplaceFrameOnUi(nextFrame, isBlack);
        }

        public void ReplaceFrameOnUi(Bitmap nextFrame, bool isBlack)
        {
            Bitmap old = LastFrame;
            LastFrame = nextFrame;
            if (old != null && !object.ReferenceEquals(old, nextFrame))
            {
                old.Dispose();
            }
            IsBlackSurface = isBlack;
            LastCaptureUtc = DateTime.UtcNow;
            CaptureFailures = 0;
            ConsecutiveTimeouts = 0;
            if (isBlack)
            {
                StatusHint = "硬件加速画面暂不支持预览";
            }
            else
            {
                StatusHint = string.Empty;
            }
        }

        public void DisposeFrame()
        {
            if (LastFrame != null)
            {
                LastFrame.Dispose();
                LastFrame = null;
            }
        }

        public Dictionary<string, object> ToDictionary(long selectedWid)
        {
            Dictionary<string, object> dict = new Dictionary<string, object>();
            dict["wid"] = Wid;
            dict["pid"] = Pid;
            dict["app"] = AppName ?? string.Empty;
            dict["title"] = WindowTitle ?? string.Empty;
            dict["virtualDisplay"] = IsVirtualDisplay;
            dict["wasVirtualDisplay"] = WasVirtualDisplay;
            dict["recalled"] = IsRecalled;
            dict["browser"] = IsBrowser;
            dict["selected"] = (Wid == selectedWid);
            dict["lastActionKind"] = LastActionKind ?? string.Empty;
            dict["lastActionLabel"] = LastActionLabel ?? string.Empty;
            dict["ageSeconds"] = Math.Round((DateTime.UtcNow - LastActionUtc).TotalSeconds, 2);
            dict["hasFrame"] = (LastFrame != null);
            dict["isBlackSurface"] = IsBlackSurface;
            dict["statusHint"] = StatusHint ?? string.Empty;
            dict["hasNormPoint"] = HasNormPoint;
            dict["normX"] = Math.Round(NormX, 4);
            dict["normY"] = Math.Round(NormY, 4);
            dict["hasNormRect"] = HasNormRect;
            if (HasNormRect)
            {
                dict["normRect"] = new double[]
                {
                    Math.Round(NormRect.X, 4),
                    Math.Round(NormRect.Y, 4),
                    Math.Round(NormRect.Width, 4),
                    Math.Round(NormRect.Height, 4)
                };
            }
            return dict;
        }
    }

    public struct TrailPoint
    {
        public PointF ScreenPoint;
        public DateTime TimestampUtc;
    }

    public static class OverlayHelpers
    {
        public static bool TryGetString(Dictionary<string, object> dict, string key, out string value)
        {
            value = null;
            if (dict == null)
            {
                return false;
            }
            object obj;
            if (!dict.TryGetValue(key, out obj) || obj == null)
            {
                return false;
            }
            value = Convert.ToString(obj, CultureInfo.InvariantCulture);
            return true;
        }

        public static bool TryGetBool(Dictionary<string, object> dict, string key, out bool value)
        {
            value = false;
            if (dict == null)
            {
                return false;
            }
            object obj;
            if (!dict.TryGetValue(key, out obj) || obj == null)
            {
                return false;
            }
            if (obj is bool)
            {
                value = (bool)obj;
                return true;
            }
            string s = Convert.ToString(obj, CultureInfo.InvariantCulture);
            bool parsed;
            if (bool.TryParse(s, out parsed))
            {
                value = parsed;
                return true;
            }
            return false;
        }

        public static bool TryGetInt(Dictionary<string, object> dict, string key, out int value)
        {
            value = 0;
            if (dict == null)
            {
                return false;
            }
            object obj;
            if (!dict.TryGetValue(key, out obj) || obj == null)
            {
                return false;
            }
            try
            {
                value = Convert.ToInt32(obj, CultureInfo.InvariantCulture);
                return true;
            }
            catch (Exception)
            {
                return false;
            }
        }

        public static bool TryGetLong(Dictionary<string, object> dict, string key, out long value)
        {
            value = 0;
            if (dict == null)
            {
                return false;
            }
            object obj;
            if (!dict.TryGetValue(key, out obj) || obj == null)
            {
                return false;
            }
            try
            {
                value = Convert.ToInt64(obj, CultureInfo.InvariantCulture);
                return true;
            }
            catch (Exception)
            {
                return false;
            }
        }

        public static bool TryGetDouble(Dictionary<string, object> dict, string key, out double value)
        {
            value = 0;
            if (dict == null)
            {
                return false;
            }
            object obj;
            if (!dict.TryGetValue(key, out obj) || obj == null)
            {
                return false;
            }
            try
            {
                value = Convert.ToDouble(obj, CultureInfo.InvariantCulture);
                return true;
            }
            catch (Exception)
            {
                return false;
            }
        }

        public static bool TryGetPoint(Dictionary<string, object> dict, string xKey, string yKey, out PointF pt)
        {
            pt = PointF.Empty;
            double x;
            double y;
            if (TryGetDouble(dict, xKey, out x) && TryGetDouble(dict, yKey, out y))
            {
                pt = new PointF((float)x, (float)y);
                return true;
            }
            return false;
        }

        public static bool TryGetRect(Dictionary<string, object> dict, string key, out RectangleF rect)
        {
            rect = RectangleF.Empty;
            if (dict == null)
            {
                return false;
            }
            object obj;
            if (!dict.TryGetValue(key, out obj) || obj == null)
            {
                return false;
            }
            Dictionary<string, object> sub = obj as Dictionary<string, object>;
            if (sub == null)
            {
                return false;
            }
            double x;
            double y;
            double w;
            double h;
            if (TryGetDouble(sub, "x", out x) &&
                TryGetDouble(sub, "y", out y) &&
                TryGetDouble(sub, "w", out w) &&
                TryGetDouble(sub, "h", out h) &&
                w > 0 &&
                h > 0)
            {
                rect = new RectangleF((float)x, (float)y, (float)w, (float)h);
                return true;
            }
            if (TryGetDouble(sub, "left", out x) &&
                TryGetDouble(sub, "top", out y) &&
                TryGetDouble(sub, "width", out w) &&
                TryGetDouble(sub, "height", out h) &&
                w > 0 &&
                h > 0)
            {
                rect = new RectangleF((float)x, (float)y, (float)w, (float)h);
                return true;
            }
            return false;
        }

        public static Color ParseHexColor(string hex, Color fallback)
        {
            if (string.IsNullOrWhiteSpace(hex))
            {
                return fallback;
            }
            string clean = hex.Trim();
            if (clean.StartsWith("#"))
            {
                clean = clean.Substring(1);
            }
            if (clean.Length == 6)
            {
                int rgb;
                if (int.TryParse(clean, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out rgb))
                {
                    return Color.FromArgb(255, (rgb >> 16) & 0xFF, (rgb >> 8) & 0xFF, rgb & 0xFF);
                }
            }
            return fallback;
        }

        public static Win32Native.RECT GetPrimaryWorkArea()
        {
            Win32Native.POINT origin;
            origin.X = 0;
            origin.Y = 0;
            IntPtr hMon = Win32Native.MonitorFromPoint(origin, Win32Native.MONITOR_DEFAULTTOPRIMARY);
            Win32Native.MONITORINFOEXW info = new Win32Native.MONITORINFOEXW();
            info.cbSize = Marshal.SizeOf(typeof(Win32Native.MONITORINFOEXW));
            if (hMon != IntPtr.Zero && Win32Native.GetMonitorInfoW(hMon, ref info))
            {
                if (info.rcWork.Width > 0 && info.rcWork.Height > 0)
                {
                    return info.rcWork;
                }
            }

            Win32Native.RECT fallback = new Win32Native.RECT();
            Rectangle wa = System.Windows.Forms.Screen.PrimaryScreen.WorkingArea;
            fallback.Left = wa.Left;
            fallback.Top = wa.Top;
            fallback.Right = wa.Right;
            fallback.Bottom = wa.Bottom;
            return fallback;
        }

        public static Win32Native.RECT GetWorkAreaForPoint(Point pt)
        {
            Win32Native.POINT target;
            target.X = pt.X;
            target.Y = pt.Y;
            IntPtr hMon = Win32Native.MonitorFromPoint(target, Win32Native.MONITOR_DEFAULTTONEAREST);
            Win32Native.MONITORINFOEXW info = new Win32Native.MONITORINFOEXW();
            info.cbSize = Marshal.SizeOf(typeof(Win32Native.MONITORINFOEXW));
            if (hMon != IntPtr.Zero && Win32Native.GetMonitorInfoW(hMon, ref info))
            {
                if (info.rcWork.Width > 0 && info.rcWork.Height > 0)
                {
                    return info.rcWork;
                }
            }
            return GetPrimaryWorkArea();
        }

        public static Point ClampToWorkArea(Point location, Size size)
        {
            const int margin = 4;
            Point center = new Point(location.X + size.Width / 2, location.Y + size.Height / 2);
            Win32Native.RECT work = GetWorkAreaForPoint(center);

            int minX = work.Left + margin;
            int maxX = Math.Max(minX, work.Right - size.Width - margin);
            int minY = work.Top + margin;
            int maxY = Math.Max(minY, work.Bottom - size.Height - margin);

            int clampedX = Math.Max(minX, Math.Min(maxX, location.X));
            int clampedY = Math.Max(minY, Math.Min(maxY, location.Y));
            return new Point(clampedX, clampedY);
        }

        public static bool IntersectsAnyPhysicalMonitor(Win32Native.RECT rect)
        {
            if (rect.Width <= 0 || rect.Height <= 0)
            {
                return false;
            }

            bool found = false;
            Win32Native.MonitorEnumProc proc = delegate(IntPtr hMonitor, IntPtr hdcMonitor, ref Win32Native.RECT lprcMonitor, IntPtr dwData)
            {
                int ixLeft = Math.Max(rect.Left, lprcMonitor.Left);
                int ixTop = Math.Max(rect.Top, lprcMonitor.Top);
                int ixRight = Math.Min(rect.Right, lprcMonitor.Right);
                int ixBottom = Math.Min(rect.Bottom, lprcMonitor.Bottom);
                if (ixRight > ixLeft && ixBottom > ixTop)
                {
                    found = true;
                    return false;
                }
                return true;
            };

            Win32Native.EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, proc, IntPtr.Zero);
            return found;
        }

        public static string TruncateText(string text, int maxChars)
        {
            if (string.IsNullOrEmpty(text) || maxChars <= 0)
            {
                return string.Empty;
            }
            if (text.Length <= maxChars)
            {
                return text;
            }
            if (maxChars <= 1)
            {
                return text.Substring(0, maxChars);
            }
            return text.Substring(0, maxChars - 1) + "…";
        }

        public static string FormatUserActionLabel(string rawLabel, string rawKind)
        {
            string label = string.IsNullOrWhiteSpace(rawLabel) ? string.Empty : rawLabel.Trim();
            string kind = string.IsNullOrWhiteSpace(rawKind) ? string.Empty : rawKind.Trim();

            if (label.Length > 0)
            {
                string mappedLabel = MapInternalActionToChinese(label);
                if (mappedLabel != null)
                {
                    return TruncateText(mappedLabel, 15);
                }
                return TruncateText(label, 15);
            }

            if (kind.Length > 0)
            {
                string mappedKind = MapInternalActionToChinese(kind);
                if (mappedKind != null)
                {
                    return TruncateText(mappedKind, 15);
                }
                return TruncateText(kind, 15);
            }

            return string.Empty;
        }

        private static string MapInternalActionToChinese(string token)
        {
            if (string.IsNullOrWhiteSpace(token))
            {
                return null;
            }
            switch (token.Trim().ToLowerInvariant())
            {
                case "click":
                case "press":
                    return "点击控件";
                case "double_click":
                case "dblclick":
                    return "双击控件";
                case "right_click":
                    return "右键点击";
                case "tree":
                case "find":
                    return "读取控件";
                case "snapshot":
                    return "读取页面";
                case "inspect":
                    return "读取界面";
                case "type":
                case "set":
                    return "输入文本";
                case "scroll":
                case "wheel":
                    return "滚动界面";
                case "drag":
                    return "拖动元素";
                case "ocr":
                case "ocr_find":
                    return "识别文字";
                case "menu":
                    return "触发菜单";
                case "shot":
                case "screenshot":
                    return "截取画面";
                case "status":
                case "info":
                case "apps":
                case "windows":
                    return "受控界面";
                case "navigate":
                    return "打开页面";
                case "back":
                    return "返回上页";
                case "wait":
                    return "等待页面";
                case "batch":
                    return "批量操作";
                case "eval":
                    return "执行脚本";
                case "focus":
                    return "定位窗口";
                default:
                    return null;
            }
        }

        public static bool TryGetNormRectArray(Dictionary<string, object> dict, string key, out RectangleF rect)
        {
            rect = RectangleF.Empty;
            if (dict == null)
            {
                return false;
            }
            object obj;
            if (!dict.TryGetValue(key, out obj) || obj == null)
            {
                return false;
            }
            System.Collections.IList list = obj as System.Collections.IList;
            if (list == null || list.Count < 4)
            {
                return false;
            }
            try
            {
                double x = Clamp01(Convert.ToDouble(list[0], CultureInfo.InvariantCulture));
                double y = Clamp01(Convert.ToDouble(list[1], CultureInfo.InvariantCulture));
                double w = Clamp01(Convert.ToDouble(list[2], CultureInfo.InvariantCulture));
                double h = Clamp01(Convert.ToDouble(list[3], CultureInfo.InvariantCulture));
                if (w <= 0 || h <= 0)
                {
                    return false;
                }
                rect = new RectangleF((float)x, (float)y, (float)w, (float)h);
                return true;
            }
            catch (Exception)
            {
                return false;
            }
        }

        public static bool TryGetNormPointArray(Dictionary<string, object> dict, string key, out PointF pt)
        {
            pt = PointF.Empty;
            if (dict == null)
            {
                return false;
            }
            object obj;
            if (!dict.TryGetValue(key, out obj) || obj == null)
            {
                return false;
            }
            System.Collections.IList list = obj as System.Collections.IList;
            if (list == null || list.Count < 2)
            {
                return false;
            }
            try
            {
                double x = Clamp01(Convert.ToDouble(list[0], CultureInfo.InvariantCulture));
                double y = Clamp01(Convert.ToDouble(list[1], CultureInfo.InvariantCulture));
                pt = new PointF((float)x, (float)y);
                return true;
            }
            catch (Exception)
            {
                return false;
            }
        }

        public static long FindLargestWindowForPid(int pid)
        {
            if (pid <= 0)
            {
                return 0;
            }

            long bestWid = 0;
            long bestArea = 0;
            Win32Native.EnumWindowsProc proc = delegate(IntPtr hWnd, IntPtr lParam)
            {
                if (!Win32Native.IsWindowVisible(hWnd))
                {
                    return true;
                }
                uint winPid;
                Win32Native.GetWindowThreadProcessId(hWnd, out winPid);
                if ((int)winPid != pid)
                {
                    return true;
                }
                Win32Native.RECT rect;
                if (!Win32Native.GetWindowRect(hWnd, out rect))
                {
                    return true;
                }
                long area = (long)Math.Max(0, rect.Width) * (long)Math.Max(0, rect.Height);
                if (area > bestArea)
                {
                    bestArea = area;
                    bestWid = hWnd.ToInt64();
                }
                return true;
            };

            Win32Native.EnumWindows(proc, IntPtr.Zero);
            return bestWid;
        }

        private static double Clamp01(double value)
        {
            if (value < 0) return 0;
            if (value > 1) return 1;
            return value;
        }
    }
}
