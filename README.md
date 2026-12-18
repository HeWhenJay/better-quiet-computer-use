# Better Quiet Computer Use

**English** | [简体中文](./README.zh-CN.md)

Zero-intrusion, cross-platform (**macOS & Windows 10/11**) silent Computer Use suite for **any MCP-compatible AI agent** (Claude Code, Cursor, Codex, Windsurf, Cline, etc.) — featuring symmetric 23-tool native desktop control, Codex-style multi-window live Picture-in-Picture preview, invisible virtual-display / off-screen sandbox GUI & browser automation, extension-free host browser attach, on-demand VM/Sandbox isolation, cross-platform Gemini Web automation, unified CLI, and zero-dependency Python/TS SDKs.

---

## Live Real-Machine Demos

Verified single-take desktop captures on real hardware with **zero foreground interruption** and **zero physical cursor hijacking**.

### Windows 11 25H2 (Build 26200)

> **Live Audit Result:** `AI Focus Stolen: 0` · `Mouse Hijack: 0 px` · [Watch Full HD MP4](./assets/demo-win.mp4)

<p align="center">
  <img src="./assets/demo-win.gif" alt="Windows 11 25H2 single-take zero-focus automation demo" width="880" />
</p>

1. **Zero-Focus Write & Click** — Silent Win32 `WM_SETTEXT` input and `BM_CLICK` invocation on background native controls without raising or focusing the target window.
2. **Background Mouse-Wheel Scroll** — Smooth wheel scrolling across a 60-line multi-page document (`P1 -> P6 (96%)`) while the user's workspace stays locked in foreground.
3. **Smooth Press & Drag** — Continuous background dragging on a progress slider (`18% -> 87%`) and Kanban card transfer (`In Progress -> Verified`).
4. **2-Column Live PiP Grid & Off-Screen WinRT OCR** — Real-time multi-window Picture-in-Picture (`Focus -> Grid`) paired with native `Windows.Media.Ocr` on an off-screen sandbox window.

<details>
<summary><strong>macOS 15.3 (Apple Silicon) Real-Machine Demo</strong> — click to expand (GIF + Full HD 1080p MP4)</summary>

<br />

> **Live Audit Result:** `AI Focus Stolen: 0` · `AI Physical Mouse Hijack: 0 px` · [Watch Full HD 1080p MP4](./assets/demo.mp4)

<p align="center">
  <img src="./assets/demo.gif" alt="macOS 15.3 real-machine zero-focus automation demo" width="880" />
</p>

1. **00:00–00:05 · Zero Focus Theft & Silent AX Write/Click**: Direct `AXValue` write and `AXPress` on a background window while the foreground workspace remains completely untouched.
2. **00:05–00:10 · Background Mouse-Wheel Scrolling**: Smooth single-channel `.pixel` wheel scrolling (`scroll(pid, direction: "down")`) turns multi-page documents without an `AXScrollBar` ref.
3. **00:10–00:16 · Background Left-Button Press & Drag**: Smoothstep `drag()` pulls a background slider (`18% → 86%`) and drags a Kanban card across columns (`In Progress → Verified ✓`).
4. **00:16–00:20 · Codex-Style Multi-Window Live PiP (Focus → 2-Column Grid) & Silent Vision OCR**: Real `ScreenCaptureKit` PiP switches to 2-column live Grid while the AI cursor stays hardware-sandwiched behind the foreground workspace.

</details>

---

## Feature Parity: macOS vs Windows

