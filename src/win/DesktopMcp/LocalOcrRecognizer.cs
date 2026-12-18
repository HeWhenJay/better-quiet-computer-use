using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows;
using System.Windows.Automation;
using QuietComputerUse.Common;
using Windows.Foundation;
using Windows.Globalization;
using Windows.Graphics.Imaging;
using Windows.Media.Ocr;
using Windows.Security.Cryptography;
using Windows.Storage.Streams;

namespace QuietComputerUse.DesktopMcp
{
    internal sealed class OcrBox
    {
        public string Text;
        public int WinX;
        public int WinY;
        public int Width;
        public int Height;
        public int ScreenX;
        public int ScreenY;
        public readonly List<OcrBox> Words = new List<OcrBox>();

        public int CenterX { get { return ScreenX + (Width / 2); } }
        public int CenterY { get { return ScreenY + (Height / 2); } }
    }

    internal sealed class OcrFindOutcome
    {
        public string Text;
        public string FirstRef;
        public string Error;
    }

    /// <summary>
    /// Windows offline OCR recognizer. WinRT bindings (Windows.Media.Ocr, Windows.Graphics.Imaging,
    /// and Type.GetType(..., WindowsRuntime) WinRT reflection) rely on the built-in .NET Framework 4.x CLR WinRT projection.
    /// </summary>
    internal static class LocalOcrRecognizer
    {
        private struct BgraImage
        {
            public readonly byte[] Pixels;
            public readonly int Width;
            public readonly int Height;

            public BgraImage(byte[] pixels, int width, int height)
            {
                Pixels = pixels;
                Width = width;
                Height = height;
            }
        }

        private struct ImageSize
        {
            public readonly int Width;
            public readonly int Height;

            public ImageSize(int width, int height)
            {
                Width = width;
                Height = height;
            }
        }

        private sealed class OcrBoxesAttempt
        {
            public List<OcrBox> Boxes;
            public string Error;
        }

        private const int OcrTimeoutMs = 15000;
        private const int FastOcrMaxDim = 1280;
        private static readonly object EngineLock = new object();
        private static OcrEngine _cachedEngine;
        private static bool _engineInitialized;

        public static string GetActiveOcrLanguageInfo()
        {
            string info = RunOnMtaThread(
                delegate() { return ProbeOcrLanguagesOnMta(); },
                5000,
                "(OCR probe timeout)",
                "(OCR unavailable: {0})");

            return string.IsNullOrEmpty(info) ? "(OCR probe failed)" : info;
        }

        public static string RecognizeBgra(byte[] bgra, int width, int height)
        {
            return RecognizeBgra(bgra, width, height, false);
        }

        public static string RecognizeBgra(byte[] bgra, int width, int height, bool fast)
        {
            string error;
            List<OcrBox> boxes = RecognizeBoxesBgra(bgra, width, height, 0, 0, fast, out error);
            if (!string.IsNullOrEmpty(error))
            {
                return error;
            }
            if (boxes.Count == 0)
            {
                return "(no text recognized)";
            }

            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < boxes.Count; i++)
            {
                if (i > 0) sb.Append('\n');
                sb.Append(boxes[i].Text);
            }
            return sb.ToString();
        }

        public static List<OcrBox> RecognizeBoxesBgra(
            byte[] bgra,
            int width,
            int height,
            int winLeft,
            int winTop,
            out string error)
        {
            return RecognizeBoxesBgra(bgra, width, height, winLeft, winTop, false, out error);
        }

        public static List<OcrBox> RecognizeBoxesBgra(
            byte[] bgra,
            int width,
            int height,
            int winLeft,
            int winTop,
            bool fast,
            out string error)
        {
            error = null;
            if (bgra == null || width <= 0 || height <= 0)
            {
                error = "(OCR failed: empty image buffer)";
                return new List<OcrBox>();
            }

            OcrBoxesAttempt attempt = RunBoxesOnMtaThread(bgra, width, height, winLeft, winTop, fast);
            error = attempt.Error;
            return attempt.Boxes ?? new List<OcrBox>();
        }

