#!/usr/bin/env node
/**
 * gemini-web-mcp — Zero-dependency MCP server for controlling Google Gemini Web
 * (https://gemini.google.com/app) silently via Chrome DevTools Protocol (CDP),
 * with automatic fallback to native macOS `gemini-desktop` MCP when web is unavailable.
 *
 * Design goals:
 * - Web-first (cross-platform macOS & Windows): reuses `quiet-display` isolated Chrome/Edge
 *   so Gemini runs inside Chrome's managed memory/GC without native macOS app lag or click blocking.
 * - Zero external dependencies: uses Node >= 18 built-ins + `./platform.mjs` RFC 6455 WS client.
 * - Automatic Desktop Fallback (macOS): when `backend: "auto"` (default) and web is unavailable
 *   (not logged in, browser unreachable, or selector timeout), transparently falls back to
 *   `bin/gemini-desktop-mcp` over stdio JSON-RPC if installed.
 */

import { createInterface } from "node:readline";
import { spawn } from "node:child_process";
import { request as httpRequest } from "node:http";
import net from "node:net";
import { existsSync, readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  IS_WIN,
  PLUGIN_ROOT,
  BIN_DIR,
  resolveBrowserInfo,
  terminateProcess,
  connectWs,
  readAbortSentinel,
  isInternalModalDialogUrl,
  dismissBuiltinBrowserDialogs as dismissPortDialogs,
  writeActionShieldLease,
} from "./platform.mjs";

const __dirname = dirname(fileURLToPath(import.meta.url));
const GEMINI_URL = process.env.GEMINI_WEB_URL || "https://gemini.google.com/app";
const QUIET = process.env.GEMINI_WEB_QUIET !== "0" && process.env.PI_BROWSER_QUIET !== "0";
// host-first (default): attach to the user's everyday visible Chrome/Edge/Brave first
// to reuse their existing Google login session and let them watch progress live;
// fall back to quiet-display Chrome if host remote debugging is not enabled.
const DEFAULT_BROWSER_MODE = String(process.env.GEMINI_WEB_BROWSER_MODE || "host-first")
  .trim()
  .toLowerCase();
const EXPLICIT_CDP_URL = String(process.env.GEMINI_WEB_CDP_URL || "").trim();
const EXPLICIT_CDP_PORT = Number(process.env.GEMINI_WEB_CDP_PORT || 0) || null;
const DESKTOP_FALLBACK_ENABLED = !["0", "false", "off", "no"].includes(
  String(process.env.GEMINI_WEB_DESKTOP_FALLBACK || "1").trim().toLowerCase()
);
const PROFILE =
  process.env.PI_BROWSER_PROFILE_DIR || join(homedir(), ".pi", "agent", "chrome-profile");
const QUIET_STATE = join(homedir(), ".pi", "agent", "quietchrome", "state.json");
const QUIET_DISPLAY_STATE = join(homedir(), ".pi", "agent", "quiet-display.json");
const DESKTOP_MCP_BIN = join(BIN_DIR, "gemini-desktop-mcp");
const TOOL_TIMEOUT_MS = Number(process.env.GEMINI_WEB_TIMEOUT_MS || 60000);
const HOST_DEBUG_HINT =
  "首次使用请先在你日常使用的 Chrome 地址栏打开 chrome://inspect/#remote-debugging，勾选开启「本地远程调试 (Allow remote debugging for this browser instance)」（无需重启 Chrome，立即生效）；首次连接时在 Chrome 弹出框中点击「允许」即可直接复用你的登录态并实时查看进度。（若你明确希望使用后台隔离浏览器，可显式传 browser_mode='quiet'。）";

const log = (...a) => console.error("[gemini-web]", ...a);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function isDesktopFallbackAvailable() {
  return !IS_WIN && DESKTOP_FALLBACK_ENABLED && existsSync(DESKTOP_MCP_BIN);
}

function checkEmergencyStop(toolName) {
  const status = readAbortSentinel();
  if (!status.active) return;
  throw new Error(
    `EMERGENCY_STOP active (${status.reason || "emergency stop sentinel active"}) while running '${toolName}'. Clear via control(action:'resume') or status capsule.`
  );
}

/* ----------------------------------------------------------- HTTP & CDP ---- */

