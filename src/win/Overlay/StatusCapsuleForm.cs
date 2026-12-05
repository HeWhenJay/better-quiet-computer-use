using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.Windows.Forms;
using QuietComputerUse.Common;

namespace QuietComputerUse.Overlay
{
    public sealed class StatusCapsuleForm : Form
    {
        private readonly CursorConfig _config;
        private readonly Func<bool> _isCursorVisible;
        private readonly Action _onLocateWindow;
        private readonly Action _onTogglePip;
        private readonly Action _onToggleAbort;
        private readonly Timer _escTimer;

        private string _statusText;
        private bool _isAborted;
        private bool _pipVisible;
        private bool _explicitHidden;
        private DateTime _lastActivityUtc;
        private DateTime _holdUntilUtc;

        private bool _escWasDown;
        private DateTime _firstEscPressUtc;
        private int _hoverButtonIndex;

        private bool _dragging;
        private bool _dragMoved;
        private Point _dragStartScreen;
        private Point _dragStartForm;
        private bool _hasCustomPosition;
        private Point _customLocation;

        private RectangleF _btnLocateRect;
        private RectangleF _btnPipRect;
        private RectangleF _btnAbortRect;
        private RectangleF _btnHideRect;

        public StatusCapsuleForm(
            CursorConfig config,
            Func<bool> isCursorVisible,
            Action onLocateWindow,
            Action onTogglePip,
            Action onToggleAbort)
        {
            _config = config;
            _isCursorVisible = isCursorVisible;
            _onLocateWindow = onLocateWindow;
            _onTogglePip = onTogglePip;
            _onToggleAbort = onToggleAbort;

            _statusText = "等待操控指令";
            _lastActivityUtc = DateTime.MinValue;
            _holdUntilUtc = DateTime.MinValue;
            _firstEscPressUtc = DateTime.MinValue;
            _hoverButtonIndex = -1;
            _dragging = false;
            _dragMoved = false;
            _hasCustomPosition = false;
            _customLocation = Point.Empty;

            FormBorderStyle = FormBorderStyle.None;
            ShowInTaskbar = false;
            StartPosition = FormStartPosition.Manual;
            DoubleBuffered = true;
            BackColor = Color.FromArgb(24, 28, 36);
            Size = new Size(536, 42);

            _escTimer = new Timer();
            _escTimer.Interval = 30;
            _escTimer.Tick += OnEscPollTick;
            _escTimer.Start();
        }

        public bool IsCapsuleVisible
        {
            get { return IsHandleCreated && Visible; }
        }

