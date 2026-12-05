using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;

namespace QuietComputerUse.Common
{
    public static class CursorPipeClient
    {
        private const int DefaultConnectTimeoutMs = 250;
        private const int DefaultIoTimeoutMs = 1500;
        private const int ColdStartWaitBudgetMs = 1500;
        private static long _lastLaunchAttemptTicks;

        public static Dictionary<string, object> SendCommand(Dictionary<string, object> payload, bool autoLaunch)
        {
            if (payload == null)
            {
                return null;
            }

            Dictionary<string, object> reply = TrySendOnce(payload, DefaultConnectTimeoutMs);
            if (reply != null || !autoLaunch)
            {
                return reply;
            }

            if (!EnsureDaemonReady())
            {
                return null;
            }

            return TrySendOnce(payload, 500);
        }

        public static void NotifyAsync(Dictionary<string, object> payload, bool autoLaunch)
        {
            if (payload == null)
            {
                return;
            }

            ThreadPool.QueueUserWorkItem(delegate
            {
                SendCommand(payload, autoLaunch);
            });
        }

        public static bool EnsureDaemonReady()
        {
            Dictionary<string, object> ping = new Dictionary<string, object>();
            ping["cmd"] = "ping";
            if (TrySendOnce(ping, 80) != null)
            {
                return true;
            }

            bool mutexCreated = false;
            Mutex launchMutex = null;
            try
            {
                launchMutex = new Mutex(false, IpcPaths.GetCursorLaunchMutexName(), out mutexCreated);
                bool acquired = false;
                try
                {
                    acquired = launchMutex.WaitOne(ColdStartWaitBudgetMs);
                }
                catch (AbandonedMutexException)
                {
                    acquired = true;
                }

                if (!acquired)
                {
                    return TrySendOnce(ping, 120) != null;
                }

                try
                {
                    if (TrySendOnce(ping, 80) != null)
                    {
                        return true;
                    }

                    long nowTicks = DateTime.UtcNow.Ticks;
                    long prevTicks = Interlocked.Read(ref _lastLaunchAttemptTicks);
                    if (nowTicks - prevTicks < TimeSpan.TicksPerSecond * 3)
                    {
                        return false;
                    }
                    Interlocked.Exchange(ref _lastLaunchAttemptTicks, nowTicks);

                    if (!StartOverlayProcess())
                    {
                        return false;
                    }

                    Stopwatch sw = Stopwatch.StartNew();
                    while (sw.ElapsedMilliseconds < ColdStartWaitBudgetMs)
                    {
                        Thread.Sleep(35);
                        if (TrySendOnce(ping, 80) != null)
                        {
                            return true;
                        }
                    }
                    return false;
                }
                finally
                {
                    launchMutex.ReleaseMutex();
                }
            }
            catch (IOException)
            {
                return false;
            }
            catch (UnauthorizedAccessException)
            {
                return false;
            }
            finally
            {
                if (launchMutex != null)
                {
                    launchMutex.Dispose();
                }
            }
        }

        public static string ResolveSiblingBinary(string fileName)
        {
            string baseDir = AppDomain.CurrentDomain.BaseDirectory;
            if (string.IsNullOrWhiteSpace(baseDir))
            {
                return null;
            }

            string candidate = Path.Combine(baseDir, fileName);
            return File.Exists(candidate) ? candidate : null;
        }

        private static bool StartOverlayProcess()
        {
            string cursorExe = ResolveSiblingBinary("quiet-cursor.exe");
            if (string.IsNullOrEmpty(cursorExe))
            {
                return false;
            }

            try
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = cursorExe;
                psi.Arguments = string.Format(
                    "--pipe \"{0}\" --abort-file \"{1}\" --idle-exit 600",
                    IpcPaths.GetCursorPipeName(),
                    IpcPaths.GetAbortFilePath());
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.WorkingDirectory = Path.GetDirectoryName(cursorExe) ?? Environment.CurrentDirectory;

                Process started = Process.Start(psi);
                if (started != null)
                {
                    started.Dispose();
                    return true;
                }
                return false;
            }
            catch (Exception)
            {
                return false;
            }
        }

        private static Dictionary<string, object> TrySendOnce(Dictionary<string, object> payload, int connectTimeoutMs)
        {
            JavaScriptSerializer serializer = IpcPaths.CreateSerializer();
            string line = serializer.Serialize(payload) + "\n";
            byte[] requestBytes = new UTF8Encoding(false).GetBytes(line);

            try
            {
                using (NamedPipeClientStream pipe = new NamedPipeClientStream(
                    ".",
                    IpcPaths.GetCursorPipeName(),
                    PipeDirection.InOut,
                    PipeOptions.Asynchronous))
                {
                    pipe.Connect(connectTimeoutMs);

                    Task writeTask = pipe.WriteAsync(requestBytes, 0, requestBytes.Length);
                    if (!writeTask.Wait(DefaultIoTimeoutMs))
                    {
                        return null;
                    }
                    pipe.Flush();

                    string responseLine = ReadSingleLineWithTimeout(pipe, DefaultIoTimeoutMs);
                    if (string.IsNullOrWhiteSpace(responseLine))
                    {
                        return null;
                    }

                    return serializer.Deserialize<Dictionary<string, object>>(responseLine);
                }
            }
            catch (TimeoutException)
            {
                return null;
            }
            catch (IOException)
            {
                return null;
            }
            catch (AggregateException)
            {
                return null;
            }
            catch (ArgumentException)
            {
                return null;
            }
            catch (InvalidOperationException)
            {
                return null;
            }
        }

        private static string ReadSingleLineWithTimeout(NamedPipeClientStream pipe, int timeoutMs)
        {
            MemoryStream buffer = new MemoryStream();
            byte[] chunk = new byte[1024];
            Stopwatch sw = Stopwatch.StartNew();

            while (sw.ElapsedMilliseconds < timeoutMs)
            {
                int remaining = Math.Max(50, timeoutMs - (int)sw.ElapsedMilliseconds);
                Task<int> readTask = pipe.ReadAsync(chunk, 0, chunk.Length);
                if (!readTask.Wait(remaining))
                {
                    return null;
                }

                int readCount = readTask.Result;
                if (readCount <= 0)
                {
                    break;
                }

                for (int i = 0; i < readCount; i++)
                {
                    if (chunk[i] == (byte)'\n')
                    {
                        buffer.Write(chunk, 0, i);
                        return Encoding.UTF8.GetString(buffer.ToArray()).Trim();
                    }
                }
                buffer.Write(chunk, 0, readCount);
            }

            if (buffer.Length == 0)
            {
                return null;
            }
            return Encoding.UTF8.GetString(buffer.ToArray()).Trim();
        }
    }
}
