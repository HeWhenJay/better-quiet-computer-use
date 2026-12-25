#!/usr/bin/env node
/**
 * quiet-cli.mjs
 * Branch: feat/cli-and-sdk
 *
 * Unified zero-dependency CLI for `quiet-computer-use`.
 * Provides Cua-style `call` & convenience subcommands across all local MCP
 * servers (mac/win, display, browser, vm, gemini) plus one-command MCP config
 * export for any MCP-compatible host (Claude Code, Cursor, Codex, Windsurf,
 * Cline, Antigravity, etc.).
 */

import { spawn } from "node:child_process";
import { createInterface } from "node:readline";
import { existsSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  readFastBrainConfig,
  sanitizeFastBrainConfig,
  saveFastBrainConfig,
  clearFastBrainConfig,
  probeAvailableFastModels,
} from "../mcp/fast-brain.mjs";

const __dirname = dirname(fileURLToPath(import.meta.url));
const PLUGIN_ROOT = dirname(__dirname);
const IS_MAC = process.platform === "darwin";
const IS_WIN = process.platform === "win32";

export function resolveServerSpec(serverName, rootDir = PLUGIN_ROOT) {
  const key = String(serverName || "mac").trim().toLowerCase();
  const runNode = join(rootDir, "mcp", "run-node.sh");
  const nodeExec = IS_WIN ? process.execPath : "/bin/sh";

  const map = {
    mac: {
      name: "quiet-mac",
      command: join(rootDir, "bin", IS_WIN ? "quiet-win.exe" : "quiet-mac"),
      args: [],
    },
    desktop: {
      name: IS_WIN ? "quiet-win" : "quiet-mac",
      command: join(rootDir, "bin", IS_WIN ? "quiet-win.exe" : "quiet-mac"),
      args: [],
    },
    win: {
      name: "quiet-win",
      command: join(rootDir, "bin", "quiet-win.exe"),
      args: [],
    },
    display: {
      name: "quiet-display",
      command: nodeExec,
      args: IS_WIN ? [join(rootDir, "mcp", "quiet-display-mcp.mjs")] : [runNode, join(rootDir, "mcp", "quiet-display-mcp.mjs")],
    },
    browser: {
      name: "quiet-browser",
      command: nodeExec,
      args: IS_WIN ? [join(rootDir, "mcp", "quiet-browser-mcp.mjs")] : [runNode, join(rootDir, "mcp", "quiet-browser-mcp.mjs")],
      env: { PI_BROWSER_MODE: "host-first", PI_BROWSER_HEADLESS: "0", PI_BROWSER_QUIET: "1" },
    },
    vm: {
      name: "quiet-vm",
      command: nodeExec,
      args: IS_WIN ? [join(rootDir, "mcp", "quiet-vm-mcp.mjs")] : [runNode, join(rootDir, "mcp", "quiet-vm-mcp.mjs")],
    },
    "gemini-web": {
      name: "gemini-web",
      command: nodeExec,
      args: IS_WIN ? [join(rootDir, "mcp", "gemini-web-mcp.mjs")] : [runNode, join(rootDir, "mcp", "gemini-web-mcp.mjs")],
      env: {
        GEMINI_WEB_BROWSER_MODE: "host-first",
        GEMINI_WEB_QUIET: "1",
        GEMINI_WEB_DESKTOP_FALLBACK: IS_WIN ? "0" : "1",
      },
    },
    gemini: {
      name: IS_WIN ? "gemini-web" : "gemini-desktop",
      command: IS_WIN ? nodeExec : join(rootDir, "bin", "gemini-desktop-mcp"),
      args: IS_WIN ? [join(rootDir, "mcp", "gemini-web-mcp.mjs")] : [],
    },
  };
  const spec = map[key];
  if (!spec) throw new Error(`Unknown server '${serverName}' (use desktop|mac|win|display|browser|vm|gemini-web|gemini)`);
  return spec;
}

