using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Pipes;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using QuietComputerUse.Common;

namespace QuietComputerUse.Overlay
{
    internal sealed class OverlayHostContext : ApplicationContext
    {
        private const int PipeReadTimeoutMs = 1500;
        private const int PipeWriteTimeoutMs = 1500;

        private readonly string _pipeName;
        private readonly double _idleExitSeconds;
        private readonly CursorConfig _cursorConfig;
        private readonly PipConfig _pipConfig;
        private readonly CursorOverlayForm _cursorForm;
        private readonly StatusCapsuleForm _capsuleForm;
        private readonly PipMonitorForm _pipForm;
        private readonly Control _uiInvoker;
        private readonly System.Windows.Forms.Timer _watchdogTimer;
        private readonly ManualResetEvent _stopEvent;
        private readonly Thread _pipeThread;

        private volatile bool _stopping;
        private DateTime _lastIpcUtc;

        public OverlayHostContext(string pipeName, double idleExitSeconds)
        {
            _pipeName = pipeName;
            _idleExitSeconds = idleExitSeconds;
            _lastIpcUtc = DateTime.UtcNow;
            _stopEvent = new ManualResetEvent(false);

            _cursorConfig = new CursorConfig();
            _pipConfig = new PipConfig();

            _uiInvoker = new Control();
            IntPtr ensureHandle = _uiInvoker.Handle;
            if (ensureHandle == IntPtr.Zero)
            {
                throw new InvalidOperationException("Failed to create UI invoker handle.");
            }

            _cursorForm = new CursorOverlayForm(_cursorConfig);
            _pipForm = new PipMonitorForm(
                _pipConfig,
                _cursorConfig,
                OnPipVisibilityChanged,
                LocateTrackedWindow);
            _capsuleForm = new StatusCapsuleForm(
                _cursorConfig,
                delegate { return _cursorForm.IsCursorVisible; },
                OnCapsuleLocateClicked,
                OnCapsulePipToggleClicked,
                OnCapsuleAbortToggleClicked);

            _watchdogTimer = new System.Windows.Forms.Timer();
            _watchdogTimer.Interval = 5000;
            _watchdogTimer.Tick += OnWatchdogTick;
            _watchdogTimer.Start();

            _pipeThread = new Thread(PipeServerLoop);
            _pipeThread.IsBackground = true;
            _pipeThread.Start();
        }

        private void OnPipVisibilityChanged(bool visible)
        {
            _capsuleForm.SetPipVisible(visible);
        }

        private void OnCapsuleLocateClicked()
        {
            TrackedWindowEntry selected = _pipForm.GetSelectedWindow();
            if (selected != null)
            {
                LocateTrackedWindow(selected);
            }
        }

        private void OnCapsulePipToggleClicked()
        {
            if (_pipForm.IsPipVisible)
            {
                _pipForm.HidePip(true);
            }
            else
            {
                if (_pipConfig.Mode == "off")
                {
                    _pipConfig.Mode = "auto";
                }
                _pipForm.ShowPip(true);
            }
        }

        private void OnCapsuleAbortToggleClicked()
        {
            string reason;
            string source;
            if (IpcPaths.IsAbortActive(out reason, out source))
            {
                IpcPaths.ClearAbortSentinel();
                _capsuleForm.SetAbortState(false, "已恢复运行");
            }
            else
            {
                IpcPaths.WriteAbortSentinel("用户点击急停按钮", "capsule");
                _capsuleForm.SetAbortState(true, "已触发紧急停止");
            }
        }

        private void LocateTrackedWindow(TrackedWindowEntry entry)
        {
            if (entry == null)
            {
                return;
            }
            if (entry.IsVirtualDisplay && !entry.IsRecalled)
            {
                Dictionary<string, object> cmd = new Dictionary<string, object>();
                cmd["action"] = "bring_to_main";
                cmd["wid"] = entry.Wid;
                _pipForm.HandlePipCommand(cmd);
                return;
            }

            IntPtr hWnd = new IntPtr(entry.Wid);
            if (Win32Native.IsWindow(hWnd))
            {
                if (Win32Native.IsIconic(hWnd))
                {
                    Win32Native.ShowWindowAsync(hWnd, Win32Native.SW_SHOWNOACTIVATE);
                }
                Win32Native.SetWindowPos(
                    hWnd,
                    Win32Native.HWND_TOP,
                    0,
                    0,
                    0,
                    0,
                    Win32Native.SWP_NOMOVE | Win32Native.SWP_NOSIZE | Win32Native.SWP_NOACTIVATE | Win32Native.SWP_SHOWWINDOW);
            }
        }

