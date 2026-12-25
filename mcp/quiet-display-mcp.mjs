#!/usr/bin/env node
/**
 * quiet-display-mcp — 静默虚拟显示器 + 任意 GUI App 隔离守护 + 静默 Chrome 生命周期管理。
 *
 * 相比原版 Pi quietchrome 的核心升级：
 *   1. 对角防误入坐标：虚拟屏自动放置在物理屏右下对角偏移 (maxRightX + 120, maxBottomY + 120)，
 *      如果认领到旧版紧挨右边缘 (y == 0) 的虚拟屏，会自动通过 `quietwin reposition` 将其挪到斜对角安全区并重启守护！
 *   2. 零 `swift -e` 编译开销：所有屏幕/前台查询全部走编译好的 `bin/quietwin`，耗时从 ~2s 降到 <10ms。
 *   3. 支持任意原生 GUI App 静默启动与关押：`quiet_launch_app` / `quiet_confine_app` / `quiet_release_app`。
 *   4. 无硬编码 Pi Agent Node 依赖：直接复用 `process.execPath`，且子进程 pipe 全部显式 destroy 防挂死。
 *   5. Windows 10/11：没有 CGVirtualDisplay 时退化为物理屏外的逻辑沙盒（WindowsOffscreenSandbox），
 *      由 `quietwin.exe` 负责启动、移动窗口与按调试端口反查浏览器 PID。
 */

import { createInterface } from "node:readline";
import { spawn, execFile, execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync, rmSync } from "node:fs";
import { promisify } from "node:util";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  IS_WIN,
  QWIN,
  PLUGIN_ROOT,
  PLUGIN_VERSION,
  resolveBrowserInfo,
  pidAlive,
  terminateProcess,
  pauseMarkerPath,
  sendCursorIpc,
  dismissBuiltinBrowserDialogs,
  connectWs,
  isInternalModalDialogUrl,
  VDISPLAY_DEFAULT_IDLE_SEC,
  writeVdisplayLease,
  removeVdisplayLease,
  listLiveVdisplayLeases,
  clearAllVdisplayLeases,
  findRunningVdisplayPids,
  maybeStopIdleVdisplay,
} from "./platform.mjs";

const execFileP = promisify(execFile);
const __dirname = dirname(fileURLToPath(import.meta.url));
const BIN_DIR = join(PLUGIN_ROOT, "bin");
const VDISP = join(BIN_DIR, "vdisplay");
const UID_NUM = typeof process.getuid === "function" ? process.getuid() : 0;

// 与 ~/.pi/agent/quietchrome 共享状态目录，做到无缝认领与复用同一个常驻虚拟屏/静默 Chrome，绝不多占 CGVirtualDisplay 槽位！
const STATE_DIR = join(homedir(), ".pi", "agent", "quietchrome");
const STATE = join(STATE_DIR, "state.json");
const APPS_STATE = join(STATE_DIR, "confined-apps.json");
const LOGDIR = join(STATE_DIR, "logs");

const SANDBOX_NAME = "WindowsOffscreenSandbox";
const PIP_ENABLED = !["0", "false", "off", "no"].includes(
  String(process.env.QUIET_PIP || "auto").trim().toLowerCase()
);

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const log = (...a) => console.error("[quiet-display]", ...a);

function collectPauseKeys(target, pid, hwnds = []) {
  const keys = new Set();
  const numPid = Number(pid);
  if (numPid > 0) keys.add(String(numPid));
  const targetStr = String(target || "").trim();
  if (targetStr) keys.add(targetStr);
  for (const wid of hwnds || []) {
    const numWid = Number(wid);
    if (numWid > 0) keys.add(`wid_${numWid}`);
  }
  return Array.from(keys);
}

function isPausedOnMain(target, pid, hwnds = []) {
  for (const key of collectPauseKeys(target, pid, hwnds)) {
    if (existsSync(pauseMarkerPath(key))) return true;
    if (!IS_WIN && existsSync(`/tmp/quiet-win-pause-${UID_NUM}-${key}`)) return true;
  }
  return false;
}

function clearPausedMarkers(target, pid, hwnds = []) {
  for (const key of collectPauseKeys(target, pid, hwnds)) {
    try { rmSync(pauseMarkerPath(key), { force: true }); } catch {}
    if (!IS_WIN) {
      try { rmSync(`/tmp/quiet-win-pause-${UID_NUM}-${key}`, { force: true }); } catch {}
    }
  }
}

async function notifyPiP(payloadObj, autoLaunch = true) {
  if (!PIP_ENABLED) return null;
  try {
    return await sendCursorIpc(payloadObj, { timeoutMs: 250, autoLaunch, rootDir: PLUGIN_ROOT });
  } catch {
    return null;
  }
}

function isBrowserApp(target, label = "") {
  return /chrome|msedge|edge|firefox|brave|arc|opera|vivaldi/i.test(`${target || ""} ${label || ""}`);
}

function browserDisplayName(kind) {
  return kind === "edge" ? "Microsoft Edge" : "Google Chrome";
}

function inferBrowserKindFromState(st) {
  if (!st) return null;
  if (st.browserKind === "edge" || st.browserKind === "chrome") return st.browserKind;
  if (st.profile && /edge-profile/i.test(String(st.profile))) return "edge";
  if (st.browserBin && /msedge|microsoft edge/i.test(String(st.browserBin))) return "edge";
  return "chrome";
}

async function waitPidExit(pid, timeoutMs = 3000) {
  if (!pid || pid <= 0) return;
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (!pidAlive(pid)) return;
    await sleep(100);
  }
}

function readJson(path, fallback = null) {
  try { return JSON.parse(readFileSync(path, "utf8")); } catch { return fallback; }
}

function writeJson(path, data) {
  mkdirSync(STATE_DIR, { recursive: true });
  writeFileSync(path, JSON.stringify(data, null, 2));
}

function parseJsonOutput(text) {
  const t = String(text || "").trim();
  if (!t) return null;
  try { return JSON.parse(t); } catch { return null; }
}

async function sh(cmd, args, opts = {}) {
  try {
    const r = await execFileP(cmd, args, { timeout: 15000, windowsHide: true, ...opts });
    return { ok: true, out: (r.stdout || "").trim(), err: (r.stderr || "").trim() };
  } catch (e) {
    return { ok: false, out: (e.stdout || "").trim(), err: (e.stderr || e.message || "").trim() };
  }
}

function shSync(cmd, args) {
  try {
    return execFileSync(cmd, args, { timeout: 6000, encoding: "utf8", windowsHide: true }).trim();
  } catch {
    return "";
  }
}

async function getScreens() {
  const r = await sh(QWIN, ["screens"]);
  if (!r.ok || !r.out) return [];
  try { return JSON.parse(r.out); } catch { return []; }
}

async function getFrontmost() {
  const r = await sh(QWIN, ["frontmost"]);
  if (!r.ok || !r.out) return { name: "?", pid: -1 };
  try { return JSON.parse(r.out); } catch { return { name: "?", pid: -1 }; }
}

function computeSafeOrigin(screens) {
  const physical = screens.filter((s) => !s.isVirtual);
  if (!physical.length) return { x: 1600, y: 1050, maxRightX: 1470, maxBottomY: 956 };
  let maxRightX = 0;
  let maxBottomY = 0;
  for (const s of physical) {
    if (s.x + s.w > maxRightX) maxRightX = s.x + s.w;
    if (s.y + s.h > maxBottomY) maxBottomY = s.y + s.h;
  }
  if (!IS_WIN) return { x: maxRightX + 120, y: maxBottomY + 120, maxRightX, maxBottomY };
  // Windows 允许窗口放到物理桌面包围盒之外很远的位置；留 2000px 空隙并限制在虚拟屏坐标上限内。
  return {
    x: Math.min(maxRightX + 2000, 28000),
    y: Math.min(maxBottomY + 2000, 28000),
    maxRightX,
    maxBottomY,
  };
}

function isDiagonalSafe(vScreen, safe) {
  // macOS WindowServer clamps contiguous display space to touch at the corner (maxRightX, maxBottomY),
  // which already shares ZERO horizontal or vertical edge with the physical screen (only a single 0px corner point),
  // so the mouse cursor cannot slide across the right or bottom edge into the virtual display.
  return vScreen.x >= safe.maxRightX && vScreen.y >= safe.maxBottomY;
}

const DISPLAY_ENSURE_LEASE_KEY = `display-ensure-${process.pid}`;

async function findRunningVdisplayPid() {
  if (IS_WIN) return null;
  const pids = findRunningVdisplayPids();
  return pids[0] || null;
}

