#!/usr/bin/env node
/**
 * quiet-vm-mcp.mjs
 * Cross-platform lazy on-demand VM / Sandbox strong-isolation MCP server:
 *  - macOS Apple Silicon: native Swift `bin/quiet-vm` (Apple Virtualization.framework) + optional Lume
 *  - Windows 10/11: native WSL2 + Windows Sandbox (.wsb) + Hyper-V detection & isolation routing
 *  - Default policy: VM/Sandbox isolation is OFF for normal tasks (0 overhead, 0 images
 *    pre-downloaded). High-risk tasks trigger `NEEDS_ISOLATION_CONFIRMATION` so
 *    the agent asks the user before choosing host vs strong isolation.
 */

import { createInterface } from "node:readline";
import { execFile, spawn } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { cpus, homedir, totalmem } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { PLUGIN_VERSION } from "./platform.mjs";

const __dirname = dirname(fileURLToPath(import.meta.url));
const PLUGIN_ROOT = dirname(__dirname);
const QUIET_VM_BIN = join(PLUGIN_ROOT, "bin", "quiet-vm");
const IS_MAC = process.platform === "darwin";
const IS_WIN = process.platform === "win32";

function getVmRoot() {
  return process.env.QUIET_VM_DIR || join(homedir(), ".quiet-computer-use", "vms");
}

function sanitizeVmName(raw) {
  return String(raw || "")
    .trim()
    .replace(/[^a-zA-Z0-9_-]/g, "");
}

