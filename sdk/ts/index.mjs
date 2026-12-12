/**
 * Zero-dependency TypeScript / ESM SDK for quiet-computer-use.
 * Works directly on Node >= 18 without `npm install` or build steps.
 */

import { spawn } from "node:child_process";
import { createInterface } from "node:readline";
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));
const IS_WIN = process.platform === "win32";

export class McpStdioClient {
  constructor(command, args = [], env = null) {
    this.command = command;
    this.args = args;
    this.env = env;
    this.proc = null;
    this.rl = null;
    this.nextId = 0;
    this.pending = new Map();
    this.readyPromise = null;
  }

  async start() {
    if (this.proc && !this.proc.killed) return;
    this.proc = spawn(this.command, this.args, {
      stdio: ["pipe", "pipe", "pipe"],
      env: { ...process.env, ...(this.env || {}) },
      windowsHide: true,
    });
    this.rl = createInterface({ input: this.proc.stdout });
    this.rl.on("line", (line) => {
      const s = line.trim();
      if (!s) return;
      let msg;
      try {
        msg = JSON.parse(s);
      } catch {
        return;
      }
      if (msg.id !== undefined && this.pending.has(msg.id)) {
        const { resolve: res, reject: rej } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        if (msg.error) rej(new Error(msg.error.message || JSON.stringify(msg.error)));
        else res(msg.result);
      }
    });
    await this.request("initialize", { protocolVersion: "2025-11-25" });
  }

  async request(method, params = {}, timeoutMs = 25000) {
    if (!this.proc || this.proc.killed) await this.start();
    const id = ++this.nextId;
    return new Promise((res, rej) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        rej(new Error(`MCP request timed out after ${timeoutMs}ms: ${method}`));
      }, timeoutMs);
      this.pending.set(id, {
        resolve: (v) => {
          clearTimeout(timer);
          res(v);
        },
        reject: (e) => {
          clearTimeout(timer);
          rej(e);
        },
      });
      this.proc.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
    });
  }

  async listTools() {
    const r = await this.request("tools/list", {});
    return r?.tools || [];
  }

  async callTool(name, args = {}) {
    const r = await this.request("tools/call", { name, arguments: args });
    const txt = (r?.content || [])
      .filter((c) => c.type === "text")
      .map((c) => c.text)
      .join("\n");
    if (r?.isError) throw new Error(txt);
    return txt;
  }

  close() {
    if (this.rl) {
      try {
        this.rl.close();
      } catch {}
      this.rl = null;
    }
    if (this.proc) {
      try {
        this.proc.kill("SIGTERM");
      } catch {}
      this.proc = null;
    }
    this.pending.clear();
  }
}

export class Computer {
  constructor(opts = {}) {
    if (opts.pluginRoot) {
      this.root = resolve(opts.pluginRoot);
    } else if (process.env.QUIET_COMPUTER_USE_ROOT) {
      this.root = resolve(process.env.QUIET_COMPUTER_USE_ROOT);
    } else {
      const candidate = resolve(__dirname, "..", "..");
      const candidates = [
        candidate,
        join(homedir(), "better-quiet-computer-use"),
        join(homedir(), "quiet-computer-use"),
        join(homedir(), ".gemini", "config", "plugins", "quiet-computer-use"),
      ];
      this.root =
        candidates.find((p) => existsSync(join(p, "mcp", "quiet-browser-mcp.mjs"))) ||
        candidate;
    }
    this.clients = new Map();
  }

  async _server(key) {
    if (this.clients.has(key)) return this.clients.get(key);
    const runNode = join(this.root, "mcp", "run-node.sh");
    const nodeEntry = (script, env = null) => {
      const full = join(this.root, "mcp", script);
      return IS_WIN ? new McpStdioClient(process.execPath, [full], env) : new McpStdioClient("/bin/sh", [runNode, full], env);
    };
    const map = {
      desktop: () => new McpStdioClient(join(this.root, "bin", IS_WIN ? "quiet-win.exe" : "quiet-mac")),
      display: () => nodeEntry("quiet-display-mcp.mjs"),
      browser: () => nodeEntry("quiet-browser-mcp.mjs", { PI_BROWSER_MODE: "host-first", PI_BROWSER_HEADLESS: "0", PI_BROWSER_QUIET: "1" }),
      vm: () => nodeEntry("quiet-vm-mcp.mjs"),
      "gemini-web": () =>
        nodeEntry("gemini-web-mcp.mjs", {
          GEMINI_WEB_BROWSER_MODE: "host-first",
          GEMINI_WEB_QUIET: "1",
          GEMINI_WEB_DESKTOP_FALLBACK: IS_WIN ? "0" : "1",
        }),
      gemini: () => new McpStdioClient(join(this.root, "bin", "gemini-desktop-mcp")),
    };
    if (!map[key]) throw new Error(`Unknown server '${key}'`);
    const c = map[key]();
    await c.start();
    this.clients.set(key, c);
    return c;
  }

