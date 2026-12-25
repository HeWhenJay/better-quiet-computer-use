/**
 * quiet-computer-use 跨平台常量与进程工具。
 *
 * macOS 与 Windows 共用同一套 MCP 服务：本模块集中处理平台差异
 * （quietwin/quiet-cursor 路径、Chrome/Edge 解析、命名管道与哨兵、进程树终止），
 * 业务逻辑仍留在各自的 MCP 服务里。
 */

import { execFileSync, spawn } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import net from "node:net";
import tls from "node:tls";
import crypto from "node:crypto";
import { homedir, tmpdir, userInfo } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));

export const IS_WIN = process.platform === "win32";
export const PLUGIN_ROOT = dirname(__dirname);
export const PLUGIN_VERSION = (() => {
  try {
    const raw = JSON.parse(readFileSync(join(PLUGIN_ROOT, "plugin.json"), "utf8"));
    const v = String(raw?.version || "").trim();
    if (v) return v;
  } catch {}
  return "2.3.0";
})();
export const BIN_DIR = join(PLUGIN_ROOT, "bin");
export const QWIN = join(BIN_DIR, IS_WIN ? "quietwin.exe" : "quietwin");

const MAC_CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const MAC_EDGE = "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge";
const UID_NUM = typeof process.getuid === "function" ? process.getuid() : 0;
const PIPE_PREFIX = "\\\\.\\pipe\\";

let lastCursorSpawnAt = 0;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/**
 * 规范化标识 token，规则与 C# `IpcPaths.SanitizeToken` 保持一致。
 */
export function sanitizeToken(raw, fallback = "default") {
  const cleaned = String(raw || "")
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9_-]/g, "_")
    .replace(/^_+|_+$/g, "");
  return cleaned || fallback;
}

export function getNormalizedUserName() {
  let raw = "";
  try {
    raw = userInfo().username || "";
  } catch {
    raw = process.env.USERNAME || process.env.USER || "";
  }
  return sanitizeToken(raw, "default");
}

function inferBrowserKind(binPath) {
  return /msedge|microsoft edge/i.test(String(binPath || "")) ? "edge" : "chrome";
}

function windowsBrowserCandidates(kind) {
  const programFiles = process.env.ProgramFiles || "C:\\Program Files";
  const programFilesX86 = process.env["ProgramFiles(x86)"] || "C:\\Program Files (x86)";
  const localAppData = process.env.LOCALAPPDATA;
  if (kind === "edge") {
    const list = [
      join(programFilesX86, "Microsoft\\Edge\\Application\\msedge.exe"),
      join(programFiles, "Microsoft\\Edge\\Application\\msedge.exe"),
    ];
    if (localAppData) list.push(join(localAppData, "Microsoft\\Edge\\Application\\msedge.exe"));
    return list;
  }
  const list = [
    join(programFiles, "Google\\Chrome\\Application\\chrome.exe"),
    join(programFilesX86, "Google\\Chrome\\Application\\chrome.exe"),
  ];
  if (localAppData) list.push(join(localAppData, "Google\\Chrome\\Application\\chrome.exe"));
  return list;
}

/**
 * 探测浏览器可执行文件并返回 `{ bin, kind }`，支持 `"auto"` / `"chrome"` / `"edge"`。
 */