| Capability | macOS | Windows 10 / 11 | Parity |
| :--- | :--- | :--- | :---: |
| **Core Desktop Control & Visual Perception** | `quiet-mac` (**23 tools**, incl. `key`, `clipboard`, `hover`, `observe`, `perceive` SoM, `record`/`replay`, risk gate) | `quiet-win` (**23 tools**, incl. `key`, `clipboard`, `hover`, `observe`, `perceive` SoM, `record`/`replay`, risk gate) | Full |
| **Off-Screen Sandbox & Zero-Focus Lifecycle** | `quiet-display` (**8 tools**, incl. `quiet_restart_app` & Chrome/Edge switching) | `quiet-display` (**8 tools**, incl. `quiet_restart_app` & Chrome/Edge switching) | Full |
| **Headed Browser & Host Attach** | `quiet-browser` (**19 tools**, off-screen host Chrome/Edge/Brave/Safari attach + focus-restore guard + dual-channel delta + optional `fast_run`) | `quiet-browser` (**19 tools**, off-screen host Chrome/Edge/Brave attach + focus-restore guard + dual-channel delta + optional `fast_run`) | Full |
| **On-Demand Strong Isolation** | `quiet-vm` (**8 tools**, Apple `Virtualization.framework` / Lume, default-OFF) | `quiet-vm` (**8 tools**, WSL2 / Windows Sandbox `.wsb` / Hyper-V, default-OFF) | Full |
| **Web-First Gemini Automation** | `gemini-web` (**10 tools**, `host-first` attach + `quiet-display` fallback) | `gemini-web` (**10 tools**, `host-first` attach + `quiet-display` fallback) | Full |
| **Visual Overlay, CLI & SDKs** | Click-through AI cursor · Draggable capsule · Live PiP · Double-`ESC` abort · CLI + Python/TS SDK | Click-through AI cursor · Draggable capsule · Live PiP · Double-`ESC` abort · CLI + Python/TS SDK | Built-in |
| **Native Gemini Desktop Bridge** | `gemini-desktop` (**15 tools**, auto-enabled when macOS `Gemini.app` is installed) | — *(no native Windows Gemini desktop client)* | macOS-only (Optional) |

---

## Why Quiet Computer Use?

Traditional desktop automation steals your active window focus, hijacks your physical mouse cursor, injects global keyboard events into whatever you are typing, or drops windows onto a virtual screen whose border your mouse accidentally slips into.

**Quiet Computer Use** enforces strict zero-intrusion guarantees on both **macOS** and **Windows**:

- **In-place background UI control without touching physical mouse or keyboard**:
  - **macOS**: Blocks `activate`, `AXRaise`, `kAXMainAttribute`, and global `CGEventPost`; drives controls via `AXUIElement` (`AXPress`, `AXValue` async read-back, `AXMenuBar`, `AXScrollBar`) plus window-targeted `CGEvent.postToPid` (`kCGSEventWindowIDField`) for custom Qt/WPS/Electron/Canvas clicks, continuous `.pixel` mouse-wheel scrolling (`scroll`), and smooth press-and-drag (`drag`).
  - **Windows**: Blocks `SetForegroundWindow`, `SetFocus`, and global `SendInput`; drives controls via `UIAutomation` (`InvokePattern`, `ValuePattern` + `WM_SETTEXT` read-back verification, `RangeValuePattern`, `ScrollPattern`, `MenuBar`) with window-targeted `PostMessageW` click/wheel/canvas-drag fallbacks.
- **Mouse-safe hidden rendering sandbox with 1-click Dock / Taskbar / PiP auto-recall**:
  - **macOS**: Creates a 1920×1080 `CGVirtualDisplay` diagonally offset at `(maxRightX + 120, maxBottomY + 120)` sharing zero edges with physical monitors. Includes a 4-layer zero-top-intrusion launch/restart shield (`quiet_launch_app` / `quiet_restart_app` with `watchdisp --bundle` and launch-lease anti-false-recall), plus global Dock-click / `Cmd+Tab` / PiP-body recall.
  - **Windows**: Zero drivers and zero admin privileges—places confined windows in an off-screen sandbox beyond the virtual desktop bounding box (`quietwin.exe`), with dual-edge foreground/taskbar-minimize auto-recall whenever you click its taskbar icon or `Alt+Tab` to it.
