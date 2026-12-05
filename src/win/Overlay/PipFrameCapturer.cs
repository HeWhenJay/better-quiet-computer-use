using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Threading;
using QuietComputerUse.Common;

namespace QuietComputerUse.Overlay
{
    public sealed class PipFrameCapturer
    {
        private const int CaptureTimeoutMs = 1500;
        private readonly object _gate = new object();
        private readonly HashSet<long> _inFlightWids = new HashSet<long>();

        public bool TryScheduleCapture(TrackedWindowEntry entry, Action onFrameUpdated)
        {
            if (entry == null || entry.Wid <= 0)
            {
                return false;
            }

            if (DateTime.UtcNow < entry.BackoffUntilUtc)
            {
                return false;
            }

            lock (_gate)
            {
                if (_inFlightWids.Contains(entry.Wid))
                {
                    return false;
                }
                _inFlightWids.Add(entry.Wid);
            }

            ThreadPool.QueueUserWorkItem(delegate
            {
                try
                {
                    CaptureWithTimeout(entry);
                    if (onFrameUpdated != null)
                    {
                        onFrameUpdated();
                    }
                }
                finally
                {
                    lock (_gate)
                    {
                        _inFlightWids.Remove(entry.Wid);
                    }
                }
            });

            return true;
        }

        private static void CaptureWithTimeout(TrackedWindowEntry entry)
        {
            IntPtr hWnd = new IntPtr(entry.Wid);
            if (!Win32Native.IsWindow(hWnd) || !Win32Native.IsWindowVisible(hWnd))
            {
                entry.CaptureFailures++;
                entry.StatusHint = "窗口已关闭或不可见";
                return;
            }

            Win32Native.RECT rect;
            if (!Win32Native.GetWindowRect(hWnd, out rect) || rect.Width <= 1 || rect.Height <= 1)
            {
                entry.CaptureFailures++;
                entry.StatusHint = "正在获取窗口画面";
                return;
            }

            entry.WindowBounds = rect;
            entry.IsVirtualDisplay = !OverlayHelpers.IntersectsAnyPhysicalMonitor(rect);
            if (entry.IsVirtualDisplay)
            {
                entry.WasVirtualDisplay = true;
            }

            if (Win32Native.IsIconic(hWnd))
            {
                entry.StatusHint = "窗口已最小化";
                return;
            }

            Bitmap captured = null;
            bool isBlack = false;
            bool ok = false;
            ManualResetEvent done = new ManualResetEvent(false);
            int refCount = 2;
            int[] ownership = new int[] { 0 }; // 0=pending, 1=caller owns, 2=caller timed out

            Thread worker = new Thread(delegate()
            {
                Bitmap localBmp = null;
                bool localBlack = false;
                bool localOk = false;
                try
                {
                    localOk = CaptureWindowBitmap(hWnd, rect.Width, rect.Height, out localBmp, out localBlack);
                    if (localOk && localBmp != null && Interlocked.CompareExchange(ref ownership[0], 1, 0) == 0)
                    {
                        captured = localBmp;
                        isBlack = localBlack;
                        ok = true;
                        localBmp = null;
                    }
                    else
                    {
                        Interlocked.CompareExchange(ref ownership[0], 1, 0);
                    }
                }
                catch (Exception)
                {
                    Interlocked.CompareExchange(ref ownership[0], 1, 0);
                }
                finally
                {
                    if (localBmp != null)
                    {
                        localBmp.Dispose();
                    }
                    done.Set();
                    if (Interlocked.Decrement(ref refCount) == 0)
                    {
                        done.Dispose();
                    }
                }
            });
            worker.IsBackground = true;
            worker.Start();

            bool signaled = done.WaitOne(CaptureTimeoutMs);
            int prevState = Interlocked.CompareExchange(ref ownership[0], 2, 0);
            if (Interlocked.Decrement(ref refCount) == 0)
            {
                done.Dispose();
            }

            if (!signaled && prevState == 0)
            {
                entry.ConsecutiveTimeouts++;
                entry.CaptureFailures++;
                if (entry.ConsecutiveTimeouts >= 3)
                {
                    entry.BackoffUntilUtc = DateTime.UtcNow.AddSeconds(8.0);
                    entry.StatusHint = "窗口未响应，已降低刷新";
                }
                else
                {
                    entry.StatusHint = "窗口响应较慢";
                }
                return;
            }

            if (ok && captured != null)
            {
                entry.ReplaceFrame(captured, isBlack);
            }
            else
            {
                if (captured != null)
                {
                    captured.Dispose();
                }
                entry.CaptureFailures++;
                entry.StatusHint = "硬件加速画面暂不支持预览";
            }
        }