export function resolveBrowserInfo(preferred = "auto") {
  const rawPref = String(preferred || "auto").trim();
  const lowerPref = rawPref.toLowerCase();

  if (lowerPref !== "auto" && lowerPref !== "chrome" && lowerPref !== "edge") {
    if (rawPref && existsSync(rawPref)) {
      return { bin: rawPref, kind: inferBrowserKind(rawPref) };
    }
  }

  let effectivePref = lowerPref === "chrome" || lowerPref === "edge" ? lowerPref : "auto";
  if (effectivePref === "auto") {
    const envOverrides = [
      process.env.QUIET_BROWSER,
      process.env.PI_BROWSER_BIN,
      process.env.PI_BROWSER_CHROME,
    ];
    for (const val of envOverrides) {
      const trimmed = String(val || "").trim();
      if (!trimmed) continue;
      const lowerVal = trimmed.toLowerCase();
      if (lowerVal === "chrome" || lowerVal === "edge") {
        effectivePref = lowerVal;
        break;
      }
      if (lowerVal !== "auto" && existsSync(trimmed)) {
        return { bin: trimmed, kind: inferBrowserKind(trimmed) };
      }
    }
  }

  if (!IS_WIN) {
    if (effectivePref === "edge") return { bin: MAC_EDGE, kind: "edge" };
    if (effectivePref === "chrome") return { bin: MAC_CHROME, kind: "chrome" };
    if (existsSync(MAC_CHROME)) return { bin: MAC_CHROME, kind: "chrome" };
    if (existsSync(MAC_EDGE)) return { bin: MAC_EDGE, kind: "edge" };
    return { bin: MAC_CHROME, kind: "chrome" };
  }

  const chromeCandidates = windowsBrowserCandidates("chrome");
  const edgeCandidates = windowsBrowserCandidates("edge");

  if (effectivePref === "edge") {
    return { bin: edgeCandidates.find((p) => existsSync(p)) || edgeCandidates[0], kind: "edge" };
  }
  if (effectivePref === "chrome") {
    return { bin: chromeCandidates.find((p) => existsSync(p)) || chromeCandidates[0], kind: "chrome" };
  }

  const foundChrome = chromeCandidates.find((p) => existsSync(p));
  if (foundChrome) return { bin: foundChrome, kind: "chrome" };
  const foundEdge = edgeCandidates.find((p) => existsSync(p));
  if (foundEdge) return { bin: foundEdge, kind: "edge" };
  return { bin: chromeCandidates[0], kind: "chrome" };
}

/**
 * 向后兼容字符串路径导出；内部委托给 `resolveBrowserInfo(preferred)`。
 */
export function resolveBrowserBinary(preferred = "auto") {
  return resolveBrowserInfo(preferred).bin;
}

export function cursorSocketPath() {
  if (IS_WIN) {
    const override = (process.env.QUIET_CURSOR_PIPE || process.env.QUIET_CURSOR_SOCKET || "").trim();
    if (override) {
      if (override.toLowerCase().startsWith(PIPE_PREFIX) || override.includes("\\") || override.includes("/")) {
        return override;
      }
      return PIPE_PREFIX + override;
    }
    return `${PIPE_PREFIX}quiet-cursor-${getNormalizedUserName()}`;
  }
  return (process.env.QUIET_CURSOR_SOCKET || "").trim() || `/tmp/quiet-cursor-${UID_NUM}.sock`;
}

function cursorPipeName() {
  const full = cursorSocketPath();
  return full.toLowerCase().startsWith(PIPE_PREFIX) ? full.slice(PIPE_PREFIX.length) : full;
}

export function abortSentinelPath() {
  const override = (process.env.QUIET_ABORT_FILE || "").trim();
  if (override) return override;
  if (IS_WIN) {
    return join(tmpdir(), `quiet-computer-use-abort-${getNormalizedUserName()}.json`);
  }
  return `/tmp/quiet-computer-use-abort-${UID_NUM}`;
}

export function pauseMarkerPath(targetKey) {
  const safeKey = sanitizeToken(targetKey, "unknown");
  if (IS_WIN) {
    return join(tmpdir(), `quiet-win-pause-${getNormalizedUserName()}-${safeKey}.json`);
  }
  return `/tmp/quiet-win-pause-${UID_NUM}-${safeKey}`;
}

export function actionShieldPath() {
  if (IS_WIN) {
    return join(tmpdir(), `quiet-computer-use-action-shield-${getNormalizedUserName()}.json`);
  }
  return `/tmp/quiet-win-guard-${UID_NUM}/cdp-action-shield.json`;
}

/**
 * 写入跨进程短期 CDP 操作护盾租约（供 macOS `quietwin` / Windows `quietwin.exe` 读取）。
 * 当浏览器因网页新开标签页、`window.open` 或异步 `window.focus()` 自激活时，
 * 守护进程可据此一票否决误召回，并在毫秒级将焦点归还给用户前一个前台应用。
 */
