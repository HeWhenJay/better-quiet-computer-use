#!/usr/bin/env node
/**
 * host-browser-bridge.mjs
 * Cross-platform (macOS + Windows) extension-free, zero-focus-theft discovery and
 * attachment for already-running everyday host browsers:
 *  - macOS: Google Chrome, Safari, Microsoft Edge, Brave (DevToolsActivePort CDP + Apple Events)
 *  - Windows: Google Chrome, Microsoft Edge, Brave (DevToolsActivePort / Chrome 136+ WS CDP + silent window discovery)
 *
 * Design rules:
 *  - Never launches a browser that is not already running.
 *  - Never activates, raises, or forcefully restarts the user's everyday browser.
 *  - All Windows child processes run with `windowsHide: true` and hard timeouts.
 */

import { execFile } from "node:child_process";
import { existsSync, readFileSync, writeFileSync, unlinkSync } from "node:fs";
import { createConnection } from "node:net";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { randomBytes } from "node:crypto";
import { connectWs, writeActionShieldLease } from "./platform.mjs";

const IS_MAC = process.platform === "darwin";
const IS_WIN = process.platform === "win32";

function winLocalAppData() {
  return process.env.LOCALAPPDATA || join(homedir(), "AppData", "Local");
}

export const HOST_BROWSERS = IS_WIN
  ? {
      chrome: {
        id: "chrome",
        appName: "Google Chrome",
        processName: "chrome",
        kind: "chromium",
        userDataDir: join(winLocalAppData(), "Google", "Chrome", "User Data"),
        inspectUrl: "chrome://inspect/#remote-debugging",
      },
      edge: {
        id: "edge",
        appName: "Microsoft Edge",
        processName: "msedge",
        kind: "chromium",
        userDataDir: join(winLocalAppData(), "Microsoft", "Edge", "User Data"),
        inspectUrl: "edge://inspect/#remote-debugging",
      },
      brave: {
        id: "brave",
        appName: "Brave Browser",
        processName: "brave",
        kind: "chromium",
        userDataDir: join(winLocalAppData(), "BraveSoftware", "Brave-Browser", "User Data"),
        inspectUrl: "brave://inspect/#remote-debugging",
      },
    }
  : {
      chrome: {
        id: "chrome",
        appName: "Google Chrome",
        bundleId: "com.google.Chrome",
        kind: "chromium",
        userDataDir: join(homedir(), "Library/Application Support/Google/Chrome"),
        inspectUrl: "chrome://inspect/#remote-debugging",
      },
      safari: {
        id: "safari",
        appName: "Safari",
        bundleId: "com.apple.Safari",
        kind: "safari",
        userDataDir: null,
        inspectUrl: null,
      },
      edge: {
        id: "edge",
        appName: "Microsoft Edge",
        bundleId: "com.microsoft.edgemac",
        kind: "chromium",
        userDataDir: join(homedir(), "Library/Application Support/Microsoft Edge"),
        inspectUrl: "edge://inspect/#remote-debugging",
      },
      brave: {
        id: "brave",
        appName: "Brave Browser",
        bundleId: "com.brave.Browser",
        kind: "chromium",
        userDataDir: join(homedir(), "Library/Application Support/BraveSoftware/Brave-Browser"),
        inspectUrl: "brave://inspect/#remote-debugging",
      },
    };

function execFileWithTimeout(bin, args, timeoutMs = 12000) {
  return new Promise((resolve) => {
    execFile(
      bin,
      args,
      { timeout: timeoutMs, maxBuffer: 4 * 1024 * 1024, windowsHide: true },
      (err, stdout, stderr) => {
        resolve({
          ok: !err,
          code: err ? err.code || 1 : 0,
          stdout: String(stdout || ""),
          stderr: String(stderr || ""),
          error: err ? err.message : null,
        });
      }
    );
  });
}

