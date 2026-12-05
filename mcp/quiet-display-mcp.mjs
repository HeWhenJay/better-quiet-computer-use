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
 */

import { createInterface } from "node:readline";
import { spawn, execFile, execFileSync } from "node:child_process";
import net from "node:net";
import { existsSync, mkdirSync, readFileSync, writeFileSync, rmSync } from "node:fs";
import { promisify } from "node:util";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const execFileP = promisify(execFile);
const __dirname = dirname(fileURLToPath(import.meta.url));
const PLUGIN_ROOT = dirname(__dirname);
const BIN_DIR = join(PLUGIN_ROOT, "bin");
const VDISP = join(BIN_DIR, "vdisplay");
const QWIN = join(BIN_DIR, "quietwin");
const CURSOR_BIN = join(BIN_DIR, "quiet-cursor");
const CURSOR_SOCKET =
  process.env.QUIET_CURSOR_SOCKET ||
  `/tmp/quiet-cursor-${typeof process.getuid === "function" ? process.getuid() : 0}.sock`;
const ABORT_FILE =
  process.env.QUIET_ABORT_FILE ||
  `/tmp/quiet-computer-use-abort-${typeof process.getuid === "function" ? process.getuid() : 0}`;
const UID_NUM = typeof process.getuid === "function" ? process.getuid() : 0;
const pauseMarkerPath = (pid) => `/tmp/quiet-win-pause-${UID_NUM}-${pid}`;
const isPausedOnMain = (pid) => Boolean(pid && existsSync(pauseMarkerPath(pid)));
const clearPausedOnMain = (pid) => {
  if (!pid) return;
  try { rmSync(pauseMarkerPath(pid), { force: true }); } catch {}
};
const PIP_ENABLED = !["0", "false", "off", "no"].includes(
  String(process.env.QUIET_PIP || "auto").trim().toLowerCase(),
);
let lastCursorSpawnAt = 0;

function sendCursorSocket(payloadObj, timeoutMs = 120) {
  return new Promise((resolve) => {
    let settled = false;
    const finish = (ok) => {
      if (!settled) { settled = true; resolve(ok); }
    };
    try {
      const sock = net.createConnection(CURSOR_SOCKET);
      sock.setTimeout(timeoutMs);
      sock.on("connect", () => {
        try { sock.end(JSON.stringify(payloadObj) + "\n"); } catch {}
      });
      sock.on("data", () => finish(true));
      sock.on("end", () => finish(true));
      sock.on("timeout", () => { sock.destroy(); finish(false); });
      sock.on("error", () => { sock.destroy(); finish(false); });
    } catch {
      finish(false);
    }
  });
}

async function notifyPiP(payloadObj, autoStart = true) {
  if (!PIP_ENABLED) return;
  if (await sendCursorSocket(payloadObj, 100)) return;
  if (!autoStart) return;
  const now = Date.now();
  if (now - lastCursorSpawnAt < 5000 || !existsSync(CURSOR_BIN)) return;
  lastCursorSpawnAt = now;
  try {
    const child = spawn(
      CURSOR_BIN,
      ["--socket", CURSOR_SOCKET, "--abort-file", ABORT_FILE, "--idle-exit", "600"],
      { detached: true, stdio: "ignore" }
    );
    child.unref();
    for (let i = 0; i < 12; i++) {
      await sleep(60);
      if (await sendCursorSocket(payloadObj, 100)) return;
    }
  } catch {}
}

// 与 ~/.pi/agent/quietchrome 共享状态目录，做到无缝认领与复用同一个常驻虚拟屏/静默 Chrome，绝不多占 CGVirtualDisplay 槽位！
const STATE_DIR = join(homedir(), ".pi", "agent", "quietchrome");
const STATE = join(STATE_DIR, "state.json");
const APPS_STATE = join(STATE_DIR, "confined-apps.json");
const LOGDIR = join(STATE_DIR, "logs");

const CHROME =
  process.env.PI_BROWSER_CHROME ||
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const log = (...a) => console.error("[quiet-display]", ...a);

