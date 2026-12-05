using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using QuietComputerUse.Common;

namespace QuietComputerUse.WindowSandbox
{
    public sealed class SandboxBounds
    {
        private readonly int _x;
        private readonly int _y;
        private readonly int _width;
        private readonly int _height;

        public SandboxBounds(int x, int y, int width, int height)
        {
            _x = x;
            _y = y;
            _width = width;
            _height = height;
        }

        public int X { get { return _x; } }
        public int Y { get { return _y; } }
        public int Width { get { return _width; } }
        public int Height { get { return _height; } }
    }

    public sealed class ScreenInfo
    {
        public int DisplayId { get; set; }
        public string Name { get; set; }
        public int X { get; set; }
        public int Y { get; set; }
        public int W { get; set; }
        public int H { get; set; }
        public bool IsMain { get; set; }
        public bool IsVirtual { get; set; }

        public Dictionary<string, object> ToJsonObject()
        {
            Dictionary<string, object> obj = new Dictionary<string, object>();
            obj["displayID"] = DisplayId;
            obj["name"] = Name ?? string.Empty;
            obj["x"] = X;
            obj["y"] = Y;
            obj["w"] = W;
            obj["h"] = H;
            obj["isMain"] = IsMain;
            obj["isVirtual"] = IsVirtual;
            return obj;
        }
    }

    public static class DisplayTopology
    {
        private const int SafeOffsetPx = 2000;
        private const int MaxSafeCoord = 28000;

        private sealed class RawScreenEntry
        {
            public ScreenInfo Info;
            public bool HasVirtualDesc;
        }

        public static List<ScreenInfo> GetScreens()
        {
            List<RawScreenEntry> rawEntries = new List<RawScreenEntry>();
            int nextDisplayId = 1;

            Win32Native.MonitorEnumProc callback = delegate(IntPtr hMonitor, IntPtr hdcMonitor, ref Win32Native.RECT lprcMonitor, IntPtr dwData)
            {
                Win32Native.MONITORINFOEXW mi = new Win32Native.MONITORINFOEXW();
                mi.cbSize = Marshal.SizeOf(typeof(Win32Native.MONITORINFOEXW));
                if (!Win32Native.GetMonitorInfoW(hMonitor, ref mi))
                {
                    return true;
                }

                string adapterDesc;
                string monitorDesc;
                bool hasVirtualDesc = InspectDisplayDevice(mi.szDevice, out adapterDesc, out monitorDesc);
                string displayName = BuildDisplayName(mi.szDevice, monitorDesc, adapterDesc);

                ScreenInfo info = new ScreenInfo();
                info.DisplayId = nextDisplayId++;
                info.Name = displayName;
                info.X = mi.rcMonitor.Left;
                info.Y = mi.rcMonitor.Top;
                info.W = mi.rcMonitor.Width;
                info.H = mi.rcMonitor.Height;
                info.IsMain = (mi.dwFlags & Win32Native.MONITORINFOF_PRIMARY) != 0;
                info.IsVirtual = false;

                RawScreenEntry entry = new RawScreenEntry();
                entry.Info = info;
                entry.HasVirtualDesc = hasVirtualDesc;
                rawEntries.Add(entry);
                return true;
            };

            Win32Native.EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, callback, IntPtr.Zero);
            MarkVirtualDisplays(rawEntries);

            List<ScreenInfo> result = new List<ScreenInfo>(rawEntries.Count);
            for (int i = 0; i < rawEntries.Count; i++)
            {
                result.Add(rawEntries[i].Info);
            }
            return result;
        }

        public static Win32Native.POINT ComputeSafeOrigin(List<ScreenInfo> screens)
        {
            int maxRight = 0;
            int maxBottom = 0;
            bool foundPhysical = false;

            if (screens != null)
            {
                for (int i = 0; i < screens.Count; i++)
                {
                    ScreenInfo s = screens[i];
                    if (s.IsVirtual)
                    {
                        continue;
                    }
                    UpdateMaxBounds(s, ref foundPhysical, ref maxRight, ref maxBottom);
                }

                if (!foundPhysical)
                {
                    for (int i = 0; i < screens.Count; i++)
                    {
                        UpdateMaxBounds(screens[i], ref foundPhysical, ref maxRight, ref maxBottom);
                    }
                }
            }

            Win32Native.POINT origin = new Win32Native.POINT();
            origin.X = Math.Min(maxRight + SafeOffsetPx, MaxSafeCoord);
            origin.Y = Math.Min(maxBottom + SafeOffsetPx, MaxSafeCoord);
            return origin;
        }

        public static ScreenInfo GetMainScreen(List<ScreenInfo> screens)
        {
            if (screens != null)
            {
                for (int i = 0; i < screens.Count; i++)
                {
                    if (screens[i].IsMain)
                    {
                        return screens[i];
                    }
                }
                if (screens.Count > 0)
                {
                    return screens[0];
                }
            }

            ScreenInfo fallback = new ScreenInfo();
            fallback.DisplayId = 1;
            fallback.Name = "Primary";
            fallback.X = 0;
            fallback.Y = 0;
            fallback.W = 1920;
            fallback.H = 1080;
            fallback.IsMain = true;
            fallback.IsVirtual = false;
            return fallback;
        }

