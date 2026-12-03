# Better Quiet Computer Use

**English** | [简体中文](./README.zh-CN.md)

Zero-intrusion, silent macOS Computer Use and invisible virtual-display GUI / browser automation plugin (with MCP servers) for **Antigravity** and other MCP-compatible AI agents.

> [!IMPORTANT]
> **Platform Compatibility Notice:** This project has **only been tested on macOS** (verified on macOS 15.3, Apple Silicon `arm64`). It relies directly on macOS-native frameworks (`AXUIElement`, `CGVirtualDisplay`, `CoreGraphics`, `AppKit`, and `Vision`) and has **not** been tested on Windows, Linux, or Intel Macs.

---

## Why Quiet Computer Use?

Traditional desktop automation steals your active window focus, hijacks your physical mouse cursor, injects global keyboard events into whatever you are typing, or drops windows onto a virtual screen whose border your mouse accidentally falls into.

**Quiet Computer Use** enforces strict zero-intrusion guarantees:

- **Never steals focus or raises windows**: Never calls `NSRunningApplication.activate`, `AXRaise`, `kAXMainAttribute`, or foreground `open -a`.
- **Never touches your physical mouse or keyboard**: No global `CGEventPost`, no `cliclick`, no AppleScript `keystroke`. Native controls are driven directly via `AXUIElement` (`AXPress`, `AXValue` read-back verification, `AXMenuBar`, `AXScrollBar`).
- **Diagonal mouse-safe virtual display**: Creates a 1920×1080 `CGVirtualDisplay` positioned diagonally beyond all physical screens `(maxRightX + 120, maxBottomY + 120)` so it shares **zero edges** with your physical monitor—your physical cursor can never accidentally slide into it.
- **Full 60fps headful Chrome & native GUI isolation**: Confines headful Chrome or any macOS GUI app to the invisible virtual display (`open -g -j` + 0.5s `watchdisp` guard), maintaining `visibilityState = "visible"` and ~60fps rendering with zero pixels on your physical display.
- **Silent single-window capture & on-device Vision OCR**: Captures background or virtual-display windows by `windowId` (`screencapture -x -o -l <wid>`) without raising them, with optional local Apple Vision OCR (`zh-Hans`, `zh-Hant`, `en-US`).
- **Dedicated AI Visual Cursor & Trajectory Overlay (`quiet-cursor`)**: Optional zero-intrusion transparent overlay (`NSPanel` `.nonactivatingPanel` + `ignoresMouseEvents = true`) that renders a distinct AI vector pointer with smooth Bezier motion, fading trajectory ribbon, target element highlight box, click ripple, action badge, and idle auto-fade watchdog—letting you visually track AI actions without ever touching your physical mouse or stealing focus.
- **Zero external runtime dependencies**: Native Swift/Objective-C binaries + zero-dependency Node.js (>= 18) MCP servers.

---

## Architecture & MCP Servers

This bundle ships three cooperating MCP servers:

| MCP Server | Implementation | Purpose |
| :--- | :--- | :--- |
| **`quiet-mac`** | `src/QuietMac.swift` -> `bin/quiet-mac` | Silent native macOS Accessibility tree inspection, in-place `AXPress` / `AXValue` / `AXMenuBar` / `AXScrollBar` control, silent window screenshots & Apple Vision OCR. |
| **`quiet-display`** | `mcp/quiet-display-mcp.mjs` + `src/vdisplay.m` + `src/quietwin.swift` | Manages the diagonal mouse-safe `CGVirtualDisplay`, silent background Chrome lifecycle, and background confinement (`open -g -j` + `watchdisp`) for any macOS GUI app. |
| **`quiet-browser`** | `mcp/quiet-browser-mcp.mjs` | Zero-dependency Chrome DevTools Protocol (CDP) MCP server attached to the virtual-display headful Chrome (`navigate`, `snapshot`, `click`, `type`, `press`, `scroll`, `wait`, `eval`, `back`, `tabs`, `quit`). |

### Repository Layout

```text
quiet-computer-use/
├── plugin.json                 # Antigravity plugin manifest
├── mcp_config.example.json     # Example MCP server configuration
├── rules/AGENTS.md             # Zero-intrusion operational rules for agents
├── skills/quiet-computer-use/  # Agent skill guide (SKILL.md)
├── src/
│   ├── QuietMac.swift          # Native Accessibility + Vision OCR MCP server
│   ├── QuietCursor.swift       # Zero-intrusion dedicated AI cursor & trajectory overlay daemon
│   ├── quietwin.swift          # Fast window/display inspection & confinement CLI
│   └── vdisplay.m              # Diagonal mouse-safe CGVirtualDisplay daemon
├── mcp/
│   ├── quiet-display-mcp.mjs   # Virtual display & app confinement MCP server
│   ├── quiet-browser-mcp.mjs   # Zero-dependency CDP browser MCP server
│   └── run-node.sh             # Resilient Node.js (>=18) launcher
└── scripts/
    ├── build.sh                # Compile native macOS binaries into bin/
    └── install.sh              # Build binaries and generate local mcp_config.json
```

