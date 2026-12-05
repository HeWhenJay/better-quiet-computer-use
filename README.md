# Better Quiet Computer Use

**English** | [简体中文](./README.zh-CN.md)

Zero-intrusion, silent macOS Computer Use and invisible virtual-display GUI / browser automation plugin (with MCP servers) for **Antigravity** and other MCP-compatible AI agents.

> [!IMPORTANT]
> **Platform Compatibility Notice:** This project has **only been tested on macOS** (verified on macOS 15.3, Apple Silicon `arm64`). It relies directly on macOS-native frameworks (`AXUIElement`, `CGVirtualDisplay`, `CoreGraphics`, `AppKit`, `ScreenCaptureKit`, and `Vision`) and has **not** been tested on Windows, Linux, or Intel Macs.

---

## Live Real-Machine Demo (macOS 15.3)

Recorded live on **macOS 15.3 (Apple Silicon)** executing real `bin/quiet-mac` MCP calls against background windows on `QuietVirtualDisplay` with the real `quiet-cursor` overlay, Top Status Capsule, and Codex-style `ScreenCaptureKit` PiP — **0 focus stolen, 0 px physical mouse movement**:

![Better Quiet Computer Use Real-Machine Demo](./assets/demo.gif)

> **What you are seeing (real single-take recording · [Watch Full HD 1080p MP4](./assets/demo.mp4)):**
> 1. **00:00–00:05 · Zero Focus Theft & Silent AX Write/Click**: Writes directly to a background window's `AXValue` and triggers `AXPress` while the foreground workspace remains completely untouched (`AI Focus Stolen: 0`, `AI Physical Mouse Hijack: 0 px`).
> 2. **00:05–00:10 · Background Mouse-Wheel Scrolling**: Smooth single-channel `.pixel` wheel scrolling (`scroll(pid, direction: "down")`) turns multi-page documents cleanly without needing an `AXScrollBar` ref.
> 3. **00:10–00:16 · Background Left-Button Press & Drag**: Smoothstep `drag()` pulls a background slider (`18% → 86%`) and drags a Kanban card across columns (`In Progress → Verified ✓`) with live dashed trajectory feedback.
> 4. **00:16–00:20 · Codex-Style Multi-Window Live PiP (Focus → 2-Column Grid) & Silent Vision OCR**: Real `ScreenCaptureKit` PiP switches to 2-column live Grid showing both controlled windows side-by-side while the AI cursor & camera brackets stay hardware-sandwiched strictly behind the foreground workspace.

---

## Why Quiet Computer Use?

Traditional desktop automation steals your active window focus, hijacks your physical mouse cursor, injects global keyboard events into whatever you are typing, or drops windows onto a virtual screen whose border your mouse accidentally falls into.

**Quiet Computer Use** enforces strict zero-intrusion guarantees:

