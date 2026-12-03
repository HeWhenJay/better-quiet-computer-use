#!/usr/bin/env node
/**
 * pi-browser — a zero-dependency MCP server that drives the system's Google Chrome
 * over the Chrome DevTools Protocol.
 *
 * No `npm install`, no downloaded browser bundle, no network. It launches (or
 * reuses) the Chrome already installed at
 *   /Applications/Google Chrome.app/Contents/MacOS/Google Chrome
 *
 * Why not @playwright/mcp or browser-use: this server is tuned for a small,
 * fast, text-only model. It exposes 11 short tools, never uses screenshots or
 * pixel coordinates, and returns compact text snapshots with stable @refs, so
 * the model spends tokens on content instead of markup.
 *
 * Transport is a hand-written RFC 6455 WebSocket client over node:net, so it
 * runs on any Node >= 18 regardless of whether the global WebSocket exists.
 */

import { createInterface } from "node:readline";
import { spawn } from "node:child_process";
import { request as httpRequest } from "node:http";
import net from "node:net";
import crypto from "node:crypto";
import { existsSync, readFileSync, mkdirSync, rmSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));
const CHROME =
  process.env.PI_BROWSER_CHROME ||
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const PROFILE =
  process.env.PI_BROWSER_PROFILE_DIR || join(homedir(), ".pi", "agent", "chrome-profile");
const HEADLESS = process.env.PI_BROWSER_HEADLESS !== "0";
// quietchrome: 让"非无头"也不打扰用户。设 PI_BROWSER_QUIET=1 时，
// 启动流程改为向本插件的 quiet-display-mcp 要一个对角安全虚拟屏上的 Chrome，并把它的 CDP 端口拿来用。
const QUIET = process.env.PI_BROWSER_QUIET === "1";
const QUIET_STATE = join(homedir(), ".pi", "agent", "quietchrome", "state.json");
const HOME_MCP = __dirname;
const VIEWPORT = { width: 1440, height: 900 };
const PROXY = process.env.PI_BROWSER_PROXY || "";
const TOOL_TIMEOUT_MS = Number(process.env.PI_BROWSER_TIMEOUT_MS || 60000);
const CURSOR_ENABLED = !["0", "false", "off", "no"].includes(
  String(process.env.PI_BROWSER_CURSOR || "1").trim().toLowerCase(),
);
const CURSOR_COLOR = process.env.PI_BROWSER_CURSOR_COLOR || "#339CFF";
const ABORT_FILE =
  process.env.QUIET_ABORT_FILE || `/tmp/quiet-computer-use-abort-${typeof process.getuid === "function" ? process.getuid() : 0}`;
const CURSOR_SOCKET =
  process.env.QUIET_CURSOR_SOCKET || `/tmp/quiet-cursor-${typeof process.getuid === "function" ? process.getuid() : 0}.sock`;
const CURSOR_BIN = join(dirname(__dirname), "bin", "quiet-cursor");
const PIP_ENABLED = !["0", "false", "off", "no"].includes(
  String(process.env.QUIET_PIP || "auto").trim().toLowerCase(),
);
let lastCursorSpawnAt = 0;

function getBrowserPid() {
  if (state.proc && state.proc.pid) return state.proc.pid;
  try {
    if (existsSync(QUIET_STATE)) {
      const s = JSON.parse(readFileSync(QUIET_STATE, "utf8"));
      if (s && Number(s.chromePid) > 0) return Number(s.chromePid);
    }
  } catch {}
  return 0;
}

function sendCursorSocket(payloadObj, timeoutMs = 120) {
  return new Promise((resolve) => {
    let settled = false;
    const finish = (ok) => {
      if (!settled) {
        settled = true;
        resolve(ok);
      }
    };
    try {
      const sock = net.createConnection(CURSOR_SOCKET);
      sock.setTimeout(timeoutMs);
      sock.on("connect", () => {
        try {
          sock.end(JSON.stringify(payloadObj) + "\n");
        } catch {}
      });
      sock.on("data", () => finish(true));
      sock.on("end", () => finish(true));
      sock.on("timeout", () => {
        sock.destroy();
        finish(false);
      });
      sock.on("error", () => {
        sock.destroy();
        finish(false);
      });
    } catch {
      finish(false);
    }
  });
}

async function emitPiPBrowserEvent(kind, label, opts = {}) {
  if (!PIP_ENABLED && !CURSOR_ENABLED) return;
  const pid = getBrowserPid();
  if (!pid) return;
  const payload = {
    cmd: "event",
    kind: kind || "click",
    pid,
    app: QUIET ? "Google Chrome" : "Chrome",
    title: String(opts.title || "").slice(0, 60),
    label: String(label || "").slice(0, 42),
    virtualDisplay: Boolean(QUIET),
    browser: true,
    source: "browser",
    silentCursor: true,
  };
  if (Array.isArray(opts.relRect) && opts.relRect.length === 4) {
    payload.relRect = opts.relRect;
  }
  const sent = await sendCursorSocket(payload, 90);
  if (sent) return;
  // Auto-launch quiet-cursor once if not running yet (non-blocking best-effort)
  const now = Date.now();
  if (now - lastCursorSpawnAt < 5000 || !existsSync(CURSOR_BIN)) return;
  lastCursorSpawnAt = now;
  try {
    const child = spawn(
      CURSOR_BIN,
      ["--socket", CURSOR_SOCKET, "--abort-file", ABORT_FILE, "--idle-exit", "600"],
      { detached: true, stdio: "ignore" },
    );
    child.unref();
    for (let i = 0; i < 12; i++) {
      await sleep(60);
      if (await sendCursorSocket(payload, 90)) return;
    }
  } catch {}
}

function checkEmergencyStop(toolName) {
  if (!existsSync(ABORT_FILE)) return;
  let reason = "emergency stop sentinel active";
  try {
    const parsed = JSON.parse(readFileSync(ABORT_FILE, "utf8"));
    if (parsed && parsed.reason) reason = String(parsed.reason);
  } catch {}
  throw new Error(
    `EMERGENCY_STOP active (${reason}) while running '${toolName}'. Clear via quiet-mac control(action:'resume') or quiet-cursor --resume.`,
  );
}

const log = (...a) => console.error("[pi-browser]", ...a);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Key specs for `press`. `text` is what makes the event behave like a real
// keypress (\r is what actually submits a form on Enter).
const KEY_SPEC = {
  Enter: { key: "Enter", code: "Enter", vk: 13, text: "\r" },
  Tab: { key: "Tab", code: "Tab", vk: 9 },
  Escape: { key: "Escape", code: "Escape", vk: 27 },
  Backspace: { key: "Backspace", code: "Backspace", vk: 8 },
  Delete: { key: "Delete", code: "Delete", vk: 46 },
  ArrowUp: { key: "ArrowUp", code: "ArrowUp", vk: 38 },
  ArrowDown: { key: "ArrowDown", code: "ArrowDown", vk: 40 },
  ArrowLeft: { key: "ArrowLeft", code: "ArrowLeft", vk: 37 },
  ArrowRight: { key: "ArrowRight", code: "ArrowRight", vk: 39 },
  Home: { key: "Home", code: "Home", vk: 36 },
  End: { key: "End", code: "End", vk: 35 },
  PageUp: { key: "PageUp", code: "PageUp", vk: 33 },
  PageDown: { key: "PageDown", code: "PageDown", vk: 34 },
  " ": { key: " ", code: "Space", vk: 32, text: " " },
};

/* ---------------------------------------------------- HTTP (devtools json) --- */

