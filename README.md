# Better Quiet Computer Use

**English** | [简体中文](./README.zh-CN.md)

Zero-intrusion, cross-platform (**macOS & Windows**) silent Computer Use, non-activating live Picture-in-Picture preview (Windows), and invisible virtual-display / off-screen browser & desktop automation plugin (with MCP servers) for **Antigravity** and other MCP-compatible AI agents.

---

## Why Quiet Computer Use?

Traditional desktop automation steals your active window focus, hijacks your physical mouse cursor, injects global keyboard events into whatever you are typing, or places virtual screens right against your monitor edge where your cursor accidentally slips in.

**Quiet Computer Use** enforces silent, non-intrusive operation across both macOS and Windows:

- **In-place background UI control without touching physical mouse or keyboard**:
  - **macOS**: Blocks `activate`, `AXRaise`, and global `CGEventPost`; drives controls in-place via `AXUIElement`.
  - **Windows**: Blocks `SetForegroundWindow`, `SetFocus`, and global `SendInput`; drives controls in-place via `UIAutomation` (`InvokePattern`, `ValuePattern` + `WM_SETTEXT` read-back verification, `RangeValuePattern`, `ScrollPattern`, `MenuBar`) with window-targeted `PostMessageW` click/wheel/canvas-drag fallbacks.
- **Non-activating AI Cursor, Draggable Status Capsule & `auto` Live PiP (`quiet-cursor` on Windows)**:
  - Renders a 100% click-through per-pixel alpha AI cursor overlay (`UpdateLayeredWindow`), a draggable non-activating status capsule with position memory, one-click dismiss (`隐藏顶栏`), and automatic idle hide, plus a multi-window live Picture-in-Picture monitor (`mode: "auto"` by default—automatically pops up non-activating in the bottom-right work area when controlling background or off-screen windows, pauses while hovered or pinned, and auto-collapses after 35s of inactivity).
- **Mouse-safe hidden rendering sandbox with taskbar click recall**:
  - **macOS**: Creates a 1920×1080 `CGVirtualDisplay` diagonally offset at `(maxRightX + 120, maxBottomY + 120)` sharing zero edges with physical monitors.
  - **Windows**: Requires **zero drivers and zero admin privileges**—places confined windows in an off-screen sandbox beyond the virtual desktop bounding box, with dual-edge foreground/minimize detection that automatically centers the window back on the main screen and pauses confinement whenever you click its taskbar icon or `Alt+Tab` to it.
- **Full 60fps headful Chrome / Edge switching & trusted CDP interaction**:
  - Switch seamlessly between Google Chrome and Microsoft Edge via `quiet_start(browser: "auto" | "chrome" | "edge")` with isolated profiles, trusted CDP `click` (5-point occlusion check), container-aware `scroll`, smooth `drag`, native `screenshot` (`full_page`), and 50-step `batch`.
- **Cross-process emergency stop & sensitive app guard**:
  - Passive double-`ESC` abort (within 8s of recent AI activity on Windows `quiet-cursor.exe`), one-click capsule abort, `control(action: "abort" | "resume")`, and default blocking of password/credential managers (`1password`, `bitwarden`, `keepass`, `keepassxc`, `lastpass`, `dashlane`, `credwiz`).
- **Silent single-window capture & offline OCR (`shot` + `ocr_find`)**:
  - Captures background/off-screen windows silently (1.5s hard timeout on Windows `PrintWindow`) with on-device Vision (macOS) or WinRT `Windows.Media.Ocr` (Windows), returning plain text, line bounding boxes (`ocr_boxes: true`), or `@aN` UIA element matches (`ocr_find` on Windows).
- **Zero external dependencies**:
  - Compiles directly with Xcode Command Line Tools (`swiftc` + `clang`) on macOS, and with the built-in Windows `.NET Framework 4.x` `csc.exe` compiler (embedding a `PerMonitorV2` DPI manifest) on Windows 10/11. Node.js (>= 18) servers require no `npm install`.

---

## Architecture & MCP Servers

| Component | macOS Implementation | Windows Implementation | Purpose |
| :--- | :--- | :--- | :--- |
| **`quiet-mac` / `quiet-win`** | `src/QuietMac.swift` → `bin/quiet-mac` (9 core tools) | `src/win/DesktopMcp/*.cs` → `bin/quiet-win.exe` (16 tools) | Native desktop Accessibility / UIA MCP server. |
| **`quiet-cursor` (Overlay)** | Optional Unix socket overlay consumer (`/tmp/quiet-cursor-<uid>.sock`) | `src/win/Overlay/*.cs` → `bin/quiet-cursor.exe` | Click-through AI cursor overlay, draggable/hideable status capsule, passive double-ESC abort, and default `auto` bottom-right multi-window PiP. |
| **`quiet-display`** | `mcp/quiet-display-mcp.mjs` + `src/vdisplay.m` + `src/quietwin.swift` | `mcp/quiet-display-mcp.mjs` + `src/win/WindowSandbox/*.cs` (`bin/quietwin.exe`) | Manages diagonal `CGVirtualDisplay` (macOS) or off-screen sandbox (Windows), Chrome/Edge switching, GUI app confinement, and taskbar click auto-recall. |
| **`quiet-browser`** | `mcp/quiet-browser-mcp.mjs` | `mcp/quiet-browser-mcp.mjs` | Zero-dependency CDP MCP server with trusted `click`, container `scroll`, smooth `drag`, `screenshot`, 50-step `batch`, and PiP cursor sync. |

