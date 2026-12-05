/**
 * quiet-computer-use 跨平台常量与进程工具。
 *
 * macOS 与 Windows 共用同一套 MCP 服务：本模块集中处理平台差异
 * （quietwin 可执行文件名、Chrome/Edge 可执行路径、进程存活判断、进程树终止），
 * 业务逻辑仍留在各自的 MCP 服务里。
 */

import { execFileSync } from "node:child_process";
import { existsSync } from "node:fs";
import net from "node:net";
import crypto from "node:crypto";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));

export const IS_WIN = process.platform === "win32";
export const PLUGIN_ROOT = dirname(__dirname);
export const BIN_DIR = join(PLUGIN_ROOT, "bin");
export const QWIN = join(BIN_DIR, IS_WIN ? "quietwin.exe" : "quietwin");

const MAC_CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/**
 * 探测浏览器可执行文件。返回第一个存在的候选；Windows 下都不存在时返回第一个候选，
 * 让调用方的 `Chrome not found at ...` 报错能展示实际检查过的路径。
 */
export function resolveBrowserBinary() {
  const override = process.env.PI_BROWSER_CHROME;
  if (override && existsSync(override)) return override;
  if (!IS_WIN) return MAC_CHROME;

  const programFiles = process.env.ProgramFiles || "C:\\Program Files";
  const programFilesX86 = process.env["ProgramFiles(x86)"] || "C:\\Program Files (x86)";
  const localAppData = process.env.LOCALAPPDATA;
  const candidates = [
    join(programFiles, "Google\\Chrome\\Application\\chrome.exe"),
    join(programFilesX86, "Google\\Chrome\\Application\\chrome.exe"),
  ];
  if (localAppData) candidates.push(join(localAppData, "Google\\Chrome\\Application\\chrome.exe"));
  candidates.push(
    join(programFiles, "Microsoft\\Edge\\Application\\msedge.exe"),
    join(programFilesX86, "Microsoft\\Edge\\Application\\msedge.exe")
  );
  return candidates.find((p) => existsSync(p)) || candidates[0];
}