function readJson(path, fallback = null) {
  try { return JSON.parse(readFileSync(path, "utf8")); } catch { return fallback; }
}

function writeJson(path, data) {
  mkdirSync(STATE_DIR, { recursive: true });
  writeFileSync(path, JSON.stringify(data, null, 2));
}

async function sh(cmd, args, opts = {}) {
  try {
    const r = await execFileP(cmd, args, { timeout: 15000, ...opts });
    return { ok: true, out: (r.stdout || "").trim(), err: (r.stderr || "").trim() };
  } catch (e) {
    return { ok: false, out: (e.stdout || "").trim(), err: (e.stderr || e.message || "").trim() };
  }
}

function shSync(cmd, args) {
  try {
    return execFileSync(cmd, args, { timeout: 6000, encoding: "utf8" }).trim();
  } catch {
    return "";
  }
}

function pidAlive(pid) {
  if (!pid || pid <= 0) return false;
  try { process.kill(pid, 0); return true; } catch { return false; }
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
  return { x: maxRightX + 120, y: maxBottomY + 120, maxRightX, maxBottomY };
}

function isDiagonalSafe(vScreen, safe) {
  // macOS WindowServer clamps contiguous display space to touch at the corner (maxRightX, maxBottomY),
  // which already shares ZERO horizontal or vertical edge with the physical screen (only a single 0px corner point),
  // so the mouse cursor cannot slide across the right or bottom edge into the virtual display.
  return vScreen.x >= safe.maxRightX && vScreen.y >= safe.maxBottomY;
}

async function findRunningVdisplayPid() {
  const r = await sh("/usr/bin/pgrep", ["-f", "bin/vdisplay"]);
  if (!r.ok || !r.out) return null;
  const pids = r.out.split("\n").map((x) => Number(x.trim())).filter((n) => n > 0 && pidAlive(n));
  return pids[0] || null;
}

/**
 * 确保虚拟屏就绪，且一定处于右下对角防鼠标误入安全坐标。
 */