function runWindowsPowerShell(script, timeoutMs = 8000) {
  const encoded = Buffer.from(
    "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8\n" + script,
    "utf16le"
  ).toString("base64");
  return execFileWithTimeout(
    "powershell.exe",
    ["-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-EncodedCommand", encoded],
    timeoutMs
  );
}

function probeTcpPortOpen(port, timeoutMs = 450) {
  return new Promise((resolve) => {
    const sock = createConnection({ host: "127.0.0.1", port: Number(port) });
    let settled = false;
    const finish = (ok) => {
      if (settled) return;
      settled = true;
      try {
        sock.destroy();
      } catch {}
      resolve(ok);
    };
    sock.setTimeout(timeoutMs);
    sock.once("connect", () => finish(true));
    sock.once("timeout", () => finish(false));
    sock.once("error", () => finish(false));
  });
}

async function runAppleScript(script, timeoutMs = 12000) {
  const tmpPath = join(tmpdir(), `quiet-host-browser-${randomBytes(6).toString("hex")}.applescript`);
  try {
    writeFileSync(tmpPath, script, "utf8");
    return await execFileWithTimeout("/usr/bin/osascript", [tmpPath], timeoutMs);
  } finally {
    try {
      unlinkSync(tmpPath);
    } catch {}
  }
}

async function runJXA(script, timeoutMs = 12000) {
  const tmpPath = join(tmpdir(), `quiet-host-browser-${randomBytes(6).toString("hex")}.js`);
  try {
    writeFileSync(tmpPath, script, "utf8");
    return await execFileWithTimeout("/usr/bin/osascript", ["-l", "JavaScript", tmpPath], timeoutMs);
  } finally {
    try {
      unlinkSync(tmpPath);
    } catch {}
  }
}

export function normalizeBrowserId(raw) {
  const s = String(raw || "all").trim().toLowerCase();
  if (!s || s === "all" || s === "auto") return "all";
  if (s.includes("chrome")) return "chrome";
  if (s.includes("safari")) return "safari";
  if (s.includes("edge") || s.includes("msedge")) return "edge";
  if (s.includes("brave")) return "brave";
  return s;
}

/**
 * Lightweight single-shot CDP WebSocket JSON-RPC helper for Windows host-browser queries/eval
 * (compatible with both classic --remote-debugging-port and Chrome 136+ DevToolsActivePort WS).
 * Uses the zero-dependency RFC 6455 client from `platform.mjs` for Node >= 18 compatibility.
 */
export async function cdpWsSession(wsUrl, fn, timeoutMs = 8000) {
  const effectiveTimeout = Number(timeoutMs) > 0 ? Number(timeoutMs) : 8000;
  let ws = null;
  const pending = new Map();
  let seq = 0;
  let settled = false;
  let closed = false;
  let didOpen = false;
  let timer = null;

  const rejectAllPending = (err) => {
    for (const { rej } of pending.values()) {
      rej(err);
    }
    pending.clear();
  };

  return new Promise((resolve, reject) => {
    const finishOk = (value) => {
      if (settled) return;
      settled = true;
      if (timer) {
        clearTimeout(timer);
        timer = null;
      }
      rejectAllPending(new Error("Host CDP session completed"));
      try {
        ws?.close();
      } catch {}
      resolve(value);
    };

    const finishErr = (err) => {
      if (settled) return;
      settled = true;
      if (timer) {
        clearTimeout(timer);
        timer = null;
      }
      rejectAllPending(err);
      try {
        ws?.close();
      } catch {}
      reject(err);
    };

    timer = setTimeout(() => {
      finishErr(new Error(`Host CDP session timed out after ${effectiveTimeout}ms`));
    }, effectiveTimeout);
    timer.unref?.();

    const sendCmd = (method, params = {}, sessionId = null) =>
      new Promise((res, rej) => {
        if (settled || closed || !ws || !ws.open || ws.closed) {
          rej(new Error("Host CDP WebSocket is closed"));
          return;
        }
        const id = ++seq;
        pending.set(id, { res, rej });
        const payload = { id, method, params };
        if (sessionId) payload.sessionId = sessionId;
        try {
          ws.send(JSON.stringify(payload));
        } catch (err) {
          pending.delete(id);
          rej(err);
        }
      });

    try {
      ws = connectWs(wsUrl, { timeoutMs: effectiveTimeout });
    } catch (err) {
      finishErr(err instanceof Error ? err : new Error(String(err)));
      return;
    }

    ws.on("message", (raw) => {
      let msg;
      try {
        msg = JSON.parse(String(raw || ""));
      } catch {
        return;
      }
      if (msg.id && pending.has(msg.id)) {
        const { res, rej } = pending.get(msg.id);
        pending.delete(msg.id);
        if (msg.error) rej(new Error(msg.error.message || JSON.stringify(msg.error)));
        else res(msg.result);
      }
    });

    ws.on("close", () => {
      closed = true;
      const err = new Error("Host CDP WebSocket closed");
      rejectAllPending(err);
      // Pre-handshake failures reject through ws.ready with the specific handshake/timeout error.
      if (didOpen && !settled) {
        finishErr(err);
      }
    });

    ws.ready
      .then(async () => {
        didOpen = true;
        if (settled || closed) return;
        const out = await fn(sendCmd);
        finishOk(out);
      })
      .catch((err) => {
        finishErr(err instanceof Error ? err : new Error(String(err)));
      });
  });
}