        private static void UpdateMaxBounds(ScreenInfo s, ref bool initialized, ref int maxRight, ref int maxBottom)
        {
            int right = s.X + s.W;
            int bottom = s.Y + s.H;
            if (!initialized)
            {
                maxRight = right;
                maxBottom = bottom;
                initialized = true;
                return;
            }
            if (right > maxRight) maxRight = right;
            if (bottom > maxBottom) maxBottom = bottom;
        }

        private static void MarkVirtualDisplays(List<RawScreenEntry> entries)
        {
            bool hasPhysical = false;
            int physMinX = 0;
            int physMinY = 0;
            int physMaxX = 0;
            int physMaxY = 0;

            for (int i = 0; i < entries.Count; i++)
            {
                if (entries[i].HasVirtualDesc)
                {
                    continue;
                }
                ScreenInfo s = entries[i].Info;
                int right = s.X + s.W;
                int bottom = s.Y + s.H;
                if (!hasPhysical)
                {
                    physMinX = s.X;
                    physMinY = s.Y;
                    physMaxX = right;
                    physMaxY = bottom;
                    hasPhysical = true;
                }
                else
                {
                    if (s.X < physMinX) physMinX = s.X;
                    if (s.Y < physMinY) physMinY = s.Y;
                    if (right > physMaxX) physMaxX = right;
                    if (bottom > physMaxY) physMaxY = bottom;
                }
            }

            if (!hasPhysical)
            {
                return;
            }

            for (int i = 0; i < entries.Count; i++)
            {
                RawScreenEntry entry = entries[i];
                if (!entry.HasVirtualDesc)
                {
                    continue;
                }
                ScreenInfo s = entry.Info;
                bool completelyOutside = (s.X + s.W <= physMinX)
                    || (s.X >= physMaxX)
                    || (s.Y + s.H <= physMinY)
                    || (s.Y >= physMaxY);
                bool diagonalMouseSafe = s.X >= physMaxX && s.Y >= physMaxY;
                if (completelyOutside && diagonalMouseSafe)
                {
                    s.IsVirtual = true;
                }
            }
        }

        private static bool InspectDisplayDevice(string deviceName, out string adapterDesc, out string monitorDesc)
        {
            adapterDesc = string.Empty;
            monitorDesc = string.Empty;
            bool hasVirtual = false;

            if (string.IsNullOrEmpty(deviceName))
            {
                return false;
            }

            uint adapterIndex = 0;
            while (adapterIndex < 64)
            {
                Win32Native.DISPLAY_DEVICEW adapter = new Win32Native.DISPLAY_DEVICEW();
                adapter.cb = Marshal.SizeOf(typeof(Win32Native.DISPLAY_DEVICEW));
                if (!Win32Native.EnumDisplayDevicesW(null, adapterIndex, ref adapter, 0))
                {
                    break;
                }
                adapterIndex++;

                if (!string.Equals(adapter.DeviceName, deviceName, StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }

                adapterDesc = adapter.DeviceString ?? string.Empty;
                if (ContainsVirtualKeyword(adapter.DeviceString) || ContainsVirtualKeyword(adapter.DeviceID))
                {
                    hasVirtual = true;
                }
                break;
            }

            uint monIndex = 0;
            while (monIndex < 16)
            {
                Win32Native.DISPLAY_DEVICEW monitor = new Win32Native.DISPLAY_DEVICEW();
                monitor.cb = Marshal.SizeOf(typeof(Win32Native.DISPLAY_DEVICEW));
                if (!Win32Native.EnumDisplayDevicesW(deviceName, monIndex, ref monitor, 0))
                {
                    break;
                }
                if (monIndex == 0 && !string.IsNullOrEmpty(monitor.DeviceString))
                {
                    monitorDesc = monitor.DeviceString;
                }
                if (ContainsVirtualKeyword(monitor.DeviceString) || ContainsVirtualKeyword(monitor.DeviceID))
                {
                    hasVirtual = true;
                }
                monIndex++;
            }

            return hasVirtual;
        }

        private static bool ContainsVirtualKeyword(string text)
        {
            if (string.IsNullOrEmpty(text))
            {
                return false;
            }
            return text.IndexOf("Virtual", StringComparison.OrdinalIgnoreCase) >= 0
                || text.IndexOf("Idd", StringComparison.OrdinalIgnoreCase) >= 0
                || text.IndexOf("Indirect", StringComparison.OrdinalIgnoreCase) >= 0;
        }

        private static string BuildDisplayName(string deviceName, string monitorDesc, string adapterDesc)
        {
            string desc = !string.IsNullOrEmpty(monitorDesc) ? monitorDesc : adapterDesc;
            if (string.IsNullOrEmpty(desc))
            {
                return deviceName ?? string.Empty;
            }
            if (string.IsNullOrEmpty(deviceName))
            {
                return desc;
            }
            return string.Format("{0} ({1})", deviceName, desc);
        }
    }
}