- **Non-activating AI Cursor, Status Capsule & Codex-Style Multi-Window Live PiP (`quiet-cursor`)**:
  - Both macOS (`NSPanel` + `ScreenCaptureKit`) and Windows (`UpdateLayeredWindow` + Named Pipe) provide a 100% click-through AI cursor trajectory, non-activating status capsule (jump-to-window, hide/move, passive double-`ESC` emergency stop), and `mode: "auto"` live multi-window PiP (`focus` + 2-column `grid`, `bring_to_main` / `send_to_virtual`).
- **Dual-channel high-speed perception, conditional macros & optional model-agnostic Fast-Brain**:
  - Everyday `host-cdp` automation opens a dedicated off-screen Agent window inside your existing browser (reusing cookies without duplicating Chrome) backed by `quietwin guard-host` focus-restore and Z-order pop-over protection.
  - Both browser (`MutationObserver` settle + Action-with-Delta + conditional `batch` v2) and desktop (`ScreenCaptureKit` / `PrintWindow` zero-disk RAM hot-frame cache + 32×18 pixel dirty-diff + `observe(mode: "auto")`) accelerate any host LLM with zero config; optional `fast_brain_config` / `fast_run` adds pluggable fast vision models (OpenAI-compatible, Gemini / Gemini 4 Live, Anthropic, local Ollama/LM Studio/MLX) with hard-coded L1/L2/L3 safety gates.
- **Silent single-window capture & on-device offline OCR (`shot` + `ocr_find`)**:
  - Background window capture (`screencapture -x -o -l <wid>` on macOS; 1.5s hard-timeout `PrintWindow` on Windows) paired with local Apple Vision (macOS) or WinRT `Windows.Media.Ocr` (Windows) for plain text, coordinate boxes (`ocr_boxes: true`), and `@aN` element lookup (`ocr_find`).
- **Optional native macOS Gemini Desktop MCP (`gemini-desktop`, macOS only)**:
  - Dedicated 15-tool silent controller for native `com.google.GeminiMacOS` (Chat/Task modes, Auto/Hydrogen/Neon/Carbon × Low/Medium/High thinking, Remote Browser/Cloud Computer, Deep Research, Canvas, Screen Share, lossless Markdown reply reading with atomic clipboard snapshot/restore, and an automatic `NSMenu` virtual-display anti-top-intrusion shield). Automatically enabled on macOS only when `Gemini.app` is detected; completely bypassed on Windows.
- **Zero external dependencies**:
  - Compiles directly with Xcode Command Line Tools (`swiftc` + `clang`) on macOS, and built-in `.NET Framework 4.x` `csc.exe` on Windows 10/11 (with embedded `PerMonitorV2` DPI manifest). Node.js (>= 18) MCP servers require zero `npm install`.

---

## Architecture & Directory Layout

