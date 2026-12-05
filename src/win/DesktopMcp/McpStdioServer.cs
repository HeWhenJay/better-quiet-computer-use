using System;
using System.Collections.Generic;
using System.Web.Script.Serialization;
using QuietComputerUse.Common;

namespace QuietComputerUse.DesktopMcp
{
    internal delegate Dictionary<string, object> McpToolHandler(string name, Dictionary<string, object> args);

    internal sealed class McpStdioServer
    {
        private static readonly string[] SupportedVersions = new string[]
        {
            "2025-11-25",
            "2025-06-18",
            "2025-03-26",
            "2024-11-05"
        };

        private readonly JavaScriptSerializer _serializer;
        private readonly List<Dictionary<string, object>> _tools;
        private readonly McpToolHandler _toolHandler;
        private readonly string _serverName;
        private readonly string _serverVersion;
        private readonly string _instructions;
        private string _protocolVersion;

        public McpStdioServer(
            string serverName,
            string serverVersion,
            string instructions,
            List<Dictionary<string, object>> tools,
            McpToolHandler toolHandler)
        {
            _serverName = serverName;
            _serverVersion = serverVersion;
            _instructions = instructions;
            _tools = tools ?? new List<Dictionary<string, object>>();
            _toolHandler = toolHandler;
            _protocolVersion = SupportedVersions[0];
            _serializer = new JavaScriptSerializer();
            _serializer.MaxJsonLength = int.MaxValue;
        }

        public void Run()
        {
            string line;
            while ((line = Utf8Stdio.ReadLine()) != null)
            {
                string trimmed = line.Trim();
                if (trimmed.Length == 0)
                {
                    continue;
                }
                HandleLine(trimmed);
            }
        }

        public static Dictionary<string, object> TextResult(string text, bool isError)
        {
            Dictionary<string, object> item = new Dictionary<string, object>();
            item["type"] = "text";
            item["text"] = text ?? string.Empty;

            Dictionary<string, object> res = new Dictionary<string, object>();
            res["content"] = new object[] { item };
            if (isError)
            {
                res["isError"] = true;
            }
            return res;
        }

        public static string GetString(Dictionary<string, object> dict, string key, string defaultValue)
        {
            object val;
            if (dict == null || !dict.TryGetValue(key, out val) || val == null)
            {
                return defaultValue;
            }
            return val as string ?? Convert.ToString(val);
        }

        public static bool GetBool(Dictionary<string, object> dict, string key, bool defaultValue)
        {
            object val;
            if (dict == null || !dict.TryGetValue(key, out val) || val == null)
            {
                return defaultValue;
            }
            if (val is bool)
            {
                return (bool)val;
            }
            bool parsed;
            if (bool.TryParse(Convert.ToString(val), out parsed))
            {
                return parsed;
            }
            return defaultValue;
        }

        public static int GetInt(Dictionary<string, object> dict, string key, int defaultValue)
        {
            long val = GetLong(dict, key, defaultValue);
            if (val > int.MaxValue) return int.MaxValue;
            if (val < int.MinValue) return int.MinValue;
            return (int)val;
        }

        public static long GetLong(Dictionary<string, object> dict, string key, long defaultValue)
        {
            object val;
            if (dict == null || !dict.TryGetValue(key, out val) || val == null)
            {
                return defaultValue;
            }
            if (val is int) return (int)val;
            if (val is long) return (long)val;
            if (val is decimal) return (long)(decimal)val;
            if (val is double) return (long)(double)val;

            string s = val as string;
            if (s != null)
            {
                long parsed;
                if (TryParseLongFlexible(s, out parsed))
                {
                    return parsed;
                }
            }
            return defaultValue;
        }

        public static double? GetNullableDouble(Dictionary<string, object> dict, string key)
        {
            object val;
            if (dict == null || !dict.TryGetValue(key, out val) || val == null)
            {
                return null;
            }
            if (val is double) return (double)val;
            if (val is decimal) return (double)(decimal)val;
            if (val is int) return (int)val;
            if (val is long) return (long)val;

            double parsed;
            if (double.TryParse(Convert.ToString(val), System.Globalization.NumberStyles.Float,
                System.Globalization.CultureInfo.InvariantCulture, out parsed))
            {
                return parsed;
            }
            return null;
        }

