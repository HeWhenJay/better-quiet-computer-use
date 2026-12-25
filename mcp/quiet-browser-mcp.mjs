#!/usr/bin/env node
/**
 * pi-browser — a zero-dependency MCP server that drives the system's Google Chrome
 * over the Chrome DevTools Protocol.
 *
 * No `npm install`, no downloaded browser bundle, no network. It launches (or
 * reuses) a locally installed Chrome — `/Applications/Google Chrome.app/...` on
 * macOS, Chrome or Edge under Program Files / LOCALAPPDATA on Windows.
 *
 * Why not @playwright/mcp or browser-use: this server returns compact text
 * snapshots with stable @refs by default, plus trusted CDP mouse/wheel/drag,
 * batch execution, and optional direct CDP `screenshot` capture.
 *
 * Transport is a hand-written RFC 6455 WebSocket client over node:net, so it
 * runs on any Node >= 18 regardless of whether the global WebSocket exists.
 */

import { createInterface } from "node:readline";
import { spawn, execFileSync } from "node:child_process";
import { request as httpRequest } from "node:http";
import { existsSync, readFileSync, writeFileSync, mkdirSync, rmSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  IS_WIN,
  PLUGIN_ROOT,
  PLUGIN_VERSION,
  resolveBrowserInfo,
  terminateProcess,
  connectWs,
  readAbortSentinel,
  sendCursorIpc,
  isInternalModalDialogUrl,
  dismissBuiltinBrowserDialogs as dismissPortDialogs,
  writeActionShieldLease,
  hostGuardConfigPath,
  hostGuardPidPath,
  writeHostGuardConfig,
  VDISPLAY_DEFAULT_IDLE_SEC,
  writeVdisplayLease,
  removeVdisplayLease,
  maybeStopIdleVdisplay,
} from "./platform.mjs";
import {
  HOST_BROWSERS,
  normalizeBrowserId,
  detectRunningHostBrowsers,
  probeHostCdp,
  listHostBrowserTabs,
  executeHostBrowserAction,
} from "./host-browser-bridge.mjs";
import {
  readFastBrainConfig,
  sanitizeFastBrainConfig,
  saveFastBrainConfig,
  clearFastBrainConfig,
  probeAvailableFastModels,
  runFastBrainLoop,
  DesktopMcpBridge,
  recordSessionActivity,
  consumeFastBrainEndTipIfReady,
} from "./fast-brain.mjs";

let sharedDesktopBridge = null;
function getDesktopBridge() {
  if (!sharedDesktopBridge) sharedDesktopBridge = new DesktopMcpBridge();
  return sharedDesktopBridge;
}
process.on("exit", () => {
  try { sharedDesktopBridge?.close(); } catch {}
});

const __dirname = dirname(fileURLToPath(import.meta.url));
const PROFILE =
  process.env.PI_BROWSER_PROFILE_DIR || join(homedir(), ".pi", "agent", "chrome-profile");
const HEADLESS = process.env.PI_BROWSER_HEADLESS !== "0";
// quietchrome: 让"非无头"也不打扰用户。设 PI_BROWSER_QUIET=1 时，
// 沙盒降级路径会向本插件的 quiet-display-mcp 要一个对角安全虚拟屏上的 Chrome/Edge。
// 默认模式为 host-first：优先静默附着用户已开启本地远程调试的日常 Chrome/Edge/Brave，
// 在后台独立标签页中操作（绝不篡改用户已有标签页、绝不双开第二个浏览器）；未开启时自动回退到沙盒浏览器。
const QUIET = process.env.PI_BROWSER_QUIET === "1";
const BROWSER_MODE = String(
  process.env.QUIET_BROWSER_MODE || process.env.PI_BROWSER_MODE || "host-first"
)
  .trim()
  .toLowerCase();
const HOST_BROWSER_PORT =
  Number(process.env.QUIET_BROWSER_HOST_PORT || process.env.PI_BROWSER_HOST_PORT || 0) || null;
const HOST_BROWSER_PREF = String(process.env.QUIET_BROWSER_HOST || "auto").trim().toLowerCase();
const HOST_WS_TIMEOUT_MS = Math.max(
  1500,
  Number(process.env.QUIET_BROWSER_WS_TIMEOUT_MS || 25000) || 25000
);
const HOST_DEBUG_HINT =
  "请在日常 Chrome / Edge 地址栏打开 chrome://inspect/#remote-debugging（或 edge://inspect/#remote-debugging）勾选开启本地远程调试（无需重启浏览器）；或显式调用 attach_host_browser(mode:'sandbox') / 设置 PI_BROWSER_MODE=sandbox 使用独立沙盒浏览器。";
const QUIET_STATE = join(homedir(), ".pi", "agent", "quietchrome", "state.json");
const QUIET_DISPLAY_STATE = join(homedir(), ".pi", "agent", "quiet-display.json");
const HOME_MCP = __dirname;
const VIEWPORT = { width: 1440, height: 900 };
const PROXY = process.env.PI_BROWSER_PROXY || "";
const TOOL_TIMEOUT_MS = Number(process.env.PI_BROWSER_TIMEOUT_MS || 60000);
const CURSOR_ENABLED = !["0", "false", "off", "no"].includes(
  String(process.env.PI_BROWSER_CURSOR || "1").trim().toLowerCase()
);
const CURSOR_COLOR = process.env.PI_BROWSER_CURSOR_COLOR || "#339CFF";
const PIP_ENABLED = !["0", "false", "off", "no"].includes(
  String(process.env.QUIET_PIP || "auto").trim().toLowerCase()
);
const HOST_AGENT_WINDOW = !["0", "false", "off", "no"].includes(
  String(process.env.QUIET_HOST_AGENT_WINDOW || "1").trim().toLowerCase()
);
const HOST_WINDOW_IDLE_MS = (() => {
  const raw = process.env.QUIET_HOST_IDLE_SEC;
  if (raw !== undefined && raw !== "") {
    const n = Number(raw);
    if (Number.isFinite(n) && n === 0) return 0;
    if (Number.isFinite(n) && n >= 2) return Math.round(n * 1000);
  }
  return 180 * 1000;
})();
const HOST_VDISPLAY_LEASE_TTL_MS = Math.max(
  5000,
  (VDISPLAY_DEFAULT_IDLE_SEC > 0 ? VDISPLAY_DEFAULT_IDLE_SEC : 210) * 1000
);
const HOST_VDISPLAY_LEASE_KEY = `host-browser-${process.pid}`;
const QWIN_BIN = join(PLUGIN_ROOT, "bin", IS_WIN ? "quietwin.exe" : "quietwin");
const VDISP_BIN = join(PLUGIN_ROOT, "bin", "vdisplay");

const log = (...a) => console.error("[pi-browser]", ...a);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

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

function getBrowserMeta() {
  const st = readQuietState();
  const pid = state.proc?.pid || (st && Number(st.chromePid) > 0 ? Number(st.chromePid) : 0);
  const kind =
    st?.browserKind ||
    (st?.profile && /edge-profile/i.test(String(st.profile)) ? "edge" : resolveBrowserInfo().kind);
  const app =
    kind === "edge"
      ? QUIET
        ? "Microsoft Edge"
        : "Edge"
      : QUIET
        ? "Google Chrome"
        : "Chrome";
  const bundleId = kind === "edge" ? "com.microsoft.edgemac" : "com.google.Chrome";
  return { pid, kind, app, bundleId, state: st };
}

function getHostBrowserMeta() {
  const bid = state.hostTarget?.browser || "chrome";
  const spec = HOST_BROWSERS[bid] || HOST_BROWSERS.chrome;
  return {
    pid: Number(state.hostBrowserPid || 0),
    kind: bid,
    app: spec?.appName || "Google Chrome",
    bundleId: state.hostBrowserBundleId || spec?.bundleId || "com.google.Chrome",
  };
}

function isPidAliveFast(pid) {
  const n = Number(pid);
  if (!Number.isInteger(n) || n <= 1) return false;
  try {
    process.kill(n, 0);
    return true;
  } catch {
    return false;
  }
}

function listHostOsWindowIds(pid) {
  const out = new Set();
  if (!pid || !existsSync(QWIN_BIN)) return out;
  try {
    const raw = execFileSync(QWIN_BIN, ["windows", String(pid)], {
      timeout: 2500,
      encoding: "utf8",
      windowsHide: true,
    });
    for (const line of String(raw || "").split(/\r?\n/)) {
      const m = line.match(/wid=(\d+)\s+layer=(\d+)(?:\s+onscreen=(\w+))?(?:\s+cloaked=(\w+))?.*size=(\d+)x(\d+)/);
      if (!m) continue;
      const wid = Number(m[1]);
      const layer = Number(m[2]);
      const cloaked = m[4] === "yes";
      const w = Number(m[5]);
      const h = Number(m[6]);
      if (wid > 0 && layer === 0 && !cloaked && w >= 120 && h >= 80) out.add(wid);
    }
  } catch {}
  return out;
}

function listHostOsWindowsDetailed(pid) {
  const res = [];
  if (!pid || !existsSync(QWIN_BIN)) return res;
  try {
    const raw = execFileSync(QWIN_BIN, ["windows", String(pid)], {
      timeout: 2500,
      encoding: "utf8",
      windowsHide: true,
    });
    for (const line of String(raw || "").split(/\r?\n/)) {
      const m = line.match(
        /wid=(\d+)\s+layer=(\d+)\s+onscreen=(\w+)(?:\s+cloaked=(\w+))?\s+pos=(-?\d+),(-?\d+)\s+size=(\d+)x(\d+)/
      );
      if (!m) continue;
      if (m[4] === "yes") continue;
      res.push({
        wid: Number(m[1]),
        layer: Number(m[2]),
        onscreen: m[3] === "yes",
        x: Number(m[5]),
        y: Number(m[6]),
        w: Number(m[7]),
        h: Number(m[8]),
      });
    }
  } catch {}
  return res;
}

async function resolveHostProcessMeta(bid, spec, cdpPort = state.port) {
  const bundleId = spec?.bundleId || "com.google.Chrome";
  state.hostBrowserBundleId = bundleId;
  // First: exact PID owning the attached CDP TCP listen port (handles multi-profile Chrome cleanly)
  if (Number(cdpPort) > 0) {
    if (IS_WIN) {
      if (existsSync(QWIN_BIN)) {
        try {
          const raw = execFileSync(QWIN_BIN, ["pid-by-port", String(Number(cdpPort))], {
            timeout: 2000,
            encoding: "utf8",
            windowsHide: true,
          }).trim();
          const firstPid = Number((raw.split(/\r?\n/).find((l) => /^\d+$/.test(l.trim())) || "").trim());
          if (firstPid > 0) {
            state.hostBrowserPid = firstPid;
            return getHostBrowserMeta();
          }
        } catch {}
      }
    } else {
      try {
        const raw = execFileSync("/usr/sbin/lsof", ["-nP", `-iTCP:${Number(cdpPort)}`, "-sTCP:LISTEN", "-t"], {
          timeout: 2000,
          encoding: "utf8",
        }).trim();
        const firstPid = Number((raw.split(/\r?\n/).find((l) => /^\d+$/.test(l.trim())) || "").trim());
        if (firstPid > 0) {
          state.hostBrowserPid = firstPid;
          return getHostBrowserMeta();
        }
      } catch {}
    }
  }
  try {
    const running = await detectRunningHostBrowsers();
    const st = readQuietState();
    const sandboxPid = Number(st?.chromePid || 0);
    const hit = running.find((b) => b.id === bid);
    const pids = Array.isArray(hit?.pids) ? hit.pids.map(Number).filter((p) => p > 0) : [];
    const chosen = pids.find((p) => p !== sandboxPid) || pids[0] || 0;
    if (chosen > 0) state.hostBrowserPid = chosen;
  } catch {}
  return getHostBrowserMeta();
}

function refreshHostVdisplayLease(reason = "host_cdp_active") {
  if (IS_WIN) return false;
  if (state.attachedMode !== "host-cdp" && !state.hostVirtualArea) return false;
  return writeVdisplayLease({
    key: HOST_VDISPLAY_LEASE_KEY,
    kind: "host-cdp",
    ttlMs: HOST_VDISPLAY_LEASE_TTL_MS,
    pid: process.pid,
    targetPid: state.hostBrowserPid || 0,
    reason,
  });
}

function isHostVirtualAreaStillLive(area) {
  if (!area || !existsSync(QWIN_BIN)) return false;
  if (IS_WIN) return true;
  try {
    const raw = execFileSync(QWIN_BIN, ["screens"], {
      timeout: 2500,
      encoding: "utf8",
      windowsHide: true,
    });
    const screens = JSON.parse(raw || "[]");
    return screens.some(
      (s) =>
        s.isVirtual &&
        Math.abs(Number(s.x) - Number(area.x)) <= 16 &&
        Math.abs(Number(s.y) - Number(area.y)) <= 16 &&
        Number(s.w) >= 200 &&
        Number(s.h) >= 150
    );
  } catch {
    return false;
  }
}

async function ensureHostVirtualArea() {
  if (state.hostVirtualArea) {
    const now = Date.now();
    if (IS_WIN || now - state.hostVirtualAreaCheckedAtMs < 1500) {
      refreshHostVdisplayLease("host_area_cached");
      return state.hostVirtualArea;
    }
    if (isHostVirtualAreaStillLive(state.hostVirtualArea)) {
      state.hostVirtualAreaCheckedAtMs = now;
      refreshHostVdisplayLease("host_area_live");
      return state.hostVirtualArea;
    }
    log("host-cdp: cached virtual display closed externally; recreating");
    state.hostVirtualArea = null;
    state.hostVirtualAreaCheckedAtMs = 0;
  }
  let screens = [];
  if (existsSync(QWIN_BIN)) {
    try {
      const raw = execFileSync(QWIN_BIN, ["screens"], {
        timeout: 3000,
        encoding: "utf8",
        windowsHide: true,
      });
      screens = JSON.parse(raw || "[]");
    } catch {}
  }
  const physical = screens.filter((s) => !s.isVirtual);
  let maxRightX = 1470;
  let maxBottomY = 956;
  if (physical.length) {
    maxRightX = 0;
    maxBottomY = 0;
    for (const s of physical) {
      if (s.x + s.w > maxRightX) maxRightX = s.x + s.w;
      if (s.y + s.h > maxBottomY) maxBottomY = s.y + s.h;
    }
  }
  if (IS_WIN) {
    const vScreen = screens.find((s) => s.isVirtual && s.x >= maxRightX && s.y >= maxBottomY);
    state.hostVirtualArea = vScreen
      ? { x: vScreen.x, y: vScreen.y, w: vScreen.w, h: vScreen.h }
      : {
          x: Math.min(maxRightX + 2000, 28000),
          y: Math.min(maxBottomY + 2000, 28000),
          w: 1920,
          h: 1080,
        };
    state.hostVirtualAreaCheckedAtMs = Date.now();
    return state.hostVirtualArea;
  }

  const safeX = maxRightX + 120;
  const safeY = maxBottomY + 120;
  let vScreen = screens.find((s) => s.isVirtual);
  if (vScreen) {
    if ((vScreen.x < maxRightX || vScreen.y < maxBottomY) && vScreen.displayID) {
      try {
        execFileSync(QWIN_BIN, ["reposition", String(vScreen.displayID), String(safeX), String(safeY)], {
          timeout: 3000,
          encoding: "utf8",
          windowsHide: true,
        });
        const refreshed = JSON.parse(
          execFileSync(QWIN_BIN, ["screens"], { timeout: 3000, encoding: "utf8", windowsHide: true }) || "[]"
        );
        vScreen = refreshed.find((s) => s.displayID === vScreen.displayID) || vScreen;
      } catch {}
    }
    state.hostVirtualArea = { x: vScreen.x, y: vScreen.y, w: vScreen.w, h: vScreen.h };
    state.hostVirtualAreaCheckedAtMs = Date.now();
    refreshHostVdisplayLease("host_area_reused");
    return state.hostVirtualArea;
  }

  if (!existsSync(VDISP_BIN)) return null;
  try {
    const created = await new Promise((resolveDone) => {
      const p = spawn(
        VDISP_BIN,
        ["--width", "1920", "--height", "1080", "--x", String(safeX), "--y", String(safeY)],
        { stdio: ["ignore", "pipe", "pipe"], detached: true, windowsHide: true }
      );
      let buf = "";
      let settled = false;
      const finish = (v) => {
        if (settled) return;
        settled = true;
        try { p.stdout.removeAllListeners(); p.stdout.destroy(); } catch {}
        try { p.stderr.removeAllListeners(); p.stderr.destroy(); } catch {}
        resolveDone(v);
      };
      const timer = setTimeout(() => finish(null), 8000);
      timer.unref?.();
      p.stdout.on("data", (d) => {
        buf += d.toString();
        const b = buf.match(/bounds=(-?\d+),(-?\d+) (\d+)x(\d+)/);
        if (b) {
          clearTimeout(timer);
          finish({ x: Number(b[1]), y: Number(b[2]), w: Number(b[3]), h: Number(b[4]) });
        }
      });
      p.on("exit", () => {
        clearTimeout(timer);
        finish(null);
      });
      p.unref();
    });
    if (created && created.w >= 200) {
      state.hostVirtualArea = created;
      state.hostVirtualAreaCheckedAtMs = Date.now();
      refreshHostVdisplayLease("host_area_created");
      log(`host-cdp: created diagonal-safe virtual display at ${created.x},${created.y} ${created.w}x${created.h}`);
      return state.hostVirtualArea;
    }
  } catch {}
  return null;
}

function stopHostGuardIfUnused() {
  const meta = getHostBrowserMeta();
  if (!meta.bundleId && !meta.pid) return;
  const bundleId = meta.bundleId || "com.google.Chrome";
  const guardKey = meta.pid > 0 ? `${bundleId}.${meta.pid}` : bundleId;
  writeHostGuardConfig({
    bundleId: guardKey,
    pid: meta.pid || 0,
    vdisplay: null,
    agentWids: [],
    mergeWids: false,
  });
  const pidPath = hostGuardPidPath(guardKey);
  try {
    if (existsSync(pidPath)) {
      const existingPid = Number(readFileSync(pidPath, "utf8").trim());
      if (isPidAliveFast(existingPid)) {
        try { process.kill(existingPid, "SIGTERM"); } catch {}
      }
      try { rmSync(pidPath, { force: true }); } catch {}
    }
  } catch {}
}

