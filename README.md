# Better Quiet Computer Use

**English** | [简体中文](./README.zh-CN.md)

Zero-intrusion, cross-platform (**macOS & Windows**) silent Computer Use and invisible virtual-display / off-screen browser & desktop automation plugin (with MCP servers) for **Antigravity** and other MCP-compatible AI agents.

---

## Why Quiet Computer Use?

Traditional desktop automation steals your active window focus, hijacks your physical mouse cursor, injects global keyboard events into whatever you are typing, or places virtual screens right against your monitor edge where your cursor accidentally slips in.

**Quiet Computer Use** enforces silent, non-intrusive operation across both macOS and Windows:

- **In-place background UI control without touching physical mouse or keyboard**:
  - **macOS**: Blocks `activate`, `AXRaise`, and global `CGEventPost`; drives controls in-place via `AXUIElement` (`AXPress`, `AXValue` read-back verification, `AXMenuBar`, `AXScrollBar`).
  - **Windows**: Blocks `SetForegroundWindow`, `SetFocus`, and global `SendInput`; drives controls in-place via `UIAutomation` (`CacheRequest` batch tree, `InvokePattern`, `ValuePattern` + `WM_SETTEXT` dual-channel write & read-back verification, `ScrollPattern`, `MenuBar`).
- **Mouse-safe hidden rendering sandbox**:
  - **macOS**: Creates a 1920×1080 `CGVirtualDisplay` diagonally offset at `(maxRightX + 120, maxBottomY + 120)` sharing zero edges with physical monitors.
  - **Windows**: Requires **zero drivers and zero admin privileges** by default—places confined windows in an off-screen sandbox beyond the virtual desktop bounding box (clamped `< 28000` for `int16` legacy app compatibility; the OS clips the physical cursor to the virtual desktop monitor rects so your mouse cannot enter). Automatically reuses an external virtual monitor if one is already installed outside the physical bounding box.
- **Full 60fps headful Chrome / Edge & native GUI isolation**:
  - Launches desktop apps or persistent headful Chrome / Edge without stealing focus in standard apps (macOS `open -g -j`; Windows `SW_SHOWNOACTIVATE` + pre/post-launch top-level `HWND` snapshot diffing supporting single-instance browsers and `ApplicationFrameHost` apps; `frontmostUnchanged` reports actual foreground integrity if an app explicitly self-activates). Keeps `visibilityState = "visible"` and ~60fps rendering off-screen.
- **Silent single-window capture & on-device offline OCR**:
  - **macOS**: `screencapture -x -o -l <wid>` + local Apple Vision OCR.
  - **Windows**: `PrintWindow(PW_RENDERFULLCONTENT)` for GDI/WPF windows (with 16-point black-surface detection for DirectComposition windows) + dedicated MTA-thread `Windows.Media.Ocr` offline recognition.
- **Zero external dependencies**:
  - Compiles directly with Xcode Command Line Tools (`swiftc` + `clang`) on macOS, and with the built-in Windows `.NET Framework 4.x` `csc.exe` compiler (embedding a `PerMonitorV2` DPI manifest) on Windows 10/11. Node.js (>= 18) servers require no `npm install`.

---

## Architecture & MCP Servers

| MCP Server | macOS Implementation | Windows Implementation | Purpose |
| :--- | :--- | :--- | :--- |
| **`quiet-mac` / `quiet-win`** | `src/QuietMac.swift` → `bin/quiet-mac` | `src/win/DesktopMcp/*.cs` → `bin/quiet-win.exe` | Native UI tree inspection (`tree` / `find`), in-place `press`, `set` with read-back verification, `menu`, `scroll`, silent window capture & offline OCR (`shot`). |
| **`quiet-display`** | `mcp/quiet-display-mcp.mjs` + `src/vdisplay.m` + `src/quietwin.swift` | `mcp/quiet-display-mcp.mjs` + `src/win/WindowSandbox/*.cs` (`bin/quietwin.exe`) | Manages the diagonal `CGVirtualDisplay` (macOS) or off-screen sandbox (Windows), persistent headful Chrome/Edge lifecycle, and background GUI app confinement. |
| **`quiet-browser`** | `mcp/quiet-browser-mcp.mjs` | `mcp/quiet-browser-mcp.mjs` | Zero-dependency Chrome DevTools Protocol (CDP) MCP server attached to the sandboxed headful Chrome / Edge (`navigate`, `snapshot`, `click`, `type`, `press`, `scroll`, `wait`, `eval`, `back`, `tabs`, `quit`). |

---