export function writeActionShieldLease({
  durationMs = 1800,
  pid = 0,
  bundleId = "",
  reason = "cdp_action",
} = {}) {
  try {
    const targetPath = actionShieldPath();
    const dir = dirname(targetPath);
    if (!existsSync(dir)) {
      mkdirSync(dir, { recursive: true, mode: IS_WIN ? undefined : 0o700 });
    }
    const now = Date.now();
    const dur = Math.max(200, Math.min(15000, Number(durationMs) || 1800));
    const payload = JSON.stringify({
      version: 1,
      pid: Number(pid) > 0 ? Number(pid) : 0,
      bundleId: String(bundleId || ""),
      startedAtMs: now,
      untilMs: now + dur,
      reason: String(reason || "cdp_action"),
    });
    const tmpPath = `${targetPath}.tmp.${process.pid}.${now}`;
    writeFileSync(tmpPath, payload, { encoding: "utf8", mode: IS_WIN ? undefined : 0o600 });
    try {
      renameSync(tmpPath, targetPath);
    } catch {
      writeFileSync(targetPath, payload, "utf8");
      try {
        rmSync(tmpPath, { force: true });
      } catch {}
    }
    if (!IS_WIN) {
      try {
        chmodSync(targetPath, 0o600);
      } catch {}
    }
    return true;
  } catch {
    return false;
  }
}

export function hostGuardConfigPath(bundleId = "com.google.Chrome") {
  const safe = String(bundleId || "host").replace(/[^a-zA-Z0-9._-]/g, "_");
  if (IS_WIN) {
    return join(tmpdir(), `quiet-host-guard-${getNormalizedUserName()}-${safe}.json`);
  }
  return `/tmp/quiet-win-guard-${UID_NUM}/host-guard-${safe}.json`;
}

export function hostGuardPidPath(bundleId = "com.google.Chrome") {
  const safe = String(bundleId || "host").replace(/[^a-zA-Z0-9._-]/g, "_");
  if (IS_WIN) {
    return join(tmpdir(), `quiet-host-guard-${getNormalizedUserName()}-${safe}.pid`);
  }
  return `/tmp/quiet-win-guard-${UID_NUM}/host-guard-${safe}.pid`;
}

export function readHostGuardConfig(bundleId = "com.google.Chrome") {
  try {
    const p = hostGuardConfigPath(bundleId);
    if (!existsSync(p)) return null;
    return JSON.parse(readFileSync(p, "utf8"));
  } catch {
    return null;
  }
}

export function writeHostGuardConfig({
  bundleId = "com.google.Chrome",
  pid = 0,
  vdisplay = null,
  agentWids = null,
  mergeWids = true,
} = {}) {
  try {
    const targetPath = hostGuardConfigPath(bundleId);
    const dir = dirname(targetPath);
    if (!existsSync(dir)) {
      mkdirSync(dir, { recursive: true, mode: IS_WIN ? undefined : 0o700 });
    }
    const existing = mergeWids ? readHostGuardConfig(bundleId) || {} : {};
    const prevWids = Array.isArray(existing.agentWids) ? existing.agentWids.map(Number).filter((n) => n > 0) : [];
    const nextWids = Array.isArray(agentWids)
      ? Array.from(new Set([...(mergeWids ? prevWids : []), ...agentWids.map(Number).filter((n) => n > 0)]))
      : prevWids;
    const payload = JSON.stringify({
      pid: Number(pid) > 0 ? Number(pid) : Number(existing.pid || 0),
      bundleId: String(bundleId || existing.bundleId || ""),
      vdisplay: vdisplay || existing.vdisplay || null,
      agentWids: nextWids,
      updatedAtMs: Date.now(),
    });
    const now = Date.now();
    const tmpPath = `${targetPath}.tmp.${process.pid}.${now}`;
    writeFileSync(tmpPath, payload, { encoding: "utf8", mode: IS_WIN ? undefined : 0o600 });
    try {
      renameSync(tmpPath, targetPath);
    } catch {
      writeFileSync(targetPath, payload, "utf8");
      try {
        rmSync(tmpPath, { force: true });
      } catch {}
    }
    if (!IS_WIN) {
      try {
        chmodSync(targetPath, 0o600);
      } catch {}
    }
    return true;
  } catch {
    return false;
  }
}