function clearHostIdleTimer() {
  if (state.hostIdleTimer) {
    clearTimeout(state.hostIdleTimer);
    state.hostIdleTimer = null;
  }
}

function scheduleHostIdleCleanup() {
  clearHostIdleTimer();
  if (HOST_WINDOW_IDLE_MS <= 0) return;
  if (state.attachedMode !== "host-cdp") return;
  if (
    state.hostOwnedAgentTabs.size === 0 &&
    state.hostAgentWids.size === 0 &&
    !state.hostVirtualArea
  ) {
    return;
  }
  state.hostIdleTimer = setTimeout(() => {
    state.hostIdleTimer = null;
    if (state.inFlightToolCalls > 0) {
      scheduleHostIdleCleanup();
      return;
    }
    cleanupHostAgentSession({
      reason: "host_idle_timeout",
      closeTabs: true,
      disconnectCdp: false,
    }).catch((e) => log("host-idle cleanup error:", (e && e.message) || e));
  }, HOST_WINDOW_IDLE_MS);
  state.hostIdleTimer.unref?.();
}

async function cleanupHostAgentSession({
  reason = "host_cleanup",
  closeTabs = true,
  disconnectCdp = false,
} = {}) {
  if (state.hostCleaningUp) return;
  state.hostCleaningUp = true;
  clearHostIdleTimer();
  try {
    if (closeTabs && state.cdp && state.attachedMode === "host-cdp" && state.hostOwnedAgentTabs.size > 0) {
      for (const targetId of [...state.hostOwnedAgentTabs]) {
        try {
          const wInfo = await Promise.race([
            state.cdp.send("Browser.getWindowForTarget", { targetId }),
            sleep(800).then(() => null),
          ]);
          const winId = Number(wInfo?.windowId || 0);
          if (winId > 0 && state.hostUserWindowIds.has(winId)) {
            // Never close a tab inside the user's personal window
            state.hostOwnedAgentTabs.delete(targetId);
            continue;
          }
          await Promise.race([
            state.cdp.send("Target.closeTarget", { targetId }),
            sleep(1200),
          ]);
        } catch {}
        state.hostOwnedAgentTabs.delete(targetId);
        state.agentTabs.delete(targetId);
        state.sessions.delete(targetId);
        state.tabSnapshots.delete(targetId);
        if (state.active === targetId) state.active = null;
      }
    }
    if (disconnectCdp && state.cdp) {
      try { state.cdp.ws.close(); } catch {}
    }
    state.hostAgentWindowIds.clear();
    state.hostAgentWids.clear();
    state.hostVirtualArea = null;
    state.hostVirtualAreaCheckedAtMs = 0;
    stopHostGuardIfUnused();
    if (disconnectCdp) {
      state.cdp = null;
      state.port = null;
      state.sessions.clear();
      state.agentTabs.clear();
      state.hostOwnedAgentTabs.clear();
      state.hostUserWindowIds.clear();
      state.hostBrowserPid = 0;
      state.hostBrowserBundleId = "";
      state.active = null;
      state.attachedMode = "sandbox";
      state.hostTarget = null;
    }
    removeVdisplayLease(HOST_VDISPLAY_LEASE_KEY);
    if (!IS_WIN) {
      const res = await maybeStopIdleVdisplay({ reason });
      if (res.closed) {
        log(`host-cdp: auto-closed idle vdisplay pid(s)=${res.pids.join(",")} (${reason})`);
      }
    }
  } finally {
    state.hostCleaningUp = false;
  }
}

function syncHostGuard(extraWids = []) {
  if (state.attachedMode !== "host-cdp" && state.attachedMode !== "host-applescript") return false;
  const meta = getHostBrowserMeta();
  if (!meta.bundleId && !meta.pid) return false;
  for (const w of extraWids) {
    if (Number(w) > 0) state.hostAgentWids.add(Number(w));
  }
  const bundleId = meta.bundleId || "com.google.Chrome";
  const guardKey = meta.pid > 0 ? `${bundleId}.${meta.pid}` : bundleId;
  writeHostGuardConfig({
    bundleId: guardKey,
    pid: meta.pid || 0,
    vdisplay: state.hostVirtualArea || null,
    agentWids: [...state.hostAgentWids],
    mergeWids: true,
  });
  if (!existsSync(QWIN_BIN)) return false;

  const pidPath = hostGuardPidPath(guardKey);
  try {
    if (existsSync(pidPath)) {
      const existingPid = Number(readFileSync(pidPath, "utf8").trim());
      if (isPidAliveFast(existingPid)) return true;
    }
  } catch {}
  if (Date.now() - state.lastHostGuardSpawnAtMs < 1500) {
    return false;
  }

  const cfgPath = hostGuardConfigPath(guardKey);
  const args = [
    "guard-host",
    "--bundle",
    bundleId,
    "--config",
    cfgPath,
    "--pid-file",
    pidPath,
    "--idle-sec",
    "900",
  ];
  if (meta.pid > 0) args.push("--pid", String(meta.pid));
  if (state.hostVirtualArea) {
    const a = state.hostVirtualArea;
    args.push("--vdisplay", `${Math.round(a.x)},${Math.round(a.y)},${Math.round(a.w)},${Math.round(a.h)}`);
  }
  try {
    state.lastHostGuardSpawnAtMs = Date.now();
    const child = spawn(QWIN_BIN, args, {
      stdio: "ignore",
      detached: true,
      windowsHide: true,
    });
    child.unref();
    log(`host-cdp: started quietwin guard-host (pid=${child.pid}) for ${bundleId}`);
    return false; // Newly spawned; caller may await ensureHostGuardReady()
  } catch (e) {
    log(`host-cdp: failed to spawn guard-host: ${e.message}`);
    return false;
  }
}

async function ensureHostGuardReady(extraWids = [], timeoutMs = 450) {
  if (syncHostGuard(extraWids)) return true;
  if (!existsSync(QWIN_BIN)) return false;
  const meta = getHostBrowserMeta();
  const bundleId = meta.bundleId || "com.google.Chrome";
  const guardKey = meta.pid > 0 ? `${bundleId}.${meta.pid}` : bundleId;
  const pidPath = hostGuardPidPath(guardKey);
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      if (existsSync(pidPath)) {
        const p = Number(readFileSync(pidPath, "utf8").trim());
        if (isPidAliveFast(p)) {
          await sleep(40); // Let NSWorkspace + AXObserver finish registering
          return true;
        }
      }
    } catch {}
    await sleep(25);
  }
  return false;
}

function armActionShield(reason = "cdp_action", durationMs = 2200) {
  if (state.attachedMode === "sandbox") {
    const meta = getBrowserMeta();
    writeActionShieldLease({
      durationMs,
      pid: meta.pid || 0,
      bundleId: meta.bundleId || "",
      reason,
    });
    return;
  }
  if (state.attachedMode === "host-cdp" || state.attachedMode === "host-applescript") {
    const meta = getHostBrowserMeta();
    writeActionShieldLease({
      durationMs,
      pid: meta.pid || 0,
      bundleId: meta.bundleId || "com.google.Chrome",
      reason: `host_${reason}`,
    });
    refreshHostVdisplayLease(`shield_${reason}`);
    scheduleHostIdleCleanup();
    syncHostGuard();
  }
}

async function emitPiPBrowserEvent(kind, label, opts = {}) {
  if (state.attachedMode !== "sandbox") return;
  if (!PIP_ENABLED && !CURSOR_ENABLED) return;
  const meta = getBrowserMeta();
  if (!meta.pid) return;
  const isPassive = kind === "inspect" || kind === "status";
  const payload = {
    cmd: "event",
    kind: kind || "click",
    pid: meta.pid,
    app: meta.app,
    title: String(opts.title || "").slice(0, 60),
    label: String(label || "").slice(0, 42),
    virtualDisplay: Boolean(QUIET),
    browser: true,
    source: "browser",
    silentCursor: opts.silentCursor !== undefined ? Boolean(opts.silentCursor) : isPassive,
  };
  if (Array.isArray(opts.relRect) && opts.relRect.length === 4) {
    payload.relRect = opts.relRect;
  }
  if (Array.isArray(opts.relFrom) && opts.relFrom.length === 2) {
    payload.relFrom = opts.relFrom;
  }
  if (opts.chromeOffset && typeof opts.chromeOffset === "object") {
    payload.chromeOffset = opts.chromeOffset;
  }
  if (opts.direction) {
    payload.direction = String(opts.direction);
  }
  if (Number(opts.duration) > 0) {
    payload.duration = Number(opts.duration);
  }
  await sendCursorIpc(payload, { timeoutMs: 120, autoLaunch: true, rootDir: PLUGIN_ROOT });
}

function checkEmergencyStop(toolName) {
  const status = readAbortSentinel();
  if (!status.active) return;
  throw new Error(
    `EMERGENCY_STOP active (${status.reason || "emergency stop sentinel active"}) while running '${toolName}'. Clear via control(action:'resume') or status capsule.`
  );
}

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
  port: null,
  starting: null,
  active: null,
  sessions: new Map(),
  attaching: new Map(),
  attachedMode: "sandbox",
  hostTarget: null,
  explicitSandbox: false,
  agentTabs: new Set(),
  hostOwnedAgentTabs: new Set(),
  expectNewTabUntilMs: 0,
  hostBrowserPid: 0,
  hostBrowserBundleId: "",
  hostVirtualArea: null,
  hostVirtualAreaCheckedAtMs: 0,
  hostIdleTimer: null,
  hostCleaningUp: false,
  inFlightToolCalls: 0,
  hostUserWindowIds: new Set(),
  hostAgentWindowIds: new Set(),
  hostAgentWids: new Set(),
  lastHostGuardSpawnAtMs: 0,
  tabSnapshots: new Map(),
};

function markExpectNewTab(windowMs = 3500) {
  state.expectNewTabUntilMs = Math.max(state.expectNewTabUntilMs, Date.now() + windowMs);
}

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

/** 读 quiet-display 的 state，拿到当前活动浏览器（Chrome 或 Edge）的 CDP 端口。 */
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

function isUsablePageTarget(t) {
  return Boolean(
    t &&
      t.type === "page" &&
      !String(t.url).startsWith("devtools://") &&
      !isInternalModalDialogUrl(t.url)
  );
}

async function dismissBuiltinBrowserDialogs(port = state.port || (QUIET ? quietChromePort() : null)) {
  if (state.attachedMode !== "sandbox") return;
  if (!port) return;
  await dismissPortDialogs(port);
}

/**
 * 探测用户日常运行中的 Chrome / Edge / Brave 是否已开启本地 CDP（chrome://inspect/#remote-debugging
 * 或 --remote-debugging-port），若可用则直接复用同一浏览器实例，彻底避免双开第二个 Chrome。
 */
async function tryAttachAutoHostBrowser() {
  const defaultOrder = ["chrome", "edge", "brave"];
  const pref = normalizeBrowserId(HOST_BROWSER_PREF);
  const order =
    pref && HOST_BROWSERS[pref] && HOST_BROWSERS[pref].kind === "chromium"
      ? [pref, ...defaultOrder.filter((id) => id !== pref)]
      : defaultOrder;
  const quietPort = quietChromePort();
  let pendingApprovalError = null;

  for (const bid of order) {
    const spec = HOST_BROWSERS[bid];
    if (!spec || spec.kind !== "chromium") continue;
    const cdp = await probeHostCdp(spec, httpJson, HOST_BROWSER_PORT);
    if (!cdp || !cdp.wsUrl) continue;
    if (quietPort && Number(cdp.port) === Number(quietPort)) continue;

    log(`host-first: probing everyday ${spec.appName} CDP on port ${cdp.port} (${cdp.source})`);
    let ws = null;
    try {
      ws = connectWs(cdp.wsUrl, { timeoutMs: HOST_WS_TIMEOUT_MS });
      await ws.ready;
    } catch (err) {
      const msg = String((err && err.message) || err);
      log(`host-first: ${spec.appName} CDP attach did not complete (${msg})`);
      if (/403|forbidden/i.test(msg)) {
        pendingApprovalError = new Error(
          `HOST_DEBUG_DENIED: 已检测到日常 ${spec.appName}（端口 ${cdp.port}），但远程调试连接被拒绝（HTTP 403）。请在日常浏览器弹出的「允许远程调试」提示中点击「允许」后重试（连接后本会话全程复用、不再弹窗、绝不双开第二个浏览器）；若确实需要独立沙盒，请显式调用 attach_host_browser(mode:'sandbox')。`
        );
        continue;
      }
      if (cdp.source === "DevToolsActivePort_ws" && /timeout|closed before handshake/i.test(msg)) {
        pendingApprovalError = new Error(
          `HOST_DEBUG_APPROVAL_REQUIRED: 已检测到日常 ${spec.appName} 已开启本地远程调试（端口 ${cdp.port}），正在等待你在日常浏览器窗口中点击「允许远程调试」确认框（等待超时）。请切到日常 ${spec.appName} 点击「允许」后重试（授权后将复用当前浏览器后台标签页，避免双开两个 Chrome）；若确实需要独立沙盒浏览器，请显式调用 attach_host_browser(mode:'sandbox')。`
        );
        continue;
      }
      continue;
    }

    state.port = cdp.port;
    state.proc = null; // 绝不拥有或终止用户的日常浏览器进程
    state.attachedMode = "host-cdp";
    state.hostTarget = {
      browser: bid,
      appName: spec.appName,
      transport: "cdp",
      cdpPort: cdp.port,
      cdpSource: cdp.source,
    };
    await resolveHostProcessMeta(bid, spec);
    try {
      return await finishAttach(ws);
    } catch (err) {
      try {
        ws.close();
      } catch {}
      state.cdp = null;
      state.port = null;
      state.sessions.clear();
      state.agentTabs.clear();
      state.active = null;
      state.attachedMode = "sandbox";
      state.hostTarget = null;
      log(`host-first: finishAttach failed for ${spec.appName}: ${(err && err.message) || err}`);
    }
  }
  if (pendingApprovalError) throw pendingApprovalError;
  return null;
}

/** 检查是否存在非 quiet-display 沙盒的日常 Chromium 浏览器正在运行。 */
async function findRunningEverydayChromium() {
  try {
    const running = await detectRunningHostBrowsers();
    const st = readQuietState();
    const sandboxPid = Number(st?.chromePid || 0);
    return running.filter((b) => {
      if (b.kind !== "chromium") return false;
      const pids = Array.isArray(b.pids) ? b.pids.map(Number) : [];
      if (!pids.length) return true;
      return sandboxPid > 0 ? pids.some((p) => p !== sandboxPid) : true;
    });
  } catch {
    return [];
  }
}

async function confineHostTargetWindow(cdp, targetId, beforeOsWids = null, { allowUserWindow = false } = {}) {
  if (!HOST_AGENT_WINDOW || state.attachedMode !== "host-cdp" || !cdp || !targetId) return null;
  try {
    const winInfo = await cdp.send("Browser.getWindowForTarget", { targetId });
    const windowId = Number(winInfo?.windowId || 0);
    if (!windowId) return null;
    if (!allowUserWindow && state.hostUserWindowIds.has(windowId)) {
      return { windowId, skippedUserWindow: true };
    }
    state.hostAgentWindowIds.add(windowId);
    const area = await ensureHostVirtualArea();
    if (!area) return { windowId, confined: false };
    const targetW = Math.min(VIEWPORT.width, Math.max(800, Math.round(area.w - 48)));
    const targetH = Math.min(VIEWPORT.height, Math.max(600, Math.round(area.h - 48)));
    const left = Math.round(area.x + 24);
    const top = Math.round(area.y + 24);
    try {
      await cdp.send("Browser.setWindowBounds", {
        windowId,
        bounds: { left, top, width: targetW, height: targetH, windowState: "normal" },
      });
    } catch {}
    let newWid = 0;
    if (state.hostBrowserPid > 0 && existsSync(QWIN_BIN)) {
      const attempts = IS_WIN ? 3 : 1;
      for (let a = 0; a < attempts && !newWid; a++) {
        if (a > 0) await sleep(80);
        const detailed = listHostOsWindowsDetailed(state.hostBrowserPid);
        if (beforeOsWids) {
          for (const item of detailed) {
            if (item.layer === 0 && item.w >= 120 && item.h >= 80 && !beforeOsWids.has(item.wid)) {
              newWid = item.wid;
              break;
            }
          }
        }
        if (!newWid) {
          const hit = detailed.find(
            (item) =>
              item.layer === 0 &&
              item.w >= 120 &&
              item.h >= 80 &&
              item.x >= area.x - 40 &&
              item.x <= area.x + area.w &&
              item.y >= area.y - 40 &&
              item.y <= area.y + area.h
          );
          if (hit) newWid = hit.wid;
        }
      }
      if (newWid > 0) {
        state.hostAgentWids.add(newWid);
        try {
          execFileSync(
            QWIN_BIN,
            ["movewid", String(state.hostBrowserPid), String(newWid), String(Math.round(area.x)), String(Math.round(area.y)), String(Math.round(area.w)), String(Math.round(area.h))],
            { timeout: 2500, encoding: "utf8", windowsHide: true }
          );
        } catch {}
        syncHostGuard([newWid]);
      }
    }
    return { windowId, osWid: newWid, confined: true };
  } catch {
    return null;
  }
}

async function createHostAgentTab(cdp, url = "about:blank") {
  let area = null;
  if (HOST_AGENT_WINDOW) {
    area = await ensureHostVirtualArea();
  }
  await ensureHostGuardReady();
  armActionShield("create_agent_window", 3500);
  markExpectNewTab(4000);
  const beforeOsWids = state.hostBrowserPid > 0 ? listHostOsWindowIds(state.hostBrowserPid) : null;
  const createParams =
    HOST_AGENT_WINDOW && area
      ? {
          url,
          left: Math.round(area.x + 24),
          top: Math.round(area.y + 24),
          width: Math.min(VIEWPORT.width, Math.max(800, Math.round(area.w - 48))),
          height: Math.min(VIEWPORT.height, Math.max(600, Math.round(area.h - 48))),
          newWindow: true,
          background: true,
        }
      : { url, background: true };
  const { targetId } = await cdp.send("Target.createTarget", createParams);
  state.agentTabs.add(targetId);
  state.hostOwnedAgentTabs.add(targetId);
  refreshHostVdisplayLease("create_agent_tab");
  scheduleHostIdleCleanup();
  if (HOST_AGENT_WINDOW) {
    await confineHostTargetWindow(cdp, targetId, beforeOsWids);
  }
  armActionShield("create_agent_window_post", 1600);
  return targetId;
}