        private static bool CaptureWindowBitmap(
            IntPtr hWnd,
            int width,
            int height,
            out Bitmap bitmap,
            out bool isBlack)
        {
            bitmap = null;
            isBlack = false;

            IntPtr screenDc = IntPtr.Zero;
            IntPtr memDc = IntPtr.Zero;
            IntPtr hDib = IntPtr.Zero;
            IntPtr oldObj = IntPtr.Zero;

            try
            {
                screenDc = Win32Native.GetDC(IntPtr.Zero);
                if (screenDc == IntPtr.Zero)
                {
                    return false;
                }

                memDc = Win32Native.CreateCompatibleDC(screenDc);
                if (memDc == IntPtr.Zero)
                {
                    return false;
                }

                Win32Native.BITMAPINFO bmi = new Win32Native.BITMAPINFO();
                bmi.bmiHeader.biSize = (uint)Marshal.SizeOf(typeof(Win32Native.BITMAPINFOHEADER));
                bmi.bmiHeader.biWidth = width;
                bmi.bmiHeader.biHeight = -height;
                bmi.bmiHeader.biPlanes = 1;
                bmi.bmiHeader.biBitCount = 32;
                bmi.bmiHeader.biCompression = 0;

                IntPtr bitsPtr;
                hDib = Win32Native.CreateDIBSection(screenDc, ref bmi, 0, out bitsPtr, IntPtr.Zero, 0);
                if (hDib == IntPtr.Zero || bitsPtr == IntPtr.Zero)
                {
                    return false;
                }

                oldObj = Win32Native.SelectObject(memDc, hDib);
                bool ok = Win32Native.PrintWindow(hWnd, memDc, Win32Native.PW_RENDERFULLCONTENT);
                if (!ok)
                {
                    return false;
                }

                int totalBytes = width * height * 4;
                byte[] pixels = new byte[totalBytes];
                Marshal.Copy(bitsPtr, pixels, 0, totalBytes);

                isBlack = IsAllBlackGrid(pixels, width, height);
                if (isBlack)
                {
                    bitmap = new Bitmap(1, 1, PixelFormat.Format32bppRgb);
                    return true;
                }

                Bitmap bmp = new Bitmap(width, height, PixelFormat.Format32bppRgb);
                BitmapData data = bmp.LockBits(
                    new Rectangle(0, 0, width, height),
                    ImageLockMode.WriteOnly,
                    PixelFormat.Format32bppRgb);
                try
                {
                    int rowBytes = width * 4;
                    if (data.Stride == rowBytes)
                    {
                        Marshal.Copy(pixels, 0, data.Scan0, totalBytes);
                    }
                    else
                    {
                        for (int y = 0; y < height; y++)
                        {
                            IntPtr rowDst = IntPtr.Add(data.Scan0, y * data.Stride);
                            Marshal.Copy(pixels, y * rowBytes, rowDst, rowBytes);
                        }
                    }
                }
                finally
                {
                    bmp.UnlockBits(data);
                }

                bitmap = bmp;
                return true;
            }
            finally
            {
                if (oldObj != IntPtr.Zero && memDc != IntPtr.Zero)
                {
                    Win32Native.SelectObject(memDc, oldObj);
                }
                if (hDib != IntPtr.Zero)
                {
                    Win32Native.DeleteObject(hDib);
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
    }
}
