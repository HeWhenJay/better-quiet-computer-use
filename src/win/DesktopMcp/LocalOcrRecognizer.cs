using System;
using System.Collections.Generic;
using System.Text;
using System.Threading;
using Windows.Foundation;
using Windows.Globalization;
using Windows.Graphics.Imaging;
using Windows.Media.Ocr;
using Windows.Security.Cryptography;
using Windows.Storage.Streams;

namespace QuietComputerUse.DesktopMcp
{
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

        private const int OcrTimeoutMs = 15000;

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
            if (bgra == null || width <= 0 || height <= 0)
            {
                return "(OCR failed: empty image buffer)";
            }

            string recognized = RunOnMtaThread(
                delegate() { return RecognizeOnMta(bgra, width, height); },
                OcrTimeoutMs,
                "(OCR timeout after 15s)",
                "(OCR error: {0})");

            return string.IsNullOrEmpty(recognized) ? "(no text recognized)" : recognized;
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

        private static string RecognizeOnMta(byte[] bgra, int width, int height)
        {
            OcrEngine engine = CreatePreferredEngine();
            if (engine == null)
            {
                return "(OCR unavailable: no Windows OCR language packs installed)";
            }

            int targetW = width;
            int targetH = height;
            byte[] pixels = bgra;
            int maxDim = (int)OcrEngine.MaxImageDimension;
            if (maxDim > 0 && (width > maxDim || height > maxDim))
            {
                double scale = Math.Min((double)maxDim / width, (double)maxDim / height);
                targetW = Math.Max(1, (int)(width * scale));
                targetH = Math.Max(1, (int)(height * scale));
                pixels = DownscaleBgraBilinear(
                    new BgraImage(bgra, width, height),
                    new ImageSize(targetW, targetH));
            }

            IBuffer buffer = CryptographicBuffer.CreateFromByteArray(pixels);
            using (SoftwareBitmap bitmap = SoftwareBitmap.CreateCopyFromBuffer(
                buffer,
                BitmapPixelFormat.Bgra8,
                targetW,
                targetH,
                BitmapAlphaMode.Premultiplied))
            {
                OcrResult ocrResult = AwaitOcrOperation(engine.RecognizeAsync(bitmap));
                return FormatOcrLines(ocrResult);
            }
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

        private static string FormatOcrLines(OcrResult ocrResult)
        {
            if (ocrResult == null || ocrResult.Lines == null || ocrResult.Lines.Count == 0)
            {
                return "(no text recognized)";
            }

            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < ocrResult.Lines.Count; i++)
            {
                if (i > 0) sb.Append('\n');
                sb.Append(ocrResult.Lines[i].Text);
            }
            return sb.ToString();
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
    }
}