export const VDISPLAY_DEFAULT_IDLE_SEC = (() => {
  const raw = process.env.QUIET_VDISPLAY_IDLE_SEC;
  if (raw === undefined || raw === "") return 210;
  const n = Number(raw);
  return Number.isFinite(n) && n >= 0 ? n : 210;
})();

export const VDISPLAY_DEFAULT_GRACE_SEC = (() => {
  const raw = process.env.QUIET_VDISPLAY_GRACE_SEC;
  if (raw === undefined || raw === "") return 10;
  const n = Number(raw);
  return Number.isFinite(n) && n >= 1 ? n : 10;
})();

export function guardDirPath() {
  if (IS_WIN) {
    return join(tmpdir(), `quiet-win-guard-${getNormalizedUserName()}`);
  }
  return `/tmp/quiet-win-guard-${UID_NUM}`;
}

export function vdisplayLeaseDir() {
  return join(guardDirPath(), "vdisplay-leases");
}

export function vdisplayLeasePath(key) {
  const safe = String(key || "default").replace(/[^a-zA-Z0-9._-]/g, "_");
  return join(vdisplayLeaseDir(), `${safe}.json`);
}

function atomicWriteJson(targetPath, data) {
  const dir = dirname(targetPath);
  if (!existsSync(dir)) {
    mkdirSync(dir, { recursive: true, mode: IS_WIN ? undefined : 0o700 });
  }
  const now = Date.now();
  const payload = JSON.stringify(data);
  const tmpPath = `${targetPath}.tmp.${process.pid}.${now}`;
  writeFileSync(tmpPath, payload, { encoding: "utf8", mode: IS_WIN ? undefined : 0o600 });
  try {
    renameSync(tmpPath, targetPath);
  } catch {
    writeFileSync(targetPath, payload, "utf8");
    try {
      rmSync(tmpPath, { force: true });
    } catch {}
  }
  if (!IS_WIN) {
    try {
      chmodSync(targetPath, 0o600);
    } catch {}
  }
}

/**
 * 写入/续期 macOS `vdisplay` 活跃使用租约（每持有方独立文件，避免多 MCP 并发写覆盖）。
 * 注意：由于 MCP 进程通常随宿主长期常驻，租约必须依赖滑动 `expiresAtMs` 判断活跃度。
 */
export function writeVdisplayLease({
  key = `proc-${process.pid}`,
  kind = "generic",
  ttlMs = Math.max(5000, (VDISPLAY_DEFAULT_IDLE_SEC || 210) * 1000),
  pid = process.pid,
  targetPid = 0,
  reason = "active_use",
} = {}) {
  if (IS_WIN) return false;
  try {
    const now = Date.now();
    const clampedTtl = Math.max(2000, Math.min(86400 * 1000, Number(ttlMs) || 210000));
    atomicWriteJson(vdisplayLeasePath(key), {
      version: 1,
      key: String(key || "default"),
      kind: String(kind || "generic"),
      pid: Number(pid) > 0 ? Number(pid) : 0,
      targetPid: Number(targetPid) > 0 ? Number(targetPid) : 0,
      reason: String(reason || "active_use"),
      updatedAtMs: now,
      expiresAtMs: now + clampedTtl,
    });
    return true;
  } catch {
    return false;
  }
}

export function removeVdisplayLease(key) {
  if (IS_WIN || !key) return false;
  try {
    rmSync(vdisplayLeasePath(key), { force: true });
    return true;
  } catch {
    return false;
  }
}

