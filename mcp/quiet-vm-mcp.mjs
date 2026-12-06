#!/usr/bin/env node
/**
 * quiet-vm-mcp.mjs
 * Branch: feat/mac-vm-isolation
 *
 * Unified lazy on-demand VM strong-isolation MCP server for macOS Apple Silicon.
 *  - Engine abstraction: uses zero-dependency native Swift `bin/quiet-vm`
 *    (Apple Virtualization.framework), and automatically detects & integrates
 *    with `lume` if installed on the host.
 *  - Default policy: VM isolation is OFF for normal tasks (0 overhead, 0 images
 *    pre-downloaded). High-risk tasks trigger `NEEDS_ISOLATION_CONFIRMATION` so
 *    the agent asks the user before choosing host vs VM isolation.
 *  - Smart guest routing: recommends lightweight ~2GB ARM64 Linux VM for web/script/
 *    CLI/untrusted download tasks, and macOS VM only for native macOS `.app`/`.dmg` tasks.
 */

import { createInterface } from "node:readline";
import { execFile, spawn } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));
const PLUGIN_ROOT = dirname(__dirname);
const QUIET_VM_BIN = join(PLUGIN_ROOT, "bin", "quiet-vm");
const IS_MAC = process.platform === "darwin";

function runBin(bin, args, timeoutMs = 20000) {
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

function parseJsonSafe(raw) {
  try {
    return JSON.parse(String(raw || "").trim());
  } catch {
    return null;
  }
}

function findLume() {
  const cands = [
    process.env.QUIET_LUME_BIN || "",
    "/opt/homebrew/bin/lume",
    "/usr/local/bin/lume",
    join(homedir(), ".local", "bin", "lume"),
  ];
  for (const p of cands) {
    if (p && existsSync(p)) return p;
  }
  return null;
}

async function runNativeVm(args, timeoutMs = 20000) {
  if (!IS_MAC) return { ok: false, error: "quiet-vm native engine is macOS Apple Silicon only." };
  if (!existsSync(QUIET_VM_BIN)) {
    return { ok: false, error: `Missing binary ${QUIET_VM_BIN}. Run ./scripts/build.sh first.` };
  }
  const r = await runBin(QUIET_VM_BIN, args, timeoutMs);
  const parsed = parseJsonSafe(r.stdout);
  if (parsed) return parsed;
  return { ok: r.ok, stdout: r.stdout.trim(), stderr: r.stderr.trim(), error: r.error };
}

/**
 * Assess whether a planned task warrants asking the user for VM strong isolation,
 * and determine the optimal lazy guest OS (lightweight ARM64 Linux vs macOS).
 */
function assessTaskRisk({ task = "", target_app = "", url = "", commands = "" } = {}) {
  const blob = `${task} ${target_app} ${url} ${commands}`.toLowerCase();

  const rules = [
    {
      scope: "untrusted_software",
      guest: /\.(dmg|pkg|app)\b|macos|finder|keychain/i.test(blob) ? "macos" : "linux",
      re: /\b(install|installer|dmg|pkg|crack|unknown binary|untrusted|suspicious|malware|sandbox test|curl\s+.*\|\s*(sh|bash)|wget\s+.*\|\s*(sh|bash))\b|安装包|未知软件|破解|可疑|病毒|木马|沙盒测试/i,
      reason: "Involves installing or executing potentially untrusted software/scripts.",
    },
    {
      scope: "system_privilege",
      guest: "macos",
      re: /\b(sudo|system settings|sip|csrutil|tccutil|launchdaemon|root|keychain|security\s+add-trusted-cert)\b|系统设置|隐私与安全性|管理员权限|关闭\s*sip/i,
      reason: "Involves elevated system privileges or OS security/privacy configuration changes.",
    },
    {
      scope: "untrusted_web_or_credentials",
      guest: "linux",
      re: /\b(phishing|untrusted site|sketchy|darknet|scrape untrusted|unknown link|wallet|seed phrase|banking|payment)\b|可疑链接|钓鱼|高风险网站|网银|私钥|助记词/i,
      reason: "Involves high-risk web destinations or sensitive financial/credential exposure.",
    },
    {
      scope: "destructive_fs",
      guest: "linux",
      re: /\b(rm\s+-rf|format disk|diskutil erase|wipe|dd\s+if=)\b|格式化|清空磁盘|彻底删除/i,
      reason: "Involves potentially destructive filesystem or disk operations.",
    },
  ];

  const matched = rules.filter((r) => r.re.test(blob));
  if (matched.length === 0) {
    return {
      ok: true,
      riskLevel: "low",
      needsConfirmation: false,
      recommendedIsolation: "none",
      message: "Low-risk task: default policy keeps VM isolation OFF (execute silently on host).",
    };
  }

  const primary = matched[0];
  const recGuest = matched.some((m) => m.guest === "macos") ? "macos" : primary.guest;
  return {
    ok: true,
    riskLevel: "high",
    code: "NEEDS_ISOLATION_CONFIRMATION",
    needsConfirmation: true,
    matchedScopes: matched.map((m) => m.scope),
    reasons: matched.map((m) => m.reason),
    recommendedIsolation: "vm",
    recommendedGuest: recGuest,
    guestHint:
      recGuest === "linux"
        ? "Recommend lightweight ARM64 Linux VM (~2 GB lazy image, fast boot) for web/script/CLI isolation."
        : "Task targets macOS-specific apps/installers; recommend macOS VM (lazy IPSW or Lume OCI image, ~25-40 GB).",
    promptForUser:
      `检测到潜在高风险操作（${matched.map((m) => m.scope).join(", ")}）。默认不启用虚拟机隔离，请确认：要在宿主机直接静默执行，还是启用 quiet-vm（建议 ${recGuest === "linux" ? "轻量 ARM64 Linux" : "macOS"} 虚拟机）强隔离执行？`,
  };
}

const TOOLS = [
  {
    name: "vm_status",
    description:
      "Check Apple Silicon Virtualization.framework availability, host CPU/RAM/disk headroom, Rosetta Linux status, and whether Lume is installed for hybrid compatibility. Zero VM or image overhead.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "vm_assess_risk",
    description:
      "Evaluate whether a planned task has elevated risk and should prompt the user before deciding between host execution vs `quiet-vm` strong isolation (with automatic Linux vs macOS guest routing).",
    inputSchema: {
      type: "object",
      properties: {
        task: { type: "string", description: "Description of the task to evaluate" },
        target_app: { type: "string", description: "Optional target app name or bundle id" },
        url: { type: "string", description: "Optional target URL" },
        commands: { type: "string", description: "Optional shell commands to inspect" },
      },
      required: ["task"],
    },
  },
  {
    name: "vm_list",
    description: "List existing lazy-provisioned native `quiet-vm` instances (and Lume VMs if Lume is installed).",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "vm_create",
    description:
      "Lazily provision a new isolated VM (`os:'linux'` lightweight default or `os:'macos'` for macOS-specific apps). Uses sparse disks (0 actual bytes until written) and supports both native Virtualization.framework and optional Lume OCI images.",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", description: "VM name (alphanumeric, -, _)" },
        os: { type: "string", enum: ["linux", "macos"], description: "linux (default lightweight) | macos" },
        backend: { type: "string", enum: ["auto", "native", "lume"], description: "auto (default) | native | lume" },
        cpus: { type: "number", description: "vCPU count (default 2 for Linux, 4 for macOS)" },
        memory_gb: { type: "number", description: "Memory in GB (default 2 for Linux, 6 for macOS)" },
        disk_gb: { type: "number", description: "Sparse disk cap in GB (default 16 for Linux, 40 for macOS)" },
        iso_path: { type: "string", description: "Optional ARM64 Linux ISO path for EFI boot" },
        kernel_path: { type: "string", description: "Optional direct Linux kernel path" },
        initrd_path: { type: "string", description: "Optional Linux initrd path" },
        ipsw_path: { type: "string", description: "Optional Apple IPSW path for native macOS VM" },
        lume_image: { type: "string", description: "Optional Lume OCI image (e.g. macos-sequoia-vanilla:latest) when backend=lume" },
        shared_dir: { type: "string", description: "Optional host folder to share into the VM via VirtioFS" },
        shared_ro: { type: "boolean", description: "Mount shared_dir read-only (default true for safety)" },
      },
      required: ["name"],
    },
  },
  {
    name: "vm_start",
    description: "Start a created isolated VM in the background (headless/silent, zero host focus theft).",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", description: "VM name from `vm_list`" },
        backend: { type: "string", enum: ["auto", "native", "lume"], description: "auto (default) | native | lume" },
        shared_dir: { type: "string", description: "Optional VirtioFS shared folder override" },
      },
      required: ["name"],
    },
  },
  {
    name: "vm_stop",
    description: "Gracefully stop a running isolated VM.",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", description: "VM name" },
        backend: { type: "string", enum: ["auto", "native", "lume"] },
      },
      required: ["name"],
    },
  },
  {
    name: "vm_exec",
    description: "Read console output or execute an isolated command inside a running VM (via SSH for Lume/configured guests, or console log tail for native guests).",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", description: "VM name" },
        command: { type: "string", description: "Shell command to run inside the VM (via lume ssh or configured ssh_host)" },
        ssh_host: { type: "string", description: "Optional user@ip for native VM SSH execution" },
        tail_console: { type: "boolean", description: "If true, return recent serial console output" },
      },
      required: ["name"],
    },
  },
  {
    name: "vm_destroy",
    description: "Stop and permanently delete an isolated VM and its disk image (zero residue on host).",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", description: "VM name to destroy" },
        backend: { type: "string", enum: ["auto", "native", "lume"] },
      },
      required: ["name"],
    },
  },
];