  async call(server, tool, args = {}) {
    const clean = {};
    for (const [k, v] of Object.entries(args || {})) {
      if (v !== undefined) clean[k] = v;
    }
    const c = await this._server(server);
    return c.callTool(tool, clean);
  }

  // Cua-style desktop methods
  info() { return this.call("desktop", "info"); }
  apps() { return this.call("desktop", "apps"); }
  windows(pid) { return this.call("desktop", "windows", { pid }); }
  tree(pid, opts = {}) { return this.call("desktop", "tree", { pid, ...opts }); }
  find(pid, query, opts = {}) { return this.call("desktop", "find", { pid, query, ...opts }); }
  observe(pid, opts = {}) { return this.call("desktop", "observe", { pid, ...opts }); }
  perceive(opts = {}) { return this.call("desktop", "perceive", opts); }
  click(opts = {}) { return this.call("desktop", "press", opts); }
  setText(ref, text, opts = {}) { return this.call("desktop", "set", { ref, text, ...opts }); }
  typeText(pid, text, opts = {}) { return this.call("desktop", "key", { pid, text, ...opts }); }
  pressKey(pid, key, modifiers = [], opts = {}) { return this.call("desktop", "key", { pid, key, modifiers, ...opts }); }
  hotkey(pid, chord, opts = {}) { return this.call("desktop", "key", { pid, hotkey: chord, ...opts }); }
  hover(opts = {}) { return this.call("desktop", "hover", opts); }
  scroll(opts = {}) { return this.call("desktop", "scroll", opts); }
  drag(opts = {}) { return this.call("desktop", "drag", opts); }
  menu(pid, clickPath = "") { return this.call("desktop", "menu", { pid, click_path: clickPath }); }
  screenshot(opts = {}) { return this.call("desktop", "shot", opts); }
  clipboardRead() { return this.call("desktop", "clipboard", { action: "read" }); }
  clipboardWrite(opts = {}) { return this.call("desktop", "clipboard", { action: "write", ...opts }); }
  record(action = "status", opts = {}) { return this.call("desktop", "record", { action, ...opts }); }
  replay(sessionId, opts = {}) { return this.call("desktop", "replay", { session_id: sessionId, ...opts }); }

  // Quiet-specific extensions
  pip(action = "status", opts = {}) { return this.call("desktop", "pip", { action, ...opts }); }
  cursor(action = "status", opts = {}) { return this.call("desktop", "cursor", { action, ...opts }); }
  control(action = "status", opts = {}) { return this.call("desktop", "control", { action, ...opts }); }
  launchApp(app, opts = {}) { return this.call("display", "quiet_launch_app", { app, ...opts }); }
  restartApp(target, opts = {}) { return this.call("display", "quiet_restart_app", { target, ...opts }); }

  // Browser & host everyday tabs
  async hostTabs(browser = "all") { return JSON.parse(await this.call("browser", "host_tabs", { browser })); }
  async attachHostBrowser(mode = "host", opts = {}) { return JSON.parse(await this.call("browser", "attach_host_browser", { mode, ...opts })); }
  browserNavigate(url) { return this.call("browser", "navigate", { url }); }
  browserSnapshot(opts = {}) { return this.call("browser", "snapshot", opts); }

  // On-demand VM isolation
  async vmStatus() { return JSON.parse(await this.call("vm", "vm_status")); }
  async vmAssessRisk(task, opts = {}) { return JSON.parse(await this.call("vm", "vm_assess_risk", { task, ...opts })); }
  async vmCreate(name, opts = {}) { return JSON.parse(await this.call("vm", "vm_create", { name, ...opts })); }
  async vmDestroy(name) { return JSON.parse(await this.call("vm", "vm_destroy", { name })); }

  close() {
    for (const c of this.clients.values()) c.close();
    this.clients.clear();
  }
}