        private void OnWatchdogTick(object sender, EventArgs e)
        {
            if (_stopping)
            {
                return;
            }
            if (_pipForm.IsPinned || _pipForm.IsPipVisible)
            {
                return;
            }
            if ((DateTime.UtcNow - _lastIpcUtc).TotalSeconds > _idleExitSeconds)
            {
                RequestShutdown();
            }
        }

        private void PipeServerLoop()
        {
            while (!_stopping)
            {
                NamedPipeServerStream server = null;
                try
                {
                    server = new NamedPipeServerStream(
                        _pipeName,
                        PipeDirection.InOut,
                        NamedPipeServerStream.MaxAllowedServerInstances,
                        PipeTransmissionMode.Byte,
                        PipeOptions.Asynchronous);

                    IAsyncResult ar = server.BeginWaitForConnection(null, null);
                    int idx = WaitHandle.WaitAny(new WaitHandle[] { ar.AsyncWaitHandle, _stopEvent });
                    if (idx == 1 || _stopping)
                    {
                        break;
                    }
                    server.EndWaitForConnection(ar);

                    NamedPipeServerStream connected = server;
                    server = null;
                    ThreadPool.QueueUserWorkItem(delegate
                    {
                        HandleClientConnection(connected);
                    });
                }
                catch (Exception)
                {
                    if (!_stopping)
                    {
                        Thread.Sleep(50);
                    }
                }
                finally
                {
                    if (server != null)
                    {
                        try { server.Dispose(); } catch (Exception) { }
                    }
                }
            }
        }

        private void HandleClientConnection(NamedPipeServerStream pipe)
        {
            try
            {
                using (pipe)
                {
                    string line = ReadSingleLine(pipe, PipeReadTimeoutMs);
                    if (string.IsNullOrWhiteSpace(line))
                    {
                        return;
                    }

                    JavaScriptSerializer serializer = IpcPaths.CreateSerializer();
                    Dictionary<string, object> req = serializer.Deserialize<Dictionary<string, object>>(line);
                    Dictionary<string, object> resp = DispatchOnUiThread(req);

                    string outJson = serializer.Serialize(resp) + "\n";
                    byte[] bytes = new UTF8Encoding(false).GetBytes(outJson);
                    IAsyncResult writeAr = pipe.BeginWrite(bytes, 0, bytes.Length, null, null);
                    if (!writeAr.AsyncWaitHandle.WaitOne(PipeWriteTimeoutMs))
                    {
                        try { pipe.Close(); } catch (Exception) { }
                        return;
                    }
                    pipe.EndWrite(writeAr);
                    pipe.Flush();
                }
            }
            catch (Exception)
            {
            }
        }

        private static string ReadSingleLine(NamedPipeServerStream pipe, int timeoutMs)
        {
            using (MemoryStream ms = new MemoryStream())
            {
                byte[] buf = new byte[1024];
                Stopwatch sw = Stopwatch.StartNew();
                while (true)
                {
                    int remaining = timeoutMs - (int)sw.ElapsedMilliseconds;
                    if (remaining <= 0)
                    {
                        try { pipe.Close(); } catch (Exception) { }
                        return null;
                    }

                    IAsyncResult ar = pipe.BeginRead(buf, 0, buf.Length, null, null);
                    if (!ar.AsyncWaitHandle.WaitOne(remaining))
                    {
                        try { pipe.Close(); } catch (Exception) { }
                        return null;
                    }

                    int read = pipe.EndRead(ar);
                    if (read <= 0)
                    {
                        break;
                    }
                    int nl = Array.IndexOf(buf, (byte)'\n', 0, read);
                    if (nl >= 0)
                    {
                        ms.Write(buf, 0, nl);
                        break;
                    }
                    ms.Write(buf, 0, read);
                    if (ms.Length > 1024 * 1024)
                    {
                        break;
                    }
                }
                return Encoding.UTF8.GetString(ms.ToArray());
            }
        }