## Requirements

### Windows 10 / 11
- **Windows 10 / 11** (uses the preinstalled `.NET Framework 4.x` `csc.exe` compiler and WinRT OCR; no Visual Studio or `.NET SDK` needed)
- **Node.js >= 18** (for `quiet-display` and `quiet-browser`)
- **Google Chrome or Microsoft Edge** (auto-detected for `quiet-browser` and `quiet_start`)

### macOS
- **macOS** (Xcode Command Line Tools required for `swiftc` and `clang`)
- **Node.js >= 18**
- **Google Chrome** (optional)

---

## Installation & Setup

### Windows

```powershell
git clone https://github.com/sheng143998/better-quiet-computer-use.git "$HOME\.gemini\config\plugins\quiet-computer-use"
cd "$HOME\.gemini\config\plugins\quiet-computer-use"
powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1
```

`install.ps1` compiles `bin\quietwin.exe` and `bin\quiet-win.exe` via built-in `csc.exe` and writes `mcp_config.json` pointing directly to your resolved `node.exe` binary. Verify UIAutomation and local OCR anytime with:

```powershell
.\bin\quiet-win.exe --selftest
```

### macOS

```bash
git clone https://github.com/sheng143998/better-quiet-computer-use.git ~/.gemini/config/plugins/quiet-computer-use
cd ~/.gemini/config/plugins/quiet-computer-use
./scripts/install.sh
```

On macOS, grant **Accessibility** and **Screen & System Audio Recording** permissions to your host app under **System Settings → Privacy & Security**, then verify via `./bin/quiet-mac --selftest`.

### Standalone MCP Clients (Cursor, Claude Desktop, Claude Code, Codex CLI)

After running the installer for your OS, copy the `mcpServers` block from the generated `mcp_config.json` (or adapt `mcp_config.example.json`) into your client's MCP configuration file.

---

## Available MCP Tools

### `quiet-mac` (macOS) / `quiet-win` (Windows)
- `info(prompt?)` — Inspect Accessibility / UIA status, binary path, and active offline OCR language.
- `apps()` — List running desktop apps (`pid`, identifier, frontmost state).
- `windows(pid)` — List windows (`index`, `wid`, title, position, size, plus `cloaked` state on Windows).
- `tree(pid, window?, limit?, depth?)` — Dump a compact UI tree with `@aN` refs (pass `wid` `HWND` to `window` on Windows for stable addressing).
- `find(pid, window?, query, role?, limit?)` (`quiet-win`) — Search large UIA trees ranked by on-screen visibility and exact/substring match.
- `press(ref, action?)` — Trigger control actions silently in-place (focus/raise actions are blocked).
- `set(ref, text)` — Write directly via `AXValue` or `ValuePattern` / `WM_SETTEXT` with read-back verification.
- `menu(pid, click_path?)` — List or silently invoke menu bar items (e.g. `"File > Save"`).
- `scroll(ref, to?, direction?)` — Adjust scroll position or scroll into view without wheel events.
- `shot(pid, window?, path?, ocr?)` — Silently capture a single window, optionally returning local Vision / WinRT OCR text.

### `quiet-display`
- `quiet_status()` / `quiet_check()` — Inspect sandbox coordinates, ~60fps browser rendering health, confined apps, and frontmost app state.
- `quiet_start(url?, size?, profile?)` / `quiet_stop()` — Start or stop the persistent headful Chrome / Edge inside the hidden sandbox.
- `quiet_launch_app(app, args?)` — Silently launch any desktop GUI app and confine its windows with a background guard.
- `quiet_confine_app(target)` / `quiet_release_app(target)` — Confine a running app or restore its windows to the main screen.

### `quiet-browser`
- `navigate`, `snapshot`, `click`, `type`, `press`, `scroll`, `wait`, `eval`, `back`, `tabs`, `quit`.

---

## Platform Notes

- **Windows UIPI Isolation**: A non-elevated `quiet-win.exe` / `quietwin.exe` process cannot move or control Administrator-elevated windows and returns an explicit elevation notice when encountering one.
- **Windows DirectComposition Surfaces**: `PrintWindow` captures GDI and WPF windows off-screen reliably; DirectComposition surfaces (such as browsers or WinUI3 windows) may yield an all-black buffer when off-screen, which `shot` detects and reports explicitly (use `quiet-browser` `snapshot` for web pages).
- **macOS Private Frameworks**: `src/vdisplay.m` accesses private `CGVirtualDisplay*` classes via Objective-C runtime lookup.

## License

[MIT](./LICENSE)