/** 公共收尾：接好事件、发现 target。日常浏览器复用模式与沙盒模式都走这里。 */
async function finishAttach(ws) {
  const cdp = new CDP(ws);
  state.cdp = cdp;
  state.sessions.clear();
  state.agentTabs.clear();
  state.hostOwnedAgentTabs.clear();
  state.hostUserWindowIds.clear();
  state.hostAgentWindowIds.clear();
  state.hostAgentWids.clear();
  state.active = null;

    cdp.on(async (msg) => {
      if (msg.method === "__closed") {
        clearHostIdleTimer();
        stopHostGuardIfUnused();
        removeVdisplayLease(HOST_VDISPLAY_LEASE_KEY);
        state.cdp = null;
        state.port = null;
        state.sessions.clear();
        state.agentTabs.clear();
        state.hostOwnedAgentTabs.clear();
        state.hostUserWindowIds.clear();
        state.hostAgentWindowIds.clear();
        state.hostAgentWids.clear();
        state.hostVirtualArea = null;
        state.hostVirtualAreaCheckedAtMs = 0;
        state.hostBrowserPid = 0;
        state.hostBrowserBundleId = "";
        state.active = null;
        state.attachedMode = "sandbox";
        state.hostTarget = null;
        if (!IS_WIN) {
          maybeStopIdleVdisplay({ reason: "cdp_closed" }).catch(() => {});
        }
        return;
      }
      if (msg.method === "Target.targetCreated" || msg.method === "Target.targetInfoChanged") {
        const t = msg.params && msg.params.targetInfo;
        if (t && isInternalModalDialogUrl(t.url)) {
          state.sessions.delete(t.targetId);
          state.agentTabs.delete(t.targetId);
          state.hostOwnedAgentTabs.delete(t.targetId);
          if (state.active === t.targetId) state.active = null;
          dismissBuiltinBrowserDialogs().catch(() => {});
          return;
        }
        if (isUsablePageTarget(t)) {
          const isCreated = msg.method === "Target.targetCreated";
          if (state.attachedMode === "host-cdp") {
            const openedByAgent = Boolean(t.openerId && state.agentTabs.has(t.openerId));
            const openedByOwnedAgent = Boolean(t.openerId && state.hostOwnedAgentTabs.has(t.openerId));
            const hasForeignOpener = Boolean(t.openerId && !state.agentTabs.has(t.openerId));
            const shouldClaimNewTab =
              isCreated &&
              (openedByAgent || (!hasForeignOpener && Date.now() <= state.expectNewTabUntilMs));
            if (shouldClaimNewTab) {
              state.agentTabs.add(t.targetId);
              if (openedByOwnedAgent || (!hasForeignOpener && Date.now() <= state.expectNewTabUntilMs)) {
                state.hostOwnedAgentTabs.add(t.targetId);
              }
              armActionShield("new_agent_tab", 2000);
              await attach(t.targetId, true);
              if (HOST_AGENT_WINDOW) {
                confineHostTargetWindow(cdp, t.targetId).catch(() => {});
              }
            } else if (state.agentTabs.has(t.targetId)) {
              await attach(t.targetId, false);
            }
          } else {
            await attach(t.targetId, isCreated);
          }
        }
        return;
      }
      if (msg.method === "Target.targetDestroyed") {
        const id = msg.params && msg.params.targetId;
        if (id) {
          state.sessions.delete(id);
          state.agentTabs.delete(id);
          state.hostOwnedAgentTabs.delete(id);
          state.tabSnapshots.delete(id);
          if (state.active === id) state.active = null;
        }
        return;
      }
      if (msg.method === "Page.javascriptDialogOpening" && msg.sessionId) {
        try {
          await cdp.send("Page.handleJavaScriptDialog", { accept: true }, msg.sessionId);
        } catch {}
      }
      if (msg.method === "Page.frameNavigated" && msg.sessionId && !msg.params?.frame?.parentId) {
        // Re-assert background tab focus/lifecycle after main-frame navigation/redirect
        cdp.send("Emulation.setFocusEmulationEnabled", { enabled: true }, msg.sessionId).catch(() => {});
        cdp.send("Page.setWebLifecycleState", { state: "active" }, msg.sessionId).catch(() => {});
      }
    });

    await cdp.send("Target.setDiscoverTargets", { discover: true });

    const { targetInfos } = await cdp.send("Target.getTargets");
    dismissBuiltinBrowserDialogs().catch(() => {});
    const pages = (targetInfos || []).filter(isUsablePageTarget);
    if (state.attachedMode === "host-cdp") {
      // 记录用户已有 Chrome 窗口 ID，确保离屏隔离只针对 Agent 专属窗口与弹窗，绝不移动用户自己的主屏窗口。
      for (const t of pages) {
        try {
          const wInfo = await cdp.send("Browser.getWindowForTarget", { targetId: t.targetId });
          if (wInfo && Number(wInfo.windowId) > 0) {
            state.hostUserWindowIds.add(Number(wInfo.windowId));
          }
        } catch {}
      }
      await ensureHostGuardReady();
      // 复用日常浏览器时采用懒附着与专属离屏窗口策略：绝不惊动或篡改用户已打开的个人标签页。
      // 用户可通过 tabs(list) 查看全部标签，并通过 tabs(switch) 或 attach_host_browser(url_match) 显式选中。
      log(
        `attached to everyday host browser (${state.hostTarget?.appName || "Chromium"}, pid=${state.hostBrowserPid}, ${pages.length} existing tabs in ${state.hostUserWindowIds.size} user window(s) untouched)`
      );
      return cdp;
    }

    for (const t of pages) await attach(t.targetId, false);
    if (pages[0]) state.active = pages[0].targetId;

    if (!state.active) {
      const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank", background: true });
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
    // 1. 默认 host-first 模式：优先复用用户正在运行的日常 Chrome/Edge/Brave，绝不无故双开第二个浏览器实例。
    const preferHost =
      !state.explicitSandbox &&
      (BROWSER_MODE === "host-first" || BROWSER_MODE === "host" || BROWSER_MODE === "auto");
    if (preferHost) {
      const hostCdp = await tryAttachAutoHostBrowser();
      if (hostCdp) return hostCdp;
      if (BROWSER_MODE === "host") {
        throw new Error(
          `HOST_DEBUG_SETUP_REQUIRED: 未检测到已开启本地远程调试的日常浏览器。${HOST_DEBUG_HINT}`
        );
      }
      // 防双开保护：若用户日常 Chrome/Edge/Brave 已在运行但未开启远程调试，且尚未有已存活的沙盒浏览器，
      // 不静默再启动第二个 Chrome，而是引导开启 1 键远程调试或显式切入 sandbox。
      const existingQuietPort = QUIET ? quietChromePort() : null;
      const existingQuietAlive = existingQuietPort ? await portAlive(existingQuietPort) : false;
      if (!existingQuietAlive) {
        const everydayRunning = await findRunningEverydayChromium();
        if (everydayRunning.length > 0) {
          const names = everydayRunning.map((b) => b.appName).join(" / ");
          throw new Error(
            `HOST_DEBUG_SETUP_REQUIRED: 检测到你的日常浏览器（${names}）已在运行但未开启本地远程调试。为避免重复打开两个浏览器窗口，${HOST_DEBUG_HINT}`
          );
        }
      }
      log("host-first: no everyday Chromium running with CDP, falling back to quiet sandbox");
    }

    state.attachedMode = "sandbox";
    state.hostTarget = null;

    // 2. 沙盒静默模式：挂在 quietchrome 已经建好的虚拟屏 Chrome/Edge 上。
    // 只负责拿到 wsUrl，后面的 handler / target 发现走同一条公共路径。
    if (QUIET) {
      let qp = quietChromePort();
      if (qp && !(await portAlive(qp))) qp = null;
      if (!qp) {
        log("quiet mode: no live quietchrome, launching one via quiet-display-mcp");
        await new Promise((resolve) => {
          const ch = spawn(process.execPath, [join(HOME_MCP, "quiet-display-mcp.mjs"), "start"], {
            stdio: "ignore",
            windowsHide: true,
          });
          let settled = false;
          let timer = null;
          const finish = () => {
            if (settled) return;
            settled = true;
            if (timer) clearTimeout(timer);
            resolve();
          };
          // 静默启动最多等 25 秒，超时就终止子进程并继续走降级路径，避免整个会话挂死。
          timer = setTimeout(() => {
            terminateProcess(ch.pid, 0).finally(finish);
          }, 25000);
          ch.on("exit", finish);
          ch.on("error", finish);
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
      const browserBin = resolveBrowserInfo().bin;
      if (!existsSync(browserBin)) throw new Error(`Browser not found at ${browserBin}`);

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
          "--disable-features=Translate,MediaRouter,OptimizationHints,CalculateNativeWinOcclusion,msImplicitSignIn,msEdgeSync,msFre,EdgeFre,SyncPromoAfterSigninIntercept",
          "--disable-sync",
          "--no-service-autorun",
          "--disable-blink-features=AutomationControlled",
          `--window-size=${VIEWPORT.width},${VIEWPORT.height}`,
          ...(PROXY ? [`--proxy-server=${PROXY}`] : []),
          "about:blank",
        ];

        state.proc = spawn(browserBin, args, { stdio: "ignore", windowsHide: true });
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
          await terminateProcess(state.proc.pid, 0);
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

    state.port = port;
    const ws = connectWs(wsUrl);
    await ws.ready;
    return finishAttach(ws);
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
      if (state.attachedMode === "sandbox") {
        try {
          await cdp.send(
            "Emulation.setDeviceMetricsOverride",
            { width: VIEWPORT.width, height: VIEWPORT.height, deviceScaleFactor: 1, mobile: false },
            sessionId,
          );
        } catch {}
      }
      // Keep background tabs (e.g. Cmd/Ctrl+Click NEW_BACKGROUND_TAB) active for DOM/Vue/JS
      // without ever calling Page.bringToFront or Target.activateTarget.
      try {
        await cdp.send("Emulation.setFocusEmulationEnabled", { enabled: true }, sessionId);
      } catch {}
      try {
        await cdp.send("Page.setWebLifecycleState", { state: "active" }, sessionId);
      } catch {}
      if (makeActive || (state.attachedMode === "sandbox" && !state.active)) state.active = targetId;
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
    if ((targetInfos || []).some((t) => isInternalModalDialogUrl(t?.url))) {
      dismissBuiltinBrowserDialogs().catch(() => {});
    }
    const live = (targetInfos || []).filter(isUsablePageTarget);
    const liveIds = new Set(live.map((t) => t.targetId));
    for (const [targetId] of state.sessions) {
      if (!liveIds.has(targetId)) state.sessions.delete(targetId);
    }
    for (const targetId of [...state.agentTabs]) {
      if (!liveIds.has(targetId)) state.agentTabs.delete(targetId);
    }
    if (state.attachedMode === "host-cdp") {
      // 复用日常浏览器时只恢复 AI 自己创建或显式选中的标签页，绝不抢占用户正在浏览的个人标签页。
      for (const t of live) {
        if (!state.agentTabs.has(t.targetId)) continue;
        const sid = await attach(t.targetId, true);
        if (sid) return sid;
      }
      const targetId = await createHostAgentTab(cdp, "about:blank");
      const s = await attach(targetId, true);
      if (!s) throw new Error("could not open a background tab in host browser");
      return s;
    }
    for (const t of live) {
      const sid = await attach(t.targetId, false);
      if (sid) {
        state.active = t.targetId;
        return sid;
      }
    }
  } catch {}

  if (state.attachedMode === "sandbox") {
    for (const [targetId] of state.sessions) {
      state.active = targetId;
      return state.sessions.get(targetId);
    }
  }
  markExpectNewTab(3000);
  const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank", background: true });
  state.agentTabs.add(targetId);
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

  // Dual-channel auto detection: semantic DOM vs visual canvas/video/SVG-dominated surface
  let canvasRatio = 0;
  try {
    const vw = Math.max(1, window.innerWidth || 1280);
    const vh = Math.max(1, window.innerHeight || 800);
    const vpArea = vw * vh;
    for (const el of document.querySelectorAll("canvas,video,svg,iframe")) {
      const r = el.getBoundingClientRect();
      if (r.width < 120 || r.height < 90) continue;
      const ratio = (r.width * r.height) / vpArea;
      if (ratio > canvasRatio) canvasRatio = ratio;
    }
  } catch (e) {}
  const channel = elements.length < 4 && canvasRatio >= 0.28 ? "visual_canvas" : "semantic_dom";

  return {
    url: location.href,
    title: document.title,
    frames: docs.length - 1,
    channel: channel,
    canvasRatio: Math.round(canvasRatio * 100) / 100,
    headings: headings,
    elements: elements,
    text: text,
  };
}

function pageWaitSettled(quietMs, initialIdleMs, maxWaitMs) {
  /* Event-driven MutationObserver DOM settle detector with strict timeout (NO-HANG, no rAF). */
  const qMs = Math.max(25, Number(quietMs) || 60);
  const idleMs = Math.max(30, Number(initialIdleMs) || 85);
  const capMs = Math.max(qMs + 20, Number(maxWaitMs) || 550);
  const startUrl = location.href;
  const startAt = Date.now();
  return new Promise((resolve) => {
    let settled = false;
    let mutated = false;
    let mutations = 0;
    let quietTimer = null;
    let idleTimer = null;
    let capTimer = null;
    let obs = null;
    const finish = (reason) => {
      if (settled) return;
      settled = true;
      try { if (obs) obs.disconnect(); } catch (e) {}
      if (quietTimer) clearTimeout(quietTimer);
      if (idleTimer) clearTimeout(idleTimer);
      if (capTimer) clearTimeout(capTimer);
      resolve({
        settled: true,
        reason,
        mutated,
        mutations,
        urlChanged: location.href !== startUrl,
        elapsedMs: Date.now() - startAt,
      });
    };
    const root = document.documentElement || document.body || document;
    try {
      obs = new MutationObserver((list) => {
        mutated = true;
        mutations += list.length;
        if (idleTimer) { clearTimeout(idleTimer); idleTimer = null; }
        if (quietTimer) clearTimeout(quietTimer);
        quietTimer = setTimeout(() => finish("mutated_settled"), qMs);
      });
      obs.observe(root, { childList: true, subtree: true, attributes: true, characterData: true });
    } catch (e) {
      return finish("observer_unavailable");
    }
    idleTimer = setTimeout(() => {
      if (!mutated) finish("idle_no_mutation");
    }, idleMs);
    capTimer = setTimeout(() => finish("max_wait_cap"), capMs);
  });
}

function pageCompactSnapshot(limit) {
  /* Fast compact semantic snapshot + dual-channel detector for zero-round-trip Action-with-Delta. */
  const cap = Number(limit) > 0 ? Number(limit) : 180;
  const SEL =
    'a[href],button,input,select,textarea,summary,[role="button"],[role="link"],[role="textbox"],[role="checkbox"],[role="radio"],[role="tab"],[role="combobox"],[role="switch"],[role="menuitem"],[contenteditable=""],[contenteditable="true"],[onclick]';
  const docs = [document];
  for (const f of document.querySelectorAll("iframe,frame")) {
    try { if (f.contentDocument) docs.push(f.contentDocument); } catch (e) {}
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
    if (!t) {
      t = clean(
        el.getAttribute("aria-label") ||
          el.getAttribute("placeholder") ||
          el.getAttribute("title") ||
          el.getAttribute("alt") ||
          el.value ||
          ""
      );
    }
    if (!t) t = clean(el.getAttribute("name") || el.id || "");
    return t.slice(0, 72);
  };

  for (const doc of docs) {
    for (const el of doc.querySelectorAll("[data-pi-ref]")) el.removeAttribute("data-pi-ref");
  }

  const items = [];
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
      const lbl = labelOf(el);
      const parts = ["@" + ref, type ? tag + "[" + type + "]" : tag];
      if (lbl) parts.push('"' + lbl + '"');
      let stateSig = "";
      if ((tag === "input" || tag === "textarea") && el.value) {
        const v = clean(el.value).slice(0, 40);
        parts.push('value="' + v + '"');
        stateSig += "|v:" + v;
      }
      if (tag === "select") {
        const o = el.options[el.selectedIndex];
        if (o) {
          const sv = clean(o.text).slice(0, 40);
          parts.push('selected="' + sv + '"');
          stateSig += "|s:" + sv;
        }
      }
      if (el.getAttribute("aria-expanded")) {
        const ex = el.getAttribute("aria-expanded");
        parts.push("expanded=" + ex);
        stateSig += "|ex:" + ex;
      }
      if (el.checked === true) {
        parts.push("[checked]");
        stateSig += "|chk:1";
      }
      if (el.disabled || el.getAttribute("aria-disabled") === "true") {
        parts.push("[disabled]");
        stateSig += "|dis:1";
      }
      const hrefRaw = tag === "a" ? String(el.getAttribute("href") || "").slice(0, 64) : "";
      const idOrName = String(el.id || el.getAttribute("name") || "").slice(0, 32);
      const sig = `${tag}:${type}:${idOrName}:${hrefRaw || lbl.slice(0, 40)}`;
      items.push({ ref: "@" + ref, sig, stateSig, line: parts.join(" ") });
      if (items.length >= cap) {
        full = true;
        break;
      }
    }
  }

  let canvasRatio = 0;
  try {
    const vw = Math.max(1, window.innerWidth || 1280);
    const vh = Math.max(1, window.innerHeight || 800);
    const vpArea = vw * vh;
    for (const el of document.querySelectorAll("canvas,video,svg,iframe")) {
      const r = el.getBoundingClientRect();
      if (r.width < 120 || r.height < 90) continue;
      const ratio = (r.width * r.height) / vpArea;
      if (ratio > canvasRatio) canvasRatio = ratio;
    }
  } catch (e) {}
  const channel = items.length < 4 && canvasRatio >= 0.28 ? "visual_canvas" : "semantic_dom";

  return {
    url: location.href,
    title: document.title || "",
    readyState: document.readyState || "",
    channel,
    canvasRatio: Math.round(canvasRatio * 100) / 100,
    total: items.length,
    items,
  };
}

function pageWaitCondition(selector, textNeedle, absent, timeoutMs) {
  /* Event-driven MutationObserver wait for CSS selector or text to appear/disappear (NO-HANG). */
  const maxMs = Math.max(100, Math.min(60000, Number(timeoutMs) || 5000));
  const wantAbsent = Boolean(absent);
  const needle = String(textNeedle || "").trim().toLowerCase();
  const sel = String(selector || "").trim();
  const startAt = Date.now();

  const matchesNow = () => {
    let ok = false;
    if (sel) {
      try {
        const el = document.querySelector(sel);
        if (el) {
          const r = el.getBoundingClientRect();
          const s = getComputedStyle(el);
          ok = r.width > 0 && r.height > 0 && s.display !== "none" && s.visibility !== "hidden";
          if (ok && needle) {
            ok = String(el.innerText || el.textContent || "").toLowerCase().includes(needle);
          }
        }
      } catch (e) { ok = false; }
    } else if (needle) {
      const bodyTxt = String((document.body && document.body.innerText) || "").toLowerCase();
      ok = bodyTxt.includes(needle);
    }
    return wantAbsent ? !ok : ok;
  };

  if (matchesNow()) {
    return Promise.resolve({ ok: true, matched: true, elapsedMs: 0 });
  }

  return new Promise((resolve) => {
    let done = false;
    let obs = null;
    let pollTimer = null;
    let capTimer = null;
    const finish = (matched) => {
      if (done) return;
      done = true;
      try { if (obs) obs.disconnect(); } catch (e) {}
      if (pollTimer) clearInterval(pollTimer);
      if (capTimer) clearTimeout(capTimer);
      resolve({ ok: matched, matched, elapsedMs: Date.now() - startAt });
    };
    const check = () => { if (matchesNow()) finish(true); };
    try {
      const root = document.documentElement || document.body || document;
      obs = new MutationObserver(check);
      obs.observe(root, { childList: true, subtree: true, attributes: true, characterData: true });
    } catch (e) {}
    pollTimer = setInterval(check, 60);
    capTimer = setTimeout(() => finish(matchesNow()), maxMs);
  });
}

function pageCheckCondition(selector, textNeedle) {
  const sel = String(selector || "").trim();
  const needle = String(textNeedle || "").trim().toLowerCase();
  if (sel) {
    try {
      const el = document.querySelector(sel);
      if (!el) return { matched: false };
      const r = el.getBoundingClientRect();
      const s = getComputedStyle(el);
      const vis = r.width > 0 && r.height > 0 && s.display !== "none" && s.visibility !== "hidden";
      if (!vis) return { matched: false };
      if (needle) {
        return { matched: String(el.innerText || el.textContent || "").toLowerCase().includes(needle) };
      }
      return { matched: true };
    } catch (e) { return { matched: false }; }
  }
  if (needle) {
    const bodyTxt = String((document.body && document.body.innerText) || "").toLowerCase();
    return { matched: bodyTxt.includes(needle) };
  }
  return { matched: false };
}

function pageFindElementRef(textNeedle, selector, roleFilter, inputOnly) {
  /* Zero-snapshot inline element lookup for macro batch ops (find_click / find_type). */
  const docs = [document];
  for (const f of document.querySelectorAll("iframe,frame")) {
    try { if (f.contentDocument) docs.push(f.contentDocument); } catch (e) {}
  }
  const isVisible = (el) => {
    const r = el.getBoundingClientRect();
    if (r.width < 2 || r.height < 2) return false;
    const s = getComputedStyle(el);
    return !(s.visibility === "hidden" || s.display === "none" || Number(s.opacity) === 0);
  };
  const sel = String(selector || "").trim();
  const needle = String(textNeedle || "").trim().toLowerCase();
  const wantRole = String(roleFilter || "").trim().toLowerCase();

  let chosen = null;
  if (sel) {
    for (const doc of docs) {
      try {
        const list = Array.from(doc.querySelectorAll(sel)).filter(isVisible);
        if (list.length) {
          if (needle) {
            chosen = list.find((el) => String(el.innerText || el.getAttribute("aria-label") || el.getAttribute("placeholder") || el.value || "").toLowerCase().includes(needle)) || null;
          } else {
            chosen = list[0];
          }
          if (chosen) break;
        }
      } catch (e) {}
    }
  }
  if (!chosen && needle) {
    const querySel = inputOnly
      ? 'input:not([type="hidden"]),textarea,select,[contenteditable=""],[contenteditable="true"],[role="textbox"],[role="combobox"]'
      : 'a[href],button,input:not([type="hidden"]),select,textarea,summary,[role="button"],[role="link"],[role="textbox"],[role="checkbox"],[role="radio"],[role="tab"],[role="combobox"],[role="switch"],[role="menuitem"],[contenteditable=""],[contenteditable="true"],[onclick]';
    let bestScore = -1;
    for (const doc of docs) {
      for (const el of doc.querySelectorAll(querySel)) {
        if (!isVisible(el)) continue;
        const tag = (el.tagName || "").toLowerCase();
        const r = String(el.getAttribute("role") || "").toLowerCase();
        if (wantRole && tag !== wantRole && r !== wantRole) continue;
        const txt = String(
          el.innerText ||
            el.getAttribute("aria-label") ||
            el.getAttribute("placeholder") ||
            el.getAttribute("title") ||
            el.getAttribute("name") ||
            ""
        ).replace(/\s+/g, " ").trim().toLowerCase();
        if (!txt || !txt.includes(needle)) continue;
        let score = txt === needle ? 100 : Math.max(1, 60 - Math.min(50, txt.length - needle.length));
        if (!inputOnly) {
          const inpType = tag === "input" ? String(el.getAttribute("type") || "text").toLowerCase() : "";
          const isTextInput = tag === "textarea" || (tag === "input" && !["submit", "button", "reset", "checkbox", "radio"].includes(inpType));
          const isClickAction = tag === "button" || tag === "a" || r === "button" || r === "link" || r === "tab" || r === "menuitem" || (tag === "input" && ["submit", "button"].includes(inpType));
          if (isClickAction) score += 25;
          else if (isTextInput) score -= 25;
        }
        if (score > bestScore) {
          bestScore = score;
          chosen = el;
        }
      }
    }
  }
  if (!chosen) {
    return { ok: false, error: `find element matched 0 targets (selector='${sel}', text='${textNeedle || ""}')` };
  }
  const ref = "m" + Math.floor(Math.random() * 900000 + 100000);
  chosen.setAttribute("data-pi-ref", ref);
  return {
    ok: true,
    ref: "@" + ref,
    tag: (chosen.tagName || "").toLowerCase(),
    label: String(chosen.innerText || chosen.getAttribute("aria-label") || chosen.getAttribute("placeholder") || "").replace(/\s+/g, " ").trim().slice(0, 60),
  };
}

function pageResolveTarget(ref, rawX, rawY) {
  /* Self-contained inside page: resolves @ref / CSS selector or raw viewport (x,y),
     scrolls into view, samples 5 hit-test points to dodge sticky overlays, and returns geometry + chromeOffset. */
  const vw = Math.max(1, window.innerWidth || 1280);
  const vh = Math.max(1, window.innerHeight || 800);
  const outerW = Math.max(vw, window.outerWidth || vw);
  const outerH = Math.max(vh, window.outerHeight || vh);
  const leftOff = Math.max(0, Math.round((outerW - vw) / 2));
  const topOff = Math.max(0, Math.round(outerH - vh - leftOff));

  const buildRel = (rx, ry, rw, rh) => {
    const winW = Math.max(1, outerW);
    const winH = Math.max(1, outerH);
    return [
      Math.max(0, Math.min(0.98, (leftOff + rx) / winW)),
      Math.max(0, Math.min(0.98, (topOff + ry) / winH)),
      Math.max(0.015, Math.min(1, rw / winW)),
      Math.max(0.015, Math.min(1, rh / winH)),
    ];
  };

  const isNewTabAnchor = (a) => {
    if (!a || !a.getAttribute) return false;
    const href = String(a.getAttribute("href") || "").trim();
    if (!href || href.startsWith("#") || /^javascript:/i.test(href)) return false;
    const tgt = String(a.getAttribute("target") || "").trim().toLowerCase();
    return Boolean(tgt && tgt !== "_self" && tgt !== "_parent" && tgt !== "_top");
  };

  const findCardPrimaryNewTabAnchor = (node) => {
    if (!node || !node.closest) return null;
    // Never redirect clicks aimed at explicit buttons/inputs/controls (e.g. "立即沟通", "收藏")
    if (
      node.closest(
        'button,input,textarea,select,label,[role="button"],[role="checkbox"],[role="radio"],[role="switch"],[role="tab"],[role="menuitem"]'
      )
    ) {
      return null;
    }
    let cur = node;
    for (let depth = 0; depth <= 4 && cur && cur.nodeType === 1; depth++, cur = cur.parentElement) {
      const tag = (cur.tagName || "").toLowerCase();
      if (tag === "body" || tag === "html" || tag === "main" || tag === "ul" || tag === "ol" || tag === "tbody") break;
      const cr = cur.getBoundingClientRect ? cur.getBoundingClientRect() : null;
      if (cr && cr.height > 460) break;
      const preferredList = Array.from(
        cur.querySelectorAll('a.job-name[href][target="_blank"], a[href*="/job_detail/"][target="_blank"]')
      ).filter((a) => {
        if (!isNewTabAnchor(a)) return false;
        const ar = a.getBoundingClientRect();
        return ar.width > 2 && ar.height > 2;
      });
      if (preferredList.length > 0) {
        const uniqPref = new Set(preferredList.map((a) => a.href || a.getAttribute("href") || ""));
        if (uniqPref.size === 1) return preferredList[0];
        break; // Reached a multi-card wrapper
      }
      const anchors = Array.from(cur.querySelectorAll('a[href][target="_blank"]')).filter((a) => {
        if (!isNewTabAnchor(a)) return false;
        const ar = a.getBoundingClientRect();
        return ar.width > 2 && ar.height > 2;
      });
      if (anchors.length > 0) {
        const uniqueHrefs = new Set(anchors.map((a) => a.href || a.getAttribute("href") || ""));
        if (uniqueHrefs.size === 1) return anchors[0];
      }
    }
    return null;
  };

  if (!ref && rawX != null && rawY != null) {
    let cx = Math.max(1, Math.min(vw - 1, Number(rawX)));
    let cy = Math.max(1, Math.min(vh - 1, Number(rawY)));
    let opensNewTab = false;
    let redirectedToAnchor = false;
    let href = "";
    try {
      const hitEl = document.elementFromPoint(cx, cy);
      if (hitEl) {
        const ownA = hitEl.closest ? hitEl.closest("a[href]") : null;
        if (ownA) {
          opensNewTab = isNewTabAnchor(ownA);
          href = ownA.href || ownA.getAttribute("href") || "";
        } else {
          const primaryA = findCardPrimaryNewTabAnchor(hitEl);
          if (primaryA) {
            const pr = primaryA.getBoundingClientRect();
            const px = Math.max(1, Math.min(vw - 1, pr.left + pr.width * 0.5));
            const py = Math.max(1, Math.min(vh - 1, pr.top + pr.height * 0.5));
            cx = px;
            cy = py;
            opensNewTab = true;
            redirectedToAnchor = true;
            href = primaryA.href || primaryA.getAttribute("href") || "";
          }
        }
      }
    } catch (e) {}
    return {
      ok: true,
      x: cx,
      y: cy,
      occluded: false,
      opensNewTab,
      redirectedToAnchor,
      href,
      tag: "point",
      label: `(${Math.round(cx)},${Math.round(cy)})`,
      title: document.title || "",
      relRect: buildRel(cx - 12, cy - 12, 24, 24),
      chromeOffset: { left: leftOff, top: topOff, viewportW: vw, viewportH: vh, rectX: cx - 12, rectY: cy - 12, rectW: 24, rectH: 24 },
    };
  }

  const docs = [document];
  const frames = [null];
  for (const f of document.querySelectorAll("iframe,frame")) {
    try {
      if (f.contentDocument) {
        docs.push(f.contentDocument);
        frames.push(f);
      }
    } catch (e) {}
  }

  let el = null;
  let ownerFrame = null;
  let ownerDoc = document;
  if (ref && /^[em]\d+$/.test(ref)) {
    for (let i = 0; i < docs.length; i++) {
      el = docs[i].querySelector('[data-pi-ref="' + ref + '"]');
      if (el) {
        ownerDoc = docs[i];
        ownerFrame = frames[i];
        break;
      }
    }
  }
  if (!el && ref) {
    for (let i = 0; i < docs.length; i++) {
      try {
        el = docs[i].querySelector(ref);
        if (el) {
          ownerDoc = docs[i];
          ownerFrame = frames[i];
          break;
        }
      } catch (e) {}
    }
  }
  if (!el) return { ok: false, reason: "not_found", error: "ref " + ref + " not found - take a new snapshot" };

  let opensNewTab = false;
  let redirectedToAnchor = false;
  let href = "";
  try {
    const ownA = el.closest ? el.closest("a[href]") : null;
    if (ownA) {
      opensNewTab = isNewTabAnchor(ownA);
      href = ownA.href || ownA.getAttribute("href") || "";
    } else {
      const primaryA = findCardPrimaryNewTabAnchor(el);
      if (primaryA) {
        el = primaryA;
        opensNewTab = true;
        redirectedToAnchor = true;
        href = primaryA.href || primaryA.getAttribute("href") || "";
      }
    }
  } catch (e) {}

  try {
    el.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
  } catch (e) {
    try { el.scrollIntoView({ block: "center", inline: "center" }); } catch (e2) {}
  }

  const r = el.getBoundingClientRect();
  if (r.width <= 0 || r.height <= 0) {
    return {
      ok: false,
      reason: "zero_rect",
      tag: (el.tagName || "").toLowerCase(),
      label: String(el.innerText || el.getAttribute("aria-label") || el.value || "").trim().slice(0, 60),
      title: document.title || "",
    };
  }

  let ox = 0;
  let oy = 0;
  if (ownerFrame) {
    const fr = ownerFrame.getBoundingClientRect();
    ox = fr.left;
    oy = fr.top;
  }

  const candidates = [
    [r.left + r.width * 0.5, r.top + r.height * 0.5],
    [r.left + r.width * 0.25, r.top + r.height * 0.5],
    [r.left + r.width * 0.75, r.top + r.height * 0.5],
    [r.left + r.width * 0.5, r.top + r.height * 0.25],
    [r.left + r.width * 0.5, r.top + r.height * 0.75],
  ];

  let hitX = r.left + r.width * 0.5;
  let hitY = r.top + r.height * 0.5;
  let occluded = true;
  const docW = (ownerDoc.defaultView && ownerDoc.defaultView.innerWidth) || vw;
  const docH = (ownerDoc.defaultView && ownerDoc.defaultView.innerHeight) || vh;

  for (const [cx, cy] of candidates) {
    if (cx < 0 || cy < 0 || cx > docW || cy > docH) continue;
    const hit = ownerDoc.elementFromPoint(cx, cy);
    if (!hit || el === hit || el.contains(hit) || hit.contains(el)) {
      hitX = cx;
      hitY = cy;
      occluded = false;
      break;
    }
  }

  const gx = hitX + ox;
  const gy = hitY + oy;
  const grx = r.left + ox;
  const gry = r.top + oy;
  return {
    ok: true,
    x: gx,
    y: gy,
    occluded,
    opensNewTab,
    redirectedToAnchor,
    href,
    tag: (el.tagName || "").toLowerCase(),
    label: String(el.innerText || el.getAttribute("aria-label") || el.value || "").trim().slice(0, 60),
    title: document.title || "",
    relRect: buildRel(grx, gry, r.width, r.height),
    chromeOffset: { left: leftOff, top: topOff, viewportW: vw, viewportH: vh, rectX: grx, rectY: gry, rectW: r.width, rectH: r.height },
  };
}

function pageClick(ref, preferBackground, isWinPlatform) {
  /* JS fallback click: dispatches full pointer + mouse + click sequence for hidden/occluded elements. */
  const docs = [document];
  for (const f of document.querySelectorAll("iframe,frame")) {
    try {
      if (f.contentDocument) docs.push(f.contentDocument);
    } catch (e) {}
  }
  let el = null;
  if (/^[em]\d+$/.test(ref)) {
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
  try { el.scrollIntoView({ block: "center", inline: "center", behavior: "instant" }); } catch (e) {}
  try { el.focus(); } catch (e) {}
  const win = el.ownerDocument.defaultView || window;
  const r = el.getBoundingClientRect();
  const anchor = el.closest ? el.closest("a[href]") : null;
  const tgt = anchor ? String(anchor.getAttribute("target") || "").trim().toLowerCase() : "";
  const useBgMod = Boolean(
    preferBackground && anchor && tgt && tgt !== "_self" && tgt !== "_parent" && tgt !== "_top"
  );
  const evInit = {
    bubbles: true,
    cancelable: true,
    view: win,
    clientX: r.left + r.width / 2,
    clientY: r.top + r.height / 2,
    button: 0,
    buttons: 1,
    metaKey: useBgMod && !isWinPlatform,
    ctrlKey: useBgMod && Boolean(isWinPlatform),
  };
  for (const t of ["pointerdown", "mousedown", "pointerup", "mouseup"]) {
    try { el.dispatchEvent(new win.MouseEvent(t, evInit)); } catch (e) {}
  }
  if (useBgMod) {
    el.dispatchEvent(new win.MouseEvent("click", evInit));
  } else if (typeof el.click === "function") {
    el.click();
  } else {
    el.dispatchEvent(new win.MouseEvent("click", evInit));
  }
  return {
    ok: true,
    method: "js_fallback",
    backgroundTabOpen: useBgMod,
    tag: (el.tagName || "").toLowerCase(),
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
  if (/^[em]\d+$/.test(ref)) {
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

function pageScrollProbe(cx, cy) {
  /* Finds the nearest scrollable container under (cx, cy) and reads its scroll offsets. */
  const vw = Math.max(1, window.innerWidth || 1280);
  const vh = Math.max(1, window.innerHeight || 800);
  const px = cx != null ? Math.max(1, Math.min(vw - 1, Number(cx))) : Math.floor(vw * 0.5);
  const py = cy != null ? Math.max(1, Math.min(vh - 1, Number(cy))) : Math.floor(vh * 0.5);
  const outerW = Math.max(vw, window.outerWidth || vw);
  const outerH = Math.max(vh, window.outerHeight || vh);
  const leftOff = Math.max(0, Math.round((outerW - vw) / 2));
  const topOff = Math.max(0, Math.round(outerH - vh - leftOff));

  let el = document.elementFromPoint(px, py);
  let target = null;
  while (el && el !== document.body && el !== document.documentElement) {
    const st = getComputedStyle(el);
    const canY = (st.overflowY === "auto" || st.overflowY === "scroll" || st.overflowY === "overlay") && el.scrollHeight > el.clientHeight + 2;
    const canX = (st.overflowX === "auto" || st.overflowX === "scroll" || st.overflowX === "overlay") && el.scrollWidth > el.clientWidth + 2;
    if (canY || canX) {
      target = el;
      break;
    }
    el = el.parentElement;
  }
  const se = target || document.scrollingElement || document.documentElement || document.body;
  return {
    x: px,
    y: py,
    vw,
    vh,
    scrollTop: Math.round(se ? se.scrollTop : window.scrollY),
    scrollLeft: Math.round(se ? se.scrollLeft : window.scrollX),
    nested: Boolean(target),
    title: document.title || "",
    relRect: [
      Math.max(0, Math.min(0.96, (leftOff + px - 14) / Math.max(1, outerW))),
      Math.max(0, Math.min(0.96, (topOff + py - 14) / Math.max(1, outerH))),
      0.03,
      0.03,
    ],
    chromeOffset: { left: leftOff, top: topOff, viewportW: vw, viewportH: vh, rectX: px - 14, rectY: py - 14, rectW: 28, rectH: 28 },
  };
}

function pageScroll(direction, deltaX, deltaY, cx, cy) {
  /* Container-aware DOM scroll fallback when CDP mouseWheel was intercepted or top/bottom jump requested. */
  const vw = Math.max(1, window.innerWidth || 1280);
  const vh = Math.max(1, window.innerHeight || 800);
  const px = cx != null ? Math.max(1, Math.min(vw - 1, Number(cx))) : Math.floor(vw * 0.5);
  const py = cy != null ? Math.max(1, Math.min(vh - 1, Number(cy))) : Math.floor(vh * 0.5);

  let el = document.elementFromPoint(px, py);
  let target = null;
  while (el && el !== document.body && el !== document.documentElement) {
    const st = getComputedStyle(el);
    const canY = (st.overflowY === "auto" || st.overflowY === "scroll" || st.overflowY === "overlay") && el.scrollHeight > el.clientHeight + 2;
    const canX = (st.overflowX === "auto" || st.overflowX === "scroll" || st.overflowX === "overlay") && el.scrollWidth > el.clientWidth + 2;
    if (canY || canX) {
      target = el;
      break;
    }
    el = el.parentElement;
  }

  if (target) {
    if (direction === "top") target.scrollTo({ top: 0, behavior: "instant" });
    else if (direction === "bottom") target.scrollTo({ top: target.scrollHeight, behavior: "instant" });
    else target.scrollBy({ left: deltaX, top: deltaY, behavior: "instant" });
    return { ok: true, nested: true, scrollTop: Math.round(target.scrollTop), scrollLeft: Math.round(target.scrollLeft) };
  }
  if (direction === "top") window.scrollTo({ top: 0, behavior: "instant" });
  else if (direction === "bottom") window.scrollTo({ top: document.documentElement.scrollHeight || 1000000, behavior: "instant" });
  else window.scrollBy({ left: deltaX, top: deltaY, behavior: "instant" });
  return { ok: true, nested: false, scrollTop: Math.round(window.scrollY), scrollLeft: Math.round(window.scrollX) };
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
      if (/^[em]\d+$/.test(ref)) {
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
    const outerW = Math.max(vw, window.outerWidth || vw);
    const outerH = Math.max(vh, window.outerHeight || vh);
    const leftOff = Math.max(0, Math.round((outerW - vw) / 2));
    const topOff = Math.max(0, Math.round(outerH - vh - leftOff));

    // Hide in-page Shadow-DOM cursor when browser is on a physical screen
    const onVirtual = (window.screenX >= (window.screen.availWidth - 40)) || (window.screenY >= (window.screen.availHeight - 40));
    if (!onVirtual) {
      layer.style.opacity = "0";
      box.style.opacity = "0";
    }

    const rx = rect ? rect.x : tx - 14;
    const ry = rect ? rect.y : ty - 14;
    const rw = rect && rect.w > 0 ? rect.w : 28;
    const rh = rect && rect.h > 0 ? rect.h : 28;
    const relRect = [
      Math.max(0, Math.min(0.98, (leftOff + rx) / Math.max(1, outerW))),
      Math.max(0, Math.min(0.98, (topOff + ry) / Math.max(1, outerH))),
      Math.max(0.015, Math.min(1, rw / Math.max(1, outerW))),
      Math.max(0.015, Math.min(1, rh / Math.max(1, outerH))),
    ];
    const chromeOffset = { left: leftOff, top: topOff, viewportW: vw, viewportH: vh, rectX: rx, rectY: ry, rectW: rw, rectH: rh };
    return { ok: true, x: Math.round(tx), y: Math.round(ty), relRect, chromeOffset, title: document.title || "" };
  } catch (e) {
    return { ok: false };
  }
}

/* --------------------------------------------------------------- waiting ---- */

async function waitSettled({ quietMs = 60, initialIdleMs = 85, maxWaitMs = 500 } = {}) {
  try {
    return await run(pageWaitSettled, quietMs, initialIdleMs, maxWaitMs);
  } catch {
    // Full page navigation destroyed previous JS context -> wait cleanly for new document load
    await waitForLoad(5000);
    return { settled: true, reason: "navigation_reload", urlChanged: true };
  }
}

async function waitForLoad(maxMs = 20000) {
  const deadline = Date.now() + maxMs;
  while (Date.now() < deadline) {
    try {
      const s = await evaluate("document.readyState");
      if (s === "complete") {
        try {
          await run(pageWaitSettled, 45, 55, 260);
        } catch {
          await sleep(60);
        }
        return true;
      }
    } catch {}
    await sleep(55);
  }
  return false;
}

function recordTabSnapshotFromFull(targetId, snap) {
  if (!targetId || !snap) return;
  const sigMap = new Map();
  for (const line of snap.elements || []) {
    const cleanLine = String(line || "");
    const withoutRef = cleanLine.replace(/^@e\d+\s+/, "");
    sigMap.set(withoutRef, { line: cleanLine, stateSig: withoutRef });
  }
  state.tabSnapshots.set(targetId, {
    url: snap.url || "",
    title: snap.title || "",
    sigMap,
    capturedAt: Date.now(),
  });
}

async function computeActionDelta({ beforeTabIds = null, limit = 180 } = {}) {
  try {
    const activeId = state.active;
    const prev = activeId ? state.tabSnapshots.get(activeId) : null;
    const cur = await run(pageCompactSnapshot, limit);
    if (!cur) return null;

    const newSigMap = new Map();
    const added = [];
    const changed = [];
    for (const item of cur.items || []) {
      const key = item.sig;
      const dedupKey = newSigMap.has(key) ? `${key}#${newSigMap.size}` : key;
      newSigMap.set(dedupKey, { line: item.line, stateSig: item.stateSig });
      if (prev) {
        const old = prev.sigMap.get(dedupKey) || prev.sigMap.get(item.line.replace(/^@e\d+\s+/, ""));
        if (!old) {
          if (added.length < 24) added.push(item.line);
        } else if (old.stateSig !== item.stateSig && old.line.replace(/^@e\d+\s+/, "") !== item.line.replace(/^@e\d+\s+/, "")) {
          if (changed.length < 12) changed.push(item.line);
        }
      }
    }

    let removedCount = 0;
    if (prev) {
      for (const k of prev.sigMap.keys()) {
        if (!newSigMap.has(k)) removedCount++;
      }
    }

    let newTabs = [];
    if (beforeTabIds) {
      try {
        const nowTabs = await listTabs();
        newTabs = nowTabs
          .map((t, idx) => ({ index: idx, targetId: t.targetId, title: t.title, url: t.url }))
          .filter((t) => !beforeTabIds.has(t.targetId))
          .map(({ index, title, url }) => ({ index, title, url }));
      } catch {}
    }

    if (activeId) {
      state.tabSnapshots.set(activeId, {
        url: cur.url || "",
        title: cur.title || "",
        sigMap: newSigMap,
        capturedAt: Date.now(),
      });
    }

    const urlChanged = prev ? prev.url !== cur.url : false;
    const titleChanged = prev ? prev.title !== cur.title : false;
    const out = {
      channel: cur.channel,
      totalInteractive: cur.total,
    };
    if (!prev || urlChanged) out.url = cur.url;
    if (urlChanged) out.urlChanged = true;
    if (!prev || titleChanged) out.title = cur.title;
    if (newTabs.length) out.newTabs = newTabs;
    if (!prev) {
      // First delta on this tab -> send top 20 actionable elements so caller can act immediately
      out.elementsPreview = (cur.items || []).slice(0, 20).map((it) => it.line);
    } else {
      if (added.length) out.added = added;
      if (changed.length) out.changed = changed;
      if (removedCount > 0) out.removedCount = removedCount;
    }
    if (cur.channel === "visual_canvas") {
      out.canvasRatio = cur.canvasRatio;
      out.hint = "visual_canvas detected (low DOM semantics): prefer screenshot + coordinate click/drag";
    }
    recordSessionActivity({ isVisual: cur.channel === "visual_canvas", count: 1 });
    const fastTip = consumeFastBrainEndTipIfReady();
    if (fastTip) out.fast_brain_tip = fastTip;
    return out;
  } catch {
    return null;
  }
}

/* ------------------------------------------------------------------ tools --- */

const TOOLS = [
  {
    name: "navigate",
    description:
      "Open a URL and wait for DOM load/settle. Automatically returns a compact `delta` (channel + ready-to-click `@eN` elements preview) unless `delta: false`.",
    inputSchema: {
      type: "object",
      properties: {
        url: { type: "string", description: "Absolute URL, e.g. https://example.com" },
        delta: { type: "boolean", description: "Include compact UI delta/elements preview (default true)" },
      },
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
      "Silently click an element (@ref or CSS selector) or viewport coordinates (x, y) using real trusted CDP mouse events (`mouseMoved` -> `mousePressed` -> `mouseReleased`) with 5-point occlusion avoidance and JS fallback. Automatically uses Cmd/Ctrl+LeftClick for `target=\"_blank\"` links (and job-card primary links) so new tabs open silently in the background without raising the browser window or stealing focus. Supports left/middle/right button and double/triple click (`click_count: 1..3`).",
    inputSchema: {
      type: "object",
      properties: {
        ref: { type: "string", description: "@e12, e12, or a CSS selector like #login (optional when x and y are provided)" },
        x: { type: "number", description: "Optional viewport X coordinate for direct canvas/coordinate click" },
        y: { type: "number", description: "Optional viewport Y coordinate for direct canvas/coordinate click" },
        button: { type: "string", enum: ["left", "middle", "right"], description: "Mouse button, default left" },
        click_count: { type: "number", description: "1 (default single click), 2 (double-click), or 3 (triple-click)" },
        foreground: { type: "boolean", description: "Set true to disable automatic Cmd/Ctrl background-tab downgrade for _blank links (default false)" },
        delta: { type: "boolean", description: "Auto-return compact DOM/tab delta with fresh `@eN` refs after settle to save extra snapshot round-trips (default true)" },
      },
    },
  },
  {
    name: "type",
    description:
      "Type text into an input, textarea or contenteditable element (@ref from the snapshot, or a CSS selector). submit=true also presses Enter and submits the form. Automatically waits for DOM settle and includes compact `delta` unless `delta: false`.",
    inputSchema: {
      type: "object",
      properties: {
        ref: { type: "string", description: "@e12, e12, or a CSS selector like input[name=q]" },
        text: { type: "string" },
        submit: { type: "boolean", description: "Submit the form afterwards. Default false." },
        delta: { type: "boolean", description: "Include compact UI delta after settle (default true)" },
      },
      required: ["ref", "text"],
    },
  },
  {
    name: "press",
    description: "Press a key on the focused element: Enter, Escape, Tab, ArrowDown, PageDown...",
    inputSchema: {
      type: "object",
      properties: {
        key: { type: "string" },
        delta: { type: "boolean", description: "Include compact UI delta after settle (default true)" },
      },
      required: ["key"],
    },
  },
  {
    name: "scroll",
    description:
      "Silently send real trusted CDP mouse-wheel scrolling (works on SPA nested scroll containers, PDF viewers, and regular pages). Supports `direction` (down|up|left|right|top|bottom), `pages` (default 0.85), `pixels`, and optional `ref` or `(x,y)` to scroll a specific pane.",
    inputSchema: {
      type: "object",
      properties: {
        direction: { type: "string", enum: ["down", "up", "left", "right", "top", "bottom"] },
        pages: { type: "number", description: "Page multiplier (e.g. 0.5 or 1.0), default 0.85" },
        pixels: { type: "number", description: "Explicit pixel distance (overrides pages)" },
        ref: { type: "string", description: "Optional @ref or CSS selector of target scrollable container/pane" },
        x: { type: "number", description: "Optional viewport X inside target scrollable pane" },
        y: { type: "number", description: "Optional viewport Y inside target scrollable pane" },
      },
      required: ["direction"],
    },
  },
  {
    name: "drag",
    description:
      "Silently press and drag the mouse using trusted CDP mouse events (`mousePressed` -> smooth `mouseMoved(buttons:1)` -> `mouseReleased`) without moving the physical cursor or stealing focus. Supports (1) `from_ref` + `to_ref`, (2) `from_ref` + `dx`/`dy` for sliders/scrollbars, or (3) viewport coordinates `from_x`/`from_y` -> `to_x`/`to_y`.",
    inputSchema: {
      type: "object",
      properties: {
        from_ref: { type: "string", description: "Optional start @ref or CSS selector" },
        to_ref: { type: "string", description: "Optional end @ref or CSS selector" },
        from_x: { type: "number", description: "Start viewport X" },
        from_y: { type: "number", description: "Start viewport Y" },
        to_x: { type: "number", description: "End viewport X" },
        to_y: { type: "number", description: "End viewport Y" },
        dx: { type: "number", description: "Horizontal drag offset in px from start" },
        dy: { type: "number", description: "Vertical drag offset in px from start" },
        button: { type: "string", enum: ["left", "right"], description: "Mouse button, default left" },
        hold_ms: { type: "number", description: "Pause after mousePressed before moving (default 40ms)" },
        duration_ms: { type: "number", description: "Total drag duration in ms (default 260ms)" },
        steps: { type: "number", description: "Interpolation steps (default 16)" },
      },
    },
  },
  {
    name: "wait",
    description:
      "Event-driven MutationObserver wait for a CSS selector or page text to appear (or disappear when `absent: true`), or wait N seconds when neither is given.",
    inputSchema: {
      type: "object",
      properties: {
        selector: { type: "string", description: "Optional CSS selector to wait for" },
        text: { type: "string", description: "Optional visible text substring to wait for" },
        absent: { type: "boolean", description: "Wait until selector/text disappears (default false)" },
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
      "High-speed macro runner: execute up to 50 browser steps in a single MCP round-trip with zero intermediate LLM waits. Supports all core ops (`navigate`, `click`, `type`, `press`, `scroll`, `drag`, `wait`, `snapshot`, `screenshot`, `back`, `eval`, `tabs`) PLUS event-driven fast macro ops: `wait_text`, `wait_selector`, `wait_change`, `find_click` (click by visible text/selector without prior snapshot), `find_type` (type by label/placeholder/selector), and `if_exists` (`then`/`else` conditional branching). Returns one compact final UI delta automatically.",
    inputSchema: {
      type: "object",
      properties: {
        steps: {
          type: "array",
          description: "Ordered array of step objects (max 50), each with `op`, optional `save_as`, and op-specific fields.",
          items: { type: "object" },
        },
        stop_on_error: { type: "boolean", description: "Stop on first error (default true)" },
        final_delta: { type: "boolean", description: "Append compact UI delta with fresh @refs at the end of batch (default true)" },
      },
      required: ["steps"],
    },
  },
  {
    name: "screenshot",
    description:
      "Capture a PNG or JPEG screenshot of the current page via CDP Page.captureScreenshot and save it to a file.",
    inputSchema: {
      type: "object",
      properties: {
        path: {
          type: "string",
          description: "Optional output file path (defaults to a temporary PNG path)",
        },
        full_page: {
          type: "boolean",
          description: "Capture full scrollable page height (capped at 16384px, default false)",
        },
        format: {
          type: "string",
          enum: ["png", "jpeg"],
          description: "Image format (default png)",
        },
      },
    },
  },
  {
    name: "host_tabs",
    description:
      "Extension-free, zero-focus-theft listing of all open windows & tabs in your everyday running macOS browsers (Google Chrome, Safari, Edge, Brave), plus live local CDP availability probe. Never launches closed browsers or raises any window.",
    inputSchema: {
      type: "object",
      properties: {
        browser: {
          type: "string",
          description: "all (default) | chrome | safari | edge | brave",
        },
      },
    },
  },
  {
    name: "attach_host_browser",
    description:
      "Switch between reusing your everyday running host browser (`mode:'host'`, default auto-attached when local remote debugging is enabled so no duplicate Chrome is spawned) and isolated virtual-display sandbox mode (`mode:'sandbox'`). When attaching with `mode:'host'` and a local CDP endpoint is active (e.g. Chrome `DevToolsActivePort` or explicit `cdp_port`), hot-attaches full trusted CDP tools (`snapshot`/`click`/`scroll`/`drag`) using dedicated background tabs without hijacking your open tabs; otherwise binds silent zero-restart Apple Events mode (`host_eval`) on macOS.",
    inputSchema: {
      type: "object",
      properties: {
        mode: {
          type: "string",
          enum: ["sandbox", "host"],
          description: "host (reuse everyday browser via local CDP/Apple Events) | sandbox (isolated quiet-display browser)",
        },
        browser: {
          type: "string",
          description: "Host browser when mode='host': chrome (default) | safari | edge | brave",
        },
        cdp_port: {
          type: "number",
          description: "Optional explicit local CDP port of a running host Chromium browser",
        },
        url_match: {
          type: "string",
          description: "Optional URL substring to auto-focus/select matching tab after CDP attach",
        },
        window_index: {
          type: "number",
          description: "0-based window index for Apple Events binding (default 0)",
        },
        tab_index: {
          type: "number",
          description: "0-based tab index for Apple Events binding (default active tab)",
        },
      },
      required: ["mode"],
    },
  },
  {
    name: "host_eval",
    description:
      "Silently inspect or interact with a tab in your already-running everyday Chrome/Safari/Edge/Brave browser without restarting it or stealing focus (`read_text` | `activate_tab` | `navigate` | `eval`).",
    inputSchema: {
      type: "object",
      properties: {
        browser: {
          type: "string",
          description: "chrome | safari | edge | brave (defaults to attached host browser or chrome)",
        },
        window_index: { type: "number", description: "0-based window index (default 0)" },
        tab_index: { type: "number", description: "0-based tab index (omit for active tab)" },
        action: {
          type: "string",
          enum: ["read_text", "eval", "navigate", "activate_tab"],
          description: "read_text (default) | eval | navigate | activate_tab",
        },
        expression: { type: "string", description: "JavaScript expression when action='eval'" },
        url: { type: "string", description: "Target URL when action='navigate'" },
      },
    },
  },
  {
    name: "fast_brain_config",
    description:
      "Inspect, auto-probe, configure, or clear the optional model-agnostic Fast-Brain specialist model used by `fast_run`. Supports OpenAI-compatible APIs (OpenAI, OpenRouter, Groq, Cerebras, DeepSeek, Bailian, LM Studio, MLX), Google Gemini REST, Google Gemini 4 Live (`gemini-live`), Anthropic, and local Ollama. When unconfigured, all tasks default 100% to your current host main model.",
    inputSchema: {
      type: "object",
      properties: {
        action: {
          type: "string",
          enum: ["status", "probe", "configure", "clear"],
          description: "status (default) | probe (auto-detect local Ollama/LM Studio/MLX & env API keys) | configure (save provider/model) | clear (revert to main-model-only)",
        },
        provider: {
          type: "string",
          description: "openai | openrouter | groq | cerebras | gemini | gemini-live | anthropic | ollama | lmstudio | mlx",
        },
        model: { type: "string", description: "Model name, e.g. gemini-2.5-flash, gemini-4-live, gpt-4o-mini, qwen2.5vl:7b" },
        base_url: { type: "string", description: "Optional custom OpenAI-compatible / Ollama / Gemini base URL" },
        api_key_env: { type: "string", description: "Preferred: environment variable name holding the API key (e.g. GEMINI_API_KEY)" },
        api_key: { type: "string", description: "Optional API key stored locally with 0600 permissions in ~/.quiet-computer-use/fast-brain.json" },
        max_steps: { type: "number", description: "Default max steps per fast_run call (2-30, default 12)" },
        timeout_sec: { type: "number", description: "Default timeout per fast_run call in seconds (10-180, default 45)" },
      },
    },
  },
  {
    name: "fast_run",
    description:
      "Run a high-speed autonomous micro-loop driven by the user's optional specialist Fast-Brain model (`fast_brain_config`) across either `browser` (reusing the current CDP session) or `desktop` (driving quiet-mac/quiet-win dual-channel perception). Enforces hard-coded Tiered Safety Gate (L3 payment/permanent-delete/system-security always blocked; L2 business writes like job-apply/form-submit allowed only when `allow_business_actions: true`) and global double-ESC emergency stop. Gracefully returns `not_configured` (fallback to main model) if no fast model is configured.",
    inputSchema: {
      type: "object",
      properties: {
        goal: { type: "string", description: "Concise natural-language goal for the fast micro-loop" },
        target: { type: "string", enum: ["browser", "desktop"], description: "browser (default) | desktop" },
        pid: { type: "number", description: "Target app PID (required when target='desktop')" },
        window: { type: "number", description: "Target window index (default 0, for target='desktop')" },
        allow_business_actions: {
          type: "boolean",
          description: "Set true ONLY when the user explicitly instructed business writes (e.g. batch job apply/greet/form submit). L3 high-risk actions (payment/permanent-delete/security) remain permanently blocked. Default false.",
        },
        vision: { type: "boolean", description: "Force-attach JPEG screenshots on every step (default false: auto-attaches only on visual_canvas / visual_stream surfaces)" },
        max_steps: { type: "number", description: "Override max steps for this call (1-30)" },
        timeout_sec: { type: "number", description: "Override timeout in seconds (8-180)" },
        provider: { type: "string", description: "Optional per-call provider override" },
        model: { type: "string", description: "Optional per-call model override" },
        base_url: { type: "string", description: "Optional per-call base URL override" },
        dry_run: { type: "boolean", description: "Plan first step without executing actions (default false)" },
      },
      required: ["goal"],
    },
  },
  {
    name: "quit",
    description: "Close sandbox Chrome/Edge (or cleanly detach without closing if attached to host everyday browser).",
    inputSchema: { type: "object", properties: {} },
  },
];

const text = (t) => ({ content: [{ type: "text", text: String(t) }] });
const json = (o) => text(JSON.stringify(o, null, 2));

function formatSnapshot(s, wantText) {
  const out = [`URL: ${s.url}`];
  if (s.title) out.push(`TITLE: ${s.title}`);
  if (s.channel) {
    out.push(
      s.channel === "visual_canvas"
        ? `CHANNEL: visual_canvas (canvasRatio=${s.canvasRatio || 0}; low DOM semantics — prefer screenshot + coordinate click/drag)`
        : `CHANNEL: semantic_dom`
    );
  }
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
  dismissBuiltinBrowserDialogs().catch(() => {});
  const { targetInfos } = await state.cdp.send("Target.getTargets");
  return (targetInfos || []).filter(isUsablePageTarget);
}

function normalizeMouseButton(raw) {
  const lower = String(raw || "left").trim().toLowerCase();
  if (lower.startsWith("r")) return { button: "right", mask: 2 };
  if (lower.startsWith("m")) return { button: "middle", mask: 4 };
  return { button: "left", mask: 1 };
}

async function executeClick(args) {
  const cleanRef = String(args.ref || "").replace(/^@/, "");
  const hasXY = args.x != null && args.y != null;
  if (!cleanRef && !hasXY) throw new Error("click requires `ref` or (`x`, `y`)");

  const { button: btn, mask: btnMask } = normalizeMouseButton(args.button);
  const rawCount = args.click_count != null ? args.click_count : args.clickCount;
  const clicks = Math.max(1, Math.min(3, Number(rawCount || 1)));

  const info = await run(
    pageResolveTarget,
    cleanRef,
    hasXY ? Number(args.x) : null,
    hasXY ? Number(args.y) : null
  );
  const preferBackground = args.foreground !== true;
  const wantDelta = args.delta !== false && !args._inBatch;
  const beforeTabIds = wantDelta ? new Set((await listTabs().catch(() => [])).map((t) => t.targetId)) : null;

  if (!info || !info.ok) {
    if (info && info.reason === "zero_rect" && cleanRef) {
      markExpectNewTab(3500);
      armActionShield("cdp_click_fallback", 2200);
      const fallback = await run(pageClick, cleanRef, preferBackground, IS_WIN);
      armActionShield("cdp_click_post", 1200);
      await waitSettled({ quietMs: 55, initialIdleMs: 85, maxWaitMs: 420 });
      const delta = wantDelta ? await computeActionDelta({ beforeTabIds }) : null;
      return json(delta ? { ...fallback, delta } : fallback);
    }
    return json({ ok: false, error: (info && info.error) || `click target unavailable: ${info && info.reason}` });
  }

  if (CURSOR_ENABLED && cleanRef) {
    try { await run(pageCursorFx, cleanRef, "click", `点击 ${cleanRef}`, CURSOR_COLOR); } catch {}
  }
  const targetLabel = cleanRef || info.label;
  const lbl =
    btn === "right"
      ? `右键 ${targetLabel}`
      : btn === "middle"
        ? `中键 ${targetLabel}`
        : clicks >= 2
          ? `${clicks}连击 ${targetLabel}`
          : `点击 ${targetLabel}`;
  emitPiPBrowserEvent("press", lbl, {
    title: info.title || "",
    relRect: info.relRect,
    chromeOffset: info.chromeOffset,
  }).catch(() => {});

  const sid = await activeSession();
  const useBackgroundModifier = Boolean(
    preferBackground && info.opensNewTab && btn === "left" && clicks === 1
  );
  // CDP Input.dispatchMouseEvent modifiers: Alt=1, Ctrl=2, Meta(Cmd)=4, Shift=8.
  // Cmd/Ctrl+LeftClick preserves full `click` bubbling (analytics/Referer/securityId) while
  // routing Chromium natively to NEW_BACKGROUND_TAB so BrowserWindow::Show() is never called.
  const cdpModifiers = useBackgroundModifier ? (IS_WIN ? 2 : 4) : 0;

  markExpectNewTab(3500);
  armActionShield(useBackgroundModifier ? "cdp_click_bg_tab" : "cdp_click", 2200);

  if (info.occluded && cleanRef && btn === "left" && clicks === 1) {
    const fallback = await run(pageClick, cleanRef, preferBackground, IS_WIN);
    armActionShield("cdp_click_post", 1200);
    await waitSettled({ quietMs: 55, initialIdleMs: 85, maxWaitMs: 420 });
    const delta = wantDelta ? await computeActionDelta({ beforeTabIds }) : null;
    return json(delta ? { ...fallback, occluded: true, delta } : { ...fallback, occluded: true });
  }

  if (sid) {
    try {
      await state.cdp.send(
        "Input.dispatchMouseEvent",
        { type: "mouseMoved", x: info.x, y: info.y, button: "none", buttons: 0, modifiers: cdpModifiers },
        sid
      );
      await sleep(12);
      for (let clickIndex = 1; clickIndex <= clicks; clickIndex++) {
        await state.cdp.send(
          "Input.dispatchMouseEvent",
          {
            type: "mousePressed",
            x: info.x,
            y: info.y,
            button: btn,
            buttons: btnMask,
            clickCount: clickIndex,
            modifiers: cdpModifiers,
          },
          sid
        );
        await sleep(22);
        await state.cdp.send(
          "Input.dispatchMouseEvent",
          {
            type: "mouseReleased",
            x: info.x,
            y: info.y,
            button: btn,
            buttons: 0,
            clickCount: clickIndex,
            modifiers: cdpModifiers,
          },
          sid
        );
        if (clickIndex < clicks) await sleep(30);
      }
      armActionShield("cdp_click_post", 1200);
      await waitSettled({
        quietMs: 55,
        initialIdleMs: useBackgroundModifier ? 140 : 80,
        maxWaitMs: 450,
      });
      const delta = wantDelta ? await computeActionDelta({ beforeTabIds }) : null;
      const out = {
        ok: true,
        method: "cdp_trusted",
        button: btn,
        clickCount: clicks,
        backgroundTabOpen: useBackgroundModifier,
        redirectedToAnchor: Boolean(info.redirectedToAnchor),
        x: Math.round(info.x),
        y: Math.round(info.y),
        tag: info.tag,
        label: info.label,
      };
      if (delta) out.delta = delta;
      return json(out);
    } catch {}
  }

  const fallback = cleanRef
    ? await run(pageClick, cleanRef, preferBackground, IS_WIN)
    : { ok: false, error: "CDP mouse click failed" };
  armActionShield("cdp_click_post", 1200);
  await waitSettled({ quietMs: 55, initialIdleMs: 85, maxWaitMs: 420 });
  const delta = wantDelta ? await computeActionDelta({ beforeTabIds }) : null;
  return json(delta ? { ...fallback, delta } : fallback);
}

async function executeScroll(args) {
  const dir = String(args.direction || "down").toLowerCase();
  let targetX = args.x != null ? Number(args.x) : null;
  let targetY = args.y != null ? Number(args.y) : null;
  if (args.ref) {
    const cleanRef = String(args.ref).replace(/^@/, "");
    const resolved = await run(pageResolveTarget, cleanRef, null, null);
    if (resolved && resolved.ok) {
      targetX = resolved.x;
      targetY = resolved.y;
    }
  }
  const before = await run(pageScrollProbe, targetX, targetY);
  const isHoriz = dir === "left" || dir === "right";
  const pages = args.pages != null ? Math.max(0.1, Math.min(10, Number(args.pages))) : 0.85;
  const dist =
    args.pixels != null
      ? Math.max(20, Math.min(10000, Math.abs(Number(args.pixels))))
      : Math.round(pages * (isHoriz ? before.vw : before.vh) * 0.82);
  const deltaX = dir === "right" ? dist : dir === "left" ? -dist : 0;
  const deltaY = dir === "down" ? dist : dir === "up" ? -dist : 0;

  emitPiPBrowserEvent("scroll", `滚轮 ${dir} ${dist}px`, {
    title: before.title || "",
    relRect: before.relRect,
    chromeOffset: before.chromeOffset,
    direction: dir,
  }).catch(() => {});

  if (dir === "top" || dir === "bottom") {
    const res = await run(pageScroll, dir, 0, 0, before.x, before.y);
    return json({ ...res, method: "dom_jump" });
  }

  const sid = await activeSession();
  if (sid) {
    try {
      await state.cdp.send(
        "Input.dispatchMouseEvent",
        { type: "mouseMoved", x: before.x, y: before.y, button: "none", buttons: 0 },
        sid
      );
      const steps = Math.max(2, Math.min(8, Math.round(dist / 160)));
      const stepX = deltaX / steps;
      const stepY = deltaY / steps;
      for (let i = 0; i < steps; i++) {
        await state.cdp.send(
          "Input.dispatchMouseEvent",
          { type: "mouseWheel", x: before.x, y: before.y, deltaX: stepX, deltaY: stepY },
          sid
        );
        await sleep(22);
      }
      await sleep(60);
      const after = await run(pageScrollProbe, before.x, before.y);
      const moved =
        Math.abs(after.scrollTop - before.scrollTop) + Math.abs(after.scrollLeft - before.scrollLeft);
      if (moved >= 2) {
        return json({
          ok: true,
          method: "cdp_wheel",
          direction: dir,
          deltaX,
          deltaY,
          nested: after.nested,
          scrollTop: after.scrollTop,
          scrollLeft: after.scrollLeft,
        });
      }
    } catch {}
  }

  // 仅当 CDP mouseWheel 未产生实际滚动位移时才走容器感知 DOM 兜底
  const fallback = await run(pageScroll, dir, deltaX, deltaY, before.x, before.y);
  return json({ ...fallback, method: "dom_container_fallback", direction: dir });
}

async function executeDrag(args) {
  const fromRef = String(args.from_ref || "").replace(/^@/, "");
  const toRef = String(args.to_ref || "").replace(/^@/, "");
  const startInfo = await run(
    pageResolveTarget,
    fromRef,
    args.from_x != null ? Number(args.from_x) : null,
    args.from_y != null ? Number(args.from_y) : null
  );
  if (!startInfo || !startInfo.ok) {
    return json({
      ok: false,
      error: (startInfo && startInfo.error) || "drag start not found (pass from_ref or from_x/from_y)",
    });
  }

  let toX;
  let toY;
  if (toRef || (args.to_x != null && args.to_y != null)) {
    const endInfo = await run(
      pageResolveTarget,
      toRef,
      args.to_x != null ? Number(args.to_x) : null,
      args.to_y != null ? Number(args.to_y) : null
    );
    if (!endInfo || !endInfo.ok) {
      return json({ ok: false, error: (endInfo && endInfo.error) || "drag target not found" });
    }
    toX = endInfo.x;
    toY = endInfo.y;
  } else if (args.dx != null || args.dy != null) {
    toX = startInfo.x + Number(args.dx || 0);
    toY = startInfo.y + Number(args.dy || 0);
  } else {
    throw new Error("drag requires to_ref, (to_x, to_y), or (dx, dy)");
  }

  const dist = Math.hypot(toX - startInfo.x, toY - startInfo.y);
  if (dist < 3) {
    return json({ ok: false, error: `drag distance < 3px (${dist.toFixed(1)}px) - use click instead` });
  }
  const { button: btn, mask: btnMask } = normalizeMouseButton(args.button);
  const holdMs = Math.max(15, Math.min(1500, Number(args.hold_ms || 40)));
  const durationMs = Math.max(60, Math.min(4000, Number(args.duration_ms || 260)));
  const steps = Math.max(6, Math.min(60, Number(args.steps || 16)));
  const stepDelay = Math.max(8, Math.floor(durationMs / steps));

  const co = startInfo.chromeOffset || {};
  const winW = Math.max(1, (co.viewportW || 1280) + (co.left || 0) * 2);
  const winH = Math.max(1, (co.viewportH || 800) + (co.top || 0) + (co.left || 0));
  const relFrom = [
    Math.max(0, Math.min(1, ((co.left || 0) + startInfo.x) / winW)),
    Math.max(0, Math.min(1, ((co.top || 0) + startInfo.y) / winH)),
  ];
  const relEndRect = [
    Math.max(0, Math.min(0.98, ((co.left || 0) + toX - 12) / winW)),
    Math.max(0, Math.min(0.98, ((co.top || 0) + toY - 12) / winH)),
    0.025,
    0.025,
  ];
  emitPiPBrowserEvent("drag", `拖拽 ${Math.round(dist)}px`, {
    title: startInfo.title || "",
    relRect: relEndRect,
    relFrom,
    duration: durationMs / 1000,
    chromeOffset: {
      ...co,
      rectX: toX - 12,
      rectY: toY - 12,
      rectW: 24,
      rectH: 24,
      fromX: startInfo.x,
      fromY: startInfo.y,
    },
  }).catch(() => {});

  const sid = await activeSession();
  if (!sid) throw new Error("no active CDP session for drag");
  await state.cdp.send(
    "Input.dispatchMouseEvent",
    { type: "mouseMoved", x: startInfo.x, y: startInfo.y, button: "none", buttons: 0 },
    sid
  );
  await sleep(16);
  await state.cdp.send(
    "Input.dispatchMouseEvent",
    { type: "mousePressed", x: startInfo.x, y: startInfo.y, button: btn, buttons: btnMask, clickCount: 1 },
    sid
  );
  await sleep(holdMs);

  let lastX = startInfo.x;
  let lastY = startInfo.y;
  let abortedErr = null;
  for (let i = 1; i <= steps; i++) {
    try {
      checkEmergencyStop("drag");
    } catch (err) {
      abortedErr = err;
      break;
    }
    const progress = i / steps;
    const ease = progress * progress * (3 - 2 * progress);
    const curX = startInfo.x + (toX - startInfo.x) * ease;
    const curY = startInfo.y + (toY - startInfo.y) * ease;
    await state.cdp.send(
      "Input.dispatchMouseEvent",
      { type: "mouseMoved", x: curX, y: curY, button: btn, buttons: btnMask },
      sid
    );
    lastX = curX;
    lastY = curY;
    await sleep(stepDelay);
  }
  await sleep(20);
  await state.cdp.send(
    "Input.dispatchMouseEvent",
    {
      type: "mouseReleased",
      x: abortedErr ? lastX : toX,
      y: abortedErr ? lastY : toY,
      button: btn,
      buttons: 0,
      clickCount: 1,
    },
    sid
  );
  if (abortedErr) throw abortedErr;
  await sleep(120);
  return json({
    ok: true,
    method: "cdp_drag",
    from: [Math.round(startInfo.x), Math.round(startInfo.y)],
    to: [Math.round(toX), Math.round(toY)],
    distancePx: Math.round(dist),
    durationMs,
    steps,
  });
}

function lookupBatchVar(vars, name, prop) {
  if (!vars.has(name)) return { found: false };
  const val = vars.get(name);
  if (!prop) return { found: true, value: val };
  if (val && typeof val === "object" && Object.prototype.hasOwnProperty.call(val, prop)) {
    return { found: true, value: val[prop] };
  }
  return { found: false };
}

function resolveBatchValue(value, vars) {
  if (typeof value === "string") {
    const exact = value.match(/^\$([A-Za-z_][A-Za-z0-9_]*)(?:\.([A-Za-z0-9_]+))?$/);
    if (exact) {
      const hit = lookupBatchVar(vars, exact[1], exact[2]);
      return hit.found ? hit.value : value;
    }
    return value.replace(/\$([A-Za-z_][A-Za-z0-9_]*)(?:\.([A-Za-z0-9_]+))?/g, (full, name, prop) => {
      const hit = lookupBatchVar(vars, name, prop);
      if (!hit.found || hit.value === undefined || hit.value === null) return full;
      return typeof hit.value === "string" ? hit.value : JSON.stringify(hit.value);
    });
  }
  if (Array.isArray(value)) return value.map((item) => resolveBatchValue(item, vars));
  if (value && typeof value === "object") {
    const out = {};
    for (const [key, item] of Object.entries(value)) {
      if (key === "op" || key === "save_as") continue;
      out[key] = resolveBatchValue(item, vars);
    }
    return out;
  }
  return value;
}

function parseBatchOutput(rawText) {
  const trimmed = String(rawText || "").trim();
  if (!trimmed) return "";
  try {
    return JSON.parse(trimmed);
  } catch {
    return trimmed;
  }
}

async function executeBatch(args) {
  const steps = Array.isArray(args.steps) ? args.steps : [];
  if (!steps.length) throw new Error("steps array is empty");
  if (steps.length > 50) throw new Error(`max 50 steps per batch (got ${steps.length})`);

  const stopOnError = args.stop_on_error !== false;
  const wantFinalDelta = args.final_delta !== false;
  const startedAt = Date.now();
  const beforeTabIds = wantFinalDelta ? new Set((await listTabs().catch(() => [])).map((t) => t.targetId)) : null;
  const results = [];
  const vars = new Map();
  let okCount = 0;
  let failCount = 0;
  let executedBudget = 0;
  const MAX_TOTAL_STEPS = 80;

  const coreAllowed = new Set([
    "navigate",
    "click",
    "type",
    "press",
    "scroll",
    "drag",
    "wait",
    "snapshot",
    "screenshot",
    "back",
    "eval",
    "tabs",
  ]);
  const macroOps = new Set([
    "wait_text",
    "wait_selector",
    "wait_change",
    "find_click",
    "find_type",
    "if_exists",
  ]);

  async function runStepList(list, prefix = "", depth = 0) {
    if (depth > 3) throw new Error("batch if_exists nesting exceeded max depth 3");
    for (let idx = 0; idx < list.length; idx++) {
      if (++executedBudget > MAX_TOTAL_STEPS) {
        throw new Error(`batch exceeded max ${MAX_TOTAL_STEPS} total executed steps`);
      }
      const tag = prefix ? `${prefix}.${idx + 1}` : `${idx + 1}/${list.length}`;
      checkEmergencyStop(`batch[${tag}]`);
      const step = list[idx] || {};
      const op = String(step.op || "").trim().toLowerCase();
      if (!coreAllowed.has(op) && !macroOps.has(op)) {
        failCount++;
        results.push(`[${tag}] ${op || "?"}: ERROR unknown/disallowed batch op`);
        if (stopOnError) return false;
        continue;
      }
      try {
        const resolvedArgs = resolveBatchValue(step, vars);
        let summary = "ok";

        if (op === "wait_text" || op === "wait_selector") {
          const timeoutMs = Number(resolvedArgs.timeout_ms || (resolvedArgs.seconds ? Number(resolvedArgs.seconds) * 1000 : 5000));
          const sel = op === "wait_selector" ? String(resolvedArgs.selector || "") : String(resolvedArgs.selector || "");
          const txt = op === "wait_text" ? String(resolvedArgs.text || "") : String(resolvedArgs.text || "");
          const absent = Boolean(resolvedArgs.absent);
          const w = await run(pageWaitCondition, sel, txt, absent, timeoutMs);
          if (!w || !w.matched) {
            throw new Error(`timeout after ${timeoutMs}ms waiting for ${absent ? "absence of " : ""}${sel || txt}`);
          }
          summary = `matched in ${w.elapsedMs}ms`;
        } else if (op === "wait_change") {
          const quietMs = Number(resolvedArgs.quiet_ms || 65);
          const timeoutMs = Number(resolvedArgs.timeout_ms || 2500);
          const w = await waitSettled({ quietMs, initialIdleMs: Math.min(timeoutMs, 1200), maxWaitMs: timeoutMs });
          summary = `${w.reason} (${w.elapsedMs || 0}ms, mutations=${w.mutations || 0})`;
        } else if (op === "find_click") {
          const found = await run(
            pageFindElementRef,
            resolvedArgs.query || resolvedArgs.text || "",
            resolvedArgs.selector || "",
            resolvedArgs.role || "",
            false
          );
          if (!found || !found.ok) throw new Error((found && found.error) || "find_click target not found");
          const clickRes = await callTool("click", {
            ref: found.ref,
            button: resolvedArgs.button,
            click_count: resolvedArgs.click_count,
            foreground: resolvedArgs.foreground,
            _inBatch: true,
            delta: false,
          });
          summary = `clicked ${found.tag} "${found.label}" -> ${((clickRes?.content?.[0]?.text) || "ok").replace(/\s+/g, " ").slice(0, 100)}`;
        } else if (op === "find_type") {
          const hasQuery = resolvedArgs.query !== undefined && String(resolvedArgs.query).length > 0;
          const needle = hasQuery ? resolvedArgs.query : (resolvedArgs.text || "");
          const found = await run(
            pageFindElementRef,
            needle,
            resolvedArgs.selector || "",
            resolvedArgs.role || "",
            true
          );
          if (!found || !found.ok) throw new Error((found && found.error) || "find_type input not found");
          const val =
            resolvedArgs.value !== undefined
              ? resolvedArgs.value
              : resolvedArgs.input !== undefined
                ? resolvedArgs.input
                : hasQuery && resolvedArgs.text !== undefined
                  ? resolvedArgs.text
                  : "";
          const typeRes = await callTool("type", {
            ref: found.ref,
            text: String(val),
            submit: Boolean(resolvedArgs.submit),
            _inBatch: true,
            delta: false,
          });
          summary = `typed into ${found.tag} "${found.label}" -> ${((typeRes?.content?.[0]?.text) || "ok").replace(/\s+/g, " ").slice(0, 100)}`;
        } else if (op === "if_exists") {
          const chk = await run(pageCheckCondition, resolvedArgs.selector || "", resolvedArgs.text || resolvedArgs.query || "");
          const matched = Boolean(chk && chk.matched);
          const branch = matched ? (Array.isArray(step.then) ? step.then : []) : (Array.isArray(step.else) ? step.else : []);
          okCount++;
          results.push(`[${tag}] if_exists(${resolvedArgs.selector || resolvedArgs.text || ""}): ${matched ? "THEN" : "ELSE"} (${branch.length} substeps)`);
          if (branch.length) {
            const okBranch = await runStepList(branch, tag, depth + 1);
            if (!okBranch && stopOnError) return false;
          }
          continue;
        } else {
          // Core op: disable per-step delta overhead inside batch; one unified final_delta is emitted at the end
          const stepResult = await callTool(op, { ...resolvedArgs, _inBatch: true, delta: false });
          summary = (stepResult && stepResult.content && stepResult.content[0] && stepResult.content[0].text) || "ok";
        }

        if (step.save_as) {
          const varName = String(step.save_as).trim().replace(/^\$/, "");
          if (varName) vars.set(varName, parseBatchOutput(summary));
        }
        okCount++;
        results.push(`[${tag}] ${op}: ${String(summary).replace(/\s+/g, " ").slice(0, 160)}`);
      } catch (err) {
        failCount++;
        results.push(`[${tag}] ${op}: ERROR ${(err && err.message) || err}`);
        if (stopOnError) return false;
      }
    }
    return true;
  }

  try {
    await runStepList(steps);
  } finally {
    vars.clear();
  }

  const header = `batch complete: ok=${okCount} failed=${failCount} total=${steps.length} elapsed=${Date.now() - startedAt}ms`;
  if (failCount > 0 && stopOnError) {
    throw new Error(`${header}\n${results.join("\n")}`);
  }
  const finalDelta = wantFinalDelta ? await computeActionDelta({ beforeTabIds }) : null;
  if (finalDelta) {
    return text(`${header}\n${results.join("\n")}\n\nFINAL DELTA:\n${JSON.stringify(finalDelta, null, 2)}`);
  }
  return text(`${header}\n${results.join("\n")}`);
}

async function executeScreenshot(args = {}) {
  const format = String(args.format || "png").trim().toLowerCase();
  if (format !== "png" && format !== "jpeg") {
    throw new Error(`unsupported screenshot format: ${args.format}`);
  }
  const fullPage = Boolean(args.full_page);
  const ext = format === "jpeg" ? "jpg" : "png";
  const rawPath = String(args.path || "").trim();
  const resolvedPath = resolve(rawPath || join(tmpdir(), `quiet-browser-shot-${Date.now()}.${ext}`));

  const sid = await activeSession();
  const captureParams = { format };
  if (fullPage) {
    const metrics = await state.cdp.send("Page.getLayoutMetrics", {}, sid);
    const contentSize = metrics?.cssContentSize || metrics?.contentSize;
    const width = Math.max(1, Math.ceil(Number(contentSize?.width || VIEWPORT.width)));
    const height = Math.min(16384, Math.max(1, Math.ceil(Number(contentSize?.height || VIEWPORT.height))));
    captureParams.clip = { x: 0, y: 0, width, height, scale: 1 };
    captureParams.captureBeyondViewport = true;
  }

  const res = await state.cdp.send("Page.captureScreenshot", captureParams, sid);
  if (!res || !res.data) throw new Error("Page.captureScreenshot returned empty data");
  const buf = Buffer.from(res.data, "base64");
  mkdirSync(dirname(resolvedPath), { recursive: true });
  writeFileSync(resolvedPath, buf);

  const info = await run(pageInfo).catch(() => ({ url: "", title: "" }));
  emitPiPBrowserEvent("inspect", "网页截图", { title: info?.title || "" }).catch(() => {});

  return json({
    ok: true,
    path: resolvedPath,
    bytes: buf.length,
    fullPage,
    url: info?.url || "",
    title: info?.title || "",
  });
}

async function callTool(name, args = {}) {
  if (name !== "quit" && name !== "tabs" && name !== "snapshot" && name !== "host_tabs") {
    checkEmergencyStop(name);
  }

  // Extension-free everyday host browser tools (never spin up sandbox Chrome unnecessarily)
  if (name === "host_tabs") {
    const res = await listHostBrowserTabs({
      browser: args.browser || "all",
      httpJsonFn: httpJson,
    });
    return json({
      ...res,
      configuredMode: BROWSER_MODE,
      currentMode: state.cdp ? state.attachedMode : "idle",
      hostTarget: state.hostTarget || null,
    });
  }

  if (name === "attach_host_browser") {
    const mode = String(args.mode || "sandbox").trim().toLowerCase();
    if (mode === "sandbox") {
      if (state.attachedMode === "host-cdp" && state.cdp) {
        await cleanupHostAgentSession({
          reason: "switch_to_sandbox",
          closeTabs: true,
          disconnectCdp: true,
        });
      }
      state.explicitSandbox = true;
      state.attachedMode = "sandbox";
      state.hostTarget = null;
      return json({
        ok: true,
        mode: "sandbox",
        message: "Switched to isolated sandbox quiet-browser mode (host browser untouched).",
      });
    }

    if (mode !== "host") {
      throw new Error(`Invalid mode '${mode}' (expected 'sandbox' or 'host')`);
    }

    state.explicitSandbox = false;
    const bid = normalizeBrowserId(args.browser || "chrome");
    const spec = HOST_BROWSERS[bid];
    if (!spec) {
      throw new Error(`Unsupported host browser '${args.browser}' (use chrome|safari|edge|brave)`);
    }
    const running = await detectRunningHostBrowsers();
    if (!running.some((b) => b.id === bid)) {
      throw new Error(`${spec.appName} is not currently running (will not auto-launch host browser).`);
    }

    // 1. Check if full trusted local CDP is already available on the host browser
    const cdp = await probeHostCdp(spec, httpJson, args.cdp_port || null);
    if (cdp && cdp.wsUrl) {
      const alreadyAttached =
        state.attachedMode === "host-cdp" &&
        state.cdp &&
        state.hostTarget &&
        state.hostTarget.browser === bid &&
        Number(state.port) === Number(cdp.port);

      if (!alreadyAttached) {
        if (state.cdp) {
          try {
            state.cdp.ws.close();
          } catch {}
        }
        const ws = connectWs(cdp.wsUrl, { timeoutMs: 25000 });
        await ws.ready;
        state.port = cdp.port;
        state.proc = null; // Never own or terminate user's everyday browser process
        const prevMode = state.attachedMode;
        state.attachedMode = "host-cdp";
        state.hostTarget = {
          browser: bid,
          appName: spec.appName,
          transport: "cdp",
          cdpPort: cdp.port,
          cdpSource: cdp.source,
        };
        await resolveHostProcessMeta(bid, spec);
        try {
          await finishAttach(ws);
        } catch (err) {
          try {
            ws.close();
          } catch {}
          state.attachedMode = prevMode;
          state.hostTarget = null;
          throw err;
        }
      }
      const tabs = await listTabs();
      let selectedTab = null;
      if (args.url_match) {
        const needle = String(args.url_match).toLowerCase();
        const hit = tabs.find((t) => String(t.url || "").toLowerCase().includes(needle));
        if (hit) {
          state.agentTabs.add(hit.targetId);
          await attach(hit.targetId, true);
          selectedTab = { title: hit.title, url: hit.url };
        }
      }
      return json({
        ok: true,
        mode: "host-cdp",
        browser: bid,
        cdpPort: cdp.port,
        cdpSource: cdp.source,
        reusedConnection: alreadyAttached,
        tabsCount: tabs.length,
        selectedTab,
        message: `Hot-attached full trusted CDP to running ${spec.appName} (port ${cdp.port}). Standard navigate/snapshot/click/scroll/drag tools reuse your everyday browser via dedicated background tabs; call attach_host_browser(mode:'sandbox') to switch to isolated sandbox.`,
      });
    }

    // 2. Graceful zero-restart fallback: Apple Events on macOS, clear CDP guide on Windows
    if (IS_WIN) {
      return json({
        ok: false,
        mode: "sandbox",
        browser: bid,
        cdpAvailable: false,
        message: `${spec.appName} is running on Windows without an exposed local CDP endpoint. Open ${spec.inspectUrl || "chrome://inspect/#remote-debugging"} and enable local remote debugging (no restart needed), then call attach_host_browser(mode:'host', browser:'${bid}') again.`,
      });
    }

    state.attachedMode = "host-applescript";
    state.hostTarget = {
      browser: bid,
      appName: spec.appName,
      transport: "applescript",
      window_index: Number(args.window_index || 0),
      tab_index: args.tab_index != null ? Number(args.tab_index) : null,
    };
    await resolveHostProcessMeta(bid, spec);
    syncHostGuard();
    return json({
      ok: true,
      mode: "host-applescript",
      browser: bid,
      target: state.hostTarget,
      cdpAvailable: false,
      message: `Bound ${spec.appName} in zero-restart silent Apple Events mode (no local CDP port exposed). Use \`host_tabs\` and \`host_eval\` to inspect/navigate/eval tabs silently without disturbing your browser. For full CDP snapshot/click, enable chrome://inspect/#remote-debugging or launch with --remote-debugging-port=0.`,
    });
  }

  if (name === "fast_brain_config") {
    const action = String(args.action || "status").trim().toLowerCase();
    if (action === "probe") {
      return json({ ok: true, ...(await probeAvailableFastModels()) });
    }
    if (action === "configure") {
      const saved = saveFastBrainConfig(args);
      return json({
        ok: true,
        action: "configured",
        config: saved,
        message: `Fast-Brain configured: ${saved.provider}/${saved.model} (saved to ${saved.configPath})`,
      });
    }
    if (action === "clear") {
      const cleared = clearFastBrainConfig();
      return json({
        ok: true,
        action: "cleared",
        config: cleared,
        message: "Fast-Brain config cleared; reverted to host main-model-only mode.",
      });
    }
    return json({ ok: true, config: sanitizeFastBrainConfig(readFastBrainConfig()) });
  }

  if (name === "fast_run") {
    const goal = String(args.goal || "").trim();
    if (!goal) throw new Error("goal is required for fast_run");
    const target = String(args.target || "browser").trim().toLowerCase() === "desktop" ? "desktop" : "browser";
    const allowBusiness = Boolean(args.allow_business_actions);
    const forceVision = Boolean(args.vision);
    const configOverrides = {
      provider: args.provider,
      model: args.model,
      base_url: args.base_url,
      max_steps: args.max_steps,
      timeout_sec: args.timeout_sec,
    };

    if (target === "desktop") {
      const pid = Number(args.pid || 0);
      if (!pid) throw new Error("pid is required for fast_run(target='desktop')");
      const winIdx = Number(args.window || 0);
      const bridge = getDesktopBridge();
      let lastExecSummary = "";

      const res = await runFastBrainLoop({
        goal,
        target: "desktop",
        configOverrides,
        allowBusinessActions: allowBusiness,
        dryRun: Boolean(args.dry_run),
        meta: { pid },
        observeState: async () => {
          const obsText = await bridge.callTool("observe", {
            pid,
            window: winIdx,
            mode: forceVision ? "visual" : "auto",
            include_screenshot: false,
            include_ocr: false,
            limit: 120,
            depth: 9,
          });
          const isVisual = forceVision || /channel=visual_stream/i.test(obsText);
          let imageBase64 = null;
          let imageMime = "image/jpeg";
          if (isVisual) {
            const tmpShot = join(tmpdir(), `quiet-fb-desk-${pid}-${Date.now()}.jpg`);
            try {
              await bridge.callTool("shot", { pid, window: winIdx, path: tmpShot });
              if (existsSync(tmpShot)) {
                imageBase64 = readFileSync(tmpShot).toString("base64");
              }
            } catch {} finally {
              try { rmSync(tmpShot, { force: true }); } catch {}
            }
          }
          const firstLine = obsText.split("\n")[0] || "";
          const appMatch = firstLine.match(/^observe:\s+(.+?)\s+pid=/);
          return {
            channel: isVisual ? "visual_stream" : "semantic_ax",
            text: obsText,
            signature: obsText.slice(0, 500),
            imageBase64,
            imageMime,
            lastExecSummary,
            context: { appName: appMatch ? appMatch[1] : "", title: firstLine },
          };
        },
        executeAction: async (act) => {
          const op = String(act.op || "").trim().toLowerCase();
          let out = "";
          if (op === "wait_change" || op === "wait_text") {
            out = await bridge.callTool("batch", {
              pid,
              window: winIdx,
              final_delta: false,
              steps: [act],
            });
          } else {
            const payload = { ...act };
            delete payload.op;
            delete payload.label;
            if (!payload.pid) payload.pid = pid;
            if (payload.window === undefined) payload.window = winIdx;
            out = await bridge.callTool(op, payload);
          }
          lastExecSummary = `${op} -> ${String(out).replace(/\s+/g, " ").slice(0, 140)}`;
          return out;
        },
      });
      return json(res);
    }

    // Browser target: reuse current CDP session directly
    await ensureBrowser();
    let lastExecSummary = "";
    const res = await runFastBrainLoop({
      goal,
      target: "browser",
      configOverrides,
      allowBusinessActions: allowBusiness,
      dryRun: Boolean(args.dry_run),
      meta: { pid: state.attachedMode === "host-cdp" ? state.hostBrowserPid : getBrowserMeta().pid },
      observeState: async () => {
        const snap = await run(pageCompactSnapshot, 150);
        const isVisual = forceVision || snap?.channel === "visual_canvas";
        let imageBase64 = null;
        if (isVisual) {
          try {
            const sid = await activeSession();
            const shot = await state.cdp.send("Page.captureScreenshot", { format: "jpeg", quality: 60 }, sid);
            if (shot?.data) imageBase64 = shot.data;
          } catch {}
        }
        const lines = [
          `URL: ${snap?.url || ""}`,
          `TITLE: ${snap?.title || ""}`,
          `CHANNEL: ${snap?.channel || "semantic_dom"} (${snap?.total || 0} interactive)`,
          ...(snap?.items || []).slice(0, 120).map((it) => it.line),
        ];
        return {
          channel: snap?.channel || "semantic_dom",
          text: lines.join("\n"),
          signature: `${snap?.url}|${snap?.title}|${snap?.total}|${(snap?.items || []).slice(0, 15).map((i) => i.sig).join(",")}`,
          imageBase64,
          imageMime: "image/jpeg",
          lastExecSummary,
          context: { url: snap?.url || "", title: snap?.title || "" },
        };
      },
      executeAction: async (act) => {
        const op = String(act.op || "").trim().toLowerCase();
        const macroSet = new Set(["find_click", "find_type", "wait_text", "wait_selector", "wait_change", "if_exists"]);
        let r;
        if (macroSet.has(op)) {
          r = await executeBatch({ steps: [act], stop_on_error: true, final_delta: false });
        } else {
          const payload = { ...act, _inBatch: true, delta: false };
          delete payload.op;
          delete payload.label;
          r = await callTool(op, payload);
        }
        const txt = (r?.content || []).map((c) => c.text || "").join(" ");
        lastExecSummary = `${op} -> ${txt.replace(/\s+/g, " ").slice(0, 140)}`;
        return txt;
      },
    });
    return json(res);
  }

  if (name === "host_eval") {
    const bound = state.hostTarget || {};
    const targetBid = normalizeBrowserId(args.browser || bound.browser || "chrome");
    const targetSpec = HOST_BROWSERS[targetBid] || HOST_BROWSERS.chrome;
    if (!state.hostBrowserPid && targetSpec) {
      await resolveHostProcessMeta(targetBid, targetSpec);
    }
    const prevMode = state.attachedMode;
    if (state.attachedMode === "sandbox" && targetSpec) {
      // Ensure host focus guard protects direct host_eval calls even before attach_host_browser
      writeActionShieldLease({
        durationMs: 2600,
        pid: state.hostBrowserPid || 0,
        bundleId: targetSpec.bundleId || "com.google.Chrome",
        reason: "host_eval",
      });
    } else {
      armActionShield("host_eval", 2600);
    }
    const res = await executeHostBrowserAction({
      browser: args.browser || bound.browser || "chrome",
      window_index: args.window_index != null ? args.window_index : (bound.window_index || 0),
      tab_index: args.tab_index !== undefined ? args.tab_index : bound.tab_index,
      action: args.action || "read_text",
      expression: args.expression || "",
      url: args.url || "",
      httpJsonFn: httpJson,
      cdp_port: args.cdp_port || bound.cdpPort || null,
    });
    if (prevMode !== "sandbox") armActionShield("host_eval_post", 1200);
    if (!res.ok) throw new Error(res.error || "host_eval failed");
    return json(res);
  }

  if (name !== "quit") await ensureBrowser();

  switch (name) {
    case "navigate": {
      const url = String(args.url || "").trim();
      if (!/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(url))
        throw new Error("url must be absolute, e.g. https://example.com");
      armActionShield("cdp_navigate", 2600);
      const sid = await activeSession();
      armActionShield("cdp_navigate_go", 2200);
      let hostLabel = url;
      try { hostLabel = new URL(url).hostname || url; } catch {}
      emitPiPBrowserEvent("inspect", `打开 ${hostLabel}`).catch(() => {});
      if (state.active) state.tabSnapshots.delete(state.active);
      await state.cdp.send("Page.navigate", { url }, sid);
      const ok = await waitForLoad();
      armActionShield("cdp_navigate_post", 1200);
      const info = await run(pageInfo);
      emitPiPBrowserEvent("inspect", `已加载 ${hostLabel}`, { title: info?.title || hostLabel }).catch(() => {});
      const wantDelta = args.delta !== false && !args._inBatch;
      const delta = wantDelta ? await computeActionDelta() : null;
      return text(
        delta
          ? `${ok ? "loaded" : "load timed out (page may still be usable)"}\n${JSON.stringify({ ...info, delta })}`
          : `${ok ? "loaded" : "load timed out (page may still be usable)"}\n${JSON.stringify(info)}`,
      );
    }
    case "snapshot": {
      const want = Number(args.limit);
      const limit = Math.min(1000, Math.max(1, Number.isFinite(want) && want > 0 ? want : 300));
      const s = await run(pageSnapshot, limit);
      if (state.active) recordTabSnapshotFromFull(state.active, s);
      emitPiPBrowserEvent("inspect", "读取页面快照", { title: s?.title || "" }).catch(() => {});
      return text(formatSnapshot(s, args.text));
    }
    case "click":
      return executeClick(args);
    case "type": {
      const cleanRef = String(args.ref || "").replace(/^@/, "");
      const txt = String(args.text == null ? "" : args.text);
      const wantDelta = args.delta !== false && !args._inBatch;
      armActionShield(args.submit ? "cdp_type_submit" : "cdp_type", args.submit ? 2500 : 1500);
      let fx = null;
      if (CURSOR_ENABLED) {
        try {
          fx = await run(pageCursorFx, cleanRef, "type", `输入 ${txt.length} 字符`, CURSOR_COLOR);
        } catch {}
      }
      emitPiPBrowserEvent("set", `输入 ${txt.length} 字符`, {
        title: fx?.title || "",
        relRect: fx?.relRect,
        chromeOffset: fx?.chromeOffset,
      }).catch(() => {});
      const r = await run(pageType, cleanRef, txt, Boolean(args.submit));
      armActionShield("cdp_type_post", 1200);
      await waitSettled(
        r.submitted
          ? { quietMs: 75, initialIdleMs: 130, maxWaitMs: 850 }
          : { quietMs: 40, initialIdleMs: 55, maxWaitMs: 220 }
      );
      const delta = wantDelta ? await computeActionDelta() : null;
      return json(delta ? { ...r, delta } : r);
    }
    case "press": {
      const key = String(args.key || "Enter");
      const wantDelta = args.delta !== false && !args._inBatch;
      markExpectNewTab(3000);
      armActionShield("cdp_press", 1800);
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
      await waitSettled({ quietMs: 55, initialIdleMs: 80, maxWaitMs: 400 });
      const delta = wantDelta ? await computeActionDelta() : null;
      return json(delta ? { ...r, delta } : r);
    }
    case "scroll":
      return executeScroll(args);
    case "drag":
      return executeDrag(args);
    case "wait": {
      const seconds = Math.min(120, Math.max(0.1, Number(args.seconds || 10)));
      if (!args.selector && !args.text) {
        await sleep(seconds * 1000);
        return text(`waited ${seconds}s`);
      }
      const w = await run(
        pageWaitCondition,
        args.selector || "",
        args.text || "",
        Boolean(args.absent),
        Math.round(seconds * 1000)
      );
      if (w && w.matched) {
        return text(
          `${args.absent ? "disappeared" : "appeared"} in ${w.elapsedMs}ms: ${args.selector || args.text}`
        );
      }
      return text(
        `timeout: ${args.selector || args.text} did not ${args.absent ? "disappear" : "appear"} within ${seconds}s`
      );
    }
    case "eval": {
      markExpectNewTab(3000);
      armActionShield("cdp_eval", 1800);
      const v = await evaluate(String(args.code || ""));
      return text(typeof v === "string" ? v : JSON.stringify(v, null, 2));
    }
    case "back": {
      armActionShield("cdp_back", 2000);
      if (state.active) state.tabSnapshots.delete(state.active);
      await evaluate("history.back()");
      await sleep(120);
      const ok = await waitForLoad();
      armActionShield("cdp_back_post", 1000);
      const info = await run(pageInfo);
      const wantDelta = args.delta !== false && !args._inBatch;
      const delta = wantDelta ? await computeActionDelta() : null;
      return text(
        delta
          ? `${ok ? "loaded" : "load timed out"}\n${JSON.stringify({ ...info, delta })}`
          : `${ok ? "loaded" : "load timed out"}\n${JSON.stringify(info)}`
      );
    }
    case "tabs": {
      const action = String(args.action || "list");
      const tabs = await listTabs();
      if (action === "list")
        return json(
          tabs.map((t, i) => ({
            index: i,
            title: t.title,
            url: t.url,
            active: t.targetId === state.active,
            agentTab: state.agentTabs.has(t.targetId),
          })),
        );
      if (action === "switch") {
        const t = tabs[Number(args.index || 0)];
        if (!t) throw new Error(`no tab at index ${args.index}`);
        state.agentTabs.add(t.targetId);
        const sid = await attach(t.targetId, true);
        if (!sid) throw new Error("could not switch to that tab");
        await sleep(35);
        return text(`switched to tab ${args.index}: ${t.url}`);
      }
      if (action === "new") {
        const url = String(args.url || "about:blank");
        markExpectNewTab(3500);
        armActionShield("cdp_tab_new", 2600);
        const targetId =
          state.attachedMode === "host-cdp"
            ? await createHostAgentTab(state.cdp, url)
            : (await state.cdp.send("Target.createTarget", { url, background: true })).targetId;
        state.agentTabs.add(targetId);
        await attach(targetId, true);
        await waitForLoad();
        armActionShield("cdp_tab_new_post", 1200);
        return text(`opened ${url}`);
      }
      if (action === "close") {
        const t = tabs[Number(args.index || 0)];
        if (!t) throw new Error(`no tab at index ${args.index}`);
        armActionShield("cdp_tab_close", 1500);
        await state.cdp.send("Target.closeTarget", { targetId: t.targetId });
        state.sessions.delete(t.targetId);
        state.agentTabs.delete(t.targetId);
        state.hostOwnedAgentTabs.delete(t.targetId);
        if (state.active === t.targetId) state.active = null;
        if (state.attachedMode === "host-cdp" && state.hostOwnedAgentTabs.size === 0) {
          await cleanupHostAgentSession({
            reason: "last_agent_tab_closed",
            closeTabs: false,
            disconnectCdp: false,
          });
        }
        return text(`closed tab ${args.index}`);
      }
      throw new Error(`unknown action: ${action}`);
    }
    case "batch":
      return executeBatch(args);
    case "screenshot":
      return executeScreenshot(args);
    case "quit": {
      // Safety guard: never terminate user's everyday host browser on quit!
      if (state.attachedMode === "host-cdp" || state.attachedMode === "host-applescript") {
        await cleanupHostAgentSession({
          reason: "quit_host",
          closeTabs: true,
          disconnectCdp: true,
        });
        state.explicitSandbox = false;
        return text("detached from host everyday browser safely (agent offscreen tabs closed, browser left running)");
      }
      try {
        if (state.cdp) await state.cdp.send("Browser.close").catch(() => {});
      } catch {}
      await sleep(300);
      try {
        state.cdp && state.cdp.ws.close();
      } catch {}
      if (state.proc) {
        await terminateProcess(state.proc.pid, 0);
      }
      try {
        rmSync(join(PROFILE, "DevToolsActivePort"), { force: true });
      } catch {}
      state.cdp = null;
      state.port = null;
      state.proc = null;
      state.sessions.clear();
      state.agentTabs.clear();
      state.hostOwnedAgentTabs.clear();
      state.active = null;
      state.explicitSandbox = false;
      removeVdisplayLease(HOST_VDISPLAY_LEASE_KEY);
      if (!IS_WIN) {
        await maybeStopIdleVdisplay({ reason: "quit_sandbox" });
      }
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
            serverInfo: { name: "quiet-browser", version: PLUGIN_VERSION },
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
        const toolName = params && params.name;
        state.inFlightToolCalls += 1;
        if (state.attachedMode === "host-cdp" && toolName !== "quit" && toolName !== "host_tabs") {
          refreshHostVdisplayLease(`tool_${toolName}`);
        }
        try {
          const result = await callTool(toolName, (params && params.arguments) || {});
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
        } finally {
          state.inFlightToolCalls = Math.max(0, state.inFlightToolCalls - 1);
          if (state.attachedMode === "host-cdp" && toolName !== "quit" && toolName !== "host_tabs") {
            refreshHostVdisplayLease(`tool_done_${toolName}`);
            scheduleHostIdleCleanup();
          }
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
  clearHostIdleTimer();
  if (state.attachedMode === "host-cdp") {
    try {
      await Promise.race([
        cleanupHostAgentSession({
          reason: "mcp_shutdown",
          closeTabs: true,
          disconnectCdp: true,
        }),
        sleep(2500),
      ]);
    } catch {}
    removeVdisplayLease(HOST_VDISPLAY_LEASE_KEY);
    if (!IS_WIN) {
      await maybeStopIdleVdisplay({ reason: "mcp_shutdown_fallback" }).catch(() => {});
    }
    process.exit(0);
  }
  removeVdisplayLease(HOST_VDISPLAY_LEASE_KEY);
  // 静默模式下的 Chrome 是常驻的共享实例（虚拟屏 + 守护进程），
  // 这里绝不能 Browser.close / kill，否则下一条工具调用就得重建一整套。
  if (QUIET) {
    try { state.cdp && state.cdp.ws.close(); } catch {}
    if (!IS_WIN) {
      await maybeStopIdleVdisplay({ reason: "mcp_quiet_shutdown" }).catch(() => {});
    }
    process.exit(0);
  }
  try {
    if (state.cdp) await state.cdp.send("Browser.close", {}, undefined, 3000).catch(() => {});
  } catch {}
  await sleep(200);
  try {
    state.cdp && state.cdp.ws.close();
  } catch {}
  if (state.proc) await terminateProcess(state.proc.pid);
  if (!IS_WIN) {
    await maybeStopIdleVdisplay({ reason: "mcp_shutdown" }).catch(() => {});
  }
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