/**
 * Check which supported host browsers are currently running without launching any.
 */
export async function detectRunningHostBrowsers() {
  if (IS_WIN) {
    const ps = `
      $targets = @('chrome','msedge','brave')
      $procs = Get-Process -Name $targets -ErrorAction SilentlyContinue
      $byName = @{}
      foreach ($p in $procs) {
        $n = $p.ProcessName.ToLower()
        if (-not $byName.ContainsKey($n)) { $byName[$n] = @{ pids = @(); windows = @() } }
        $byName[$n].pids += $p.Id
        if ($p.MainWindowHandle -ne 0 -and -not [string]::IsNullOrWhiteSpace($p.MainWindowTitle)) {
          $byName[$n].windows += @{ pid = $p.Id; hwnd = [int64]$p.MainWindowHandle; title = $p.MainWindowTitle }
        }
      }
      # Also passively check for explicit --remote-debugging-port flags on browser processes
      $ports = @{}
      try {
        $cim = Get-CimInstance Win32_Process -Filter "Name='chrome.exe' OR Name='msedge.exe' OR Name='brave.exe'" -ErrorAction SilentlyContinue
        foreach ($c in $cim) {
          if ($c.CommandLine -match '--remote-debugging-port=(\d+)') {
            $pn = ($c.Name -replace '\.exe$','').ToLower()
            $ports[$pn] = [int]$Matches[1]
          }
        }
      } catch {}
      @{ procs = $byName; ports = $ports } | ConvertTo-Json -Depth 6 -Compress
    `;
    const r = await runWindowsPowerShell(ps, 7000);
    if (!r.ok) return [];
    let parsed = null;
    try {
      parsed = JSON.parse(r.stdout.trim() || "{}");
    } catch {
      return [];
    }
    const procs = parsed.procs || {};
    const ports = parsed.ports || {};
    const found = [];
    for (const spec of Object.values(HOST_BROWSERS)) {
      const hit = procs[spec.processName];
      if (hit && Array.isArray(hit.pids) && hit.pids.length > 0) {
        found.push({
          ...spec,
          pids: hit.pids,
          windows: Array.isArray(hit.windows) ? hit.windows : [],
          cmdLineCdpPort: ports[spec.processName] || null,
        });
      }
    }
    return found;
  }

  if (!IS_MAC) return [];
  const jxa = `
    const se = Application("System Events");
    const procs = se.applicationProcesses();
    const out = [];
    for (let i = 0; i < procs.length; i++) {
      try {
        const bid = procs[i].bundleIdentifier();
        const name = procs[i].name();
        const pid = procs[i].unixId();
        out.push({ bundleId: bid, name: name, pid: pid });
      } catch (e) {}
    }
    JSON.stringify(out);
  `;
  const r = await runJXA(jxa, 6000);
  if (!r.ok) return [];
  let procs = [];
  try {
    procs = JSON.parse(r.stdout.trim() || "[]");
  } catch {
    return [];
  }
  const runningBids = new Set(procs.map((p) => p.bundleId).filter(Boolean));
  const found = [];
  for (const spec of Object.values(HOST_BROWSERS)) {
    if (runningBids.has(spec.bundleId)) {
      const pids = procs.filter((p) => p.bundleId === spec.bundleId).map((p) => p.pid);
      found.push({ ...spec, pids });
    }
  }
  return found;
}