function httpJson(url, timeoutMs = 2000) {
  return new Promise((resolve, reject) => {
    const req = httpRequest(url, { method: "GET", timeout: timeoutMs }, (res) => {
      const chunks = [];
      res.on("data", (c) => chunks.push(c));
      res.on("end", () => {
        try {
          resolve(JSON.parse(Buffer.concat(chunks).toString("utf8")));
        } catch (e) {
          reject(e);
        }
      });
    });
    req.on("timeout", () => req.destroy(new Error("http timeout")));
    req.on("error", reject);
    req.end();
  });
}

/* ------------------------------------------------------- websocket client --- */

/**
 * Prefers the WebSocket built into Node (>=22): it is battle-tested, so the
 * hand-written client below is only a fallback for older runtimes.
 */
function connectWs(url) {
  if (typeof globalThis.WebSocket === "function") {
    let raw;
    try {
      raw = new globalThis.WebSocket(url);
    } catch (e) {
      log("native WebSocket rejected the url, falling back", e.message);
      return new MiniWebSocket(url, { timeoutMs: 15000 });
    }
    const handlers = { message: [], close: [] };
    const fire = (ev, arg) => {
      for (const h of handlers[ev] || []) {
        try {
          h(arg);
        } catch {}
      }
    };
    raw.addEventListener("message", (e) =>
      fire("message", typeof e.data === "string" ? e.data : String(e.data)),
    );
    raw.addEventListener("close", () => fire("close"));
    return {
      kind: "native",
      ready: new Promise((resolve, reject) => {
        raw.addEventListener("open", () => resolve());
        raw.addEventListener("error", () => reject(new Error("websocket connection failed")));
      }),
      on(ev, fn) {
        (handlers[ev] || (handlers[ev] = [])).push(fn);
        return this;
      },
      send(t) {
        try {
          raw.send(t);
        } catch {}
      },
      close() {
        try {
          raw.close();
        } catch {}
      },
    };
  }
  return new MiniWebSocket(url, { timeoutMs: 15000 });
}

class MiniWebSocket {
  constructor(url, { timeoutMs = 10000 } = {}) {
    this.url = url;
    this.buf = Buffer.alloc(0);
    this.open = false;
    this.closed = false;
    this.handlers = { message: [], close: [] };

    const m = /^ws:\/\/([^/:]+)(?::(\d+))?(\/.*)?$/.exec(url);
    if (!m) throw new Error(`unsupported ws url: ${url}`);
    this.host = m[1];
    this.port = Number(m[2] || 80);
    this.path = m[3] || "/";

    this.ready = new Promise((resolve, reject) => {
      this._resolveReady = resolve;
      this._rejectReady = reject;
    });

    this.sock = net.connect({ host: this.host, port: this.port });
    this.sock.setNoDelay(true);
    this.sock.setTimeout(timeoutMs, () => this._fail(new Error("websocket connect timeout")));

    this.key = crypto.randomBytes(16).toString("base64");
    let handshaken = false;

    this.sock.on("connect", () => {
      this.sock.setTimeout(0);
      this.sock.write(
        `GET ${this.path} HTTP/1.1\r\n` +
          `Host: ${this.host}:${this.port}\r\n` +
          `Upgrade: websocket\r\n` +
          `Connection: Upgrade\r\n` +
          `Sec-WebSocket-Key: ${this.key}\r\n` +
          `Sec-WebSocket-Version: 13\r\n\r\n`,
      );
    });

    this.sock.on("data", (chunk) => {
      this.buf = this.buf.length ? Buffer.concat([this.buf, chunk]) : chunk;

      if (!handshaken) {
        const idx = this.buf.indexOf("\r\n\r\n");
        if (idx < 0) return;
        const head = this.buf.subarray(0, idx).toString("latin1");
        this.buf = this.buf.subarray(idx + 4);
        if (!/^HTTP\/1\.1 101/.test(head)) {
          return this._fail(new Error(`websocket handshake failed: ${head.split("\r\n")[0]}`));
        }
        handshaken = true;
        this.open = true;
        this._resolveReady(this);
      }
      this._drain();
    });

    this.sock.on("error", (e) => this._fail(e));
    this.sock.on("close", () => {
      if (this.closed) return;
      this.closed = true;
      this.open = false;
      for (const h of this.handlers.close) {
        try {
          h();
        } catch {}
      }
    });
  }

  _fail(err) {
    if (!this.open) this._rejectReady(err);
    try {
      this.sock.destroy();
    } catch {}
  }