        private Dictionary<string, object> DispatchOnUiThread(Dictionary<string, object> payload)
        {
            _lastIpcUtc = DateTime.UtcNow;
            if (_stopping)
            {
                Dictionary<string, object> stoppingResp = new Dictionary<string, object>();
                stoppingResp["ok"] = false;
                stoppingResp["error"] = "daemon stopping";
                return stoppingResp;
            }

            Dictionary<string, object> result = null;
            ManualResetEvent done = new ManualResetEvent(false);
            int refCount = 2;
            bool invokeQueued = false;

            try
            {
                _uiInvoker.BeginInvoke((MethodInvoker)delegate
                {
                    try
                    {
                        result = ProcessCommandOnUi(payload);
                    }
                    catch (Exception ex)
                    {
                        Dictionary<string, object> err = new Dictionary<string, object>();
                        err["ok"] = false;
                        err["error"] = ex.Message;
                        result = err;
                    }
                    finally
                    {
                        done.Set();
                        if (Interlocked.Decrement(ref refCount) == 0)
                        {
                            done.Dispose();
                        }
                    }
                });
                invokeQueued = true;

                if (!done.WaitOne(2500))
                {
                    Dictionary<string, object> timeoutResp = new Dictionary<string, object>();
                    timeoutResp["ok"] = false;
                    timeoutResp["error"] = "ui dispatch timeout";
                    return timeoutResp;
                }
                return result ?? new Dictionary<string, object>();
            }
            catch (Exception ex)
            {
                Dictionary<string, object> err = new Dictionary<string, object>();
                err["ok"] = false;
                err["error"] = ex.Message;
                return err;
            }
            finally
            {
                if (!invokeQueued)
                {
                    Interlocked.Decrement(ref refCount);
                }
                if (Interlocked.Decrement(ref refCount) == 0)
                {
                    done.Dispose();
                }
            }
        }