---

## Installation & Setup

### Windows 10 / 11

```powershell
git clone https://github.com/HeWhenJay/better-quiet-computer-use.git "$HOME\.gemini\config\plugins\quiet-computer-use"
cd "$HOME\.gemini\config\plugins\quiet-computer-use"
powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1
```

`install.ps1` compiles `bin\quietwin.exe`, `bin\quiet-win.exe`, and `bin\quiet-cursor.exe` (`/target:winexe`, zero console flash) via built-in `csc.exe` and writes `mcp_config.json`. Verify anytime with:

```powershell
.\bin\quiet-win.exe --selftest
```

### macOS

```bash
git clone https://github.com/HeWhenJay/better-quiet-computer-use.git ~/.gemini/config/plugins/quiet-computer-use
cd ~/.gemini/config/plugins/quiet-computer-use
./scripts/install.sh
```

Grant **Accessibility** and **Screen & System Audio Recording** permissions to your host app under **System Settings → Privacy & Security**, then verify via `./bin/quiet-mac --selftest`.

---

## Available MCP Tools

### `quiet-mac` (macOS, 9 Core Tools) / `quiet-win` (Windows, 16 Tools)
- **Core Cross-Platform Tools (`quiet-mac` & `quiet-win`)**:
  - `info(prompt?)` — Inspect Accessibility / UIA readiness, offline OCR language, and cursor IPC pipe/socket path.
  - `apps()` / `windows(pid)` — List running desktop apps and windows (`wid`, bounds, and `cloaked` state on Windows).
  - `tree(pid, window?, limit?, depth?, interactive_only?)` — Dump a compact UI tree with `@aN` refs (`limit` / `interactive_only` supported on Windows).
  - `press(ref?, pid?, window?, x?, y?, action?, button?, click_count?, fallback_click?, expect?)` — Silent semantic action (`quiet-win` adds `expect` guard and background window-coordinate click fallback).
  - `set(ref, text)` — Direct value write (`quiet-win` adds `WM_SETTEXT` fallback and read-back verification).
  - `menu(pid, window?, click_path?)` — List or silently invoke menu bar items.
  - `scroll(ref?, pid?, window?, direction?, amount?, axis?, pixels?, to?, mode?, x?, y?)` — Silent scrolling (`quiet-mac` supports `ref?`, `to?`, `direction?`; `quiet-win` supports `uia`, background `wheel` with `amount?`/`axis?`/`pixels?`, and `page_key`).
  - `shot(pid, window?, path?, ocr?, ocr_boxes?)` — Silent single-window capture with offline OCR text (`ocr_boxes: true` physical bounding boxes on Windows).
- **Extended Windows Tools (`quiet-win`)**:
  - `find(pid, window?, query, role?, limit?)` — Ranked UIA search prioritizing visible and exact matches.
  - `ocr_find(pid, window?, query, match_index?, resolve_ax?, highlight?, limit?)` — Local OCR text search with physical screen coordinate mapping and `@aN` reverse lookup.
  - `drag(pid?, window?, from_ref?, to_ref?, from_x?, from_y?, to_x?, to_y?, dx?, dy?, steps?, duration_ms?)` — Silent slider/canvas drag (`RangeValuePattern` first, `PostMessageW` step fallback for custom canvases).
  - `batch(pid?, window?, steps, stop_on_error?, step_delay_ms?)` — Up to 50 sequential actions with `$var` bindings and per-step emergency-stop checks.
  - `cursor(...)` — Configure the click-through AI cursor overlay and draggable/hideable status capsule (`show_status`, `reset_status_position`, `layer_mode`).
  - `pip(...)` — Control the multi-window PiP preview (`mode: "auto"` default, bottom-right non-activating popup, 35s idle auto-hide, `focus`/`grid` layouts, `bring_to_main` / `send_to_virtual`).
  - `control(action?, reason?, target?)` — Manage cross-process emergency stop (`abort`/`resume`) and sensitive app protection.

### `quiet-display`
- `quiet_status()` / `quiet_check()` — Inspect sandbox coordinates, `browserKind`, ~60fps browser health, pause state, and confined apps.
- `quiet_start(browser?, url?, size?, profile?)` / `quiet_stop()` — Start/switch/stop persistent sandboxed headful Chrome or Edge (`"auto" | "chrome" | "edge"`).
- `quiet_launch_app(app, args?)` / `quiet_confine_app(target)` / `quiet_release_app(target)` — Launch, confine, or restore native GUI apps.

### `quiet-browser`
- `navigate`, `snapshot`, `click`, `type`, `press`, `scroll` (`pages?` / `pixels?`), `drag`, `screenshot` (`full_page?`), `batch`, `wait`, `eval`, `back`, `tabs`, `quit`.

---

## Platform Notes

- **Windows UIPI Isolation**: A non-elevated `quiet-win.exe`, `quietwin.exe`, or `quiet-cursor.exe` process cannot control Administrator-elevated windows or read passive `ESC` presses while an elevated window holds foreground focus (use the status capsule button or `control(action: "abort")` instead).
- **Windows DirectComposition Surfaces**: `PrintWindow` captures GDI and WPF windows reliably; hardware-accelerated DirectComposition surfaces may return an all-black buffer off-screen, which `shot` and PiP detect explicitly (use `quiet-browser` + `screenshot` for web pages).

## License

[MIT](./LICENSE)
