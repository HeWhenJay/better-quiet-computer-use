# Better Quiet Computer Use

**English** | [简体中文](./README.zh-CN.md)

Zero-intrusion, cross-platform (**macOS & Windows 10/11**) silent Computer Use, Codex-style multi-window live Picture-in-Picture preview, invisible virtual-display / off-screen sandbox GUI & browser automation, and optional native macOS Google Gemini Desktop control (`com.google.GeminiMacOS`) for **Antigravity** and other MCP-compatible AI agents.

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
- **Full 60fps headful Chrome / Edge switching & trusted CDP control**:
  - Switch cleanly between Chrome and Edge via `quiet_start(browser: "auto" | "chrome" | "edge")` with isolated profiles, automatic dismissal of Edge sign-in/sync modal dialogs, trusted CDP `click` (5-point occlusion check), container-aware `scroll`, smoothstep `drag`, native `screenshot` (`full_page`), and 50-step `$var` `batch`.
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
| **`quiet-mac` / `quiet-win`** | `src/QuietMac.swift` → `bin/quiet-mac` (16 tools) | `src/win/DesktopMcp/*.cs` → `bin/quiet-win.exe` (16 tools) | Symmetric native desktop Accessibility / UIA MCP server. |
| **`quiet-cursor`** | `src/QuietCursor.swift` + `src/QuietPiP.swift` → `bin/quiet-cursor` | `src/win/Overlay/*.cs` → `bin/quiet-cursor.exe` | Click-through AI cursor overlay, status capsule, double-`ESC` abort, and multi-window live PiP. |
| **`quiet-display`** | `mcp/quiet-display-mcp.mjs` + `src/vdisplay.m` + `src/quietwin.swift` (8 tools) | `mcp/quiet-display-mcp.mjs` + `src/win/WindowSandbox/*.cs` (`bin/quietwin.exe`, 8 tools) | Diagonal `CGVirtualDisplay` / off-screen sandbox, Chrome/Edge switching, zero-intrusion app launch/restart & confinement. |
| **`quiet-browser`** | `mcp/quiet-browser-mcp.mjs` (14 tools) | `mcp/quiet-browser-mcp.mjs` (14 tools) | Zero-dependency CDP MCP server with trusted `click`, container `scroll`, smooth `drag`, `screenshot`, and 50-step `batch`. |
| **`gemini-desktop`** *(macOS optional)* | `src/GeminiDesktopMCP.swift` → `bin/gemini-desktop-mcp` (15 tools) | *Skipped automatically on Windows* | Native macOS `com.google.GeminiMacOS` silent controller with `NSMenu` virtual-display anti-top-intrusion shield. |

```text
better-quiet-computer-use/
├── plugin.json                        # Antigravity plugin manifest (v2.2.0)
├── mcp_config.example.json            # macOS & Windows MCP config examples
├── rules/AGENTS.md                    # Cross-platform zero-intrusion rules
├── skills/
│   ├── quiet-computer-use/SKILL.md    # Cross-platform macOS & Windows guide
│   └── gemini-desktop/SKILL.md        # [macOS only] Gemini Desktop MCP guide
├── src/
│   ├── QuietMac.swift                 # [macOS] Native AX desktop MCP (16 tools)
│   ├── QuietCursor.swift              # [macOS] Click-through cursor & status capsule
│   ├── QuietPiP.swift                 # [macOS] ScreenCaptureKit multi-window PiP
│   ├── quietwin.swift                 # [macOS] Zero-top launch/restart shield & confinement
│   ├── vdisplay.m                     # [macOS] Diagonal CGVirtualDisplay daemon
│   ├── GeminiDesktopMCP.swift         # [macOS optional] Gemini.app 15-tool MCP
│   └── win/                           # [Windows] Zero-dependency C# native modules (csc.exe)
│       ├── Common/                    # PerMonitorV2 manifest, Win32 P/Invoke, Named Pipe IPC
│       ├── WindowSandbox/             # -> bin/quietwin.exe (off-screen sandbox & recall)
│       ├── DesktopMcp/                # -> bin/quiet-win.exe (16 tools: UIA, OCR, batch)
│       └── Overlay/                   # -> bin/quiet-cursor.exe (cursor, capsule, auto PiP)
├── mcp/
│   ├── platform.mjs                   # Shared OS abstraction (browser, IPC, sentinels, WS)
│   ├── quiet-display-mcp.mjs          # Sandbox / virtual-display & app lifecycle MCP (8 tools)
│   ├── quiet-browser-mcp.mjs          # Trusted CDP browser MCP (14 tools)
│   └── run-node.sh                    # [macOS] Resilient Node (>=18) launcher
└── scripts/
    ├── build.sh / install.sh          # [macOS] Compile & configure (auto-detects Gemini.app)
    └── build.ps1 / install.ps1        # [Windows] Compile via built-in csc.exe & configure
```

---

## Installation & Setup

### macOS (Apple Silicon / macOS 15+)

```bash
git clone https://github.com/HeWhenJay/better-quiet-computer-use.git ~/.gemini/config/plugins/quiet-computer-use
cd ~/.gemini/config/plugins/quiet-computer-use
./scripts/install.sh
```

`install.sh` compiles all native macOS binaries (`quiet-mac`, `quiet-cursor`, `quietwin`, `vdisplay`, `gemini-desktop-mcp`) and generates `mcp_config.json`. It automatically registers `gemini-desktop` if `/Applications/Gemini.app` (or `~/Applications/Gemini.app`) is installed (override with `--with-gemini-desktop` / `--without-gemini-desktop`).

