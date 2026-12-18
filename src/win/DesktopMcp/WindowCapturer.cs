using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    internal sealed class CaptureResult
    {
        public bool Ok { get; private set; }
        public byte[] BgraPixels { get; private set; }
        public int Width { get; private set; }
        public int Height { get; private set; }
        public string SavedPath { get; private set; }
        public string Error { get; private set; }

        private CaptureResult()
        {
        }

        public static CaptureResult Success(byte[] bgraPixels, int width, int height, string savedPath)
        {
            CaptureResult res = new CaptureResult();
            res.Ok = true;
            res.BgraPixels = bgraPixels;
            res.Width = width;
            res.Height = height;
            res.SavedPath = savedPath;
            return res;
        }

        public static CaptureResult Fail(string error)
        {
            CaptureResult res = new CaptureResult();
            res.Ok = false;
            res.Error = error;
            return res;
        }
    }

    internal static class WindowCapturer
    {
        private const int PrintWindowTimeoutMs = 1500;

        public static string GetDefaultShotPath(int pid, IntPtr hWnd)
        {
            return Path.Combine(
                Path.GetTempPath(),
                string.Format("quiet-win-{0}-{1}.png", pid, hWnd.ToInt64()));
        }

        public static CaptureResult CaptureWindowPixelsOnly(IntPtr hWnd, int pid)
        {
            if (!Win32Native.IsWindow(hWnd))
            {
                return CaptureResult.Fail("ERROR: invalid window handle");
            }
            if (Win32Native.IsWindowCloaked(hWnd))
            {
                return CaptureResult.Fail("ERROR: window is cloaked/suspended by DWM and has no renderable surface");
            }
            if (Win32Native.IsIconic(hWnd))
            {
                return CaptureResult.Fail("ERROR: window is minimized (IsIconic); restore it or wake via `quietwin moveinto` first");
            }

            Win32Native.RECT rect;
            if (!Win32Native.GetWindowRect(hWnd, out rect))
            {
                return CaptureResult.Fail("ERROR: GetWindowRect failed (win32=" + Marshal.GetLastWin32Error() + ")");
            }

            int width = rect.Width;
            int height = rect.Height;
            if (width <= 0 || height <= 0)
            {
                return CaptureResult.Fail(string.Format("ERROR: window has non-positive size ({0}x{1})", width, height));
            }

            CaptureResult grabbed = GrabPrintWindowPixels(hWnd, width, height);
            if (!grabbed.Ok)
            {
                return grabbed;
            }

            byte[] pixels = grabbed.BgraPixels;
            if (IsAllBlackGrid(pixels, width, height))
            {
                return CaptureResult.Fail("ERROR: PrintWindow returned an all-black DirectComposition surface; for browser pages use quiet-browser");
            }

            ForceOpaqueAlpha(pixels);
            return CaptureResult.Success(pixels, width, height, null);
        }

        public static CaptureResult CaptureWindow(IntPtr hWnd, int pid, string savePath)
        {
            CaptureResult mem = CaptureWindowPixelsOnly(hWnd, pid);
            if (!mem.Ok)
            {
                return mem;
            }

            Win32Native.RECT rect;
            int winLeft = 0;
            int winTop = 0;
            if (Win32Native.GetWindowRect(hWnd, out rect))
            {
                winLeft = rect.Left;
                winTop = rect.Top;
            }
            FastFrameCache.StoreCapturedFrame(hWnd.ToInt64(), winLeft, winTop, mem.Width, mem.Height, mem.BgraPixels, null);

            string resolvedPath = string.IsNullOrWhiteSpace(savePath)
                ? GetDefaultShotPath(pid, hWnd)
                : savePath.Trim();

            string saveError = SaveBgraAsPng(mem.BgraPixels, mem.Width, mem.Height, resolvedPath);
            if (saveError != null)
            {
                return CaptureResult.Fail(saveError);
            }
            return CaptureResult.Success(mem.BgraPixels, mem.Width, mem.Height, resolvedPath);
        }

        private static CaptureResult GrabPrintWindowPixels(IntPtr hWnd, int width, int height)
        {
            ManualResetEvent done = new ManualResetEvent(false);
            int[] refCount = new int[] { 2 };
            int[] ownership = new int[] { 0 };
            Bitmap capturedBmp = null;
            string workerError = null;

            Thread worker = new Thread(delegate()
            {
                Bitmap localBmp = null;
                try
                {
                    localBmp = new Bitmap(width, height, PixelFormat.Format32bppArgb);
                    bool printOk;
                    using (Graphics g = Graphics.FromImage(localBmp))
                    {
                        IntPtr hdc = g.GetHdc();
                        try
                        {
                            printOk = Win32Native.PrintWindow(hWnd, hdc, Win32Native.PW_RENDERFULLCONTENT);
                            if (!printOk)
                            {
                                workerError = "ERROR: PrintWindow failed (win32=" + Marshal.GetLastWin32Error() + ")";
                            }
                        }
                        finally
                        {
                            g.ReleaseHdc(hdc);
                        }
                    }

                    if (printOk)
                    {
                        capturedBmp = localBmp;
                        if (Interlocked.CompareExchange(ref ownership[0], 1, 0) == 0)
                        {
                            // Main thread has not timed out; transfer Bitmap ownership to main thread.
                            localBmp = null;
                        }
                        else
                        {
                            // Main thread already timed out and abandoned ownership; worker disposes localBmp.
                            capturedBmp = null;
                        }
                    }
                    else
                    {
                        Interlocked.CompareExchange(ref ownership[0], 1, 0);
                    }
                }
                catch (Exception ex)
                {
                    workerError = "ERROR: PrintWindow failed (" + ex.Message + ")";
                    Interlocked.CompareExchange(ref ownership[0], 1, 0);
                }
                finally
                {
                    if (localBmp != null)
                    {
                        localBmp.Dispose();
                    }
                    done.Set();
                    if (Interlocked.Decrement(ref refCount[0]) == 0)
                    {
                        done.Dispose();
                    }
                }
            });
            worker.IsBackground = true;

            try
            {
                worker.Start();
            }
            catch (Exception ex)
            {
                done.Dispose();
                return CaptureResult.Fail("ERROR: failed to start PrintWindow worker: " + ex.Message);
            }

            bool signaled = done.WaitOne(PrintWindowTimeoutMs);
            int prevState = Interlocked.CompareExchange(ref ownership[0], 2, 0);
            if (Interlocked.Decrement(ref refCount[0]) == 0)
            {
                done.Dispose();
            }

            if (!signaled)
            {
                if (prevState == 1 && capturedBmp != null)
                {
                    capturedBmp.Dispose();
                }
                return CaptureResult.Fail(
                    "ERROR: PrintWindow timed out after " + PrintWindowTimeoutMs + "ms (target window unresponsive)");
            }

            if (prevState == 0)
            {
                return CaptureResult.Fail("ERROR: PrintWindow timed out after " + PrintWindowTimeoutMs + "ms");
            }

            if (capturedBmp == null)
            {
                return CaptureResult.Fail(workerError ?? "ERROR: PrintWindow failed");
            }

            using (capturedBmp)
            {
                byte[] pixels = ExtractBgraPixels(capturedBmp, width, height);
                return CaptureResult.Success(pixels, width, height, null);
            }
        }

        private static byte[] ExtractBgraPixels(Bitmap bmp, int width, int height)
        {
            int totalBytes = width * height * 4;
            byte[] pixels = new byte[totalBytes];
            Rectangle lockRect = new Rectangle(0, 0, width, height);
            BitmapData bmpData = bmp.LockBits(lockRect, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            try
            {
                int rowBytes = width * 4;
                if (bmpData.Stride == rowBytes)
                {
                    Marshal.Copy(bmpData.Scan0, pixels, 0, totalBytes);
                }
                else
                {
                    for (int y = 0; y < height; y++)
                    {
                        IntPtr rowPtr = new IntPtr(bmpData.Scan0.ToInt64() + (long)y * bmpData.Stride);
                        Marshal.Copy(rowPtr, pixels, y * rowBytes, rowBytes);
                    }
                }
            }
            finally
            {
                bmp.UnlockBits(bmpData);
            }
            return pixels;
        }

        private static bool IsAllBlackGrid(byte[] bgra, int width, int height)
        {
            for (int r = 0; r < 4; r++)
            {
                int y = ((r + 1) * height) / 5;
                if (y >= height) y = height - 1;
                for (int c = 0; c < 4; c++)
                {
                    int x = ((c + 1) * width) / 5;
                    if (x >= width) x = width - 1;
                    int idx = (y * width + x) * 4;
                    if (bgra[idx] != 0 || bgra[idx + 1] != 0 || bgra[idx + 2] != 0)
                    {
                        return false;
                    }
                }
            }
            return true;
        }

        private static void ForceOpaqueAlpha(byte[] bgra)
        {
            for (int i = 3; i < bgra.Length; i += 4)
            {
                bgra[i] = 0xFF;
            }
        }

        public static string SaveBgraAsPng(byte[] bgra, int width, int height, string savePath)
        {
            try
            {
                string dir = Path.GetDirectoryName(savePath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
                {
                    Directory.CreateDirectory(dir);
                }

                string lower = (savePath ?? string.Empty).ToLowerInvariant();
                ImageFormat fmt = (lower.EndsWith(".jpg", StringComparison.Ordinal) || lower.EndsWith(".jpeg", StringComparison.Ordinal))
                    ? ImageFormat.Jpeg
                    : ImageFormat.Png;

                using (Bitmap bmp = new Bitmap(width, height, PixelFormat.Format32bppArgb))
                {
                    Rectangle rect = new Rectangle(0, 0, width, height);
                    BitmapData bmpData = bmp.LockBits(rect, ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
                    try
                    {
                        int rowBytes = width * 4;
                        if (bmpData.Stride == rowBytes)
                        {
                            Marshal.Copy(bgra, 0, bmpData.Scan0, bgra.Length);
                        }
                        else
                        {
                            for (int y = 0; y < height; y++)
                            {
                                IntPtr rowPtr = new IntPtr(bmpData.Scan0.ToInt64() + (long)y * bmpData.Stride);
                                Marshal.Copy(bgra, y * rowBytes, rowPtr, rowBytes);
                            }
                        }
                    }
                    finally
                    {
                        bmp.UnlockBits(bmpData);
                    }
                    bmp.Save(savePath, fmt);
                }
                return null;
            }
            catch (Exception ex)
            {
                return "ERROR: failed to save image to '" + savePath + "': " + ex.Message;
            }
        }
    }
}