export async function invokeMcpOnce(serverName, method, params = {}, { timeoutMs = 25000, rootDir = PLUGIN_ROOT } = {}) {
  const spec = resolveServerSpec(serverName, rootDir);
  return new Promise((resolvePromise, reject) => {
    const child = spawn(spec.command, spec.args, {
      stdio: ["pipe", "pipe", "pipe"],
      env: { ...process.env, ...(spec.env || {}) },
      windowsHide: true,
    });
    const rl = createInterface({ input: child.stdout });
    const pending = new Map();
    let stderrBuf = "";
    let settled = false;
    let exitFallbackTimer = null;

    const clearTimers = () => {
      clearTimeout(timer);
      if (exitFallbackTimer) {
        clearTimeout(exitFallbackTimer);
        exitFallbackTimer = null;
      }
    };

    const cleanup = () => {
      clearTimers();
      rl.close();
      try {
        child.kill("SIGTERM");
      } catch {}
    };

    const finishOk = (value) => {
      if (settled) return;
      settled = true;
      cleanup();
      resolvePromise(value);
    };

    const finishErr = (err) => {
      if (settled) return;
      settled = true;
      cleanup();
      reject(err);
    };

    const timer = setTimeout(() => {
      finishErr(new Error(`MCP call timed out after ${timeoutMs}ms (${spec.name} ${method})`));
    }, timeoutMs);
    timer.unref?.();

    child.stderr.on("data", (d) => {
      stderrBuf += d.toString();
    });
    child.stdin.on("error", () => {});

    rl.on("line", (line) => {
      const s = line.trim();
      if (!s) return;
      let msg;
      try {
        msg = JSON.parse(s);
      } catch {
        return;
      }
      if (msg.id !== undefined && pending.has(msg.id)) {
        const cb = pending.get(msg.id);
        pending.delete(msg.id);
        cb(msg);
      }
    });

    const handleChildEnd = (code, signal) => {
      if (settled) return;
      const detail = stderrBuf.trim();
      finishErr(
        new Error(
          `MCP server exited unexpectedly (${spec.name}, code=${code ?? "null"}, signal=${signal || "none"})${detail ? `\nstderr: ${detail}` : ""}`
        )
      );
    };

    child.on("error", (err) => {
      finishErr(err);
    });
    child.on("close", (code, signal) => {
      handleChildEnd(code, signal);
    });
    child.on("exit", (code, signal) => {
      if (settled || exitFallbackTimer) return;
      exitFallbackTimer = setTimeout(() => handleChildEnd(code, signal), 50);
      exitFallbackTimer.unref?.();
    });

    const sendReq = (id, m, p) =>
      new Promise((res, rej) => {
        if (settled) {
          rej(new Error(`MCP call already settled (${spec.name})`));
          return;
        }
        pending.set(id, res);
        try {
          child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method: m, params: p }) + "\n");
        } catch (err) {
          pending.delete(id);
          rej(err);
        }
      });

    (async () => {
      try {
        await sendReq(1, "initialize", { protocolVersion: "2025-11-25" });
        const resp = await sendReq(2, method, params);
        if (resp.error) {
          finishErr(new Error(resp.error.message || JSON.stringify(resp.error)));
        } else {
          finishOk(resp.result);
        }
      } catch (e) {
        if (!settled) {
          const detail = stderrBuf.trim();
          finishErr(new Error(`${e.message}${detail ? `\nstderr: ${detail}` : ""}`));
        }
      }
    })();
  });
}