  on(event, fn) {
    (this.handlers[event] || (this.handlers[event] = [])).push(fn);
    return this;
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

      // text/binary/continuation — CDP always sends a single final text frame,
      // but accumulate fragments defensively.
      if (opcode === 0x1 || opcode === 0x2 || opcode === 0x0) {
        this._frag = this._frag ? Buffer.concat([this._frag, payload]) : payload;
        if (fin) {
          const data = this._frag.toString("utf8");
          this._frag = null;
          for (const h of this.handlers.message) {
            try {
              h(data);
            } catch {}
          }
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

  send(text) {
    this._frame(0x1, Buffer.from(text, "utf8"));
  }

  close() {
    if (this.closed) return;
    try {
      this._frame(0x8, Buffer.alloc(0));
    } catch {}
    this.closed = true;
    this.open = false;
    try {
      this.sock.end();
    } catch {}
    try {
      this.sock.destroy();
    } catch {}
  }
}

/* ------------------------------------------------------------------ CDP ---- */

class CDP {
  constructor(ws) {
    this.ws = ws;
    this.nextId = 0;
    this.pending = new Map();
    this.listeners = [];

    ws.on("message", (data) => {
      let msg;
      try {
        msg = JSON.parse(data);
      } catch {
        return;
      }
      if (msg.id !== undefined) {
        const p = this.pending.get(msg.id);
        if (!p) return;
        this.pending.delete(msg.id);
        clearTimeout(p.timer);
        if (msg.error) p.reject(new Error(msg.error.message || "CDP error"));
        else p.resolve(msg.result);
        return;
      }
      for (const l of this.listeners) {
        try {
          l(msg);
        } catch {}
      }
    });

    ws.on("close", () => {
      for (const [, p] of this.pending) {
        clearTimeout(p.timer);
        p.reject(new Error("browser connection closed"));
      }
      this.pending.clear();
      for (const l of this.listeners) {
        try {
          l({ method: "__closed" });
        } catch {}
      }
    });
  }

  on(fn) {
    this.listeners.push(fn);
  }

  send(method, params = {}, sessionId, timeoutMs = TOOL_TIMEOUT_MS) {
    const id = ++this.nextId;
    const payload = { id, method, params };
    if (sessionId) payload.sessionId = sessionId;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        if (this.pending.delete(id)) reject(new Error(`CDP timeout: ${method}`));
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      try {
        this.ws.send(JSON.stringify(payload));
      } catch (e) {
        this.pending.delete(id);
        clearTimeout(timer);
        reject(e);
      }
    });
  }
}

const state = {
  proc: null,
  cdp: null,
  starting: null,
  active: null,
  sessions: new Map(),
  attaching: new Map(),
};

/* ------------------------------------------------------- browser lifecycle -- */

async function readPort(portFile) {
  if (!existsSync(portFile)) return null;
  const first = (readFileSync(portFile, "utf8").split("\n")[0] || "").trim();
  const p = Number(first);
  return Number.isInteger(p) && p > 0 ? p : null;
}

async function portAlive(port) {
  try {
    const j = await httpJson(`http://127.0.0.1:${port}/json/version`, 1500);
    return Boolean(j && j.webSocketDebuggerUrl);
  } catch {
    return false;
  }
}

/** 读 quietchrome 的 state，拿到它那块虚拟屏上的 Chrome 的 CDP 端口。 */
function quietChromePort() {
  try {
    const st = JSON.parse(readFileSync(QUIET_STATE, "utf8"));
    return st && st.port ? Number(st.port) : null;
  } catch {
    return null;
  }
}

/** 公共收尾：接好事件、发现 target。静默模式与普通模式都走这里。 */
async function finishAttach(ws) {
  const cdp = new CDP(ws);
  state.cdp = cdp;
  state.sessions.clear();
  state.active = null;

    cdp.on(async (msg) => {
      if (msg.method === "__closed") {
        state.cdp = null;
        state.sessions.clear();
        state.active = null;
        return;
      }
      if (msg.method === "Target.targetCreated" || msg.method === "Target.targetInfoChanged") {
        const t = msg.params && msg.params.targetInfo;
        if (t && t.type === "page" && !String(t.url).startsWith("devtools://")) {
          await attach(t.targetId, msg.method === "Target.targetCreated");
        }
        return;
      }
      if (msg.method === "Target.targetDestroyed") {
        const id = msg.params && msg.params.targetId;
        if (id) {
          state.sessions.delete(id);
          if (state.active === id) state.active = null;
        }
        return;
      }
      if (msg.method === "Page.javascriptDialogOpening" && msg.sessionId) {
        try {
          await cdp.send("Page.handleJavaScriptDialog", { accept: true }, msg.sessionId);
        } catch {}
      }
    });

    await cdp.send("Target.setDiscoverTargets", { discover: true });

    const { targetInfos } = await cdp.send("Target.getTargets");
    const pages = (targetInfos || []).filter(
      (t) => t.type === "page" && !String(t.url).startsWith("devtools://"),
    );
    for (const t of pages) await attach(t.targetId, false);
    if (pages[0]) state.active = pages[0].targetId;

    if (!state.active) {
      const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank" });
      await attach(targetId, false);
      state.active = targetId;
    }

  log("attached");
  return cdp;
}


async function ensureBrowser() {
  if (state.cdp) return state.cdp;
  if (state.starting) return state.starting;

  state.starting = (async () => {
    // 静默模式：优先挂在 quietchrome 已经建好的虚拟屏 Chrome 上。
    // 只负责拿到 wsUrl，后面的 handler / target 发现走同一条公共路径。
    if (QUIET) {
      let qp = quietChromePort();
      if (qp && !(await portAlive(qp))) qp = null;
      if (!qp) {
        log("quiet mode: no live quietchrome, launching one via quiet-display-mcp");
        await new Promise((resolve) => {
          const ch = spawn(process.execPath, [join(HOME_MCP, "quiet-display-mcp.mjs"), "start"], {
            stdio: "ignore",
          });
          ch.on("exit", resolve);
          ch.on("error", resolve);
        });
        qp = quietChromePort();
      }
      if (qp) {
        try {
          const j = await httpJson(`http://127.0.0.1:${qp}/json/version`, 4000);
          if (j && j.webSocketDebuggerUrl) {
            state.port = qp;
            log("quiet mode: attaching to existing quiet Chrome on port", qp);
            const ws = connectWs(j.webSocketDebuggerUrl);
            await ws.ready;
            return finishAttach(ws);
          }
        } catch (e) {
          log("quiet attach failed:", e.message);
        }
      }
      log("quiet mode unavailable, falling back to a normal launch");
    }

    mkdirSync(PROFILE, { recursive: true });
    const portFile = join(PROFILE, "DevToolsActivePort");

    let port = await readPort(portFile);
    if (port && !(await portAlive(port))) {
      port = null;
      try {
        rmSync(portFile, { force: true });
      } catch {}
    }

    if (!port) {
      if (!existsSync(CHROME)) throw new Error(`Chrome not found at ${CHROME}`);

      // Headless flag naming changed across Chrome versions; try the modern
      // forms first and fall back. The last attempt is headful, which always
      // works but needs a display.
      const modes = HEADLESS ? [["--headless"], ["--headless=new"], []] : [[]];

      for (const mode of modes) {
        try {
          rmSync(portFile, { force: true });
        } catch {}

        const args = [
          ...mode,
          `--user-data-dir=${PROFILE}`,
          "--remote-debugging-port=0",
          "--no-first-run",
          "--no-default-browser-check",
          "--disable-background-timer-throttling",
          "--disable-backgrounding-occluded-windows",
          "--disable-renderer-backgrounding",
          "--disable-features=Translate,MediaRouter,OptimizationHints,CalculateNativeWinOcclusion",
          "--disable-blink-features=AutomationControlled",
          `--window-size=${VIEWPORT.width},${VIEWPORT.height}`,
          ...(PROXY ? [`--proxy-server=${PROXY}`] : []),
          "about:blank",
        ];

        state.proc = spawn(CHROME, args, { stdio: "ignore" });
        state.proc.on("error", (e) => log("chrome spawn error", e.message));
        state.proc.on("exit", (code) => {
          log("chrome exited", code);
          state.proc = null;
        });

        const deadline = Date.now() + 25000;
        while (Date.now() < deadline) {
          port = await readPort(portFile);
          if (port) break;
          if (!state.proc) break; // Chrome died on this mode
          await sleep(200);
        }
        if (port) break;

        log("launch mode failed:", mode.join(" ") || "(headful)");
        if (state.proc) {
          try {
            state.proc.kill("SIGKILL");
          } catch {}
          state.proc = null;
        }
      }
      if (!port) throw new Error("Chrome did not expose a debugging port in time");
    }

    let wsUrl = null;
    for (let i = 0; i < 40 && !wsUrl; i++) {
      try {
        const j = await httpJson(`http://127.0.0.1:${port}/json/version`, 1500);
        if (j && j.webSocketDebuggerUrl) wsUrl = j.webSocketDebuggerUrl;
      } catch {}
      if (!wsUrl) await sleep(250);
    }
    if (!wsUrl) throw new Error("Could not reach the Chrome DevTools endpoint");

    const ws = connectWs(wsUrl);
    await ws.ready;

    const cdp = new CDP(ws);
    state.cdp = cdp;
    state.sessions.clear();
    state.active = null;

    cdp.on(async (msg) => {
      if (msg.method === "__closed") {
        state.cdp = null;
        state.sessions.clear();
        state.active = null;
        return;
      }
      if (msg.method === "Target.targetCreated" || msg.method === "Target.targetInfoChanged") {
        const t = msg.params && msg.params.targetInfo;
        if (t && t.type === "page" && !String(t.url).startsWith("devtools://")) {
          await attach(t.targetId, msg.method === "Target.targetCreated");
        }
        return;
      }
      if (msg.method === "Target.targetDestroyed") {
        const id = msg.params && msg.params.targetId;
        if (id) {
          state.sessions.delete(id);
          if (state.active === id) state.active = null;
        }
        return;
      }
      if (msg.method === "Page.javascriptDialogOpening" && msg.sessionId) {
        try {
          await cdp.send("Page.handleJavaScriptDialog", { accept: true }, msg.sessionId);
        } catch {}
      }
    });

    await cdp.send("Target.setDiscoverTargets", { discover: true });

    const { targetInfos } = await cdp.send("Target.getTargets");
    const pages = (targetInfos || []).filter(
      (t) => t.type === "page" && !String(t.url).startsWith("devtools://"),
    );
    for (const t of pages) await attach(t.targetId, false);
    if (pages[0]) state.active = pages[0].targetId;

    if (!state.active) {
      const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank" });
      await attach(targetId, false);
      state.active = targetId;
    }

    log("attached");
    return cdp;
  })();

  try {
    return await state.starting;
  } finally {
    state.starting = null;
  }
}

async function attach(targetId, makeActive) {
  if (state.sessions.has(targetId)) {
    if (makeActive) state.active = targetId;
    return state.sessions.get(targetId);
  }
  // targetCreated events and the initial getTargets sweep can race; dedupe.
  if (state.attaching.has(targetId)) return state.attaching.get(targetId);

  const cdp = state.cdp;
  if (!cdp) return null;

  const promise = (async () => {
    try {
      const { sessionId } = await cdp.send("Target.attachToTarget", { targetId, flatten: true });
      state.sessions.set(targetId, sessionId);
      await cdp.send("Page.enable", {}, sessionId);
      await cdp.send("Runtime.enable", {}, sessionId);
      try {
        await cdp.send(
          "Emulation.setDeviceMetricsOverride",
          { width: VIEWPORT.width, height: VIEWPORT.height, deviceScaleFactor: 1, mobile: false },
          sessionId,
        );
      } catch {}
      if (makeActive || !state.active) state.active = targetId;
      return sessionId;
    } catch (e) {
      log("attach failed", targetId, e.message);
      return null;
    } finally {
      state.attaching.delete(targetId);
    }
  })();

  state.attaching.set(targetId, promise);
  return promise;
}

async function activeSession() {
  const cdp = await ensureBrowser();
  if (state.active && state.sessions.has(state.active)) return state.sessions.get(state.active);

  // The active target can disappear (tab replaced, renderer swap). Re-sync with
  // Chrome before falling back to a brand-new tab, so the page the user is
  // looking at is never silently swapped for about:blank.
  try {
    const { targetInfos } = await cdp.send("Target.getTargets");
    const live = (targetInfos || []).filter(
      (t) => t.type === "page" && !String(t.url).startsWith("devtools://"),
    );
    const liveIds = new Set(live.map((t) => t.targetId));
    for (const [targetId] of state.sessions) {
      if (!liveIds.has(targetId)) state.sessions.delete(targetId);
    }
    for (const t of live) {
      const sid = await attach(t.targetId, false);
      if (sid) {
        state.active = t.targetId;
        return sid;
      }
    }
  } catch {}

  for (const [targetId] of state.sessions) {
    state.active = targetId;
    return state.sessions.get(targetId);
  }
  const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank" });
  const s = await attach(targetId, true);
  if (!s) throw new Error("could not open a browser tab");
  return s;
}

/* --------------------------------------------------------------- evaluate --- */

async function evaluate(expression) {
  const cdp = await ensureBrowser();
  const sessionId = await activeSession();
  const r = await cdp.send(
    "Runtime.evaluate",
    { expression, awaitPromise: true, returnByValue: true, userGesture: true },
    sessionId,
  );
  if (r.exceptionDetails) {
    const d = r.exceptionDetails;
    throw new Error(d.exception && d.exception.description ? d.exception.description : d.text || "page exception");
  }
  return r.result ? r.result.value : undefined;
}

const run = (fn, ...args) =>
  evaluate(`(${fn.toString()})(${args.map((a) => JSON.stringify(a)).join(",")})`);

/* ------------------------------------------------------- page-side helpers -- */

// NOTE: these functions are stringified and evaluated inside the page, so they
// must be fully self-contained (no closures over module scope).

function pageSnapshot(limit) {
  const cap = Number(limit) > 0 ? Number(limit) : 300;
  const SEL =
    'a[href],button,input,select,textarea,summary,[role="button"],[role="link"],[role="textbox"],[role="checkbox"],[role="radio"],[role="tab"],[role="combobox"],[role="switch"],[role="menuitem"],[contenteditable=""],[contenteditable="true"],[onclick]';
  const docs = [document];
  for (const f of document.querySelectorAll("iframe,frame")) {
    try {
      if (f.contentDocument) docs.push(f.contentDocument);
    } catch (e) {}
  }
  for (const doc of docs) {
    for (const el of doc.querySelectorAll("[data-pi-ref]")) el.removeAttribute("data-pi-ref");
  }

  const isVisible = (el) => {
    const r = el.getBoundingClientRect();
    if (r.width < 2 || r.height < 2) return false;
    const s = getComputedStyle(el);
    return !(s.visibility === "hidden" || s.display === "none" || Number(s.opacity) === 0);
  };
  const clean = (s) => String(s || "").replace(/\s+/g, " ").trim().replace(/"/g, "'");
  const labelOf = (el) => {
    let t = clean(el.innerText);
    if (!t)
      t = clean(
        el.getAttribute("aria-label") ||
          el.getAttribute("placeholder") ||
          el.getAttribute("title") ||
          el.getAttribute("alt") ||
          el.value ||
          "",
      );
    if (!t) t = clean(el.getAttribute("name") || el.id || "");
    return t.slice(0, 80);
  };

  const elements = [];
  let n = 0;
  let full = false;
  for (const doc of docs) {
    if (full) break;
    for (const el of doc.querySelectorAll(SEL)) {
      if (!isVisible(el)) continue;
      const tag = el.tagName.toLowerCase();
      const type = (el.getAttribute("type") || "").toLowerCase();
      if (tag === "input" && type === "hidden") continue;
      const ref = "e" + ++n;
      el.setAttribute("data-pi-ref", ref);
      const parts = ["@" + ref, type ? tag + "[" + type + "]" : tag];
      const t = labelOf(el);
      if (t) parts.push('"' + t + '"');
      if ((tag === "input" || tag === "textarea") && el.value)
        parts.push('value="' + clean(el.value).slice(0, 40) + '"');
      if (tag === "select") {
        const o = el.options[el.selectedIndex];
        if (o) parts.push('selected="' + clean(o.text).slice(0, 40) + '"');
      }
      if (el.getAttribute("aria-expanded"))
        parts.push("expanded=" + el.getAttribute("aria-expanded"));
      if (el.disabled || el.getAttribute("aria-disabled") === "true") parts.push("[disabled]");
      elements.push(parts.join(" "));
      if (elements.length >= cap) {
        full = true;
        break;
      }
    }
  }

  const headings = [];
  for (const doc of docs) {
    for (const h of doc.querySelectorAll("h1,h2,h3")) {
      if (!isVisible(h)) continue;
      const t = clean(h.innerText);
      if (t) headings.push(h.tagName.toLowerCase() + ": " + t.slice(0, 90));
      if (headings.length >= 25) break;
    }
  }

  let text = "";
  try {
    text = document.body ? clean(document.body.innerText).slice(0, 3000) : "";
  } catch (e) {}

  return {
    url: location.href,
    title: document.title,
    frames: docs.length - 1,
    headings: headings,
    elements: elements,
    text: text,
  };
}

function pageClick(ref) {
  /* NOTE: runs inside the page (stringified) - self-contained on purpose. */
  const docs = [document];
  for (const f of document.querySelectorAll("iframe,frame")) {
    try {
      if (f.contentDocument) docs.push(f.contentDocument);
    } catch (e) {}
  }
  let el = null;
  if (/^e\d+$/.test(ref)) {
    for (const doc of docs) {
      el = doc.querySelector('[data-pi-ref="' + ref + '"]');
      if (el) break;
    }
  }
  if (!el) {
    for (const doc of docs) {
      try {
        el = doc.querySelector(ref);
        if (el) break;
      } catch (e) {}
    }
  }
  if (!el) return { ok: false, error: "ref " + ref + " not found - take a new snapshot" };
  el.scrollIntoView({ block: "center", inline: "center" });
  try {
    el.focus();
  } catch (e) {}
  el.click();
  return {
    ok: true,
    tag: el.tagName.toLowerCase(),
    label: String(el.innerText || el.getAttribute("aria-label") || el.value || "")
      .trim()
      .slice(0, 60),
  };
}

function pageType(ref, text, submit) {
  /* NOTE: runs inside the page (stringified) - self-contained on purpose. */
  const docs = [document];
  for (const f of document.querySelectorAll("iframe,frame")) {
    try {
      if (f.contentDocument) docs.push(f.contentDocument);
    } catch (e) {}
  }
  let el = null;
  // @ref first, then a CSS selector, so no snapshot is needed when the target
  // is easy to name.
  if (/^e\d+$/.test(ref)) {
    for (const doc of docs) {
      el = doc.querySelector('[data-pi-ref="' + ref + '"]');
      if (el) break;
    }
  }
  if (!el) {
    for (const doc of docs) {
      try {
        el = doc.querySelector(ref);
        if (el) break;
      } catch (e) {}
    }
  }
  if (!el) return { ok: false, error: "ref " + ref + " not found - take a new snapshot" };
  el.scrollIntoView({ block: "center" });
  try {
    el.focus();
  } catch (e) {}
  const win = el.ownerDocument.defaultView || window;
  if (el.isContentEditable) {
    el.textContent = text;
  } else {
    let proto = win.HTMLInputElement.prototype;
    if (el.tagName === "TEXTAREA") proto = win.HTMLTextAreaElement.prototype;
    else if (el.tagName === "SELECT") proto = win.HTMLSelectElement.prototype;
    const desc = Object.getOwnPropertyDescriptor(proto, "value");
    if (desc && desc.set) desc.set.call(el, text);
    else el.value = text;
  }
  el.dispatchEvent(new win.Event("input", { bubbles: true }));
  el.dispatchEvent(new win.Event("change", { bubbles: true }));

  if (!submit) return { ok: true, submitted: false };

  const form = el.form || el.closest("form");
  const key = {
    key: "Enter",
    code: "Enter",
    keyCode: 13,
    which: 13,
    bubbles: true,
    cancelable: true,
  };
  el.dispatchEvent(new win.KeyboardEvent("keydown", key));
  el.dispatchEvent(new win.KeyboardEvent("keyup", key));
  if (form) {
    try {
      if (typeof form.requestSubmit === "function") form.requestSubmit();
      else form.submit();
    } catch (e) {}
  }
  return { ok: true, submitted: true, form: Boolean(form) };
}

function pagePress(key) {
  /* Fallback only: synthetic events for keys that CDP does not express. */
  const el = document.activeElement || document.body;
  const win = el.ownerDocument.defaultView || window;
  const opts = { key: key, bubbles: true, cancelable: true };
  el.dispatchEvent(new win.KeyboardEvent("keydown", opts));
  el.dispatchEvent(new win.KeyboardEvent("keyup", opts));
  if (key === "Enter") {
    const form = el.form || (el.closest && el.closest("form"));
    if (form) {
      try {
        if (typeof form.requestSubmit === "function") form.requestSubmit();
        else form.submit();
      } catch (e) {}
    }
  }
  return { ok: true, key: key, focused: el.tagName.toLowerCase() };
}

function pageScroll(direction, pixels) {
  const deltas = { down: [0, pixels], up: [0, -pixels], bottom: [0, 1000000], top: [0, -1000000] };
  const d = deltas[direction] || deltas.down;
  window.scrollBy(d[0], d[1]);
  return { ok: true, scrollY: Math.round(window.scrollY) };
}

function pageInfo() {
  return { url: location.href, title: document.title };
}

function pageCursorFx(ref, kind, label, accentColor) {
  /* Self-contained, CSP-safe (no innerHTML / style tags), Shadow-DOM isolated visual AI cursor overlay. */
  try {
    if (!document || !document.documentElement) return { ok: false };
    const color = accentColor || "#339CFF";
    let rect = null;
    if (ref) {
      const docs = [document];
      for (const f of document.querySelectorAll("iframe,frame")) {
        try {
          if (f.contentDocument) docs.push(f.contentDocument);
        } catch (e) {}
      }
      let el = null;
      let ownerFrame = null;
      if (/^e\d+$/.test(ref)) {
        for (let i = 0; i < docs.length; i++) {
          el = docs[i].querySelector('[data-pi-ref="' + ref + '"]');
          if (el) {
            if (i > 0) ownerFrame = document.querySelectorAll("iframe,frame")[i - 1] || null;
            break;
          }
        }
      }
      if (!el) {
        for (let i = 0; i < docs.length; i++) {
          try {
            el = docs[i].querySelector(ref);
            if (el) {
              if (i > 0) ownerFrame = document.querySelectorAll("iframe,frame")[i - 1] || null;
              break;
            }
          } catch (e) {}
        }
      }
      if (el) {
        try {
          el.scrollIntoView({ block: "center", inline: "center" });
        } catch (e) {}
        const r = el.getBoundingClientRect();
        let ox = 0;
        let oy = 0;
        if (ownerFrame) {
          const fr = ownerFrame.getBoundingClientRect();
          ox = fr.left;
          oy = fr.top;
        }
        if (r.width > 0 && r.height > 0) {
          rect = { x: r.left + ox, y: r.top + oy, w: r.width, h: r.height };
        }
      }
    }

    const tx = rect ? rect.x + rect.w / 2 : window.innerWidth * 0.5;
    const ty = rect ? rect.y + rect.h / 2 : window.innerHeight * 0.5;

    let host = document.getElementById("__qcu_cursor_host");
    if (!host) {
      host = document.createElement("div");
      host.id = "__qcu_cursor_host";
      host.setAttribute("aria-hidden", "true");
      host.style.cssText =
        "position:fixed;inset:0;pointer-events:none;z-index:2147483647;overflow:hidden;contain:layout style;";
      const shadow = host.attachShadow({ mode: "open" });

      const layer = document.createElement("div");
      layer.id = "layer";
      layer.style.cssText = "position:fixed;inset:0;pointer-events:none;transition:opacity 0.35s ease;opacity:0;";

      const box = document.createElement("div");
      box.id = "box";
      box.style.cssText =
        "position:fixed;pointer-events:none;border-radius:6px;box-sizing:border-box;transition:opacity 0.3s ease;opacity:0;";

      const trail = document.createElement("div");
      trail.id = "trail";
      trail.style.cssText = "position:fixed;inset:0;pointer-events:none;";

      const cursor = document.createElement("div");
      cursor.id = "cursor";
      cursor.style.cssText =
        "position:fixed;left:0;top:0;pointer-events:none;will-change:transform;transition:transform 0.24s cubic-bezier(0.22,1,0.36,1);";

      const svgNS = "http://www.w3.org/2000/svg";
      const svg = document.createElementNS(svgNS, "svg");
      svg.setAttribute("width", "24");
      svg.setAttribute("height", "28");
      svg.setAttribute("viewBox", "0 0 24 28");
      svg.style.cssText = "display:block;filter:drop-shadow(0 2px 5px rgba(0,0,0,0.35));";
      const poly = document.createElementNS(svgNS, "path");
      poly.setAttribute("d", "M1 1 L1 22 L7 17 L11 25 L14 23.5 L10 15.5 L17.5 15 Z");
      poly.setAttribute("fill", color);
      poly.setAttribute("stroke", "#ffffff");
      poly.setAttribute("stroke-width", "1.8");
      poly.setAttribute("stroke-linejoin", "round");
      svg.appendChild(poly);
      cursor.appendChild(svg);

      const badge = document.createElement("div");
      badge.id = "badge";
      badge.style.cssText =
        "position:absolute;left:18px;top:22px;padding:3px 9px;border-radius:999px;background:rgba(15,23,42,0.88);color:#fff;font:500 11px/1.3 -apple-system,BlinkMacSystemFont,sans-serif;white-space:nowrap;border:1px solid " +
        color +
        ";box-shadow:0 2px 8px rgba(0,0,0,0.28);";
      cursor.appendChild(badge);

      layer.appendChild(trail);
      layer.appendChild(box);
      layer.appendChild(cursor);
      shadow.appendChild(layer);
      document.documentElement.appendChild(host);
    }

    const shadow = host.shadowRoot;
    if (!shadow) return { ok: false };
    const layer = shadow.getElementById("layer");
    const box = shadow.getElementById("box");
    const trail = shadow.getElementById("trail");
    const cursor = shadow.getElementById("cursor");
    const badge = shadow.getElementById("badge");

    const prevX = Number(host.dataset.qcuX || tx - 36);
    const prevY = Number(host.dataset.qcuY || ty - 28);
    host.dataset.qcuX = String(tx);
    host.dataset.qcuY = String(ty);

    layer.style.opacity = "1";
    cursor.style.transform = "translate3d(" + tx + "px," + ty + "px,0)";
    badge.textContent = String(label || kind || "AI").slice(0, 36);

    // Draw fading trail dots along travel segment
    const dist = Math.hypot(tx - prevX, ty - prevY);
    if (dist > 8) {
      const steps = Math.min(12, Math.max(4, Math.floor(dist / 24)));
      for (let i = 1; i < steps; i++) {
        const f = i / steps;
        const dot = document.createElement("div");
        const sz = 3 + f * 4;
        dot.style.cssText =
          "position:fixed;border-radius:50%;pointer-events:none;background:" +
          color +
          ";left:" +
          (prevX + (tx - prevX) * f - sz / 2) +
          "px;top:" +
          (prevY + (ty - prevY) * f - sz / 2) +
          "px;width:" +
          sz +
          "px;height:" +
          sz +
          "px;opacity:" +
          (0.18 + f * 0.48).toFixed(2) +
          ";transition:opacity 0.55s ease;";
        trail.appendChild(dot);
        setTimeout(() => {
          dot.style.opacity = "0";
          setTimeout(() => dot.remove(), 560);
        }, 40 + i * 18);
      }
    }

    // Highlight bounding box
    if (rect) {
      const kindColor =
        kind === "type" ? "#22C55E" : kind === "scroll" ? "#A855F7" : color;
      box.style.left = rect.x - 2 + "px";
      box.style.top = rect.y - 2 + "px";
      box.style.width = rect.w + 4 + "px";
      box.style.height = rect.h + 4 + "px";
      box.style.border = "2px solid " + kindColor;
      box.style.background = kindColor + "1A";
      box.style.opacity = "1";
    } else {
      box.style.opacity = "0";
    }

    // Expanding ripple at target center
    const ripple = document.createElement("div");
    ripple.style.cssText =
      "position:fixed;border-radius:50%;pointer-events:none;left:" +
      (tx - 6) +
      "px;top:" +
      (ty - 6) +
      "px;width:12px;height:12px;border:2px solid " +
      color +
      ";opacity:0.9;transform:scale(1);transition:transform 0.5s ease-out,opacity 0.5s ease-out;";
    trail.appendChild(ripple);
    setTimeout(() => {
      ripple.style.transform = "scale(3.6)";
      ripple.style.opacity = "0";
      setTimeout(() => ripple.remove(), 520);
    }, 20);

    // Idle auto-fade timer
    if (window.__qcuFadeTimer) clearTimeout(window.__qcuFadeTimer);
    window.__qcuFadeTimer = setTimeout(() => {
      layer.style.opacity = "0";
      box.style.opacity = "0";
    }, 2200);

    const vw = Math.max(1, window.innerWidth || 1440);
    const vh = Math.max(1, window.innerHeight || 900);
    // Map viewport coords into Chrome window coords (reserving ~9% top chrome tab/toolbar area)
    let relRect = null;
    if (rect && rect.w > 0 && rect.h > 0) {
      relRect = [
        Math.max(0, Math.min(0.98, rect.x / vw)),
        Math.max(0.08, Math.min(0.98, 0.09 + 0.91 * (rect.y / vh))),
        Math.max(0.02, Math.min(1, rect.w / vw)),
        Math.max(0.02, Math.min(0.91, 0.91 * (rect.h / vh))),
      ];
    } else {
      relRect = [
        Math.max(0, Math.min(0.96, (tx - 16) / vw)),
        Math.max(0.08, Math.min(0.96, 0.09 + 0.91 * ((ty - 16) / vh))),
        0.04,
        0.04,
      ];
    }
    return { ok: true, x: Math.round(tx), y: Math.round(ty), relRect, title: document.title || "" };
  } catch (e) {
    return { ok: false };
  }
}

/* --------------------------------------------------------------- waiting ---- */

async function waitForLoad(maxMs = 20000) {
  const deadline = Date.now() + maxMs;
  while (Date.now() < deadline) {
    try {
      const s = await evaluate("document.readyState");
      if (s === "complete") {
        await sleep(300);
        return true;
      }
    } catch {}
    await sleep(150);
  }
  return false;
}

/* ------------------------------------------------------------------ tools --- */

const TOOLS = [
  {
    name: "navigate",
    description: "Open a URL and wait for the page to load. Then call `snapshot`.",
    inputSchema: {
      type: "object",
      properties: { url: { type: "string", description: "Absolute URL, e.g. https://example.com" } },
      required: ["url"],
    },
  },
  {
    name: "snapshot",
    description:
      "Compact text view of the page: interactive elements with refs (@e1, @e2...), headings and page text. Refs are used by `click`/`type` and expire on the next snapshot. Page text is omitted on pages with many controls unless text:true.",
    inputSchema: {
      type: "object",
      properties: {
        limit: { type: "number", description: "Max interactive elements, default 300" },
        text: { type: "boolean", description: "Force-include the page text" },
      },
    },
  },
  {
    name: "click",
    description:
      "Click an element: pass an @ref from the latest snapshot, or a CSS selector. Follow with `snapshot` to observe the result.",
    inputSchema: {
      type: "object",
      properties: {
        ref: { type: "string", description: "@e12, e12, or a CSS selector like #login" },
      },
      required: ["ref"],
    },
  },
  {
    name: "type",
    description:
      "Type text into an input, textarea or contenteditable element (@ref from the snapshot, or a CSS selector). submit=true also presses Enter and submits the form.",
    inputSchema: {
      type: "object",
      properties: {
        ref: { type: "string", description: "@e12, e12, or a CSS selector like input[name=q]" },
        text: { type: "string" },
        submit: { type: "boolean", description: "Submit the form afterwards. Default false." },
      },
      required: ["ref", "text"],
    },
  },
  {
    name: "press",
    description: "Press a key on the focused element: Enter, Escape, Tab, ArrowDown, PageDown...",
    inputSchema: {
      type: "object",
      properties: { key: { type: "string" } },
      required: ["key"],
    },
  },
  {
    name: "scroll",
    description: "Scroll the page: direction down|up|top|bottom, pixels default 800.",
    inputSchema: {
      type: "object",
      properties: {
        direction: { type: "string", enum: ["down", "up", "top", "bottom"] },
        pixels: { type: "number" },
      },
      required: ["direction"],
    },
  },
  {
    name: "wait",
    description: "Wait for a CSS selector to appear, or just wait N seconds when no selector is given.",
    inputSchema: {
      type: "object",
      properties: {
        selector: { type: "string" },
        seconds: { type: "number", description: "Max seconds to wait, default 10" },
      },
    },
  },
  {
    name: "eval",
    description:
      "Run a JavaScript expression in the page and return its value as JSON. Use it to extract structured data the snapshot does not show.",
    inputSchema: {
      type: "object",
      properties: { code: { type: "string", description: "JS expression, e.g. document.title" } },
      required: ["code"],
    },
  },
  {
    name: "back",
    description: "Go back one step in history and wait for the page to load.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "tabs",
    description:
      "Tabs: action=list (default) | switch (needs index) | new (needs url) | close (needs index).",
    inputSchema: {
      type: "object",
      properties: {
        action: { type: "string", enum: ["list", "switch", "new", "close"] },
        index: { type: "number", description: "0-based index from action=list" },
        url: { type: "string" },
      },
    },
  },
  {
    name: "batch",
    description:
      "Execute multiple browser steps (`navigate`, `click`, `type`, `press`, `scroll`, `wait`, `snapshot`) in a single MCP round-trip. Checks emergency stop before every step.",
    inputSchema: {
      type: "object",
      properties: {
        steps: {
          type: "array",
          description: "Ordered array of step objects, each with `op` and tool-specific fields.",
          items: { type: "object" },
        },
        stop_on_error: { type: "boolean", description: "Stop on first error (default true)" },
      },
      required: ["steps"],
    },
  },
  {
    name: "quit",
    description: "Close Chrome entirely (stops the browser this server launched).",
    inputSchema: { type: "object", properties: {} },
  },
];

const text = (t) => ({ content: [{ type: "text", text: String(t) }] });
const json = (o) => text(JSON.stringify(o, null, 2));

function formatSnapshot(s, wantText) {
  const out = [`URL: ${s.url}`];
  if (s.title) out.push(`TITLE: ${s.title}`);
  if (s.frames > 0) out.push(`IFRAMES: ${s.frames} (same-origin frames included)`);
  if (s.headings.length) out.push("", "HEADINGS:", ...s.headings.map((h) => "  " + h));
  out.push("", `INTERACTIVE (${s.elements.length}):`);
  out.push(s.elements.length ? s.elements.map((e) => "  " + e).join("\n") : "  (none)");
  // Dense pages repeat their text in the element list; only add it when asked
  // for or when there is little to click, which keeps snapshots small.
  const showText = wantText === undefined ? s.elements.length < 20 : Boolean(wantText);
  if (s.text) {
    if (showText) out.push("", "TEXT:", s.text.slice(0, 2500));
    else out.push("", `(page text omitted: ${s.text.length} chars - call eval, or snapshot with text:true)`);
  }
  return out.join("\n");
}

async function listTabs() {
  const { targetInfos } = await state.cdp.send("Target.getTargets");
  return (targetInfos || []).filter(
    (t) => t.type === "page" && !String(t.url).startsWith("devtools://"),
  );
}

async function callTool(name, args = {}) {
  if (name !== "quit" && name !== "tabs" && name !== "snapshot") {
    checkEmergencyStop(name);
  }
  if (name !== "quit") await ensureBrowser();

  switch (name) {
    case "navigate": {
      const url = String(args.url || "").trim();
      if (!/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(url))
        throw new Error("url must be absolute, e.g. https://example.com");
      const sid = await activeSession();
      let hostLabel = url;
      try { hostLabel = new URL(url).hostname || url; } catch {}
      emitPiPBrowserEvent("inspect", `打开 ${hostLabel}`).catch(() => {});
      await state.cdp.send("Page.navigate", { url }, sid);
      const ok = await waitForLoad();
      const info = await run(pageInfo);
      emitPiPBrowserEvent("inspect", `已加载 ${hostLabel}`, { title: info?.title || hostLabel }).catch(() => {});
      return text(
        `${ok ? "loaded" : "load timed out (page may still be usable)"}\n${JSON.stringify(info)}`,
      );
    }
    case "snapshot": {
      const want = Number(args.limit);
      const limit = Math.min(1000, Math.max(1, Number.isFinite(want) && want > 0 ? want : 300));
      const s = await run(pageSnapshot, limit);
      emitPiPBrowserEvent("inspect", "读取页面快照", { title: s?.title || "" }).catch(() => {});
      return text(formatSnapshot(s, args.text));
    }
    case "click": {
      const cleanRef = String(args.ref || "").replace(/^@/, "");
      let fx = null;
      if (CURSOR_ENABLED) {
        try {
          fx = await run(pageCursorFx, cleanRef, "click", `点击 ${cleanRef}`, CURSOR_COLOR);
        } catch {}
      }
      emitPiPBrowserEvent("press", `点击 @${cleanRef}`, { title: fx?.title || "", relRect: fx?.relRect }).catch(() => {});
      const r = await run(pageClick, cleanRef);
      await sleep(450);
      return json(r);
    }
    case "type": {
      const cleanRef = String(args.ref || "").replace(/^@/, "");
      const txt = String(args.text == null ? "" : args.text);
      let fx = null;
      if (CURSOR_ENABLED) {
        try {
          fx = await run(pageCursorFx, cleanRef, "type", `输入 ${txt.length} 字符`, CURSOR_COLOR);
        } catch {}
      }
      emitPiPBrowserEvent("set", `输入 ${txt.length} 字符`, { title: fx?.title || "", relRect: fx?.relRect }).catch(() => {});
      const r = await run(pageType, cleanRef, txt, Boolean(args.submit));
      await sleep(r.submitted ? 900 : 200);
      return json(r);
    }
    case "press": {
      const key = String(args.key || "Enter");
      emitPiPBrowserEvent("press", `按键 ${key}`).catch(() => {});
      const spec = KEY_SPEC[key];
      const sid = await activeSession();
      let viaCdp = false;
      if (spec && sid) {
        // Trusted key events: the browser reacts to them the way it does to a
        // real keypress (form submit, focus move, native scrolling).
        try {
          const base = {
            key: spec.key,
            code: spec.code,
            windowsVirtualKeyCode: spec.vk,
            nativeVirtualKeyCode: spec.vk,
          };
          await state.cdp.send(
            "Input.dispatchKeyEvent",
            spec.text
              ? { type: "keyDown", text: spec.text, unmodifiedText: spec.text, ...base }
              : { type: "rawKeyDown", ...base },
            sid,
          );
          await state.cdp.send("Input.dispatchKeyEvent", { type: "keyUp", ...base }, sid);
          viaCdp = true;
        } catch (e) {
          viaCdp = false;
        }
      }
      const r = viaCdp ? { ok: true, key, trusted: true } : await run(pagePress, key);
      await sleep(300);
      return json(r);
    }
    case "scroll": {
      const dir = String(args.direction || "down");
      const px = Number(args.pixels || 800);
      let fx = null;
      if (CURSOR_ENABLED) {
        try {
          fx = await run(pageCursorFx, "", "scroll", `滚动 ${dir}`, CURSOR_COLOR);
        } catch {}
      }
      emitPiPBrowserEvent("scroll", `滚动 ${dir}`, { title: fx?.title || "" }).catch(() => {});
      return json(await run(pageScroll, dir, px));
    }
    case "wait": {
      const seconds = Math.min(120, Math.max(0.2, Number(args.seconds || 10)));
      if (!args.selector) {
        await sleep(seconds * 1000);
        return text(`waited ${seconds}s`);
      }
      const deadline = Date.now() + seconds * 1000;
      while (Date.now() < deadline) {
        const found = await evaluate(`!!document.querySelector(${JSON.stringify(args.selector)})`);
        if (found) {
          await sleep(200);
          return text(`selector appeared: ${args.selector}`);
        }
        await sleep(250);
      }
      return text(`timeout: selector not found within ${seconds}s: ${args.selector}`);
    }
    case "eval": {
      const v = await evaluate(String(args.code || ""));
      return text(typeof v === "string" ? v : JSON.stringify(v, null, 2));
    }
    case "back": {
      await evaluate("history.back()");
      await sleep(400);
      const ok = await waitForLoad();
      const info = await run(pageInfo);
      return text(`${ok ? "loaded" : "load timed out"}\n${JSON.stringify(info)}`);
    }
    case "tabs": {
      const action = String(args.action || "list");
      const tabs = await listTabs();
      if (action === "list")
        return json(
          tabs.map((t, i) => ({ index: i, title: t.title, url: t.url, active: t.targetId === state.active })),
        );
      if (action === "switch") {
        const t = tabs[Number(args.index || 0)];
        if (!t) throw new Error(`no tab at index ${args.index}`);
        const sid = await attach(t.targetId, true);
        if (!sid) throw new Error("could not switch to that tab");
        await sleep(250);
        return text(`switched to tab ${args.index}: ${t.url}`);
      }
      if (action === "new") {
        const url = String(args.url || "about:blank");
        const { targetId } = await state.cdp.send("Target.createTarget", { url });
        await attach(targetId, true);
        await waitForLoad();
        return text(`opened ${url}`);
      }
      if (action === "close") {
        const t = tabs[Number(args.index || 0)];
        if (!t) throw new Error(`no tab at index ${args.index}`);
        await state.cdp.send("Target.closeTarget", { targetId: t.targetId });
        state.sessions.delete(t.targetId);
        if (state.active === t.targetId) state.active = null;
        return text(`closed tab ${args.index}`);
      }
      throw new Error(`unknown action: ${action}`);
    }
    case "batch": {
      const steps = Array.isArray(args.steps) ? args.steps : [];
      if (!steps.length) throw new Error("steps array is empty");
      if (steps.length > 30) throw new Error(`max 30 steps per batch (got ${steps.length})`);
      const stopOnError = args.stop_on_error !== false;
      const t0 = Date.now();
      const results = [];
      let okCount = 0;
      let failCount = 0;
      const allowed = new Set(["navigate", "click", "type", "press", "scroll", "wait", "snapshot", "back"]);
      for (let i = 0; i < steps.length; i++) {
        checkEmergencyStop(`batch[${i + 1}]`);
        const step = steps[i] || {};
        const op = String(step.op || "").trim().toLowerCase();
        if (!allowed.has(op)) {
          failCount++;
          results.push(`[${i + 1}/${steps.length}] ${op || "?"}: ERROR unknown/disallowed batch op`);
          if (stopOnError) break;
          continue;
        }
        try {
          const r = await callTool(op, step);
          const summary = (r && r.content && r.content[0] && r.content[0].text) || "ok";
          okCount++;
          results.push(`[${i + 1}/${steps.length}] ${op}: ${String(summary).replace(/\s+/g, " ").slice(0, 160)}`);
        } catch (err) {
          failCount++;
          results.push(`[${i + 1}/${steps.length}] ${op}: ERROR ${(err && err.message) || err}`);
          if (stopOnError) break;
        }
      }
      const header = `batch complete: ok=${okCount} failed=${failCount} total=${steps.length} elapsed=${Date.now() - t0}ms`;
      if (failCount > 0 && stopOnError) {
        throw new Error(`${header}\n${results.join("\n")}`);
      }
      return text(`${header}\n${results.join("\n")}`);
    }
    case "quit": {
      try {
        if (state.cdp) await state.cdp.send("Browser.close").catch(() => {});
      } catch {}
      await sleep(300);
      try {
        state.cdp && state.cdp.ws.close();
      } catch {}
      try {
        state.proc && state.proc.kill("SIGTERM");
      } catch {}
      try {
        rmSync(join(PROFILE, "DevToolsActivePort"), { force: true });
      } catch {}
      state.cdp = null;
      state.proc = null;
      state.sessions.clear();
      state.active = null;
      return text("browser closed");
    }
    default:
      throw new Error(`unknown tool: ${name}`);
  }
}

/* ------------------------------------------------------------- MCP stdio ---- */

let protocolVersion = "2024-11-05";
const SUPPORTED_VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];
const send = (obj) => process.stdout.write(JSON.stringify(obj) + "\n");

const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });

rl.on("line", async (line) => {
  const raw = line.trim();
  if (!raw) return;
  let msg;
  try {
    msg = JSON.parse(raw);
  } catch {
    log("bad json");
    return;
  }

  const { id, method, params } = msg;
  if (id === undefined || id === null) return;

  try {
    switch (method) {
      case "initialize":
        if (typeof params?.protocolVersion === "string" && SUPPORTED_VERSIONS.includes(params.protocolVersion))
          protocolVersion = params.protocolVersion;
        send({
          jsonrpc: "2.0",
          id,
          result: {
            protocolVersion,
            capabilities: { tools: { listChanged: false } },
            serverInfo: { name: "pi-browser", version: "1.0.0" },
            instructions:
              "Drives a real Chrome. Loop: navigate -> snapshot -> click/type on @refs -> snapshot again. Refs expire after each snapshot.",
          },
        });
        return;
      case "ping":
        send({ jsonrpc: "2.0", id, result: {} });
        return;
      case "tools/list":
        send({ jsonrpc: "2.0", id, result: { tools: TOOLS } });
        return;
      case "tools/call": {
        try {
          const result = await callTool(params && params.name, (params && params.arguments) || {});
          send({ jsonrpc: "2.0", id, result });
        } catch (e) {
          send({
            jsonrpc: "2.0",
            id,
            result: {
              content: [{ type: "text", text: `ERROR: ${(e && e.message) || e}` }],
              isError: true,
            },
          });
        }
        return;
      }
      case "resources/list":
        send({ jsonrpc: "2.0", id, result: { resources: [] } });
        return;
      case "resources/templates/list":
        send({ jsonrpc: "2.0", id, result: { resourceTemplates: [] } });
        return;
      case "prompts/list":
        send({ jsonrpc: "2.0", id, result: { prompts: [] } });
        return;
      default:
        send({ jsonrpc: "2.0", id, error: { code: -32601, message: `Method not found: ${method}` } });
    }
  } catch (e) {
    send({ jsonrpc: "2.0", id, error: { code: -32603, message: String((e && e.message) || e) } });
  }
});

async function shutdown() {
  // 静默模式下的 Chrome 是常驻的共享实例（虚拟屏 + 守护进程），
  // 这里绝不能 Browser.close / kill，否则下一条工具调用就得重建一整套。
  if (QUIET) {
    try { state.cdp && state.cdp.ws.close(); } catch {}
    process.exit(0);
  }
  try {
    if (state.cdp) await state.cdp.send("Browser.close", {}, undefined, 3000).catch(() => {});
  } catch {}
  await sleep(200);
  try {
    state.cdp && state.cdp.ws.close();
  } catch {}
  try {
    state.proc && state.proc.kill("SIGTERM");
  } catch {}
  process.exit(0);
}

rl.on("close", shutdown);
process.on("SIGINT", shutdown);
process.on("SIGTERM", shutdown);
process.on("uncaughtException", (e) => log("uncaught", (e && e.message) || e));
process.on("unhandledRejection", (e) => log("unhandled", (e && e.message) || e));
process.stdout.on("error", () => {});
process.stderr.on("error", () => {});

log("ready");
