"""Zero-dependency Python SDK for quiet-computer-use.

Speaks MCP JSON-RPC over stdio directly to the local `quiet-computer-use`
native binaries and Node MCP servers (zero external pip dependencies).
Exposes a familiar Cua-inspired `Computer` facade while preserving all unique
`quiet-computer-use` capabilities (PiP, click-through cursor, zero-top atomic
app restart, native Virtualization.framework VM isolation, and Gemini Desktop).
"""

from __future__ import annotations

import json
import os
import platform
import queue
import subprocess
import threading
import time
from pathlib import Path
from typing import Any, Dict, List, Optional


class QuietError(RuntimeError):
    """Raised when an underlying quiet-computer-use MCP tool returns an error."""


class McpStdioClient:
    """Persistent stdio JSON-RPC 2.0 client for a single local MCP server."""

    def __init__(
        self,
        command: List[str],
        env: Optional[Dict[str, str]] = None,
        timeout: float = 30.0,
    ) -> None:
        self.command = command
        self.env = env
        self._timeout = float(timeout)
        self._proc: Optional[subprocess.Popen[str]] = None
        self._next_id = 0
        self._lines: "queue.Queue[Optional[str]]" = queue.Queue()
        self._stderr_buf: List[str] = []
        self._reader: Optional[threading.Thread] = None
        self._stderr_reader: Optional[threading.Thread] = None

    @staticmethod
    def _pump_stdout(stream: Any, out_queue: "queue.Queue[Optional[str]]") -> None:
        try:
            for line in iter(stream.readline, ""):
                out_queue.put(line)
        except Exception:
            pass
        finally:
            out_queue.put(None)

    @staticmethod
    def _pump_stderr(stream: Any, buf: List[str]) -> None:
        total = 0
        try:
            for line in iter(stream.readline, ""):
                buf.append(line)
                total += len(line)
                while total > 4096 and buf:
                    total -= len(buf.pop(0))
        except Exception:
            pass

    def _stderr_text(self) -> str:
        if self._stderr_reader is not None:
            self._stderr_reader.join(timeout=0.1)
        return "".join(self._stderr_buf).strip()

    def start(self) -> None:
        if self._proc is not None and self._proc.poll() is None:
            return
        merged_env = dict(os.environ)
        if self.env:
            merged_env.update(self.env)
        popen_kwargs: Dict[str, Any] = {
            "stdin": subprocess.PIPE,
            "stdout": subprocess.PIPE,
            "stderr": subprocess.PIPE,
            "text": True,
            "encoding": "utf-8",
            "errors": "replace",
            "env": merged_env,
        }
        if platform.system() == "Windows":
            popen_kwargs["creationflags"] = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)
        proc = subprocess.Popen(self.command, **popen_kwargs)
        lines_q: "queue.Queue[Optional[str]]" = queue.Queue()
        stderr_buf: List[str] = []
        self._proc = proc
        self._lines = lines_q
        self._stderr_buf = stderr_buf
        self._reader = threading.Thread(
            target=self._pump_stdout,
            args=(proc.stdout, lines_q),
            daemon=True,
        )
        self._stderr_reader = threading.Thread(
            target=self._pump_stderr,
            args=(proc.stderr, stderr_buf),
            daemon=True,
        )
        self._reader.start()
        self._stderr_reader.start()
        self._request("initialize", {"protocolVersion": "2025-11-25"}, timeout=self._timeout)

    def _request(
        self,
        method: str,
        params: Optional[Dict[str, Any]] = None,
        timeout: Optional[float] = None,
    ) -> Dict[str, Any]:
        if self._proc is None or self._proc.poll() is not None:
            self.start()
        assert self._proc is not None and self._proc.stdin is not None
        effective_timeout = self._timeout if timeout is None else float(timeout)
        deadline = time.monotonic() + effective_timeout
        lines_q = self._lines
        self._next_id += 1
        req_id = self._next_id
        payload = {"jsonrpc": "2.0", "id": req_id, "method": method, "params": params or {}}
        try:
            self._proc.stdin.write(json.dumps(payload) + "\n")
            self._proc.stdin.flush()
        except (BrokenPipeError, OSError) as exc:
            err = self._stderr_text()
            self.close()
            raise QuietError(f"MCP server write failed ({self.command}): {err or exc}") from exc

        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                self.close()
                raise QuietError(
                    f"MCP request timed out after {effective_timeout}s ({method}, {self.command})"
                )
            try:
                line = lines_q.get(timeout=remaining)
            except queue.Empty as exc:
                self.close()
                raise QuietError(
                    f"MCP request timed out after {effective_timeout}s ({method}, {self.command})"
                ) from exc

            if line is None:
                err = self._stderr_text()
                self.close()
                raise QuietError(f"MCP server exited unexpectedly ({self.command}): {err}")
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(msg, dict) and msg.get("id") == req_id:
                if "error" in msg:
                    raise QuietError(str(msg["error"]))
                return msg.get("result", {})

    def list_tools(self, timeout: Optional[float] = None) -> List[Dict[str, Any]]:
        return self._request("tools/list", {}, timeout=timeout).get("tools", [])

    def call_tool(
        self,
        name: str,
        arguments: Optional[Dict[str, Any]] = None,
        timeout: Optional[float] = None,
    ) -> str:
        res = self._request("tools/call", {"name": name, "arguments": arguments or {}}, timeout=timeout)
        parts = [c.get("text", "") for c in res.get("content", []) if c.get("type") == "text"]
        joined = "\n".join(parts)
        if res.get("isError"):
            raise QuietError(joined)
        return joined

    def close(self) -> None:
        proc = self._proc
        reader = self._reader
        stderr_reader = self._stderr_reader
        self._proc = None
        self._reader = None
        self._stderr_reader = None
        if proc is not None:
            # Close stdin first (no reader thread holds its lock), then terminate the child
            # BEFORE closing stdout/stderr so daemon readline() threads never deadlock on I/O locks.
            if proc.stdin is not None:
                try:
                    proc.stdin.close()
                except Exception:
                    pass
            try:
                proc.terminate()
                proc.wait(timeout=2)
            except Exception:
                try:
                    proc.kill()
                    proc.wait(timeout=1)
                except Exception:
                    pass
            if reader is not None:
                reader.join(timeout=0.3)
            if stderr_reader is not None:
                stderr_reader.join(timeout=0.3)
            if proc.stdout is not None and (reader is None or not reader.is_alive()):
                try:
                    proc.stdout.close()
                except Exception:
                    pass
            if proc.stderr is not None and (stderr_reader is None or not stderr_reader.is_alive()):
                try:
                    proc.stderr.close()
                except Exception:
                    pass


