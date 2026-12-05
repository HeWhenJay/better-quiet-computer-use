using System;
using System.Collections.Generic;
using System.Windows.Automation;

namespace QuietComputerUse.DesktopMcp
{
    internal sealed class ElementEntry
    {
        public string RefId { get; private set; }
        public AutomationElement Element { get; private set; }
        public string Description { get; private set; }
        public int Pid { get; private set; }
        public IntPtr WindowHwnd { get; private set; }

        public ElementEntry(string refId, AutomationElement element, string description, int pid)
            : this(refId, element, description, pid, IntPtr.Zero)
        {
        }

        public ElementEntry(string refId, AutomationElement element, string description, int pid, IntPtr windowHwnd)
        {
            RefId = refId;
            Element = element;
            Description = description ?? string.Empty;
            Pid = pid;
            WindowHwnd = windowHwnd;
        }
    }

    internal sealed class ElementRegistry
    {
        private readonly Dictionary<string, ElementEntry> _entries = new Dictionary<string, ElementEntry>(StringComparer.OrdinalIgnoreCase);
        private int _seq;

        public void Reset()
        {
            _entries.Clear();
            _seq = 0;
        }

        public string Register(AutomationElement el, string desc, int pid)
        {
            return Register(el, desc, pid, IntPtr.Zero);
        }

        public string Register(AutomationElement el, string desc, int pid, IntPtr windowHwnd)
        {
            if (el == null)
            {
                return string.Empty;
            }
            _seq++;
            string key = "a" + _seq.ToString();
            string refId = "@" + key;
            _entries[key] = new ElementEntry(refId, el, desc, pid, windowHwnd);
            return refId;
        }

        public ElementEntry Resolve(string refId)
        {
            if (string.IsNullOrWhiteSpace(refId))
            {
                return null;
            }
            string normalized = refId.Trim();
            if (normalized.StartsWith("@", StringComparison.Ordinal))
            {
                normalized = normalized.Substring(1);
            }
            ElementEntry entry;
            if (_entries.TryGetValue(normalized, out entry))
            {
                return entry;
            }
            return null;
        }
    }
}