| Component | macOS Implementation | Windows Implementation | Purpose |
| :--- | :--- | :--- | :--- |
| **`quiet-mac` / `quiet-win`** | `src/mac/QuietMac*.swift` → `bin/quiet-mac` (23 tools) | `src/win/DesktopMcp/*.cs` → `bin/quiet-win.exe` (23 tools) | Symmetric native desktop Accessibility / UIA MCP (`key`, `clipboard`, `hover`, `observe`, `perceive`, `record`/`replay`, risk gate). |
| **`quiet-cursor`** | `src/mac/QuietCursor.swift` + `src/mac/QuietPiP.swift` → `bin/quiet-cursor` | `src/win/Overlay/*.cs` → `bin/quiet-cursor.exe` | Click-through AI cursor overlay, draggable status capsule (locate/hide/reset), double-`ESC` abort, and multi-window live PiP. |
| **`quiet-display`** | `mcp/quiet-display-mcp.mjs` + `src/mac/vdisplay.m` + `src/mac/quietwin.swift` (8 tools) | `mcp/quiet-display-mcp.mjs` + `src/win/WindowSandbox/*.cs` (`bin/quietwin.exe`, 8 tools) | Diagonal `CGVirtualDisplay` / off-screen sandbox, Chrome/Edge switching, zero-intrusion app launch/restart & confinement. |
| **`quiet-browser`** | `mcp/quiet-browser-mcp.mjs` + `mcp/host-browser-bridge.mjs` + `mcp/fast-brain.mjs` (19 tools) | `mcp/quiet-browser-mcp.mjs` + `mcp/host-browser-bridge.mjs` + `mcp/fast-brain.mjs` (19 tools) | Zero-dependency CDP MCP + off-screen everyday host attach (`host_tabs`, `attach_host_browser`, `host_eval`) + optional model-agnostic `fast_brain_config` / `fast_run`. |
| **`quiet-vm`** | `mcp/quiet-vm-mcp.mjs` + `src/mac/QuietVM.swift` (8 tools) | `mcp/quiet-vm-mcp.mjs` (WSL2 / Windows Sandbox / Hyper-V, 8 tools) | Default-OFF lazy strong-isolation engine and `NEEDS_ISOLATION_CONFIRMATION` risk gate. |
| **`gemini-web`** | `mcp/gemini-web-mcp.mjs` (10 tools, optional `gemini-desktop` fallback) | `mcp/gemini-web-mcp.mjs` (10 tools, web-only) | Cross-platform web-first Gemini controller (`host-first` browser attach + `quiet-display` fallback). |
| **`gemini-desktop`** *(macOS optional)* | `src/mac/GeminiDesktopMCP.swift` → `bin/gemini-desktop-mcp` (15 tools) | *Skipped automatically on Windows* | Native macOS `com.google.GeminiMacOS` silent controller with `NSMenu` virtual-display anti-top-intrusion shield. |

```text
better-quiet-computer-use/
├── mcp_config.example.json            # Universal macOS & Windows MCP server config examples
├── plugin.json                        # Optional agent-plugin metadata manifest (ignored by standard MCP clients)
├── rules/AGENTS.md                    # Cross-platform zero-intrusion agent rules
├── skills/
│   ├── quiet-computer-use/SKILL.md    # Cross-platform macOS & Windows guide
│   ├── gemini-web/SKILL.md            # Cross-platform Gemini Web MCP guide
│   └── gemini-desktop/SKILL.md        # [macOS only] Optional Gemini Desktop MCP guide
├── src/
│   ├── mac/                           # [macOS] Zero-dependency Swift/ObjC native modules
│   │   ├── QuietMac*.swift            # Native AX desktop MCP (23 tools: UI, perceive SoM, record/replay)
│   │   ├── QuietCursor.swift          # Click-through cursor & draggable status capsule
│   │   ├── QuietPiP.swift             # ScreenCaptureKit multi-window PiP
│   │   ├── QuietVM.swift              # Apple Virtualization.framework CLI helper
│   │   ├── quietwin.swift             # Zero-top launch/restart shield & confinement
│   │   ├── vdisplay.m                 # Diagonal CGVirtualDisplay daemon
│   │   └── GeminiDesktopMCP.swift     # [macOS optional] Gemini.app 15-tool MCP
│   └── win/                           # [Windows] Zero-dependency C# native modules (csc.exe)
│       ├── Common/                    # PerMonitorV2 manifest, Win32 P/Invoke, Named Pipe IPC
│       ├── WindowSandbox/             # -> bin/quietwin.exe (off-screen sandbox & recall)
│       ├── DesktopMcp/                # -> bin/quiet-win.exe (23 tools: UIA, OCR, perceive SoM, record/replay)
│       └── Overlay/                   # -> bin/quiet-cursor.exe (cursor, capsule, auto PiP)
├── mcp/
│   ├── platform.mjs                   # Shared OS abstraction (browser, IPC, sentinels, WS)
│   ├── host-browser-bridge.mjs        # Extension-free host Chrome/Edge/Brave/Safari CDP attach
│   ├── quiet-display-mcp.mjs          # Sandbox / virtual-display & app lifecycle MCP (8 tools)
│   ├── quiet-browser-mcp.mjs          # Trusted CDP, off-screen host-attach & fast_run MCP (19 tools)
│   ├── fast-brain.mjs                 # Model-agnostic fast vision loop & tiered safety gate
│   ├── quiet-vm-mcp.mjs               # On-demand VM / Windows Sandbox / WSL2 isolation MCP (8 tools)
│   ├── gemini-web-mcp.mjs             # Cross-platform web-first Gemini MCP (10 tools)
│   └── run-node.sh                    # [macOS] Resilient Node (>=18) launcher
├── cli/
│   ├── quiet-cli / quiet-cli.cmd      # Cross-platform CLI wrappers & MCP config exporter
│   └── quiet-cli.mjs                  # Unified CLI (call tools, export-config for any MCP host)
├── sdk/
│   ├── python/                        # Zero-dependency Python stdio MCP client SDK
│   └── ts/                            # Zero-dependency TypeScript / ESM stdio MCP client SDK
└── scripts/
    ├── build.sh / install.sh          # [macOS] Compile & generate mcp_config.json
    └── build.ps1 / install.ps1        # [Windows] Compile via built-in csc.exe & generate mcp_config.json
```