/**
 * Probe whether a Chromium host browser already exposes a live local CDP endpoint
 * (from default profile DevToolsActivePort, process CLI port, or an explicit port).
 * Supports Chrome 136+ `chrome://inspect/#remote-debugging` passive TCP DevToolsActivePort WS.
 */
export async function probeHostCdp(spec, httpJsonFn, explicitPort = null) {
  if (!spec || spec.kind !== "chromium") return null;

  const candidates = [];
  if (explicitPort && Number(explicitPort) > 0) {
    candidates.push({ port: Number(explicitPort), wsPath: null, source: "explicit" });
  }
  if (spec.cmdLineCdpPort && Number(spec.cmdLineCdpPort) > 0) {
    candidates.push({ port: Number(spec.cmdLineCdpPort), wsPath: null, source: "cmdline" });
  }
  if (spec.userDataDir) {
    const portFile = join(spec.userDataDir, "DevToolsActivePort");
    if (existsSync(portFile)) {
      try {
        const lines = readFileSync(portFile, "utf8")
          .split(/\r?\n/)
          .map((x) => x.trim())
          .filter(Boolean);
        const port = Number(lines[0]);
        if (Number.isInteger(port) && port > 0) {
          candidates.push({ port, wsPath: lines[1] || null, source: "DevToolsActivePort" });
        }
      } catch {}
    }
  }

  for (const c of candidates) {
    // 1. Try classic HTTP /json/version when available (does not trigger Chrome 136+ WS prompt)
    if (httpJsonFn) {
      try {
        const ver = await httpJsonFn(`http://127.0.0.1:${c.port}/json/version`, 900);
        if (ver && ver.webSocketDebuggerUrl) {
          return {
            port: c.port,
            wsUrl: ver.webSocketDebuggerUrl,
            browser: ver.Browser || spec.appName,
            source: c.source,
            httpAvailable: true,
          };
        }
      } catch {}
    }
    // 2. Chrome 136+ `chrome://inspect/#remote-debugging` exposes DevToolsActivePort WS directly
    // Use passive TCP connect check so probing never triggers duplicate Chrome allow dialogs.
    if (c.wsPath) {
      const open = await probeTcpPortOpen(c.port, 450);
      if (open) {
        return {
          port: c.port,
          wsUrl: `ws://127.0.0.1:${c.port}${c.wsPath}`,
          browser: spec.appName,
          source: "DevToolsActivePort_ws",
          httpAvailable: false,
        };
      }
    }
  }
  return null;
}