function buildExportConfig(target, { withGemini = false, withVm = true } = {}) {
  const desktopKey = IS_WIN ? "quiet-win" : "quiet-mac";
  const servers = {};
  servers[desktopKey] = {
    command: join(PLUGIN_ROOT, "bin", IS_WIN ? "quiet-win.exe" : "quiet-mac"),
  };
  const makeNodeEntry = (scriptName, extraEnv = null) => {
    const scriptPath = join(PLUGIN_ROOT, "mcp", scriptName);
    const entry = IS_WIN
      ? { command: "node", args: [scriptPath] }
      : { command: "/bin/sh", args: [join(PLUGIN_ROOT, "mcp", "run-node.sh"), scriptPath] };
    if (extraEnv) entry.env = extraEnv;
    return entry;
  };
  servers["quiet-display"] = makeNodeEntry("quiet-display-mcp.mjs");
  servers["quiet-browser"] = makeNodeEntry("quiet-browser-mcp.mjs", {
    PI_BROWSER_MODE: "host-first",
    PI_BROWSER_HEADLESS: "0",
    PI_BROWSER_QUIET: "1",
  });
  if (withVm) {
    servers["quiet-vm"] = makeNodeEntry("quiet-vm-mcp.mjs");
  }
  servers["gemini-web"] = makeNodeEntry("gemini-web-mcp.mjs", {
    GEMINI_WEB_BROWSER_MODE: "host-first",
    GEMINI_WEB_QUIET: "1",
    GEMINI_WEB_DESKTOP_FALLBACK: IS_WIN ? "0" : "1",
  });
  if (withGemini && IS_MAC) {
    servers["gemini-desktop"] = {
      command: join(PLUGIN_ROOT, "bin", "gemini-desktop-mcp"),
    };
  }

  const t = String(target || "mcp").toLowerCase();
  if (t === "codex") {
    const lines = ["# Paste into ~/.codex/config.toml"];
    for (const [k, v] of Object.entries(servers)) {
      lines.push(`\n[mcp_servers."${k}"]`);
      lines.push(`command = ${JSON.stringify(v.command)}`);
      if (v.args && v.args.length) lines.push(`args = ${JSON.stringify(v.args)}`);
      if (v.env) {
        lines.push(`[mcp_servers."${k}".env]`);
        for (const [ek, ev] of Object.entries(v.env)) {
          lines.push(`${ek} = ${JSON.stringify(ev)}`);
        }
      }
    }
    return lines.join("\n");
  }
  return JSON.stringify({ mcpServers: servers }, null, 2);
}

function printResult(res) {
  if (res && Array.isArray(res.content)) {
    for (const item of res.content) {
      if (item.type === "text") console.log(item.text);
    }
    if (res.isError) process.exitCode = 1;
    return;
  }
  console.log(JSON.stringify(res, null, 2));
}

function usage() {
  console.log(`quiet-cli — Unified CLI for quiet-computer-use

Usage:
  quiet-cli tools [desktop|display|browser|vm|gemini-web|gemini]
  quiet-cli call <server> <tool> ['{"arg":"value"}']
  quiet-cli apps
  quiet-cli windows <pid>
  quiet-cli observe <pid> [windowIdx]
  quiet-cli perceive <pid> [windowIdx]
  quiet-cli key <pid> <hotkey-or-key>
  quiet-cli clipboard [read|types|snapshot|restore]
  quiet-cli host-tabs [all|chrome|safari]
  quiet-cli fast-brain [status|probe|set <provider> <model>|clear]
  quiet-cli vm-status
  quiet-cli vm-risk "<task description>"
  quiet-cli export-config --target <mcp|claude-code|cursor|codex|windsurf|antigravity> [--with-gemini] [--no-vm]
`);
}