export function listLiveVdisplayLeases({ prune = true } = {}) {
  if (IS_WIN) return [];
  const dir = vdisplayLeaseDir();
  if (!existsSync(dir)) return [];
  const now = Date.now();
  const live = [];
  let names = [];
  try {
    names = readdirSync(dir);
  } catch {
    return [];
  }
  for (const name of names) {
    if (!name.endsWith(".json")) continue;
    const full = join(dir, name);
    try {
      const obj = JSON.parse(readFileSync(full, "utf8"));
      const expiresAtMs = Number(obj?.expiresAtMs || 0);
      const ownerPid = Number(obj?.pid || 0);
      const expired = !(expiresAtMs > now);
      const ownerDead = ownerPid > 0 && !pidAlive(ownerPid);
      if (expired || ownerDead) {
        if (prune) {
          try { rmSync(full, { force: true }); } catch {}
        }
        continue;
      }
      live.push(obj);
    } catch {
      if (prune) {
        try { rmSync(full, { force: true }); } catch {}
      }
    }
  }
  return live;
}

export function clearAllVdisplayLeases() {
  if (IS_WIN) return;
  const dir = vdisplayLeaseDir();
  if (!existsSync(dir)) return;
  try {
    for (const name of readdirSync(dir)) {
      if (name.endsWith(".json")) {
        try { rmSync(join(dir, name), { force: true }); } catch {}
      }
    }
  } catch {}
}