async function listWindowsCdpTabs(cdp, httpJsonFn) {
  if (cdp.httpAvailable && httpJsonFn) {
    try {
      const raw = await httpJsonFn(`http://127.0.0.1:${cdp.port}/json/list`, 1500);
      if (Array.isArray(raw)) {
        return raw
          .filter((t) => t.type === "page")
          .map((t, idx) => ({
            window_index: 0,
            tab_index: idx,
            active: idx === 0,
            targetId: t.id,
            title: t.title || "",
            url: t.url || "",
          }));
      }
    } catch {}
  }
  if (cdp.wsUrl) {
    const res = await cdpWsSession(cdp.wsUrl, async (sendCmd) => {
      const r = await sendCmd("Target.getTargets", {});
      return (r?.targetInfos || [])
        .filter((t) => t.type === "page")
        .map((t, idx) => ({
          window_index: 0,
          tab_index: idx,
          active: idx === 0,
          targetId: t.targetId,
          title: t.title || "",
          url: t.url || "",
        }));
    });
    return res;
  }
  return [];
}

/**
 * List all open windows & tabs of running everyday browsers without activating or raising any window.
 */
export async function listHostBrowserTabs({ browser = "all", httpJsonFn = null } = {}) {
  if (IS_WIN) {
    const wanted = normalizeBrowserId(browser);
    const running = await detectRunningHostBrowsers();
    const targets = wanted === "all" ? running : running.filter((b) => b.id === wanted);

    const browserSummaries = [];
    const allTabs = [];

    for (const spec of targets) {
      const cdp = await probeHostCdp(spec, httpJsonFn);
      let tabs = [];
      let errMsg = null;
      if (cdp) {
        try {
          tabs = await listWindowsCdpTabs(cdp, httpJsonFn);
        } catch (e) {
          errMsg = `CDP tab listing failed: ${e.message}`;
        }
      } else {
        // Zero-intrusion fallback: report visible top-level window titles + 1-step CDP setup hint
        tabs = (spec.windows || []).map((w, wi) => ({
          window_index: wi,
          tab_index: 0,
          active: true,
          hwnd: w.hwnd,
          title: w.title,
          url: "(enable remote debugging to inspect full URLs & background tabs)",
        }));
        errMsg = `Local remote debugging not enabled on ${spec.appName}. Open ${spec.inspectUrl || "chrome://inspect/#remote-debugging"} and toggle remote debugging on for full silent CDP tab inspection & attach.`;
      }

      browserSummaries.push({
        browser: spec.id,
        appName: spec.appName,
        processName: spec.processName,
        pids: spec.pids,
        tabCount: tabs.length,
        cdpAvailable: Boolean(cdp),
        cdpPort: cdp ? cdp.port : null,
        cdpSource: cdp ? cdp.source : null,
        hint: !cdp ? `Enable ${spec.inspectUrl || "chrome://inspect/#remote-debugging"} for full silent CDP tab control.` : null,
        error: errMsg,
      });

      for (const t of tabs) {
        allTabs.push({
          browser: spec.id,
          appName: spec.appName,
          ...t,
        });
      }
    }

    return {
      ok: true,
      platform: process.platform,
      browsers: browserSummaries,
      tabs: allTabs,
    };
  }

  if (!IS_MAC) {
    return {
      ok: false,
      error: `host_tabs is not supported on platform '${process.platform}'.`,
      browsers: [],
      tabs: [],
    };
  }

  const wanted = normalizeBrowserId(browser);
  const running = await detectRunningHostBrowsers();
  const targets = wanted === "all" ? running : running.filter((b) => b.id === wanted);

  const browserSummaries = [];
  const allTabs = [];

  for (const spec of targets) {
    const cdp = httpJsonFn ? await probeHostCdp(spec, httpJsonFn) : null;
    const jxa =
      spec.kind === "safari"
        ? `
          const app = Application("Safari");
          const wins = app.windows();
          const out = [];
          for (let wi = 0; wi < wins.length; wi++) {
            try {
              const w = wins[wi];
              const curTab = w.currentTab();
              const tabs = w.tabs();
              for (let ti = 0; ti < tabs.length; ti++) {
                try {
                  const t = tabs[ti];
                  const url = t.url() || "";
                  const title = t.name() || "";
                  const isActive = (t.index() === curTab.index());
                  out.push({ window_index: wi, tab_index: ti, active: isActive, title, url });
                } catch (e) {}
              }
            } catch (e) {}
          }
          JSON.stringify(out);
        `
        : `
          const app = Application(${JSON.stringify(spec.appName)});
          const wins = app.windows();
          const out = [];
          for (let wi = 0; wi < wins.length; wi++) {
            try {
              const w = wins[wi];
              const activeIdx = Number(w.activeTabIndex()) - 1;
              const tabs = w.tabs();
              for (let ti = 0; ti < tabs.length; ti++) {
                try {
                  const t = tabs[ti];
                  out.push({
                    window_index: wi,
                    tab_index: ti,
                    active: ti === activeIdx,
                    title: t.title() || "",
                    url: t.url() || "",
                  });
                } catch (e) {}
              }
            } catch (e) {}
          }
          JSON.stringify(out);
        `;

    const r = await runJXA(jxa, 8000);
    let tabs = [];
    let errMsg = null;
    if (r.ok) {
      try {
        tabs = JSON.parse(r.stdout.trim() || "[]");
      } catch (e) {
        errMsg = `failed to parse tab JSON: ${e.message}`;
      }
    } else {
      errMsg = (r.stderr || r.error || "Apple Events query failed").trim();
    }

    browserSummaries.push({
      browser: spec.id,
      appName: spec.appName,
      bundleId: spec.bundleId,
      pids: spec.pids,
      tabCount: tabs.length,
      cdpAvailable: Boolean(cdp),
      cdpPort: cdp ? cdp.port : null,
      cdpSource: cdp ? cdp.source : null,
      error: errMsg,
    });

    for (const t of tabs) {
      allTabs.push({
        browser: spec.id,
        appName: spec.appName,
        ...t,
      });
    }
  }

  return {
    ok: true,
    platform: process.platform,
    browsers: browserSummaries,
    tabs: allTabs,
  };
}