Grant **Accessibility** and **Screen & System Audio Recording** permissions to your host app (e.g. Antigravity / Terminal) under **System Settings → Privacy & Security**, then verify with `./bin/quiet-mac --selftest`.

### Windows 10 / 11

```powershell
git clone https://github.com/HeWhenJay/better-quiet-computer-use.git "$HOME\.gemini\config\plugins\quiet-computer-use"
cd "$HOME\.gemini\config\plugins\quiet-computer-use"
powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1
```

`install.ps1` compiles `bin\quietwin.exe`, `bin\quiet-win.exe`, and `bin\quiet-cursor.exe` (`/target:winexe`, zero console flash) using Windows' built-in `.NET Framework 4.x` `csc.exe` and writes `mcp_config.json` (containing `quiet-win`, `quiet-display`, and `quiet-browser` only). Verify with:

```powershell
.\bin\quiet-win.exe --selftest
```

---

## Available MCP Tools

### `quiet-mac` (macOS, 16 Tools) / `quiet-win` (Windows, 16 Tools)
- `info(prompt?)` — Inspect Accessibility / UIA readiness, offline OCR language, and cursor IPC path.
- `apps()` / `windows(pid)` — List running desktop apps and windows (`wid`, bounds, and `cloaked` state on Windows).
- `tree(pid, window?, limit?, depth?, query?, role?, interactive_only?)` — Export a compact UI tree with `@aN` refs.
- `find(pid, window?, query, role?, visible_only?, limit?)` — Ranked visible-first & exact-match-first UI search.
- `ocr_find(pid, window?, query, match_index?, resolve_ax?, highlight?, limit?)` — Offline OCR text search with coordinate mapping and `@aN` reverse lookup.
- `press(ref?, pid?, window?, x?, y?, action?, button?, click_count?, fallback_click?, expect?)` — Silent semantic click with `expect` guard and background window-coordinate click fallback.
- `set(ref, text, auto_fallback?, expect?)` — Direct value write with read-back verification (`AXValue` on macOS; `ValuePattern` + `WM_SETTEXT` on Windows).
- `menu(pid, window?, click_path?)` — List or silently invoke menu bar commands.
- `scroll(ref?, pid?, window?, direction?, pages?, amount?, axis?, pixels?, to?, mode?, x?, y?)` — Background mouse-wheel scrolling, `page_key` document page-turning, and UIA/AX scrolling.
- `drag(pid?, window?, from_ref?, to_ref?, from_x?, from_y?, to_x?, to_y?, dx?, dy?, steps?, duration_ms?)` — Zero-focus background press-and-drag for sliders, scrollbars, and canvases.
- `batch(pid?, window?, steps, stop_on_error?, step_delay_ms?)` — Up to 50 sequential actions with `$var` bindings and per-step emergency-stop checks.
- `shot(pid, window?, path?, ocr?, ocr_boxes?)` — Silent single-window capture with offline OCR text and bounding boxes.
- `cursor(...)` — Configure the click-through AI cursor overlay and status capsule (`layer_mode`, `show_status`, `reset_status_position`).
- `pip(...)` — Control the multi-window live PiP monitor (`mode: "auto"`, `focus`/`grid` layouts, `bring_to_main` / `send_to_virtual`).
- `control(action?, reason?, target?)` — Manage cross-process emergency stop (`abort`/`resume`) and sensitive app protection.

### `quiet-display` (8 Tools)
- `quiet_status()` / `quiet_check()` — Inspect sandbox/virtual-display coordinates, `browserKind`, ~60fps browser health, pause state, and confined apps.
- `quiet_start(browser?, url?, size?, profile?)` / `quiet_stop()` — Start/switch/stop persistent sandboxed headful Chrome or Edge (`"auto" | "chrome" | "edge"`).
- `quiet_launch_app(app, args?, confine?, graceMs?)` — Silently launch any GUI app with zero main-screen top intrusion and confine it to the isolation area.
- `quiet_restart_app(target, confine?, args?, graceMs?)` — Atomically and silently restart any GUI app without popping it to the top of the screen.
- `quiet_confine_app(target)` / `quiet_release_app(target)` — Confine an already-running app or restore its windows to the main screen.

### `quiet-browser` (14 Tools)
- `navigate`, `snapshot`, `click`, `type`, `press`, `scroll` (`pages?` / `pixels?`), `drag`, `screenshot` (`full_page?`), `batch`, `wait`, `eval`, `back`, `tabs`, `quit`.

### `gemini-desktop` (macOS Optional, 15 Tools)
- `gemini_status`, `gemini_launch`, `gemini_new_chat`, `gemini_set_mode`, `gemini_set_model`, `gemini_set_tool`, `gemini_attach`, `gemini_screen_share`, `gemini_send`, `gemini_read_reply`, `gemini_control_generation`, `gemini_chats`, `gemini_navigate`, `gemini_window_mode`, `gemini_menu`.

---

## Platform Notes

- **macOS Permissions**: Requires Accessibility & Screen Recording permissions on your MCP host app. Tested on macOS 15.3 (Apple Silicon `arm64`).
- **Windows UIPI Isolation**: A non-elevated `quiet-win.exe`, `quietwin.exe`, or `quiet-cursor.exe` process cannot control Administrator-elevated windows or read passive `ESC` presses while an elevated window holds focus (use the status capsule button or `control(action: "abort")` instead).
- **Windows DirectComposition Surfaces**: `PrintWindow` captures GDI and WPF windows reliably; hardware-accelerated DirectComposition surfaces may return an all-black buffer off-screen, which `shot` and PiP detect explicitly (use `quiet-browser` + `screenshot` for web pages).

## License

[MIT](./LICENSE)