/**
 * 确保隔离区域就绪：
 *   - macOS 使用 vdisplay 创建的 CGVirtualDisplay；
 *   - Windows 复用系统里已有的虚拟显示器，没有则返回物理屏外的逻辑沙盒。
 */
async function ensureVirtualDisplay(width = 1920, height = 1080) {
  let screens = await getScreens();
  const safe = computeSafeOrigin(screens);

  if (IS_WIN) {
    const vScreen = screens.find((s) => s.isVirtual);
    // 外部虚拟显示器只要紧贴物理屏边缘，鼠标就会误滑进去，因此必须同时满足对角安全才复用。
    if (vScreen && isDiagonalSafe(vScreen, safe)) {
      return {
        mode: "vdisplay",
        reused: true,
        pid: null,
        displayID: vScreen.displayID,
        originX: vScreen.x,
        originY: vScreen.y,
        width: vScreen.w,
        height: vScreen.h,
        name: vScreen.name,
        diagonalSafe: true,
        mainRightX: safe.maxRightX,
        mainBottomY: safe.maxBottomY,
      };
    }
    return {
      mode: "offscreen-sandbox",
      reused: true,
      pid: null,
      displayID: null,
      originX: safe.x,
      originY: safe.y,
      width,
      height,
      name: SANDBOX_NAME,
      diagonalSafe: true,
      mainRightX: safe.maxRightX,
      mainBottomY: safe.maxBottomY,
    };
  }

  const existingState = readJson(STATE);

  let vPid = (existingState?.vdisplayPid && pidAlive(existingState.vdisplayPid))
    ? existingState.vdisplayPid
    : await findRunningVdisplayPid();

  let vScreen = screens.find((s) => s.isVirtual);

  if (vPid && vScreen) {
    // 检查是否还是旧版 y=0 紧贴右边缘的危险位置；如果是，动态挪到斜对角安全区！
    if (!isDiagonalSafe(vScreen, safe) && vScreen.displayID) {
      log(`repositioning virtual display ${vScreen.displayID} from (${vScreen.x},${vScreen.y}) to diagonal safe (${safe.x},${safe.y})`);
      const rep = await sh(QWIN, ["reposition", String(vScreen.displayID), String(safe.x), String(safe.y)]);
      if (rep.ok) {
        screens = await getScreens();
        vScreen = screens.find((s) => s.displayID === vScreen.displayID) || vScreen;
      }
    }
    writeVdisplayLease({
      key: DISPLAY_ENSURE_LEASE_KEY,
      kind: "display-ensure",
      ttlMs: 45000,
      pid: process.pid,
      reason: "ensure_reuse_vdisplay",
    });
    return {
      mode: "vdisplay",
      reused: true,
      pid: vPid,
      displayID: vScreen.displayID,
      originX: vScreen.x,
      originY: vScreen.y,
      width: vScreen.w,
      height: vScreen.h,
      name: vScreen.name,
      diagonalSafe: isDiagonalSafe(vScreen, safe),
      mainRightX: safe.maxRightX,
      mainBottomY: safe.maxBottomY,
    };
  }

  if (!existsSync(VDISP)) throw new Error(`vdisplay binary missing: ${VDISP}`);
  mkdirSync(LOGDIR, { recursive: true });

  const created = await new Promise((resolve) => {
    const p = spawn(
      VDISP,
      ["--width", String(width), "--height", String(height), "--x", String(safe.x), "--y", String(safe.y)],
      { stdio: ["ignore", "pipe", "pipe"], detached: true, windowsHide: true }
    );
    let buf = "";
    let settled = false;
    const release = () => {
      try { p.stdout.removeAllListeners(); p.stdout.destroy(); } catch {}
      try { p.stderr.removeAllListeners(); p.stderr.destroy(); } catch {}
    };
    const finish = (v) => {
      if (settled) return;
      settled = true;
      release();
      resolve(v);
    };
    const timer = setTimeout(() => {
      if (!settled) {
        try { p.kill("SIGKILL"); } catch {}
        finish({ error: "vdisplay did not report within 15s: " + buf.slice(0, 400) });
      }
    }, 15000);
    p.stdout.on("data", (d) => {
      buf += d.toString();
      const m = buf.match(/displayID=(\d+)/);
      const b = buf.match(/bounds=(-?\d+),(-?\d+) (\d+)x(\d+)/);
      if (m && b) {
        clearTimeout(timer);
        finish({
          pid: p.pid,
          displayID: Number(m[1]),
          originX: Number(b[1]),
          originY: Number(b[2]),
          width: Number(b[3]),
          height: Number(b[4]),
        });
      }
    });
    p.stderr.on("data", (d) => { buf += d.toString(); });
    p.on("exit", (code) => {
      clearTimeout(timer);
      if (!settled) finish({ error: `vdisplay exited (${code}): ${buf.slice(0, 400)}` });
    });
    p.unref();
  });

  if (created.error) throw new Error(created.error);
  try { writeFileSync(join(LOGDIR, "vdisplay.log"), JSON.stringify(created, null, 2)); } catch {}
  writeVdisplayLease({
    key: DISPLAY_ENSURE_LEASE_KEY,
    kind: "display-ensure",
    ttlMs: 45000,
    pid: process.pid,
    reason: "ensure_created_vdisplay",
  });

  return {
    mode: "vdisplay",
    reused: false,
    ...created,
    diagonalSafe: true,
    mainRightX: safe.maxRightX,
    mainBottomY: safe.maxBottomY,
  };
}

const GUARD_DIR = `/tmp/quiet-win-guard-${UID_NUM}`;
function writeLaunchLease(bundleId, mode = "vdisplay", graceMs = 5000, reason = "mcp_pre_arm") {
  if (IS_WIN || !bundleId) return;
  try {
    mkdirSync(GUARD_DIR, { recursive: true, mode: 0o700 });
    const now = Date.now();
    const safe = String(bundleId).replaceAll("/", "_");
    writeFileSync(
      join(GUARD_DIR, `${safe}.json`),
      JSON.stringify({
        version: 1,
        bundleId,
        mode,
        startedAtMs: now,
        suppressRecallUntilMs: now + graceMs + 2000,
        beforeFrontPid: -1,
        reason,
      }),
      { mode: 0o600 }
    );
  } catch {}
}

function spawnGuard(target, disp, bundleId = "") {
  const args =
    !IS_WIN && bundleId
      ? [
          "watchdisp",
          "--bundle",
          String(bundleId),
          String(disp.originX),
          String(disp.originY),
          String(disp.width),
          String(disp.height),
          "0.3",
        ]
      : [
          "watchdisp",
          String(target),
          String(disp.originX),
          String(disp.originY),
          String(disp.width),
          String(disp.height),
          IS_WIN ? "0.5" : "0.3",
        ];
  const p = spawn(QWIN, args, { stdio: "ignore", detached: true, windowsHide: true });
  p.unref();
  return p.pid;
}

async function confineToDisplay(target, disp) {
  const r = await sh(QWIN, [
    "moveinto",
    String(target),
    String(disp.originX),
    String(disp.originY),
    String(disp.width),
    String(disp.height),
  ]);
  if (!r.ok) return { moved: 0, err: r.err };
  const m = r.out.match(/confined (\d+)/);
  return { moved: m ? Number(m[1]) : 0, err: "" };
}

async function windowsOf(pid) {
  const r = await sh(QWIN, ["windows", String(pid)]);
  if (!r.ok || !r.out) return [];
  return r.out
    .split("\n")
    .filter((l) => l.includes("wid="))
    .map((l) => {
      const wid = Number((l.match(/wid=(\d+)/) || [])[1] || 0);
      const onscreen = l.includes("onscreen=yes");
      const m = l.match(/pos=(-?\d+),(-?\d+)\s+size=(\d+)x(\d+)/);
      return {
        wid,
        onscreen,
        x: m ? +m[1] : 0,
        y: m ? +m[2] : 0,
        w: m ? +m[3] : 0,
        h: m ? +m[4] : 0,
      };
    })
    .filter((w) => w.wid > 0);
}

function readDevToolsPort(profile) {
  try {
    const t = readFileSync(join(profile, "DevToolsActivePort"), "utf8").split("\n")[0].trim();
    const p = Number(t);
    return p > 0 ? p : null;
  } catch {
    return null;
  }
}

function pidFromOutput(text) {
  const j = parseJsonOutput(text);
  if (j) {
    for (const k of ["pid", "browserPid", "ownerPid", "launchedPid"]) {
      const p = Number(j[k]);
      if (p > 0) return p;
    }
    if (Array.isArray(j.ownerPids)) {
      const p = Number(j.ownerPids[0]);
      if (p > 0) return p;
    }
  }
  const m = String(text || "").match(/\d+/);
  return m ? Number(m[0]) : null;
}