const text = (s) => ({ content: [{ type: "text", text: String(s) }] });
const jsonRes = (o, isError = false) => ({
  content: [{ type: "text", text: JSON.stringify(o, null, 2) }],
  ...(isError ? { isError: true } : {}),
});

async function callTool(name, args = {}) {
  const lumeBin = findLume();

  switch (name) {
    case "vm_status": {
      const native = await runNativeVm(["probe"]);
      return jsonRes({
        ...native,
        policy: {
          defaultIsolation: "off",
          highRiskBehavior: "ask_user_before_isolating",
          smartGuestRouting: "linux_for_web_cli_scripts__macos_for_native_apps",
        },
        lume: {
          installed: Boolean(lumeBin),
          binary: lumeBin || null,
          installHint: lumeBin
            ? "Lume detected; backend='auto' can leverage Lume prebuilt OCI images alongside native Virtualization.framework."
            : "Optional: install Lume (`curl -fsSL https://raw.githubusercontent.com/trycua/cua/main/libs/lume/scripts/install.sh | bash`) if you want prebuilt OCI macOS/Linux VM images; otherwise zero-dependency native Virtualization.framework works out of the box.",
        },
      });
    }

    case "vm_assess_risk":
      return jsonRes(assessTaskRisk(args));

    case "vm_list": {
      const native = await runNativeVm(["list"]);
      let lumeVms = [];
      if (lumeBin) {
        const lr = await runBin(lumeBin, ["ls", "--format", "json"], 8000);
        const parsed = parseJsonSafe(lr.stdout);
        if (Array.isArray(parsed)) lumeVms = parsed;
      }
      return jsonRes({
        ok: true,
        nativeVMs: native.vms || [],
        lumeVMs: lumeVms,
      });
    }

    case "vm_create": {
      const backend = String(args.backend || "auto").toLowerCase();
      if ((backend === "lume" || (backend === "auto" && args.lume_image)) && lumeBin) {
        const os = String(args.os || "linux").toLowerCase();
        const lArgs = args.lume_image
          ? ["pull", String(args.lume_image), String(args.name)]
          : [
              "create",
              String(args.name),
              "--os",
              os,
              "--cpu",
              String(args.cpus || (os === "macos" ? 4 : 2)),
              "--memory",
              `${args.memory_gb || (os === "macos" ? 6 : 2)}GB`,
              "--disk-size",
              `${args.disk_gb || (os === "macos" ? 40 : 16)}GB`,
            ];
        const r = await runBin(lumeBin, lArgs, 120000);
        return jsonRes({ ok: r.ok, backend: "lume", stdout: r.stdout.trim(), stderr: r.stderr.trim() }, !r.ok);
      }

      const cli = ["create", "--name", String(args.name), "--os", String(args.os || "linux")];
      if (args.cpus) cli.push("--cpus", String(args.cpus));
      if (args.memory_gb) cli.push("--memory-gb", String(args.memory_gb));
      if (args.disk_gb) cli.push("--disk-gb", String(args.disk_gb));
      if (args.iso_path) cli.push("--iso", String(args.iso_path));
      if (args.kernel_path) cli.push("--kernel", String(args.kernel_path));
      if (args.initrd_path) cli.push("--initrd", String(args.initrd_path));
      if (args.ipsw_path) cli.push("--ipsw", String(args.ipsw_path));
      if (args.shared_dir) cli.push("--shared-dir", String(args.shared_dir));
      if (args.shared_ro === false) cli.push("--shared-ro", "false");
      const res = await runNativeVm(cli);
      return jsonRes(res, !res.ok);
    }

    case "vm_start": {
      const vmName = String(args.name || "");
      const backend = String(args.backend || "auto").toLowerCase();
      if (backend === "lume" && lumeBin) {
        const child = spawn(lumeBin, ["run", vmName, "--no-display"], { detached: true, stdio: "ignore" });
        child.unref();
        return jsonRes({ ok: true, backend: "lume", name: vmName, pid: child.pid, status: "starting" });
      }
      // Validate first before spawning detached VM runner
      const val = await runNativeVm(["validate", "--name", vmName]);
      if (!val.ok) return jsonRes(val, true);

      const runArgs = ["run", "--name", vmName];
      if (args.shared_dir) runArgs.push("--shared-dir", String(args.shared_dir));
      const child = spawn(QUIET_VM_BIN, runArgs, { detached: true, stdio: "ignore" });
      child.unref();
      return jsonRes({
        ok: true,
        backend: "native-virtualization-framework",
        name: vmName,
        pid: child.pid,
        status: "starting",
        note: "VM launched silently in background (zero host focus theft).",
      });
    }

    case "vm_stop": {
      const vmName = String(args.name || "");
      if (String(args.backend || "") === "lume" && lumeBin) {
        const r = await runBin(lumeBin, ["stop", vmName], 20000);
        return jsonRes({ ok: r.ok, backend: "lume", stdout: r.stdout.trim(), stderr: r.stderr.trim() }, !r.ok);
      }
      const res = await runNativeVm(["stop", "--name", vmName]);
      return jsonRes(res, !res.ok);
    }

    case "vm_exec": {
      const vmName = String(args.name || "");
      if (args.tail_console || !args.command) {
        const vmRoot = process.env.QUIET_VM_DIR || join(homedir(), ".quiet-computer-use", "vms");
        const logFile = join(vmRoot, vmName, "console.log");
        const content = existsSync(logFile) ? readFileSync(logFile, "utf8").slice(-8000) : "(no console output yet)";
        return jsonRes({ ok: true, name: vmName, consoleTail: content });
      }
      if (args.ssh_host) {
        const r = await runBin("/usr/bin/ssh", ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", String(args.ssh_host), String(args.command)], 30000);
        return jsonRes({ ok: r.ok, exitCode: r.code, stdout: r.stdout, stderr: r.stderr }, !r.ok);
      }
      if (lumeBin) {
        const r = await runBin(lumeBin, ["ssh", vmName, "--", String(args.command)], 30000);
        return jsonRes({ ok: r.ok, backend: "lume", exitCode: r.code, stdout: r.stdout, stderr: r.stderr }, !r.ok);
      }
      return jsonRes({ ok: false, error: "Provide `ssh_host` (user@vm-ip), install Lume, or set `tail_console: true`." }, true);
    }

    case "vm_destroy": {
      const vmName = String(args.name || "");
      if (String(args.backend || "") === "lume" && lumeBin) {
        const r = await runBin(lumeBin, ["delete", vmName, "--force"], 20000);
        return jsonRes({ ok: r.ok, backend: "lume", stdout: r.stdout.trim(), stderr: r.stderr.trim() }, !r.ok);
      }
      const res = await runNativeVm(["destroy", "--name", vmName]);
      return jsonRes(res, !res.ok);
    }

    default:
      return text(`ERROR: unknown quiet-vm tool '${name}'`);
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
    return;
  }
  const { id, method, params } = msg;
  if (id === undefined || id === null) return;

  try {
    switch (method) {
      case "initialize":
        if (typeof params?.protocolVersion === "string" && SUPPORTED_VERSIONS.includes(params.protocolVersion)) {
          protocolVersion = params.protocolVersion;
        }
        send({
          jsonrpc: "2.0",
          id,
          result: {
            protocolVersion,
            capabilities: { tools: { listChanged: false } },
            serverInfo: { name: "quiet-vm", version: "1.0.0" },
            instructions:
              "Lazy on-demand VM strong-isolation MCP (Apple Virtualization.framework + optional Lume). Default OFF for normal tasks; call vm_assess_risk and ask the user before isolating high-risk tasks.",
          },
        });
        break;
      case "ping":
        send({ jsonrpc: "2.0", id, result: {} });
        break;
      case "tools/list":
        send({ jsonrpc: "2.0", id, result: { tools: TOOLS } });
        break;
      case "tools/call":
        send({ jsonrpc: "2.0", id, result: await callTool(params?.name || "", params?.arguments || {}) });
        break;
      default:
        send({ jsonrpc: "2.0", id, error: { code: -32601, message: `method not found: ${method}` } });
    }
  } catch (e) {
    send({
      jsonrpc: "2.0",
      id,
      result: { content: [{ type: "text", text: `ERROR: ${e?.message || String(e)}` }], isError: true },
    });
  }
});