---

## Installation & Setup

Clone into any directory you prefer, run the OS install script, and register the generated standard MCP servers in your AI agent platform.

### macOS (Apple Silicon / macOS 15+)

```bash
git clone https://github.com/HeWhenJay/better-quiet-computer-use.git ~/better-quiet-computer-use
cd ~/better-quiet-computer-use
./scripts/install.sh
```

`install.sh` compiles all native macOS binaries (`quiet-mac`, `quiet-cursor`, `quietwin`, `vdisplay`, `quiet-vm`, `gemini-desktop-mcp`) and generates `mcp_config.json`. It automatically registers `gemini-desktop` if `/Applications/Gemini.app` (or `~/Applications/Gemini.app`) is installed (override with `--with-gemini-desktop` / `--without-gemini-desktop`).

Grant **Accessibility** and **Screen & System Audio Recording** permissions to your MCP host app or terminal (e.g. Terminal, iTerm2, Cursor, Claude, etc.) under **System Settings → Privacy & Security**, then verify with `./bin/quiet-mac --selftest`.

### Windows 10 / 11

```powershell
git clone https://github.com/HeWhenJay/better-quiet-computer-use.git "$HOME\better-quiet-computer-use"
cd "$HOME\better-quiet-computer-use"
powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1
```

`install.ps1` compiles `bin\quietwin.exe`, `bin\quiet-win.exe`, and `bin\quiet-cursor.exe` (`/target:winexe`, zero console flash) using Windows' built-in `.NET Framework 4.x` `csc.exe` and writes `mcp_config.json` (`quiet-win`, `quiet-display`, `quiet-browser`, `quiet-vm`, and `gemini-web`; unified `cli\quiet-cli.cmd` and zero-dependency Python/TS SDKs also work out of the box). Verify with:

```powershell
.\bin\quiet-win.exe --selftest
```

### Connect to Any MCP-Compatible Agent

All servers speak standard **MCP (`JSON-RPC 2.0 over stdio`)** and work with any MCP host:

- **Standard JSON MCP hosts** (Claude Code, Cursor, Windsurf, Cline, Cherry Studio, PiAgent, etc.):
  Copy `mcpServers` from the generated `mcp_config.json`, or print a ready-to-paste config via:
  ```bash
  ./cli/quiet-cli export-config --target mcp          # macOS
  .\cli\quiet-cli.cmd export-config --target mcp      # Windows
  ```
- **Codex (`~/.codex/config.toml`)**:
  ```bash
  ./cli/quiet-cli export-config --target codex        # macOS (TOML output)
  .\cli\quiet-cli.cmd export-config --target codex    # Windows (TOML output)
  ```
- **Standalone CLI / SDKs (No MCP host required)**:
  Use `./cli/quiet-cli` (`.\cli\quiet-cli.cmd`), `sdk/python`, or `sdk/ts` directly in scripts and automation pipelines.