class Computer:
    """High-level zero-intrusion Computer Use client (Cua-compatible + quiet extensions).

    Example:
        with Computer() as c:
            print(c.apps())
            print(c.vm_assess_risk("open Notes"))
    """

    def __init__(self, plugin_root: Optional[str] = None) -> None:
        if plugin_root:
            self.root = Path(plugin_root).expanduser().resolve()
        elif os.environ.get("QUIET_COMPUTER_USE_ROOT"):
            self.root = Path(os.environ["QUIET_COMPUTER_USE_ROOT"]).expanduser().resolve()
        else:
            # Auto-resolve from sdk/python/quiet_computer_use/client.py -> repo root
            default_root = Path(__file__).resolve().parents[3]
            candidates = [
                default_root,
                Path.home() / "better-quiet-computer-use",
                Path.home() / "quiet-computer-use",
                Path.home() / ".gemini" / "config" / "plugins" / "quiet-computer-use",
            ]
            self.root = next(
                (p for p in candidates if (p / "mcp" / "quiet-browser-mcp.mjs").exists()),
                default_root,
            )
        self._clients: Dict[str, McpStdioClient] = {}

    def __enter__(self) -> "Computer":
        return self

    def __exit__(self, *_: Any) -> None:
        self.close()

    def _server(self, key: str) -> McpStdioClient:
        if key in self._clients:
            return self._clients[key]
        is_win = platform.system() == "Windows"
        run_node = str(self.root / "mcp" / "run-node.sh")

        def node_cmd(script: str) -> List[str]:
            full = str(self.root / "mcp" / script)
            return ["node", full] if is_win else ["/bin/sh", run_node, full]

        specs: Dict[str, tuple[List[str], Optional[Dict[str, str]]]] = {
            "desktop": ([str(self.root / "bin" / ("quiet-win.exe" if is_win else "quiet-mac"))], None),
            "display": (node_cmd("quiet-display-mcp.mjs"), None),
            "browser": (
                node_cmd("quiet-browser-mcp.mjs"),
                {"PI_BROWSER_MODE": "host-first", "PI_BROWSER_HEADLESS": "0", "PI_BROWSER_QUIET": "1"},
            ),
            "vm": (node_cmd("quiet-vm-mcp.mjs"), None),
            "gemini-web": (
                node_cmd("gemini-web-mcp.mjs"),
                {
                    "GEMINI_WEB_BROWSER_MODE": "host-first",
                    "GEMINI_WEB_QUIET": "1",
                    "GEMINI_WEB_DESKTOP_FALLBACK": "0" if is_win else "1",
                },
            ),
            "gemini": ([str(self.root / "bin" / "gemini-desktop-mcp")], None),
        }
        if key not in specs:
            raise ValueError(f"Unknown server '{key}'")
        cmd, env = specs[key]
        client = McpStdioClient(cmd, env=env)
        client.start()
        self._clients[key] = client
        return client

    def call(self, server: str, tool: str, **kwargs: Any) -> str:
        """Raw escape hatch to call any underlying MCP tool directly."""
        return self._server(server).call_tool(tool, {k: v for k, v in kwargs.items() if v is not None})

    # ---- Cua-style Desktop Observation & Action Methods ----

    def info(self) -> str:
        return self.call("desktop", "info")

    def apps(self) -> str:
        return self.call("desktop", "apps")

    def windows(self, pid: int) -> str:
        return self.call("desktop", "windows", pid=pid)

    def tree(self, pid: int, window: int = 0, limit: int = 200, depth: int = 12, query: str = "") -> str:
        return self.call("desktop", "tree", pid=pid, window=window, limit=limit, depth=depth, query=query)

    def find(self, pid: int, query: str, window: int = 0, role: str = "", visible_only: bool = False) -> str:
        return self.call("desktop", "find", pid=pid, window=window, query=query, role=role, visible_only=visible_only)

    def observe(self, pid: int, window: int = 0, include_screenshot: bool = True, include_ocr: bool = False, path: Optional[str] = None) -> str:
        return self.call("desktop", "observe", pid=pid, window=window, include_screenshot=include_screenshot, include_ocr=include_ocr, path=path)

    def perceive(self, pid: int = 0, window: int = 0, scope: str = "window", include_icons: bool = True, annotate: bool = True, path: Optional[str] = None) -> str:
        return self.call("desktop", "perceive", pid=pid, window=window, scope=scope, include_icons=include_icons, annotate=annotate, path=path)

    def click(self, ref: str = "", *, pid: int = 0, window: int = 0, x: Optional[float] = None, y: Optional[float] = None, button: str = "left", click_count: int = 1, capture_id: str = "") -> str:
        return self.call("desktop", "press", ref=ref, pid=pid, window=window, x=x, y=y, button=button, click_count=click_count, capture_id=capture_id)

    def set_text(self, ref: str, text: str, expect: str = "") -> str:
        return self.call("desktop", "set", ref=ref, text=text, expect=expect)

    def type_text(self, pid: int, text: str, window: int = 0) -> str:
        return self.call("desktop", "key", pid=pid, window=window, text=text)

    def press_key(self, pid: int, key: str, modifiers: Optional[List[str]] = None, count: int = 1) -> str:
        return self.call("desktop", "key", pid=pid, key=key, modifiers=modifiers or [], count=count)

    def hotkey(self, pid: int, chord: str) -> str:
        return self.call("desktop", "key", pid=pid, hotkey=chord)

    def hover(self, ref: str = "", *, pid: int = 0, window: int = 0, x: Optional[float] = None, y: Optional[float] = None, reveal_alternate_ui: bool = True) -> str:
        return self.call("desktop", "hover", ref=ref, pid=pid, window=window, x=x, y=y, reveal_alternate_ui=reveal_alternate_ui)

    def scroll(self, pid: int = 0, direction: str = "down", pages: Optional[float] = 1.0, mode: str = "auto", ref: str = "") -> str:
        return self.call("desktop", "scroll", pid=pid, direction=direction, pages=pages, mode=mode, ref=ref)

    def drag(self, pid: int, from_x: float, from_y: float, to_x: float, to_y: float, window: int = 0, steps: int = 18) -> str:
        return self.call("desktop", "drag", pid=pid, window=window, from_x=from_x, from_y=from_y, to_x=to_x, to_y=to_y, steps=steps)

    def menu(self, pid: int, click_path: str = "") -> str:
        return self.call("desktop", "menu", pid=pid, click_path=click_path)

    def screenshot(self, pid: int = 0, scope: str = "window", window: int = 0, path: Optional[str] = None, ocr: bool = False) -> str:
        return self.call("desktop", "shot", pid=pid, scope=scope, window=window, path=path, ocr=ocr)

    def clipboard_read(self) -> str:
        return self.call("desktop", "clipboard", action="read")

    def clipboard_write(self, text: Optional[str] = None, *, image_path: Optional[str] = None, file_path: Optional[str] = None, auto_snapshot: bool = False) -> str:
        return self.call("desktop", "clipboard", action="write", text=text, image_path=image_path, file_path=file_path, auto_snapshot=auto_snapshot)

    def record(self, action: str = "status", **kwargs: Any) -> str:
        return self.call("desktop", "record", action=action, **kwargs)

    def replay(self, session_id: str, speed: float = 2.0, dry_run: bool = False, target_pid: Optional[int] = None) -> str:
        return self.call("desktop", "replay", session_id=session_id, speed=speed, dry_run=dry_run, target_pid=target_pid)

    # ---- Quiet-Specific Extensions (PiP, Cursor, Sandbox Display, Risk Guard) ----

    def pip(self, action: str = "status", **kwargs: Any) -> str:
        return self.call("desktop", "pip", action=action, **kwargs)

    def cursor(self, action: str = "status", **kwargs: Any) -> str:
        return self.call("desktop", "cursor", action=action, **kwargs)

    def control(self, action: str = "status", **kwargs: Any) -> str:
        return self.call("desktop", "control", action=action, **kwargs)

    def launch_app(self, app: str, confine: bool = True) -> str:
        return self.call("display", "quiet_launch_app", app=app, confine=confine)

    def restart_app(self, target: str, confine: bool = True) -> str:
        return self.call("display", "quiet_restart_app", target=target, confine=confine)

    def confine_app(self, target: str) -> str:
        return self.call("display", "quiet_confine_app", target=target)

    # ---- Browser & Host Browser Tabs ----

    def host_tabs(self, browser: str = "all") -> Dict[str, Any]:
        return json.loads(self.call("browser", "host_tabs", browser=browser))

    def attach_host_browser(self, mode: str = "host", browser: str = "chrome", **kwargs: Any) -> Dict[str, Any]:
        return json.loads(self.call("browser", "attach_host_browser", mode=mode, browser=browser, **kwargs))

    def browser_navigate(self, url: str) -> str:
        return self.call("browser", "navigate", url=url)

    def browser_snapshot(self, text: Optional[bool] = None) -> str:
        return self.call("browser", "snapshot", text=text)

    # ---- On-Demand VM Strong Isolation ----

    def vm_status(self) -> Dict[str, Any]:
        return json.loads(self.call("vm", "vm_status"))

    def vm_assess_risk(self, task: str, target_app: str = "", url: str = "", commands: str = "") -> Dict[str, Any]:
        return json.loads(self.call("vm", "vm_assess_risk", task=task, target_app=target_app, url=url, commands=commands))

    def vm_create(self, name: str, os_type: str = "linux", **kwargs: Any) -> Dict[str, Any]:
        return json.loads(self.call("vm", "vm_create", name=name, os=os_type, **kwargs))

    def vm_destroy(self, name: str) -> Dict[str, Any]:
        return json.loads(self.call("vm", "vm_destroy", name=name))

    def close(self) -> None:
        for client in list(self._clients.values()):
            client.close()
        self._clients.clear()