async function chromePidByProfile(profile) {
  if (IS_WIN) {
    const port = readDevToolsPort(profile);
    if (!port) return null;
    const r = await sh(QWIN, ["pid-by-port", String(port)]);
    if (!r.ok || !r.out) return null;
    return pidFromOutput(r.out);
  }
  const r = await sh("/usr/bin/pgrep", ["-f", `user-data-dir=${profile}`]);
  if (!r.ok || !r.out) return null;
  const pids = r.out.split("\n").map((x) => Number(x.trim())).filter((n) => n > 0);
  for (const pid of pids) {
    const cmd = shSync("/bin/ps", ["-p", String(pid), "-o", "command="]);
    if (!cmd || cmd.includes("--type=")) continue;
    if (cmd.includes(`user-data-dir=${profile}`)) return pid;
  }
  return null;
}

async function portAlive(port) {
  if (!port) return false;
  try {
    const res = await fetch(`http://127.0.0.1:${port}/json/version`, {
      signal: AbortSignal.timeout(2000),
    });
    return res.ok;
  } catch {
    return false;
  }
}

async function chromePort(profile) {
  for (let i = 0; i < 40; i++) {
    const p = readDevToolsPort(profile);
    if (p) return p;
    await sleep(250);
  }
  return null;
}

/** 等待端口文件出现，并确认 DevTools HTTP 端点真的存活（避免认领上一个 Chrome 留下的陈旧端口）。 */
async function waitLiveChromePort(profile) {
  for (let i = 0; i < 40; i++) {
    const p = readDevToolsPort(profile);
    if (p && (await portAlive(p))) return p;
    await sleep(250);
  }
  return null;
}

/**
 * 同步更新所有受控进程（Chrome/Edge + 其他隔离 App）的守护进程坐标（例如虚拟屏刚迁移到对角安全区之后）。
 */
async function refreshGuardForPid(target, oldGuardPid, disp, respectUserMainView = false) {
  if (oldGuardPid && pidAlive(oldGuardPid)) {
    await terminateProcess(oldGuardPid, 0);
  }
  const numTarget = Number(target);
  if (!(respectUserMainView && isPausedOnMain(numTarget > 0 ? null : target, numTarget > 0 ? numTarget : null))) {
    await confineToDisplay(target, disp);
  }
  return spawnGuard(target, disp);
}

function guardTargetFrom(info, fallback) {
  if (info?.guardTarget) return String(info.guardTarget);
  const hwnds = Array.isArray(info?.hwnds) ? info.hwnds : [];
  if (hwnds.length) return hwnds.map((h) => "hwnd:" + h).join(",");
  if (Array.isArray(info?.ownerPids) && info.ownerPids.length) return String(info.ownerPids[0]);
  return String(fallback);
}

async function stopPreviousBrowserForSwitch(prev) {
  if (!prev) return;
  let oldPid = prev.chromePid;
  if ((!oldPid || !pidAlive(oldPid)) && prev.profile) {
    oldPid = await chromePidByProfile(prev.profile);
  }
  if (prev.guardPid && pidAlive(prev.guardPid)) {
    await terminateProcess(prev.guardPid, 0);
  }
  if (oldPid && oldPid > 0) {
    await notifyPiP({ cmd: "pip", action: "remove_pid", pid: oldPid }, false);
    if (pidAlive(oldPid)) {
      await terminateProcess(oldPid, 1000);
      await waitPidExit(oldPid, 3000);
    }
    clearPausedMarkers(null, oldPid);
  }
  if (prev.profile) {
    try { rmSync(join(prev.profile, "DevToolsActivePort"), { force: true }); } catch {}
  }
}

export async function quietStart(opts = {}) {
  const size = opts.size || "1280x860";
  const [vw, vh] = size.split("x").map(Number);
  const prev = readJson(STATE);
  const prevKind = inferBrowserKindFromState(prev);

  const hasEnvBrowser = Boolean(
    process.env.QUIET_BROWSER || process.env.PI_BROWSER_BIN || process.env.PI_BROWSER_CHROME
  );
  const prevAlive = Boolean(
    prev && ((prev.chromePid && pidAlive(prev.chromePid)) || (prev.profile && (await chromePidByProfile(prev.profile))))
  );

  let prefBrowser = String(opts.browser || "auto").trim().toLowerCase();
  if (!["auto", "chrome", "edge"].includes(prefBrowser)) prefBrowser = "auto";
  if (opts.browser === undefined && !hasEnvBrowser && prevAlive && prevKind) {
    prefBrowser = prevKind;
  }

  const browserInfo = resolveBrowserInfo(prefBrowser);
  const browserBin = browserInfo.bin;
  const browserKind = browserInfo.kind;
  const defaultProfile = join(STATE_DIR, browserKind === "edge" ? "edge-profile" : "profile");
  const profile = opts.profile || defaultProfile;
  const url = opts.url || "about:blank";

  const switchedBrowser = Boolean(prev && prevAlive && prevKind && prevKind !== browserKind);
  if (switchedBrowser) {
    await stopPreviousBrowserForSwitch(prev);
  }

  mkdirSync(profile, { recursive: true });
  const disp = await ensureVirtualDisplay(Math.max(1920, (vw || 1280) + 80), Math.max(1080, (vh || 860) + 80));

  let pid = await chromePidByProfile(profile);
  const freshlyLaunched = !pid;
  const beforeFront = await getFrontmost();
  let port = null;

  if (!pid) {
    // 陈旧的端口文件会让等待逻辑误认领上一个浏览器实例的端口。
    try { rmSync(join(profile, "DevToolsActivePort"), { force: true }); } catch {}

    const args = [
      `--user-data-dir=${profile}`,
      "--no-first-run",
      "--no-default-browser-check",
      "--remote-debugging-port=0",
      `--window-position=${disp.originX + 24},${disp.originY + 24}`,
      `--window-size=${vw || 1280},${vh || 860}`,
      "--disable-background-timer-throttling",
      "--disable-backgrounding-occluded-windows",
      "--disable-renderer-backgrounding",
      "--disable-features=CalculateNativeWinOcclusion,Translate,MediaRouter,msImplicitSignIn,msEdgeSync,msFre,EdgeFre,SyncPromoAfterSigninIntercept",
      "--disable-sync",
      "--no-service-autorun",
      "--disable-notifications",
      "--deny-permission-prompts",
      "--disable-blink-features=AutomationControlled",
      url,
    ];

    if (IS_WIN) {
      if (!existsSync(browserBin)) {
        throw new Error(`${browserDisplayName(browserKind)} not found at ${browserBin}`);
      }
      const r = await sh(
        QWIN,
        [
          "launch",
          browserBin,
          String(disp.originX),
          String(disp.originY),
          String(disp.width),
          String(disp.height),
          "--",
          ...args,
        ],
        { timeout: 30000 }
      );
      const launched = parseJsonOutput(r.out);
      if (!r.ok || launched?.ok === false) {
        throw new Error(`quietwin launch ${browserKind} failed: ` + (launched?.error || r.err || r.out));
      }
      port = await waitLiveChromePort(profile);
      if (!port) throw new Error(`${browserDisplayName(browserKind)} did not expose a debugging port in time`);
      pid = await chromePidByProfile(profile);
      if (!pid) throw new Error(`${browserDisplayName(browserKind)} did not start`);
      await confineToDisplay(pid, disp);
    } else {
      if (!existsSync(browserBin)) {
        throw new Error(`${browserDisplayName(browserKind)} not found at ${browserBin}`);
      }
      // Pre-arm macOS launch guard lease so browser startup never triggers false Dock recall or focus theft
      writeLaunchLease(
        browserKind === "edge" ? "com.microsoft.edgemac" : "com.google.Chrome",
        "vdisplay",
        5500,
        `quiet_start_${browserKind}`
      );
      const r = await sh("/usr/bin/open", ["-g", "-j", "-n", "-a", browserBin, "--args", ...args], { timeout: 30000 });
      if (!r.ok) throw new Error(`open ${browserDisplayName(browserKind)} failed: ` + r.err);

      port = await waitLiveChromePort(profile);
      if (!port) throw new Error(`${browserDisplayName(browserKind)} did not expose a debugging port in time`);
      for (let i = 0; i < 60 && !pid; i++) {
        await sleep(250);
        pid = await chromePidByProfile(profile);
      }
      if (!pid) throw new Error(`${browserDisplayName(browserKind)} did not start`);
    }
  }

  if (freshlyLaunched) {
    clearPausedMarkers(null, pid);
  }
  if (!port) port = await waitLiveChromePort(profile);
  if (port) {
    await dismissBuiltinBrowserDialogs(port);
    setTimeout(() => dismissBuiltinBrowserDialogs(port).catch(() => {}), 1500).unref?.();
  }

  // 若虚拟屏坐标发生了变化、浏览器已切换或原先守护已死，重启守护以锁定新目标/坐标；
  // 若用户已主动将现有浏览器召回主屏查看（pauseMarker 存在且非首次新启动），则绝不强行拽回！
  const coordsChanged =
    !prev || prev.originX !== disp.originX || prev.originY !== disp.originY;
  const userViewing = !freshlyLaunched && isPausedOnMain(null, pid);
  const pidChanged = Boolean(!prev || prev.chromePid !== pid || switchedBrowser);
  let guardPid = switchedBrowser ? null : prev?.guardPid;
  if (pidChanged || coordsChanged || !pidAlive(guardPid)) {
    guardPid = await refreshGuardForPid(pid, guardPid, disp, userViewing);
  } else if (!userViewing) {
    await confineToDisplay(pid, disp);
  }

  const wins = await windowsOf(pid);
  const primaryWid = wins.find((w) => w.w > 200)?.wid || wins[0]?.wid || 0;
  const afterFront = await getFrontmost();
  const st = {
    mode: disp.mode,
    browserKind,
    browserBin,
    chromePid: pid,
    port,
    profile,
    vdisplayPid: disp.pid,
    guardPid,
    displayID: disp.displayID ?? prev?.displayID ?? null,
    originX: disp.originX,
    originY: disp.originY,
    width: disp.width,
    height: disp.height,
    mainRightX: disp.mainRightX,
    mainBottomY: disp.mainBottomY,
    diagonalSafe: disp.diagonalSafe,
    startedAt: (!switchedBrowser && prev?.startedAt) || new Date().toISOString(),
    updatedAt: new Date().toISOString(),
    size,
  };
  writeJson(STATE, st);
  removeVdisplayLease(DISPLAY_ENSURE_LEASE_KEY);

  notifyPiP(
    {
      cmd: "pip",
      action: "register",
      pid,
      ...(primaryWid ? { wid: primaryWid } : {}),
      app: browserDisplayName(browserKind),
      title: browserKind === "edge" ? "静默 Edge" : "静默浏览器",
      label: userViewing ? "主屏查看中" : "虚拟屏浏览器已就绪",
      virtualDisplay: !userViewing,
      browser: true,
      source: "display",
    },
    true
  ).catch(() => {});

  return {
    ok: true,
    mode: disp.mode,
    browserKind,
    cdpPort: port,
    chromePid: pid,
    virtualDisplay: {
      displayID: st.displayID,
      x: st.originX,
      y: st.originY,
      w: st.width,
      h: st.height,
      diagonalSafeFromMouse: st.diagonalSafe,
    },
    frontmostUnchanged: beforeFront.pid === afterFront.pid,
    frontmost: afterFront.name,
  };
}

