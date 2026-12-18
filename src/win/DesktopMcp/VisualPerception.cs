using System;
using System.Collections;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Net;
using System.Text;
using System.Web.Script.Serialization;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Forms;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    internal sealed class VisualRegionEntry
    {
        public string RefId;      // "@v1"
        public string CaptureId;
        public int Pid;
        public IntPtr Hwnd;
        public Rectangle ScreenBounds;
        public Rectangle LocalBounds;
        public string Source;     // "ax" | "ocr" | "icon" | "external"
        public string Label;
        public double Confidence;
    }

    /// <summary>
    /// Zero-dependency native Windows visual & icon region perception (mirrors macOS QuietPerception.swift).
    /// Fuses WinRT OCR boxes, actionable UIA controls, and native luminance-gradient connected-component
    /// icon/button detection into numbered `@v1..@vN` regions with a Set-of-Mark (SoM) annotated PNG.
    /// </summary>
    internal static class VisualPerception
    {
        private static readonly object SyncRoot = new object();
        private static readonly Dictionary<string, VisualRegionEntry> Registry =
            new Dictionary<string, VisualRegionEntry>(StringComparer.OrdinalIgnoreCase);

        public static VisualRegionEntry ResolveVisualRef(string rawRef)
        {
            if (string.IsNullOrWhiteSpace(rawRef)) return null;
            string norm = rawRef.Trim();
            if (norm.StartsWith("@", StringComparison.Ordinal)) norm = norm.Substring(1);
            if (!norm.StartsWith("v", StringComparison.OrdinalIgnoreCase)) return null;
            lock (SyncRoot)
            {
                VisualRegionEntry entry;
                if (Registry.TryGetValue(norm, out entry)) return entry;
                return null;
            }
        }

        public static string ExecutePerceive(UiaTreeBuilder treeBuilder, ElementRegistry registry, Dictionary<string, object> args)
        {
            string scope = McpStdioServer.GetString(args, "scope", "window").Trim().ToLowerInvariant();
            if (string.IsNullOrEmpty(scope)) scope = "window";

            int pid = McpStdioServer.GetInt(args, "pid", 0);
            long windowArg = McpStdioServer.GetLong(args, "window", 0);
            bool fastMode = McpStdioServer.GetBool(args, "fast", false);
            bool hasExplicitIcons = args != null && args.ContainsKey("include_icons");
            bool hasExplicitAnnotate = args != null && args.ContainsKey("annotate");
            bool includeIcons = hasExplicitIcons ? McpStdioServer.GetBool(args, "include_icons", true) : !fastMode;
            bool includeAx = McpStdioServer.GetBool(args, "include_ax", true);
            bool annotate = hasExplicitAnnotate ? McpStdioServer.GetBool(args, "annotate", true) : !fastMode;
            int maxRegions = Math.Max(10, Math.Min(150, McpStdioServer.GetInt(args, "max_regions", 60)));
            string backend = McpStdioServer.GetString(args, "backend", "native").Trim().ToLowerInvariant();
            string endpoint = McpStdioServer.GetString(args, "endpoint", string.Empty).Trim();
            if (string.IsNullOrEmpty(endpoint))
            {
                endpoint = Environment.GetEnvironmentVariable("QUIET_PERCEPTION_ENDPOINT") ?? string.Empty;
            }
            string customPath = McpStdioServer.GetString(args, "path", string.Empty).Trim();

            IntPtr hWnd = IntPtr.Zero;
            int effectivePid = pid;
            Rectangle captureRect;
            byte[] bgraPixels;
            int capWidth;
            int capHeight;
            string savedPath = string.Empty;
            string diffTag = string.Empty;

            if (scope == "desktop")
            {
                captureRect = Screen.PrimaryScreen != null
                    ? Screen.PrimaryScreen.Bounds
                    : new Rectangle(0, 0, 1920, 1080);
                string outPath = string.IsNullOrEmpty(customPath)
                    ? Path.Combine(Path.GetTempPath(), "quiet-win-perceive-desktop-" + DateTime.UtcNow.Ticks + ".png")
                    : customPath;
                CaptureResult dcap = InputObserveTools.CaptureScreenBounds(captureRect, outPath);
                if (!dcap.Ok) return dcap.Error;
                bgraPixels = dcap.BgraPixels;
                capWidth = dcap.Width;
                capHeight = dcap.Height;
                savedPath = dcap.SavedPath;
            }
            else
            {
                if (pid <= 0 && windowArg < 65536L)
                {
                    return "ERROR: pid is required when scope='window' (or pass scope='desktop')";
                }
                int resolvedIdx;
                string resolveErr;
                hWnd = UiaTreeBuilder.ResolveWindowHandle(pid, windowArg, out resolvedIdx, out resolveErr);
                if (hWnd == IntPtr.Zero) return resolveErr;
                if (effectivePid <= 0)
                {
                    uint p;
                    Win32Native.GetWindowThreadProcessId(hWnd, out p);
                    effectivePid = (int)p;
                }

                HotFrameResult hot = FastFrameCache.CaptureHotFrame(hWnd, effectivePid, fastMode ? 80 : 0);
                if (!hot.Ok) return hot.Error;
                HotFrameDiff diff = FastFrameCache.DiffAgainstBaseline(hot.Wid, hot.LumaGrid, true);
                if (diff.HasBaseline)
                {
                    diffTag = string.Format(System.Globalization.CultureInfo.InvariantCulture, " changed={0:F1}%", diff.ChangedRatio * 100.0);
                }

                bgraPixels = hot.BgraPixels;
                capWidth = hot.Width;
                capHeight = hot.Height;
                captureRect = new Rectangle(hot.WinLeft, hot.WinTop, capWidth, capHeight);

                bool needDiskFile = annotate || !string.IsNullOrEmpty(customPath) || backend == "external" || backend == "hybrid";
                if (needDiskFile)
                {
                    string outPath = string.IsNullOrEmpty(customPath)
                        ? Path.Combine(Path.GetTempPath(), string.Format("quiet-win-perceive-{0}-{1}.png", effectivePid, hWnd.ToInt64()))
                        : customPath;
                    string saveErr = WindowCapturer.SaveBgraAsPng(bgraPixels, capWidth, capHeight, outPath);
                    if (saveErr != null) return saveErr;
                    savedPath = outPath;
                }
            }

            RegisteredCapture reg = CaptureRegistry.Register(scope, effectivePid, hWnd, captureRect, savedPath);
            List<VisualRegionEntry> rawCandidates = new List<VisualRegionEntry>();

            // 1. Optional external detector (OmniParser / custom local server)
            if ((backend == "external" || backend == "hybrid") && !string.IsNullOrWhiteSpace(endpoint) && !string.IsNullOrEmpty(savedPath))
            {
                CollectExternalDetections(endpoint, savedPath, captureRect, effectivePid, hWnd, reg.CaptureId, rawCandidates);
            }

            if (backend != "external" || rawCandidates.Count == 0)
            {
                // 2. Actionable UIA controls inside target window
                if (includeAx && scope == "window" && hWnd != IntPtr.Zero)
                {
                    CollectUiaInteractiveRegions(treeBuilder, registry, effectivePid, hWnd, captureRect, reg.CaptureId, rawCandidates);
                }

                // 3. WinRT offline OCR text boxes (in-memory)
                string ocrErr;
                List<OcrBox> ocrBoxes = LocalOcrRecognizer.RecognizeBoxesBgra(
                    bgraPixels, capWidth, capHeight, captureRect.Left, captureRect.Top, fastMode, out ocrErr);
                if (ocrBoxes != null)
                {
                    for (int i = 0; i < ocrBoxes.Count; i++)
                    {
                        OcrBox b = ocrBoxes[i];
                        if (b.Width < 8 || b.Height < 8) continue;
                        VisualRegionEntry e = new VisualRegionEntry();
                        e.CaptureId = reg.CaptureId;
                        e.Pid = effectivePid;
                        e.Hwnd = hWnd;
                        e.LocalBounds = new Rectangle(b.WinX, b.WinY, b.Width, b.Height);
                        e.ScreenBounds = new Rectangle(b.ScreenX, b.ScreenY, b.Width, b.Height);
                        e.Source = "ocr";
                        e.Label = UiaTreeBuilder.Clamp(UiaTreeBuilder.OneLine(b.Text), 42);
                        e.Confidence = 0.90;
                        rawCandidates.Add(e);
                    }
                }

                // 4. Zero-dependency luminance gradient connected-component icon & button detector
                if (includeIcons)
                {
                    DetectIconRegions(bgraPixels, capWidth, capHeight, captureRect, effectivePid, hWnd, reg.CaptureId, rawCandidates);
                }
            }

            // 5. Deduplicate via IoU NMS (priority: ax > external > ocr > icon) and sort top-to-bottom, left-to-right
            List<VisualRegionEntry> fused = DeduplicateAndRank(rawCandidates, maxRegions);

            lock (SyncRoot)
            {
                Registry.Clear();
                for (int i = 0; i < fused.Count; i++)
                {
                    string key = "v" + (i + 1).ToString();
                    fused[i].RefId = "@" + key;
                    Registry[key] = fused[i];
                }
            }

            string annotatedPath = savedPath;
            if (annotate && fused.Count > 0 && !string.IsNullOrEmpty(savedPath))
            {
                string somPath = Path.ChangeExtension(savedPath, null) + "_som.png";
                if (SaveAnnotatedSomPng(savedPath, fused, somPath))
                {
                    annotatedPath = somPath;
                }
            }

            if (hWnd != IntPtr.Zero)
            {
                CursorReporter.ReportWindowAction("perceive", effectivePid, hWnd, "视觉感知 · " + fused.Count + "区域");
            }

            StringBuilder sb = new StringBuilder();
            sb.AppendFormat("perceive: scope={0} pid={1} wid={2} size={3}x{4} regions={5} fast={6}{7} capture_id={8}\n",
                scope, effectivePid, hWnd.ToInt64(), capWidth, capHeight, fused.Count, fastMode, diffTag, reg.CaptureId);
            if (!string.IsNullOrEmpty(annotatedPath))
            {
                sb.AppendLine("image: " + annotatedPath);
            }
            for (int i = 0; i < fused.Count; i++)
            {
                VisualRegionEntry r = fused[i];
                int cx = r.ScreenBounds.Left + (r.ScreenBounds.Width / 2);
                int cy = r.ScreenBounds.Top + (r.ScreenBounds.Height / 2);
                sb.AppendFormat("{0} [{1}] \"{2}\" center=({3},{4}) local=@{5},{6} {7}x{8}\n",
                    r.RefId, r.Source, r.Label, cx, cy,
                    r.LocalBounds.Left, r.LocalBounds.Top, r.LocalBounds.Width, r.LocalBounds.Height);
            }
            return sb.ToString().TrimEnd();
        }

        private static void CollectUiaInteractiveRegions(
            UiaTreeBuilder treeBuilder,
            ElementRegistry registry,
            int pid,
            IntPtr hWnd,
            Rectangle captureRect,
            string captureId,
            List<VisualRegionEntry> outList)
        {
            try
            {
                FindResultData found = treeBuilder.FindElementsStructured(
                    pid,
                    hWnd.ToInt64(),
                    new FindElementsQuery(string.Empty, string.Empty, 60, false, true),
                    false);
                if (found == null || found.Items == null) return;
                for (int i = 0; i < found.Items.Count; i++)
                {
                    FindMatchItem item = found.Items[i];
                    ElementEntry entry = registry != null ? registry.Resolve(item.RefId) : null;
                    if (entry == null || entry.Element == null) continue;
                    Rect b = BackgroundInputDispatcher.ReadElementBoundsSafe(entry.Element);
                    if (BackgroundInputDispatcher.IsEmptyOrInvalid(b)) continue;
                    int lx = (int)Math.Round(b.X) - captureRect.Left;
                    int ly = (int)Math.Round(b.Y) - captureRect.Top;
                    int w = (int)Math.Round(b.Width);
                    int h = (int)Math.Round(b.Height);
                    if (w < 8 || h < 8 || w > captureRect.Width - 20 || h > captureRect.Height - 20) continue;
                    if (lx < -4 || ly < -4 || lx + w > captureRect.Width + 4 || ly + h > captureRect.Height + 4) continue;

                    VisualRegionEntry e = new VisualRegionEntry();
                    e.CaptureId = captureId;
                    e.Pid = pid;
                    e.Hwnd = hWnd;
                    e.LocalBounds = new Rectangle(Math.Max(0, lx), Math.Max(0, ly), w, h);
                    e.ScreenBounds = new Rectangle((int)Math.Round(b.X), (int)Math.Round(b.Y), w, h);
                    e.Source = "ax";
                    e.Label = UiaTreeBuilder.Clamp(UiaTreeBuilder.OneLine(item.Description), 48);
                    e.Confidence = 0.96;
                    outList.Add(e);
                }
            }
            catch { }
        }

        private static void DetectIconRegions(
            byte[] bgra,
            int width,
            int height,
            Rectangle captureRect,
            int pid,
            IntPtr hWnd,
            string captureId,
            List<VisualRegionEntry> outList)
        {
            // Downsample by 4x for ultra-fast (<15ms) pure-C# icon/button edge-cluster detection
            const int step = 4;
            int gw = width / step;
            int gh = height / step;
            if (gw < 8 || gh < 8) return;

            byte[] lum = new byte[gw * gh];
            for (int gy = 0; gy < gh; gy++)
            {
                int py = gy * step;
                int rowOff = py * width;
                for (int gx = 0; gx < gw; gx++)
                {
                    int idx = (rowOff + (gx * step)) * 4;
                    int b = bgra[idx];
                    int g = bgra[idx + 1];
                    int r = bgra[idx + 2];
                    lum[(gy * gw) + gx] = (byte)((r * 77 + g * 150 + b * 29) >> 8);
                }
            }

            bool[] edge = new bool[gw * gh];
            for (int gy = 1; gy < gh - 1; gy++)
            {
                int row = gy * gw;
                for (int gx = 1; gx < gw - 1; gx++)
                {
                    int cur = lum[row + gx];
                    int dx = Math.Abs(cur - lum[row + gx - 1]) + Math.Abs(cur - lum[row + gx + 1]);
                    int dy = Math.Abs(cur - lum[row - gw + gx]) + Math.Abs(cur - lum[row + gw + gx]);
                    if (dx + dy > 42)
                    {
                        edge[row + gx] = true;
                    }
                }
            }

            bool[] visited = new bool[gw * gh];
            int[] queue = new int[gw * gh];
            int[] dxs = new int[] { -1, 0, 1, -1, 1, -1, 0, 1 };
            int[] dys = new int[] { -1, -1, -1, 0, 0, 1, 1, 1 };

            for (int gy = 1; gy < gh - 1; gy++)
            {
                for (int gx = 1; gx < gw - 1; gx++)
                {
                    int start = (gy * gw) + gx;
                    if (!edge[start] || visited[start]) continue;

                    int head = 0;
                    int tail = 0;
                    queue[tail++] = start;
                    visited[start] = true;

                    int minX = gx, maxX = gx, minY = gy, maxY = gy;
                    int count = 0;

                    while (head < tail)
                    {
                        int cur = queue[head++];
                        count++;
                        int cx = cur % gw;
                        int cy = cur / gw;
                        if (cx < minX) minX = cx;
                        if (cx > maxX) maxX = cx;
                        if (cy < minY) minY = cy;
                        if (cy > maxY) maxY = cy;

                        for (int k = 0; k < 8; k++)
                        {
                            int nx = cx + dxs[k];
                            int ny = cy + dys[k];
                            if (nx <= 0 || nx >= gw - 1 || ny <= 0 || ny >= gh - 1) continue;
                            int ni = (ny * gw) + nx;
                            if (edge[ni] && !visited[ni])
                            {
                                visited[ni] = true;
                                queue[tail++] = ni;
                            }
                        }
                    }

                    int bw = (maxX - minX + 1) * step;
                    int bh = (maxY - minY + 1) * step;
                    if (count < 4 || bw < 16 || bh < 16 || bw > 320 || bh > 160) continue;
                    double aspect = (double)bw / Math.Max(1, bh);
                    if (aspect > 8.0 || aspect < 0.2) continue;

                    int lx = Math.Max(0, minX * step - 2);
                    int ly = Math.Max(0, minY * step - 2);
                    int rw = Math.Min(width - lx, bw + 4);
                    int rh = Math.Min(height - ly, bh + 4);

                    VisualRegionEntry e = new VisualRegionEntry();
                    e.CaptureId = captureId;
                    e.Pid = pid;
                    e.Hwnd = hWnd;
                    e.LocalBounds = new Rectangle(lx, ly, rw, rh);
                    e.ScreenBounds = new Rectangle(captureRect.Left + lx, captureRect.Top + ly, rw, rh);
                    e.Source = "icon";
                    e.Label = string.Format("visual_region_{0}x{1}", rw, rh);
                    e.Confidence = 0.72;
                    outList.Add(e);
                }
            }
        }

        private static void CollectExternalDetections(
            string endpoint,
            string imagePath,
            Rectangle captureRect,
            int pid,
            IntPtr hWnd,
            string captureId,
            List<VisualRegionEntry> outList)
        {
            try
            {
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(endpoint);
                req.Method = "POST";
                req.ContentType = "application/json";
                req.Timeout = 5000;
                Dictionary<string, object> body = new Dictionary<string, object>();
                body["image_path"] = imagePath;
                body["width"] = captureRect.Width;
                body["height"] = captureRect.Height;
                byte[] bytes = Encoding.UTF8.GetBytes(IpcPaths.CreateSerializer().Serialize(body));
                using (Stream rs = req.GetRequestStream()) rs.Write(bytes, 0, bytes.Length);
                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
                {
                    string json = sr.ReadToEnd();
                    Dictionary<string, object> parsed = IpcPaths.CreateSerializer().DeserializeObject(json) as Dictionary<string, object>;
                    object itemsObj;
                    if (parsed == null || !parsed.TryGetValue("regions", out itemsObj) || !(itemsObj is IEnumerable)) return;
                    foreach (object item in (IEnumerable)itemsObj)
                    {
                        Dictionary<string, object> d = item as Dictionary<string, object>;
                        if (d == null) continue;
                        int lx = McpStdioServer.GetInt(d, "x", 0);
                        int ly = McpStdioServer.GetInt(d, "y", 0);
                        int w = McpStdioServer.GetInt(d, "width", 0);
                        int h = McpStdioServer.GetInt(d, "height", 0);
                        if (w < 6 || h < 6) continue;
                        VisualRegionEntry e = new VisualRegionEntry();
                        e.CaptureId = captureId;
                        e.Pid = pid;
                        e.Hwnd = hWnd;
                        e.LocalBounds = new Rectangle(lx, ly, w, h);
                        e.ScreenBounds = new Rectangle(captureRect.Left + lx, captureRect.Top + ly, w, h);
                        e.Source = "external";
                        e.Label = McpStdioServer.GetString(d, "label", "external_region");
                        e.Confidence = 0.94;
                        outList.Add(e);
                    }
                }
            }
            catch { }
        }

        private static List<VisualRegionEntry> DeduplicateAndRank(List<VisualRegionEntry> raw, int maxRegions)
        {
            raw.Sort(delegate(VisualRegionEntry a, VisualRegionEntry b)
            {
                return b.Confidence.CompareTo(a.Confidence);
            });

            List<VisualRegionEntry> kept = new List<VisualRegionEntry>();
            for (int i = 0; i < raw.Count && kept.Count < maxRegions; i++)
            {
                VisualRegionEntry cand = raw[i];
                bool dup = false;
                for (int j = 0; j < kept.Count; j++)
                {
                    if (ComputeIoU(cand.LocalBounds, kept[j].LocalBounds) > 0.45)
                    {
                        dup = true;
                        break;
                    }
                }
                if (!dup) kept.Add(cand);
            }

            kept.Sort(delegate(VisualRegionEntry a, VisualRegionEntry b)
            {
                int rowA = a.LocalBounds.Top / 24;
                int rowB = b.LocalBounds.Top / 24;
                int cmp = rowA.CompareTo(rowB);
                if (cmp != 0) return cmp;
                return a.LocalBounds.Left.CompareTo(b.LocalBounds.Left);
            });

            return kept;
        }

        private static double ComputeIoU(Rectangle a, Rectangle b)
        {
            Rectangle inter = Rectangle.Intersect(a, b);
            if (inter.Width <= 0 || inter.Height <= 0) return 0.0;
            double interArea = (double)inter.Width * inter.Height;
            double unionArea = ((double)a.Width * a.Height) + ((double)b.Width * b.Height) - interArea;
            return unionArea > 0.0 ? (interArea / unionArea) : 0.0;
        }

        private static bool SaveAnnotatedSomPng(string srcPngPath, List<VisualRegionEntry> regions, string outPath)
        {
            try
            {
                using (Bitmap src = new Bitmap(srcPngPath))
                using (Bitmap dst = new Bitmap(src.Width, src.Height, PixelFormat.Format32bppArgb))
                using (Graphics g = Graphics.FromImage(dst))
                using (Font font = new Font("Segoe UI", 8.5f, System.Drawing.FontStyle.Bold))
                {
                    g.DrawImage(src, 0, 0, src.Width, src.Height);
                    g.SmoothingMode = SmoothingMode.AntiAlias;

                    for (int i = 0; i < regions.Count; i++)
                    {
                        VisualRegionEntry r = regions[i];
                        Color col = r.Source == "ax" ? Color.FromArgb(225, 34, 197, 94)
                            : (r.Source == "ocr" ? Color.FromArgb(225, 51, 156, 255)
                            : Color.FromArgb(225, 249, 115, 22));
                        using (Pen pen = new Pen(col, 1.8f))
                        using (SolidBrush tagBg = new SolidBrush(col))
                        {
                            g.DrawRectangle(pen, r.LocalBounds);
                            string tag = r.RefId;
                            SizeF sz = g.MeasureString(tag, font);
                            int tx = Math.Max(0, Math.Min(src.Width - (int)sz.Width - 4, r.LocalBounds.Left));
                            int ty = Math.Max(0, r.LocalBounds.Top - (int)sz.Height - 1);
                            g.FillRectangle(tagBg, tx, ty, sz.Width + 2, sz.Height);
                            g.DrawString(tag, font, Brushes.White, tx + 1, ty);
                        }
                    }

                    dst.Save(outPath, ImageFormat.Png);
                }
                return true;
            }
            catch
            {
                return false;
            }
        }
    }
}
