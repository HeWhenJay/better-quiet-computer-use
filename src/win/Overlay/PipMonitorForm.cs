using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.Threading;
using System.Windows.Forms;
using QuietComputerUse.Common;

namespace QuietComputerUse.Overlay
{
    public sealed class PipMonitorForm : Form
    {
        private sealed class ButtonHit
        {
            public RectangleF Rect;
            public string ActionId;
            public long TargetWid;
        }

        private readonly PipConfig _config;
        private readonly CursorConfig _cursorConfig;
        private readonly PipFrameCapturer _capturer;
        private readonly List<long> _windowOrder;
        private readonly Dictionary<long, TrackedWindowEntry> _trackedByWid;
        private readonly List<ButtonHit> _buttons;
        private readonly System.Windows.Forms.Timer _tickTimer;

        private readonly Action<bool> _onVisibilityChanged;
        private readonly Action<TrackedWindowEntry> _onLocateWindow;

        private long _selectedWid;
        private bool _userDismissed;
        private bool _isVisible;
        private DateTime _lastActivityUtc;
        private DateTime _lastCaptureDispatchUtc;

        private bool _hasCustomPosition;
        private Point _customLocation;
        private bool _dragging;
        private Point _dragStartScreen;
        private Point _dragStartForm;
        private string _hoverButtonId;

        public PipMonitorForm(
            PipConfig config,
            CursorConfig cursorConfig,
            Action<bool> onVisibilityChanged,
            Action<TrackedWindowEntry> onLocateWindow)
        {
            _config = config;
            _cursorConfig = cursorConfig;
            _onVisibilityChanged = onVisibilityChanged;
            _onLocateWindow = onLocateWindow;

            _capturer = new PipFrameCapturer();
            _windowOrder = new List<long>();
            _trackedByWid = new Dictionary<long, TrackedWindowEntry>();
            _buttons = new List<ButtonHit>();

            _lastActivityUtc = DateTime.UtcNow;
            _lastCaptureDispatchUtc = DateTime.MinValue;
            _hoverButtonId = string.Empty;

            FormBorderStyle = FormBorderStyle.None;
            ShowInTaskbar = false;
            StartPosition = FormStartPosition.Manual;
            DoubleBuffered = true;
            BackColor = Color.FromArgb(20, 24, 32);

            _tickTimer = new System.Windows.Forms.Timer();
            _tickTimer.Interval = 200;
            _tickTimer.Tick += OnTimerTick;
            _tickTimer.Start();
        }

        protected override bool ShowWithoutActivation
        {
            get { return true; }
        }