export async function quietStatus() {
  const st = readJson(STATE);
  const screens = await getScreens();
  const safe = computeSafeOrigin(screens);
  const vScreen = screens.find((s) => s.isVirtual);
  const confinedApps = readJson(APPS_STATE, {});

  if (!st && !vScreen) {
    return { running: false, browserKind: null, paused: false, screens, confinedApps: [] };
  }

  const sandboxMode = Boolean(st) && (st.mode === "offscreen-sandbox" || (IS_WIN && !vScreen));

  let chromePid = st?.chromePid;
  if (chromePid && !pidAlive(chromePid) && st?.profile) {
    chromePid = await chromePidByProfile(st.profile);
  }
  const chromeAlive = pidAlive(chromePid);
  const browserKind = inferBrowserKindFromState(st);
  const vdispPid = sandboxMode
    ? null
    : ((st?.vdisplayPid && pidAlive(st.vdisplayPid)) ? st.vdisplayPid : await findRunningVdisplayPid());
  // Windows 复用的是系统已有的虚拟显示器，没有守护进程可查，只能靠屏幕存在且对角安全来判断存活。
  const vdispAlive = sandboxMode
    ? true
    : (IS_WIN
      ? Boolean(vScreen && isDiagonalSafe(vScreen, safe))
      : Boolean(vdispPid && vScreen));

  // 如果发现还在旧版 y=0 边缘位置，顺手修复到斜对角安全区并同步守护！
  let activeScreen = sandboxMode
    ? { displayID: null, name: SANDBOX_NAME, x: st.originX, y: st.originY, w: st.width, h: st.height }
    : vScreen;
  if (!sandboxMode && vdispAlive && activeScreen && !isDiagonalSafe(activeScreen, safe) && activeScreen.displayID) {
    await sh(QWIN, ["reposition", String(activeScreen.displayID), String(safe.x), String(safe.y)]);
    const refreshed = await getScreens();
    activeScreen = refreshed.find((s) => s.displayID === activeScreen.displayID) || activeScreen;
    if (chromeAlive && st) {
      const disp = { originX: activeScreen.x, originY: activeScreen.y, width: activeScreen.w, height: activeScreen.h };
      st.guardPid = await refreshGuardForPid(chromePid, st.guardPid, disp, true);
      st.originX = activeScreen.x;
      st.originY = activeScreen.y;
      st.diagonalSafe = isDiagonalSafe(activeScreen, safe);
      writeJson(STATE, st);
  removeVdisplayLease(DISPLAY_ENSURE_LEASE_KEY);
    }
  }

  const wins = chromeAlive ? await windowsOf(chromePid) : [];
  const ox = activeScreen?.x ?? st?.originX ?? 0;
  const oy = activeScreen?.y ?? st?.originY ?? 0;
  const ow = activeScreen?.w ?? st?.width ?? 1920;
  const oh = activeScreen?.h ?? st?.height ?? 1080;

  const parkedWins = wins.filter(
    (w) => w.w > 200 && w.x >= ox - 50 && w.x < ox + ow && w.y >= oy - 50 && w.y < oy + oh
  );

  const liveConfined = [];
  for (const [k, info] of Object.entries(confinedApps)) {
    const p = Number(k);
    const ownerPid = p > 0 ? p : Number(info?.ownerPids?.[0] || 0);
    const alive = p > 0 ? pidAlive(p) : pidAlive(info?.guardPid);
    if (alive) {
      const appPaused = isPausedOnMain(info?.target || k, ownerPid, info?.hwnds || []);
      liveConfined.push({
        key: k,
        pid: ownerPid > 0 ? ownerPid : null,
        ...info,
        guardAlive: pidAlive(info?.guardPid),
        paused: appPaused,
        userViewingOnMain: appPaused,
      });
    }
  }

  const browserPaused = isPausedOnMain(null, chromePid);
  const front = await getFrontmost();
  return {
    running: sandboxMode ? Boolean(chromeAlive && parkedWins.length > 0) : (chromeAlive && vdispAlive),
    mode: st?.mode || (vScreen ? "vdisplay" : null),
    browserKind,
    paused: browserPaused,
    chromeAlive,
    chromePid: chromePid || null,
    chromeUserViewingOnMain: browserPaused,
    cdpPort: st?.port || null,
    vdispAlive,
    vdisplayPid: vdispPid || null,
    vdisplayAutoCloseIdleSec: IS_WIN ? null : VDISPLAY_DEFAULT_IDLE_SEC,
    vdisplayLeases: IS_WIN ? [] : listLiveVdisplayLeases({ prune: true }),
    virtualDisplay: activeScreen
      ? {
          displayID: activeScreen.displayID,
          name: activeScreen.name,
          x: activeScreen.x,
          y: activeScreen.y,
          w: activeScreen.w,
          h: activeScreen.h,
          diagonalSafeFromMouse: isDiagonalSafe(activeScreen, safe),
        }
      : null,
    chromeWindowsTotal: wins.length,
    chromeWindowsOnVirtualDisplay: parkedWins.length,
    allVisibleChromeParked: wins
      .filter((w) => w.onscreen && w.w > 200)
      .every((w) => w.x >= ox - 50 && w.y >= oy - 50),
    confinedApps: liveConfined,
    frontmost: front.name,
    accessibilityTrusted: front.accessibilityTrusted,
  };
}

