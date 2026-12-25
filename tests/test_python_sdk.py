"""Unit tests for the zero-dependency Python SDK McpStdioClient timeout and exit handling."""

from __future__ import annotations

import sys
import time
import unittest
from pathlib import Path

SDK_PATH = str(Path(__file__).resolve().parents[1] / "sdk" / "python")
if SDK_PATH not in sys.path:
    sys.path.insert(0, SDK_PATH)

from quiet_computer_use import McpStdioClient, QuietError


class TestPythonMcpStdioClient(unittest.TestCase):
    def test_early_exit_raises_with_stderr(self) -> None:
        client = McpStdioClient(
            [sys.executable, "-c", "import sys; sys.stderr.write('py-boom\\n'); sys.stderr.flush(); sys.exit(1)"],
            timeout=10.0,
        )
        started = time.monotonic()
        try:
            with self.assertRaises(QuietError) as ctx:
                client.start()
            self.assertIn("py-boom", str(ctx.exception))
            self.assertLess(time.monotonic() - started, 2.5)
        finally:
            client.close()

    def test_hanging_server_times_out_and_terminates(self) -> None:
        client = McpStdioClient(
            [sys.executable, "-c", "import time; time.sleep(30)"],
            timeout=0.3,
        )
        started = time.monotonic()
        try:
            with self.assertRaises(QuietError) as ctx:
                client.start()
            self.assertIn("timed out", str(ctx.exception).lower())
            self.assertLess(time.monotonic() - started, 2.5)
        finally:
            client.close()

    def test_round_trip_initialize_and_call_tool(self) -> None:
        server = (
            "import json, sys\n"
            "for line in sys.stdin:\n"
            "    msg = json.loads(line)\n"
            "    m = msg.get('method')\n"
            "    if m == 'initialize':\n"
            "        out = {'jsonrpc': '2.0', 'id': msg['id'], 'result': {'protocolVersion': '2025-11-25'}}\n"
            "    elif m == 'tools/call':\n"
            "        txt = 'echo:' + str(msg['params']['arguments']['v'])\n"
            "        out = {'jsonrpc': '2.0', 'id': msg['id'], 'result': {'content': [{'type': 'text', 'text': txt}]}}\n"
            "    else:\n"
            "        continue\n"
            "    sys.stdout.write(json.dumps(out) + '\\n')\n"
            "    sys.stdout.flush()\n"
        )
        client = McpStdioClient([sys.executable, "-c", server], timeout=5.0)
        try:
            self.assertEqual(client.call_tool("echo", {"v": "hi"}), "echo:hi")
        finally:
            client.close()


if __name__ == "__main__":
    unittest.main()