<details>
<summary><strong>Optional: Auto-Discovery Plugin Bundle</strong> (for agent hosts supporting <code>plugin.json</code>)</summary>

If your agent host automatically discovers bundled plugins containing `plugin.json`, `skills/`, `rules/AGENTS.md`, and `mcp_config.json` (for example, `~/.gemini/config/plugins/quiet-computer-use` in Antigravity), you may clone directly into that plugins directory and run the install script above for zero-config bundle activation. Standard MCP clients safely ignore `plugin.json`.

</details>

---

## Available MCP Tools

### `quiet-mac` (macOS, 23 Tools) / `quiet-win` (Windows, 23 Tools)
- **Core Controls & Inspection (16 Tools)**: `info`, `apps`, `windows`, `tree` (`depth` / `max_depth`), `find`, `ocr_find` (`match_index`), `press` (`@aN` / `@vN` + `capture_id`), `set`, `menu` (`window`), `scroll` (`pages` / `amount` / `pixels` / `page_key`), `drag` (`@aN` / `@vN`), `batch` (50 steps, `$var` via `as`/`save_as`), `shot` (`scope: "window" | "desktop"` + `capture_id` + OCR), `cursor` (`reset_status_position`), `pip`, `control` (abort/resume, sensitive-app guard, and `risk_status`/`confirm_risk` isolation gate).
- **Cua-Parity Extensions (7 Tools, 100% Symmetric on macOS & Windows)**:
  - `key(pid?, ref?, key?, hotkey?, modifiers?, text?, count?, hold_ms?)` — Zero-focus background key/hotkey/Unicode typing (`postToPid` on macOS; `PostMessageW` on Windows).
  - `clipboard(action?, text?, image_path?, file_path?, auto_snapshot?, max_chars?)` — Atomic clipboard read/write/snapshot/restore for text, images, and files.
  - `hover(ref?, pid?, x?, y?, dwell_ms?, reveal_alternate_ui?)` — Zero-mouse-hijack background hover (`AXShowAlternateUI` on macOS; `WM_MOUSEMOVE` + `WM_MOUSEHOVER` on Windows).
  - `observe(pid, window?, limit?, depth?, include_screenshot?, include_ocr?)` — Single-call bimodal tree + silent screenshot (`capture_id`) + optional OCR.
  - `perceive(scope?, pid?, window?, include_icons?, include_ax?, annotate?, max_regions?, backend?)` — Zero-dependency visual/icon perception fusing OCR, UI controls, and icon regions into `@v1..@vN` Set-of-Mark annotations clickable via `press(ref: "@vN")`.
  - `record(...)` / `replay(...)` — Opt-in trajectory recording and replay with automatic `[REDACTED]` secret scrubbing, `batch` export, and TTL/disk-budget pruning.

### `quiet-display` (8 Tools)
- `quiet_status()` / `quiet_check()` — Inspect sandbox/virtual-display coordinates, `browserKind`, ~60fps browser health, pause state, and confined apps.
- `quiet_start(browser?, url?, size?, profile?)` / `quiet_stop()` — Start/switch/stop persistent sandboxed headful Chrome or Edge (`"auto" | "chrome" | "edge"`).
- `quiet_launch_app(app, args?, confine?, graceMs?)` — Silently launch any GUI app with zero main-screen top intrusion and confine it to the isolation area.
- `quiet_restart_app(target, confine?, args?, graceMs?)` — Atomically and silently restart any GUI app without popping it to the top of the screen.
- `quiet_confine_app(target)` / `quiet_release_app(target)` — Confine an already-running app or restore its windows to the main screen.