export async function quietStop() {
  const st = readJson(STATE);
  const confinedApps = readJson(APPS_STATE, {});
  for (const [k, info] of Object.entries(confinedApps)) {
    await terminateProcess(info?.guardPid, 0);
    const appPid = Number(k) > 0 ? Number(k) : Number(info?.ownerPids?.[0] || 0);
    if (appPid > 0) {
      await notifyPiP({ cmd: "pip", action: "release", pid: appPid }, false);
    }
    clearPausedMarkers(info?.target || k, appPid, info?.hwnds || []);
  }
  try { rmSync(APPS_STATE, { force: true }); } catch {}
  clearAllVdisplayLeases();

  if (st) {
    await terminateProcess(st.guardPid, 0);
    if (st.chromePid) {
      await notifyPiP({ cmd: "pip", action: "release", pid: st.chromePid }, false);
      clearPausedMarkers(null, st.chromePid);
    }
    await terminateProcess(st.chromePid, 1000);
    if (st.mode !== "offscreen-sandbox") {
      if (st.vdisplayPid && pidAlive(st.vdisplayPid)) {
        await terminateProcess(st.vdisplayPid, 800);
      }
      for (const extraPid of findRunningVdisplayPids()) {
        await terminateProcess(extraPid, 800);
      }
    }
    // 只清端口文件：整个 profile 目录仍被子进程占用，Windows 上 rmSync 会报 EBUSY。
    if (st.profile) {
      try { rmSync(join(st.profile, "DevToolsActivePort"), { force: true }); } catch {}
    }
    try { rmSync(STATE, { force: true }); } catch {}
  } else {
    for (const extraPid of findRunningVdisplayPids()) {
      await terminateProcess(extraPid, 800);
    }
  }
  return { stopped: true };
}

function matchConfinedKey(appsMap, target) {
  const t = String(target);
  if (appsMap[t]) return t;
  for (const [key, info] of Object.entries(appsMap)) {
    if (String(info?.target) === t) return key;
    if (info?.guardTarget && String(info.guardTarget) === t) return key;
  }
  return null;
}

async function confineAppWindows(target, disp) {
  const moveRes = await sh(QWIN, [
    "moveinto",
    String(target),
    String(disp.originX),
    String(disp.originY),
    String(disp.width),
    String(disp.height),
  ]);
  if (!moveRes.ok) throw new Error(moveRes.err || `Failed to confine ${target}`);

  const info = parseJsonOutput(moveRes.out) || {};
  const hwnds = Array.isArray(info.hwnds) ? info.hwnds : [];
  const ownerPids = Array.isArray(info.ownerPids) ? info.ownerPids : [];
  const pidMatch = moveRes.out.match(/pid (\d+):/);
  const resolvedPid = pidMatch ? Number(pidMatch[1]) : (Number(target) || null);
  const guardTarget = hwnds.length
    ? hwnds.map((h) => "hwnd:" + h).join(",")
    : String(ownerPids[0] || resolvedPid || target);
  const windowsMoved = Number(info.windowsMoved ?? (String(moveRes.out).match(/confined (\d+)/) || [])[1] ?? 0);

  const appsMap = readJson(APPS_STATE, {});
  const existingKey = matchConfinedKey(appsMap, guardTarget) || matchConfinedKey(appsMap, target);
  const existing = existingKey ? appsMap[existingKey] : null;
  if (existing?.guardPid) await terminateProcess(existing.guardPid, 0);
  if (existingKey) delete appsMap[existingKey];

  const guardPid = spawnGuard(guardTarget, disp);
  appsMap[guardTarget] = {
    target: String(target),
    hwnds,
    ownerPids,
    guardTarget,
    guardPid,
    confinedAt: new Date().toISOString(),
    display: { x: disp.originX, y: disp.originY, w: disp.width, h: disp.height },
  };
  writeJson(APPS_STATE, appsMap);

  const primaryPid = ownerPids[0] || resolvedPid || null;
  const primaryWid = hwnds[0] || 0;
  clearPausedMarkers(target, primaryPid, hwnds);
  if (primaryPid || primaryWid) {
    notifyPiP(
      {
        cmd: "pip",
        action: "register",
        ...(primaryPid ? { pid: primaryPid } : {}),
        ...(primaryWid ? { wid: primaryWid } : {}),
        app: /^\d+$/.test(String(target)) ? "" : String(target),
        label: "虚拟屏后台运行",
        virtualDisplay: true,
        browser: isBrowserApp(target),
        source: "display",
      },
      true
    ).catch(() => {});
  }

  return {
    ok: true,
    pid: primaryPid,
    windowsMoved,
    windows: hwnds,
    guardTarget,
    guardPid,
    virtualDisplay: { x: disp.originX, y: disp.originY, w: disp.width, h: disp.height, diagonalSafe: disp.diagonalSafe },
  };
}

/**
 * 将任意正在运行的 GUI App 关进隔离区域并启动守护（不抢焦点、不降频渲染）。
 */
export async function quietConfineApp(target) {
  const disp = await ensureVirtualDisplay(1920, 1080);
  if (IS_WIN) return confineAppWindows(target, disp);

  // Resolve PID via quietwin windows/moveinto
  let pid = Number(target);
  if (!pid) {
    const r = await sh("/usr/bin/pgrep", ["-x", String(target)]);
    if (r.ok && r.out) pid = Number(r.out.split("\n")[0]);
  }
  // Use quietwin moveinto which supports pid or app name
  const moveRes = await sh(QWIN, [
    "moveinto",
    String(pid || target),
    String(disp.originX),
    String(disp.originY),
    String(disp.width),
    String(disp.height),
  ]);
  if (!moveRes.ok) throw new Error(moveRes.err || `Failed to confine ${target}`);
  const pidMatch = moveRes.out.match(/pid (\d+): confined (\d+)/);
  const resolvedPid = pidMatch ? Number(pidMatch[1]) : pid;
  const movedCount = pidMatch ? Number(pidMatch[2]) : 0;

  const appsMap = readJson(APPS_STATE, {});
  if (appsMap[resolvedPid]?.guardPid && pidAlive(appsMap[resolvedPid].guardPid)) {
    try { process.kill(appsMap[resolvedPid].guardPid, "SIGTERM"); } catch {}
  }
  const guardPid = spawnGuard(resolvedPid, disp);
  appsMap[resolvedPid] = {
    target: String(target),
    guardPid,
    confinedAt: new Date().toISOString(),
    display: { x: disp.originX, y: disp.originY, w: disp.width, h: disp.height },
  };
  writeJson(APPS_STATE, appsMap);
  removeVdisplayLease(DISPLAY_ENSURE_LEASE_KEY);

  clearPausedMarkers(target, resolvedPid);
  if (resolvedPid > 0) {
    const wins = await windowsOf(resolvedPid);
    const primaryWid = wins[0]?.wid || 0;
    notifyPiP(
      {
        cmd: "pip",
        action: "register",
        pid: resolvedPid,
        ...(primaryWid ? { wid: primaryWid } : {}),
        app: /^\d+$/.test(String(target)) ? "" : String(target),
        label: "虚拟屏后台运行",
        virtualDisplay: true,
        browser: isBrowserApp(target),
        source: "display",
      },
      true
    ).catch(() => {});
  }

  return {
    ok: true,
    pid: resolvedPid,
    windowsMoved: movedCount,
    guardPid,
    virtualDisplay: { x: disp.originX, y: disp.originY, w: disp.width, h: disp.height, diagonalSafe: disp.diagonalSafe },
  };
}

async function launchAppWindows(appName, extraArgs, disp) {
  const before = await getFrontmost();
  const args = [
    "launch",
    String(appName),
    String(disp.originX),
    String(disp.originY),
    String(disp.width),
    String(disp.height),
    ...(Array.isArray(extraArgs) && extraArgs.length ? ["--", ...extraArgs.map(String)] : []),
  ];
  const r = await sh(QWIN, args, { timeout: 25000 });
  if (!r.ok) throw new Error(`quietwin launch "${appName}" failed: ${r.err || r.out}`);

  const info = parseJsonOutput(r.out) || {};
  const hwnds = Array.isArray(info.hwnds) ? info.hwnds : [];
  const ownerPids = Array.isArray(info.ownerPids) ? info.ownerPids : [];
  const guardTarget = hwnds.length
    ? hwnds.map((h) => "hwnd:" + h).join(",")
    : String(ownerPids[0] || info.launchedPid || appName);
  const guardPid = spawnGuard(guardTarget, disp);

  const appsMap = readJson(APPS_STATE, {});
  appsMap[guardTarget] = {
    target: String(appName),
    hwnds,
    ownerPids,
    guardTarget,
    guardPid,
    confinedAt: new Date().toISOString(),
    display: { x: disp.originX, y: disp.originY, w: disp.width, h: disp.height },
  };
  writeJson(APPS_STATE, appsMap);

  const primaryPid =
    ownerPids.find((p) => pidAlive(p)) ||
    (pidAlive(info.launchedPid) ? info.launchedPid : null) ||
    ownerPids[0] ||
    info.launchedPid ||
    null;
  const primaryWid = hwnds[0] || 0;
  clearPausedMarkers(appName, primaryPid, hwnds);
  if (primaryPid || primaryWid) {
    notifyPiP(
      {
        cmd: "pip",
        action: "register",
        ...(primaryPid ? { pid: primaryPid } : {}),
        ...(primaryWid ? { wid: primaryWid } : {}),
        app: String(appName),
        label: "虚拟屏后台运行",
        virtualDisplay: true,
        browser: isBrowserApp(appName),
        source: "display",
      },
      true
    ).catch(() => {});
  }

  const after = await getFrontmost();
  return {
    ok: true,
    appName,
    pid: primaryPid,
    windows: hwnds,
    windowsMoved: Number(info.windowsMoved ?? 0),
    guardTarget,
    guardPid,
    virtualDisplay: { x: disp.originX, y: disp.originY, w: disp.width, h: disp.height, diagonalSafe: disp.diagonalSafe },
    frontmostUnchanged: before.pid === after.pid,
    frontmost: after.name,
  };
}