function runBin(bin, args, timeoutMs = 20000) {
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

function parseJsonSafe(raw) {
  try {
    return JSON.parse(String(raw || "").trim());
  } catch {
    return null;
  }
}

function findLume() {
  if (!IS_MAC) return null;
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
  if (!IS_MAC) return { ok: false, error: "quiet-vm native Virtualization.framework engine is macOS only." };
  if (!existsSync(QUIET_VM_BIN)) {
    return { ok: false, error: `Missing binary ${QUIET_VM_BIN}. Run ./scripts/build.sh first.` };
  }
  const r = await runBin(QUIET_VM_BIN, args, timeoutMs);
  const parsed = parseJsonSafe(r.stdout);
  if (parsed) return parsed;
  return { ok: r.ok, stdout: r.stdout.trim(), stderr: r.stderr.trim(), error: r.error };
}

/* ------------------------------------------- Windows Native Isolation Engine */

async function probeWindowsIsolation() {
  const sysRoot = process.env.SystemRoot || "C:\\Windows";
  const wslExe = join(sysRoot, "System32", "wsl.exe");
  const wsbExe = join(sysRoot, "System32", "WindowsSandbox.exe");

  const wslInstalled = existsSync(wslExe);
  const sandboxAvailable = existsSync(wsbExe);

  let wslDistros = [];
  let wslStatusText = "";
  if (wslInstalled) {
    const rList = await runBin(wslExe, ["-l", "-q"], 5000);
    if (rList.ok && rList.stdout) {
      // wsl.exe outputs UTF-16LE NUL-padded characters on many Windows builds
      const cleaned = rList.stdout.replace(/\0/g, "");
      wslDistros = cleaned
        .split(/\r?\n/)
        .map((s) => s.trim())
        .filter(Boolean);
    }
    const rStat = await runBin(wslExe, ["--status"], 5000);
    wslStatusText = (rStat.stdout || rStat.stderr || "").replace(/\0/g, "").trim().slice(0, 300);
  }

  let hypervAvailable = false;
  const hvProbe = await runBin(
    "powershell.exe",
    [
      "-NoProfile",
      "-NonInteractive",
      "-WindowStyle",
      "Hidden",
      "-Command",
      "(Get-Command Get-VM -ErrorAction SilentlyContinue) -ne $null",
    ],
    4500
  );
  if (hvProbe.ok && /true/i.test(hvProbe.stdout)) {
    hypervAvailable = true;
  }

  const totalMemGb = Math.round((totalmem() / (1024 * 1024 * 1024)) * 10) / 10;
  return {
    ok: true,
    platform: "win32",
    arch: process.arch,
    cpus: cpus().length,
    memoryGb: totalMemGb,
    engines: {
      wsl2: {
        installed: wslInstalled,
        binary: wslInstalled ? wslExe : null,
        distros: wslDistros,
        status: wslStatusText || (wslInstalled ? "available" : "not installed"),
      },
      windowsSandbox: {
        available: sandboxAvailable,
        binary: sandboxAvailable ? wsbExe : null,
        note: sandboxAvailable
          ? "Windows Sandbox (.wsb) available for disposable Windows GUI/installer isolation."
          : "Windows Sandbox requires Windows 10/11 Pro/Enterprise with 'Containers-DisposableClientVM' enabled.",
      },
      hyperv: {
        cmdletsAvailable: hypervAvailable,
      },
    },
    vmRoot: getVmRoot(),
  };
}

function listWindowsSavedSandboxes() {
  const root = getVmRoot();
  if (!existsSync(root)) return [];
  const out = [];
  for (const entry of readdirSync(root, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue;
    const metaPath = join(root, entry.name, "meta.json");
    if (!existsSync(metaPath)) continue;
    const meta = parseJsonSafe(readFileSync(metaPath, "utf8"));
    if (meta) out.push(meta);
  }
  return out;
}

function buildWsbXml({ memoryMb = 4096, sharedDir = "", sharedRo = true, networking = true }) {
  const mappedBlock = sharedDir
    ? `  <MappedFolders>\n    <MappedFolder>\n      <HostFolder>${sharedDir.replace(/&/g, "&amp;").replace(/</g, "&lt;")}</HostFolder>\n      <SandboxFolder>C:\\Users\\WDAGUtilityAccount\\Desktop\\Shared</SandboxFolder>\n      <ReadOnly>${sharedRo ? "true" : "false"}</ReadOnly>\n    </MappedFolder>\n  </MappedFolders>\n`
    : "";
  return `<Configuration>\n  <VGpu>Default</VGpu>\n  <Networking>${networking ? "Enable" : "Disable"}</Networking>\n  <MemoryInMB>${memoryMb}</MemoryInMB>\n${mappedBlock}</Configuration>\n`;
}

/**
 * Assess whether a planned task warrants asking the user for VM/Sandbox strong isolation,
 * and determine the optimal lazy guest OS for the current host platform.
 */
function assessTaskRisk({ task = "", target_app = "", url = "", commands = "" } = {}) {
  const blob = `${task} ${target_app} ${url} ${commands}`.toLowerCase();

  const nativeGuest = IS_WIN ? "windows-sandbox" : "macos";
  const lightGuest = IS_WIN ? "wsl2-linux" : "linux";

  const rules = [
    {
      scope: "untrusted_software",
      guest: IS_WIN
        ? /\.(exe|msi|msix|bat|ps1)\b|installer|setup|windows/i.test(blob)
          ? "windows-sandbox"
          : "wsl2-linux"
        : /\.(dmg|pkg|app)\b|macos|finder|keychain/i.test(blob)
        ? "macos"
        : "linux",
      re: /\b(install|installer|dmg|pkg|msi|msix|exe|crack|unknown binary|untrusted|suspicious|malware|sandbox test|curl\s+.*\|\s*(sh|bash)|wget\s+.*\|\s*(sh|bash)|irm\s+.*\|\s*iex|invoke-expression)\b|安装包|未知软件|破解|可疑|病毒|木马|沙盒测试/i,
      reason: "Involves installing or executing potentially untrusted software/scripts.",
    },
    {
      scope: "system_privilege",
      guest: nativeGuest,
      re: /\b(sudo|system settings|sip|csrutil|tccutil|launchdaemon|root|keychain|security\s+add-trusted-cert|regedit|reg\s+delete|bcdedit|secpol|gpedit|set-mppreference|net\s+localgroup\s+administrators)\b|系统设置|隐私与安全性|管理员权限|关闭\s*sip|注册表/i,
      reason: "Involves elevated system privileges or OS security/privacy configuration changes.",
    },
    {
      scope: "untrusted_web_or_credentials",
      guest: lightGuest,
      re: /\b(phishing|untrusted site|sketchy|darknet|scrape untrusted|unknown link|wallet|seed phrase|banking|payment)\b|可疑链接|钓鱼|高风险网站|网银|私钥|助记词/i,
      reason: "Involves high-risk web destinations or sensitive financial/credential exposure.",
    },
    {
      scope: "destructive_fs",
      guest: lightGuest,
      re: /\b(rm\s+-rf|format disk|diskutil erase|diskpart|wipe|dd\s+if=|remove-item\s+.*-recurse\s+.*-force)\b|格式化|清空磁盘|彻底删除/i,
      reason: "Involves potentially destructive filesystem or disk operations.",
    },
  ];

  const matched = rules.filter((r) => r.re.test(blob));
  if (matched.length === 0) {
    return {
      ok: true,
      platform: process.platform,
      riskLevel: "low",
      needsConfirmation: false,
      recommendedIsolation: "none",
      message: "Low-risk task: default policy keeps VM/Sandbox isolation OFF (execute silently on host).",
    };
  }

  const primary = matched[0];
  const recGuest = matched.some((m) => m.guest === nativeGuest) ? nativeGuest : primary.guest;
  const guestHint = IS_WIN
    ? recGuest === "wsl2-linux"
      ? "Recommend lightweight WSL2 Linux isolation for web/script/CLI tasks."
      : "Task targets Windows-native installers/settings; recommend disposable Windows Sandbox (.wsb) or Hyper-V VM."
    : recGuest === "linux"
    ? "Recommend lightweight ARM64 Linux VM (~2 GB lazy image, fast boot) for web/script/CLI isolation."
    : "Task targets macOS-specific apps/installers; recommend macOS VM (lazy IPSW or Lume OCI image, ~25-40 GB).";

  return {
    ok: true,
    platform: process.platform,
    riskLevel: "high",
    code: "NEEDS_ISOLATION_CONFIRMATION",
    needsConfirmation: true,
    matchedScopes: matched.map((m) => m.scope),
    reasons: matched.map((m) => m.reason),
    recommendedIsolation: "vm",
    recommendedGuest: recGuest,
    guestHint,
    promptForUser: `检测到潜在高风险操作（${matched.map((m) => m.scope).join(", ")}）。默认不启用虚拟机/沙盒隔离，请确认：要在宿主机直接静默执行，还是启用 quiet-vm（建议 ${recGuest}）强隔离执行？`,
  };
}

const TOOLS = [
  {
    name: "vm_status",
    description:
      "Check host strong-isolation engine availability (macOS Apple Silicon Virtualization.framework + Lume, or Windows WSL2 + Windows Sandbox + Hyper-V) and host CPU/RAM headroom. Zero VM or image overhead.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "vm_assess_risk",
    description:
      "Evaluate whether a planned task has elevated risk and should prompt the user before deciding between host execution vs `quiet-vm` strong isolation (with platform-aware Linux/WSL2 vs macOS/Windows-Sandbox guest routing).",
    inputSchema: {
      type: "object",
      properties: {
        task: { type: "string", description: "Description of the task to evaluate" },
        target_app: { type: "string", description: "Optional target app name or bundle/process id" },
        url: { type: "string", description: "Optional target URL" },
        commands: { type: "string", description: "Optional shell commands to inspect" },
      },
      required: ["task"],
    },
  },
  {
    name: "vm_list",
    description:
      "List existing lazy-provisioned isolation environments (macOS native VMs + Lume, or Windows saved .wsb sandboxes + WSL2 distros).",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "vm_create",
    description:
      "Lazily provision a new isolated VM/sandbox (`os:'linux'|'macos'|'windows'`, `backend:'auto'|'native'|'lume'|'windows-sandbox'|'wsl2'`). Uses sparse/disposable definitions with zero eager image downloads.",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", description: "VM/sandbox name (alphanumeric, -, _)" },
        os: { type: "string", enum: ["linux", "macos", "windows"], description: "linux (default lightweight) | macos | windows" },
        backend: { type: "string", enum: ["auto", "native", "lume", "windows-sandbox", "wsl2"], description: "auto (default) | native | lume | windows-sandbox | wsl2" },
        cpus: { type: "number", description: "vCPU count (default 2 for Linux, 4 for macOS/Windows)" },
        memory_gb: { type: "number", description: "Memory in GB (default 2 for Linux, 4-6 for desktop OS)" },
        disk_gb: { type: "number", description: "Sparse disk cap in GB (default 16 for Linux, 40 for desktop)" },
        iso_path: { type: "string", description: "Optional ARM64 Linux ISO path (macOS native)" },
        kernel_path: { type: "string", description: "Optional direct Linux kernel path (macOS native)" },
        initrd_path: { type: "string", description: "Optional Linux initrd path (macOS native)" },
        ipsw_path: { type: "string", description: "Optional Apple IPSW path (macOS native)" },
        lume_image: { type: "string", description: "Optional Lume OCI image (macOS Lume)" },
        shared_dir: { type: "string", description: "Optional host folder to share into the VM/Sandbox" },
        shared_ro: { type: "boolean", description: "Mount shared_dir read-only (default true for safety)" },
      },
      required: ["name"],
    },
  },
  {
    name: "vm_start",
    description: "Start a created isolated VM or Windows Sandbox in the background.",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", description: "VM/sandbox name from `vm_list`" },
        backend: { type: "string", enum: ["auto", "native", "lume", "windows-sandbox", "wsl2"] },
        shared_dir: { type: "string", description: "Optional shared folder override" },
      },
      required: ["name"],
    },
  },
  {
    name: "vm_stop",
    description: "Gracefully stop/terminate a running isolated VM, WSL2 distro, or Windows Sandbox.",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", description: "VM/sandbox/WSL distro name" },
        backend: { type: "string", enum: ["auto", "native", "lume", "windows-sandbox", "wsl2"] },
      },
      required: ["name"],
    },
  },
  {
    name: "vm_exec",
    description: "Read console output or execute an isolated command inside a running VM/WSL2 distro (via WSL2, SSH, or Lume).",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", description: "VM or WSL2 distro name" },
        command: { type: "string", description: "Shell command to run inside the isolated guest" },
        ssh_host: { type: "string", description: "Optional user@ip for SSH execution" },
        tail_console: { type: "boolean", description: "If true, return recent serial console output" },
      },
      required: ["name"],
    },
  },
  {
    name: "vm_destroy",
    description: "Stop and permanently delete an isolated VM/sandbox definition and its disk image (zero residue on host).",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", description: "VM/sandbox name to destroy" },
        backend: { type: "string", enum: ["auto", "native", "lume", "windows-sandbox", "wsl2"] },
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
      if (IS_WIN) {
        const winStatus = await probeWindowsIsolation();
        return jsonRes({
          ...winStatus,
          policy: {
            defaultIsolation: "off",
            highRiskBehavior: "ask_user_before_isolating",
            smartGuestRouting: "wsl2_linux_for_web_cli_scripts__windows_sandbox_for_native_installers",
          },
        });
      }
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
      if (IS_WIN) {
        const winInfo = await probeWindowsIsolation();
        return jsonRes({
          ok: true,
          platform: "win32",
          windowsSandboxes: listWindowsSavedSandboxes(),
          wsl2Distros: winInfo.engines.wsl2.distros || [],
        });
      }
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
      const vmName = sanitizeVmName(args.name);
      if (!vmName) return jsonRes({ ok: false, error: "Invalid VM name (use alphanumeric, -, _)" }, true);

      if (IS_WIN) {
        const osType = String(args.os || "linux").toLowerCase();
        const backend = String(args.backend || "auto").toLowerCase();
        const chosen = backend === "auto" ? (osType === "windows" ? "windows-sandbox" : "wsl2") : backend;
        const dir = join(getVmRoot(), vmName);
        mkdirSync(dir, { recursive: true });
        const meta = {
          name: vmName,
          os: osType,
          backend: chosen,
          memoryGb: Number(args.memory_gb || (osType === "windows" ? 4 : 2)),
          sharedDir: args.shared_dir || "",
          sharedRo: args.shared_ro !== false,
          createdAt: new Date().toISOString(),
        };
        if (chosen === "windows-sandbox") {
          const wsbPath = join(dir, `${vmName}.wsb`);
          writeFileSync(
            wsbPath,
            buildWsbXml({
              memoryMb: Math.max(1024, Math.round(meta.memoryGb * 1024)),
              sharedDir: meta.sharedDir,
              sharedRo: meta.sharedRo,
              networking: true,
            }),
            "utf8"
          );
          meta.wsbPath = wsbPath;
        }
        writeFileSync(join(dir, "meta.json"), JSON.stringify(meta, null, 2), "utf8");
        return jsonRes({
          ok: true,
          platform: "win32",
          ...meta,
          note:
            chosen === "windows-sandbox"
              ? "Created disposable Windows Sandbox (.wsb) manifest (0 disk overhead). Call vm_start to launch."
              : "Registered WSL2 isolation profile. Use an installed WSL2 distro name with vm_exec(name, command) or install one via `wsl --install -d Ubuntu`.",
        });
      }

      const backend = String(args.backend || "auto").toLowerCase();
      if ((backend === "lume" || (backend === "auto" && args.lume_image)) && lumeBin) {
        const os = String(args.os || "linux").toLowerCase();
        const lArgs = args.lume_image
          ? ["pull", String(args.lume_image), vmName]
          : [
              "create",
              vmName,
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

      const cli = ["create", "--name", vmName, "--os", String(args.os || "linux")];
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
      const vmName = sanitizeVmName(args.name);
      if (IS_WIN) {
        const dir = join(getVmRoot(), vmName);
        const meta = existsSync(join(dir, "meta.json"))
          ? parseJsonSafe(readFileSync(join(dir, "meta.json"), "utf8"))
          : null;
        if (meta && meta.backend === "windows-sandbox" && meta.wsbPath && existsSync(meta.wsbPath)) {
          const wsbExe = join(process.env.SystemRoot || "C:\\Windows", "System32", "WindowsSandbox.exe");
          if (!existsSync(wsbExe)) {
            return jsonRes(
              {
                ok: false,
                error: "WindowsSandbox.exe not installed on this Windows edition (Home edition lacks Windows Sandbox; use WSL2 instead).",
              },
              true
            );
          }
          const child = spawn(wsbExe, [meta.wsbPath], { detached: true, stdio: "ignore", windowsHide: true });
          child.unref();
          return jsonRes({ ok: true, backend: "windows-sandbox", name: vmName, pid: child.pid, status: "starting" });
        }
        return jsonRes({
          ok: true,
          backend: "wsl2",
          name: vmName,
          status: "ready",
          note: "WSL2 starts on demand when running vm_exec(name, command).",
        });
      }

      const backend = String(args.backend || "auto").toLowerCase();
      if (backend === "lume" && lumeBin) {
        const child = spawn(lumeBin, ["run", vmName, "--no-display"], { detached: true, stdio: "ignore" });
        child.unref();
        return jsonRes({ ok: true, backend: "lume", name: vmName, pid: child.pid, status: "starting" });
      }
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
      const vmName = sanitizeVmName(args.name);
      if (IS_WIN) {
        const backend = String(args.backend || "auto").toLowerCase();
        if (backend === "windows-sandbox") {
          const r = await runBin("taskkill.exe", ["/IM", "WindowsSandboxClient.exe", "/F"], 8000);
          return jsonRes({ ok: r.ok, backend: "windows-sandbox", stdout: r.stdout.trim(), stderr: r.stderr.trim() });
        }
        const wslExe = join(process.env.SystemRoot || "C:\\Windows", "System32", "wsl.exe");
        if (existsSync(wslExe)) {
          const r = await runBin(wslExe, ["--terminate", vmName], 10000);
          return jsonRes({ ok: r.ok, backend: "wsl2", stdout: r.stdout.replace(/\0/g, "").trim(), stderr: r.stderr.replace(/\0/g, "").trim() }, !r.ok);
        }
        return jsonRes({ ok: false, error: "Neither Windows Sandbox nor WSL2 stop target available." }, true);
      }
      if (String(args.backend || "") === "lume" && lumeBin) {
        const r = await runBin(lumeBin, ["stop", vmName], 20000);
        return jsonRes({ ok: r.ok, backend: "lume", stdout: r.stdout.trim(), stderr: r.stderr.trim() }, !r.ok);
      }
      const res = await runNativeVm(["stop", "--name", vmName]);
      return jsonRes(res, !res.ok);
    }

    case "vm_exec": {
      const vmName = sanitizeVmName(args.name);
      if (args.tail_console || !args.command) {
        const logFile = join(getVmRoot(), vmName, "console.log");
        const content = existsSync(logFile) ? readFileSync(logFile, "utf8").slice(-8000) : "(no console output yet)";
        return jsonRes({ ok: true, name: vmName, consoleTail: content });
      }
      if (args.ssh_host) {
        const sshBin = IS_WIN ? "ssh.exe" : "/usr/bin/ssh";
        const r = await runBin(sshBin, ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", String(args.ssh_host), String(args.command)], 30000);
        return jsonRes({ ok: r.ok, exitCode: r.code, stdout: r.stdout, stderr: r.stderr }, !r.ok);
      }
      if (IS_WIN) {
        const wslExe = join(process.env.SystemRoot || "C:\\Windows", "System32", "wsl.exe");
        if (!existsSync(wslExe)) {
          return jsonRes({ ok: false, error: "WSL2 is not installed; provide `ssh_host` instead." }, true);
        }
        const wslArgs = vmName ? ["-d", vmName, "--", "sh", "-lc", String(args.command)] : ["--", "sh", "-lc", String(args.command)];
        const r = await runBin(wslExe, wslArgs, 30000);
        return jsonRes({ ok: r.ok, backend: "wsl2", exitCode: r.code, stdout: r.stdout, stderr: r.stderr }, !r.ok);
      }
      if (lumeBin) {
        const r = await runBin(lumeBin, ["ssh", vmName, "--", String(args.command)], 30000);
        return jsonRes({ ok: r.ok, backend: "lume", exitCode: r.code, stdout: r.stdout, stderr: r.stderr }, !r.ok);
      }
      return jsonRes({ ok: false, error: "Provide `ssh_host` (user@vm-ip), install Lume, or set `tail_console: true`." }, true);
    }

    case "vm_destroy": {
      const vmName = sanitizeVmName(args.name);
      if (IS_WIN) {
        const dir = join(getVmRoot(), vmName);
        if (existsSync(dir)) {
          rmSync(dir, { recursive: true, force: true });
          return jsonRes({ ok: true, platform: "win32", name: vmName, deletedDir: dir });
        }
        return jsonRes({ ok: false, error: `Sandbox/VM profile '${vmName}' not found under ${getVmRoot()}` }, true);
      }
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
            serverInfo: { name: "quiet-vm", version: PLUGIN_VERSION },
            instructions:
              "Cross-platform lazy on-demand VM/Sandbox strong-isolation MCP (macOS Apple Virtualization.framework + Lume; Windows WSL2 + Windows Sandbox + Hyper-V). Default OFF for normal tasks; call vm_assess_risk and ask the user before isolating high-risk tasks.",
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