### `quiet-browser` (19 Tools)
- Sandboxed & off-screen host CDP: `navigate`, `snapshot`, `click`, `type`, `press`, `scroll` (`pages?` / `pixels?`), `drag`, `screenshot` (`full_page?`), `batch` (conditional `if_exists` / `wait_text` / `find_click`), `wait`, `eval`, `back`, `tabs`, `quit`.
- Extension-free host browser attach (macOS Chrome/Safari/Edge/Brave & Windows Chrome/Edge/Brave): `host_tabs`, `attach_host_browser`, `host_eval`.
- Optional model-agnostic Fast-Brain (OpenAI-compatible, Gemini / Gemini 4 Live, Anthropic, Ollama/LM Studio/MLX): `fast_brain_config`, `fast_run`.

### `quiet-vm` (8 Tools, Cross-Platform On-Demand Isolation)
- `vm_status`, `vm_assess_risk`, `vm_list`, `vm_create`, `vm_start`, `vm_stop`, `vm_exec`, `vm_destroy` (macOS Apple Virtualization.framework / Lume; Windows WSL2 / Windows Sandbox `.wsb` / Hyper-V).

### `gemini-web` (10 Tools, Cross-Platform Web-First)
- `gemini_web_status`, `gemini_web_open`, `gemini_web_new_chat`, `gemini_web_set_model`, `gemini_web_set_tool`, `gemini_web_send`, `gemini_web_read_reply`, `gemini_web_control`, `gemini_web_chats`, `gemini_web_upload`.

### `gemini-desktop` (macOS Optional, 15 Tools)
- `gemini_status`, `gemini_launch`, `gemini_new_chat`, `gemini_set_mode`, `gemini_set_model`, `gemini_set_tool`, `gemini_attach`, `gemini_screen_share`, `gemini_send`, `gemini_read_reply`, `gemini_control_generation`, `gemini_chats`, `gemini_navigate`, `gemini_window_mode`, `gemini_menu`.

---

## Platform Notes

- **macOS Permissions**: Requires Accessibility & Screen Recording permissions on your MCP host app. Tested on macOS 15.3 (Apple Silicon `arm64`).
- **Windows UIPI Isolation**: A non-elevated `quiet-win.exe`, `quietwin.exe`, or `quiet-cursor.exe` process cannot control Administrator-elevated windows or read passive `ESC` presses while an elevated window holds focus (use the status capsule button or `control(action: "abort")` instead).
- **Windows DirectComposition Surfaces**: `PrintWindow` captures GDI and WPF windows reliably; hardware-accelerated DirectComposition surfaces may return an all-black buffer off-screen, which `shot` and PiP detect explicitly (use `quiet-browser` + `screenshot` for web pages).

## Contributors & Contributing

<table>
  <tr>
    <td align="center" width="220">
      <a href="https://github.com/HeWhenJay">
        <img src="https://github.com/HeWhenJay.png?size=80" width="80" height="80" alt="HeWhenJay" /><br />
        <sub><b>@HeWhenJay</b></sub>
      </a><br />
      <sub>Creator & Maintainer</sub>
    </td>
    <td align="center" width="380">
      <a href="https://github.com/sheng143998">
        <img src="https://github.com/sheng143998.png?size=80" width="80" height="80" alt="sheng143998" /><br />
        <sub><b>@sheng143998</b></sub>
      </a><br />
      <sub>Core Contributor · PR #1: Zero-dependency Windows 10/11 <code>quiet-win</code>, <code>quiet-cursor</code>, <code>quietwin</code> off-screen sandbox & cross-platform MCP core</sub>
    </td>
  </tr>
</table>

<p>
  <a href="https://github.com/HeWhenJay/better-quiet-computer-use/graphs/contributors">
    <img src="https://contrib.rocks/image?repo=HeWhenJay/better-quiet-computer-use" alt="Contributors" />
  </a>
</p>

### Contributing Guidelines

- **Pull Requests Only:** The `main` branch is protected. Please fork the repository and submit all changes via a Pull Request.
- **Dual-Platform CI Checks:** Every PR must pass **macOS** & **Windows** native builds, Node syntax validation, and **LF** line-ending checks.
- **Code Review:** All Pull Requests require review and approval from `CODEOWNERS` before merging.

---

## License

[MIT](./LICENSE)