function escapeJsForAppleScript(js) {
  const lines = String(js || "").split(/\r?\n/);
  if (!lines.length) return '""';
  return lines
    .map((line) => `"${line.replace(/\\/g, "\\\\").replace(/"/g, '\\"')}"`)
    .join(" & (ASCII character 10) & ");
}

/**
 * Perform silent, zero-focus-theft operations on a running host browser tab
 * without restarting the user's browser:
 *  - action: "read_text" | "eval" | "navigate" | "activate_tab"
 */
export async function executeHostBrowserAction({
  browser = "chrome",
  window_index = 0,
  tab_index = null,
  action = "read_text",
  expression = "",
  url = "",
  httpJsonFn = null,
  cdp_port = null,
  bring_to_front = false,
} = {}) {
  const bid = normalizeBrowserId(browser);
  const spec = HOST_BROWSERS[bid];
  if (!spec) {
    return {
      ok: false,
      error: `Unsupported host browser '${browser}' on ${process.platform} (supported: ${Object.keys(HOST_BROWSERS).join("|")})`,
    };
  }

  const running = await detectRunningHostBrowsers();
  const runningSpec = running.find((b) => b.id === bid);
  if (!runningSpec) {
    return { ok: false, error: `${spec.appName} is not currently running (will not auto-launch host browser).` };
  }

  if (IS_WIN) {
    const cdp = await probeHostCdp(runningSpec, httpJsonFn, cdp_port);
    if (!cdp || !cdp.wsUrl) {
      return {
        ok: false,
        error: `${spec.appName} is running on Windows but does not expose a local CDP endpoint. Open ${spec.inspectUrl || "chrome://inspect/#remote-debugging"} and enable local remote debugging (no restart needed), or use sandbox quiet-browser.`,
      };
    }

    const tabs = await listWindowsCdpTabs(cdp, httpJsonFn);
    if (!tabs.length) {
      return { ok: false, error: `No page tabs found on ${spec.appName} CDP endpoint (port ${cdp.port}).` };
    }
    const tIdx = tab_index !== null && tab_index !== undefined && Number(tab_index) >= 0 ? Number(tab_index) : 0;
    const target = tabs[Math.min(tIdx, tabs.length - 1)];
    const act = String(action || "read_text").trim().toLowerCase();
    const hostPid = Array.isArray(runningSpec.pids) && runningSpec.pids.length ? Number(runningSpec.pids[0]) : 0;
    if (bring_to_front !== true && (act === "navigate" || act === "eval" || act === "activate_tab")) {
      writeActionShieldLease({
        durationMs: 2400,
        pid: hostPid,
        bundleId: spec.bundleId || "",
        reason: `host_bridge_${act}`,
      });
    }

    try {
      const out = await cdpWsSession(cdp.wsUrl, async (sendCmd) => {
        if (act === "activate_tab") {
          if (bring_to_front === true) {
            await sendCmd("Target.activateTarget", { targetId: target.targetId });
            return `${target.title} | ${target.url} (focused)`;
          }
          // Zero-intrusion default: wake the target's CDP focus/lifecycle state without calling
          // Target.activateTarget (which invokes BrowserWindow::Show() and raises the user's browser window).
          const attached = await sendCmd("Target.attachToTarget", { targetId: target.targetId, flatten: true });
          const sid = attached?.sessionId;
          if (sid) {
            await sendCmd("Emulation.setFocusEmulationEnabled", { enabled: true }, sid).catch(() => {});
            await sendCmd("Page.setWebLifecycleState", { state: "active" }, sid).catch(() => {});
          }
          return `${target.title} | ${target.url} (logically activated without raising window)`;
        }
        const attached = await sendCmd("Target.attachToTarget", { targetId: target.targetId, flatten: true });
        const sid = attached?.sessionId;
        if (!sid) throw new Error("Failed to attach CDP session to host tab");

        if (act === "navigate") {
          const safeUrl = String(url || "").trim();
          if (!safeUrl) throw new Error("url is required for navigate");
          await sendCmd("Page.navigate", { url: safeUrl }, sid);
          return `navigated: ${safeUrl}`;
        }

        const jsCode =
          act === "read_text"
            ? `(function(){ var t = (document.body && document.body.innerText) ? document.body.innerText : ''; return JSON.stringify({ title: document.title, url: location.href, text: t.slice(0, 12000), total_chars: t.length }); })()`
            : String(expression || "");
        if (!jsCode.trim()) throw new Error("expression is required for action='eval'");

        const ev = await sendCmd(
          "Runtime.evaluate",
          { expression: jsCode, returnByValue: true, awaitPromise: true },
          sid
        );
        if (ev?.exceptionDetails) {
          throw new Error(ev.exceptionDetails.text || "JS evaluation exception");
        }
        const val = ev?.result?.value;
        return typeof val === "string" ? val : JSON.stringify(val);
      });

      return {
        ok: true,
        transport: "windows-host-cdp",
        cdpPort: cdp.port,
        tab: { tab_index: target.tab_index, title: target.title, url: target.url },
        result: out,
      };
    } catch (e) {
      return { ok: false, error: `Windows host CDP ${act} failed: ${e.message}` };
    }
  }

  if (!IS_MAC) {
    return { ok: false, error: `host_eval is not supported on platform '${process.platform}'.` };
  }

  const wIdx = Math.max(0, Number(window_index || 0)) + 1; // AppleScript is 1-based
  const hasTabIdx = tab_index !== null && tab_index !== undefined && Number(tab_index) >= 0;
  const tIdx = hasTabIdx ? Number(tab_index) + 1 : null;
  const act = String(action || "read_text").trim().toLowerCase();
  const hostPid = Array.isArray(runningSpec.pids) && runningSpec.pids.length ? Number(runningSpec.pids[0]) : 0;
  if (bring_to_front !== true && (act === "navigate" || act === "eval" || act === "activate_tab")) {
    writeActionShieldLease({
      durationMs: 2400,
      pid: hostPid,
      bundleId: spec.bundleId || "",
      reason: `host_bridge_${act}`,
    });
  }

  if (act === "activate_tab") {
    if (!tIdx) return { ok: false, error: "tab_index (0-based) is required for activate_tab" };
    const script =
      spec.kind === "safari"
        ? `tell application "Safari"\n  set current tab of window ${wIdx} to tab ${tIdx} of window ${wIdx}\n  return (name of tab ${tIdx} of window ${wIdx}) & " | " & (URL of tab ${tIdx} of window ${wIdx})\nend tell`
        : `tell application "${spec.appName}"\n  set active tab index of window ${wIdx} to ${tIdx}\n  return (title of tab ${tIdx} of window ${wIdx}) & " | " & (URL of tab ${tIdx} of window ${wIdx})\nend tell`;
    const r = await runAppleScript(script, 10000);
    return r.ok
      ? { ok: true, result: r.stdout.trim(), note: "switched tab silently (window not activated)" }
      : { ok: false, error: (r.stderr || r.error || "activate_tab failed").trim() };
  }

  if (act === "navigate") {
    const safeUrl = String(url || "").trim();
    if (!safeUrl) return { ok: false, error: "url is required for navigate" };
    const escUrl = safeUrl.replace(/\\/g, "\\\\").replace(/"/g, '\\"');
    const script =
      spec.kind === "safari"
        ? `tell application "Safari"\n  set targetTab to ${tIdx ? `tab ${tIdx} of window ${wIdx}` : `current tab of window ${wIdx}`}\n  set URL of targetTab to "${escUrl}"\n  return "navigated: " & "${escUrl}"\nend tell`
        : `tell application "${spec.appName}"\n  set targetTab to ${tIdx ? `tab ${tIdx} of window ${wIdx}` : `active tab of window ${wIdx}`}\n  set URL of targetTab to "${escUrl}"\n  return "navigated: " & "${escUrl}"\nend tell`;
    const r = await runAppleScript(script, 10000);
    return r.ok
      ? { ok: true, result: r.stdout.trim(), note: "navigated silently (window not activated)" }
      : { ok: false, error: (r.stderr || r.error || "navigate failed").trim() };
  }

  const jsCode =
    act === "read_text"
      ? `(function(){ var t = (document.body && document.body.innerText) ? document.body.innerText : ''; return JSON.stringify({ title: document.title, url: location.href, text: t.slice(0, 12000), total_chars: t.length }); })()`
      : String(expression || "");

  if (!jsCode.trim()) {
    return { ok: false, error: "expression is required for action='eval'" };
  }

  const escapedJs = escapeJsForAppleScript(jsCode);
  const script =
    spec.kind === "safari"
      ? `tell application "Safari"\n  set targetTab to ${tIdx ? `tab ${tIdx} of window ${wIdx}` : `current tab of window ${wIdx}`}\n  do JavaScript ${escapedJs} in targetTab\nend tell`
      : `tell application "${spec.appName}"\n  set targetTab to ${tIdx ? `tab ${tIdx} of window ${wIdx}` : `active tab of window ${wIdx}`}\n  execute targetTab javascript ${escapedJs}\nend tell`;

  const r = await runAppleScript(script, 15000);
  if (!r.ok) {
    const errText = (r.stderr || r.error || "").trim();
    const hint =
      /Allow JavaScript from Apple Events|Apple Events.*JavaScript/i.test(errText)
        ? spec.kind === "safari"
          ? " Hint: In Safari, enable Settings -> Advanced -> Show features for web developers, then Develop -> Allow JavaScript from Apple Events (or use sandbox quiet-browser)."
          : ` Hint: In ${spec.appName}, enable View -> Developer -> Allow JavaScript from Apple Events, or enable chrome://inspect/#remote-debugging for full CDP attach.`
        : "";
    return { ok: false, error: errText + hint };
  }
  return { ok: true, result: r.stdout.trim() };
}