async function main() {
  const argv = process.argv.slice(2);
  const cmd = argv[0];
  if (!cmd || cmd === "-h" || cmd === "--help" || cmd === "help") {
    usage();
    return;
  }

  if (cmd === "export-config") {
    const tIdx = argv.indexOf("--target");
    const target = tIdx >= 0 && argv[tIdx + 1] ? argv[tIdx + 1] : "mcp";
    const withGemini = IS_MAC && (argv.includes("--with-gemini") || existsSync("/Applications/Gemini.app"));
    const withVm = !argv.includes("--no-vm");
    console.log(buildExportConfig(target, { withGemini, withVm }));
    return;
  }

  if (cmd === "tools") {
    const srv = argv[1] || "desktop";
    const res = await invokeMcpOnce(srv, "tools/list", {});
    const names = (res.tools || []).map((t) => `${t.name} — ${String(t.description || "").slice(0, 90)}`);
    console.log(`${srv} (${names.length} tools):\n` + names.map((x) => "  " + x).join("\n"));
    return;
  }

  if (cmd === "call") {
    const srv = argv[1];
    const tool = argv[2];
    const rawArgs = argv[3] || "{}";
    if (!srv || !tool) throw new Error("Usage: quiet-cli call <server> <tool> ['{\"k\":\"v\"}']");
    const parsedArgs = JSON.parse(rawArgs);
    const res = await invokeMcpOnce(srv, "tools/call", { name: tool, arguments: parsedArgs });
    printResult(res);
    return;
  }

  if (cmd === "apps") {
    printResult(await invokeMcpOnce("desktop", "tools/call", { name: "apps", arguments: {} }));
    return;
  }
  if (cmd === "windows") {
    const pid = Number(argv[1]);
    if (!pid) throw new Error("Usage: quiet-cli windows <pid>");
    printResult(await invokeMcpOnce("desktop", "tools/call", { name: "windows", arguments: { pid } }));
    return;
  }
  if (cmd === "observe") {
    const pid = Number(argv[1]);
    if (!pid) throw new Error("Usage: quiet-cli observe <pid> [window]");
    const win = Number(argv[2] || 0);
    printResult(await invokeMcpOnce("desktop", "tools/call", { name: "observe", arguments: { pid, window: win } }));
    return;
  }
  if (cmd === "perceive") {
    const pid = Number(argv[1]);
    if (!pid) throw new Error("Usage: quiet-cli perceive <pid> [window]");
    const win = Number(argv[2] || 0);
    printResult(await invokeMcpOnce("desktop", "tools/call", { name: "perceive", arguments: { pid, window: win } }));
    return;
  }
  if (cmd === "key") {
    const pid = Number(argv[1]);
    const chord = argv[2] || "";
    if (!pid || !chord) throw new Error("Usage: quiet-cli key <pid> <key-or-hotkey>");
    printResult(await invokeMcpOnce("desktop", "tools/call", { name: "key", arguments: { pid, hotkey: chord } }));
    return;
  }
  if (cmd === "clipboard") {
    const action = argv[1] || "read";
    printResult(await invokeMcpOnce("desktop", "tools/call", { name: "clipboard", arguments: { action } }));
    return;
  }
  if (cmd === "host-tabs") {
    const browser = argv[1] || "all";
    printResult(await invokeMcpOnce("browser", "tools/call", { name: "host_tabs", arguments: { browser } }));
    return;
  }
  if (cmd === "vm-status") {
    printResult(await invokeMcpOnce("vm", "tools/call", { name: "vm_status", arguments: {} }));
    return;
  }
  if (cmd === "vm-risk") {
    const task = argv.slice(1).join(" ");
    if (!task) throw new Error('Usage: quiet-cli vm-risk "<task description>"');
    printResult(await invokeMcpOnce("vm", "tools/call", { name: "vm_assess_risk", arguments: { task } }));
    return;
  }
  if (cmd === "fast-brain") {
    const sub = String(argv[1] || "status").trim().toLowerCase();
    if (sub === "probe") {
      console.log(JSON.stringify(await probeAvailableFastModels(), null, 2));
      return;
    }
    if (sub === "clear") {
      console.log(JSON.stringify(clearFastBrainConfig(), null, 2));
      return;
    }
    if (sub === "set" || sub === "configure") {
      const provider = argv[2];
      const model = argv[3];
      if (!provider || !model) {
        throw new Error("Usage: quiet-cli fast-brain set <provider> <model> [--base-url URL] [--api-key-env ENV] [--api-key KEY]");
      }
      const flagVal = (flag) => {
        const idx = argv.indexOf(flag);
        return idx >= 0 && argv[idx + 1] ? argv[idx + 1] : undefined;
      };
      const saved = saveFastBrainConfig({
        provider,
        model,
        base_url: flagVal("--base-url"),
        api_key_env: flagVal("--api-key-env"),
        api_key: flagVal("--api-key"),
      });
      console.log(JSON.stringify(saved, null, 2));
      return;
    }
    console.log(JSON.stringify(sanitizeFastBrainConfig(readFastBrainConfig()), null, 2));
    return;
  }

  throw new Error(`Unknown command '${cmd}'. Run 'quiet-cli --help'.`);
}

if (process.argv[1] && resolve(process.argv[1]) === resolve(fileURLToPath(import.meta.url))) {
  main().catch((err) => {
    console.error(`[quiet-cli] ERROR: ${err.message}`);
    process.exit(1);
  });
}