        private Dictionary<string, object> ProcessCommandOnUi(Dictionary<string, object> payload)
        {
            string cmd = string.Empty;
            OverlayHelpers.TryGetString(payload, "cmd", out cmd);
            if (string.IsNullOrWhiteSpace(cmd))
            {
                OverlayHelpers.TryGetString(payload, "command", out cmd);
            }
            cmd = (cmd ?? string.Empty).Trim().ToLowerInvariant();

            if (cmd == "ping")
            {
                Dictionary<string, object> pong = new Dictionary<string, object>();
                pong["ok"] = true;
                pong["pid"] = Process.GetCurrentProcess().Id;
                pong["pipe"] = _pipeName;
                return pong;
            }

            if (cmd == "status")
            {
                string reason;
                string source;
                bool aborted = IpcPaths.IsAbortActive(out reason, out source);
                Dictionary<string, object> st = new Dictionary<string, object>();
                st["ok"] = true;
                st["aborted"] = aborted;
                st["abortReason"] = reason;
                st["cursorVisible"] = _cursorForm.IsCursorVisible;
                st["statusVisible"] = _capsuleForm.IsCapsuleVisible;
                st["statusDismissed"] = _capsuleForm.IsExplicitHidden;
                st["statusBounds"] = new int[] { _capsuleForm.Left, _capsuleForm.Top, _capsuleForm.Width, _capsuleForm.Height };
                st["cursor"] = _cursorConfig.ToDictionary();
                st["pip"] = _pipForm.BuildStatusDictionary();
                return st;
            }

            if (cmd == "config")
            {
                bool parsedShowStatus;
                bool? explicitShowStatus = OverlayHelpers.TryGetBool(payload, "showStatus", out parsedShowStatus)
                    ? (bool?)parsedShowStatus
                    : null;
                bool resetPos = false;
                OverlayHelpers.TryGetBool(payload, "resetStatusPosition", out resetPos);

                _cursorConfig.ApplyFrom(payload);
                _cursorForm.ApplyConfigUpdated();
                _capsuleForm.ApplyConfigUpdated(explicitShowStatus, resetPos);
                if (!_cursorConfig.Enabled)
                {
                    _cursorForm.HideOverlay();
                    _capsuleForm.HideCapsule();
                }

                object pipObj;
                if (payload != null && payload.TryGetValue("pip", out pipObj) && pipObj is Dictionary<string, object>)
                {
                    bool cornerChanged;
                    _pipConfig.ApplyFrom((Dictionary<string, object>)pipObj, out cornerChanged);
                }

                Dictionary<string, object> resp = new Dictionary<string, object>();
                resp["ok"] = true;
                resp["cursor"] = _cursorConfig.ToDictionary();
                resp["pip"] = _pipForm.BuildStatusDictionary();
                return resp;
            }

            if (cmd == "status_bar")
            {
                bool visible = true;
                bool parsedVisible;
                bool aborted = false;
                string text;
                double holdSeconds = 0;
                bool resetPos = false;
                if (OverlayHelpers.TryGetBool(payload, "visible", out parsedVisible))
                {
                    visible = parsedVisible;
                }
                OverlayHelpers.TryGetBool(payload, "aborted", out aborted);
                OverlayHelpers.TryGetString(payload, "text", out text);
                OverlayHelpers.TryGetDouble(payload, "hold", out holdSeconds);
                OverlayHelpers.TryGetBool(payload, "resetPosition", out resetPos);
                if (resetPos)
                {
                    _capsuleForm.ResetPosition();
                }
                _capsuleForm.SetStatusBar(visible, text, aborted, holdSeconds);

                Dictionary<string, object> resp = new Dictionary<string, object>();
                resp["ok"] = true;
                return resp;
            }

            if (cmd == "event")
            {
                return HandleEventCommand(payload);
            }

            if (cmd == "jump")
            {
                long wid = 0;
                OverlayHelpers.TryGetLong(payload, "wid", out wid);
                TrackedWindowEntry target = (wid > 0 ? _pipForm.GetWindowByWid(wid) : null) ?? _pipForm.GetSelectedWindow();
                if (target != null)
                {
                    LocateTrackedWindow(target);
                }
                Dictionary<string, object> resp = new Dictionary<string, object>();
                resp["ok"] = true;
                return resp;
            }

            if (cmd == "abort")
            {
                string reason;
                string source;
                OverlayHelpers.TryGetString(payload, "reason", out reason);
                OverlayHelpers.TryGetString(payload, "source", out source);
                IpcPaths.WriteAbortSentinel(reason, source);
                _capsuleForm.SetAbortState(true, "已触发紧急停止");
                Dictionary<string, object> resp = new Dictionary<string, object>();
                resp["ok"] = true;
                resp["aborted"] = true;
                return resp;
            }

            if (cmd == "resume")
            {
                IpcPaths.ClearAbortSentinel();
                _capsuleForm.SetAbortState(false, "已恢复运行");
                Dictionary<string, object> resp = new Dictionary<string, object>();
                resp["ok"] = true;
                resp["aborted"] = false;
                return resp;
            }

            if (cmd == "hide")
            {
                _cursorForm.HideOverlay();
                _capsuleForm.HideCapsule();
                Dictionary<string, object> resp = new Dictionary<string, object>();
                resp["ok"] = true;
                return resp;
            }

            if (cmd == "pip")
            {
                return _pipForm.HandlePipCommand(payload);
            }

            if (cmd == "quit")
            {
                RequestShutdown();
                Dictionary<string, object> resp = new Dictionary<string, object>();
                resp["ok"] = true;
                resp["quitting"] = true;
                return resp;
            }

            Dictionary<string, object> err = new Dictionary<string, object>();
            err["ok"] = false;
            err["error"] = "unknown command: " + cmd;
            return err;
        }