        protected override CreateParams CreateParams
        {
            get
            {
                CreateParams cp = base.CreateParams;
                cp.ExStyle |= (int)(
                    Win32Native.WS_EX_TOOLWINDOW |
                    Win32Native.WS_EX_NOACTIVATE |
                    Win32Native.WS_EX_TOPMOST);
                return cp;
            }
        }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == Win32Native.WM_MOUSEACTIVATE)
            {
                m.Result = new IntPtr(Win32Native.MA_NOACTIVATE);
                return;
            }
            base.WndProc(ref m);
        }

        public bool IsPipVisible
        {
            get { return _isVisible; }
        }

        public bool IsPinned
        {
            get { return _config.Pinned; }
        }

        public TrackedWindowEntry GetSelectedWindow()
        {
            TrackedWindowEntry entry;
            if (_selectedWid > 0 && _trackedByWid.TryGetValue(_selectedWid, out entry))
            {
                return entry;
            }
            if (_windowOrder.Count > 0 && _trackedByWid.TryGetValue(_windowOrder[0], out entry))
            {
                return entry;
            }
            return null;
        }

        public TrackedWindowEntry GetWindowByWid(long wid)
        {
            TrackedWindowEntry entry;
            if (wid > 0 && _trackedByWid.TryGetValue(wid, out entry))
            {
                return entry;
            }
            return null;
        }

        public long ResolveWidForPid(int pid)
        {
            if (pid <= 0)
            {
                return 0;
            }
            for (int i = 0; i < _windowOrder.Count; i++)
            {
                TrackedWindowEntry entry;
                if (_trackedByWid.TryGetValue(_windowOrder[i], out entry) && entry.Pid == pid && entry.Wid > 0)
                {
                    return entry.Wid;
                }
            }
            return OverlayHelpers.FindLargestWindowForPid(pid);
        }

        public void RecordActivity(
            int pid,
            long wid,
            string appName,
            string title,
            string kind,
            string label,
            PointF? screenPoint,
            PointF? fromPoint,
            RectangleF? boxRect,
            bool? virtualDisplayHint,
            bool isBrowser,
            RectangleF? relRect,
            PointF? relFrom)
        {
            _lastActivityUtc = DateTime.UtcNow;
            if (wid <= 0 && pid > 0)
            {
                wid = ResolveWidForPid(pid);
            }
            if (wid <= 0)
            {
                return;
            }

            TrackedWindowEntry entry;
            if (!_trackedByWid.TryGetValue(wid, out entry))
            {
                entry = new TrackedWindowEntry();
                entry.Wid = wid;
                entry.FrameMarshaler = QueueFrameReplaceOnUi;
                _trackedByWid[wid] = entry;
                _windowOrder.Insert(0, wid);
                TrimTrackedWindows();
            }
            else
            {
                _windowOrder.Remove(wid);
                _windowOrder.Insert(0, wid);
            }

            if (pid > 0) entry.Pid = pid;
            if (!string.IsNullOrWhiteSpace(appName)) entry.AppName = appName;
            if (!string.IsNullOrWhiteSpace(title)) entry.WindowTitle = title;
            if (isBrowser) entry.IsBrowser = true;

            entry.LastActionKind = kind ?? string.Empty;
            entry.LastActionLabel = OverlayHelpers.TruncateText(label ?? string.Empty, 15);
            entry.LastActionUtc = _lastActivityUtc;

            IntPtr hWnd = new IntPtr(wid);
            Win32Native.RECT winRect;
            if (Win32Native.IsWindow(hWnd) && Win32Native.GetWindowRect(hWnd, out winRect) && winRect.Width > 0 && winRect.Height > 0)
            {
                entry.WindowBounds = winRect;
                entry.IsVirtualDisplay = !OverlayHelpers.IntersectsAnyPhysicalMonitor(winRect);
            }
            else if (virtualDisplayHint.HasValue)
            {
                entry.IsVirtualDisplay = virtualDisplayHint.Value;
            }

            if (entry.IsVirtualDisplay)
            {
                entry.WasVirtualDisplay = true;
                entry.IsRecalled = false;
            }

            UpdateNormalizedCoords(entry, screenPoint, fromPoint, boxRect, relRect, relFrom);

            if (_config.AutoFollow || _selectedWid == 0 || !_trackedByWid.ContainsKey(_selectedWid))
            {
                _selectedWid = wid;
            }

            bool isBgOrOffscreen = IsBackgroundOrOffscreen(hWnd, entry);
            if (_config.Mode == "always" ||
                (_config.Mode == "auto" && !_userDismissed && isBgOrOffscreen))
            {
                ShowPip(false);
            }

            if (_isVisible)
            {
                UpdatePanelGeometry();
                _capturer.TryScheduleCapture(entry, OnFrameCapturedAsync);
                Invalidate();
            }
        }

        public Dictionary<string, object> HandlePipCommand(Dictionary<string, object> payload)
        {
            string action = "status";
            string rawAction;
            if (OverlayHelpers.TryGetString(payload, "action", out rawAction) && !string.IsNullOrWhiteSpace(rawAction))
            {
                action = rawAction.Trim().ToLowerInvariant();
            }

            bool cornerChanged;
            _config.ApplyFrom(payload, out cornerChanged);
            if (cornerChanged)
            {
                _hasCustomPosition = false;
            }

            if (action == "status" || action == "config")
            {
                if (_isVisible)
                {
                    UpdatePanelGeometry();
                    Invalidate();
                }
            }
            else if (action == "show" || action == "on")
            {
                if (_config.Mode == "off") _config.Mode = "auto";
                ShowPip(true);
            }
            else if (action == "hide" || action == "off")
            {
                if (action == "off") _config.Mode = "off";
                HidePip(true);
            }
            else if (action == "toggle")
            {
                if (_isVisible)
                {
                    HidePip(true);
                }
                else
                {
                    if (_config.Mode == "off") _config.Mode = "auto";
                    ShowPip(true);
                }
            }
            else if (action == "grid")
            {
                _config.Layout = "grid";
                if (_config.Mode == "off") _config.Mode = "auto";
                ShowPip(true);
            }
            else if (action == "focus")
            {
                _config.Layout = "focus";
                if (_config.Mode == "off") _config.Mode = "auto";
                ShowPip(true);
            }
            else if (action == "pin")
            {
                _config.Pinned = true;
                ShowPip(true);
            }
            else if (action == "unpin")
            {
                _config.Pinned = false;
                Invalidate();
            }
            else if (action == "select")
            {
                long wid;
                if (OverlayHelpers.TryGetLong(payload, "wid", out wid) && _trackedByWid.ContainsKey(wid))
                {
                    _selectedWid = wid;
                    _config.AutoFollow = false;
                    if (_config.Mode == "off") _config.Mode = "auto";
                    ShowPip(true);
                    _capturer.TryScheduleCapture(_trackedByWid[wid], OnFrameCapturedAsync);
                }
            }
            else if (action == "remove")
            {
                long wid;
                if (OverlayHelpers.TryGetLong(payload, "wid", out wid))
                {
                    RemoveWindow(wid);
                }
            }
            else if (action == "remove_pid")
            {
                int pid;
                if (OverlayHelpers.TryGetInt(payload, "pid", out pid) && pid > 0)
                {
                    RemoveWindowsByPid(pid);
                }
            }
            else if (action == "clear")
            {
                ClearAllWindows();
            }
            else if (action == "register")
            {
                int pid = 0;
                long wid = 0;
                string app;
                string title;
                string label;
                bool isVirt = false;
                bool isBrowser = false;
                OverlayHelpers.TryGetInt(payload, "pid", out pid);
                OverlayHelpers.TryGetLong(payload, "wid", out wid);
                OverlayHelpers.TryGetString(payload, "app", out app);
                OverlayHelpers.TryGetString(payload, "title", out title);
                if (!OverlayHelpers.TryGetString(payload, "label", out label) || string.IsNullOrWhiteSpace(label))
                {
                    label = "受控界面";
                }
                OverlayHelpers.TryGetBool(payload, "virtualDisplay", out isVirt);
                OverlayHelpers.TryGetBool(payload, "browser", out isBrowser);
                RecordActivity(pid, wid, app, title, "inspect", label, null, null, null, isVirt, isBrowser, null, null);
            }
            else if (action == "release")
            {
                int pid;
                if (OverlayHelpers.TryGetInt(payload, "pid", out pid) && pid > 0)
                {
                    RemoveWindowsByPid(pid);
                }
            }
            else if (action == "recalled")
            {
                int pid = 0;
                long wid = 0;
                OverlayHelpers.TryGetInt(payload, "pid", out pid);
                OverlayHelpers.TryGetLong(payload, "wid", out wid);
                MarkRecalled(pid, wid, true);
            }
            else if (action == "bring_to_main")
            {
                long reqWid = 0;
                OverlayHelpers.TryGetLong(payload, "wid", out reqWid);
                TrackedWindowEntry target = (reqWid > 0 ? GetWindowByWid(reqWid) : null) ?? GetSelectedWindow();
                if (target != null)
                {
                    InvokeQuietWinRecall(target);
                }
            }
            else if (action == "send_to_virtual")
            {
                long reqWid = 0;
                OverlayHelpers.TryGetLong(payload, "wid", out reqWid);
                TrackedWindowEntry target = (reqWid > 0 ? GetWindowByWid(reqWid) : null) ?? GetSelectedWindow();
                if (target != null)
                {
                    InvokeQuietWinPark(target);
                }
            }
            else
            {
                Dictionary<string, object> err = new Dictionary<string, object>();
                err["ok"] = false;
                err["error"] = "unknown pip action: " + action;
                return err;
            }

            return BuildStatusDictionary();
        }

        public void ShowPip(bool explicitUserOrIpc)
        {
            if (explicitUserOrIpc)
            {
                _userDismissed = false;
                _lastActivityUtc = DateTime.UtcNow;
            }

            if (_config.Mode == "off")
            {
                return;
            }

            if (!IsHandleCreated)
            {
                CreateHandle();
            }

            UpdatePanelGeometry();

            if (!_isVisible)
            {
                _isVisible = true;
                Win32Native.SetWindowPos(
                    Handle,
                    Win32Native.HWND_TOPMOST,
                    Left,
                    Top,
                    Width,
                    Height,
                    Win32Native.SWP_NOACTIVATE | Win32Native.SWP_SHOWWINDOW);
                if (_onVisibilityChanged != null)
                {
                    _onVisibilityChanged(true);
                }
            }

            DispatchCaptures(true);
            Invalidate();
        }

        public void HidePip(bool markUserDismissed)
        {
            if (markUserDismissed)
            {
                _userDismissed = true;
            }
            if (_isVisible)
            {
                _isVisible = false;
                if (IsHandleCreated)
                {
                    Win32Native.ShowWindowAsync(Handle, Win32Native.SW_HIDE);
                }
                if (_onVisibilityChanged != null)
                {
                    _onVisibilityChanged(false);
                }
            }
        }

        public Dictionary<string, object> BuildStatusDictionary()
        {
            List<Dictionary<string, object>> wins = new List<Dictionary<string, object>>();
            for (int i = 0; i < _windowOrder.Count; i++)
            {
                TrackedWindowEntry e;
                if (_trackedByWid.TryGetValue(_windowOrder[i], out e))
                {
                    wins.Add(e.ToDictionary(_selectedWid));
                }
            }

            Dictionary<string, object> dict = new Dictionary<string, object>();
            dict["ok"] = true;
            dict["visible"] = _isVisible;
            dict["mode"] = _config.Mode;
            dict["layout"] = _config.Layout;
            dict["effectiveLayout"] = EffectiveIsGrid() ? "grid" : "focus";
            dict["size"] = _config.SizePreset;
            dict["corner"] = _config.Corner;
            dict["fps"] = _config.Fps;
            dict["idleTimeout"] = _config.IdleTimeout;
            dict["pinned"] = _config.Pinned;
            dict["autoFollow"] = _config.AutoFollow;
            dict["userDismissed"] = _userDismissed;
            dict["selectedWid"] = _selectedWid;
            dict["windowCount"] = _windowOrder.Count;
            dict["windows"] = wins;
            return dict;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
            _buttons.Clear();

            Rectangle fullRect = new Rectangle(0, 0, Width - 1, Height - 1);
            using (GraphicsPath bgPath = CreateRoundedRect(fullRect, 12f))
            {
                using (Brush bgBrush = new SolidBrush(Color.FromArgb(20, 24, 32)))
                {
                    g.FillPath(bgBrush, bgPath);
                }
                using (Pen borderPen = new Pen(Color.FromArgb(58, 68, 86), 1.2f))
                {
                    g.DrawPath(borderPen, bgPath);
                }
            }

            DrawTopBar(g);

            bool isGrid = EffectiveIsGrid();
            int topOffset = 38;
            int bottomOffset = 40;
            int tabOffset = (!isGrid && _windowOrder.Count > 1) ? 28 : 0;

            if (isGrid)
            {
                DrawGridCards(g, topOffset);
            }
            else
            {
                DrawSingleCard(g, topOffset);
                if (tabOffset > 0)
                {
                    DrawWindowTabs(g, Height - bottomOffset - tabOffset);
                }
            }

            DrawBottomBar(g, Height - bottomOffset);
        }

        private void DrawTopBar(Graphics g)
        {
            string title = _windowOrder.Count > 0
                ? string.Format("实况预览 ({0})", _windowOrder.Count)
                : "实况预览";
            using (Font titleFont = new Font("Microsoft YaHei UI", 9.5f, FontStyle.Bold, GraphicsUnit.Point))
            using (Brush titleBrush = new SolidBrush(Color.FromArgb(238, 242, 248)))
            {
                g.DrawString(title, titleFont, titleBrush, 12f, 10f);
            }

            float btnW = 66f;
            float btnH = 24f;
            float y = 7f;
            float gap = 6f;
            float right = Width - 10f;

            RectangleF closeRect = new RectangleF(right - btnW, y, btnW, btnH);
            RectangleF pinRect = new RectangleF(closeRect.Left - gap - btnW, y, btnW, btnH);
            RectangleF layoutRect = new RectangleF(pinRect.Left - gap - btnW, y, btnW, btnH);

            DrawPipButton(g, layoutRect, EffectiveIsGrid() ? "切回单窗" : "切换网格", "toggle_layout", 0, false);
            DrawPipButton(g, pinRect, _config.Pinned ? "取消固定" : "固定小窗", "toggle_pin", 0, _config.Pinned);
            DrawPipButton(g, closeRect, "收起小窗", "hide_pip", 0, false);
        }

        private void DrawSingleCard(Graphics g, int topY)
        {
            int pad = 10;
            int cardW = Width - pad * 2;
            int tabH = (_windowOrder.Count > 1) ? 28 : 0;
            int cardH = Math.Max(120, Height - topY - 40 - tabH - 6);
            RectangleF cardRect = new RectangleF(pad, topY, cardW, cardH);

            TrackedWindowEntry selected = GetSelectedWindow();
            DrawWindowCard(g, cardRect, selected, true);
        }

        private void DrawGridCards(Graphics g, int topY)
        {
            int pad = 10;
            int gap = 8;
            int cols = 2;
            int cardW = (Width - pad * 2 - gap) / cols;
            int cardH = 162;

            int count = Math.Min(4, _windowOrder.Count);
            if (count == 0)
            {
                RectangleF emptyRect = new RectangleF(pad, topY, Width - pad * 2, 162);
                DrawWindowCard(g, emptyRect, null, false);
                return;
            }

            for (int i = 0; i < count; i++)
            {
                TrackedWindowEntry entry;
                if (!_trackedByWid.TryGetValue(_windowOrder[i], out entry))
                {
                    continue;
                }
                int row = i / cols;
                int col = i % cols;
                float x = pad + col * (cardW + gap);
                float y = topY + row * (cardH + gap);
                RectangleF cardRect = new RectangleF(x, y, cardW, cardH);
                DrawWindowCard(g, cardRect, entry, entry.Wid == _selectedWid);
            }
        }

        private void DrawWindowCard(Graphics g, RectangleF cardRect, TrackedWindowEntry entry, bool isSelected)
        {
            using (GraphicsPath cardPath = CreateRoundedRect(cardRect, 8f))
            {
                using (Brush cardBg = new SolidBrush(Color.FromArgb(14, 17, 24)))
                {
                    g.FillPath(cardBg, cardPath);
                }
                Color borderCol = isSelected ? _cursorConfig.GetAccentColor() : Color.FromArgb(52, 60, 76);
                using (Pen cardBorder = new Pen(borderCol, isSelected ? 1.5f : 1f))
                {
                    g.DrawPath(cardBorder, cardPath);
                }
            }

            if (entry == null)
            {
                DrawCenteredHint(g, cardRect, "暂无预览窗口");
                return;
            }

            _buttons.Add(new ButtonHit { Rect = cardRect, ActionId = "select_card", TargetWid = entry.Wid });

            RectangleF headerRect = new RectangleF(cardRect.X + 8f, cardRect.Y + 4f, cardRect.Width - 16f, 20f);
            string appLabel = string.IsNullOrWhiteSpace(entry.AppName) ? "目标窗口" : entry.AppName;
            string actionLabel = OverlayHelpers.FormatUserActionLabel(entry.LastActionLabel, entry.LastActionKind);
            if (!string.IsNullOrWhiteSpace(actionLabel))
            {
                appLabel = appLabel + " · " + actionLabel;
            }
            appLabel = OverlayHelpers.TruncateText(appLabel, 24);

            using (Font hdrFont = new Font("Microsoft YaHei UI", 8.5f, FontStyle.Regular, GraphicsUnit.Point))
            using (Brush hdrBrush = new SolidBrush(Color.FromArgb(200, 210, 224)))
            using (StringFormat sf = new StringFormat())
            {
                sf.LineAlignment = StringAlignment.Center;
                sf.Trimming = StringTrimming.EllipsisCharacter;
                sf.FormatFlags = StringFormatFlags.NoWrap;
                g.DrawString(appLabel, hdrFont, hdrBrush, headerRect, sf);
            }

            RectangleF frameArea = new RectangleF(
                cardRect.X + 4f,
                cardRect.Y + 26f,
                cardRect.Width - 8f,
                cardRect.Height - 30f);

            if (entry.LastFrame != null && !entry.IsBlackSurface && entry.LastFrame.Width > 1 && entry.LastFrame.Height > 1)
            {
                RectangleF fit = ComputeAspectFitRect(frameArea, entry.LastFrame.Width, entry.LastFrame.Height);
                g.DrawImage(entry.LastFrame, fit);
                DrawMiniCursorOverlay(g, fit, entry);
            }
            else
            {
                string hint = string.IsNullOrWhiteSpace(entry.StatusHint) ? "正在获取窗口画面" : entry.StatusHint;
                DrawCenteredHint(g, frameArea, OverlayHelpers.TruncateText(hint, 15));
            }
        }

        private void DrawMiniCursorOverlay(Graphics g, RectangleF fit, TrackedWindowEntry entry)
        {
            Color accent = _cursorConfig.GetAccentColor();

            if (entry.HasNormRect)
            {
                RectangleF box = new RectangleF(
                    fit.X + entry.NormRect.X * fit.Width,
                    fit.Y + entry.NormRect.Y * fit.Height,
                    Math.Max(6f, entry.NormRect.Width * fit.Width),
                    Math.Max(6f, entry.NormRect.Height * fit.Height));
                using (Pen boxPen = new Pen(Color.FromArgb(210, accent), 1.5f))
                {
                    g.DrawRectangle(boxPen, box.X, box.Y, box.Width, box.Height);
                }
            }

            if (entry.HasNormPoint)
            {
                PointF pt = new PointF(
                    fit.X + (float)entry.NormX * fit.Width,
                    fit.Y + (float)entry.NormY * fit.Height);

                if (entry.LastActionKind == "drag" && entry.HasNormFromPoint)
                {
                    PointF fromPt = new PointF(
                        fit.X + (float)entry.NormFromX * fit.Width,
                        fit.Y + (float)entry.NormFromY * fit.Height);
                    using (Pen dashPen = new Pen(Color.FromArgb(200, accent), 1.5f))
                    {
                        dashPen.DashStyle = DashStyle.Dash;
                        g.DrawLine(dashPen, fromPt, pt);
                    }
                }

                double age = (DateTime.UtcNow - entry.LastActionUtc).TotalSeconds;
                if (age < 0.6 && (entry.LastActionKind == "click" || entry.LastActionKind == "double_click"))
                {
                    float radius = 4f + (float)(age / 0.6) * 10f;
                    using (Pen ripple = new Pen(Color.FromArgb(200, accent), 1.5f))
                    {
                        g.DrawEllipse(ripple, pt.X - radius, pt.Y - radius, radius * 2f, radius * 2f);
                    }
                }

                PointF[] miniArrow = new PointF[]
                {
                    pt,
                    new PointF(pt.X, pt.Y + 11f),
                    new PointF(pt.X + 3.5f, pt.Y + 8.5f),
                    new PointF(pt.X + 7.5f, pt.Y + 8.5f)
                };
                using (Brush b = new SolidBrush(accent))
                using (Pen p = new Pen(Color.White, 1.1f))
                {
                    g.FillPolygon(b, miniArrow);
                    g.DrawPolygon(p, miniArrow);
                }
            }
        }

        private void DrawWindowTabs(Graphics g, int y)
        {
            float x = 10f;
            float tabH = 22f;
            int maxTabs = Math.Min(4, _windowOrder.Count);
            float availW = Width - 20f;
            float tabW = Math.Min(110f, (availW - (maxTabs - 1) * 6f) / maxTabs);

            for (int i = 0; i < maxTabs; i++)
            {
                TrackedWindowEntry entry;
                if (!_trackedByWid.TryGetValue(_windowOrder[i], out entry))
                {
                    continue;
                }
                RectangleF tabRect = new RectangleF(x, y + 3f, tabW, tabH);
                string label = OverlayHelpers.TruncateText(string.IsNullOrWhiteSpace(entry.AppName) ? "窗口" : entry.AppName, 8);
                DrawPipButton(g, tabRect, label, "select_tab", entry.Wid, entry.Wid == _selectedWid);
                x += tabW + 6f;
            }
        }

        private void DrawBottomBar(Graphics g, int y)
        {
            TrackedWindowEntry selected = GetSelectedWindow();
            if (selected == null)
            {
                return;
            }

            float btnW = 74f;
            float btnH = 26f;
            float btnY = y + 6f;
            float right = Width - 10f;
            float gap = 6f;

            RectangleF locateRect = new RectangleF(right - btnW, btnY, btnW, btnH);
            DrawPipButton(g, locateRect, "定位窗口", "locate_window", selected.Wid, false);

            if (selected.IsVirtualDisplay && !selected.IsRecalled)
            {
                RectangleF recallRect = new RectangleF(locateRect.Left - gap - btnW, btnY, btnW, btnH);
                DrawPipButton(g, recallRect, "拉回主屏", "recall_window", selected.Wid, true);
            }
            else if (selected.WasVirtualDisplay || selected.IsRecalled)
            {
                RectangleF parkRect = new RectangleF(locateRect.Left - gap - btnW, btnY, btnW, btnH);
                DrawPipButton(g, parkRect, "移回沙盒", "park_window", selected.Wid, false);
            }
        }

        private void DrawPipButton(Graphics g, RectangleF rect, string text, string actionId, long wid, bool active)
        {
            string hitKey = actionId + ":" + wid.ToString();
            bool hovered = (_hoverButtonId == hitKey);
            Color bg = active
                ? _cursorConfig.GetAccentColor()
                : (hovered ? Color.FromArgb(62, 74, 94) : Color.FromArgb(42, 50, 66));

            using (GraphicsPath path = CreateRoundedRect(rect, 6f))
            using (Brush fill = new SolidBrush(bg))
            {
                g.FillPath(fill, path);
            }

            using (Font f = new Font("Microsoft YaHei UI", 8.2f, FontStyle.Bold, GraphicsUnit.Point))
            using (Brush textBrush = new SolidBrush(Color.White))
            using (StringFormat sf = new StringFormat())
            {
                sf.Alignment = StringAlignment.Center;
                sf.LineAlignment = StringAlignment.Center;
                sf.FormatFlags = StringFormatFlags.NoWrap;
                g.DrawString(text, f, textBrush, rect, sf);
            }

            _buttons.Add(new ButtonHit { Rect = rect, ActionId = actionId, TargetWid = wid });
        }

        private static void DrawCenteredHint(Graphics g, RectangleF rect, string text)
        {
            using (Font f = new Font("Microsoft YaHei UI", 9f, FontStyle.Regular, GraphicsUnit.Point))
            using (Brush b = new SolidBrush(Color.FromArgb(156, 168, 188)))
            using (StringFormat sf = new StringFormat())
            {
                sf.Alignment = StringAlignment.Center;
                sf.LineAlignment = StringAlignment.Center;
                g.DrawString(text, f, b, rect, sf);
            }
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            base.OnMouseDown(e);
            if (e.Button != MouseButtons.Left)
            {
                return;
            }

            ButtonHit hit = HitTest(e.Location);
            if (hit != null && hit.ActionId != "select_card")
            {
                ExecuteButtonAction(hit);
                return;
            }

            if (e.Y <= 38)
            {
                _dragging = true;
                _dragStartScreen = Control.MousePosition;
                _dragStartForm = Location;
                Capture = true;
                return;
            }

            if (hit != null && hit.ActionId == "select_card")
            {
                ExecuteButtonAction(hit);
            }
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            base.OnMouseMove(e);
            if (_dragging)
            {
                Point cur = Control.MousePosition;
                int dx = cur.X - _dragStartScreen.X;
                int dy = cur.Y - _dragStartScreen.Y;
                _customLocation = new Point(_dragStartForm.X + dx, _dragStartForm.Y + dy);
                _hasCustomPosition = true;
                Location = _customLocation;
                return;
            }

            ButtonHit hit = HitTest(e.Location);
            string nextId = (hit != null) ? (hit.ActionId + ":" + hit.TargetWid.ToString()) : string.Empty;
            if (nextId != _hoverButtonId)
            {
                _hoverButtonId = nextId;
                Cursor = (hit != null) ? Cursors.Hand : Cursors.Default;
                Invalidate();
            }
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            base.OnMouseUp(e);
            if (_dragging)
            {
                _dragging = false;
                Capture = false;
            }
        }

        private ButtonHit HitTest(Point pt)
        {
            for (int i = _buttons.Count - 1; i >= 0; i--)
            {
                if (_buttons[i].Rect.Contains(pt))
                {
                    return _buttons[i];
                }
            }
            return null;
        }

        private void ExecuteButtonAction(ButtonHit hit)
        {
            if (hit.ActionId == "toggle_layout")
            {
                _config.Layout = EffectiveIsGrid() ? "focus" : "grid";
                UpdatePanelGeometry();
                Invalidate();
            }
            else if (hit.ActionId == "toggle_pin")
            {
                _config.Pinned = !_config.Pinned;
                Invalidate();
            }
            else if (hit.ActionId == "hide_pip")
            {
                HidePip(true);
            }
            else if (hit.ActionId == "select_tab" || hit.ActionId == "select_card")
            {
                if (hit.TargetWid > 0 && _trackedByWid.ContainsKey(hit.TargetWid))
                {
                    _selectedWid = hit.TargetWid;
                    _config.AutoFollow = false;
                    _capturer.TryScheduleCapture(_trackedByWid[hit.TargetWid], OnFrameCapturedAsync);
                    Invalidate();
                }
            }
            else if (hit.ActionId == "locate_window")
            {
                TrackedWindowEntry target = GetWindowByWid(hit.TargetWid) ?? GetSelectedWindow();
                if (target != null && _onLocateWindow != null)
                {
                    _onLocateWindow(target);
                }
            }
            else if (hit.ActionId == "recall_window")
            {
                TrackedWindowEntry target = GetWindowByWid(hit.TargetWid) ?? GetSelectedWindow();
                if (target != null)
                {
                    InvokeQuietWinRecall(target);
                }
            }
            else if (hit.ActionId == "park_window")
            {
                TrackedWindowEntry target = GetWindowByWid(hit.TargetWid) ?? GetSelectedWindow();
                if (target != null)
                {
                    InvokeQuietWinPark(target);
                }
            }
        }

        private void OnTimerTick(object sender, EventArgs e)
        {
            if (!_isVisible)
            {
                return;
            }

            if (_config.Mode == "auto" && ShouldAutoHideForIdle())
            {
                HidePip(false);
                return;
            }

            double intervalMs = 1000.0 / Math.Max(0.5, _config.Fps);
            if ((DateTime.UtcNow - _lastCaptureDispatchUtc).TotalMilliseconds >= intervalMs)
            {
                DispatchCaptures(false);
            }
        }

        private bool ShouldAutoHideForIdle()
        {
            if (_config.Pinned)
            {
                return false;
            }

            string r;
            string s;
            if (IpcPaths.IsAbortActive(out r, out s))
            {
                return false;
            }

            Win32Native.POINT cursorPt;
            if (Win32Native.GetCursorPos(out cursorPt))
            {
                if (Bounds.Contains(cursorPt.X, cursorPt.Y))
                {
                    return false;
                }
            }

            return (DateTime.UtcNow - _lastActivityUtc).TotalSeconds > _config.IdleTimeout;
        }

        private void DispatchCaptures(bool force)
        {
            if (!_isVisible)
            {
                return;
            }
            _lastCaptureDispatchUtc = DateTime.UtcNow;

            if (EffectiveIsGrid())
            {
                int count = Math.Min(4, _windowOrder.Count);
                for (int i = 0; i < count; i++)
                {
                    TrackedWindowEntry entry;
                    if (_trackedByWid.TryGetValue(_windowOrder[i], out entry))
                    {
                        _capturer.TryScheduleCapture(entry, OnFrameCapturedAsync);
                    }
                }
            }
            else
            {
                TrackedWindowEntry selected = GetSelectedWindow();
                if (selected != null)
                {
                    _capturer.TryScheduleCapture(selected, OnFrameCapturedAsync);
                }
            }
        }

        private void QueueFrameReplaceOnUi(TrackedWindowEntry entry, Bitmap nextFrame, bool isBlack)
        {
            if (entry == null || IsDisposed || !IsHandleCreated)
            {
                if (nextFrame != null)
                {
                    nextFrame.Dispose();
                }
                return;
            }
            if (!InvokeRequired)
            {
                ApplyFrameReplaceOnUi(entry, nextFrame, isBlack);
                return;
            }
            try
            {
                BeginInvoke((MethodInvoker)delegate
                {
                    ApplyFrameReplaceOnUi(entry, nextFrame, isBlack);
                });
            }
            catch (ObjectDisposedException)
            {
                if (nextFrame != null)
                {
                    nextFrame.Dispose();
                }
            }
            catch (InvalidOperationException)
            {
                if (nextFrame != null)
                {
                    nextFrame.Dispose();
                }
            }
        }

        private void ApplyFrameReplaceOnUi(TrackedWindowEntry entry, Bitmap nextFrame, bool isBlack)
        {
            TrackedWindowEntry current;
            if (IsDisposed ||
                !_trackedByWid.TryGetValue(entry.Wid, out current) ||
                !object.ReferenceEquals(current, entry))
            {
                if (nextFrame != null)
                {
                    nextFrame.Dispose();
                }
                return;
            }
            entry.ReplaceFrameOnUi(nextFrame, isBlack);
            if (_isVisible)
            {
                Invalidate();
            }
        }

        private void OnFrameCapturedAsync()
        {
            if (!IsHandleCreated || IsDisposed)
            {
                return;
            }
            try
            {
                BeginInvoke((MethodInvoker)delegate
                {
                    if (_isVisible && !IsDisposed)
                    {
                        Invalidate();
                    }
                });
            }
            catch (ObjectDisposedException)
            {
            }
            catch (InvalidOperationException)
            {
            }
        }

        private void UpdatePanelGeometry()
        {
            bool isGrid = EffectiveIsGrid();
            int width;
            int height;

            if (isGrid)
            {
                int count = Math.Max(1, Math.Min(4, _windowOrder.Count));
                int rows = (count + 1) / 2;
                width = 10 * 2 + 260 * 2 + 8;
                height = 38 + rows * 162 + (rows - 1) * 8 + 40 + 6;
            }
            else
            {
                width = _config.GetSingleCardWidth() + 20;
                int cardH = (int)Math.Round(_config.GetSingleCardWidth() * 0.62);
                int tabH = (_windowOrder.Count > 1) ? 28 : 0;
                height = 38 + cardH + tabH + 40 + 6;
            }

            Point loc = _hasCustomPosition ? _customLocation : ComputeCornerLocation(width, height);
            Size = new Size(width, height);
            Location = loc;
            ApplyRoundedRegion();
        }

        private Point ComputeCornerLocation(int width, int height)
        {
            Win32Native.RECT work = OverlayHelpers.GetPrimaryWorkArea();
            int margin = 16;

            int x = work.Right - width - margin;
            int y = work.Bottom - height - margin;

            if (_config.Corner == "bottom_left")
            {
                x = work.Left + margin;
                y = work.Bottom - height - margin;
            }
            else if (_config.Corner == "top_right")
            {
                x = work.Right - width - margin;
                y = work.Top + margin;
            }
            else if (_config.Corner == "top_left")
            {
                x = work.Left + margin;
                y = work.Top + margin;
            }

            return new Point(x, y);
        }

        private void ApplyRoundedRegion()
        {
            using (GraphicsPath path = CreateRoundedRect(new RectangleF(0, 0, Width, Height), 12f))
            {
                Region old = Region;
                Region = new Region(path);
                if (old != null)
                {
                    old.Dispose();
                }
            }
        }

        private bool EffectiveIsGrid()
        {
            if (_config.Layout == "grid")
            {
                return true;
            }
            return false;
        }

        private static bool IsBackgroundOrOffscreen(IntPtr hWnd, TrackedWindowEntry entry)
        {
            if (entry.IsVirtualDisplay)
            {
                return true;
            }
            if (hWnd == IntPtr.Zero || !Win32Native.IsWindow(hWnd))
            {
                return entry.IsVirtualDisplay;
            }
            if (Win32Native.IsIconic(hWnd))
            {
                return true;
            }
            return Win32Native.GetForegroundWindow() != hWnd;
        }

        private static void UpdateNormalizedCoords(
            TrackedWindowEntry entry,
            PointF? screenPoint,
            PointF? fromPoint,
            RectangleF? boxRect,
            RectangleF? relRect,
            PointF? relFrom)
        {
            if (relRect.HasValue && relRect.Value.Width > 0 && relRect.Value.Height > 0)
            {
                float rx = (float)Clamp01(relRect.Value.X);
                float ry = (float)Clamp01(relRect.Value.Y);
                float rw = (float)Clamp01(relRect.Value.Width);
                float rh = (float)Clamp01(relRect.Value.Height);
                entry.NormRect = new RectangleF(rx, ry, rw, rh);
                entry.HasNormRect = true;
                if (!screenPoint.HasValue)
                {
                    entry.NormX = Clamp01(rx + rw * 0.5);
                    entry.NormY = Clamp01(ry + rh * 0.5);
                    entry.HasNormPoint = true;
                }
            }

            if (relFrom.HasValue)
            {
                entry.NormFromX = Clamp01(relFrom.Value.X);
                entry.NormFromY = Clamp01(relFrom.Value.Y);
                entry.HasNormFromPoint = true;
            }

            Win32Native.RECT r = entry.WindowBounds;
            if (r.Width <= 0 || r.Height <= 0)
            {
                return;
            }

            if (screenPoint.HasValue)
            {
                entry.NormX = Clamp01((screenPoint.Value.X - r.Left) / (double)r.Width);
                entry.NormY = Clamp01((screenPoint.Value.Y - r.Top) / (double)r.Height);
                entry.HasNormPoint = true;
            }
            if (fromPoint.HasValue)
            {
                entry.NormFromX = Clamp01((fromPoint.Value.X - r.Left) / (double)r.Width);
                entry.NormFromY = Clamp01((fromPoint.Value.Y - r.Top) / (double)r.Height);
                entry.HasNormFromPoint = true;
            }
            else if (!relFrom.HasValue)
            {
                entry.HasNormFromPoint = false;
            }

            if (boxRect.HasValue && boxRect.Value.Width > 0 && boxRect.Value.Height > 0)
            {
                float nx = (float)Clamp01((boxRect.Value.X - r.Left) / (double)r.Width);
                float ny = (float)Clamp01((boxRect.Value.Y - r.Top) / (double)r.Height);
                float nw = (float)Clamp01(boxRect.Value.Width / (double)r.Width);
                float nh = (float)Clamp01(boxRect.Value.Height / (double)r.Height);
                entry.NormRect = new RectangleF(nx, ny, nw, nh);
                entry.HasNormRect = true;
            }
        }

        private void TrimTrackedWindows()
        {
            while (_windowOrder.Count > _config.MaxTrackedWindows)
            {
                int lastIdx = _windowOrder.Count - 1;
                long removedWid = _windowOrder[lastIdx];
                _windowOrder.RemoveAt(lastIdx);
                TrackedWindowEntry entry;
                if (_trackedByWid.TryGetValue(removedWid, out entry))
                {
                    entry.DisposeFrame();
                    _trackedByWid.Remove(removedWid);
                }
            }
        }

        private void RemoveWindow(long wid)
        {
            _windowOrder.Remove(wid);
            TrackedWindowEntry entry;
            if (_trackedByWid.TryGetValue(wid, out entry))
            {
                entry.DisposeFrame();
                _trackedByWid.Remove(wid);
            }
            if (_selectedWid == wid)
            {
                _selectedWid = _windowOrder.Count > 0 ? _windowOrder[0] : 0;
            }
            if (_isVisible)
            {
                UpdatePanelGeometry();
                Invalidate();
            }
        }

        private void RemoveWindowsByPid(int pid)
        {
            List<long> toRemove = new List<long>();
            for (int i = 0; i < _windowOrder.Count; i++)
            {
                TrackedWindowEntry entry;
                if (_trackedByWid.TryGetValue(_windowOrder[i], out entry) && entry.Pid == pid)
                {
                    toRemove.Add(_windowOrder[i]);
                }
            }
            for (int i = 0; i < toRemove.Count; i++)
            {
                RemoveWindow(toRemove[i]);
            }
        }

        private void ClearAllWindows()
        {
            foreach (TrackedWindowEntry entry in _trackedByWid.Values)
            {
                entry.DisposeFrame();
            }
            _trackedByWid.Clear();
            _windowOrder.Clear();
            _selectedWid = 0;
            HidePip(false);
        }

        private void MarkRecalled(int pid, long wid, bool recalled)
        {
            foreach (TrackedWindowEntry entry in _trackedByWid.Values)
            {
                if ((wid > 0 && entry.Wid == wid) || (pid > 0 && entry.Pid == pid))
                {
                    entry.IsRecalled = recalled;
                    entry.IsVirtualDisplay = !recalled;
                }
            }
            if (_isVisible)
            {
                Invalidate();
            }
        }

        private void InvokeQuietWinRecall(TrackedWindowEntry entry)
        {
            string arg = entry.Wid > 0 ? ("recall wid:" + entry.Wid.ToString()) : ("recall " + entry.Pid.ToString());
            RunQuietWinAsync(arg, delegate
            {
                entry.IsRecalled = true;
                entry.IsVirtualDisplay = false;
                OnFrameCapturedAsync();
            });
        }

        private void InvokeQuietWinPark(TrackedWindowEntry entry)
        {
            string target = entry.Pid > 0 ? entry.Pid.ToString() : ("wid:" + entry.Wid.ToString());
            RunQuietWinAsync("park " + target, delegate
            {
                entry.IsRecalled = false;
                entry.IsVirtualDisplay = true;
                OnFrameCapturedAsync();
            });
        }

        private static void RunQuietWinAsync(string arguments, Action onComplete)
        {
            string exe = CursorPipeClient.ResolveSiblingBinary("quietwin.exe");
            if (string.IsNullOrEmpty(exe))
            {
                return;
            }

            ThreadPool.QueueUserWorkItem(delegate
            {
                try
                {
                    ProcessStartInfo psi = new ProcessStartInfo();
                    psi.FileName = exe;
                    psi.Arguments = arguments;
                    psi.UseShellExecute = false;
                    psi.CreateNoWindow = true;
                    using (Process proc = Process.Start(psi))
                    {
                        if (proc != null)
                        {
                            proc.WaitForExit(4000);
                        }
                    }
                    if (onComplete != null)
                    {
                        onComplete();
                    }
                }
                catch (Exception)
                {
                }
            });
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _tickTimer.Stop();
                _tickTimer.Dispose();
                foreach (TrackedWindowEntry entry in _trackedByWid.Values)
                {
                    entry.DisposeFrame();
                }
            }
            base.Dispose(disposing);
        }

        private static RectangleF ComputeAspectFitRect(RectangleF container, int imgW, int imgH)
        {
            float scale = Math.Min(container.Width / imgW, container.Height / imgH);
            float w = imgW * scale;
            float h = imgH * scale;
            float x = container.X + (container.Width - w) * 0.5f;
            float y = container.Y + (container.Height - h) * 0.5f;
            return new RectangleF(x, y, w, h);
        }

        private static double Clamp01(double value)
        {
            if (value < 0) return 0;
            if (value > 1) return 1;
            return value;
        }

        private static GraphicsPath CreateRoundedRect(RectangleF bounds, float radius)
        {
            GraphicsPath path = new GraphicsPath();
            float d = radius * 2f;
            path.AddArc(bounds.X, bounds.Y, d, d, 180, 90);
            path.AddArc(bounds.Right - d, bounds.Y, d, d, 270, 90);
            path.AddArc(bounds.Right - d, bounds.Bottom - d, d, d, 0, 90);
            path.AddArc(bounds.X, bounds.Bottom - d, d, d, 90, 90);
            path.CloseFigure();
            return path;
        }
    }
}