async function ensureVirtualDisplay(width = 1920, height = 1080) {
  let screens = await getScreens();
  const safe = computeSafeOrigin(screens);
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
    return {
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
      { stdio: ["ignore", "pipe", "pipe"], detached: true }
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

  return {
    reused: false,
    ...created,
    diagonalSafe: true,
    mainRightX: safe.maxRightX,
    mainBottomY: safe.maxBottomY,
  };
}

const GUARD_DIR = `/tmp/quiet-win-guard-${UID_NUM}`;
function writeLaunchLease(bundleId, mode = "vdisplay", graceMs = 5000, reason = "mcp_pre_arm") {
  if (!bundleId) return;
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

function spawnGuard(pid, disp, bundleId = "") {
  const args = bundleId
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
        String(pid),
        String(disp.originX),
        String(disp.originY),
        String(disp.width),
        String(disp.height),
        "0.3",
      ];
  const p = spawn(QWIN, args, { stdio: "ignore", detached: true });
  p.unref();
  return p.pid;
}

async function confineToDisplay(pid, disp) {
  const r = await sh(QWIN, [
    "moveinto",
    String(pid),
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

async function chromePidByProfile(profile) {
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

async function chromePort(profile) {
  const f = join(profile, "DevToolsActivePort");
  for (let i = 0; i < 40; i++) {
    try {
      const t = readFileSync(f, "utf8").split("\n")[0].trim();
      const p = Number(t);
      if (p > 0) return p;
    } catch {}
    await sleep(250);
  }
  return null;
}

/**
 * 同步更新所有受控进程（Chrome + 其他隔离 App）的守护进程坐标（例如虚拟屏刚迁移到对角安全区之后）。
 */
async function refreshGuardForPid(pid, oldGuardPid, disp, respectUserMainView = false) {
  if (oldGuardPid && pidAlive(oldGuardPid)) {
    try { process.kill(oldGuardPid, "SIGTERM"); } catch {}
  }
  if (!(respectUserMainView && isPausedOnMain(pid))) {
    await confineToDisplay(pid, disp);
  }
  return spawnGuard(pid, disp);
}

export async function quietStart(opts = {}) {
  const size = opts.size || "1280x860";
  const [vw, vh] = size.split("x").map(Number);
  const profile = opts.profile || join(STATE_DIR, "profile");
  const url = opts.url || "about:blank";

  mkdirSync(profile, { recursive: true });
  const prev = readJson(STATE);
  const disp = await ensureVirtualDisplay(Math.max(1920, (vw || 1280) + 80), Math.max(1080, (vh || 860) + 80));

  let pid = await chromePidByProfile(profile);
  const freshlyLaunched = !pid;
  const beforeFront = await getFrontmost();

  if (!pid) {
    // Pre-arm launch guard lease so Chrome startup never triggers false Dock recall or focus theft
    writeLaunchLease("com.google.Chrome", "vdisplay", 5000, "quiet_start_chrome");
    const pos = `${disp.originX + 24},${disp.originY + 24}`;
    const args = [
      `--user-data-dir=${profile}`,
      "--no-first-run",
      "--no-default-browser-check",
      "--remote-debugging-port=0",
      `--window-position=${pos}`,
      `--window-size=${vw || 1280},${vh || 860}`,
      "--disable-background-timer-throttling",
      "--disable-backgrounding-occluded-windows",
      "--disable-renderer-backgrounding",
      "--disable-features=CalculateNativeWinOcclusion,Translate,MediaRouter",
      "--disable-blink-features=AutomationControlled",
      url,
    ];
    const r = await sh("/usr/bin/open", ["-g", "-j", "-n", "-a", CHROME, "--args", ...args], { timeout: 30000 });
    if (!r.ok) throw new Error("open Chrome failed: " + r.err);

    for (let i = 0; i < 60 && !pid; i++) {
      await sleep(250);
      pid = await chromePidByProfile(profile);
    }
    if (!pid) throw new Error("Chrome did not start");
  }

  const port = await chromePort(profile);
  // 若虚拟屏坐标发生了变化或原先守护已死，重启守护以锁定新坐标；
  // 若用户已主动将现有 Chrome 召回主屏查看（pauseMarker 存在且非首次新启动），则绝不强行拽回虚拟屏！
  const coordsChanged =
    !prev || prev.originX !== disp.originX || prev.originY !== disp.originY;
  const userViewing = !freshlyLaunched && isPausedOnMain(pid);
  let guardPid = prev?.guardPid;
  if (coordsChanged || !pidAlive(guardPid)) {
    guardPid = await refreshGuardForPid(pid, guardPid, disp, userViewing);
  } else if (!userViewing) {
    await confineToDisplay(pid, disp);
  }

  const afterFront = await getFrontmost();
  const st = {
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
    startedAt: prev?.startedAt || new Date().toISOString(),
    updatedAt: new Date().toISOString(),
    size,
  };
  writeJson(STATE, st);
  notifyPiP({
    cmd: "pip",
    action: "register",
    pid,
    app: "Google Chrome",
    title: "静默浏览器",
    label: userViewing ? "主屏查看中" : "虚拟屏浏览器已就绪",
    virtualDisplay: !userViewing,
    browser: true,
    source: "display",
  }).catch(() => {});

  return {
    ok: true,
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
    return { running: false, screens, confinedApps: [] };
  }

  let chromePid = st?.chromePid;
  if (chromePid && !pidAlive(chromePid) && st?.profile) {
    chromePid = await chromePidByProfile(st.profile);
  }
  const chromeAlive = pidAlive(chromePid);
  const vdispPid = (st?.vdisplayPid && pidAlive(st.vdisplayPid)) ? st.vdisplayPid : await findRunningVdisplayPid();
  const vdispAlive = Boolean(vdispPid && vScreen);

  // 如果发现还在旧版 y=0 边缘位置，顺手修复到斜对角安全区并同步守护！
  let activeScreen = vScreen;
  if (vdispAlive && activeScreen && !isDiagonalSafe(activeScreen, safe) && activeScreen.displayID) {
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
    if (pidAlive(p)) {
      liveConfined.push({
        pid: p,
        ...info,
        guardAlive: pidAlive(info.guardPid),
        userViewingOnMain: isPausedOnMain(p),
      });
    }
  }

  const front = await getFrontmost();
  return {
    running: chromeAlive && vdispAlive,
    chromeAlive,
    chromePid: chromePid || null,
    chromeUserViewingOnMain: isPausedOnMain(chromePid),
    cdpPort: st?.port || null,
    vdispAlive,
    vdisplayPid: vdispPid || null,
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
    if (info?.guardPid && pidAlive(info.guardPid)) {
      try { process.kill(info.guardPid, "SIGTERM"); } catch {}
    }
    clearPausedOnMain(Number(k));
  }
  try { rmSync(APPS_STATE, { force: true }); } catch {}

  if (st) {
    if (st.chromePid) clearPausedOnMain(st.chromePid);
    if (st.guardPid) { try { process.kill(st.guardPid, "SIGTERM"); } catch {} }
    if (st.chromePid) {
      try { process.kill(st.chromePid, "SIGTERM"); } catch {}
      await sleep(1000);
      try { process.kill(st.chromePid, "SIGKILL"); } catch {}
    }
    if (st.vdisplayPid) {
      try { process.kill(st.vdisplayPid, "SIGTERM"); } catch {}
      await sleep(500);
      try { process.kill(st.vdisplayPid, "SIGKILL"); } catch {}
    }
    try { rmSync(STATE, { force: true }); } catch {}
  } else {
    const vp = await findRunningVdisplayPid();
    if (vp) { try { process.kill(vp, "SIGTERM"); } catch {} }
  }
  return { stopped: true };
}

/**
 * 将任意正在运行的 macOS GUI App 关进虚拟屏并启动守护（不抢焦点、不降频渲染）。
 */
export async function quietConfineApp(target) {
  const disp = await ensureVirtualDisplay(1920, 1080);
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
  if (resolvedPid > 0) {
    notifyPiP({
      cmd: "pip",
      action: "register",
      pid: resolvedPid,
      app: /^\d+$/.test(String(target)) ? "" : String(target),
      label: "虚拟屏后台运行",
      virtualDisplay: true,
      browser: false,
      source: "display",
    }).catch(() => {});
  }

  return {
    ok: true,
    pid: resolvedPid,
    windowsMoved: movedCount,
    guardPid,
    virtualDisplay: { x: disp.originX, y: disp.originY, w: disp.width, h: disp.height, diagonalSafe: disp.diagonalSafe },
  };
}

/**
 * 零闪屏、零置顶后台启动任意 macOS App（使用 NSWorkspace.OpenConfiguration + AXObserver 启动前护盾 + 跨 PID 守护）。
 */
export async function quietLaunchApp(appName, extraArgs = [], opts = {}) {
  const confine = opts.confine !== false;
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
  let launchInfo = null;
  try { launchInfo = JSON.parse(r.out); } catch {}
  if (!r.ok || !launchInfo?.ok) {
    throw new Error(launchInfo?.error || r.err || `quietwin launch "${appName}" failed`);
  }

  if (confine && disp && launchInfo.pid > 0) {
    const appsMap = readJson(APPS_STATE, {});
    if (appsMap[launchInfo.pid]?.guardPid && pidAlive(appsMap[launchInfo.pid].guardPid)) {
      try { process.kill(appsMap[launchInfo.pid].guardPid, "SIGTERM"); } catch {}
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
    notifyPiP({
      cmd: "pip",
      action: "register",
      pid: launchInfo.pid,
      app: launchInfo.appName || String(appName),
      label: "虚拟屏零闪屏启动",
      virtualDisplay: true,
      browser: false,
      source: "display",
    }).catch(() => {});
    return {
      ...launchInfo,
      guardPid,
      virtualDisplay: { x: disp.originX, y: disp.originY, w: disp.width, h: disp.height, diagonalSafe: disp.diagonalSafe },
    };
  }

  return launchInfo;
}

/**
 * 原子静默重启任意 macOS App（先预写防召回租约 → 优雅退出旧实例 → 预挂 15ms 启动拦截护盾 → 零置顶重建并跨 PID 续盯）。
 * 支持 confine=true（默认：重启到虚拟屏）与 confine=false（保持在主屏用户当前前台窗后面，绝不跳到最顶层）。
 */
export async function quietRestartApp(target, opts = {}) {
  const confine = opts.confine !== false;
  const disp = confine ? await ensureVirtualDisplay(1920, 1080) : null;
  const vdispArg = disp ? `${disp.originX},${disp.originY},${disp.width},${disp.height}` : "";
  const extraArgs = Array.isArray(opts.args) ? opts.args : [];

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
  let res = null;
  try { res = JSON.parse(r.out); } catch {}
  if (!r.ok || !res?.ok) {
    throw new Error(res?.error || r.err || `quietwin restart "${target}" failed`);
  }

  // Update confined-apps registry & replace old PID guard with bundle-aware cross-PID guard
  if (confine && disp && res.pid > 0) {
    const appsMap = readJson(APPS_STATE, {});
    if (res.oldPid && appsMap[res.oldPid]) {
      const oldGuard = appsMap[res.oldPid].guardPid;
      if (oldGuard && pidAlive(oldGuard)) {
        try { process.kill(oldGuard, "SIGTERM"); } catch {}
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
    notifyPiP({
      cmd: "pip",
      action: "register",
      pid: res.pid,
      app: res.appName || String(target),
      label: "虚拟屏静默重启",
      virtualDisplay: true,
      browser: false,
      source: "display",
    }).catch(() => {});
    return {
      ...res,
      guardPid,
      virtualDisplay: { x: disp.originX, y: disp.originY, w: disp.width, h: disp.height, diagonalSafe: disp.diagonalSafe },
    };
  }

  return res;
}

/**
 * 解除对某个 App 的虚拟屏关押，把它的窗口搬回主屏可见区域（依然不强制抢焦点）。
 */
export async function quietReleaseApp(target) {
  const appsMap = readJson(APPS_STATE, {});
  const showRes = await sh(QWIN, ["show", String(target)]);
  if (!showRes.ok) throw new Error(showRes.err || `Failed to release ${target}`);
  const pidMatch = showRes.out.match(/pid (\d+):/);
  const resolvedPid = pidMatch ? Number(pidMatch[1]) : Number(target);
  if (resolvedPid && appsMap[resolvedPid]) {
    if (appsMap[resolvedPid].guardPid && pidAlive(appsMap[resolvedPid].guardPid)) {
      try { process.kill(appsMap[resolvedPid].guardPid, "SIGTERM"); } catch {}
    }
    delete appsMap[resolvedPid];
    writeJson(APPS_STATE, appsMap);
  }
  if (resolvedPid > 0) {
    notifyPiP({ cmd: "pip", action: "release", pid: resolvedPid }, false).catch(() => {});
  }
  return { ok: true, pid: resolvedPid, message: showRes.out };
}

async function cdpEval(port, expression, timeoutMs = 8000) {
  return new Promise((resolve) => {
    const timer = setTimeout(() => resolve({ error: "timeout" }), timeoutMs);
    (async () => {
      try {
        const res = await fetch(`http://127.0.0.1:${port}/json/list`, {
          signal: AbortSignal.timeout(3000),
        });
        const list = await res.json();
        const tab = list.find(
          (t) => t.type === "page" && !t.url.startsWith("chrome") && !t.url.startsWith("devtools")
        );
        if (!tab) { clearTimeout(timer); return resolve({ error: "no page tab" }); }
        const ws = new WebSocket(tab.webSocketDebuggerUrl);
        let id = 1;
        const pend = new Map();
        const sendCmd = (m, p = {}) =>
          new Promise((r) => { const i = id++; pend.set(i, r); ws.send(JSON.stringify({ id: i, method: m, params: p })); });
        ws.onmessage = (e) => {
          const m = JSON.parse(e.data);
          if (m.id && pend.has(m.id)) { pend.get(m.id)(m); pend.delete(m.id); }
        };
        await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; setTimeout(j, 4000); });
        // 带硬超时的 rAF 测量，遵循 NO-HANG 铁律
        const r = await sendCmd("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true });
        ws.close();
        clearTimeout(timer);
        resolve({ value: r.result?.result?.value });
      } catch (e) {
        clearTimeout(timer);
        resolve({ error: String(e?.message || e) });
      }
    })();
  });
}

export async function quietCheck() {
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
    chromeIsFrontmost: /Chrome/i.test(st.frontmost || ""),
  };
}

/* ---------------------------------------------------------------- MCP tools -- */

const TOOLS = [
  {
    name: "quiet_status",
    description:
      "Inspect the virtual display, diagonal mouse-safety coordinates, silent Chrome status, confined native apps, frontmost app, and Accessibility permission.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "quiet_start",
    description:
      "Start or reuse the invisible headful Chrome on the diagonal virtual display (60fps, visibilityState=visible, zero pixels on physical screen, never steals focus).",
    inputSchema: {
      type: "object",
      properties: {
        url: { type: "string", description: "Initial URL, default about:blank" },
        size: { type: "string", description: "Window size WxH, default 1280x860" },
        profile: { type: "string", description: "Chrome user-data-dir; default ~/.pi/agent/quietchrome/profile" },
      },
    },
  },
  {
    name: "quiet_check",
    description:
      "End-to-end silent health check: verifies virtual display diagonal mouse-safety, ~60fps rAF rate, visibilityState='visible', and confirms user's frontmost app was not disturbed.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "quiet_launch_app",
    description:
      "Launch ANY macOS GUI app silently with zero main-screen top intrusion using pre-armed NSWorkspace.OpenConfiguration + AXObserver launch-guard, confining it to the invisible virtual display (or behind user's foreground window when confine=false) with cross-PID respawn protection.",
    inputSchema: {
      type: "object",
      properties: {
        app: { type: "string", description: "App name, bundle ID, or .app path, e.g. 'Notes', 'com.apple.TextEdit', '/Applications/Calculator.app'" },
        args: { type: "array", items: { type: "string" }, description: "Optional launch arguments passed to the app" },
        confine: { type: "boolean", description: "Confine launched windows to the diagonal virtual display (default true). If false, launches silently behind user's current foreground window." },
      },
      required: ["app"],
    },
  },
  {
    name: "quiet_restart_app",
    description:
      "Atomically restart ANY macOS GUI app with zero focus theft and zero main-screen topmost pop-up: pre-arms a cross-daemon anti-recall lease, gracefully exits the old PID, launches the new instance with a 15ms AXObserver launch shield, restores user's foreground window immediately if the app attempts self-activation, and keeps cross-PID bundle supervision active.",
    inputSchema: {
      type: "object",
      properties: {
        target: { type: "string", description: "App name, PID, bundle ID, or .app path to restart (e.g. 'TextEdit', 'WPS Office', 'com.google.Chrome')" },
        confine: { type: "boolean", description: "Confine restarted app to virtual display (default true). If false, restarts silently in-place behind user's current foreground window." },
        args: { type: "array", items: { type: "string" }, description: "Optional launch arguments" },
      },
      required: ["target"],
    },
  },
  {
    name: "quiet_confine_app",
    description:
      "Move an already-running macOS app's windows off the user's physical screen onto the invisible virtual display and start a guard so popups stay hidden while rendering normally.",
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
      "Stop confining an app to the virtual display and move its windows back onto the main physical screen (without forcing focus).",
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
    description: "Stop the silent Chrome, stop all virtual-display window guards, and destroy the virtual display.",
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
      return await quietLaunchApp(args.app, args.args, { confine: args.confine });
    case "quiet_restart_app":
      return await quietRestartApp(args.target, { confine: args.confine, args: args.args });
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
            serverInfo: { name: "quiet-display", version: "2.0.0" },
            instructions:
              "Manages the diagonal mouse-safe CGVirtualDisplay, invisible headful Chrome, and background confinement for any macOS GUI app.",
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