        public static bool TryParseLongFlexible(string text, out long value)
        {
            value = 0;
            if (string.IsNullOrWhiteSpace(text))
            {
                return false;
            }
            string trimmed = text.Trim();
            if (trimmed.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
            {
                return long.TryParse(
                    trimmed.Substring(2),
                    System.Globalization.NumberStyles.HexNumber,
                    System.Globalization.CultureInfo.InvariantCulture,
                    out value);
            }
            return long.TryParse(
                trimmed,
                System.Globalization.NumberStyles.Integer,
                System.Globalization.CultureInfo.InvariantCulture,
                out value);
        }

        private void HandleLine(string line)
        {
            Dictionary<string, object> msg;
            try
            {
                msg = _serializer.DeserializeObject(line) as Dictionary<string, object>;
            }
            catch (ArgumentException ex)
            {
                Utf8Stdio.WriteErrLine("[quiet-win] invalid JSON: " + ex.Message);
                return;
            }
            if (msg == null)
            {
                return;
            }

            object idObj;
            bool hasId = msg.TryGetValue("id", out idObj) && idObj != null;
            string method = GetString(msg, "method", string.Empty);

            // Notifications (e.g. notifications/initialized) carry no id and must not receive a response.
            if (!hasId)
            {
                return;
            }

            if (string.IsNullOrEmpty(method))
            {
                SendError(idObj, -32600, "invalid request: missing method");
                return;
            }

            Dictionary<string, object> reqParams = GetDict(msg, "params");
            DispatchRequest(idObj, method, reqParams);
        }

        private void DispatchRequest(object idObj, string method, Dictionary<string, object> reqParams)
        {
            switch (method)
            {
                case "initialize":
                    HandleInitialize(idObj, reqParams);
                    return;
                case "ping":
                    SendResult(idObj, new Dictionary<string, object>());
                    return;
                case "tools/list":
                    Dictionary<string, object> toolsRes = new Dictionary<string, object>();
                    toolsRes["tools"] = _tools;
                    SendResult(idObj, toolsRes);
                    return;
                case "tools/call":
                    HandleToolCall(idObj, reqParams);
                    return;
                case "resources/list":
                    Dictionary<string, object> resList = new Dictionary<string, object>();
                    resList["resources"] = new object[0];
                    SendResult(idObj, resList);
                    return;
                case "prompts/list":
                    Dictionary<string, object> promptList = new Dictionary<string, object>();
                    promptList["prompts"] = new object[0];
                    SendResult(idObj, promptList);
                    return;
                default:
                    SendError(idObj, -32601, "method not found: " + method);
                    return;
            }
        }

        private void HandleInitialize(object idObj, Dictionary<string, object> reqParams)
        {
            string requested = GetString(reqParams, "protocolVersion", string.Empty);
            if (IsSupportedVersion(requested))
            {
                _protocolVersion = requested;
            }
            else
            {
                _protocolVersion = SupportedVersions[0];
            }

            Dictionary<string, object> toolsCap = new Dictionary<string, object>();
            toolsCap["listChanged"] = false;

            Dictionary<string, object> capabilities = new Dictionary<string, object>();
            capabilities["tools"] = toolsCap;

            Dictionary<string, object> serverInfo = new Dictionary<string, object>();
            serverInfo["name"] = _serverName;
            serverInfo["version"] = _serverVersion;

            Dictionary<string, object> result = new Dictionary<string, object>();
            result["protocolVersion"] = _protocolVersion;
            result["capabilities"] = capabilities;
            result["serverInfo"] = serverInfo;
            if (!string.IsNullOrEmpty(_instructions))
            {
                result["instructions"] = _instructions;
            }

            SendResult(idObj, result);
        }

        private void HandleToolCall(object idObj, Dictionary<string, object> reqParams)
        {
            string toolName = GetString(reqParams, "name", string.Empty);
            Dictionary<string, object> args = GetDict(reqParams, "arguments");
            try
            {
                Dictionary<string, object> toolResult = _toolHandler(toolName, args);
                SendResult(idObj, toolResult);
            }
            catch (Exception ex)
            {
                SendResult(idObj, TextResult("ERROR: unhandled tool error: " + ex.Message, true));
            }
        }

        private static bool IsSupportedVersion(string version)
        {
            if (string.IsNullOrEmpty(version))
            {
                return false;
            }
            for (int i = 0; i < SupportedVersions.Length; i++)
            {
                if (string.Equals(SupportedVersions[i], version, StringComparison.Ordinal))
                {
                    return true;
                }
            }
            return false;
        }

        private static Dictionary<string, object> GetDict(Dictionary<string, object> parent, string key)
        {
            object val;
            if (parent != null && parent.TryGetValue(key, out val))
            {
                Dictionary<string, object> dict = val as Dictionary<string, object>;
                if (dict != null)
                {
                    return dict;
                }
            }
            return new Dictionary<string, object>();
        }

        private void SendResult(object idObj, Dictionary<string, object> result)
        {
            Dictionary<string, object> payload = new Dictionary<string, object>();
            payload["jsonrpc"] = "2.0";
            payload["id"] = idObj;
            payload["result"] = result;
            WritePayload(payload);
        }

        private void SendError(object idObj, int code, string message)
        {
            Dictionary<string, object> err = new Dictionary<string, object>();
            err["code"] = code;
            err["message"] = message;

            Dictionary<string, object> payload = new Dictionary<string, object>();
            payload["jsonrpc"] = "2.0";
            payload["id"] = idObj;
            payload["error"] = err;
            WritePayload(payload);
        }

        private void WritePayload(Dictionary<string, object> payload)
        {
            string json = _serializer.Serialize(payload);
            Utf8Stdio.WriteOutLine(json);
        }
    }
}
