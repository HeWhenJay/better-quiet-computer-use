using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using QuietComputerUse.Common;

namespace QuietComputerUse.Overlay
{
    public sealed class CursorOverlayForm : Form
    {
        private readonly CursorConfig _config;
        private readonly Timer _animTimer;
        private readonly List<TrailPoint> _trail;

        private IntPtr _targetHwnd;
        private PointF _currentPos;
        private PointF _targetPos;
        private PointF _fromPos;
        private bool _hasPos;
        private bool _hasFromPos;
        private RectangleF _targetBox;
        private bool _hasTargetBox;
        private string _actionKind;
        private string _actionLabel;
        private int _scrollDelta;
        private DateTime _lastActionUtc;
        private DateTime _rippleStartUtc;
        private bool _dragAnimActive;
        private DateTime _dragStartUtc;
        private double _dragDurationSec;
        private double _dragHoldSec;
        private bool _isVisibleOnScreen;
        private bool _isLayeredVisible;
        private bool _occluded;

        public CursorOverlayForm(CursorConfig config)
        {
            _config = config;
            _trail = new List<TrailPoint>();
            _actionKind = string.Empty;
            _actionLabel = string.Empty;
            _lastActionUtc = DateTime.MinValue;
            _rippleStartUtc = DateTime.MinValue;

            FormBorderStyle = FormBorderStyle.None;
            ShowInTaskbar = false;
            StartPosition = FormStartPosition.Manual;
            Bounds = new Rectangle(-32000, -32000, 1, 1);

            _animTimer = new Timer();
            _animTimer.Interval = 16;
            _animTimer.Tick += OnAnimationTick;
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
                    Win32Native.WS_EX_LAYERED |
                    Win32Native.WS_EX_TRANSPARENT |
                    Win32Native.WS_EX_NOACTIVATE |
                    Win32Native.WS_EX_TOOLWINDOW);
                if (_config != null && _config.LayerMode == "always_top")
                {
                    cp.ExStyle |= (int)Win32Native.WS_EX_TOPMOST;
                }
                return cp;
            }
        }

        public bool IsCursorVisible
        {
            get { return _isVisibleOnScreen; }
        }

        public void ApplyConfigUpdated()
        {
            if (IsHandleCreated)
            {
                UpdateWindowZOrder();
            }
            if (!_config.Enabled)
            {
                HideOverlay();
            }
        }

        public void RecordEvent(
            IntPtr targetHwnd,
            string kind,
            string label,
            PointF? screenPoint,
            PointF? fromPoint,
            RectangleF? boxRect,
            int scrollDelta,
            double dragDurationSec = 0.0,
            double dragHoldSec = 0.0)
        {
            _targetHwnd = targetHwnd;
            _actionKind = kind ?? string.Empty;
            _actionLabel = OverlayHelpers.TruncateText(label ?? string.Empty, 15);
            _scrollDelta = scrollDelta;
            _lastActionUtc = DateTime.UtcNow;
            _dragAnimActive = false;

            if (fromPoint.HasValue)
            {
                _fromPos = fromPoint.Value;
                _hasFromPos = true;
            }
            else
            {
                _hasFromPos = false;
            }

            if (screenPoint.HasValue)
            {
                PointF nextPt = screenPoint.Value;
                if (_actionKind == "drag" && _hasFromPos && dragDurationSec > 0.04)
                {
                    // Synchronize AI cursor exactly with the real smoothstep drag timeline
                    _currentPos = _fromPos;
                    _hasPos = true;
                    _targetPos = nextPt;
                    _dragAnimActive = true;
                    _dragStartUtc = _lastActionUtc;
                    _dragDurationSec = Math.Max(0.06, Math.Min(dragDurationSec, 5.0));
                    _dragHoldSec = Math.Max(0.0, Math.Min(dragHoldSec, 1.5));
                    _trail.Clear();
                    _trail.Add(new TrailPoint
                    {
                        ScreenPoint = _fromPos,
                        TimestampUtc = _lastActionUtc
                    });
                }
                else
                {
                    if (!_hasPos)
                    {
                        _currentPos = nextPt;
                        _hasPos = true;
                    }
                    _targetPos = nextPt;
                    _trail.Add(new TrailPoint
                    {
                        ScreenPoint = nextPt,
                        TimestampUtc = _lastActionUtc
                    });
                    if (_trail.Count > 18)
                    {
                        _trail.RemoveAt(0);
                    }
                }
            }

            if (boxRect.HasValue && boxRect.Value.Width > 0 && boxRect.Value.Height > 0)
            {
                _targetBox = boxRect.Value;
                _hasTargetBox = true;
            }
            else
            {
                _hasTargetBox = false;
            }

            if (_actionKind == "click" || _actionKind == "double_click" || _actionKind == "right_click")
            {
                _rippleStartUtc = _lastActionUtc;
            }

            if (!_config.Enabled || !_hasPos)
            {
                HideOverlay();
                return;
            }

            if (!_animTimer.Enabled)
            {
                _animTimer.Start();
            }
            RenderAndPresent();
        }

        public void HideOverlay()
        {
            _isVisibleOnScreen = false;
            _animTimer.Stop();
            if (_isLayeredVisible && IsHandleCreated)
            {
                Win32Native.ShowWindowAsync(Handle, Win32Native.SW_HIDE);
                _isLayeredVisible = false;
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _animTimer.Stop();
                _animTimer.Dispose();
            }
            base.Dispose(disposing);
        }

        private void OnAnimationTick(object sender, EventArgs e)
        {
            if (!_config.Enabled || !_hasPos)
            {
                HideOverlay();
                return;
            }

            double elapsed = (DateTime.UtcNow - _lastActionUtc).TotalSeconds;
            double totalLife = _config.IdleTimeout + 0.45;
            if (_dragAnimActive)
            {
                DateTime now = DateTime.UtcNow;
                double dt = (now - _dragStartUtc).TotalSeconds;
                if (dt <= _dragHoldSec)
                {
                    _currentPos = _fromPos;
                }
                else
                {
                    double rawT = Math.Min(1.0, (dt - _dragHoldSec) / _dragDurationSec);
                    double easedT = rawT * rawT * (3.0 - (2.0 * rawT));
                    _currentPos = new PointF(
                        _fromPos.X + ((_targetPos.X - _fromPos.X) * (float)easedT),
                        _fromPos.Y + ((_targetPos.Y - _fromPos.Y) * (float)easedT));
                    _trail.Add(new TrailPoint
                    {
                        ScreenPoint = _currentPos,
                        TimestampUtc = now
                    });
                    if (_trail.Count > 24)
                    {
                        _trail.RemoveAt(0);
                    }
                    if (rawT >= 1.0)
                    {
                        _currentPos = _targetPos;
                        _dragAnimActive = false;
                        _lastActionUtc = now;
                    }
                }
                RenderAndPresent();
                return;
            }

            if (elapsed >= totalLife)
            {
                HideOverlay();
                return;
            }

            float dx = _targetPos.X - _currentPos.X;
            float dy = _targetPos.Y - _currentPos.Y;
            if (Math.Abs(dx) < 0.5f && Math.Abs(dy) < 0.5f)
            {
                _currentPos = _targetPos;
            }
            else
            {
                _currentPos = new PointF(_currentPos.X + dx * 0.38f, _currentPos.Y + dy * 0.38f);
            }

            RenderAndPresent();
        }

        private void RenderAndPresent()
        {
            if (!IsHandleCreated)
            {
                CreateHandle();
            }

            if (ShouldSuppressForTarget())
            {
                _occluded = true;
                _isVisibleOnScreen = false;
                if (_isLayeredVisible)
                {
                    Win32Native.ShowWindowAsync(Handle, Win32Native.SW_HIDE);
                    _isLayeredVisible = false;
                }
                return;
            }
            _occluded = false;

            double elapsed = (DateTime.UtcNow - _lastActionUtc).TotalSeconds;
            double fadeAlpha = 1.0;
            if (elapsed > _config.IdleTimeout)
            {
                fadeAlpha = Math.Max(0.0, 1.0 - (elapsed - _config.IdleTimeout) / 0.45);
            }
            if (fadeAlpha <= 0.01)
            {
                HideOverlay();
                return;
            }

            Rectangle canvasBounds = ComputeCanvasBounds();
            if (canvasBounds.Width <= 0 || canvasBounds.Height <= 0)
            {
                return;
            }

            using (Bitmap bmp = new Bitmap(canvasBounds.Width, canvasBounds.Height, PixelFormat.Format32bppArgb))
            {
                using (Graphics g = Graphics.FromImage(bmp))
                {
                    g.SmoothingMode = SmoothingMode.AntiAlias;
                    g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
                    g.Clear(Color.Transparent);

                    DrawScene(g, canvasBounds.Location, (float)fadeAlpha);
                }

                CommitLayeredBitmap(bmp, canvasBounds.Location);
            }

            if (!_isLayeredVisible)
            {
                Win32Native.ShowWindowAsync(Handle, Win32Native.SW_SHOWNOACTIVATE);
                _isLayeredVisible = true;
            }
            _isVisibleOnScreen = true;
            UpdateWindowZOrder();
        }

        private bool ShouldSuppressForTarget()
        {
            if (_targetHwnd == IntPtr.Zero || !Win32Native.IsWindow(_targetHwnd))
            {
                return false;
            }
            if (Win32Native.IsIconic(_targetHwnd) || !Win32Native.IsWindowVisible(_targetHwnd))
            {
                return true;
            }

            Win32Native.RECT winRect;
            if (!Win32Native.GetWindowRect(_targetHwnd, out winRect) ||
                !OverlayHelpers.IntersectsAnyPhysicalMonitor(winRect))
            {
                return true;
            }

            if (_config.LayerMode == "window")
            {
                Win32Native.POINT pt;
                pt.X = (int)Math.Round(_targetPos.X);
                pt.Y = (int)Math.Round(_targetPos.Y);
                IntPtr hit = Win32Native.WindowFromPoint(pt);
                if (hit != IntPtr.Zero)
                {
                    IntPtr root = Win32Native.GetAncestor(hit, Win32Native.GA_ROOT);
                    if (root == IntPtr.Zero)
                    {
                        root = hit;
                    }
                    if (root != _targetHwnd && root != Handle)
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        private void UpdateWindowZOrder()
        {
            if (!IsHandleCreated || !_isLayeredVisible)
            {
                return;
            }

            uint flags = Win32Native.SWP_NOACTIVATE | Win32Native.SWP_NOMOVE | Win32Native.SWP_NOSIZE;
            if (_config.LayerMode == "always_top")
            {
                Win32Native.SetWindowPos(Handle, Win32Native.HWND_TOPMOST, 0, 0, 0, 0, flags);
                return;
            }

            if (_targetHwnd != IntPtr.Zero && Win32Native.IsWindow(_targetHwnd))
            {
                IntPtr prevHwnd = Win32Native.GetWindow(_targetHwnd, Win32Native.GW_HWNDPREV);
                if (prevHwnd == Handle)
                {
                    return;
                }
                IntPtr insertAfter = (prevHwnd == IntPtr.Zero) ? Win32Native.HWND_TOP : prevHwnd;
                Win32Native.SetWindowPos(Handle, insertAfter, 0, 0, 0, 0, flags);
            }
        }

        private Rectangle ComputeCanvasBounds()
        {
            float minX = _currentPos.X;
            float minY = _currentPos.Y;
            float maxX = _currentPos.X;
            float maxY = _currentPos.Y;

            if (_hasFromPos)
            {
                minX = Math.Min(minX, _fromPos.X);
                minY = Math.Min(minY, _fromPos.Y);
                maxX = Math.Max(maxX, _fromPos.X);
                maxY = Math.Max(maxY, _fromPos.Y);
            }
            if (_hasTargetBox)
            {
                minX = Math.Min(minX, _targetBox.Left);
                minY = Math.Min(minY, _targetBox.Top);
                maxX = Math.Max(maxX, _targetBox.Right);
                maxY = Math.Max(maxY, _targetBox.Bottom);
            }
            for (int i = 0; i < _trail.Count; i++)
            {
                PointF tp = _trail[i].ScreenPoint;
                minX = Math.Min(minX, tp.X);
                minY = Math.Min(minY, tp.Y);
                maxX = Math.Max(maxX, tp.X);
                maxY = Math.Max(maxY, tp.Y);
            }

            int padLeft = 64;
            int padTop = 64;
            int padRight = 220;
            int padBottom = 88;

            Rectangle vs = SystemInformation.VirtualScreen;
            int left = Math.Max(vs.Left, (int)Math.Floor(minX) - padLeft);
            int top = Math.Max(vs.Top, (int)Math.Floor(minY) - padTop);
            int right = Math.Min(vs.Right, (int)Math.Ceiling(maxX) + padRight);
            int bottom = Math.Min(vs.Bottom, (int)Math.Ceiling(maxY) + padBottom);

            int width = Math.Min(1600, Math.Max(1, right - left));
            int height = Math.Min(1200, Math.Max(1, bottom - top));
            return new Rectangle(left, top, width, height);
        }

        private void DrawScene(Graphics g, Point origin, float fadeAlpha)
        {
            Color accent = _config.GetAccentColor();
            DateTime now = DateTime.UtcNow;

            if (_config.ShowBox && _hasTargetBox)
            {
                RectangleF localBox = new RectangleF(
                    _targetBox.X - origin.X,
                    _targetBox.Y - origin.Y,
                    _targetBox.Width,
                    _targetBox.Height);
                DrawTargetBox(g, localBox, accent, fadeAlpha);
            }

            if (_config.ShowTrail && _trail.Count > 1)
            {
                DrawTrail(g, origin, accent, fadeAlpha, now);
            }

            if (_actionKind == "drag" && _hasFromPos)
            {
                PointF p1 = new PointF(_fromPos.X - origin.X, _fromPos.Y - origin.Y);
                PointF p2 = new PointF(_currentPos.X - origin.X, _currentPos.Y - origin.Y);
                using (Pen dashPen = new Pen(Color.FromArgb(ClampByte(210 * fadeAlpha), accent), 2.2f))
                {
                    dashPen.DashStyle = DashStyle.Dash;
                    g.DrawLine(dashPen, p1, p2);
                }
                using (Brush startBrush = new SolidBrush(Color.FromArgb(ClampByte(180 * fadeAlpha), accent)))
                {
                    g.FillEllipse(startBrush, p1.X - 4.5f, p1.Y - 4.5f, 9f, 9f);
                }
            }

            PointF cursorLocal = new PointF(_currentPos.X - origin.X, _currentPos.Y - origin.Y);

            double rippleElapsed = (now - _rippleStartUtc).TotalSeconds;
            if (rippleElapsed >= 0 && rippleElapsed < 0.45)
            {
                float progress = (float)(rippleElapsed / 0.45);
                float radius = 6f + progress * 22f;
                float rippleAlpha = (1f - progress) * fadeAlpha * 0.85f;
                using (Pen ripplePen = new Pen(Color.FromArgb(ClampByte(255 * rippleAlpha), accent), 2.2f))
                {
                    g.DrawEllipse(ripplePen, cursorLocal.X - radius, cursorLocal.Y - radius, radius * 2f, radius * 2f);
                }
            }

            if (_actionKind == "scroll" || _actionKind == "wheel")
            {
                DrawScrollArrow(g, cursorLocal, accent, fadeAlpha);
            }

            DrawCursorArrow(g, cursorLocal, accent, fadeAlpha);

            if (_config.ShowLabel && !string.IsNullOrEmpty(_actionLabel))
            {
                DrawActionLabel(g, cursorLocal, accent, fadeAlpha);
            }
        }

        private void DrawTargetBox(Graphics g, RectangleF rect, Color accent, float fadeAlpha)
        {
            using (GraphicsPath path = CreateRoundedRect(rect, 6f))
            {
                using (Brush fill = new SolidBrush(Color.FromArgb(ClampByte(28 * fadeAlpha), accent)))
                {
                    g.FillPath(fill, path);
                }
                using (Pen border = new Pen(Color.FromArgb(ClampByte(200 * fadeAlpha), accent), 2f))
                {
                    g.DrawPath(border, path);
                }
            }
        }

        private void DrawTrail(Graphics g, Point origin, Color accent, float fadeAlpha, DateTime now)
        {
            for (int i = 1; i < _trail.Count; i++)
            {
                double age = (now - _trail[i].TimestampUtc).TotalSeconds;
                if (age > 0.65)
                {
                    continue;
                }
                float t = (float)(1.0 - age / 0.65) * fadeAlpha;
                PointF a = new PointF(_trail[i - 1].ScreenPoint.X - origin.X, _trail[i - 1].ScreenPoint.Y - origin.Y);
                PointF b = new PointF(_trail[i].ScreenPoint.X - origin.X, _trail[i].ScreenPoint.Y - origin.Y);
                using (Pen pen = new Pen(Color.FromArgb(ClampByte(140 * t), accent), 2.5f))
                {
                    pen.StartCap = LineCap.Round;
                    pen.EndCap = LineCap.Round;
                    g.DrawLine(pen, a, b);
                }
            }
        }

        private void DrawScrollArrow(Graphics g, PointF pos, Color accent, float fadeAlpha)
        {
            float cx = pos.X + 22f;
            float cy = pos.Y + 6f;
            bool up = _scrollDelta > 0;
            PointF[] tri = up
                ? new PointF[] { new PointF(cx, cy - 9), new PointF(cx - 6, cy + 2), new PointF(cx + 6, cy + 2) }
                : new PointF[] { new PointF(cx, cy + 9), new PointF(cx - 6, cy - 2), new PointF(cx + 6, cy - 2) };

            using (Brush b = new SolidBrush(Color.FromArgb(ClampByte(220 * fadeAlpha), accent)))
            {
                g.FillPolygon(b, tri);
            }
        }

        private static void DrawCursorArrow(Graphics g, PointF tip, Color accent, float fadeAlpha)
        {
            PointF[] arrow = new PointF[]
            {
                new PointF(tip.X, tip.Y),
                new PointF(tip.X, tip.Y + 21f),
                new PointF(tip.X + 5.5f, tip.Y + 16f),
                new PointF(tip.X + 10.5f, tip.Y + 25f),
                new PointF(tip.X + 13.5f, tip.Y + 23.5f),
                new PointF(tip.X + 8.5f, tip.Y + 14.5f),
                new PointF(tip.X + 15.5f, tip.Y + 14.5f)
            };

            using (Pen shadowPen = new Pen(Color.FromArgb(ClampByte(160 * fadeAlpha), Color.Black), 3.2f))
            {
                shadowPen.LineJoin = LineJoin.Round;
                g.DrawPolygon(shadowPen, arrow);
            }
            using (Brush fill = new SolidBrush(Color.FromArgb(ClampByte(245 * fadeAlpha), accent)))
            {
                g.FillPolygon(fill, arrow);
            }
            using (Pen outline = new Pen(Color.FromArgb(ClampByte(250 * fadeAlpha), Color.White), 1.6f))
            {
                outline.LineJoin = LineJoin.Round;
                g.DrawPolygon(outline, arrow);
            }
        }

        private void DrawActionLabel(Graphics g, PointF cursorLocal, Color accent, float fadeAlpha)
        {
            using (Font font = new Font("Microsoft YaHei UI", 9f, FontStyle.Bold, GraphicsUnit.Point))
            {
                SizeF textSize = g.MeasureString(_actionLabel, font);
                float pillW = textSize.Width + 16f;
                float pillH = textSize.Height + 6f;
                RectangleF pill = new RectangleF(cursorLocal.X + 18f, cursorLocal.Y + 22f, pillW, pillH);

                using (GraphicsPath path = CreateRoundedRect(pill, pillH * 0.5f))
                {
                    using (Brush bg = new SolidBrush(Color.FromArgb(ClampByte(228 * fadeAlpha), 22, 26, 34)))
                    {
                        g.FillPath(bg, path);
                    }
                    using (Pen border = new Pen(Color.FromArgb(ClampByte(200 * fadeAlpha), accent), 1.2f))
                    {
                        g.DrawPath(border, path);
                    }
                }

                using (Brush textBrush = new SolidBrush(Color.FromArgb(ClampByte(250 * fadeAlpha), Color.White)))
                {
                    g.DrawString(_actionLabel, font, textBrush, pill.X + 8f, pill.Y + 3f);
                }
            }
        }

        private void CommitLayeredBitmap(Bitmap bmp, Point dstOrigin)
        {
            IntPtr screenDc = IntPtr.Zero;
            IntPtr memDc = IntPtr.Zero;
            IntPtr hBitmap = IntPtr.Zero;
            IntPtr oldBitmap = IntPtr.Zero;

            try
            {
                screenDc = Win32Native.GetDC(IntPtr.Zero);
                memDc = Win32Native.CreateCompatibleDC(screenDc);
                hBitmap = bmp.GetHbitmap(Color.FromArgb(0));
                oldBitmap = Win32Native.SelectObject(memDc, hBitmap);

                Win32Native.POINT ptDst;
                ptDst.X = dstOrigin.X;
                ptDst.Y = dstOrigin.Y;

                Win32Native.SIZE size;
                size.cx = bmp.Width;
                size.cy = bmp.Height;

                Win32Native.POINT ptSrc;
                ptSrc.X = 0;
                ptSrc.Y = 0;

                Win32Native.BLENDFUNCTION blend = new Win32Native.BLENDFUNCTION();
                blend.BlendOp = Win32Native.AC_SRC_OVER;
                blend.BlendFlags = 0;
                blend.SourceConstantAlpha = 255;
                blend.AlphaFormat = Win32Native.AC_SRC_ALPHA;

                Win32Native.UpdateLayeredWindow(
                    Handle,
                    screenDc,
                    ref ptDst,
                    ref size,
                    memDc,
                    ref ptSrc,
                    0,
                    ref blend,
                    Win32Native.ULW_ALPHA);
            }
            finally
            {
                if (oldBitmap != IntPtr.Zero && memDc != IntPtr.Zero)
                {
                    Win32Native.SelectObject(memDc, oldBitmap);
                }
                if (hBitmap != IntPtr.Zero)
                {
                    Win32Native.DeleteObject(hBitmap);
                }
                if (memDc != IntPtr.Zero)
                {
                    Win32Native.DeleteDC(memDc);
                }
                if (screenDc != IntPtr.Zero)
                {
                    Win32Native.ReleaseDC(IntPtr.Zero, screenDc);
                }
            }
        }

        private static GraphicsPath CreateRoundedRect(RectangleF bounds, float radius)
        {
            GraphicsPath path = new GraphicsPath();
            float d = Math.Min(radius * 2f, Math.Min(bounds.Width, bounds.Height));
            if (d <= 0.5f)
            {
                path.AddRectangle(bounds);
                return path;
            }
            path.AddArc(bounds.X, bounds.Y, d, d, 180, 90);
            path.AddArc(bounds.Right - d, bounds.Y, d, d, 270, 90);
            path.AddArc(bounds.Right - d, bounds.Bottom - d, d, d, 0, 90);
            path.AddArc(bounds.X, bounds.Bottom - d, d, d, 90, 90);
            path.CloseFigure();
            return path;
        }

        private static int ClampByte(double value)
        {
            if (value <= 0) return 0;
            if (value >= 255) return 255;
            return (int)Math.Round(value);
        }

        public bool IsOccluded
        {
            get { return _occluded; }
        }
    }
}