        public static string FormatBoxes(List<OcrBox> boxes)
        {
            if (boxes == null || boxes.Count == 0)
            {
                return "(no text recognized)";
            }
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < boxes.Count; i++)
            {
                OcrBox box = boxes[i];
                if (i > 0) sb.Append('\n');
                sb.Append(string.Format(
                    "{0} [{1},{2},{3},{4}]",
                    box.Text,
                    box.ScreenX,
                    box.ScreenY,
                    box.Width,
                    box.Height));
            }
            return sb.ToString();
        }

        public static OcrFindOutcome ExecuteOcrFind(
            ElementRegistry registry,
            int pid,
            long windowArg,
            string query,
            int matchIndex,
            bool resolveAx,
            bool highlight,
            int limit)
        {
            return ExecuteOcrFind(registry, pid, windowArg, query, matchIndex, resolveAx, highlight, limit, true);
        }

        public static OcrFindOutcome ExecuteOcrFind(
            ElementRegistry registry,
            int pid,
            long windowArg,
            string query,
            int matchIndex,
            bool resolveAx,
            bool highlight,
            int limit,
            bool fast)
        {
            OcrFindOutcome outcome = new OcrFindOutcome();

            int resolvedIdx;
            string resolveErr;
            IntPtr hWnd = UiaTreeBuilder.ResolveWindowHandle(pid, windowArg, out resolvedIdx, out resolveErr);
            if (hWnd == IntPtr.Zero)
            {
                outcome.Error = resolveErr;
                return outcome;
            }

            int effectivePid = pid > 0 ? pid : ResolvePidFromHwnd(hWnd);
            HotFrameResult hot = FastFrameCache.CaptureHotFrame(hWnd, effectivePid, fast ? 120 : 0);
            if (!hot.Ok)
            {
                outcome.Error = hot.Error;
                return outcome;
            }

            string ocrErr;
            List<OcrBox> boxes = RecognizeBoxesBgra(
                hot.BgraPixels,
                hot.Width,
                hot.Height,
                hot.WinLeft,
                hot.WinTop,
                fast,
                out ocrErr);
            if (!string.IsNullOrEmpty(ocrErr))
            {
                outcome.Error = "ERROR: " + ocrErr;
                return outcome;
            }
            if (boxes.Count == 0)
            {
                outcome.Error = "ERROR: OCR recognized 0 text lines in window 0x" + hWnd.ToInt64().ToString("X");
                return outcome;
            }

            int clampedLimit = Math.Max(1, Math.Min(limit <= 0 ? 15 : limit, 100));
            string trimmedQuery = (query ?? string.Empty).Trim();

            if (trimmedQuery.Length == 0)
            {
                return BuildListAllOutcome(registry, boxes, clampedLimit, effectivePid, hWnd, resolveAx, highlight);
            }

            List<OcrBox> matches = FindMatchingBoxes(boxes, trimmedQuery);
            if (matches.Count == 0)
            {
                outcome.Error = BuildNoMatchError(trimmedQuery, boxes);
                return outcome;
            }

            int selectedIndex = matchIndex;
            if (selectedIndex < 0 || selectedIndex >= matches.Count)
            {
                outcome.Error = string.Format(
                    "ERROR: match_index {0} out of range (0..{1}) for query \"{2}\"",
                    selectedIndex,
                    matches.Count - 1,
                    trimmedQuery);
                return outcome;
            }

            OcrBox primary = matches[selectedIndex];
            string resolvedRef = string.Empty;
            string axDesc = string.Empty;
            if (resolveAx)
            {
                resolvedRef = TryResolveElementAtPoint(registry, primary.CenterX, primary.CenterY, effectivePid, hWnd, out axDesc);
            }

            int[] rectArr = new int[] { primary.ScreenX, primary.ScreenY, primary.Width, primary.Height };
            CursorReporter.ReportPointAction(
                highlight ? "highlight" : "ocr_find",
                effectivePid,
                hWnd,
                primary.CenterX,
                primary.CenterY,
                rectArr,
                "OCR: " + UiaTreeBuilder.Clamp(primary.Text, 24));

            outcome.FirstRef = resolvedRef;
            outcome.Text = FormatOcrFindResult(matches, selectedIndex, clampedLimit, resolvedRef, axDesc);
            return outcome;
        }

        private static OcrFindOutcome BuildListAllOutcome(
            ElementRegistry registry,
            List<OcrBox> boxes,
            int limit,
            int pid,
            IntPtr hWnd,
            bool resolveAx,
            bool highlight)
        {
            OcrFindOutcome outcome = new OcrFindOutcome();
            int count = Math.Min(limit, boxes.Count);
            List<string> lines = new List<string>();
            lines.Add(string.Format("ocr_find: {0} lines total, showing top {1}:", boxes.Count, count));

            for (int i = 0; i < count; i++)
            {
                OcrBox box = boxes[i];
                string refSuffix = string.Empty;
                if (i == 0 && resolveAx)
                {
                    string unusedDesc;
                    string firstRef = TryResolveElementAtPoint(registry, box.CenterX, box.CenterY, pid, hWnd, out unusedDesc);
                    if (!string.IsNullOrEmpty(firstRef))
                    {
                        outcome.FirstRef = firstRef;
                        refSuffix = " -> " + firstRef;
                    }
                }
                lines.Add(string.Format(
                    "[{0}] \"{1}\" [{2},{3},{4},{5}] center=({6},{7}){8}",
                    i,
                    box.Text,
                    box.ScreenX,
                    box.ScreenY,
                    box.Width,
                    box.Height,
                    box.CenterX,
                    box.CenterY,
                    refSuffix));
            }

            OcrBox first = boxes[0];
            CursorReporter.ReportPointAction(
                highlight ? "highlight" : "ocr_find",
                pid,
                hWnd,
                first.CenterX,
                first.CenterY,
                new int[] { first.ScreenX, first.ScreenY, first.Width, first.Height },
                "OCR 列表");

            outcome.Text = string.Join("\n", lines.ToArray());
            return outcome;
        }

        private static string FormatOcrFindResult(
            List<OcrBox> matches,
            int selectedIndex,
            int limit,
            string resolvedRef,
            string axDesc)
        {
            OcrBox primary = matches[selectedIndex];
            List<string> lines = new List<string>();
            lines.Add(string.Format(
                "ocr_find: {0} match(es), selected [{1}] \"{2}\" [{3},{4},{5},{6}] center=({7},{8})",
                matches.Count,
                selectedIndex,
                primary.Text,
                primary.ScreenX,
                primary.ScreenY,
                primary.Width,
                primary.Height,
                primary.CenterX,
                primary.CenterY));

            if (!string.IsNullOrEmpty(resolvedRef))
            {
                lines.Add(string.Format("resolved_ref: {0} {1}", resolvedRef, axDesc));
            }
            else
            {
                lines.Add("resolved_ref: (none; use press with pid + x/y coord_space='screen')");
            }

            int showCount = Math.Min(limit, matches.Count);
            for (int i = 0; i < showCount; i++)
            {
                OcrBox match = matches[i];
                lines.Add(string.Format(
                    "[{0}] \"{1}\" [{2},{3},{4},{5}] center=({6},{7})",
                    i,
                    match.Text,
                    match.ScreenX,
                    match.ScreenY,
                    match.Width,
                    match.Height,
                    match.CenterX,
                    match.CenterY));
            }
            return string.Join("\n", lines.ToArray());
        }

        private static List<OcrBox> FindMatchingBoxes(List<OcrBox> boxes, string query)
        {
            List<OcrBox> matches = new List<OcrBox>();
            string normQuery = NormalizeFuzzyToken(query);

            for (int i = 0; i < boxes.Count; i++)
            {
                OcrBox line = boxes[i];
                if (!IsLineMatch(line.Text, query, normQuery))
                {
                    continue;
                }

                OcrBox narrowed = TryNarrowToMatchingWordSpan(line, query, normQuery);
                matches.Add(narrowed ?? line);
            }
            return matches;
        }

        private static bool IsLineMatch(string candidateText, string rawQuery, string normQuery)
        {
            if (string.IsNullOrEmpty(candidateText))
            {
                return false;
            }
            if (candidateText.IndexOf(rawQuery, StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return true;
            }
            if (string.IsNullOrEmpty(normQuery))
            {
                return false;
            }
            string normCandidate = NormalizeFuzzyToken(candidateText);
            return normCandidate.IndexOf(normQuery, StringComparison.OrdinalIgnoreCase) >= 0;
        }

        private static OcrBox TryNarrowToMatchingWordSpan(OcrBox line, string rawQuery, string normQuery)
        {
            if (line.Words == null || line.Words.Count <= 1)
            {
                return null;
            }

            for (int i = 0; i < line.Words.Count; i++)
            {
                OcrBox word = line.Words[i];
                if (IsLineMatch(word.Text, rawQuery, normQuery))
                {
                    return word;
                }
            }

            for (int start = 0; start < line.Words.Count; start++)
            {
                StringBuilder combined = new StringBuilder();
                int minWinX = int.MaxValue;
                int minWinY = int.MaxValue;
                int maxWinR = int.MinValue;
                int maxWinB = int.MinValue;
                int minScrX = int.MaxValue;
                int minScrY = int.MaxValue;

                for (int end = start; end < line.Words.Count && end < start + 6; end++)
                {
                    OcrBox w = line.Words[end];
                    if (end > start) combined.Append(' ');
                    combined.Append(w.Text);

                    if (w.WinX < minWinX) minWinX = w.WinX;
                    if (w.WinY < minWinY) minWinY = w.WinY;
                    if (w.WinX + w.Width > maxWinR) maxWinR = w.WinX + w.Width;
                    if (w.WinY + w.Height > maxWinB) maxWinB = w.WinY + w.Height;
                    if (w.ScreenX < minScrX) minScrX = w.ScreenX;
                    if (w.ScreenY < minScrY) minScrY = w.ScreenY;

                    string spanText = combined.ToString();
                    if (IsLineMatch(spanText, rawQuery, normQuery))
                    {
                        OcrBox spanBox = new OcrBox();
                        spanBox.Text = spanText;
                        spanBox.WinX = minWinX;
                        spanBox.WinY = minWinY;
                        spanBox.Width = Math.Max(1, maxWinR - minWinX);
                        spanBox.Height = Math.Max(1, maxWinB - minWinY);
                        spanBox.ScreenX = minScrX;
                        spanBox.ScreenY = minScrY;
                        return spanBox;
                    }
                }
            }
            return null;
        }

        private static string NormalizeFuzzyToken(string text)
        {
            if (string.IsNullOrEmpty(text))
            {
                return string.Empty;
            }
            StringBuilder sb = new StringBuilder(text.Length);
            for (int i = 0; i < text.Length; i++)
            {
                char ch = text[i];
                if (char.IsWhiteSpace(ch) || IsIgnoredPunctuation(ch))
                {
                    continue;
                }
                sb.Append(char.ToLowerInvariant(ch));
            }
            return sb.ToString();
        }

        private static bool IsIgnoredPunctuation(char ch)
        {
            return ch == '-' || ch == '_' || ch == ':' || ch == '\uFF1A'
                || ch == '.' || ch == ',' || ch == '\uFF0C' || ch == '\u3002'
                || ch == '|' || ch == '/' || ch == '(' || ch == ')'
                || ch == '[' || ch == ']' || ch == '\u3010' || ch == '\u3011'
                || ch == '\uFF08' || ch == '\uFF09' || ch == '"' || ch == '\'';
        }

        private static string BuildNoMatchError(string query, List<OcrBox> boxes)
        {
            StringBuilder sb = new StringBuilder();
            sb.Append("ERROR: ocr_find matched 0 lines for query \"");
            sb.Append(query);
            sb.Append("\". Sample OCR lines:");
            int sampleCount = Math.Min(10, boxes.Count);
            for (int i = 0; i < sampleCount; i++)
            {
                sb.Append('\n');
                sb.Append("  - ");
                sb.Append(boxes[i].Text);
            }
            return sb.ToString();
        }

        private static string TryResolveElementAtPoint(
            ElementRegistry registry,
            int screenX,
            int screenY,
            int pid,
            IntPtr hWnd,
            out string description)
        {
            description = string.Empty;
            if (registry == null)
            {
                return string.Empty;
            }

            AutomationElement el = FromPointStaSafe(screenX, screenY);
            if (el == null)
            {
                return string.Empty;
            }

            try
            {
                string role = "Element";
                ControlType ct = el.Current.ControlType;
                if (ct != null && !string.IsNullOrEmpty(ct.ProgrammaticName))
                {
                    role = ct.ProgrammaticName.Replace("ControlType.", string.Empty);
                }
                string name = UiaTreeBuilder.OneLine(el.Current.Name);
                description = string.IsNullOrEmpty(name)
                    ? role
                    : (role + " \"" + UiaTreeBuilder.Clamp(name, 80) + "\"");
                return registry.Register(el, description, pid, hWnd);
            }
            catch (ElementNotAvailableException)
            {
                return string.Empty;
            }
            catch (InvalidOperationException)
            {
                return string.Empty;
            }
            catch (COMException)
            {
                return string.Empty;
            }
        }

        private static AutomationElement FromPointStaSafe(int screenX, int screenY)
        {
            if (Thread.CurrentThread.GetApartmentState() == ApartmentState.STA)
            {
                return CallFromPointSafe(screenX, screenY);
            }

            AutomationElement found = null;
            Thread sta = new Thread(delegate()
            {
                found = CallFromPointSafe(screenX, screenY);
            });
            sta.SetApartmentState(ApartmentState.STA);
            sta.IsBackground = true;
            sta.Start();
            sta.Join(2500);
            return found;
        }

        private static AutomationElement CallFromPointSafe(int screenX, int screenY)
        {
            try
            {
                return AutomationElement.FromPoint(new System.Windows.Point(screenX, screenY));
            }
            catch (ElementNotAvailableException)
            {
                return null;
            }
            catch (InvalidOperationException)
            {
                return null;
            }
            catch (COMException)
            {
                return null;
            }
        }

        private static OcrBoxesAttempt RunBoxesOnMtaThread(
            byte[] bgra,
            int width,
            int height,
            int winLeft,
            int winTop,
            bool fast)
        {
            OcrBoxesAttempt attempt = new OcrBoxesAttempt();
            Exception threadEx = null;

            Thread worker = new Thread(delegate()
            {
                try
                {
                    string err;
                    attempt.Boxes = RecognizeBoxesOnMta(bgra, width, height, winLeft, winTop, fast, out err);
                    attempt.Error = err;
                }
                catch (Exception ex)
                {
                    threadEx = ex;
                }
            });
            worker.SetApartmentState(ApartmentState.MTA);
            worker.IsBackground = true;
            worker.Start();

            if (!worker.Join(OcrTimeoutMs))
            {
                attempt.Error = "(OCR timeout after 15s)";
                return attempt;
            }
            if (threadEx != null)
            {
                attempt.Error = "(OCR error: " + threadEx.Message + ")";
            }
            return attempt;
        }

        private static string RunOnMtaThread(
            Func<string> work,
            int timeoutMs,
            string timeoutMessage,
            string errorFormat)
        {
            string result = null;
            Exception threadEx = null;

            Thread worker = new Thread(delegate()
            {
                try
                {
                    result = work();
                }
                catch (Exception ex)
                {
                    threadEx = ex;
                }
            });
            worker.SetApartmentState(ApartmentState.MTA);
            worker.IsBackground = true;
            worker.Start();

            if (!worker.Join(timeoutMs))
            {
                return timeoutMessage;
            }
            if (threadEx != null)
            {
                return string.Format(errorFormat, threadEx.Message);
            }
            return result;
        }

        private static string ProbeOcrLanguagesOnMta()
        {
            OcrEngine engine = CreatePreferredEngine();
            IReadOnlyList<Language> langs = OcrEngine.AvailableRecognizerLanguages;
            List<string> tags = new List<string>();
            for (int i = 0; i < langs.Count; i++)
            {
                tags.Add(langs[i].LanguageTag);
            }
            if (engine == null)
            {
                return "none (no OCR language packs installed)";
            }
            return string.Format("{0} (available: {1})",
                engine.RecognizerLanguage.LanguageTag,
                string.Join(", ", tags.ToArray()));
        }

        private static List<OcrBox> RecognizeBoxesOnMta(
            byte[] bgra,
            int width,
            int height,
            int winLeft,
            int winTop,
            bool fast,
            out string error)
        {
            error = null;
            OcrEngine engine = GetOrCreatePreferredEngine();
            if (engine == null)
            {
                error = "(OCR unavailable: no Windows OCR language packs installed)";
                return new List<OcrBox>();
            }

            int targetW = width;
            int targetH = height;
            byte[] pixels = bgra;
            int maxDim = (int)OcrEngine.MaxImageDimension;
            if (fast && (maxDim <= 0 || FastOcrMaxDim < maxDim))
            {
                maxDim = FastOcrMaxDim;
            }
            if (maxDim > 0 && (width > maxDim || height > maxDim))
            {
                double scale = Math.Min((double)maxDim / width, (double)maxDim / height);
                targetW = Math.Max(1, (int)(width * scale));
                targetH = Math.Max(1, (int)(height * scale));
                pixels = DownscaleBgraBilinear(
                    new BgraImage(bgra, width, height),
                    new ImageSize(targetW, targetH));
            }

            double invScaleX = targetW > 0 ? (double)width / targetW : 1.0;
            double invScaleY = targetH > 0 ? (double)height / targetH : 1.0;

            IBuffer buffer = CryptographicBuffer.CreateFromByteArray(pixels);
            using (SoftwareBitmap bitmap = SoftwareBitmap.CreateCopyFromBuffer(
                buffer,
                BitmapPixelFormat.Bgra8,
                targetW,
                targetH,
                BitmapAlphaMode.Premultiplied))
            {
                OcrResult ocrResult = AwaitOcrOperation(engine.RecognizeAsync(bitmap));
                return ExtractBoxesFromResult(ocrResult, invScaleX, invScaleY, winLeft, winTop);
            }
        }

        private static List<OcrBox> ExtractBoxesFromResult(
            OcrResult ocrResult,
            double invScaleX,
            double invScaleY,
            int winLeft,
            int winTop)
        {
            List<OcrBox> boxes = new List<OcrBox>();
            if (ocrResult == null || ocrResult.Lines == null)
            {
                return boxes;
            }

            for (int i = 0; i < ocrResult.Lines.Count; i++)
            {
                OcrLine line = ocrResult.Lines[i];
                if (line == null || string.IsNullOrWhiteSpace(line.Text))
                {
                    continue;
                }

                OcrBox lineBox = BuildLineBox(line, invScaleX, invScaleY, winLeft, winTop);
                boxes.Add(lineBox);
            }

            boxes.Sort(delegate(OcrBox left, OcrBox right)
            {
                if (Math.Abs(left.WinY - right.WinY) > 8)
                {
                    return left.WinY.CompareTo(right.WinY);
                }
                return left.WinX.CompareTo(right.WinX);
            });
            return boxes;
        }

        private static OcrBox BuildLineBox(
            OcrLine line,
            double invScaleX,
            double invScaleY,
            int winLeft,
            int winTop)
        {
            OcrBox lineBox = new OcrBox();
            lineBox.Text = line.Text.Trim();

            double minX = double.MaxValue;
            double minY = double.MaxValue;
            double maxR = double.MinValue;
            double maxB = double.MinValue;

            if (line.Words != null)
            {
                for (int wIdx = 0; wIdx < line.Words.Count; wIdx++)
                {
                    OcrWord word = line.Words[wIdx];
                    if (word == null)
                    {
                        continue;
                    }

                    Windows.Foundation.Rect wr = word.BoundingRect;
                    double wx = wr.X * invScaleX;
                    double wy = wr.Y * invScaleY;
                    double ww = wr.Width * invScaleX;
                    double wh = wr.Height * invScaleY;

                    if (wx < minX) minX = wx;
                    if (wy < minY) minY = wy;
                    if (wx + ww > maxR) maxR = wx + ww;
                    if (wy + wh > maxB) maxB = wy + wh;

                    OcrBox wordBox = new OcrBox();
                    wordBox.Text = word.Text ?? string.Empty;
                    wordBox.WinX = (int)Math.Round(wx);
                    wordBox.WinY = (int)Math.Round(wy);
                    wordBox.Width = Math.Max(1, (int)Math.Round(ww));
                    wordBox.Height = Math.Max(1, (int)Math.Round(wh));
                    wordBox.ScreenX = winLeft + wordBox.WinX;
                    wordBox.ScreenY = winTop + wordBox.WinY;
                    lineBox.Words.Add(wordBox);
                }
            }

            if (minX < double.MaxValue)
            {
                lineBox.WinX = (int)Math.Round(minX);
                lineBox.WinY = (int)Math.Round(minY);
                lineBox.Width = Math.Max(1, (int)Math.Round(maxR - minX));
                lineBox.Height = Math.Max(1, (int)Math.Round(maxB - minY));
            }
            lineBox.ScreenX = winLeft + lineBox.WinX;
            lineBox.ScreenY = winTop + lineBox.WinY;
            return lineBox;
        }

        private static OcrResult AwaitOcrOperation(IAsyncOperation<OcrResult> op)
        {
            ManualResetEvent done = new ManualResetEvent(false);
            AsyncStatus finalStatus = AsyncStatus.Started;
            int closed = 0;

            op.Completed = delegate(IAsyncOperation<OcrResult> asyncInfo, AsyncStatus status)
            {
                finalStatus = status;
                if (Interlocked.CompareExchange(ref closed, 0, 0) == 0)
                {
                    try
                    {
                        done.Set();
                    }
                    catch (ObjectDisposedException)
                    {
                    }
                }
            };

            try
            {
                if (!done.WaitOne(OcrTimeoutMs))
                {
                    op.Cancel();
                    throw new TimeoutException("WinRT OCR operation timed out");
                }
            }
            finally
            {
                Interlocked.Exchange(ref closed, 1);
                done.Dispose();
            }

            if (finalStatus == AsyncStatus.Error)
            {
                Exception err = op.ErrorCode;
                throw (err != null ? err : new InvalidOperationException("WinRT OCR failed"));
            }
            if (finalStatus == AsyncStatus.Canceled)
            {
                throw new OperationCanceledException("WinRT OCR canceled");
            }
            return op.GetResults();
        }

        private static OcrEngine GetOrCreatePreferredEngine()
        {
            lock (EngineLock)
            {
                if (_engineInitialized)
                {
                    return _cachedEngine;
                }
                _cachedEngine = CreatePreferredEngine();
                _engineInitialized = true;
                return _cachedEngine;
            }
        }

        private static OcrEngine CreatePreferredEngine()
        {
            IReadOnlyList<Language> available = OcrEngine.AvailableRecognizerLanguages;
            string[] preferredTags = new string[] { "zh-Hans-CN", "zh-CN" };

            for (int p = 0; p < preferredTags.Length; p++)
            {
                for (int i = 0; i < available.Count; i++)
                {
                    if (string.Equals(available[i].LanguageTag, preferredTags[p], StringComparison.OrdinalIgnoreCase))
                    {
                        OcrEngine engine = OcrEngine.TryCreateFromLanguage(available[i]);
                        if (engine != null) return engine;
                    }
                }
            }

            OcrEngine profileEngine = OcrEngine.TryCreateFromUserProfileLanguages();
            if (profileEngine != null)
            {
                return profileEngine;
            }

            for (int i = 0; i < available.Count; i++)
            {
                OcrEngine fallback = OcrEngine.TryCreateFromLanguage(available[i]);
                if (fallback != null) return fallback;
            }
            return null;
        }

        private static byte[] DownscaleBgraBilinear(BgraImage source, ImageSize target)
        {
            byte[] src = source.Pixels;
            int srcW = source.Width;
            int srcH = source.Height;
            int dstW = target.Width;
            int dstH = target.Height;

            byte[] dst = new byte[dstW * dstH * 4];
            double xRatio = srcW > 1 && dstW > 1 ? (double)(srcW - 1) / (dstW - 1) : 0.0;
            double yRatio = srcH > 1 && dstH > 1 ? (double)(srcH - 1) / (dstH - 1) : 0.0;

            for (int dy = 0; dy < dstH; dy++)
            {
                double sy = dy * yRatio;
                int y0 = (int)sy;
                int y1 = y0 + 1 < srcH ? y0 + 1 : y0;
                double wy = sy - y0;

                for (int dx = 0; dx < dstW; dx++)
                {
                    double sx = dx * xRatio;
                    int x0 = (int)sx;
                    int x1 = x0 + 1 < srcW ? x0 + 1 : x0;
                    double wx = sx - x0;

                    int i00 = (y0 * srcW + x0) * 4;
                    int i10 = (y0 * srcW + x1) * 4;
                    int i01 = (y1 * srcW + x0) * 4;
                    int i11 = (y1 * srcW + x1) * 4;
                    int outIdx = (dy * dstW + dx) * 4;

                    for (int ch = 0; ch < 3; ch++)
                    {
                        double top = src[i00 + ch] * (1.0 - wx) + src[i10 + ch] * wx;
                        double bot = src[i01 + ch] * (1.0 - wx) + src[i11 + ch] * wx;
                        double val = top * (1.0 - wy) + bot * wy;
                        int iv = (int)Math.Round(val);
                        if (iv < 0) iv = 0;
                        if (iv > 255) iv = 255;
                        dst[outIdx + ch] = (byte)iv;
                    }
                    dst[outIdx + 3] = 0xFF;
                }
            }
            return dst;
        }

        private static int ResolvePidFromHwnd(IntPtr hWnd)
        {
            uint pid;
            Win32Native.GetWindowThreadProcessId(hWnd, out pid);
            return (int)pid;
        }
    }
}