        private Dictionary<string, object> HandleEventCommand(Dictionary<string, object> payload)
        {
            int pid = 0;
            long wid = 0;
            string app;
            string title;
            string kind;
            string label;
            int scrollDelta = 0;
            bool isBrowser = false;
            bool silentCursor = false;
            bool virtRaw;
            bool? virtualDisplayHint = null;

            OverlayHelpers.TryGetInt(payload, "pid", out pid);
            OverlayHelpers.TryGetLong(payload, "wid", out wid);
            OverlayHelpers.TryGetString(payload, "app", out app);
            OverlayHelpers.TryGetString(payload, "title", out title);
            OverlayHelpers.TryGetString(payload, "kind", out kind);
            OverlayHelpers.TryGetString(payload, "label", out label);
            OverlayHelpers.TryGetInt(payload, "scrollDelta", out scrollDelta);
            OverlayHelpers.TryGetBool(payload, "browser", out isBrowser);
            OverlayHelpers.TryGetBool(payload, "silentCursor", out silentCursor);
            if (OverlayHelpers.TryGetBool(payload, "virtualDisplay", out virtRaw))
            {
                virtualDisplayHint = virtRaw;
            }

            if (wid <= 0 && pid > 0)
            {
                wid = _pipForm.ResolveWidForPid(pid);
            }

            PointF ptVal;
            PointF? screenPoint = OverlayHelpers.TryGetPoint(payload, "x", "y", out ptVal)
                ? (PointF?)ptVal
                : null;

            PointF fromVal;
            PointF? fromPoint = OverlayHelpers.TryGetPoint(payload, "fromX", "fromY", out fromVal)
                ? (PointF?)fromVal
                : null;

            RectangleF rectVal;
            RectangleF? boxRect = (OverlayHelpers.TryGetRect(payload, "rect", out rectVal) ||
                                  OverlayHelpers.TryGetRect(payload, "box", out rectVal))
                ? (RectangleF?)rectVal
                : null;

            RectangleF relRectVal;
            RectangleF? relRect = OverlayHelpers.TryGetNormRectArray(payload, "relRect", out relRectVal)
                ? (RectangleF?)relRectVal
                : null;

            PointF relFromVal;
            PointF? relFrom = OverlayHelpers.TryGetNormPointArray(payload, "relFrom", out relFromVal)
                ? (PointF?)relFromVal
                : null;

            double dragDurationSec = 0.0;
            double dragHoldSec = 0.0;
            OverlayHelpers.TryGetDouble(payload, "duration", out dragDurationSec);
            OverlayHelpers.TryGetDouble(payload, "hold", out dragHoldSec);

            IntPtr targetHwnd = wid > 0 ? new IntPtr(wid) : IntPtr.Zero;
            bool onPhysicalScreen = IsWindowOnPhysicalMonitor(targetHwnd);
            if (!silentCursor || onPhysicalScreen)
            {
                _cursorForm.RecordEvent(targetHwnd, kind, label, screenPoint, fromPoint, boxRect, scrollDelta, dragDurationSec, dragHoldSec);
            }

            string capsuleText = FormatCompactStatusText(app, label);
            _capsuleForm.NotifyActivity(capsuleText);

            _pipForm.RecordActivity(
                pid,
                wid,
                app,
                title,
                kind,
                label,
                screenPoint,
                fromPoint,
                boxRect,
                virtualDisplayHint,
                isBrowser,
                relRect,
                relFrom);

            Dictionary<string, object> resp = new Dictionary<string, object>();
            resp["ok"] = true;
            resp["cursorVisible"] = _cursorForm.IsCursorVisible;
            resp["pipVisible"] = _pipForm.IsPipVisible;
            return resp;
        }

        private static string FormatCompactStatusText(string app, string label)
        {
            string shortApp = string.IsNullOrWhiteSpace(app) ? string.Empty : app.Trim();
            if (string.Equals(shortApp, "Microsoft Edge", StringComparison.OrdinalIgnoreCase))
            {
                shortApp = "Edge";
            }
            else if (string.Equals(shortApp, "Google Chrome", StringComparison.OrdinalIgnoreCase))
            {
                shortApp = "Chrome";
            }
            else if (string.Equals(shortApp, "Mozilla Firefox", StringComparison.OrdinalIgnoreCase))
            {
                shortApp = "Firefox";
            }
            else if (string.Equals(shortApp, "Visual Studio Code", StringComparison.OrdinalIgnoreCase))
            {
                shortApp = "VS Code";
            }

            string cleanLabel = string.IsNullOrWhiteSpace(label) ? string.Empty : label.Trim();
            if (shortApp.Length > 0 && cleanLabel.Length > 0)
            {
                string combined = shortApp + " · " + cleanLabel;
                if (combined.Length <= 15)
                {
                    return combined;
                }
                if (shortApp.Length <= 10)
                {
                    return OverlayHelpers.TruncateText(combined, 15);
                }
                return "操控 " + OverlayHelpers.TruncateText(shortApp, 12);
            }
            if (shortApp.Length > 0)
            {
                return "操控 " + OverlayHelpers.TruncateText(shortApp, 12);
            }
            if (cleanLabel.Length > 0)
            {
                return OverlayHelpers.TruncateText(cleanLabel, 15);
            }
            return "正在操控界面";
        }

