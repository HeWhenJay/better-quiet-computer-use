using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using System.Threading;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    internal sealed class HotFrameDiff
    {
        public double ChangedRatio;
        public bool HasDirtyRect;
        public double DirtyNormX;
        public double DirtyNormY;
        public double DirtyNormW;
        public double DirtyNormH;
        public bool HasBaseline;
    }

    internal sealed class HotFrameResult
    {
        public bool Ok;
        public IntPtr Hwnd;
        public long Wid;
        public int WinLeft;
        public int WinTop;
        public int Width;
        public int Height;
        public byte[] BgraPixels;
        public byte[] LumaGrid;
        public bool CacheHit;
        public int ElapsedMs;
        public string Method;
        public string Error;
    }

    internal sealed class VisualChangeWaitResult
    {
        public bool Changed;
        public double ChangedRatio;
        public int ElapsedMs;
        public string Error;
    }

    /// <summary>
    /// Zero-disk in-memory hot-frame cache, 32x18 luma-grid pixel diff detector, and visual settle
    /// waiter for Windows `quiet-win` (mirrors macOS QuietFastVision.swift FastFrameCache).
    /// </summary>
    internal static class FastFrameCache
    {
        public const int GridW = 32;
        public const int GridH = 18;
        private const int MaxCachedWindows = 16;

        private sealed class CacheEntry
        {
            public long Wid;
            public int WinLeft;
            public int WinTop;
            public int Width;
            public int Height;
            public byte[] BgraPixels;
            public byte[] LumaGrid;
            public DateTime CapturedUtc;
        }

        private static readonly object SyncRoot = new object();
        private static readonly Dictionary<long, CacheEntry> Entries = new Dictionary<long, CacheEntry>();
        private static readonly Dictionary<long, byte[]> LastLumaByWid = new Dictionary<long, byte[]>();

        public static void Invalidate(long wid)
        {
            lock (SyncRoot)
            {
                Entries.Remove(wid);
            }
        }

        public static byte[] ComputeLumaGrid(byte[] bgra, int width, int height)
        {
            byte[] grid = new byte[GridW * GridH];
            if (bgra == null || width <= 0 || height <= 0)
            {
                return grid;
            }

            for (int gy = 0; gy < GridH; gy++)
            {
                int py = (int)(((gy + 0.5) * height) / GridH);
                if (py >= height) py = height - 1;
                if (py < 0) py = 0;
                int rowOff = py * width;
                for (int gx = 0; gx < GridW; gx++)
                {
                    int px = (int)(((gx + 0.5) * width) / GridW);
                    if (px >= width) px = width - 1;
                    if (px < 0) px = 0;
                    int idx = (rowOff + px) * 4;
                    if (idx + 2 < bgra.Length)
                    {
                        int b = bgra[idx];
                        int g = bgra[idx + 1];
                        int r = bgra[idx + 2];
                        grid[(gy * GridW) + gx] = (byte)((r * 77 + g * 150 + b * 29) >> 8);
                    }
                }
            }
            return grid;
        }

        public static HotFrameDiff CompareGrids(byte[] prev, byte[] next, int threshold)
        {
            HotFrameDiff diff = new HotFrameDiff();
            int total = GridW * GridH;
            if (prev == null || next == null || prev.Length != total || next.Length != total)
            {
                diff.ChangedRatio = 1.0;
                diff.HasBaseline = false;
                return diff;
            }

            int changed = 0;
            int minX = GridW;
            int minY = GridH;
            int maxX = -1;
            int maxY = -1;

            for (int y = 0; y < GridH; y++)
            {
                int row = y * GridW;
                for (int x = 0; x < GridW; x++)
                {
                    int d = Math.Abs((int)next[row + x] - (int)prev[row + x]);
                    if (d >= threshold)
                    {
                        changed++;
                        if (x < minX) minX = x;
                        if (y < minY) minY = y;
                        if (x > maxX) maxX = x;
                        if (y > maxY) maxY = y;
                    }
                }
            }

            diff.HasBaseline = true;
            diff.ChangedRatio = (double)changed / (double)total;
            if (maxX >= minX && maxY >= minY)
            {
                diff.HasDirtyRect = true;
                diff.DirtyNormX = (double)minX / (double)GridW;
                diff.DirtyNormY = (double)minY / (double)GridH;
                diff.DirtyNormW = (double)(maxX - minX + 1) / (double)GridW;
                diff.DirtyNormH = (double)(maxY - minY + 1) / (double)GridH;
            }
            return diff;
        }

        public static HotFrameDiff DiffAgainstBaseline(long wid, byte[] grid, bool updateBaseline)
        {
            lock (SyncRoot)
            {
                HotFrameDiff res;
                byte[] prev;
                if (LastLumaByWid.TryGetValue(wid, out prev))
                {
                    res = CompareGrids(prev, grid, 14);
                }
                else
                {
                    res = new HotFrameDiff();
                    res.ChangedRatio = 0.0;
                    res.HasBaseline = false;
                }
                if (updateBaseline && grid != null && grid.Length == GridW * GridH)
                {
                    LastLumaByWid[wid] = grid;
                }
                return res;
            }
        }

        public static void StoreCapturedFrame(long wid, int winLeft, int winTop, int width, int height, byte[] bgraPixels, byte[] lumaGrid)
        {
            if (wid == 0 || bgraPixels == null || width <= 0 || height <= 0) return;
            byte[] grid = lumaGrid ?? ComputeLumaGrid(bgraPixels, width, height);
            lock (SyncRoot)
            {
                CacheEntry entry = new CacheEntry();
                entry.Wid = wid;
                entry.WinLeft = winLeft;
                entry.WinTop = winTop;
                entry.Width = width;
                entry.Height = height;
                entry.BgraPixels = bgraPixels;
                entry.LumaGrid = grid;
                entry.CapturedUtc = DateTime.UtcNow;
                Entries[wid] = entry;
                PruneCacheLocked();
            }
        }

        public static HotFrameResult CaptureHotFrame(IntPtr hWnd, int pid, int maxAgeMs)
        {
            HotFrameResult res = new HotFrameResult();
            res.Hwnd = hWnd;
            res.Wid = hWnd.ToInt64();
            if (hWnd == IntPtr.Zero || !Win32Native.IsWindow(hWnd))
            {
                res.Ok = false;
                res.Error = "ERROR: invalid window handle";
                res.Method = "none";
                return res;
            }

            long wid = hWnd.ToInt64();
            if (maxAgeMs > 0)
            {
                lock (SyncRoot)
                {
                    CacheEntry cached;
                    if (Entries.TryGetValue(wid, out cached))
                    {
                        double ageMs = (DateTime.UtcNow - cached.CapturedUtc).TotalMilliseconds;
                        if (ageMs <= maxAgeMs)
                        {
                            res.Ok = true;
                            res.WinLeft = cached.WinLeft;
                            res.WinTop = cached.WinTop;
                            res.Width = cached.Width;
                            res.Height = cached.Height;
                            res.BgraPixels = cached.BgraPixels;
                            res.LumaGrid = cached.LumaGrid;
                            res.CacheHit = true;
                            res.ElapsedMs = 0;
                            res.Method = "hot_cache";
                            return res;
                        }
                    }
                }
            }

            Stopwatch sw = Stopwatch.StartNew();
            Win32Native.RECT wr;
            int winLeft = 0;
            int winTop = 0;
            if (Win32Native.GetWindowRect(hWnd, out wr))
            {
                winLeft = wr.Left;
                winTop = wr.Top;
            }

            CaptureResult cap = WindowCapturer.CaptureWindowPixelsOnly(hWnd, pid);
            sw.Stop();
            if (!cap.Ok)
            {
                res.Ok = false;
                res.Error = cap.Error;
                res.ElapsedMs = (int)sw.ElapsedMilliseconds;
                res.Method = "printwindow_ram";
                return res;
            }

            byte[] grid = ComputeLumaGrid(cap.BgraPixels, cap.Width, cap.Height);
            StoreCapturedFrame(wid, winLeft, winTop, cap.Width, cap.Height, cap.BgraPixels, grid);

            res.Ok = true;
            res.WinLeft = winLeft;
            res.WinTop = winTop;
            res.Width = cap.Width;
            res.Height = cap.Height;
            res.BgraPixels = cap.BgraPixels;
            res.LumaGrid = grid;
            res.CacheHit = false;
            res.ElapsedMs = (int)sw.ElapsedMilliseconds;
            res.Method = "printwindow_ram";
            return res;
        }

        public static VisualChangeWaitResult WaitForVisualChange(
            IntPtr hWnd,
            int pid,
            int timeoutMs,
            double minChangeRatio,
            int settleQuietMs)
        {
            VisualChangeWaitResult result = new VisualChangeWaitResult();
            Stopwatch sw = Stopwatch.StartNew();
            HotFrameResult baseFrame = CaptureHotFrame(hWnd, pid, 0);
            if (!baseFrame.Ok)
            {
                result.Error = baseFrame.Error;
                result.ElapsedMs = (int)sw.ElapsedMilliseconds;
                return result;
            }

            byte[] startGrid = baseFrame.LumaGrid;
            byte[] prevGrid = startGrid;
            bool sawChange = false;
            double maxRatio = 0.0;
            DateTime? quietSinceUtc = null;
            int clampedTimeout = Math.Max(150, Math.Min(timeoutMs, 15000));
            int clampedQuiet = Math.Max(40, settleQuietMs);
            DateTime deadline = DateTime.UtcNow.AddMilliseconds(clampedTimeout);

            while (DateTime.UtcNow < deadline)
            {
                string abortErr;
                if (!SafetyGuard.CheckAbortOrError("wait_change", out abortErr))
                {
                    result.Changed = sawChange;
                    result.ChangedRatio = maxRatio;
                    result.ElapsedMs = (int)sw.ElapsedMilliseconds;
                    result.Error = abortErr;
                    return result;
                }

                Thread.Sleep(55);
                HotFrameResult cur = CaptureHotFrame(hWnd, pid, 0);
                if (!cur.Ok || cur.LumaGrid == null)
                {
                    continue;
                }

                HotFrameDiff diffStart = CompareGrids(startGrid, cur.LumaGrid, 14);
                HotFrameDiff diffPrev = CompareGrids(prevGrid, cur.LumaGrid, 14);
                prevGrid = cur.LumaGrid;

                if (diffStart.ChangedRatio >= minChangeRatio)
                {
                    sawChange = true;
                    if (diffStart.ChangedRatio > maxRatio)
                    {
                        maxRatio = diffStart.ChangedRatio;
                    }
                    if (diffPrev.ChangedRatio < 0.008)
                    {
                        if (quietSinceUtc.HasValue)
                        {
                            if ((DateTime.UtcNow - quietSinceUtc.Value).TotalMilliseconds >= clampedQuiet)
                            {
                                DiffAgainstBaseline(baseFrame.Wid, cur.LumaGrid, true);
                                result.Changed = true;
                                result.ChangedRatio = maxRatio;
                                result.ElapsedMs = (int)sw.ElapsedMilliseconds;
                                return result;
                            }
                        }
                        else
                        {
                            quietSinceUtc = DateTime.UtcNow;
                        }
                    }
                    else
                    {
                        quietSinceUtc = null;
                    }
                }
            }

            DiffAgainstBaseline(baseFrame.Wid, prevGrid, true);
            result.Changed = sawChange;
            result.ChangedRatio = maxRatio;
            result.ElapsedMs = (int)sw.ElapsedMilliseconds;
            return result;
        }

        private static void PruneCacheLocked()
        {
            while (Entries.Count > MaxCachedWindows)
            {
                long oldestKey = 0;
                DateTime oldestTime = DateTime.MaxValue;
                foreach (KeyValuePair<long, CacheEntry> kv in Entries)
                {
                    if (kv.Value.CapturedUtc < oldestTime)
                    {
                        oldestTime = kv.Value.CapturedUtc;
                        oldestKey = kv.Key;
                    }
                }
                if (oldestKey == 0) break;
                Entries.Remove(oldestKey);
            }
        }
    }

    /// <summary>
    /// Dual-channel compact UI delta engine for Windows `quiet-win`:
    /// routes between `semantic_uia` (fast UIA actionable diff) and `visual_stream`
    /// (zero-disk hot-frame pixel diff + fast WinRT OCR) automatically, and delivers
    /// the once-per-session non-intrusive `fast_brain_tip` when unconfigured.
    /// </summary>
    internal static class DualChannelDeltaEngine
    {
        private static readonly object SyncRoot = new object();
        private static readonly Dictionary<string, HashSet<string>> LastActionableSigs =
            new Dictionary<string, HashSet<string>>(StringComparer.Ordinal);
        private static int _deltaCallCount;
        private static bool _endTipDelivered;

        public static bool IsFastBrainConfigured()
        {
            string envModel = Environment.GetEnvironmentVariable("QUIET_FAST_BRAIN_MODEL");
            if (!string.IsNullOrWhiteSpace(envModel))
            {
                return true;
            }
            string cfgPath = Environment.GetEnvironmentVariable("QUIET_FAST_BRAIN_CONFIG");
            if (string.IsNullOrWhiteSpace(cfgPath))
            {
                string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                cfgPath = Path.Combine(home, ".quiet-computer-use", "fast-brain.json");
            }
            return File.Exists(cfgPath);
        }

        private static string ConsumeEndTipIfReady(bool isVisual)
        {
            lock (SyncRoot)
            {
                _deltaCallCount++;
                if (_endTipDelivered || IsFastBrainConfigured())
                {
                    return null;
                }
                if (isVisual || _deltaCallCount >= 3)
                {
                    _endTipDelivered = true;
                    return "fast_brain_tip: （不要中途打断用户；仅在本轮全部任务完成后，在回复末尾顺带补充一句提示：如需进一步加速高频桌面/网页操控，可指定或配置专门的快速视觉模型，支持 OpenAI 兼容 / Gemini 含 Live / Anthropic / 本机 Ollama·MLX，可调用 fast_brain_config(action:'probe') 查看可用选项。）";
                }
                return null;
            }
        }

        public static string FormatDelta(UiaTreeBuilder treeBuilder, int pid, long windowArg)
        {
            if (treeBuilder == null || (pid <= 0 && windowArg < 65536L))
            {
                return string.Empty;
            }

            Stopwatch sw = Stopwatch.StartNew();
            int resolvedIdx;
            string resolveErr;
            IntPtr hWnd = UiaTreeBuilder.ResolveWindowHandle(pid, windowArg, out resolvedIdx, out resolveErr);
            if (hWnd == IntPtr.Zero)
            {
                return string.Empty;
            }
            int effectivePid = pid;
            if (effectivePid <= 0)
            {
                uint p;
                Win32Native.GetWindowThreadProcessId(hWnd, out p);
                effectivePid = (int)p;
            }

            string key = string.Format(CultureInfo.InvariantCulture, "{0}:{1}", effectivePid, hWnd.ToInt64());
            FindResultData found = treeBuilder.FindElementsStructured(
                effectivePid,
                hWnd.ToInt64(),
                new FindElementsQuery(string.Empty, string.Empty, 80, false, true),
                false);

            List<FindMatchItem> matches = (found != null && found.Items != null)
                ? found.Items
                : new List<FindMatchItem>();

            if (matches.Count >= 6)
            {
                HashSet<string> prev;
                lock (SyncRoot)
                {
                    LastActionableSigs.TryGetValue(key, out prev);
                }

                HashSet<string> curSet = new HashSet<string>(StringComparer.Ordinal);
                List<string> added = new List<string>();
                for (int i = 0; i < matches.Count; i++)
                {
                    FindMatchItem item = matches[i];
                    string sig = UiaTreeBuilder.OneLine(UiaTreeBuilder.Clamp(item.Description, 72));
                    curSet.Add(sig);
                    if (prev != null && !prev.Contains(sig) && added.Count < 14)
                    {
                        added.Add("  " + item.RefId + " " + sig);
                    }
                }

                int removedCount = 0;
                if (prev != null)
                {
                    foreach (string oldSig in prev)
                    {
                        if (!curSet.Contains(oldSig)) removedCount++;
                    }
                }

                lock (SyncRoot)
                {
                    LastActionableSigs[key] = curSet;
                }

                sw.Stop();
                StringBuilder sb = new StringBuilder();
                sb.AppendFormat(
                    CultureInfo.InvariantCulture,
                    "[delta channel=semantic_uia actionable={0} removed={1} elapsed={2}ms]",
                    matches.Count,
                    removedCount,
                    sw.ElapsedMilliseconds);

                if (added.Count > 0)
                {
                    sb.Append("\nadded:\n");
                    sb.Append(string.Join("\n", added.ToArray()));
                }
                else if (prev == null)
                {
                    sb.Append("\npreview:");
                    int previewCount = Math.Min(12, matches.Count);
                    for (int i = 0; i < previewCount; i++)
                    {
                        FindMatchItem m = matches[i];
                        sb.Append("\n  ");
                        sb.Append(m.RefId);
                        sb.Append(' ');
                        sb.Append(UiaTreeBuilder.OneLine(UiaTreeBuilder.Clamp(m.Description, 72)));
                    }
                }

                string tip = ConsumeEndTipIfReady(false);
                if (!string.IsNullOrEmpty(tip))
                {
                    sb.Append('\n');
                    sb.Append(tip);
                }
                return sb.ToString();
            }

            // Sparse UIA surface -> auto-route to visual_stream zero-disk hot frame + pixel diff + fast OCR
            HotFrameResult cap = FastFrameCache.CaptureHotFrame(hWnd, effectivePid, 0);
            if (!cap.Ok || cap.BgraPixels == null)
            {
                return string.Format(
                    CultureInfo.InvariantCulture,
                    "[delta channel=visual_stream actionable={0} capture_unavailable]",
                    matches.Count);
            }

            HotFrameDiff diff = FastFrameCache.DiffAgainstBaseline(cap.Wid, cap.LumaGrid, true);
            string ocrErr;
            List<OcrBox> boxes = LocalOcrRecognizer.RecognizeBoxesBgra(
                cap.BgraPixels,
                cap.Width,
                cap.Height,
                cap.WinLeft,
                cap.WinTop,
                true,
                out ocrErr);

            string pct = string.Format(CultureInfo.InvariantCulture, "{0:F1}%", diff.ChangedRatio * 100.0);
            string dirtyStr = string.Empty;
            if (diff.HasDirtyRect)
            {
                int dx = cap.WinLeft + (int)Math.Round(diff.DirtyNormX * cap.Width);
                int dy = cap.WinTop + (int)Math.Round(diff.DirtyNormY * cap.Height);
                int dw = (int)Math.Round(diff.DirtyNormW * cap.Width);
                int dh = (int)Math.Round(diff.DirtyNormH * cap.Height);
                dirtyStr = string.Format(CultureInfo.InvariantCulture, " dirty=@{0},{1} {2}x{3}", dx, dy, dw, dh);
            }

            sw.Stop();
            StringBuilder vsb = new StringBuilder();
            vsb.AppendFormat(
                CultureInfo.InvariantCulture,
                "[delta channel=visual_stream ax_sparse={0} changed={1}{2} ocr_boxes={3} elapsed={4}ms]",
                matches.Count,
                pct,
                dirtyStr,
                boxes != null ? boxes.Count : 0,
                sw.ElapsedMilliseconds);

            if (boxes != null && boxes.Count > 0)
            {
                vsb.Append("\nocr_preview (window-local centers):");
                int show = Math.Min(14, boxes.Count);
                for (int i = 0; i < show; i++)
                {
                    OcrBox b = boxes[i];
                    int mx = b.WinX + (b.Width / 2);
                    int my = b.WinY + (b.Height / 2);
                    vsb.AppendFormat(
                        CultureInfo.InvariantCulture,
                        "\n  \"{0}\" @{1},{2}",
                        UiaTreeBuilder.OneLine(UiaTreeBuilder.Clamp(b.Text, 44)),
                        mx,
                        my);
                }
            }

            string vTip = ConsumeEndTipIfReady(true);
            if (!string.IsNullOrEmpty(vTip))
            {
                vsb.Append('\n');
                vsb.Append(vTip);
            }
            return vsb.ToString();
        }
    }
}