- **Never steals focus or raises windows**: Never calls `NSRunningApplication.activate`, `AXRaise`, `kAXMainAttribute`, or foreground `open -a`.
- **Never touches your physical mouse or keyboard**: No global HID `CGEventPost`, no `cliclick`, no AppleScript `keystroke`. Native controls are driven directly via `AXUIElement` (`AXPress`, `AXSelected`, `AXValue` read-back verification, `AXMenuBar`, `AXScrollBar`) plus process-directed window-targeted background `CGEvent.postToPid` (`kCGSEventWindowIDField` + `CGEventSetWindowLocation`) for custom Qt/WPS/Electron/Canvas clicking, smooth press-and-drag (`drag`), and continuous mouse-wheel scrolling (`scroll`)—verified zero focus theft and zero physical cursor movement.
- **Diagonal mouse-safe virtual display**: Creates a 1920×1080 `CGVirtualDisplay` positioned diagonally beyond all physical screens `(maxRightX + 120, maxBottomY + 120)` so it shares **zero edges** with your physical monitor—your physical cursor can never accidentally slide into it.
- **Full 60fps headful Chrome & native GUI isolation (with global Dock click auto-recall)**: Confines headful Chrome or any macOS GUI app to the invisible virtual display (`open -g -j` + smart `watchdisp` guard), maintaining `visibilityState = "visible"` and ~60fps rendering with zero pixels on your physical display. Both `vdisplay` and `quiet-cursor` run a co-resident global Dock/activation auto-recall monitor: even if an app (e.g., UTM, Chrome, or any background app) has been parked on the virtual display for hours without an active `watchdisp` or PiP panel, clicking its Dock icon / switching via `Cmd+Tab` / clicking its PiP preview body immediately pauses confinement and brings all its windows cleanly back onto your main screen (once recalled, PiP shows both `回虚拟屏` and `跳转 ↗` buttons).
- **Silent single-window capture & on-device Vision OCR**: Captures background or virtual-display windows by `windowId` (`screencapture -x -o -l <wid>`) without raising them, with optional local Apple Vision OCR (`zh-Hans`, `zh-Hant`, `en-US`).
- **Dedicated AI Visual Cursor & Trajectory Overlay (`quiet-cursor`)**: Optional zero-intrusion transparent overlay (`NSPanel` `.nonactivatingPanel` + `ignoresMouseEvents = true`) that renders a distinct AI vector pointer with smooth Bezier motion, fading trajectory ribbon, target element highlight box, click ripple, action badge, and idle auto-fade watchdog—letting you visually track AI actions without ever touching your physical mouse or stealing focus.
- **Codex-Style Multi-Window Picture-in-Picture (PiP) Live Preview (`QuietPiP`)**: Non-activating floating live monitor powered by native `ScreenCaptureKit` (`SCScreenshotManager`, ~45ms zero-disk frame capture) that tracks every window currently controlled by the Agent across `quiet-mac`, `quiet-browser`, and `quiet-display` (including occluded background windows and invisible virtual-display windows). Supports one-click **Focus** (single large preview + bottom multi-window switcher dock) and **Grid** (2-column live multi-window gallery) layouts, live miniature AI cursor/highlight overlay inside thumbnails, drag positioning, S/M/L sizing, pin, click-to-jump (`↗`), emergency stop, and a synchronized toggle button on the top Status Capsule (`QUIET_PIP=auto|always|manual|off`).
- **Floating Status Capsule, Click-to-Jump, Cross-Process Emergency Stop & Sensitive-App Guard**: Non-activating top-center HUD pill shows the live background app & action—click the capsule body (`↗`) to jump straight to the exact window currently being operated, click `画中画` to toggle the live PiP preview, or click Stop / press global passive **double-`ESC`** to immediately halt both `quiet-mac` and `quiet-browser`. Built-in sensitive-app guard protects Keychain Access, Apple Passwords, 1Password, Bitwarden, etc. by default.
- **High-Efficiency Multi-Step Execution (`find` & `batch`)**: Locate controls directly via `find` without dumping large UI trees, and chain up to 50 steps (`find` with `$var` binding -> `press` / `set` / `scroll` / `menu` / `ocr_find` / `assert` / interruptible `wait`) in a single MCP round-trip.
- **Custom / Electron / WebView Control Compatibility**: Automatically unlocks `AXManualAccessibility` / `AXEnhancedUserInterface` silently for Electron/Chromium/Qt apps, provides Vision OCR bounding-box hit-testing (`ocr_find` + `AXUIElementCopyElementAtPosition`), `AXScrollToVisible`, and smart child/ancestor silent fallbacks—without ever falling back to intrusive `CGEventPost` or focus stealing.
- **Zero external runtime dependencies**: Native Swift/Objective-C binaries + zero-dependency Node.js (>= 18) MCP servers.

---

## Architecture & MCP Servers

This bundle ships four cooperating MCP servers (on the `feat/gemini-desktop` branch):

| MCP Server | Implementation | Purpose |
| :--- | :--- | :--- |
| **`quiet-mac`** | `src/QuietMac.swift` -> `bin/quiet-mac` | Silent native macOS Accessibility tree inspection, in-place `AXPress` / `AXValue` / `AXMenuBar` / `AXScrollBar` control, background mouse wheel (`scroll`), smooth press-and-drag (`drag`), silent window screenshots & Apple Vision OCR. |
| **`quiet-display`** | `mcp/quiet-display-mcp.mjs` + `src/vdisplay.m` + `src/quietwin.swift` | Manages the diagonal mouse-safe `CGVirtualDisplay`, silent background Chrome lifecycle, and zero-top-intrusion launch/restart/confinement (`quiet_launch_app`, `quiet_restart_app`, `watchdisp --bundle`) for any macOS GUI app. |
| **`quiet-browser`** | `mcp/quiet-browser-mcp.mjs` | Zero-dependency Chrome DevTools Protocol (CDP) MCP server attached to the virtual-display headful Chrome (`navigate`, `snapshot`, `click`, `type`, `press`, `scroll`, `drag`, `wait`, `eval`, `back`, `tabs`, `batch`, `quit`). |
| **`gemini-desktop`** | `src/GeminiDesktopMCP.swift` -> `bin/gemini-desktop-mcp` | Zero-intrusion native Google Gemini Desktop (`com.google.GeminiMacOS`) controller with 15 tools: Chat/Task modes, Auto/Hydrogen/Neon/Carbon + Low/Medium/High thinking, Remote Browser (Cloud Computer), Deep Research, Canvas, Media generation, Screen Share, Attachments, Generation control, lossless Markdown reply reading (atomic clipboard snapshot/restore), and automatic `QuietVirtualDisplay` shielding before AppKit `NSMenu` / modal triggers (0 frames of main-screen top-layer intrusion). |