/**
 * 零闪屏、零置顶后台启动任意 App：
 * - Windows：使用 `quietwin.exe launch`（SW_SHOWNOACTIVATE + 离屏沙盒坐标）并挂起 `watchdisp`。
 * - macOS：使用 `quietwin launch`（NSWorkspace.OpenConfiguration + 15ms AXObserver 启动护盾 + 跨 PID 守护）。
 */
export async function quietLaunchApp(appName, extraArgs = [], opts = {}) {
  const confine = opts.confine !== false;
  if (IS_WIN) {
    const disp = await ensureVirtualDisplay(1920, 1080);
    return launchAppWindows(appName, extraArgs, disp);
  }

  const disp = confine ? await ensureVirtualDisplay(1920, 1080) : null;
  const vdispArg = disp ? `${disp.originX},${disp.originY},${disp.width},${disp.height}` : "";
  const cliArgs = [
    "launch",
    "--app",
    String(appName),
    "--mode",
    confine ? "vdisplay" : "behind",
    "--grace-ms",
    String(Number(opts.graceMs) || 4500),
  ];
  if (vdispArg) cliArgs.push("--vdisplay", vdispArg);
  if (Array.isArray(extraArgs)) {
    for (const a of extraArgs) cliArgs.push("--arg", String(a));
  }

  const r = await sh(QWIN, cliArgs, { timeout: 25000 });
  const launchInfo = parseJsonOutput(r.out);
  if (!r.ok || !launchInfo?.ok) {
    throw new Error(launchInfo?.error || r.err || `quietwin launch "${appName}" failed`);
  }

  if (confine && disp && launchInfo.pid > 0) {
    const appsMap = readJson(APPS_STATE, {});
    if (appsMap[launchInfo.pid]?.guardPid && pidAlive(appsMap[launchInfo.pid].guardPid)) {
      await terminateProcess(appsMap[launchInfo.pid].guardPid, 0);
    }
    const guardPid = spawnGuard(launchInfo.pid, disp, launchInfo.bundleId || "");
    appsMap[launchInfo.pid] = {
      target: String(appName),
      bundleId: launchInfo.bundleId || "",
      guardPid,
      confinedAt: new Date().toISOString(),
      display: { x: disp.originX, y: disp.originY, w: disp.width, h: disp.height },
    };
    writeJson(APPS_STATE, appsMap);
    removeVdisplayLease(DISPLAY_ENSURE_LEASE_KEY);
    clearPausedMarkers(appName, launchInfo.pid);
    notifyPiP(
      {
        cmd: "pip",
        action: "register",
        pid: launchInfo.pid,
        app: launchInfo.appName || String(appName),
        label: "虚拟屏零闪屏启动",
        virtualDisplay: true,
        browser: isBrowserApp(appName, launchInfo.appName || ""),
        source: "display",
      },
      true
    ).catch(() => {});
    return {
      ...launchInfo,
      guardPid,
      virtualDisplay: { x: disp.originX, y: disp.originY, w: disp.width, h: disp.height, diagonalSafe: disp.diagonalSafe },
    };
  }

  return launchInfo;
}