export function findRunningVdisplayPids() {
  if (IS_WIN) return [];
  try {
    const out = execFileSync("/usr/bin/pgrep", ["-x", "vdisplay"], {
      timeout: 2500,
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
    if (!out) return [];
    const pids = [];
    for (const line of out.split(/\r?\n/)) {
      const pid = Number(line.trim());
      if (!pid || !pidAlive(pid)) continue;
      try {
        const comm = execFileSync("/bin/ps", ["-p", String(pid), "-o", "command="], {
          timeout: 1500,
          encoding: "utf8",
          stdio: ["ignore", "pipe", "ignore"],
        }).trim();
        if (/(^|\/)vdisplay(\s|$)/.test(comm)) pids.push(pid);
      } catch {
        pids.push(pid);
      }
    }
    return pids;
  } catch {
    return [];
  }
}

export function hasActiveVdisplayConsumers() {
  if (IS_WIN) return false;
  const now = Date.now();
  // 1. Live sliding leases from quiet-browser / quiet-display / gemini-desktop
  if (listLiveVdisplayLeases({ prune: true }).length > 0) return true;

  // 2. Active CDP action shield
  try {
    const sp = actionShieldPath();
    if (existsSync(sp)) {
      const shield = JSON.parse(readFileSync(sp, "utf8"));
      if (Number(shield?.untilMs || 0) > now) return true;
    }
  } catch {}

  // 3. Active launch/restart guard lease (excluding host-guard-*.json and cdp-action-shield.json)
  const gdir = guardDirPath();
  if (existsSync(gdir)) {
    try {
      for (const name of readdirSync(gdir)) {
        if (!name.endsWith(".json")) continue;
        if (name === "cdp-action-shield.json" || name.startsWith("host-guard-")) continue;
        try {
          const obj = JSON.parse(readFileSync(join(gdir, name), "utf8"));
          if (Number(obj?.suppressRecallUntilMs || 0) > now) return true;
        } catch {}
      }
    } catch {}
  }

  const stateDir = join(homedir(), ".pi", "agent", "quietchrome");
  // 4. Live unpaused confined apps
  try {
    const appsPath = join(stateDir, "confined-apps.json");
    if (existsSync(appsPath)) {
      const apps = JSON.parse(readFileSync(appsPath, "utf8"));
      for (const [k, info] of Object.entries(apps || {})) {
        const pid = Number(k) > 0 ? Number(k) : Number(info?.ownerPids?.[0] || 0);
        if (pid > 0 && pidAlive(pid) && !existsSync(`/tmp/quiet-win-pause-${UID_NUM}-${pid}`)) {
          return true;
        }
      }
    }
  } catch {}

  // 5. Live unpaused sandbox browser
  try {
    const stPath = join(stateDir, "state.json");
    if (existsSync(stPath)) {
      const st = JSON.parse(readFileSync(stPath, "utf8"));
      const chromePid = Number(st?.chromePid || 0);
      if (
        st?.mode !== "offscreen-sandbox" &&
        chromePid > 0 &&
        pidAlive(chromePid) &&
        !existsSync(`/tmp/quiet-win-pause-${UID_NUM}-${chromePid}`)
      ) {
        return true;
      }
    }
  } catch {}

  return false;
}

/**
 * 若当前已没有任何活跃的虚拟屏使用方（租约、护盾、未召回的隔离 App / 沙盒浏览器），
 * 向所有残留 `vdisplay` 发送 SIGTERM，由 `vdisplay` 在销毁前静默疏散滞留窗口并退出。
 */
export async function maybeStopIdleVdisplay({ reason = "idle", graceMs = 900 } = {}) {
  if (IS_WIN) return { closed: false, pids: [] };
  if (hasActiveVdisplayConsumers()) return { closed: false, pids: [] };
  const pids = findRunningVdisplayPids();
  if (!pids.length) return { closed: false, pids: [] };
  const closed = [];
  for (const pid of pids) {
    try {
      process.kill(pid, "SIGTERM");
      closed.push(pid);
    } catch {}
  }
  if (closed.length && graceMs > 0) {
    const deadline = Date.now() + graceMs;
    while (Date.now() < deadline) {
      if (closed.every((p) => !pidAlive(p))) break;
      await sleep(80);
    }
  }
  if (closed.length) {
    console.error(`[quiet-vdisplay] requested auto-close for pid(s) ${closed.join(",")} (${reason})`);
  }
  return { closed: closed.length > 0, pids: closed };
}

export function cursorBinaryPath(rootDir = PLUGIN_ROOT) {
  return join(rootDir || PLUGIN_ROOT, "bin", IS_WIN ? "quiet-cursor.exe" : "quiet-cursor");
}

export function readAbortSentinel() {
  const path = abortSentinelPath();
  if (!existsSync(path)) return { active: false };
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8"));
    return {
      active: true,
      reason: parsed?.reason ? String(parsed.reason) : "Emergency stop active",
      source: parsed?.source ? String(parsed.source) : "",
    };
  } catch {
    return { active: true, reason: "Emergency stop active", source: "" };
  }
}

function sendCursorOnce(payloadObj, timeoutMs) {
  const target = cursorSocketPath();
  return new Promise((resolve) => {
    let settled = false;
    let connected = false;
    let errCode = "";
    let buf = "";

    const finish = (result) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve(result);
    };

    let sock = null;
    const timer = setTimeout(() => {
      try {
        sock?.destroy();
      } catch {}
      finish({ ok: false, code: "ETIMEDOUT" });
    }, timeoutMs);
    timer.unref?.();

    try {
      sock = net.createConnection(target);
      sock.on("connect", () => {
        connected = true;
        try {
          sock.write(JSON.stringify(payloadObj) + "\n");
        } catch (err) {
          try {
            sock.destroy();
          } catch {}
          finish({ ok: false, code: err?.code || "EWRITE" });
        }
      });
      sock.on("data", (chunk) => {
        buf += chunk.toString("utf8");
        const nl = buf.indexOf("\n");
        if (nl < 0) return;
        const firstLine = buf.slice(0, nl).trim();
        try {
          sock.destroy();
        } catch {}
        if (!firstLine) {
          finish({ ok: true, value: { ok: true } });
          return;
        }
        try {
          finish({ ok: true, value: JSON.parse(firstLine) });
        } catch {
          finish({ ok: true, value: { ok: true, raw: firstLine } });
        }
      });
      sock.on("end", () => {
        if (!connected) {
          finish({ ok: false, code: errCode || "ECONNRESET" });
          return;
        }
        const trimmed = buf.trim();
        if (!trimmed) {
          finish({ ok: true, value: { ok: true } });
          return;
        }
        try {
          finish({ ok: true, value: JSON.parse(trimmed) });
        } catch {
          finish({ ok: true, value: { ok: true, raw: trimmed } });
        }
      });
      sock.on("error", (err) => {
        errCode = err?.code || "ERROR";
        try {
          sock.destroy();
        } catch {}
        finish({ ok: false, code: errCode });
      });
    } catch (err) {
      finish({ ok: false, code: err?.code || "ERROR" });
    }
  });
}