### Repository Layout

```text
quiet-computer-use/
├── plugin.json                 # Antigravity plugin manifest
├── mcp_config.example.json     # Example MCP server configuration
├── rules/AGENTS.md             # Zero-intrusion operational rules for agents
├── skills/
│   ├── quiet-computer-use/     # Quiet Computer Use skill guide (SKILL.md)
│   └── gemini-desktop/         # Native Gemini Desktop control skill guide (SKILL.md)
├── src/
│   ├── QuietMac.swift          # Native Accessibility + Vision OCR MCP server
│   ├── QuietCursor.swift       # Zero-intrusion dedicated AI cursor, status capsule & IPC daemon
│   ├── QuietPiP.swift          # Codex-style multi-window Picture-in-Picture (ScreenCaptureKit) module
│   ├── quietwin.swift          # Fast window/display inspection, silent launch/restart & confinement CLI
│   ├── GeminiDesktopMCP.swift  # Native Gemini.app full-feature silent MCP server (15 tools + NSMenu shield)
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
- `tree(pid, window?, limit?, depth?, query?, role?, bounds?)` — Dump a compact Accessibility tree with `@aN` refs (supports optional `query`/`role` filtering, `bounds`, and silent `AXManualAccessibility` unlock).
- `find(pid, window?, query?, role?, actionable?, visible_only?, limit?, max_nodes?, depth?, reset_refs?)` — Fast targeted Accessibility search with smart ranking (`in-viewport` > `[offscreen]`/`0×0`, `[exact]` > `[prefix]` > substring) returning matched `@aN` refs with real bounds and actions.
- `batch(pid?, window?, steps, stop_on_error?, step_delay_ms?)` — Execute a sequence of silent actions (`press`, `set`, `scroll`, `drag`, `menu`, `wait`, `find` with `$var` binding, `find_and_press`, `find_and_set`, `ocr_find`, `assert`, `shot`) in one MCP round-trip; optional top-level `pid`/`window` is inherited by all steps (auto-inserts 140ms render breathing delay between consecutive scrolls/shots).
- `ocr_find(pid, window?, query?, resolve_ax?, highlight?, limit?)` — Locate text on custom-drawn / Electron / Canvas UIs via punctuation-tolerant Vision OCR bounding boxes (with visible sample diagnostics on 0 matches) and silently hit-test (`AXUIElementCopyElementAtPosition`) into actionable `@aN` refs.
- `press(ref?, pid?, window?, x?, y?, coord_space?, action?, button?, click_count?, auto_fallback?, fallback_click?, expect?)` — Silently clicks by `@aN` ref (auto-invoking `AXScrollToVisible` if offscreen, trying `AXPress` / `AXSelected` / `AXConfirm` / child / ancestor, and falling back to window-targeted `postToPid` click on Qt/WPS/Electron/WebView widgets) or directly by background window coordinates `(pid, x, y)`. Supports double/triple click (`click_count`), right-click (`button: "right"`), and `expect` stale-ref guard (`AXRaise` is blocked).
- `set(ref, text, auto_fallback?, expect?, strict_verify?)` — Write directly to `AXValue` with backoff async readback polling (eliminating React/WebView false negatives), `expect` stale-ref guard, and editable-descendant / `AXSelectedText` silent fallback.
- `menu(pid, click_path?)` — List or silently trigger top menu bar items (e.g. `"File > Export…"`).
- `scroll(ref?, pid?, window?, direction?, pages?, pixels?, to?, axis?, mode?, x?, y?, coord_space?)` — Silent background continuous mouse-wheel scrolling (`mode: "auto"` / `"wheel"` / `"wheel_line"`), strict background page keys (`mode: "page_key"` for WPS PDF/PPT), `AXScrollBar` (`to` / `mode: "ax"`), or `AXScrollToVisible` (`direction: "visible"`). Works on WPS Office canvases, PDFs, WebViews, and custom scroll containers without requiring an `AXScrollBar` ref.
- `drag(pid?, window?, from_ref?, to_ref?, from_x?, from_y?, to_x?, to_y?, dx?, dy?, coord_space?, button?, hold_ms?, duration_ms?, steps?)` — Silent background left/right-button press-and-drag (`postToPid` smoothstep trajectory with shared `mouseEventNumber`, explicit `deltaX`/`deltaY`, stationary pre-release dwell, and scrollbar-thumb `AXValue` sync) without moving the physical cursor or stealing focus.
- `shot(pid, window?, path?, ocr?, ocr_boxes?)` — Capture a single window silently by `windowId`, optionally returning Apple Vision OCR text or screen-coordinate bounding boxes.
- `cursor(action?, color?, show_label?, show_trail?, show_box?, show_status?, esc_abort?, layer_mode?, idle_timeout?)` — Inspect, toggle (`on`/`off`), hide, stop, or configure the dedicated AI visual cursor & status capsule overlay. Default `layer_mode: "window"` sandwiches the cursor strictly above the target window (behind your active foreground window) and auto-hides when occluded; set `"always_top"` for topmost demo mode (`QUIET_CURSOR=0` disables desktop overlay; `PI_BROWSER_CURSOR=0` disables in-page browser overlay).
- `control(action?, reason?, target?)` — Manage cross-process emergency stop (`status` / `abort` / `resume`) and sensitive-app guard (`allow_app` / `block_app` / `guard_on` / `guard_off`).
- `pip(action?, mode?, layout?, size?, corner?, wid?, fps?, idle_timeout?, pinned?, auto_follow?)` — Control the Codex-style multi-window Picture-in-Picture live preview (`status` / `show` / `hide` / `toggle` / `grid` / `focus` / `pin` / `unpin` / `select` / `remove` / `clear` / `config`). Tracks all active native, occluded, and virtual-display windows with live `ScreenCaptureKit` frames and miniature AI cursor overlays (`QUIET_PIP=auto|always|manual|off`).

### `quiet-display`
- `quiet_status()` / `quiet_check()` — Inspect virtual display diagonal safety, Chrome 60fps rAF health, confined apps, and frontmost app integrity.
- `quiet_start(url?, size?, profile?)` / `quiet_stop()` — Start or stop the persistent silent headful Chrome on the virtual display.
- `quiet_launch_app(app, args?, confine?)` — Launch any macOS GUI app with zero main-screen topmost pop-up using pre-armed `NSWorkspace.OpenConfiguration` + `AXObserver` launch-guard, framework frame-0 args, and cross-PID `watchdisp --bundle` confinement (or behind the active foreground window when `confine: false`).
- `quiet_restart_app(target, confine?, args?)` — Atomically restart any macOS GUI app without stealing focus or popping to the top: pre-arms a cross-daemon anti-recall lease, cleanly exits the old PID, relaunches under a 15ms `AXObserver` + KVO launch shield, and maintains cross-PID bundle supervision (`quietwin audit` verifies 0 top-intrusion frames at 200Hz).
- `quiet_confine_app(target)` / `quiet_release_app(target)` — Confine an already-running app to the virtual display or return its windows to the main screen.

### `quiet-browser`
- `navigate`, `snapshot`, `click` (trusted CDP mouse events with 5-point occlusion avoidance, direct `(x,y)`, multi-click, and JS fallback), `type`, `press`, `scroll` (container-aware trusted CDP `mouseWheel` + nested-container fallback), `drag` (smoothstep trusted CDP press-and-drag), `wait`, `eval`, `back`, `tabs`, `batch`, `quit` (unified native main-screen cursor when recalled from virtual display + live PiP sync + shared emergency-stop enforcement).

---

## Disclaimer & Notes

- `vdisplay.m` uses Apple's private `CGVirtualDisplay*` CoreGraphics classes via Objective-C runtime lookup; macOS updates may change private API behavior.
- Tested **exclusively on macOS**. Pull requests and feedback are welcome!

## License

[MIT](./LICENSE)