function httpJson(url, timeoutMs = 2500) {
  return new Promise((resolvePromise, reject) => {
    const req = httpRequest(url, { method: "GET", timeout: timeoutMs }, (res) => {
      const chunks = [];
      res.on("data", (c) => chunks.push(c));
      res.on("end", () => {
        try {
          resolvePromise(JSON.parse(Buffer.concat(chunks).toString("utf8")));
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
    return new Promise((resolvePromise, reject) => {
      const timer = setTimeout(() => {
        if (this.pending.delete(id)) reject(new Error(`CDP timeout: ${method}`));
      }, timeoutMs);
      this.pending.set(id, { resolve: resolvePromise, reject, timer });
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

const browserState = {
  cdp: null,
  port: null,
  wsUrl: null,
  source: null, // "host" | "quiet" | "profile"
  browserLabel: null,
  starting: null,
  targetId: null,
  sessionId: null,
};

function getHostBrowserSpecs() {
  if (IS_WIN) {
    const localAppData = process.env.LOCALAPPDATA || join(homedir(), "AppData", "Local");
    return [
      { id: "chrome", name: "Google Chrome", dir: join(localAppData, "Google", "Chrome", "User Data") },
      { id: "edge", name: "Microsoft Edge", dir: join(localAppData, "Microsoft", "Edge", "User Data") },
      { id: "brave", name: "Brave Browser", dir: join(localAppData, "BraveSoftware", "Brave-Browser", "User Data") },
    ];
  }
  return [
    { id: "chrome", name: "Google Chrome", dir: join(homedir(), "Library", "Application Support", "Google", "Chrome") },
    { id: "edge", name: "Microsoft Edge", dir: join(homedir(), "Library", "Application Support", "Microsoft Edge") },
    { id: "brave", name: "Brave Browser", dir: join(homedir(), "Library", "Application Support", "BraveSoftware", "Brave-Browser") },
  ];
}

function readDevToolsActivePort(dir) {
  const portFile = join(dir, "DevToolsActivePort");
  if (!existsSync(portFile)) return null;
  try {
    const lines = readFileSync(portFile, "utf8")
      .split(/\r?\n/)
      .map((s) => s.trim())
      .filter(Boolean);
    const port = Number(lines[0]);
    if (!Number.isInteger(port) || port <= 0) return null;
    const wsPath = lines[1] && lines[1].startsWith("/") ? lines[1] : null;
    return { port, wsPath };
  } catch {
    return null;
  }
}

async function tcpPortListening(port, timeoutMs = 800) {
  return new Promise((resolvePromise) => {
    let settled = false;
    const done = (ok) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try {
        sock.destroy();
      } catch {}
      resolvePromise(ok);
    };
    const sock = net.createConnection({ host: "127.0.0.1", port });
    const timer = setTimeout(() => done(false), timeoutMs);
    sock.once("connect", () => done(true));
    sock.once("error", () => done(false));
  });
}

/**
 * Probe the user's everyday visible browser (Chrome / Edge / Brave) for a live CDP endpoint.
 * IMPORTANT: For Chrome 136+ `chrome://inspect/#remote-debugging` (DevToolsActivePort WS path),
 * we ONLY do a passive TCP listening check here — NEVER a WebSocket handshake during probing —
 * so Chrome will only show the "Allow remote debugging?" prompt ONCE when we actually attach.
 */
async function probeHostBrowserEndpoint() {
  if (EXPLICIT_CDP_URL) {
    return {
      source: "host",
      browserLabel: "Host Browser (GEMINI_WEB_CDP_URL)",
      port: null,
      wsUrl: EXPLICIT_CDP_URL,
      via: "env_url",
    };
  }

  const candidates = [];
  if (EXPLICIT_CDP_PORT) {
    candidates.push({ name: "Host Browser (env port)", port: EXPLICIT_CDP_PORT, wsPath: null, via: "env_port" });
  }
  for (const spec of getHostBrowserSpecs()) {
    const info = readDevToolsActivePort(spec.dir);
    if (info) {
      candidates.push({ name: spec.name, port: info.port, wsPath: info.wsPath, via: "DevToolsActivePort" });
    }
  }
  if (!candidates.some((c) => c.port === 9222)) {
    candidates.push({ name: "Host Browser (port 9222)", port: 9222, wsPath: null, via: "port_9222" });
  }

  for (const c of candidates) {
    try {
      const ver = await httpJson(`http://127.0.0.1:${c.port}/json/version`, 800);
      if (ver && ver.webSocketDebuggerUrl) {
        return {
          source: "host",
          browserLabel: ver.Browser || c.name,
          port: c.port,
          wsUrl: ver.webSocketDebuggerUrl,
          via: c.via,
        };
      }
    } catch {}

    // Chrome 136+ chrome://inspect/#remote-debugging disables /json/version HTTP
    // and expects direct WebSocket connection to `ws://127.0.0.1:<port><wsPath>`.
    if (c.wsPath && (await tcpPortListening(c.port, 800))) {
      return {
        source: "host",
        browserLabel: c.name,
        port: c.port,
        wsUrl: `ws://127.0.0.1:${c.port}${c.wsPath}`,
        via: "DevToolsActivePort_ws",
      };
    }
  }
  return null;
}

function resetBrowserConnection() {
  try {
    if (browserState.cdp && browserState.cdp.ws && browserState.cdp.ws.close) {
      browserState.cdp.ws.close();
    }
  } catch {}
  browserState.cdp = null;
  browserState.port = null;
  browserState.wsUrl = null;
  browserState.source = null;
  browserState.browserLabel = null;
  browserState.targetId = null;
  browserState.sessionId = null;
}

function readQuietState() {
  for (const statePath of [QUIET_STATE, QUIET_DISPLAY_STATE]) {
    try {
      if (existsSync(statePath)) {
        return JSON.parse(readFileSync(statePath, "utf8"));
      }
    } catch {}
  }
  return null;
}

function quietChromePort() {
  const st = readQuietState();
  if (!st) return null;
  if (st.port && Number(st.port) > 0) return Number(st.port);
  if (st.profile) {
    try {
      const portFile = join(String(st.profile), "DevToolsActivePort");
      if (existsSync(portFile)) {
        const first = (readFileSync(portFile, "utf8").split("\n")[0] || "").trim();
        const parsed = Number(first);
        if (Number.isInteger(parsed) && parsed > 0) return parsed;
      }
    } catch {}
  }
  return null;
}

async function readPortFile(portFile) {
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

function isGeminiUrl(url) {
  return /^https?:\/\/gemini\.google\.com\b/i.test(String(url || ""));
}

function isLoginUrl(url) {
  return /^https?:\/\/(accounts\.google\.com|myaccount\.google\.com)\b/i.test(String(url || ""));
}

async function ensureCdp(browserModePref = null) {
  const mode = String(browserModePref || DEFAULT_BROWSER_MODE || "host-first").trim().toLowerCase();
  const wantHostOnly = mode === "host";
  const wantQuietOnly = mode === "quiet";
  const preferHost = wantHostOnly || mode === "host-first" || mode === "auto";

  if (browserState.cdp) {
    if ((wantHostOnly && browserState.source !== "host") || (wantQuietOnly && browserState.source !== "quiet")) {
      resetBrowserConnection();
    } else {
      return browserState.cdp;
    }
  }
  if (browserState.starting) return browserState.starting;

  browserState.starting = (async () => {
    let endpoint = null;

    // 1. Prefer user's everyday visible host browser (reuses Google login & lets user watch live)
    if (preferHost) {
      endpoint = await probeHostBrowserEndpoint();
      if (endpoint) {
        log(`attaching to host browser: ${endpoint.browserLabel} (${endpoint.via})`);
      } else if (wantHostOnly) {
        throw new Error(`HOST_DEBUG_SETUP_REQUIRED: 未检测到已开启本地远程调试的日常浏览器。${HOST_DEBUG_HINT}`);
      } else {
        // In host-first mode, if host browser debugging is not enabled yet and no quiet browser is already running,
        // prompt the user to enable chrome://inspect/#remote-debugging instead of silently spawning an unlogged headless/hidden browser.
        const existingQuietPort = QUIET ? quietChromePort() : null;
        const existingQuietAlive = existingQuietPort ? await portAlive(existingQuietPort) : false;
        if (!existingQuietAlive) {
          throw new Error(`HOST_DEBUG_SETUP_REQUIRED: 未检测到已开启本地远程调试的日常 Chrome/Edge。${HOST_DEBUG_HINT}`);
        }
      }
    }

    // 2. Fallback to quiet-display isolated Chrome/Edge
    if (!endpoint && QUIET) {
      let port = quietChromePort();
      if (port && !(await portAlive(port))) port = null;
      if (!port) {
        log("no live host CDP; launching quiet browser via quiet-display-mcp...");
        await new Promise((resolveLaunch) => {
          const ch = spawn(process.execPath, [join(__dirname, "quiet-display-mcp.mjs"), "start"], {
            stdio: "ignore",
            windowsHide: true,
          });
          let settled = false;
          let timer = null;
          const finish = () => {
            if (settled) return;
            settled = true;
            if (timer) clearTimeout(timer);
            resolveLaunch();
          };
          timer = setTimeout(() => {
            terminateProcess(ch.pid, 0).finally(finish);
          }, 25000);
          ch.on("exit", finish);
          ch.on("error", finish);
        });
        port = quietChromePort();
        if (port && !(await portAlive(port))) port = null;
      }
      if (port) {
        const ver = await httpJson(`http://127.0.0.1:${port}/json/version`, 4000);
        if (ver && ver.webSocketDebuggerUrl) {
          endpoint = {
            source: "quiet",
            browserLabel: ver.Browser || "Quiet Chrome",
            port,
            wsUrl: ver.webSocketDebuggerUrl,
            via: "quiet-display",
          };
        }
      }
    }

    // 3. Fallback to standalone profile DevToolsActivePort
    if (!endpoint) {
      const info = readDevToolsActivePort(PROFILE);
      if (info && (await portAlive(info.port))) {
        const ver = await httpJson(`http://127.0.0.1:${info.port}/json/version`, 4000);
        if (ver && ver.webSocketDebuggerUrl) {
          endpoint = {
            source: "profile",
            browserLabel: ver.Browser || "Chrome Profile",
            port: info.port,
            wsUrl: ver.webSocketDebuggerUrl,
            via: "profile",
          };
        }
      }
    }

    if (!endpoint) {
      const info = resolveBrowserInfo("auto");
      throw new Error(
        `BROWSER_UNAVAILABLE: No host or quiet Chrome/Edge CDP endpoint found (resolved binary: ${info.bin || "none"}). ${HOST_DEBUG_HINT}`
      );
    }

    const wsTimeoutMs = endpoint.source === "host" ? 30000 : 10000;
    const ws = connectWs(endpoint.wsUrl, wsTimeoutMs);
    try {
      await ws.ready;
    } catch (e) {
      const msg = String((e && e.message) || e);
      if (endpoint.source === "host" && /403|forbidden/i.test(msg)) {
        throw new Error(
          `HOST_DEBUG_DENIED: Chrome 拒绝了本地远程调试连接（HTTP 403）。请在日常 Chrome 弹出的「允许远程调试」提示框中点击「允许」后重试（或确认 chrome://inspect/#remote-debugging 已勾选开启）。`
        );
      }
      throw e;
    }
    const cdp = new CDP(ws);
    cdp.on((msg) => {
      if (msg.method === "__closed") {
        browserState.cdp = null;
        browserState.port = null;
        browserState.wsUrl = null;
        browserState.source = null;
        browserState.browserLabel = null;
        browserState.targetId = null;
        browserState.sessionId = null;
      } else if (msg.method === "Target.targetDestroyed") {
        if (msg.params && msg.params.targetId === browserState.targetId) {
          browserState.targetId = null;
          browserState.sessionId = null;
        }
      } else if (msg.method === "Page.javascriptDialogOpening" && msg.sessionId) {
        cdp.send("Page.handleJavaScriptDialog", { accept: true }, msg.sessionId).catch(() => {});
      } else if (msg.method === "Page.frameNavigated" && msg.sessionId && !msg.params?.frame?.parentId) {
        // Re-assert background tab focus/lifecycle after main-frame navigation or SSO redirects
        keepBackgroundTabAwake(cdp, msg.sessionId).catch(() => {});
      }
    });

    await cdp.send("Target.setDiscoverTargets", { discover: true });
    if (endpoint.source !== "host" && endpoint.port) {
      dismissPortDialogs(endpoint.port).catch(() => {});
    }

    browserState.cdp = cdp;
    browserState.port = endpoint.port;
    browserState.wsUrl = endpoint.wsUrl;
    browserState.source = endpoint.source;
    browserState.browserLabel = endpoint.browserLabel;
    return cdp;
  })().finally(() => {
    browserState.starting = null;
  });

  return browserState.starting;
}

function armGeminiActionShield(reason = "gemini_web_action", durationMs = 2000) {
  if (browserState.source === "host") return;
  let pid = 0;
  let bundleId = "com.google.Chrome";
  for (const statePath of [QUIET_STATE, QUIET_DISPLAY_STATE]) {
    try {
      if (existsSync(statePath)) {
        const st = JSON.parse(readFileSync(statePath, "utf8"));
        if (st && Number(st.chromePid) > 0) pid = Number(st.chromePid);
        if (st && (st.browserKind === "edge" || /edge-profile/i.test(String(st.profile || "")))) {
          bundleId = "com.microsoft.edgemac";
        }
        break;
      }
    } catch {}
  }
  writeActionShieldLease({ durationMs, pid, bundleId, reason });
}

async function keepBackgroundTabAwake(cdp, sessionId) {
  if (!cdp || !sessionId) return;
  await Promise.allSettled([
    cdp.send("Emulation.setFocusEmulationEnabled", { enabled: true }, sessionId),
    cdp.send("Page.setWebLifecycleState", { state: "active" }, sessionId),
    // Prevent OS native file chooser dialogs from ever popping the browser window to front on upload
    cdp.send("Page.setInterceptFileChooserDialog", { enabled: true }, sessionId),
  ]);
}

async function attachTarget(cdp, targetId) {
  const { sessionId } = await cdp.send("Target.attachToTarget", { targetId, flatten: true });
  await Promise.allSettled([
    cdp.send("Page.enable", {}, sessionId),
    cdp.send("Runtime.enable", {}, sessionId),
    cdp.send("DOM.enable", {}, sessionId),
  ]);
  await keepBackgroundTabAwake(cdp, sessionId);
  browserState.targetId = targetId;
  browserState.sessionId = sessionId;
  return sessionId;
}

async function ensureGeminiTab(opts = {}) {
  const {
    createIfMissing = true,
    forceNewTab = false,
    targetUrl = GEMINI_URL,
    reload = false,
    browserMode = null,
    focusTab = false,
  } = opts;
  const cdp = await ensureCdp(browserMode);
  const { targetInfos } = await cdp.send("Target.getTargets");
  const pages = (targetInfos || []).filter(
    (t) =>
      t &&
      t.type === "page" &&
      !String(t.url).startsWith("devtools://") &&
      !isInternalModalDialogUrl(t.url)
  );

  let chosen = null;
  if (!forceNewTab) {
    if (browserState.targetId) {
      chosen = pages.find((p) => p.targetId === browserState.targetId && isGeminiUrl(p.url)) || null;
    }
    if (!chosen) {
      chosen = pages.find((p) => isGeminiUrl(p.url)) || null;
    }
  }

  if (!chosen) {
    if (!createIfMissing) return null;
    armGeminiActionShield("gemini_web_create_tab", 2200);
    // Always open as NEW_BACKGROUND_TAB so Chromium never calls BrowserWindow::Show()
    const { targetId } = await cdp.send("Target.createTarget", { url: targetUrl, background: true });
    const sessionId = await attachTarget(cdp, targetId);
    await waitPageReady(cdp, sessionId, 20000);
    return { cdp, targetId, sessionId, created: true };
  }

  let sessionId = browserState.sessionId;
  if (browserState.targetId !== chosen.targetId || !sessionId) {
    sessionId = await attachTarget(cdp, chosen.targetId);
  } else {
    await keepBackgroundTabAwake(cdp, sessionId);
  }
  // Never call Target.activateTarget by default (it invokes BrowserWindow::Show() and steals focus);
  // only activate the UI tab when the caller explicitly passes focusTab=true.
  if (focusTab === true) {
    armGeminiActionShield("gemini_web_focus_tab", 1800);
    await cdp.send("Target.activateTarget", { targetId: chosen.targetId }).catch(() => {});
  }

  if (reload) {
    await cdp.send("Page.reload", { ignoreCache: false }, sessionId);
    await waitPageReady(cdp, sessionId, 15000);
  } else if (targetUrl && targetUrl !== GEMINI_URL && chosen.url !== targetUrl) {
    await cdp.send("Page.navigate", { url: targetUrl }, sessionId);
    await waitPageReady(cdp, sessionId, 15000);
  }

  return { cdp, targetId: chosen.targetId, sessionId, created: false };
}

async function evalInPage(cdp, sessionId, expression, awaitPromise = true) {
  const res = await cdp.send(
    "Runtime.evaluate",
    {
      expression,
      returnByValue: true,
      awaitPromise,
      userGesture: true,
    },
    sessionId
  );
  if (res && res.exceptionDetails) {
    const desc =
      (res.exceptionDetails.exception && res.exceptionDetails.exception.description) ||
      res.exceptionDetails.text ||
      "page evaluation error";
    throw new Error(desc);
  }
  return res && res.result ? res.result.value : undefined;
}

async function waitPageReady(cdp, sessionId, timeoutMs = 15000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const state = await evalInPage(
        cdp,
        sessionId,
        `(() => ({
          ready: document.readyState,
          url: location.href,
          hasInput: Boolean(document.querySelector('rich-textarea [contenteditable="true"], .ql-editor[contenteditable="true"], div[contenteditable="true"][role="textbox"], textarea')),
          hasSignIn: Boolean(Array.from(document.querySelectorAll('a, button')).find(el => /^(sign in|登录|log in)$/i.test((el.innerText || el.textContent || '').trim())))
        }))()`,
        false
      );
      if (state && (state.hasInput || state.hasSignIn || isLoginUrl(state.url))) {
        return state;
      }
    } catch {}
    await sleep(400);
  }
  return null;
}

/* ----------------------------------------------------- Desktop Fallback ---- */

class DesktopFallbackClient {
  constructor() {
    this.proc = null;
    this.rl = null;
    this.nextId = 0;
    this.pending = new Map();
    this.initialized = false;
  }

  async ensureStarted() {
    if (this.proc && this.initialized) return;
    if (!isDesktopFallbackAvailable()) {
      throw new Error(
        `DESKTOP_FALLBACK_UNAVAILABLE: ${IS_WIN ? "macOS only" : `missing ${DESKTOP_MCP_BIN}`}`
      );
    }

    this.proc = spawn(DESKTOP_MCP_BIN, [], {
      stdio: ["pipe", "pipe", "pipe"],
    });

    this.proc.on("exit", () => {
      for (const [, p] of this.pending) {
        clearTimeout(p.timer);
        p.reject(new Error("gemini-desktop-mcp exited unexpectedly"));
      }
      this.pending.clear();
      this.proc = null;
      this.initialized = false;
    });

    this.rl = createInterface({ input: this.proc.stdout, crlfDelay: Infinity });
    this.rl.on("line", (line) => {
      const trimmed = line.trim();
      if (!trimmed) return;
      let msg;
      try {
        msg = JSON.parse(trimmed);
      } catch {
        return;
      }
      if (msg.id !== undefined && this.pending.has(msg.id)) {
        const p = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        clearTimeout(p.timer);
        if (msg.error) p.reject(new Error(msg.error.message || JSON.stringify(msg.error)));
        else p.resolve(msg.result);
      }
    });

    await this.request(
      "initialize",
      {
        protocolVersion: "2024-11-05",
        capabilities: {},
        clientInfo: { name: "gemini-web-fallback-bridge", version: "1.0.0" },
      },
      15000
    );
    this.notify("notifications/initialized", {});
    this.initialized = true;
  }

  notify(method, params) {
    if (!this.proc || !this.proc.stdin.writable) return;
    this.proc.stdin.write(JSON.stringify({ jsonrpc: "2.0", method, params }) + "\n");
  }

  request(method, params, timeoutMs = 120000) {
    const id = ++this.nextId;
    return new Promise((resolvePromise, reject) => {
      if (!this.proc || !this.proc.stdin.writable) {
        reject(new Error("gemini-desktop-mcp stdin not writable"));
        return;
      }
      const timer = setTimeout(() => {
        if (this.pending.delete(id)) {
          reject(new Error(`gemini-desktop-mcp timeout: ${method}`));
        }
      }, timeoutMs);
      this.pending.set(id, { resolve: resolvePromise, reject, timer });
      this.proc.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
    });
  }

  async callTool(name, args = {}, timeoutMs = 180000) {
    await this.ensureStarted();
    const res = await this.request("tools/call", { name, arguments: args }, timeoutMs);
    if (res && res.isError) {
      const text = (res.content || []).map((c) => c.text || "").join("\n");
      throw new Error(`desktop_fallback(${name}) failed: ${text}`);
    }
    const text = (res && res.content ? res.content : [])
      .filter((c) => c.type === "text")
      .map((c) => c.text)
      .join("\n");
    try {
      return JSON.parse(text);
    } catch {
      return { raw: text };
    }
  }

  close() {
    if (this.proc && this.proc.pid) {
      terminateProcess(this.proc.pid, 0).catch(() => {});
    }
    this.proc = null;
    this.initialized = false;
  }
}

const desktopFallback = new DesktopFallbackClient();

function isFallbackableError(err) {
  const msg = String((err && err.message) || err || "");
  return (
    /BROWSER_UNAVAILABLE|LOGIN_REQUIRED|INPUT_NOT_FOUND|CDP timeout|ECONNREFUSED|browser connection closed/i.test(
      msg
    )
  );
}

async function runWithFallback(backendPref, webFn, desktopFn) {
  const pref = String(backendPref || "auto").toLowerCase();
  if (pref === "desktop") {
    const data = await desktopFn();
    return { backend: "desktop", ...data };
  }
  try {
    const data = await webFn();
    return { backend: "web", ...data };
  } catch (err) {
    if (pref === "auto" && isDesktopFallbackAvailable() && isFallbackableError(err)) {
      log(`web backend failed (${err.message}); falling back to gemini-desktop MCP`);
      const data = await desktopFn();
      return {
        backend: "desktop_fallback",
        fallbackReason: err.message,
        ...data,
      };
    }
    throw err;
  }
}

/* ----------------------------------------------------- Gemini Web DOM JS --- */

const INSPECT_PAGE_JS = `(() => {
  const url = location.href;
  const title = document.title;
  const inputEl = document.querySelector(
    'rich-textarea [contenteditable="true"], .ql-editor[contenteditable="true"], div[contenteditable="true"][role="textbox"], textarea[aria-label*="Gemini" i]'
  );
  const signInBtn = Array.from(document.querySelectorAll('a, button')).find((el) => {
    const t = (el.innerText || el.textContent || '').trim();
    return /^(sign in|登录|log in)$/i.test(t) && el.offsetParent !== null;
  });
  const stopBtn = Array.from(document.querySelectorAll('button')).find((el) => {
    const aria = (el.getAttribute('aria-label') || '').toLowerCase();
    const txt = (el.innerText || '').trim().toLowerCase();
    const icon = el.querySelector('mat-icon');
    const iconName = icon ? (icon.getAttribute('fonticon') || icon.textContent || '').trim().toLowerCase() : '';
    return (
      el.offsetParent !== null &&
      (aria.includes('stop') || aria.includes('停止') || txt === 'stop' || iconName === 'stop' || iconName === 'stop_circle')
    );
  });
  const modelBtn = document.querySelector(
    '[data-test-id="bard-mode-switcher"] button, bard-mode-switcher button, button[data-test-id*="mode-switcher"], button[aria-label*="model" i], button[aria-label*="模型" i]'
  );
  const activeToolPills = Array.from(
    document.querySelectorAll('toolbox-drawer-item[aria-pressed="true"], button[aria-pressed="true"], .toolbox-chip, [data-test-id*="tool-chip"]')
  )
    .map((el) => (el.innerText || el.getAttribute('aria-label') || '').trim())
    .filter(Boolean)
    .slice(0, 8);
  const responses = document.querySelectorAll('model-response, message-content, .model-response-text');
  const loggedIn = Boolean(inputEl) && !signInBtn && !/^https?:\\/\\/accounts\\.google\\.com/i.test(url);
  return {
    url,
    title,
    loggedIn,
    loginRequired: !loggedIn,
    hasInput: Boolean(inputEl),
    generating: Boolean(stopBtn),
    model: modelBtn ? (modelBtn.innerText || modelBtn.getAttribute('aria-label') || '').replace(/\\s+/g, ' ').trim() : '',
    activeTools: activeToolPills,
    responseCount: responses.length,
  };
})()`;

const EXTRACT_LATEST_MARKDOWN_JS = `(() => {
  function nodeToMd(node) {
    if (!node) return '';
    if (node.nodeType === 3) {
      return node.nodeValue || '';
    }
    if (node.nodeType !== 1) return '';
    const tag = node.tagName.toLowerCase();
    if (tag === 'script' || tag === 'style' || tag === 'noscript' || tag === 'svg') return '';
    if (node.getAttribute && node.getAttribute('aria-hidden') === 'true' && tag !== 'code' && tag !== 'pre') return '';

    const childrenMd = () => Array.from(node.childNodes).map(nodeToMd).join('');

    if (tag === 'br') return '\\n';
    if (tag === 'hr') return '\\n---\\n';
    if (/^h[1-6]$/.test(tag)) {
      const lvl = Number(tag[1]);
      return '\\n' + '#'.repeat(lvl) + ' ' + childrenMd().trim() + '\\n\\n';
    }
    if (tag === 'pre') {
      const codeEl = node.querySelector('code') || node;
      const cls = (codeEl.className || '') + ' ' + (node.className || '');
      const m = cls.match(/language-([a-z0-9_+#-]+)/i);
      const headerLang = node.closest('code-block')?.querySelector('.code-block-decoration span, .header span')?.innerText?.trim() || '';
      const lang = (m && m[1]) || (headerLang && !/copy|复制/i.test(headerLang) ? headerLang.toLowerCase() : '');
      const raw = (codeEl.innerText || codeEl.textContent || '').replace(/\\n$/, '');
      return '\\n\`\`\`' + lang + '\\n' + raw + '\\n\`\`\`\\n\\n';
    }
    if (tag === 'code') {
      if (node.closest('pre')) return node.textContent || '';
      const raw = (node.textContent || '').replace(/\`/g, '\\\\\`');
      return '\`' + raw + '\`';
    }
    if (tag === 'strong' || tag === 'b') {
      const inner = childrenMd().trim();
      return inner ? '**' + inner + '**' : '';
    }
    if (tag === 'em' || tag === 'i') {
      const inner = childrenMd().trim();
      return inner ? '*' + inner + '*' : '';
    }
    if (tag === 'a') {
      const href = node.getAttribute('href') || '';
      const text = childrenMd().trim() || href;
      return href && !href.startsWith('javascript:') ? '[' + text + '](' + href + ')' : text;
    }
    if (tag === 'li') {
      const parentTag = node.parentElement ? node.parentElement.tagName.toLowerCase() : '';
      const idx = parentTag === 'ol' ? (Array.from(node.parentElement.children).indexOf(node) + 1) + '. ' : '- ';
      return idx + childrenMd().trim().replace(/\\n+/g, '\\n  ') + '\\n';
    }
    if (tag === 'ul' || tag === 'ol') {
      return '\\n' + childrenMd() + '\\n';
    }
    if (tag === 'blockquote') {
      return '\\n' + childrenMd().trim().split('\\n').map((l) => '> ' + l).join('\\n') + '\\n\\n';
    }
    if (tag === 'table') {
      const rows = Array.from(node.querySelectorAll('tr')).map((tr) =>
        Array.from(tr.querySelectorAll('th, td')).map((cell) =>
          (cell.innerText || '').replace(/\\s+/g, ' ').replace(/\\|/g, '\\\\|').trim()
        )
      ).filter((r) => r.length > 0);
      if (!rows.length) return '';
      const cols = Math.max(...rows.map((r) => r.length));
      const pad = (r) => r.concat(Array(Math.max(0, cols - r.length)).fill(''));
      const header = '| ' + pad(rows[0]).join(' | ') + ' |';
      const sep = '| ' + Array(cols).fill('---').join(' | ') + ' |';
      const body = rows.slice(1).map((r) => '| ' + pad(r).join(' | ') + ' |').join('\\n');
      return '\\n' + [header, sep, body].filter(Boolean).join('\\n') + '\\n\\n';
    }
    if (tag === 'p') {
      const inner = childrenMd().trim();
      return inner ? inner + '\\n\\n' : '';
    }
    return childrenMd();
  }

  const containers = Array.from(
    document.querySelectorAll('model-response message-content, model-response .model-response-text, message-content .markdown, .response-container .markdown')
  ).filter((el) => (el.innerText || '').trim().length > 0);

  const last = containers[containers.length - 1];
  if (!last) {
    return { found: false, count: 0, markdown: '', text: '' };
  }
  const md = nodeToMd(last).replace(/\\n{3,}/g, '\\n\\n').trim();
  const text = (last.innerText || '').trim();
  return { found: true, count: containers.length, markdown: md || text, text };
})()`;

/* ----------------------------------------------------- Web Tool Actions ---- */

async function webStatus(args = {}) {
  const hostEndpoint = await probeHostBrowserEndpoint();
  const st = readQuietState();
  const quietPort = quietChromePort();
  const quietAlive = quietPort ? await portAlive(quietPort) : false;

  const activeSource =
    browserState.source ||
    (hostEndpoint ? "host" : quietAlive ? "quiet" : null);

  const base = {
    browserConnected: Boolean(browserState.cdp || hostEndpoint || quietAlive),
    browserMode: args.browser_mode || DEFAULT_BROWSER_MODE,
    browserSource: activeSource,
    browserLabel:
      browserState.browserLabel ||
      (hostEndpoint ? hostEndpoint.browserLabel : quietAlive ? "Quiet Chrome" : null),
    port: browserState.port || (hostEndpoint ? hostEndpoint.port : quietAlive ? quietPort : null),
    hostBrowserDetected: Boolean(hostEndpoint),
    hostBrowser: hostEndpoint
      ? { label: hostEndpoint.browserLabel, port: hostEndpoint.port, via: hostEndpoint.via }
      : null,
    hostBrowserHint: hostEndpoint ? undefined : HOST_DEBUG_HINT,
    quietBrowserAlive: quietAlive,
    browserKind: st?.browserKind || resolveBrowserInfo("auto").kind,
    desktopFallbackAvailable: isDesktopFallbackAvailable(),
    tabOpen: false,
  };

  if (!hostEndpoint && !quietAlive && !browserState.cdp) {
    return base;
  }
  const tab = await ensureGeminiTab({
    createIfMissing: false,
    browserMode: args.browser_mode || null,
  });
  if (!tab) {
    return base;
  }
  const page = await evalInPage(tab.cdp, tab.sessionId, INSPECT_PAGE_JS, false);
  return {
    ...base,
    browserSource: browserState.source,
    browserLabel: browserState.browserLabel,
    port: browserState.port,
    tabOpen: true,
    targetId: tab.targetId,
    ...page,
  };
}

async function webOpen(args = {}) {
  const tab = await ensureGeminiTab({
    createIfMissing: true,
    forceNewTab: Boolean(args.new_tab),
    targetUrl: args.url || GEMINI_URL,
    reload: Boolean(args.reload),
    browserMode: args.browser_mode || null,
    focusTab: Boolean(args.focus_tab),
  });
  const page = await evalInPage(tab.cdp, tab.sessionId, INSPECT_PAGE_JS, false);
  return {
    browserSource: browserState.source,
    browserLabel: browserState.browserLabel,
    port: browserState.port,
    targetId: tab.targetId,
    created: tab.created,
    ...page,
    hint: page.loginRequired
      ? browserState.source === "host"
        ? "Sign in to Google in your browser tab once; subsequent calls will reuse your login session."
        : `${HOST_DEBUG_HINT} Or sign in once inside the quiet browser profile.`
      : undefined,
  };
}

async function ensureLoggedInTab(opts = {}) {
  const tab = await ensureGeminiTab({ createIfMissing: true, ...opts });
  const page = await evalInPage(tab.cdp, tab.sessionId, INSPECT_PAGE_JS, false);
  if (!page || page.loginRequired) {
    throw new Error(
      `LOGIN_REQUIRED: Gemini Web at ${page ? page.url : GEMINI_URL} is not signed in.`
    );
  }
  return { ...tab, page };
}

async function webNewChat(args = {}) {
  const { cdp, sessionId } = await ensureLoggedInTab();
  const temporary = Boolean(args.temporary);

  if (temporary) {
    const clicked = await evalInPage(
      cdp,
      sessionId,
      `(() => {
        const btn = Array.from(document.querySelectorAll('button, a')).find((el) => {
          const t = ((el.innerText || '') + ' ' + (el.getAttribute('aria-label') || '')).toLowerCase();
          return el.offsetParent !== null && (t.includes('temporary') || t.includes('临时'));
        });
        if (btn) { btn.click(); return true; }
        return false;
      })()`,
      false
    );
    if (!clicked) {
      await cdp.send("Page.navigate", { url: GEMINI_URL }, sessionId);
      await waitPageReady(cdp, sessionId, 12000);
    } else {
      await sleep(700);
    }
  } else {
    const clicked = await evalInPage(
      cdp,
      sessionId,
      `(() => {
        const btn = Array.from(document.querySelectorAll('button, a')).find((el) => {
          const t = ((el.innerText || '') + ' ' + (el.getAttribute('aria-label') || '')).toLowerCase();
          return el.offsetParent !== null && (t.includes('new chat') || t.includes('新对话') || t.includes('发起新对话'));
        });
        if (btn) { btn.click(); return true; }
        return false;
      })()`,
      false
    );
    if (!clicked) {
      await cdp.send("Page.navigate", { url: GEMINI_URL }, sessionId);
      await waitPageReady(cdp, sessionId, 12000);
    } else {
      await sleep(700);
    }
  }

  let modelResult = null;
  if (args.model) {
    modelResult = await webSetModel({ model: args.model });
  }
  let toolResult = null;
  if (args.tool) {
    toolResult = await webSetTool({ tool: args.tool });
  }
  const page = await evalInPage(cdp, sessionId, INSPECT_PAGE_JS, false);
  return {
    ok: true,
    temporary,
    modelResult,
    toolResult,
    ...page,
  };
}

async function webSetModel(args = {}) {
  const target = String(args.model || "").trim();
  if (!target) throw new Error("model is required");
  const { cdp, sessionId } = await ensureLoggedInTab();

  const opened = await evalInPage(
    cdp,
    sessionId,
    `(() => {
      const btn = document.querySelector(
        '[data-test-id="bard-mode-switcher"] button, bard-mode-switcher button, button[data-test-id*="mode-switcher"], button[aria-label*="model" i], button[aria-label*="模型" i]'
      );
      if (!btn) return { opened: false };
      btn.click();
      return { opened: true, before: (btn.innerText || '').replace(/\\s+/g, ' ').trim() };
    })()`,
    false
  );
  if (!opened || !opened.opened) {
    return { ok: false, reason: "model_switcher_not_found" };
  }
  await sleep(450);

  const picked = await evalInPage(
    cdp,
    sessionId,
    `((query) => {
      const q = query.toLowerCase();
      const aliasMap = {
        carbon: ['pro', 'thinking', 'deep', 'ultra', 'carbon'],
        neon: ['thinking', 'pro', 'flash', 'neon'],
        hydrogen: ['fast', 'flash', 'hydrogen'],
        auto: ['auto', '自动', 'fast', 'flash'],
      };
      const terms = aliasMap[q] || [q];
      const items = Array.from(document.querySelectorAll('[role="menuitem"], [role="option"], .mat-mdc-menu-item, button.bard-mode-list-button'))
        .filter((el) => el.offsetParent !== null);
      const available = items.map((el) => (el.innerText || '').replace(/\\s+/g, ' ').trim()).filter(Boolean);
      let match = null;
      for (const term of terms) {
        match = items.find((el) => (el.innerText || '').toLowerCase().includes(term));
        if (match) break;
      }
      if (match) {
        const label = (match.innerText || '').replace(/\\s+/g, ' ').trim();
        match.click();
        return { ok: true, selected: label, available };
      }
      document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
      return { ok: false, reason: 'model_option_not_found', query, available };
    })(${JSON.stringify(target)})`,
    false
  );
  await sleep(300);
  return picked;
}

async function webSetTool(args = {}) {
  const tool = String(args.tool || "").trim().toLowerCase();
  if (!tool) throw new Error("tool is required");
  const { cdp, sessionId } = await ensureLoggedInTab();

  if (tool === "none" || tool === "clear") {
    const cleared = await evalInPage(
      cdp,
      sessionId,
      `(() => {
        const btns = Array.from(document.querySelectorAll('.toolbox-chip button, [data-test-id*="tool-chip"] button, button[aria-label*="Remove" i], button[aria-label*="取消" i], button[aria-label*="Deselect" i]'))
          .filter((el) => el.offsetParent !== null);
        btns.forEach((b) => b.click());
        return { ok: true, cleared: btns.length };
      })()`,
      false
    );
    return cleared;
  }

  const TOOL_KEYWORDS = {
    deep_research: ["deep research", "深度研究"],
    canvas: ["canvas", "画布"],
    image: ["create image", "imagen", "image", "生成图片", "图片", "图像"],
    video: ["create video", "veo", "video", "视频"],
    music: ["music", "音乐"],
    guided_learning: ["guided learning", "引导式学习", "学习"],
  };
  const keywords = TOOL_KEYWORDS[tool] || [tool];

  await evalInPage(
    cdp,
    sessionId,
    `(() => {
      const btn = Array.from(document.querySelectorAll('button')).find((el) => {
        const t = ((el.innerText || '') + ' ' + (el.getAttribute('aria-label') || '')).toLowerCase();
        return el.offsetParent !== null && (t.includes('tools') || t.includes('工具'));
      });
      if (btn) btn.click();
    })()`,
    false
  );
  await sleep(400);

  const picked = await evalInPage(
    cdp,
    sessionId,
    `((terms) => {
      const items = Array.from(document.querySelectorAll('[role="menuitem"], [role="option"], toolbox-drawer-item, .mat-mdc-menu-item, button'))
        .filter((el) => el.offsetParent !== null);
      for (const term of terms) {
        const match = items.find((el) => ((el.innerText || '') + ' ' + (el.getAttribute('aria-label') || '')).toLowerCase().includes(term));
        if (match) {
          match.click();
          return { ok: true, selected: (match.innerText || match.getAttribute('aria-label') || '').replace(/\\s+/g, ' ').trim() };
        }
      }
      return { ok: false, reason: 'tool_option_not_found', terms };
    })(${JSON.stringify(keywords)})`,
    false
  );
  await sleep(250);
  return picked;
}

async function webReadReply(args = {}) {
  const wait = args.wait !== false;
  const timeoutSec = Math.max(5, Math.min(Number(args.timeout_sec || 180), 900));
  const { cdp, sessionId } = await ensureLoggedInTab();

  const deadline = Date.now() + timeoutSec * 1000;
  let lastText = "";
  let stableSince = 0;

  while (true) {
    checkEmergencyStop("gemini_web_read_reply");
    const status = await evalInPage(cdp, sessionId, INSPECT_PAGE_JS, false);
    const extracted = await evalInPage(cdp, sessionId, EXTRACT_LATEST_MARKDOWN_JS, false);
    const curText = (extracted && extracted.markdown) || "";

    if (!wait) {
      const res = {
        ok: Boolean(extracted && extracted.found),
        generating: Boolean(status && status.generating),
        markdown: curText,
        responseCount: extracted ? extracted.count : 0,
        url: status ? status.url : "",
      };
      if (args.save_to && curText) {
        mkdirSync(dirname(resolve(args.save_to)), { recursive: true });
        writeFileSync(resolve(args.save_to), curText, "utf8");
        res.savedTo = resolve(args.save_to);
      }
      return res;
    }

    if (curText && curText === lastText && !(status && status.generating)) {
      if (!stableSince) stableSince = Date.now();
      if (Date.now() - stableSince >= 1500) {
        const res = {
          ok: true,
          generating: false,
          markdown: curText,
          responseCount: extracted ? extracted.count : 0,
          url: status ? status.url : "",
        };
        if (args.save_to && curText) {
          mkdirSync(dirname(resolve(args.save_to)), { recursive: true });
          writeFileSync(resolve(args.save_to), curText, "utf8");
          res.savedTo = resolve(args.save_to);
        }
        return res;
      }
    } else {
      lastText = curText;
      stableSince = 0;
    }

    if (Date.now() >= deadline) {
      return {
        ok: Boolean(curText),
        timedOut: true,
        generating: Boolean(status && status.generating),
        markdown: curText,
        responseCount: extracted ? extracted.count : 0,
        url: status ? status.url : "",
      };
    }
    await sleep(600);
  }
}

async function webSend(args = {}) {
  const prompt = String(args.prompt || "");
  if (!prompt.trim()) throw new Error("prompt is required");

  if (args.new_chat) {
    await webNewChat({
      temporary: Boolean(args.temporary),
      model: args.model,
      tool: args.tool,
    });
  } else {
    if (args.model) await webSetModel({ model: args.model });
    if (args.tool) await webSetTool({ tool: args.tool });
  }

  const { cdp, sessionId } = await ensureLoggedInTab();
  const before = await evalInPage(cdp, sessionId, EXTRACT_LATEST_MARKDOWN_JS, false);
  const beforeCount = before ? before.count : 0;

  const focused = await evalInPage(
    cdp,
    sessionId,
    `(() => {
      const el = document.querySelector(
        'rich-textarea [contenteditable="true"], .ql-editor[contenteditable="true"], div[contenteditable="true"][role="textbox"], textarea[aria-label*="Gemini" i]'
      );
      if (!el) return false;
      el.focus();
      if (el.tagName.toLowerCase() === 'textarea') {
        el.value = '';
      } else {
        const sel = window.getSelection();
        const range = document.createRange();
        range.selectNodeContents(el);
        sel.removeAllRanges();
        sel.addRange(range);
        document.execCommand('delete', false);
      }
      return true;
    })()`,
    false
  );
  if (!focused) {
    throw new Error("INPUT_NOT_FOUND: Gemini Web prompt input box not found.");
  }

  await cdp.send("Input.insertText", { text: prompt }, sessionId);
  await sleep(200);

  // Verify text landed in the editor; fallback to direct DOM write if needed.
  const verifiedLen = await evalInPage(
    cdp,
    sessionId,
    `((txt) => {
      const el = document.querySelector(
        'rich-textarea [contenteditable="true"], .ql-editor[contenteditable="true"], div[contenteditable="true"][role="textbox"], textarea[aria-label*="Gemini" i]'
      );
      if (!el) return 0;
      const cur = (el.tagName.toLowerCase() === 'textarea' ? el.value : el.innerText) || '';
      if (cur.trim().length === 0) {
        if (el.tagName.toLowerCase() === 'textarea') el.value = txt;
        else el.innerText = txt;
        el.dispatchEvent(new Event('input', { bubbles: true }));
      }
      return ((el.tagName.toLowerCase() === 'textarea' ? el.value : el.innerText) || '').trim().length;
    })(${JSON.stringify(prompt)})`,
    false
  );

  if (args.submit === false) {
    return { ok: true, submitted: false, inputLength: verifiedLen };
  }

  const clickedSend = await evalInPage(
    cdp,
    sessionId,
    `(() => {
      const btn = Array.from(document.querySelectorAll('button')).find((el) => {
        if (el.offsetParent === null || el.disabled) return false;
        const aria = (el.getAttribute('aria-label') || '').toLowerCase();
        const cls = (el.className || '').toLowerCase();
        return aria.includes('send') || aria.includes('发送') || aria.includes('提交') || cls.includes('send-button');
      });
      if (btn) { btn.click(); return true; }
      return false;
    })()`,
    false
  );

  if (!clickedSend) {
    await cdp.send(
      "Input.dispatchKeyEvent",
      { type: "keyDown", key: "Enter", code: "Enter", windowsVirtualKeyCode: 13, text: "\r" },
      sessionId
    );
    await cdp.send(
      "Input.dispatchKeyEvent",
      { type: "keyUp", key: "Enter", code: "Enter", windowsVirtualKeyCode: 13 },
      sessionId
    );
  }

  if (args.wait_for_reply === false) {
    return {
      ok: true,
      submitted: true,
      async: true,
      inputLength: verifiedLen,
      previousResponseCount: beforeCount,
    };
  }

  // Wait briefly for a new response container or generating state to appear
  const startDeadline = Date.now() + 15000;
  while (Date.now() < startDeadline) {
    const st = await evalInPage(cdp, sessionId, INSPECT_PAGE_JS, false);
    if (st && (st.generating || st.responseCount > beforeCount)) break;
    await sleep(400);
  }

  const reply = await webReadReply({
    wait: true,
    timeout_sec: args.timeout_sec || 180,
    save_to: args.save_to,
  });

  return {
    submitted: true,
    inputLength: verifiedLen,
    ...reply,
  };
}

async function webControl(args = {}) {
  const action = String(args.action || "").trim().toLowerCase();
  if (!action) throw new Error("action is required");

  if (action === "close_tab") {
    const tab = await ensureGeminiTab({ createIfMissing: false });
    if (!tab) return { ok: true, closed: false, message: "No Gemini tab open" };
    await tab.cdp.send("Target.closeTarget", { targetId: tab.targetId });
    browserState.targetId = null;
    browserState.sessionId = null;
    return { ok: true, closed: true };
  }

  const { cdp, sessionId } = await ensureLoggedInTab();

  if (action === "reload") {
    await cdp.send("Page.reload", { ignoreCache: false }, sessionId);
    await waitPageReady(cdp, sessionId, 15000);
    return { ok: true, action: "reload" };
  }

  if (action === "scroll_bottom") {
    await evalInPage(
      cdp,
      sessionId,
      `(() => {
        const scroller = document.querySelector('infinite-scroller, .chat-history, main') || document.scrollingElement;
        if (scroller) scroller.scrollTop = scroller.scrollHeight;
      })()`,
      false
    );
    return { ok: true, action: "scroll_bottom" };
  }

  if (action === "stop") {
    const clicked = await evalInPage(
      cdp,
      sessionId,
      `(() => {
        const btn = Array.from(document.querySelectorAll('button')).find((el) => {
          const aria = (el.getAttribute('aria-label') || '').toLowerCase();
          const icon = el.querySelector('mat-icon');
          const iconName = icon ? (icon.getAttribute('fonticon') || icon.textContent || '').trim().toLowerCase() : '';
          return el.offsetParent !== null && (aria.includes('stop') || aria.includes('停止') || iconName === 'stop' || iconName === 'stop_circle');
        });
        if (btn) { btn.click(); return true; }
        return false;
      })()`,
      false
    );
    return { ok: clicked, action: "stop" };
  }

  if (action === "regenerate") {
    const clicked = await evalInPage(
      cdp,
      sessionId,
      `(() => {
        const btns = Array.from(document.querySelectorAll('button')).filter((el) => {
          const aria = (el.getAttribute('aria-label') || '').toLowerCase();
          return el.offsetParent !== null && (aria.includes('redo') || aria.includes('regenerate') || aria.includes('重新生成') || aria.includes('重做'));
        });
        const btn = btns[btns.length - 1];
        if (btn) { btn.click(); return true; }
        return false;
      })()`,
      false
    );
    return { ok: clicked, action: "regenerate" };
  }

  throw new Error(`Unsupported action: ${action}`);
}

async function webChats(args = {}) {
  const action = String(args.action || "list").trim().toLowerCase();
  const { cdp, sessionId } = await ensureLoggedInTab();

  if (action === "toggle_sidebar") {
    const clicked = await evalInPage(
      cdp,
      sessionId,
      `(() => {
        const btn = Array.from(document.querySelectorAll('button')).find((el) => {
          const aria = (el.getAttribute('aria-label') || '').toLowerCase();
          return el.offsetParent !== null && (aria.includes('main menu') || aria.includes('主菜单') || aria.includes('menu') || aria.includes('侧边栏'));
        });
        if (btn) { btn.click(); return true; }
        return false;
      })()`,
      false
    );
    return { ok: clicked, action: "toggle_sidebar" };
  }

  if (action === "open" && args.url) {
    await cdp.send("Page.navigate", { url: String(args.url) }, sessionId);
    await waitPageReady(cdp, sessionId, 15000);
    return { ok: true, action: "open", url: String(args.url) };
  }

  const list = await evalInPage(
    cdp,
    sessionId,
    `(() => {
      const links = Array.from(document.querySelectorAll('a[href*="/app/"], [data-test-id="conversation"]'))
        .map((el) => {
          const a = el.tagName.toLowerCase() === 'a' ? el : el.querySelector('a[href*="/app/"]');
          const title = (el.innerText || el.getAttribute('aria-label') || '').replace(/\\s+/g, ' ').trim();
          const href = a ? a.href : '';
          return { title, url: href };
        })
        .filter((x) => x.title && x.url);
      const seen = new Set();
      return links.filter((x) => {
        if (seen.has(x.url)) return false;
        seen.add(x.url);
        return true;
      }).slice(0, 40);
    })()`,
    false
  );

  if (action === "open") {
    const query = String(args.title || "").trim().toLowerCase();
    if (!query) throw new Error("title or url is required for action='open'");
    const found = (list || []).find((c) => c.title.toLowerCase().includes(query));
    if (!found) return { ok: false, reason: "chat_not_found", query, chats: list };
    await cdp.send("Page.navigate", { url: found.url }, sessionId);
    await waitPageReady(cdp, sessionId, 15000);
    return { ok: true, opened: found };
  }

  return { ok: true, count: (list || []).length, chats: list || [] };
}

async function webUpload(args = {}) {
  const rawPaths = Array.isArray(args.files)
    ? args.files
    : args.file
      ? [args.file]
      : [];
  if (!rawPaths.length) throw new Error("file or files is required");
  const absPaths = rawPaths.map((p) => resolve(String(p)));
  for (const p of absPaths) {
    if (!existsSync(p)) throw new Error(`File not found: ${p}`);
  }

  const { cdp, sessionId } = await ensureLoggedInTab();
  const { root } = await cdp.send("DOM.getDocument", { depth: -1, pierce: true }, sessionId);
  let { nodeId } = await cdp.send(
    "DOM.querySelector",
    { nodeId: root.nodeId, selector: 'input[type="file"]' },
    sessionId
  );

  if (!nodeId) {
    // Open upload menu so Angular mounts the hidden file input
    await evalInPage(
      cdp,
      sessionId,
      `(() => {
        const btn = Array.from(document.querySelectorAll('button')).find((el) => {
          const aria = (el.getAttribute('aria-label') || '').toLowerCase();
          return el.offsetParent !== null && (aria.includes('upload') || aria.includes('add files') || aria.includes('上传') || aria.includes('添加文件'));
        });
        if (btn) btn.click();
      })()`,
      false
    );
    await sleep(400);
    const refreshed = await cdp.send("DOM.getDocument", { depth: -1, pierce: true }, sessionId);
    const q = await cdp.send(
      "DOM.querySelector",
      { nodeId: refreshed.root.nodeId, selector: 'input[type="file"]' },
      sessionId
    );
    nodeId = q.nodeId;
  }

  if (!nodeId) {
    throw new Error("FILE_INPUT_NOT_FOUND: No <input type=file> found on Gemini Web page.");
  }

  await cdp.send("DOM.setFileInputFiles", { nodeId, files: absPaths }, sessionId);
  await sleep(600);
  return { ok: true, uploaded: absPaths };
}

/* ----------------------------------------------------- MCP Tool Registry --- */

const TOOLS = [
  {
    name: "gemini_web_status",
    description:
      "Check Gemini Web (gemini.google.com) status. Prefers attaching to your everyday visible Chrome/Edge/Brave (reusing your Google login so you can watch progress live), falls back to quiet-display Chrome, and reports whether macOS gemini-desktop fallback is available.",
    inputSchema: {
      type: "object",
      properties: {
        backend: {
          type: "string",
          enum: ["auto", "web", "desktop"],
          description: "Channel preference. Defaults to 'auto' (web first, macOS desktop fallback).",
        },
        browser_mode: {
          type: "string",
          enum: ["host-first", "host", "quiet"],
          description: "Browser selection: 'host-first' (default, user's everyday browser first then quiet Chrome), 'host' (user's browser only), or 'quiet' (isolated virtual-display Chrome only).",
        },
      },
    },
  },
  {
    name: "gemini_web_open",
    description:
      "Open or reuse a Google Gemini Web tab (https://gemini.google.com/app). Defaults to attaching to your everyday visible Chrome/Edge/Brave (reusing login session without stealing focus) so you can watch progress live, falling back to quiet-display Chrome.",
    inputSchema: {
      type: "object",
      properties: {
        url: { type: "string", description: "Optional Gemini URL (default https://gemini.google.com/app)." },
        new_tab: { type: "boolean", description: "Force opening a fresh tab instead of reusing an existing Gemini tab." },
        reload: { type: "boolean", description: "Reload the Gemini tab after attaching." },
        browser_mode: {
          type: "string",
          enum: ["host-first", "host", "quiet"],
          description: "Prefer user's everyday browser ('host-first' / 'host') or isolated virtual-display Chrome ('quiet').",
        },
        focus_tab: {
          type: "boolean",
          description: "When attached to host browser, switch active tab to Gemini (default false so your current tab is not interrupted).",
        },
      },
    },
  },
  {
    name: "gemini_web_new_chat",
    description:
      "Start a new Gemini chat (optionally temporary, with model/tool selection). Prefers Gemini Web and automatically falls back to macOS gemini-desktop if web is unavailable.",
    inputSchema: {
      type: "object",
      properties: {
        temporary: { type: "boolean", description: "Start a temporary chat that does not pollute chat history (chat-only on desktop)." },
        mode: { type: "string", enum: ["task", "chat"], description: "Preferred mode when using/falling back to macOS gemini-desktop: defaults to 'task' (任务) for non-temporary chats to avoid Chat-mode refusals." },
        model: { type: "string", description: "Optional model name or alias (e.g. 'pro', 'thinking', 'flash', 'carbon', 'neon', 'auto')." },
        tool: { type: "string", description: "Optional tool to enable (deep_research, canvas, image, video, guided_learning, none)." },
        backend: { type: "string", enum: ["auto", "web", "desktop"] },
      },
    },
  },
  {
    name: "gemini_web_set_model",
    description:
      "Switch the active model in Gemini Web (fuzzy-matches model picker items). Supports automatic fallback to macOS gemini-desktop.",
    inputSchema: {
      type: "object",
      properties: {
        model: { type: "string", description: "Model name or alias (e.g. 'pro', 'thinking', 'flash', 'carbon', 'neon', 'auto')." },
        thinking: { type: "string", enum: ["low", "medium", "high"], description: "Optional thinking level (used when falling back to desktop)." },
        backend: { type: "string", enum: ["auto", "web", "desktop"] },
      },
      required: ["model"],
    },
  },
  {
    name: "gemini_web_set_tool",
    description:
      "Enable or clear a Gemini tool (deep_research, canvas, image, video, guided_learning, none). Prefers Web with macOS desktop fallback.",
    inputSchema: {
      type: "object",
      properties: {
        tool: { type: "string", description: "Tool name or 'none' to clear." },
        backend: { type: "string", enum: ["auto", "web", "desktop"] },
      },
      required: ["tool"],
    },
  },
  {
    name: "gemini_web_send",
    description:
      "Silently type and submit a prompt to Gemini Web (preferred) and optionally wait for the Markdown reply. Automatically falls back to macOS gemini-desktop when web is unavailable or not logged in (backend='auto').",
    inputSchema: {
      type: "object",
      properties: {
        prompt: { type: "string", description: "Prompt text to send." },
        submit: { type: "boolean", description: "Submit immediately (default true)." },
        new_chat: { type: "boolean", description: "Start a new chat before sending." },
        temporary: { type: "boolean", description: "Use a temporary chat when new_chat=true (chat-only on desktop)." },
        mode: { type: "string", enum: ["task", "chat"], description: "Preferred mode when using/falling back to macOS gemini-desktop: defaults to 'task' (任务) for non-temporary chats to avoid Chat-mode refusals." },
        model: { type: "string", description: "Optional model to select before sending." },
        thinking: { type: "string", enum: ["low", "medium", "high"], description: "Optional thinking level for desktop fallback." },
        tool: { type: "string", description: "Optional tool to enable before sending." },
        wait_for_reply: { type: "boolean", description: "Wait for generation to finish and return Markdown (default true). Set false for async long reasoning." },
        timeout_sec: { type: "number", description: "Max seconds to wait for reply (default 180)." },
        save_to: { type: "string", description: "Optional file path to save the Markdown reply." },
        backend: { type: "string", enum: ["auto", "web", "desktop"], description: "Defaults to 'auto' (web first, desktop fallback)." },
      },
      required: ["prompt"],
    },
  },
  {
    name: "gemini_web_read_reply",
    description:
      "Extract the latest Gemini response as clean Markdown (DOM-based on Web without touching system clipboard; falls back to macOS gemini-desktop when needed).",
    inputSchema: {
      type: "object",
      properties: {
        wait: { type: "boolean", description: "Wait until generation completes (default true)." },
        timeout_sec: { type: "number", description: "Max seconds to wait (default 180)." },
        save_to: { type: "string", description: "Optional file path to save the Markdown reply." },
        backend: { type: "string", enum: ["auto", "web", "desktop"] },
      },
    },
  },
  {
    name: "gemini_web_control",
    description:
      "Control Gemini Web generation or tab lifecycle: 'stop', 'regenerate', 'scroll_bottom', 'reload', or 'close_tab' (frees browser memory when idle).",
    inputSchema: {
      type: "object",
      properties: {
        action: {
          type: "string",
          enum: ["stop", "regenerate", "scroll_bottom", "reload", "close_tab"],
        },
        backend: { type: "string", enum: ["auto", "web", "desktop"] },
      },
      required: ["action"],
    },
  },
  {
    name: "gemini_web_chats",
    description: "List, open, or toggle the sidebar chat history in Gemini Web (with desktop fallback).",
    inputSchema: {
      type: "object",
      properties: {
        action: { type: "string", enum: ["list", "open", "toggle_sidebar"], description: "Default 'list'." },
        title: { type: "string", description: "Title substring when action='open'." },
        url: { type: "string", description: "Direct conversation URL when action='open'." },
        backend: { type: "string", enum: ["auto", "web", "desktop"] },
      },
    },
  },
  {
    name: "gemini_web_upload",
    description:
      "Silently attach one or more local files to Gemini Web via CDP DOM.setFileInputFiles (no OS file dialog popup).",
    inputSchema: {
      type: "object",
      properties: {
        file: { type: "string", description: "Single local file path to upload." },
        files: { type: "array", items: { type: "string" }, description: "Multiple local file paths to upload." },
      },
    },
  },
];

async function handleToolCall(name, args = {}) {
  checkEmergencyStop(name);

  switch (name) {
    case "gemini_web_status":
      return runWithFallback(
        args.backend,
        () => webStatus(args),
        () => desktopFallback.callTool("gemini_status", {})
      );
    case "gemini_web_open":
      return { backend: "web", ...(await webOpen(args)) };
    case "gemini_web_new_chat":
      return runWithFallback(
        args.backend,
        () => webNewChat(args),
        () =>
          desktopFallback.callTool("gemini_new_chat", {
            temporary: args.temporary,
            ...(args.mode ? { mode: args.mode } : {}),
            model: args.model,
            tool: args.tool,
          })
      );
    case "gemini_web_set_model":
      return runWithFallback(
        args.backend,
        () => webSetModel(args),
        () =>
          desktopFallback.callTool("gemini_set_model", {
            model: args.model,
            thinking: args.thinking,
          })
      );
    case "gemini_web_set_tool":
      return runWithFallback(
        args.backend,
        () => webSetTool(args),
        () => desktopFallback.callTool("gemini_set_tool", { tool: args.tool })
      );
    case "gemini_web_send":
      return runWithFallback(
        args.backend,
        () => webSend(args),
        () =>
          desktopFallback.callTool(
            "gemini_send",
            {
              prompt: args.prompt,
              submit: args.submit,
              new_chat: args.new_chat,
              temporary: args.temporary,
              ...(args.mode ? { mode: args.mode } : {}),
              model: args.model,
              thinking: args.thinking,
              tool: args.tool,
              wait_for_reply: args.wait_for_reply,
              timeout_sec: args.timeout_sec,
              save_to: args.save_to,
            },
            (Number(args.timeout_sec || 180) + 30) * 1000
          )
      );
    case "gemini_web_read_reply":
      return runWithFallback(
        args.backend,
        () => webReadReply(args),
        () =>
          desktopFallback.callTool(
            "gemini_read_reply",
            {
              wait: args.wait,
              timeout_sec: args.timeout_sec,
              save_to: args.save_to,
            },
            (Number(args.timeout_sec || 180) + 30) * 1000
          )
      );
    case "gemini_web_control":
      return runWithFallback(
        args.backend,
        () => webControl(args),
        () =>
          desktopFallback.callTool("gemini_control_generation", {
            action: args.action === "reload" || args.action === "close_tab" ? "stop" : args.action,
          })
      );
    case "gemini_web_chats":
      return runWithFallback(
        args.backend,
        () => webChats(args),
        () =>
          desktopFallback.callTool("gemini_chats", {
            action: args.action || "list",
            title: args.title,
          })
      );
    case "gemini_web_upload":
      return { backend: "web", ...(await webUpload(args)) };
    default:
      throw new Error(`Unknown tool: ${name}`);
  }
}

/* ----------------------------------------------------------- MCP Stdio ----- */

function writeMsg(obj) {
  process.stdout.write(JSON.stringify(obj) + "\n");
}

const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on("line", async (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  let req;
  try {
    req = JSON.parse(trimmed);
  } catch {
    return;
  }
  const { id, method, params } = req;
  if (method === "notifications/initialized" || id === undefined) {
    return;
  }

  try {
    if (method === "initialize") {
      writeMsg({
        jsonrpc: "2.0",
        id,
        result: {
          protocolVersion: "2024-11-05",
          capabilities: { tools: {} },
          serverInfo: { name: "gemini-web", version: "1.0.0" },
          instructions:
            "Zero-intrusion Gemini Web MCP with automatic macOS gemini-desktop fallback. When using desktop fallback (or if Web chat replies with a 'language model' refusal), prefer Task mode (`mode: 'task'` / 任务按钮, non-temporary chat).",
        },
      });
      return;
    }
    if (method === "ping") {
      writeMsg({ jsonrpc: "2.0", id, result: {} });
      return;
    }
    if (method === "tools/list") {
      writeMsg({ jsonrpc: "2.0", id, result: { tools: TOOLS } });
      return;
    }
    if (method === "tools/call") {
      const toolName = params && params.name;
      const toolArgs = (params && params.arguments) || {};
      const result = await handleToolCall(toolName, toolArgs);
      writeMsg({
        jsonrpc: "2.0",
        id,
        result: {
          content: [{ type: "text", text: JSON.stringify(result, null, 2) }],
        },
      });
      return;
    }
    writeMsg({
      jsonrpc: "2.0",
      id,
      error: { code: -32601, message: `Method not found: ${method}` },
    });
  } catch (err) {
    writeMsg({
      jsonrpc: "2.0",
      id,
      result: {
        isError: true,
        content: [{ type: "text", text: String((err && err.message) || err) }],
      },
    });
  }
});

process.on("SIGINT", () => {
  desktopFallback.close();
  process.exit(0);
});
process.on("SIGTERM", () => {
  desktopFallback.close();
  process.exit(0);
});