---

## Requirements

- **macOS** (tested on macOS 15.3 / Apple Silicon; requires Xcode Command Line Tools for `swiftc` and `clang`)
- **Node.js >= 18** (for `quiet-display` and `quiet-browser`)
- **Google Chrome** (optional, required for `quiet-browser` and `quiet_start` / `quiet_check`)

---

## Installation & Setup

### 1. Clone into Antigravity Plugins Directory

```bash
git clone https://github.com/HeWhenJay/better-quiet-computer-use.git ~/.gemini/config/plugins/quiet-computer-use
cd ~/.gemini/config/plugins/quiet-computer-use
./scripts/install.sh
```

`./scripts/install.sh` compiles the three native macOS binaries into `bin/` (`quiet-mac`, `quietwin`, `vdisplay`) and generates your machine-specific `mcp_config.json` automatically.

### 2. Using with Any Standalone MCP Client

If you use another MCP-compatible host (such as Claude Desktop, Cursor, or Codex CLI):

1. Clone this repository anywhere on your Mac and run `./scripts/build.sh`.
2. Copy the entries from `mcp_config.example.json` into your MCP client configuration and replace `/ABSOLUTE/PATH/TO/quiet-computer-use` with your local clone path.

### 3. Grant macOS Permissions

Because this plugin inspects UI accessibility trees and captures background windows natively, grant the following permissions to your **host application** (e.g., `Antigravity.app`, Terminal, or your MCP host) under **System Settings → Privacy & Security**:

1. **Accessibility** (required for `quiet-mac` and window confinement via `quietwin`)
2. **Screen & System Audio Recording** (required for `quiet-mac`'s `shot` window capture & Vision OCR)

You can verify permissions anytime via `quiet-mac`'s `info` tool (passing `prompt: true` to open the system prompt) or from the command line:

```bash
./bin/quiet-mac --selftest
```

---

## Available MCP Tools

### `quiet-mac`
- `info(prompt?)` — Check Accessibility trust status and binary path.
- `apps()` — List regular running macOS apps (`pid`, `bundleId`, hidden/frontmost state).
- `windows(pid)` — List windows (`index`, `wid`, title, position, size), including virtual-display windows.
- `tree(pid, window?, limit?, depth?)` — Dump a compact Accessibility tree with `@aN` refs.
- `press(ref, action?)` — Trigger `AXPress` (or `AXConfirm`, `AXShowMenu`, etc.) silently in-place (`AXRaise` is explicitly blocked).
- `set(ref, text)` — Write directly to `AXValue` with automatic read-back verification.
- `menu(pid, click_path?)` — List or silently trigger top menu bar items (e.g. `"File > Export…"`).
- `scroll(ref, to?, direction?)` — Adjust `AXScrollBar` `AXValue` silently without wheel events.
- `shot(pid, window?, path?, ocr?)` — Capture a single window silently by `windowId`, optionally returning Apple Vision OCR text.
- `cursor(action?, color?, show_label?, show_trail?, show_box?, idle_timeout?)` — Inspect, toggle (`on`/`off`), hide, stop, or style the dedicated AI visual cursor overlay (`QUIET_CURSOR=0` disables by default; `PI_BROWSER_CURSOR=0` disables in-page browser overlay).

### `quiet-display`
- `quiet_status()` / `quiet_check()` — Inspect virtual display diagonal safety, Chrome 60fps rAF health, confined apps, and frontmost app integrity.
- `quiet_start(url?, size?, profile?)` / `quiet_stop()` — Start or stop the persistent silent headful Chrome on the virtual display.
- `quiet_launch_app(app, args?)` — Launch any macOS GUI app in the background (`open -g -j`) and immediately confine it to the virtual display.
- `quiet_confine_app(target)` / `quiet_release_app(target)` — Confine an already-running app to the virtual display or return its windows to the main screen.

### `quiet-browser`
- `navigate`, `snapshot`, `click`, `type`, `press`, `scroll`, `wait`, `eval`, `back`, `tabs`, `quit`.

---

## Disclaimer & Notes

- `vdisplay.m` uses Apple's private `CGVirtualDisplay*` CoreGraphics classes via Objective-C runtime lookup; macOS updates may change private API behavior.
- Tested **exclusively on macOS**. Pull requests and feedback are welcome!

## License

[MIT](./LICENSE)