/**
 * 向 `quiet-cursor` 发送单行 JSON IPC 消息，连接失败时按需静默拉起守护进程并等待就绪后重发。
 */
export async function sendCursorIpc(
  payloadObj,
  { timeoutMs = 250, autoLaunch = true, rootDir = PLUGIN_ROOT } = {}
) {
  const first = await sendCursorOnce(payloadObj, timeoutMs);
  if (first.ok) return first.value;

  const canRetry = first.code === "ENOENT" || first.code === "ECONNREFUSED";
  if (!autoLaunch || !canRetry) return null;

  const binPath = cursorBinaryPath(rootDir);
  if (!existsSync(binPath)) return null;

  const now = Date.now();
  if (now - lastCursorSpawnAt >= 3000) {
    lastCursorSpawnAt = now;
    try {
      const args = IS_WIN
        ? ["--pipe", cursorPipeName(), "--abort-file", abortSentinelPath(), "--idle-exit", "600"]
        : ["--socket", cursorSocketPath(), "--abort-file", abortSentinelPath(), "--idle-exit", "600"];
      const child = spawn(binPath, args, {
        detached: true,
        stdio: "ignore",
        windowsHide: true,
      });
      child.unref();
    } catch {
      return null;
    }
  }

  const deadline = Date.now() + 1500;
  while (Date.now() < deadline) {
    await sleep(60);
    const retry = await sendCursorOnce(payloadObj, timeoutMs);
    if (retry.ok) return retry.value;
  }
  return null;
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
export function fastBrainConfigPath() {
  const override = String(process.env.QUIET_FAST_BRAIN_CONFIG || "").trim();
  if (override) return override;
  return join(homedir(), ".quiet-computer-use", "fast-brain.json");
}

export function connectWs(url, opts = {}) {
  const timeoutMs =
    typeof opts === "number" && Number.isFinite(opts) && opts > 0
      ? opts
      : Number(opts?.timeoutMs) > 0
        ? Number(opts.timeoutMs)
        : 15000;
  const headers = opts && typeof opts === "object" && opts.headers ? opts.headers : null;
  return new Rfc6455WebSocket(url, { timeoutMs, headers });
}

class Rfc6455WebSocket {
  constructor(url, { timeoutMs, headers = null }) {
    let parsed;
    try {
      parsed = new URL(url);
    } catch {
      throw new Error(`unsupported ws url: ${url}`);
    }
    const isSecure = parsed.protocol === "wss:";
    if (parsed.protocol !== "ws:" && !isSecure) throw new Error(`unsupported ws url: ${url}`);

    this.url = url;
    this.host = parsed.hostname.replace(/^\[|\]$/g, "");
    this.port = Number(parsed.port || (isSecure ? 443 : 80));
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

    this.sock = isSecure
      ? tls.connect({ host: this.host, port: this.port, servername: this.host })
      : net.connect({ host: this.host, port: this.port });
    this.sock.setNoDelay?.(true);

    const extraHeaderLines =
      headers && typeof headers === "object"
        ? Object.entries(headers)
            .filter(([k, v]) => k && v !== undefined && v !== null)
            .map(([k, v]) => `${k}: ${String(v)}\r\n`)
            .join("")
        : "";

    this.sock.on(isSecure ? "secureConnect" : "connect", () => {
      this.sock.write(
        `GET ${this.path} HTTP/1.1\r\n` +
          `Host: ${this.hostHeader}\r\n` +
          `Upgrade: websocket\r\n` +
          `Connection: Upgrade\r\n` +
          `Sec-WebSocket-Key: ${this.key}\r\n` +
          `Sec-WebSocket-Version: 13\r\n` +
          extraHeaderLines +
          `\r\n`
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
    if (this.open) {
      try {
        this._frame(0x8, Buffer.alloc(0));
      } catch {}
    }
    this.closed = true;
    this.open = false;
    this._clearTimer();
    try {
      this.sock.end();
    } catch {}
    try {
      this.sock.destroy();
    } catch {}
    this._emit("close");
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
      const acceptMatch = head.match(/\r\nsec-websocket-accept\s*:\s*([^\r\n]+)/i);
      const expectedAccept = crypto
        .createHash("sha1")
        .update(this.key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
        .digest("base64");
      if (!acceptMatch || acceptMatch[1].trim() !== expectedAccept) {
        return this._fail(new Error("websocket handshake failed: invalid Sec-WebSocket-Accept"));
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

/* ------------------------------------ Built-in Browser Modal Dialog Cleanup -- */

export function isInternalModalDialogUrl(url) {
  const u = String(url || "");
  return (
    /^(edge|chrome):\/\/(sync-confirmation|signin-dice-web-intercept|profile-picker|intro|welcome|what-is-new)/i.test(u) ||
    /^(edge|chrome):\/\/[a-z0-9-]+-dialog\b/i.test(u)
  );
}

const DIALOG_DISMISS_EXPR = `(() => {
  const roots = [document];
  for (let i = 0; i < roots.length; i++) {
    const r = roots[i];
    if (!r || !r.querySelectorAll) continue;
    for (const el of r.querySelectorAll("*")) {
      if (el.shadowRoot) roots.push(el.shadowRoot);
    }
  }
  const safeSelectors = [
    "#got-it-button",
    "#cancelButton",
    "#notNowButton",
    "#decline-button",
  ];
  const fallbackSelectors = /sync-confirmation/i.test(location.href)
    ? ["fluent-button", "cr-button", "button"]
    : [];
  for (const sel of [...safeSelectors, ...fallbackSelectors]) {
    for (const r of roots) {
      for (const btn of r.querySelectorAll(sel)) {
        if (!btn.disabled) {
          btn.click();
          return { clicked: sel };
        }
      }
    }
  }
  window.close();
  return { closed: true };
})()`;

const dismissingDialogUrls = new Set();

export async function dismissDialogTargetWs(wsUrl) {
  if (!wsUrl || dismissingDialogUrls.has(wsUrl)) return;
  dismissingDialogUrls.add(wsUrl);
  let ws = null;
  let timer = null;
  try {
    ws = connectWs(wsUrl, { timeoutMs: 2500 });
    const pending = new Map();
    let nextId = 1;
    ws.on("message", (data) => {
      let msg;
      try { msg = JSON.parse(data); } catch { return; }
      if (msg.id && pending.has(msg.id)) {
        const done = pending.get(msg.id);
        pending.delete(msg.id);
        done(msg);
      }
    });
    ws.on("close", () => {
      for (const done of pending.values()) done(null);
      pending.clear();
    });
    await ws.ready;
    const evalPromise = new Promise((resolveDone) => {
      const reqId = nextId++;
      pending.set(reqId, resolveDone);
      ws.send(
        JSON.stringify({
          id: reqId,
          method: "Runtime.evaluate",
          params: { expression: DIALOG_DISMISS_EXPR, returnByValue: true, awaitPromise: true },
        })
      );
    });
    await Promise.race([
      evalPromise,
      new Promise((resolveDone) => {
        timer = setTimeout(resolveDone, 1500);
        timer.unref?.();
      }),
    ]);
  } catch {
  } finally {
    if (timer) clearTimeout(timer);
    try { ws?.close(); } catch {}
    dismissingDialogUrls.delete(wsUrl);
  }
}

export async function dismissBuiltinBrowserDialogs(port) {
  if (!port) return;
  try {
    const res = await fetch(`http://127.0.0.1:${port}/json/list`, {
      signal: AbortSignal.timeout(2000),
    });
    const list = await res.json();
    if (!Array.isArray(list)) return;
    const modals = list.filter((t) => isInternalModalDialogUrl(t?.url) && t?.webSocketDebuggerUrl);
    await Promise.allSettled(modals.map((t) => dismissDialogTargetWs(t.webSocketDebuggerUrl)));
  } catch {}
}