        public bool IsExplicitHidden
        {
            get { return _explicitHidden; }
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

        public void NotifyActivity(string statusText)
        {
            _lastActivityUtc = DateTime.UtcNow;
            if (!string.IsNullOrWhiteSpace(statusText))
            {
                _statusText = OverlayHelpers.TruncateText(statusText.Trim(), 15);
            }
            if (!_config.ShowStatus || _explicitHidden)
            {
                return;
            }
            RefreshHoldDeadline(0);
            EnsureShown();
            Invalidate();
        }

        public void SetAbortState(bool aborted, string statusText)
        {
            _isAborted = aborted;
            if (!string.IsNullOrWhiteSpace(statusText))
            {
                _statusText = OverlayHelpers.TruncateText(statusText.Trim(), 15);
            }
            else if (aborted)
            {
                _statusText = "已触发紧急停止";
            }
            else
            {
                _statusText = "已恢复运行";
            }

            if (aborted)
            {
                RefreshHoldDeadline(0);
                EnsureShown();
            }
            else if (_config.ShowStatus && !_explicitHidden && Visible)
            {
                RefreshHoldDeadline(0);
                EnsureShown();
            }
            else if (Visible)
            {
                RefreshHoldDeadline(0);
            }
            Invalidate();
        }

        public void SetPipVisible(bool pipVisible)
        {
            if (_pipVisible != pipVisible)
            {
                _pipVisible = pipVisible;
                Invalidate();
            }
        }

        public void SetStatusBar(bool visible, string text, bool aborted, double holdSeconds)
        {
            _isAborted = aborted;
            if (!string.IsNullOrWhiteSpace(text))
            {
                _statusText = OverlayHelpers.TruncateText(text.Trim(), 15);
            }
            if (!visible)
            {
                _explicitHidden = true;
                HideCapsule();
            }
            else
            {
                _explicitHidden = false;
                RefreshHoldDeadline(holdSeconds);
                EnsureShown();
                Invalidate();
            }
        }

        public void DismissByUser()
        {
            _explicitHidden = true;
            _dragging = false;
            Capture = false;
            HideCapsule();
        }

        public void ResetPosition()
        {
            _hasCustomPosition = false;
            _customLocation = Point.Empty;
            if (IsCapsuleVisible)
            {
                EnsureShown();
            }
        }

        public void ApplyConfigUpdated(bool? explicitShowStatus, bool resetPosition)
        {
            if (resetPosition)
            {
                _hasCustomPosition = false;
                _customLocation = Point.Empty;
            }
            if (!_config.ShowStatus)
            {
                HideCapsule();
                return;
            }
            if (explicitShowStatus.HasValue && explicitShowStatus.Value)
            {
                _explicitHidden = false;
                RefreshHoldDeadline(0);
                EnsureShown();
                Invalidate();
                return;
            }
            if (IsCapsuleVisible)
            {
                EnsureShown();
                Invalidate();
            }
        }

        public void HideCapsule()
        {
            _dragging = false;
            if (IsHandleCreated && Capture)
            {
                Capture = false;
            }
            if (IsHandleCreated && Visible)
            {
                Hide();
            }
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;

            Rectangle bounds = new Rectangle(0, 0, Width - 1, Height - 1);
            using (GraphicsPath bgPath = CreateRoundedRect(bounds, 20f))
            {
                using (Brush bgBrush = new SolidBrush(Color.FromArgb(24, 28, 36)))
                {
                    g.FillPath(bgBrush, bgPath);
                }
                Color borderColor = _isAborted
                    ? Color.FromArgb(220, 72, 72)
                    : Color.FromArgb(62, 72, 88);
                using (Pen borderPen = new Pen(borderColor, 1.2f))
                {
                    g.DrawPath(borderPen, bgPath);
                }
            }

            Color dotColor = _isAborted
                ? Color.FromArgb(240, 82, 82)
                : _config.GetAccentColor();
            using (Brush dotBrush = new SolidBrush(dotColor))
            {
                g.FillEllipse(dotBrush, 14f, (Height - 9f) * 0.5f, 9f, 9f);
            }

            string displayStatus = OverlayHelpers.TruncateText(_statusText, 15);
            using (Font statusFont = new Font("Microsoft YaHei UI", 9.5f, FontStyle.Regular, GraphicsUnit.Point))
            using (Brush textBrush = new SolidBrush(Color.FromArgb(242, 245, 250)))
            using (StringFormat sf = new StringFormat())
            {
                RectangleF textRect = new RectangleF(29f, 0f, 188f, Height);
                sf.LineAlignment = StringAlignment.Center;
                sf.Trimming = StringTrimming.EllipsisCharacter;
                sf.FormatFlags = StringFormatFlags.NoWrap;
                g.DrawString(displayStatus, statusFont, textBrush, textRect, sf);
            }

            float btnH = 26f;
            float btnY = (Height - btnH) * 0.5f;
            float rightEdge = Width - 10f;
            float btnW = 70f;
            float gap = 6f;

            _btnHideRect = new RectangleF(rightEdge - btnW, btnY, btnW, btnH);
            _btnAbortRect = new RectangleF(_btnHideRect.Left - gap - btnW, btnY, btnW, btnH);
            _btnPipRect = new RectangleF(_btnAbortRect.Left - gap - btnW, btnY, btnW, btnH);
            _btnLocateRect = new RectangleF(_btnPipRect.Left - gap - btnW, btnY, btnW, btnH);

            DrawCapsuleButton(g, _btnLocateRect, "定位窗口", _hoverButtonIndex == 0, false, false);
            DrawCapsuleButton(g, _btnPipRect, _pipVisible ? "关画中画" : "开画中画", _hoverButtonIndex == 1, false, false);
            DrawCapsuleButton(g, _btnAbortRect, _isAborted ? "恢复运行" : "立即急停", _hoverButtonIndex == 2, !_isAborted, _isAborted);
            DrawCapsuleButton(g, _btnHideRect, "隐藏顶栏", _hoverButtonIndex == 3, false, false);
        }

        private void DrawCapsuleButton(Graphics g, RectangleF rect, string text, bool hovered, bool danger, bool success)
        {
            Color bg;
            if (danger)
            {
                bg = hovered ? Color.FromArgb(208, 62, 62) : Color.FromArgb(178, 48, 48);
            }
            else if (success)
            {
                bg = hovered ? Color.FromArgb(46, 152, 92) : Color.FromArgb(36, 128, 76);
            }
            else
            {
                bg = hovered ? Color.FromArgb(56, 66, 84) : Color.FromArgb(40, 48, 62);
            }

            using (GraphicsPath path = CreateRoundedRect(rect, 13f))
            using (Brush fill = new SolidBrush(bg))
            {
                g.FillPath(fill, path);
            }

            using (Font btnFont = new Font("Microsoft YaHei UI", 8.5f, FontStyle.Bold, GraphicsUnit.Point))
            using (Brush textBrush = new SolidBrush(Color.White))
            using (StringFormat sf = new StringFormat())
            {
                sf.Alignment = StringAlignment.Center;
                sf.LineAlignment = StringAlignment.Center;
                g.DrawString(text, btnFont, textBrush, rect, sf);
            }
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            base.OnMouseMove(e);
            if (_dragging)
            {
                Point curScreen = Control.MousePosition;
                int dx = curScreen.X - _dragStartScreen.X;
                int dy = curScreen.Y - _dragStartScreen.Y;
                if (_dragMoved || Math.Abs(dx) >= 3 || Math.Abs(dy) >= 3)
                {
                    _dragMoved = true;
                    Point rawLocation = new Point(_dragStartForm.X + dx, _dragStartForm.Y + dy);
                    Point clamped = OverlayHelpers.ClampToWorkArea(rawLocation, Size);
                    _customLocation = clamped;
                    _hasCustomPosition = true;
                    Win32Native.SetWindowPos(
                        Handle,
                        Win32Native.HWND_TOPMOST,
                        clamped.X,
                        clamped.Y,
                        Width,
                        Height,
                        Win32Native.SWP_NOACTIVATE | Win32Native.SWP_NOSIZE);
                }
                return;
            }

            int next = HitTestButton(e.Location);
            Cursor targetCursor = (next >= 0) ? Cursors.Hand : Cursors.SizeAll;
            if (Cursor != targetCursor)
            {
                Cursor = targetCursor;
            }
            if (next != _hoverButtonIndex)
            {
                _hoverButtonIndex = next;
                Invalidate();
            }
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            base.OnMouseLeave(e);
            if (_dragging)
            {
                return;
            }
            if (_hoverButtonIndex != -1)
            {
                _hoverButtonIndex = -1;
                Invalidate();
            }
            Cursor = Cursors.Default;
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            base.OnMouseDown(e);
            if (e.Button != MouseButtons.Left)
            {
                return;
            }
            int idx = HitTestButton(e.Location);
            if (idx == -1)
            {
                _dragging = true;
                _dragMoved = false;
                _dragStartScreen = Control.MousePosition;
                _dragStartForm = Location;
                Capture = true;
                Cursor = Cursors.SizeAll;
                return;
            }
            if (idx == 0 && _onLocateWindow != null)
            {
                _onLocateWindow();
            }
            else if (idx == 1 && _onTogglePip != null)
            {
                _onTogglePip();
            }
            else if (idx == 2 && _onToggleAbort != null)
            {
                _onToggleAbort();
            }
            else if (idx == 3)
            {
                DismissByUser();
            }
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            base.OnMouseUp(e);
            if (e.Button == MouseButtons.Left && _dragging)
            {
                _dragging = false;
                Capture = false;
                int next = HitTestButton(e.Location);
                _hoverButtonIndex = next;
                Cursor = (next >= 0) ? Cursors.Hand : Cursors.SizeAll;
                Invalidate();
                return;
            }
            if (e.Button == MouseButtons.Right && ClientRectangle.Contains(e.Location))
            {
                DismissByUser();
            }
        }

        protected override void OnMouseCaptureChanged(EventArgs e)
        {
            base.OnMouseCaptureChanged(e);
            if (!Capture && _dragging)
            {
                _dragging = false;
            }
        }

        private int HitTestButton(Point pt)
        {
            if (_btnLocateRect.Contains(pt)) return 0;
            if (_btnPipRect.Contains(pt)) return 1;
            if (_btnAbortRect.Contains(pt)) return 2;
            if (_btnHideRect.Contains(pt)) return 3;
            return -1;
        }

        private void RefreshHoldDeadline(double holdSeconds)
        {
            double seconds = holdSeconds > 0 ? holdSeconds : Math.Max(3.5, _config.IdleTimeout + 1.0);
            _holdUntilUtc = DateTime.UtcNow.AddSeconds(seconds);
        }

        private void EnsureShown()
        {
            Point targetLocation;
            if (_hasCustomPosition)
            {
                targetLocation = OverlayHelpers.ClampToWorkArea(_customLocation, Size);
                _customLocation = targetLocation;
            }
            else
            {
                Win32Native.RECT work = OverlayHelpers.GetPrimaryWorkArea();
                int x = work.Left + Math.Max(0, (work.Width - Width) / 2);
                int y = work.Top + 12;
                targetLocation = new Point(x, y);
            }

            if (!IsHandleCreated)
            {
                CreateHandle();
            }

            Bounds = new Rectangle(targetLocation.X, targetLocation.Y, Width, Height);
            ApplyRoundedRegion();

            if (!Visible)
            {
                Show();
            }

            Win32Native.SetWindowPos(
                Handle,
                Win32Native.HWND_TOPMOST,
                targetLocation.X,
                targetLocation.Y,
                Width,
                Height,
                Win32Native.SWP_NOACTIVATE);
        }

        private void ApplyRoundedRegion()
        {
            using (GraphicsPath path = CreateRoundedRect(new RectangleF(0, 0, Width, Height), 20f))
            {
                Region old = Region;
                Region = new Region(path);
                if (old != null)
                {
                    old.Dispose();
                }
            }
        }

        private void OnEscPollTick(object sender, EventArgs e)
        {
            if (IsCapsuleVisible)
            {
                bool mouseOver = new Rectangle(Location, Size).Contains(Control.MousePosition);
                if (_dragging || mouseOver)
                {
                    DateTime extended = DateTime.UtcNow.AddSeconds(2.0);
                    if (extended > _holdUntilUtc)
                    {
                        _holdUntilUtc = extended;
                    }
                }
                else if (!_isAborted && DateTime.UtcNow > _holdUntilUtc)
                {
                    HideCapsule();
                }
            }

            if (!_config.EscAbort)
            {
                _escWasDown = false;
                return;
            }

            bool recentActivity = (DateTime.UtcNow - _lastActivityUtc).TotalSeconds < 8.0;
            bool cursorShown = _isCursorVisible != null && _isCursorVisible();
            if (!cursorShown && !Visible && !recentActivity)
            {
                _escWasDown = false;
                return;
            }

            short keyState = Win32Native.GetAsyncKeyState(Win32Native.VK_ESCAPE);
            bool escDown = (keyState & 0x8000) != 0;
            bool risingEdge = escDown && !_escWasDown;
            _escWasDown = escDown;

            if (!risingEdge)
            {
                return;
            }

            DateTime now = DateTime.UtcNow;
            if (_firstEscPressUtc != DateTime.MinValue &&
                (now - _firstEscPressUtc).TotalMilliseconds <= 450.0)
            {
                _firstEscPressUtc = DateTime.MinValue;
                IpcPaths.WriteAbortSentinel("双击 ESC 急停", "double-esc");
                SetAbortState(true, "已触发紧急停止");
            }
            else
            {
                _firstEscPressUtc = now;
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _escTimer.Stop();
                _escTimer.Dispose();
            }
            base.Dispose(disposing);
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