/** Windows 上 `process.kill(pid, 0)` 对无权限的存活进程抛 EPERM，此时进程仍然存在。 */
export function pidAlive(pid) {
  if (!pid || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (e) {
    return e?.code === "EPERM";
  }
}

/**
 * 终止进程（Windows 连同子进程树）。macOS 保持 SIGTERM → 宽限期 → SIGKILL。
 * 返回是否发出了有效的终止请求。
 */
export async function terminateProcess(pid, graceMs = 1000) {
  const target = Number(pid);
  if (!target || target <= 0) return false;

  if (IS_WIN) {
    try {
      execFileSync("taskkill.exe", ["/PID", String(target), "/T", "/F"], {
        windowsHide: true,
        timeout: 6000,
        stdio: "ignore",
      });
      return true;
    } catch {
      try {
        process.kill(target);
        return true;
      } catch {
        return false;
      }
    }
  }

  try {
    process.kill(target, "SIGTERM");
  } catch {
    return false;
  }
  if (graceMs > 0) await sleep(graceMs);
  try {
    process.kill(target, "SIGKILL");
  } catch {}
  return true;
}

/* ------------------------------------------------ WebSocket (RFC 6455) client -- */

/**
 * 建立一条到 `ws://` 地址的 WebSocket 连接。
 *
 * Node 18/20 默认没有全局 `WebSocket`（22 才稳定），所以这里只依赖 `node:net`，
 * 手写握手与帧编解码，四个 LTS 版本的运行行为一致。返回对象的 `ready` 在握手
 * 完成时 resolve、握手失败或超时 reject；`close()` 之后不会再留下定时器。
 */
export function connectWs(url, { timeoutMs = 15000 } = {}) {
  return new Rfc6455WebSocket(url, { timeoutMs });
}

class Rfc6455WebSocket {
  constructor(url, { timeoutMs }) {
    let parsed;
    try {
      parsed = new URL(url);
    } catch {
      throw new Error(`unsupported ws url: ${url}`);
    }
    if (parsed.protocol !== "ws:") throw new Error(`unsupported ws url: ${url}`);

    this.url = url;
    this.host = parsed.hostname.replace(/^\[|\]$/g, "");
    this.port = Number(parsed.port || 80);
    this.path = (parsed.pathname || "/") + parsed.search;
    this.hostHeader = parsed.host;

    this.buf = Buffer.alloc(0);
    this.frag = null;
    this.open = false;
    this.closed = false;
    this.handlers = { message: [], close: [] };

    this.ready = new Promise((resolve, reject) => {
      this._resolveReady = resolve;
      this._rejectReady = reject;
    });

    this.key = crypto.randomBytes(16).toString("base64");

    this.timer = setTimeout(() => {
      this._fail(new Error("websocket connect timeout"));
    }, timeoutMs);
    this.timer.unref?.();

    this.sock = net.connect({ host: this.host, port: this.port });
    this.sock.setNoDelay(true);

    this.sock.on("connect", () => {
      this.sock.write(
        `GET ${this.path} HTTP/1.1\r\n` +
          `Host: ${this.hostHeader}\r\n` +
          `Upgrade: websocket\r\n` +
          `Connection: Upgrade\r\n` +
          `Sec-WebSocket-Key: ${this.key}\r\n` +
          `Sec-WebSocket-Version: 13\r\n\r\n`
      );
    });

    this.sock.on("data", (chunk) => this._onData(chunk));
    this.sock.on("error", (e) => this._fail(e));
    this.sock.on("close", () => {
      if (!this.open) this._rejectReady(new Error("websocket closed before handshake"));
      this._clearTimer();
      if (this.closed) return;
      this.closed = true;
      this.open = false;
      this._emit("close");
    });
  }

  on(event, fn) {
    (this.handlers[event] || (this.handlers[event] = [])).push(fn);
    return this;
  }

  send(text) {
    this._frame(0x1, Buffer.from(text, "utf8"));
  }

  close() {
    if (this.closed) return;
    if (!this.open) this._rejectReady(new Error("websocket closed"));
    try {
      this._frame(0x8, Buffer.alloc(0));
    } catch {}
    this.closed = true;
    this.open = false;
    this._clearTimer();
    try {
      this.sock.end();
    } catch {}
    try {
      this.sock.destroy();
    } catch {}
  }

  _emit(event, arg) {
    for (const fn of this.handlers[event] || []) {
      try {
        fn(arg);
      } catch {}
    }
  }

  _clearTimer() {
    if (this.timer) {
      clearTimeout(this.timer);
      this.timer = null;
    }
  }

  _fail(err) {
    if (!this.open) this._rejectReady(err);
    this._clearTimer();
    try {
      this.sock.destroy();
    } catch {}
  }

  _onData(chunk) {
    this.buf = this.buf.length ? Buffer.concat([this.buf, chunk]) : chunk;

    if (!this.open) {
      const idx = this.buf.indexOf("\r\n\r\n");
      if (idx < 0) return;
      const head = this.buf.subarray(0, idx).toString("latin1");
      this.buf = this.buf.subarray(idx + 4);
      if (!/^HTTP\/1\.1 101/.test(head)) {
        return this._fail(new Error(`websocket handshake failed: ${head.split("\r\n")[0]}`));
      }
      this.open = true;
      this._clearTimer();
      this._resolveReady(this);
    }
    this._drain();
  }

  _drain() {
    for (;;) {
      if (this.buf.length < 2) return;
      const b0 = this.buf[0];
      const b1 = this.buf[1];
      const fin = (b0 & 0x80) !== 0;
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let len = b1 & 0x7f;
      let offset = 2;

      if (len === 126) {
        if (this.buf.length < offset + 2) return;
        len = this.buf.readUInt16BE(offset);
        offset += 2;
      } else if (len === 127) {
        if (this.buf.length < offset + 8) return;
        const big = this.buf.readBigUInt64BE(offset);
        if (big > BigInt(Number.MAX_SAFE_INTEGER)) return this._fail(new Error("frame too large"));
        len = Number(big);
        offset += 8;
      }

      let maskKey = null;
      if (masked) {
        if (this.buf.length < offset + 4) return;
        maskKey = this.buf.subarray(offset, offset + 4);
        offset += 4;
      }

      if (this.buf.length < offset + len) return;
      let payload = this.buf.subarray(offset, offset + len);
      this.buf = this.buf.subarray(offset + len);

      if (masked) {
        const copy = Buffer.allocUnsafe(len);
        for (let i = 0; i < len; i++) copy[i] = payload[i] ^ maskKey[i & 3];
        payload = copy;
      }

      if (opcode === 0x8) {
        this.close();
        return;
      }
      if (opcode === 0x9) {
        this._frame(0xa, payload);
        continue;
      }
      if (opcode === 0xa) continue;

      // CDP always sends one final text frame, but accumulate fragments defensively.
      if (opcode === 0x1 || opcode === 0x2 || opcode === 0x0) {
        this.frag = this.frag ? Buffer.concat([this.frag, payload]) : payload;
        if (fin) {
          const data = this.frag.toString("utf8");
          this.frag = null;
          this._emit("message", data);
        }
        continue;
      }
    }
  }

  _frame(opcode, payload) {
    if (!this.open || this.closed) return;
    const len = payload.length;
    let header;
    let off;
    if (len < 126) {
      header = Buffer.allocUnsafe(6);
      header[0] = 0x80 | opcode;
      header[1] = 0x80 | len;
      off = 2;
    } else if (len < 65536) {
      header = Buffer.allocUnsafe(8);
      header[0] = 0x80 | opcode;
      header[1] = 0x80 | 126;
      header.writeUInt16BE(len, 2);
      off = 4;
    } else {
      header = Buffer.allocUnsafe(14);
      header[0] = 0x80 | opcode;
      header[1] = 0x80 | 127;
      header.writeBigUInt64BE(BigInt(len), 2);
      off = 10;
    }
    const mask = crypto.randomBytes(4);
    mask.copy(header, off);
    const body = Buffer.allocUnsafe(len);
    for (let i = 0; i < len; i++) body[i] = payload[i] ^ mask[i & 3];
    try {
      this.sock.write(Buffer.concat([header, body]));
    } catch (e) {
      this._fail(e);
    }
  }
}
