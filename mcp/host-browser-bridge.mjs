#!/usr/bin/env node
/**
 * host-browser-bridge.mjs
 * Branch: feat/mac-host-browser-attach
 *
 * Extension-free, zero-focus-theft discovery and attachment for already-running
 * everyday host browsers on macOS (Google Chrome, Safari, Microsoft Edge, Brave).
 *
 * Design rules:
 *  - Never launches a browser that is not already running (checks pgrep / System Events first).
 *  - Never calls `activate` or raises host browser windows.
 *  - Never forcefully restarts or closes the user's everyday browser.
 *  - Probes default user-data-dir `DevToolsActivePort` so full trusted CDP attach
 *    works automatically whenever local remote debugging is enabled, while gracefully
 *    falling back to silent Apple Events (JXA/AppleScript) otherwise.
 */

import { execFile } from "node:child_process";
import { existsSync, readFileSync, writeFileSync, unlinkSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { randomBytes } from "node:crypto";

const IS_MAC = process.platform === "darwin";

export const HOST_BROWSERS = {
  chrome: {
    id: "chrome",
    appName: "Google Chrome",
    bundleId: "com.google.Chrome",
    kind: "chromium",
    userDataDir: join(homedir(), "Library/Application Support/Google/Chrome"),
  },
  safari: {
    id: "safari",
    appName: "Safari",
    bundleId: "com.apple.Safari",
    kind: "safari",
    userDataDir: null,
  },
  edge: {
    id: "edge",
    appName: "Microsoft Edge",
    bundleId: "com.microsoft.edgemac",
    kind: "chromium",
    userDataDir: join(homedir(), "Library/Application Support/Microsoft Edge"),
  },
  brave: {
    id: "brave",
    appName: "Brave Browser",
    bundleId: "com.brave.Browser",
    kind: "chromium",
    userDataDir: join(homedir(), "Library/Application Support/BraveSoftware/Brave-Browser"),
  },
};

function execFileWithTimeout(bin, args, timeoutMs = 12000) {
  return new Promise((resolve) => {
    execFile(bin, args, { timeout: timeoutMs, maxBuffer: 4 * 1024 * 1024 }, (err, stdout, stderr) => {
      resolve({
        ok: !err,
        code: err ? err.code || 1 : 0,
        stdout: String(stdout || ""),
        stderr: String(stderr || ""),
        error: err ? err.message : null,
      });
    });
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
  if (s.includes("edge")) return "edge";
  if (s.includes("brave")) return "brave";
  return s;
}

/**
 * Check which supported host browsers are currently running without launching any.
 */
export async function detectRunningHostBrowsers() {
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
 * (from default profile DevToolsActivePort or an explicit port).
 */
export async function probeHostCdp(spec, httpJsonFn, explicitPort = null) {
  if (!spec || spec.kind !== "chromium") return null;

  const candidates = [];
  if (explicitPort && Number(explicitPort) > 0) {
    candidates.push({ port: Number(explicitPort), wsPath: null, source: "explicit" });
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
    try {
      const ver = await httpJsonFn(`http://127.0.0.1:${c.port}/json/version`, 1200);
      if (ver && ver.webSocketDebuggerUrl) {
        return {
          port: c.port,
          wsUrl: ver.webSocketDebuggerUrl,
          browser: ver.Browser || spec.appName,
          source: c.source,
        };
      }
    } catch {}
  }
  return null;
}

/**
 * List all open windows & tabs of running everyday macOS browsers without
 * activating or raising any browser window.
 */
export async function listHostBrowserTabs({ browser = "all", httpJsonFn = null } = {}) {
  if (!IS_MAC) {
    return {
      ok: false,
      error: "host_tabs is currently implemented for macOS (Windows host-browser bridge pending).",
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
              let curUrl = "";
              try { curUrl = curTab.url() || ""; } catch (e) {}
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
 * Perform silent, zero-focus-theft operations on a host Chrome/Safari/Edge/Brave tab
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
} = {}) {
  if (!IS_MAC) {
    return { ok: false, error: "host_eval is currently implemented for macOS only." };
  }

  const bid = normalizeBrowserId(browser);
  const spec = HOST_BROWSERS[bid];
  if (!spec) {
    return { ok: false, error: `Unsupported host browser '${browser}' (use chrome|safari|edge|brave)` };
  }

  const running = await detectRunningHostBrowsers();
  if (!running.some((b) => b.id === bid)) {
    return { ok: false, error: `${spec.appName} is not currently running (will not auto-launch host browser).` };
  }

  const wIdx = Math.max(0, Number(window_index || 0)) + 1; // AppleScript is 1-based
  const hasTabIdx = tab_index !== null && tab_index !== undefined && Number(tab_index) >= 0;
  const tIdx = hasTabIdx ? Number(tab_index) + 1 : null;
  const act = String(action || "read_text").trim().toLowerCase();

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