        private static bool IsWindowOnPhysicalMonitor(IntPtr hWnd)
        {
            if (hWnd == IntPtr.Zero || !Win32Native.IsWindow(hWnd))
            {
                return false;
            }
            if (!Win32Native.IsWindowVisible(hWnd) || Win32Native.IsIconic(hWnd))
            {
                return false;
            }
            Win32Native.RECT rect;
            if (!Win32Native.GetWindowRect(hWnd, out rect))
            {
                return false;
            }
            return OverlayHelpers.IntersectsAnyPhysicalMonitor(rect);
        }

        private void RequestShutdown()
        {
            if (_stopping)
            {
                return;
            }
            _stopping = true;
            _stopEvent.Set();
            _watchdogTimer.Stop();

            try
            {
                _uiInvoker.BeginInvoke((MethodInvoker)delegate
                {
                    _cursorForm.HideOverlay();
                    _capsuleForm.HideCapsule();
                    _pipForm.HidePip(false);
                    _cursorForm.Dispose();
                    _capsuleForm.Dispose();
                    _pipForm.Dispose();
                    ExitThread();
                    Application.ExitThread();
                    Environment.Exit(0);
                });
            }
            catch (Exception)
            {
                ExitThread();
                Application.ExitThread();
                Environment.Exit(0);
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _stopping = true;
                _stopEvent.Set();
                _watchdogTimer.Dispose();
                _cursorForm.Dispose();
                _capsuleForm.Dispose();
                _pipForm.Dispose();
                _uiInvoker.Dispose();
                _stopEvent.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    internal static class QuietCursorMain
    {
        [STAThread]
        private static int Main(string[] args)
        {
            string customPipe = null;
            string customAbortFile = null;
            double idleExitSeconds = 600.0;

            for (int i = 0; i < args.Length; i++)
            {
                string arg = args[i];
                if (arg == "--pipe" && i + 1 < args.Length)
                {
                    customPipe = args[++i];
                }
                else if (arg == "--abort-file" && i + 1 < args.Length)
                {
                    customAbortFile = args[++i];
                }
                else if (arg == "--idle-exit" && i + 1 < args.Length)
                {
                    double parsed;
                    if (double.TryParse(args[++i], out parsed) && parsed >= 5.0)
                    {
                        idleExitSeconds = parsed;
                    }
                }
            }

            if (!string.IsNullOrWhiteSpace(customPipe))
            {
                Environment.SetEnvironmentVariable("QUIET_CURSOR_PIPE", customPipe.Trim());
            }
            if (!string.IsNullOrWhiteSpace(customAbortFile))
            {
                Environment.SetEnvironmentVariable("QUIET_ABORT_FILE", customAbortFile.Trim());
            }

            string pipeName = IpcPaths.GetCursorPipeName();
            string mutexName = string.IsNullOrWhiteSpace(customPipe)
                ? IpcPaths.GetCursorSingletonMutexName()
                : IpcPaths.GetCursorSingletonMutexName() + "-" + IpcPaths.SanitizeToken(customPipe, "custom");

            bool createdNew = false;
            using (Mutex singleton = new Mutex(true, mutexName, out createdNew))
            {
                if (!createdNew)
                {
                    return 0;
                }

                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);

                using (OverlayHostContext context = new OverlayHostContext(pipeName, idleExitSeconds))
                {
                    Application.Run(context);
                }
            }

            return 0;
        }
    }
}