async function resolveWindowsRestartInfo(target, appsMap) {
  const targetStr = String(target || "").trim();
  const key = matchConfinedKey(appsMap, targetStr);
  const info = key ? appsMap[key] : null;
  const pids = new Set();

  const numTarget = Number(targetStr);
  if (Number.isInteger(numTarget) && numTarget > 0) pids.add(numTarget);
  if (info?.ownerPids && Array.isArray(info.ownerPids)) {
    for (const p of info.ownerPids) {
      if (Number(p) > 0) pids.add(Number(p));
    }
  }
  const keyPid = Number(key);
  if (Number.isInteger(keyPid) && keyPid > 0) pids.add(keyPid);

  let execPath = "";
  const escaped = targetStr.replace(/'/g, "''");
  const psScript = [
    "$t = '" + escaped + "';",
    "$isNum = $t -match '^\\d+$';",
    "$base = [System.IO.Path]::GetFileNameWithoutExtension($t);",
    "$procs = @();",
    "if ($isNum) {",
    "  $p = Get-CimInstance Win32_Process -Filter \"ProcessId=$t\" -ErrorAction SilentlyContinue;",
    "  if ($p) { $procs = @($p) }",
    "} else {",
    "  $all = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue;",
    "  $procs = @($all | Where-Object { $_.Name -ieq $t -or $_.Name -ieq ($base + '.exe') -or ($_.ExecutablePath -and $_.ExecutablePath -ieq $t) });",
    "}",
    "$out = [ordered]@{ pids = @($procs | ForEach-Object { [int]$_.ProcessId }); execPath = ($procs | Where-Object { $_.ExecutablePath } | Select-Object -First 1 -ExpandProperty ExecutablePath) };",
    "$out | ConvertTo-Json -Compress",
  ].join(" ");

  const r = await sh("powershell.exe", ["-NoProfile", "-NonInteractive", "-Command", psScript], { timeout: 6000 });
  const parsed = parseJsonOutput(r.out);
  if (parsed) {
    if (Array.isArray(parsed.pids)) {
      for (const p of parsed.pids) {
        if (Number(p) > 0) pids.add(Number(p));
      }
    } else if (Number(parsed.pids) > 0) {
      pids.add(Number(parsed.pids));
    }
    if (typeof parsed.execPath === "string" && parsed.execPath.trim()) {
      execPath = parsed.execPath.trim();
    }
  }

  const isWindowsApps = /\\WindowsApps\\/i.test(execPath);
  const nonNumericTarget = !/^\d+$/.test(targetStr) ? targetStr : "";
  const storedTarget = info?.target && !/^\d+$/.test(String(info.target)) ? String(info.target) : "";
  const finalExecPath = isWindowsApps && (nonNumericTarget || storedTarget)
    ? (nonNumericTarget || storedTarget)
    : (execPath || storedTarget || nonNumericTarget);

  return {
    key,
    info,
    pids: [...pids].filter((p) => p > 0),
    execPath: finalExecPath,
  };
}

/**
 * 原子静默重启任意桌面 App：
 * - macOS：先预写防召回租约 → 优雅退出旧实例 → 预挂 15ms 启动拦截护盾 → 零置顶重建并跨 PID 续盯（支持 confine=true/false）。
 * - Windows：先快照可执行路径与旧 PID → 停旧守护并优雅终止旧实例 → 调用 `quietwin.exe launch` 离屏无激活冷启动并短脉冲收敛。
 */
export async function quietRestartApp(target, opts = {}) {
  const confine = opts.confine !== false;
  const extraArgs = Array.isArray(opts.args) ? opts.args : [];

  if (IS_WIN) {
    const disp = await ensureVirtualDisplay(1920, 1080);
    const appsMap = readJson(APPS_STATE, {});
    const resolved = await resolveWindowsRestartInfo(target, appsMap);
    if (!resolved.execPath) {
      throw new Error(`Cannot resolve executable path for Windows restart target "${target}". Pass an app name or full .exe path.`);
    }

    if (resolved.info?.guardPid) {
      await terminateProcess(resolved.info.guardPid, 0);
    }
    if (resolved.key && appsMap[resolved.key]) {
      delete appsMap[resolved.key];
      writeJson(APPS_STATE, appsMap);
    }

    for (const oldPid of resolved.pids) {
      await notifyPiP({ cmd: "pip", action: "remove_pid", pid: oldPid }, false).catch(() => {});
      if (pidAlive(oldPid)) {
        await terminateProcess(oldPid, 1500);
        await waitPidExit(oldPid, 4000);
      }
      clearPausedMarkers(target, oldPid, resolved.info?.hwnds || []);
    }

    const launched = await launchAppWindows(resolved.execPath, extraArgs, disp);
    // Burst confine check for apps that spawn delayed main windows after stub exit
    if (launched.guardTarget) {
      await sleep(250);
      await confineToDisplay(launched.guardTarget, disp).catch(() => {});
    }
    return {
      ...launched,
      restarted: true,
      oldPids: resolved.pids,
      resolvedExecPath: resolved.execPath,
    };
  }

  const disp = confine ? await ensureVirtualDisplay(1920, 1080) : null;
  const vdispArg = disp ? `${disp.originX},${disp.originY},${disp.width},${disp.height}` : "";
  const cliArgs = [
    "restart",
    "--app",
    String(target),
    "--mode",
    confine ? "vdisplay" : "behind",
    "--grace-ms",
    String(Number(opts.graceMs) || 4500),
  ];
  if (vdispArg) cliArgs.push("--vdisplay", vdispArg);
  for (const a of extraArgs) cliArgs.push("--arg", String(a));

  const r = await sh(QWIN, cliArgs, { timeout: 30000 });
  const res = parseJsonOutput(r.out);
  if (!r.ok || !res?.ok) {
    throw new Error(res?.error || r.err || `quietwin restart "${target}" failed`);
  }

  if (confine && disp && res.pid > 0) {
    const appsMap = readJson(APPS_STATE, {});
    if (res.oldPid && appsMap[res.oldPid]) {
      if (appsMap[res.oldPid].guardPid) {
        await terminateProcess(appsMap[res.oldPid].guardPid, 0);
      }
      delete appsMap[res.oldPid];
    }
    const guardPid = spawnGuard(res.pid, disp, res.bundleId || "");
    appsMap[res.pid] = {
      target: String(target),
      bundleId: res.bundleId || "",
      guardPid,
      confinedAt: new Date().toISOString(),
      display: { x: disp.originX, y: disp.originY, w: disp.width, h: disp.height },
    };
    writeJson(APPS_STATE, appsMap);
    removeVdisplayLease(DISPLAY_ENSURE_LEASE_KEY);
    clearPausedMarkers(target, res.pid);
    notifyPiP(
      {
        cmd: "pip",
        action: "register",
        pid: res.pid,
        app: res.appName || String(target),
        label: "虚拟屏静默重启",
        virtualDisplay: true,
        browser: isBrowserApp(target, res.appName || ""),
        source: "display",
      },
      true
    ).catch(() => {});
    return {
      ...res,
      guardPid,
      virtualDisplay: { x: disp.originX, y: disp.originY, w: disp.width, h: disp.height, diagonalSafe: disp.diagonalSafe },
    };
  }

  return res;
}

/**
 * 解除对某个 App 的隔离关押，把它的窗口搬回主屏可见区域（依然不强制抢焦点）。
 */
export async function quietReleaseApp(target) {
  const appsMap = readJson(APPS_STATE, {});
  const key = matchConfinedKey(appsMap, target);
  const info = key ? appsMap[key] : null;

  if (info?.guardPid) await terminateProcess(info.guardPid, 0);

  const showRes = await sh(QWIN, ["show", guardTargetFrom(info, target)]);
  if (!showRes.ok) throw new Error(showRes.err || `Failed to release ${target}`);
  const pidMatch = showRes.out.match(/pid (\d+):/);
  const resolvedPid = pidMatch ? Number(pidMatch[1]) : Number(target);
  const primaryPid = (Number.isFinite(resolvedPid) && resolvedPid > 0 ? resolvedPid : null) || Number(info?.ownerPids?.[0] || 0) || null;

  const mapKey = key || (Number.isFinite(resolvedPid) && appsMap[resolvedPid] ? resolvedPid : null);
  if (mapKey) {
    delete appsMap[mapKey];
    writeJson(APPS_STATE, appsMap);
  }

  clearPausedMarkers(target, primaryPid, info?.hwnds || []);
  if (primaryPid) {
    notifyPiP({ cmd: "pip", action: "release", pid: primaryPid }, false).catch(() => {});
  }
  removeVdisplayLease(DISPLAY_ENSURE_LEASE_KEY);
  const vdispCleanup = await maybeStopIdleVdisplay({ reason: `release_app:${target}` });
  return {
    ok: true,
    pid: primaryPid,
    message: showRes.out,
    vdisplayClosed: vdispCleanup.closed,
    ...(vdispCleanup.closed ? { vdisplayClosedPids: vdispCleanup.pids } : {}),
  };
}

async function cdpEval(port, expression, timeoutMs = 8000) {
  let ws = null;
  let evalTimer = null;
  try {
    const res = await fetch(`http://127.0.0.1:${port}/json/list`, {
      signal: AbortSignal.timeout(3000),
    });
    const list = await res.json();
    const tab = list.find(
      (t) =>
        t.type === "page" &&
        typeof t.url === "string" &&
        !t.url.startsWith("chrome") &&
        !t.url.startsWith("edge") &&
        !t.url.startsWith("devtools") &&
        !isInternalModalDialogUrl(t.url)
    );
    if (!tab) return { error: "no page tab" };

    ws = connectWs(tab.webSocketDebuggerUrl, { timeoutMs: 4000 });
    let id = 1;
    const pend = new Map();
    ws.on("message", (data) => {
      let msg;
      try { msg = JSON.parse(data); } catch { return; }
      if (msg.id && pend.has(msg.id)) { const done = pend.get(msg.id); pend.delete(msg.id); done(msg); }
    });
    // 握手超时由 connectWs 自身的 timeoutMs 负责，不会无限等待。
    await ws.ready;
    const sendCmd = (m, p = {}) =>
      new Promise((r) => { const i = id++; pend.set(i, r); ws.send(JSON.stringify({ id: i, method: m, params: p })); });
    // 带硬超时的 rAF 测量，遵循 NO-HANG 铁律
    const r = await Promise.race([
      sendCmd("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true }),
      new Promise((resolve) => { evalTimer = setTimeout(() => resolve(null), timeoutMs); }),
    ]);
    if (!r) return { error: "timeout" };
    return { value: r.result?.result?.value };
  } catch (e) {
    return { error: String(e?.message || e) };
  } finally {
    if (evalTimer) clearTimeout(evalTimer);
    try { ws?.close(); } catch {}
  }
}

/**
 * 物理显示器分辨率/拓扑变化后，逻辑沙盒可能落进桌面可见范围；把它挪回安全原点并迁移所有守护进程。
 */
async function migrateSandboxIfNeeded() {
  const st = readJson(STATE);
  if (!st) return;
  const isSandbox = st.mode === "offscreen-sandbox" || (IS_WIN && !st.displayID && st.mode !== "vdisplay");
  if (!isSandbox) return;

  const safe = computeSafeOrigin(await getScreens());
  if (st.originX >= safe.maxRightX && st.originY >= safe.maxBottomY) return;

  st.originX = safe.x;
  st.originY = safe.y;
  st.mainRightX = safe.maxRightX;
  st.mainBottomY = safe.maxBottomY;
  const disp = { originX: st.originX, originY: st.originY, width: st.width, height: st.height };

  const chromeTarget = pidAlive(st.chromePid) ? st.chromePid : null;
  if (chromeTarget) st.guardPid = await refreshGuardForPid(chromeTarget, st.guardPid, disp, true);

  const appsMap = readJson(APPS_STATE, {});
  for (const [key, info] of Object.entries(appsMap)) {
    const target = guardTargetFrom(info, key);
    const appPid = Number(key) > 0 ? Number(key) : Number(info?.ownerPids?.[0] || 0);
    const paused = isPausedOnMain(info?.target || key, appPid, info?.hwnds || []);
    if (!paused) {
      info.guardPid = await refreshGuardForPid(target, info.guardPid, disp, true);
    }
    info.display = { x: disp.originX, y: disp.originY, w: disp.width, h: disp.height };
  }
  writeJson(APPS_STATE, appsMap);

  st.updatedAt = new Date().toISOString();
  writeJson(STATE, st);
  removeVdisplayLease(DISPLAY_ENSURE_LEASE_KEY);
  log(`sandbox migrated to (${st.originX},${st.originY})`);
}

export async function quietCheck() {
  await migrateSandboxIfNeeded();
  const st = await quietStatus();
  if (!st.cdpPort || !st.chromeAlive) {
    return { ...st, pageCheck: "Chrome not running on CDP port" };
  }
  const raf = await cdpEval(
    st.cdpPort,
    `(async()=>{let n=0;const t0=performance.now();await Promise.race([new Promise(res=>{const l=()=>{n++;performance.now()-t0<600?requestAnimationFrame(l):res()};requestAnimationFrame(l)}),new Promise(r=>setTimeout(r,1200))]);return JSON.stringify({fpsApprox:Math.round(n/0.6),vis:document.visibilityState,focus:document.hasFocus()})})()`
  );
  return {
    ...st,
    page: raf.value ? JSON.parse(raf.value) : raf,
    chromeIsFrontmost: /Chrome|msedge|Edge/i.test(st.frontmost || ""),
  };
}

/* ---------------------------------------------------------------- MCP tools -- */

const TOOLS = [
  {
    name: "quiet_status",
    description:
      "Inspect the isolation area (virtual display or Windows offscreen sandbox), diagonal mouse-safety coordinates, silent Chrome status, confined native apps, frontmost app, and Accessibility permission.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "quiet_start",
    description:
      "Start or reuse a SEPARATE isolated headful Chrome/Edge in the virtual-display sandbox (60fps, visibilityState=visible, zero pixels on physical screen, never steals focus). Do NOT call this for routine web tasks — use `quiet-browser` directly instead (which defaults to `host-first` mode and reuses the user's everyday browser in a background tab without opening a second Chrome). Only call `quiet_start` when an isolated sandbox browser profile is explicitly needed.",
    inputSchema: {
      type: "object",
      properties: {
        browser: {
          type: "string",
          enum: ["auto", "chrome", "edge"],
          description: "Browser to launch or switch to: auto (default), chrome, or edge",
        },
        url: { type: "string", description: "Initial URL, default about:blank" },
        size: { type: "string", description: "Window size WxH, default 1280x860" },
        profile: {
          type: "string",
          description: "Browser user-data-dir; defaults to ~/.pi/agent/quietchrome/profile (Chrome) or edge-profile (Edge)",
        },
      },
    },
  },
  {
    name: "quiet_check",
    description:
      "End-to-end silent health check: verifies isolation-area mouse-safety, ~60fps rAF rate, visibilityState='visible', and confirms user's frontmost app was not disturbed.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "quiet_launch_app",
    description:
      "Launch ANY GUI app silently with zero main-screen top intrusion (macOS uses pre-armed NSWorkspace.OpenConfiguration + AXObserver launch-guard; Windows uses quietwin.exe SW_SHOWNOACTIVATE off-screen launch) and confine its windows to the isolation area.",
    inputSchema: {
      type: "object",
      properties: {
        app: { type: "string", description: "App name, bundleId, or path, e.g. 'Notes', 'Safari', '/Applications/Calculator.app' on macOS; 'notepad', 'calc', 'C:\\\\Windows\\\\System32\\\\mspaint.exe' on Windows" },
        args: { type: "array", items: { type: "string" }, description: "Optional arguments passed to the app" },
        confine: { type: "boolean", description: "True (default): confine to virtual display / off-screen sandbox. False (macOS): keep silently behind the user's current foreground window." },
        graceMs: { type: "number", description: "Launch shield duration in ms on macOS (default 4500)" },
      },
      required: ["app"],
    },
  },
  {
    name: "quiet_restart_app",
    description:
      "Atomically and silently restart ANY GUI app without popping it to the top of the user's screen or stealing focus. Resolves target executable/bundle, terminates old instance cleanly, pre-arms launch shield, relaunches silently into the isolation area (or behind foreground window on macOS when confine=false), and attaches a new guard.",
    inputSchema: {
      type: "object",
      properties: {
        target: { type: "string", description: "App name, PID, bundleId (macOS), or executable path" },
        confine: { type: "boolean", description: "True (default): restart into virtual display / off-screen sandbox. False (macOS): restart silently behind user's foreground window." },
        args: { type: "array", items: { type: "string" }, description: "Optional launch arguments for the restarted instance" },
        graceMs: { type: "number", description: "Launch shield duration in ms on macOS (default 4500)" },
      },
      required: ["target"],
    },
  },
  {
    name: "quiet_confine_app",
    description:
      "Move an already-running app's windows off the user's physical screen into the isolation area and start a guard so popups stay hidden while rendering normally.",
    inputSchema: {
      type: "object",
      properties: {
        target: { type: "string", description: "Process PID or app name/bundleId" },
      },
      required: ["target"],
    },
  },
  {
    name: "quiet_release_app",
    description:
      "Stop confining an app to the isolation area and move its windows back onto the main physical screen (without forcing focus).",
    inputSchema: {
      type: "object",
      properties: {
        target: { type: "string", description: "Process PID or app name" },
      },
      required: ["target"],
    },
  },
  {
    name: "quiet_stop",
    description: "Stop the silent Chrome, stop all isolation-area window guards, and destroy the virtual display.",
    inputSchema: { type: "object", properties: {} },
  },
];

async function handleTool(name, args = {}) {
  switch (name) {
    case "quiet_status":
      return await quietStatus();
    case "quiet_start":
      return await quietStart(args);
    case "quiet_check":
      return await quietCheck();
    case "quiet_launch_app":
      return await quietLaunchApp(args.app, args.args, { confine: args.confine, graceMs: args.graceMs });
    case "quiet_restart_app":
      return await quietRestartApp(args.target, { confine: args.confine, args: args.args, graceMs: args.graceMs });
    case "quiet_confine_app":
      return await quietConfineApp(args.target);
    case "quiet_release_app":
      return await quietReleaseApp(args.target);
    case "quiet_stop":
      return await quietStop();
    default:
      throw new Error(`Unknown tool: ${name}`);
  }
}

/* ----------------------------------------------------------- CLI / MCP dual -- */

const cliCmd = process.argv[2];
if (cliCmd && ["start", "status", "stop", "check", "confine", "release", "launch", "restart"].includes(cliCmd)) {
  (async () => {
    try {
      let res;
      if (cliCmd === "start") res = await quietStart({});
      else if (cliCmd === "status") res = await quietStatus();
      else if (cliCmd === "stop") res = await quietStop();
      else if (cliCmd === "check") res = await quietCheck();
      else if (cliCmd === "confine") res = await quietConfineApp(process.argv[3]);
      else if (cliCmd === "release") res = await quietReleaseApp(process.argv[3]);
      else if (cliCmd === "launch") res = await quietLaunchApp(process.argv[3]);
      else if (cliCmd === "restart") res = await quietRestartApp(process.argv[3]);
      console.log(JSON.stringify(res, null, 2));
      process.exit(0);
    } catch (e) {
      console.error("ERROR:", e?.message || e);
      process.exit(1);
    }
  })();
} else {
  const SUPPORTED_VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];
  const send = (obj) => process.stdout.write(JSON.stringify(obj) + "\n");
  const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });

  rl.on("line", async (line) => {
    const raw = line.trim();
    if (!raw) return;
    let msg;
    try { msg = JSON.parse(raw); } catch { return; }
    const { id, method, params } = msg;
    if (id === undefined || id === null) return;

    try {
      if (method === "initialize") {
        const pv = SUPPORTED_VERSIONS.includes(params?.protocolVersion) ? params.protocolVersion : "2024-11-05";
        send({
          jsonrpc: "2.0",
          id,
          result: {
            protocolVersion: pv,
            capabilities: { tools: { listChanged: false } },
            serverInfo: { name: "quiet-display", version: PLUGIN_VERSION },
            instructions:
              "Manages the mouse-safe isolation area (macOS CGVirtualDisplay or Windows offscreen sandbox), invisible headful Chrome, and background confinement for any GUI app.",
          },
        });
      } else if (method === "ping") {
        send({ jsonrpc: "2.0", id, result: {} });
      } else if (method === "tools/list") {
        send({ jsonrpc: "2.0", id, result: { tools: TOOLS } });
      } else if (method === "tools/call") {
        try {
          const out = await handleTool(params?.name, params?.arguments || {});
          send({
            jsonrpc: "2.0",
            id,
            result: { content: [{ type: "text", text: JSON.stringify(out, null, 2) }] },
          });
        } catch (e) {
          send({
            jsonrpc: "2.0",
            id,
            result: { content: [{ type: "text", text: `ERROR: ${e?.message || e}` }], isError: true },
          });
        }
      } else {
        send({ jsonrpc: "2.0", id, error: { code: -32601, message: `Method not found: ${method}` } });
      }
    } catch (e) {
      send({ jsonrpc: "2.0", id, error: { code: -32603, message: String(e?.message || e) } });
    }
  });

  rl.on("close", () => process.exit(0));
  process.stdout.on("error", () => {});
  process.stderr.on("error", () => {});
}
