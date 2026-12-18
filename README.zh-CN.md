# Better Quiet Computer Use（零打扰跨平台静默 Computer Use MCP 套件）

[English](./README.md) | **简体中文**

面向**所有支持 MCP（Model Context Protocol）的 AI Agent 平台**（Claude Code、Cursor、Codex、Windsurf、Cline 等任意 MCP 宿主）打造的**零打扰、跨平台（macOS & Windows 10/11）静默桌面操控、Codex 风格多窗口实况画中画、虚拟屏 / 离屏沙盒有头浏览器自动化与按需强隔离套件**，同时提供跨平台 Gemini 网页静默控制、统一 CLI 与零依赖 Python/TS SDK。

---

## 双平台实机演示

以下均为真实物理机单镜直录，全程保持**零前台抢焦点**与**零物理鼠标劫持**。

### Windows 11 25H2 (Build 26200)

> **实机审计：** `AI Focus Stolen: 0` · `Mouse Hijack: 0 px` · [观看完整高清 MP4](./assets/demo-win.mp4)

<p align="center">
  <img src="./assets/demo-win.gif" alt="Windows 11 25H2 零干扰单镜实机演示" width="880" />
</p>

1. **零焦点写入与点击** — 对后台原生控件静默执行 `WM_SETTEXT` 文本写入与 `BM_CLICK` 触发，绝不置顶后台窗或抢夺键盘焦点。
2. **后台鼠标滚轮滚动** — 在用户前台工作区完全锁定的情况下，流畅滚动 60 行多页文档（`P1 -> P6 (96%)`）。
3. **平滑按住拖拽** — 连续后台拖动进度滑块（`18% -> 87%`）并将看板卡片从 `In Progress` 拖入 `Verified` 列。
4. **双列实况画中画与屏外 WinRT OCR** — 实时切换多窗 PiP（`Focus -> Grid`），并对屏外沙盒窗口执行原生 `Windows.Media.Ocr` 离线识别。

<details>
<summary><strong>macOS 15.3（Apple Silicon）实机演示</strong> — 点击展开（GIF + 1080p 高清 MP4）</summary>

<br />

> **实机审计：** `AI Focus Stolen: 0` · `AI Physical Mouse Hijack: 0 px` · [观看 1080p 高清原片 MP4](./assets/demo.mp4)

<p align="center">
  <img src="./assets/demo.gif" alt="macOS 15.3 零干扰实机演示" width="880" />
</p>

1. **00:00–00:05 · 零抢焦点后台写入与点击**：直接写入后台窗口 `AXValue` 并触发 `AXPress`，前台工作窗口完全不受打扰。
2. **00:05–00:10 · 后台鼠标滚轮翻页**：单通道 `.pixel` 平滑滚轮（`scroll(pid, direction: "down")`）翻阅多页文档，无需定位 `AXScrollBar`。
3. **00:10–00:16 · 后台左键按住拖拽**：缓动 `drag()` 拖动后台滑块（`18% → 86%`）并跨列拖拽看板卡片（`In Progress → Verified ✓`）。
4. **00:16–00:20 · 多窗实况画中画（单窗 → 2 列网格）与本地 Vision OCR**：原生 `ScreenCaptureKit` 画中画一键切双列同屏预览，AI 光标严格硬件夹层渲染于用户前台窗口之后。

</details>

---

## 双平台功能对等总览

| 核心能力 | macOS | Windows 10 / 11 | 对等状态 |
| :--- | :--- | :--- | :---: |
| **核心桌面操控与视觉感知** | `quiet-mac`（**23 工具**，含 `key`/`clipboard`/`hover`/`observe`/`perceive` SoM/`record`/`replay`/风险门禁） | `quiet-win`（**23 工具**，含 `key`/`clipboard`/`hover`/`observe`/`perceive` SoM/`record`/`replay`/风险门禁） | 完全对齐 |
| **屏外沙盒与零置顶启停重启** | `quiet-display`（**8 工具**，含 `quiet_restart_app` 与 Chrome/Edge 切换） | `quiet-display`（**8 工具**，含 `quiet_restart_app` 与 Chrome/Edge 切换） | 完全对齐 |
| **有头浏览器与日常浏览器附着** | `quiet-browser`（**19 工具**，离屏宿主机 Chrome/Safari/Edge/Brave 附着 + 防抢焦护盾 + 双通道增量 + 可选 `fast_run`） | `quiet-browser`（**19 工具**，离屏宿主机 Chrome/Edge/Brave 附着 + 防抢焦护盾 + 双通道增量 + 可选 `fast_run`） | 完全对齐 |
| **按需强隔离虚拟机 / 沙盒** | `quiet-vm`（**8 工具**，Apple `Virtualization.framework` / Lume，默认关闭） | `quiet-vm`（**8 工具**，WSL2 / Windows Sandbox `.wsb` / Hyper-V，默认关闭） | 完全对齐 |
| **网页优先 Gemini 静默控制** | `gemini-web`（**10 工具**，`host-first` 附着 + `quiet-display` 回退） | `gemini-web`（**10 工具**，`host-first` 附着 + `quiet-display` 回退） | 完全对齐 |
| **视觉反馈、统一 CLI 与 SDK** | 穿透 AI 光标 · 可拖拽胶囊 · 多窗 PiP · 双击 `ESC` 急停 · CLI + Python/TS SDK | 穿透 AI 光标 · 可拖拽胶囊 · 多窗 PiP · 双击 `ESC` 急停 · CLI + Python/TS SDK | 双端内置 |
| **原生 Gemini 桌面桥接** | `gemini-desktop`（**15 工具**，检测到 `Gemini.app` 自动启用） | — *（Windows 暂无原生 Gemini 桌面端）* | macOS 可选专属 |

---

## 核心特性

- **后台原地操控控件，零物理键鼠抢占**：
  - **macOS**：禁用 `activate`、`AXRaise`、`kAXMainAttribute` 与全局 `CGEventPost`，通过 `AXUIElement`（`AXPress`、`AXValue` 异步退避回读、`AXMenuBar`、`AXScrollBar`）配合窗口定向 `CGEvent.postToPid`（`kCGSEventWindowIDField`）实现 Qt/WPS/Electron/自绘画布的静默点击、平滑滚轮翻页（`scroll`）与左键按住拖拽（`drag`）。
  - **Windows**：禁用 `SetForegroundWindow`、`SetFocus` 与全局 `SendInput`，通过 `UIAutomation`（`InvokePattern`、`ValuePattern` + `WM_SETTEXT` 写入回读、`RangeValuePattern`、`ScrollPattern`、`MenuBar`）配合窗口级 `PostMessageW` 点击、滚轮与画布拖拽兜底。
- **鼠标零误入隔离沙盒 + 一键自动召回 + 零置顶启动/原子重启**：
  - **macOS**：创建右下斜对角偏移 `(maxRightX + 120, maxBottomY + 120)` 的 1920×1080 `CGVirtualDisplay`（与物理屏零公共边，物理鼠标绝不误入）；内置四层零置顶启动/重启护盾（`quiet_launch_app` / `quiet_restart_app`，预挂载 15ms `AXObserver` 拦截 + 跨 PID `watchdisp --bundle` + 三端防误召回租约），同时支持点击 Dock 图标、`Cmd+Tab` 或画中画主体一键拉回主屏。
  - **Windows**：免驱动、免管理员权限启用虚拟桌面包围盒外的屏外安全坐标沙盒（`quietwin.exe`）；`watchdisp` 通过前台激活与任务栏最小化双边沿检测，在用户点击任务栏或 `Alt+Tab` 时自动将窗口居中拉回主屏并暂停强拽。
- **穿透 AI 光标、状态胶囊与 Codex 风格多窗口实况画中画（`quiet-cursor`）**：
  - 双平台独立守护进程均提供 100% 鼠标穿透的 AI 光标轨迹、无焦点状态胶囊（跳窗、移动/隐藏顶栏、被动双击 `ESC` 急停）以及默认 `mode: "auto"` 的多窗口实况画中画（`focus` 单窗与 2 列 `grid` 画廊切换，`bring_to_main` / `send_to_virtual` 一键往返）。
- **双通道高速感知、条件宏与可选通用快脑（不绑死模型）**：
  - 日常浏览器 `host-cdp` 模式在现有进程内开辟独立离屏 Agent 窗口（复用登录态、绝不双开），配合 `quietwin guard-host` 防抢焦与 Z-order 弹层回弹护盾，彻底杜绝 Boss 直聘等网页新开标签页把 Chrome 顶到前景。
  - 网页端（`MutationObserver` 稳定等待 + 动作增量 `delta` + 条件分支 `batch` v2）与桌面端（`ScreenCaptureKit` / `PrintWindow` 零磁盘内存热帧 + 32×18 像素脏区 diff + `observe(mode: "auto")` 双通道分流）零配置直接为当前宿主主模型提速；可选 `fast_brain_config` / `fast_run` 支持接入任意快速视觉模型（OpenAI 兼容 / Gemini 含 Live / Anthropic / 本机 Ollama·LM Studio·MLX）并内置硬编码 L1/L2/L3 分级安全门控。
- **静音单窗截图 + 本地离线 OCR 与坐标反查（`shot` + `ocr_find`）**：
  - macOS 使用 `screencapture -x -o -l <wid>` + Apple Vision，Windows 使用 1.5s 硬超时 `PrintWindow` + WinRT `Windows.Media.Ocr`，支持纯文本、坐标框（`ocr_boxes: true`）与 `@aN` 控件反查（`ocr_find`）。
- **可选原生 macOS Gemini 桌面端静默控制器（`gemini-desktop` · 仅 macOS）**：
  - 15 个语义工具封装原生 `com.google.GeminiMacOS` 全部功能（对话/任务模式、自动/Hydrogen/Neon/Carbon × 低/中/高思考强度、云端电脑/远程浏览器、Deep Research、Canvas、屏幕共享、带原子剪贴板快照还原的无损 Markdown 读取），并内置 **`NSMenu` 虚拟屏自动防置顶护盾**（200Hz 实测主屏 0 帧置顶侵入）。仅在 macOS 检测到 `Gemini.app` 时自动启用，Windows 下完全旁路零干扰。
- **零外部第三方依赖**：
  - macOS 直接用 Xcode Command Line Tools（`swiftc` + `clang`）编译；Windows 直接用系统预装 `.NET Framework 4.x` `csc.exe` 编译（内置 `PerMonitorV2` 清单）；Node.js（>= 18）服务零 `npm install`。

---

## 架构与目录结构

| 组件 | macOS 实现 | Windows 实现 | 核心职责 |
| :--- | :--- | :--- | :--- |
| **`quiet-mac` / `quiet-win`** | `src/mac/QuietMac*.swift` → `bin/quiet-mac`（23 工具） | `src/win/DesktopMcp/*.cs` → `bin/quiet-win.exe`（23 工具） | 双端对称原生桌面无障碍 / UIA MCP（含 `key`、`clipboard`、`hover`、`observe`、`perceive`、`record`/`replay` 与风险门禁）。 |
| **`quiet-cursor`** | `src/mac/QuietCursor.swift` + `src/mac/QuietPiP.swift` → `bin/quiet-cursor` | `src/win/Overlay/*.cs` → `bin/quiet-cursor.exe` | 穿透 AI 光标覆层、状态胶囊（拖拽/定位/隐藏/复位）、被动双击 ESC 急停与多窗实况画中画。 |
| **`quiet-display`** | `mcp/quiet-display-mcp.mjs` + `src/mac/vdisplay.m` + `src/mac/quietwin.swift`（8 工具） | `mcp/quiet-display-mcp.mjs` + `src/win/WindowSandbox/*.cs`（`bin/quietwin.exe`，8 工具） | 斜对角虚拟屏 / 离屏沙盒、Chrome/Edge 切换、零置顶启动/原子重启与自动召回。 |
| **`quiet-browser`** | `mcp/quiet-browser-mcp.mjs` + `mcp/host-browser-bridge.mjs` + `mcp/fast-brain.mjs`（19 工具） | `mcp/quiet-browser-mcp.mjs` + `mcp/host-browser-bridge.mjs` + `mcp/fast-brain.mjs`（19 工具） | 零依赖可信 CDP 浏览器 MCP + 离屏宿主机日常浏览器附着（`host_tabs` / `attach_host_browser` / `host_eval`）+ 可选通用快脑（`fast_brain_config` / `fast_run`）。 |
| **`quiet-vm`** | `mcp/quiet-vm-mcp.mjs` + `src/mac/QuietVM.swift`（8 工具） | `mcp/quiet-vm-mcp.mjs`（WSL2 / Windows Sandbox / Hyper-V，8 工具） | 默认关闭的按需强隔离引擎与高风险任务确认门禁（`NEEDS_ISOLATION_CONFIRMATION`）。 |
| **`gemini-web`** | `mcp/gemini-web-mcp.mjs`（10 工具，支持降级 `gemini-desktop`） | `mcp/gemini-web-mcp.mjs`（10 工具，纯网页通道） | 跨平台网页优先 Gemini 静默操控（`host-first` 复用日常浏览器登录态 + `quiet-display` 回退）。 |
| **`gemini-desktop`** *(macOS 可选)* | `src/mac/GeminiDesktopMCP.swift` → `bin/gemini-desktop-mcp`（15 工具） | *Windows 自动跳过，零报错零干扰* | 原生 macOS `Gemini.app` 全能力静默 MCP + `NSMenu` 虚拟屏自动防置顶护盾。 |

```text
better-quiet-computer-use/
├── mcp_config.example.json            # 通用 macOS 与 Windows MCP 配置示例
├── plugin.json                        # 可选插件元数据清单（标准 MCP 客户端可直接忽略）
├── rules/AGENTS.md                    # 跨平台 Agent 静默操控铁律
├── skills/
│   ├── quiet-computer-use/SKILL.md    # macOS & Windows 跨平台技能指南
│   ├── gemini-web/SKILL.md            # 跨平台 Gemini 网页静默操控指南
│   └── gemini-desktop/SKILL.md        # [仅 macOS] 可选 Gemini Desktop 操控指南
├── src/
│   ├── mac/                           # [macOS] 零依赖 Swift/ObjC 原生模块
│   │   ├── QuietMac*.swift            # 原生 AX 桌面 MCP（23 工具：UI、perceive SoM、录制回放）
│   │   ├── QuietCursor.swift          # 穿透光标、可拖拽状态胶囊与双击 ESC 急停
│   │   ├── QuietPiP.swift             # ScreenCaptureKit 多窗实况画中画
│   │   ├── QuietVM.swift              # Apple Virtualization.framework 原生辅助器
│   │   ├── quietwin.swift             # 四层零置顶启动/重启护盾与虚拟屏守护
│   │   ├── vdisplay.m                 # 斜对角 CGVirtualDisplay 守护进程
│   │   └── GeminiDesktopMCP.swift     # [macOS 可选] 原生 Gemini.app 15 工具 MCP
│   └── win/                           # [Windows] 零依赖 C# 原生模块（内置 csc.exe 编译）
│       ├── Common/                    # PerMonitorV2 清单、Win32 P/Invoke、命名管道客户端
│       ├── WindowSandbox/             # -> bin/quietwin.exe（屏外沙盒启动、双边沿任务栏召回）
│       ├── DesktopMcp/                # -> bin/quiet-win.exe（23 工具：UIA、OCR、perceive SoM、录制回放）
│       └── Overlay/                   # -> bin/quiet-cursor.exe（穿透光标、胶囊、默认 auto 画中画）
├── mcp/
│   ├── platform.mjs                   # 跨平台 Chrome/Edge 解析、IPC/哨兵路径与 WebSocket
│   ├── host-browser-bridge.mjs        # 免扩展宿主机 Chrome/Edge/Brave/Safari 附着桥接
│   ├── quiet-display-mcp.mjs          # 虚拟屏 / 离屏沙盒与应用启停重启 MCP（8 工具）
│   ├── quiet-browser-mcp.mjs          # 可信 CDP、离屏宿主附着与 fast_run MCP（19 工具）
│   ├── fast-brain.mjs                 # 通用可插拔快速视觉模型执行器与分级安全门控
│   ├── quiet-vm-mcp.mjs               # 按需虚拟机 / Windows Sandbox / WSL2 强隔离 MCP（8 工具）
│   ├── gemini-web-mcp.mjs             # 跨平台网页优先 Gemini 静默控制 MCP（10 工具）
│   └── run-node.sh                    # [macOS] 高弹性 Node (>=18) 启动器
├── cli/
│   ├── quiet-cli / quiet-cli.cmd      # 跨平台统一命令行入口与 MCP 配置导出器
│   └── quiet-cli.mjs                  # CLI 核心实现（直接调用工具 / 一键导出各平台 MCP 配置）
├── sdk/
│   ├── python/                        # 零外部依赖 Python stdio MCP 客户端 SDK
│   └── ts/                            # 零外部依赖 TypeScript / ESM stdio MCP 客户端 SDK
└── scripts/
    ├── build.sh / install.sh          # [macOS] 编译与一键生成 mcp_config.json
    └── build.ps1 / install.ps1        # [Windows] 内置 csc.exe 编译与一键生成 mcp_config.json
```

---

## 快速安装与配置

克隆到任意目录运行安装脚本，即可生成标准 `mcp_config.json` 并接入任意支持 MCP 的 AI Agent 平台。

### macOS（Apple Silicon / macOS 15+）

```bash
git clone https://github.com/HeWhenJay/better-quiet-computer-use.git ~/better-quiet-computer-use
cd ~/better-quiet-computer-use
./scripts/install.sh
```

`install.sh` 会自动编译全部 macOS 原生二进制并生成 `mcp_config.json`；当检测到 `/Applications/Gemini.app`（或 `~/Applications/Gemini.app`）时自动启用 `gemini-desktop`（亦可通过 `--with-gemini-desktop` / `--without-gemini-desktop` 手动指定）。

在 macOS **系统设置 → 隐私与安全性** 中为你的 MCP 宿主应用或终端（如 终端、iTerm2、Cursor、Claude 等）授予 **辅助功能** 与 **录屏与系统录音** 权限，随后运行 `./bin/quiet-mac --selftest` 验证。

### Windows 10 / 11

```powershell
git clone https://github.com/HeWhenJay/better-quiet-computer-use.git "$HOME\better-quiet-computer-use"
cd "$HOME\better-quiet-computer-use"
powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1
```

`install.ps1` 自动调用系统自带 `csc.exe` 零警告编译 `bin\quietwin.exe`、`bin\quiet-win.exe` 与无黑框 GUI 守护进程 `bin\quiet-cursor.exe`，并生成 `mcp_config.json`（自动注册 `quiet-win`、`quiet-display`、`quiet-browser`、`quiet-vm`、`gemini-web`；同时可使用 `cli\quiet-cli.cmd` 或零依赖 Python/TS SDK 直接调用）。可随时运行自检：

```powershell
.\bin\quiet-win.exe --selftest
```

### 接入任意支持 MCP 的 Agent 平台

所有服务均基于标准 **MCP（`JSON-RPC 2.0 over stdio`）**，不绑定任何单一 Agent 客户端：

- **标准 JSON MCP 宿主**（Claude Code、Cursor、Windsurf、Cline、Cherry Studio、PiAgent 等）：
  直接合并安装脚本生成的 `mcp_config.json` 中的 `mcpServers`，或用统一 CLI 一键打印配置：
  ```bash
  ./cli/quiet-cli export-config --target mcp          # macOS
  .\cli\quiet-cli.cmd export-config --target mcp      # Windows
  ```
- **Codex（`~/.codex/config.toml`）**：
  ```bash
  ./cli/quiet-cli export-config --target codex        # macOS（输出 TOML 格式）
  .\cli\quiet-cli.cmd export-config --target codex    # Windows（输出 TOML 格式）
  ```
- **独立 CLI / SDK 调用（不依赖任何 MCP 宿主）**：
  可直接在自动化脚本或工作流中使用 `./cli/quiet-cli`（`.\cli\quiet-cli.cmd`）、`sdk/python` 或 `sdk/ts`。

<details>
<summary><strong>可选：支持 <code>plugin.json</code> 自动发现的整包插件安装</strong></summary>

若你使用的 Agent 宿主支持自动识别包含 `plugin.json`、`skills/`、`rules/AGENTS.md` 与 `mcp_config.json` 的整包插件目录（例如 Antigravity 的 `~/.gemini/config/plugins/quiet-computer-use`），直接克隆到对应插件目录并运行上述安装脚本即可整包启用；其他标准 MCP 宿主会自动忽略 `plugin.json`，零侵入零影响。

</details>

---

## MCP 工具清单

### `quiet-mac`（macOS，23 工具）/ `quiet-win`（Windows，23 工具）
- **基础控制与定位（16 工具）**：`info`、`apps`、`windows`、`tree`（支持 `depth` / `max_depth`）、`find`、`ocr_find`（支持 `match_index` 消歧）、`press`（支持 `@aN` / `@vN` 与 `capture_id` 校验）、`set`、`menu`（支持 `window`）、`scroll`（支持 `pages` / `amount` / `pixels` / `page_key`）、`drag`（支持 `@aN` / `@vN`）、`batch`（50 步 `$var` / `save_as` / `as`）、`shot`（支持 `scope: "window" | "desktop"` + `capture_id` + OCR）、`cursor`（含状态胶囊拖拽与 `reset_status_position`）、`pip`、`control`（含急停、敏感应用守卫与 `risk_status`/`confirm_risk` 高风险隔离门禁）。
- **Cua 对齐扩展（7 工具，双端全量对称）**：
  - `key(pid?, ref?, key?, hotkey?, modifiers?, text?, count?, hold_ms?)`：零抢焦后台按键/快捷键/Unicode 输入（macOS `postToPid` / Windows `PostMessageW`）。
  - `clipboard(action?, text?, image_path?, file_path?, auto_snapshot?, max_chars?)`：原子剪贴板读写与快照/恢复（支持文本、图片、文件）。
  - `hover(ref?, pid?, x?, y?, dwell_ms?, reveal_alternate_ui?)`：零鼠标抢占后台悬停（macOS 支持 `AXShowAlternateUI` / Windows `WM_MOUSEMOVE` + `WM_MOUSEHOVER`）。
  - `observe(pid, window?, limit?, depth?, include_screenshot?, include_ocr?)`：单次调用同步返回紧凑无障碍/UIA 树、静默截图（带 `capture_id`）及可选 OCR。
  - `perceive(scope?, pid?, window?, include_icons?, include_ax?, annotate?, max_regions?, backend?)`：零依赖本地视觉+图标区域感知，融合 OCR/控件/轮廓簇并输出 `@v1..@vN` Set-of-Mark 标注图，可直接 `press(ref: "@vN")`。
  - `record(action?, name?, session_id?, capture_screenshots?, ttl_days?, max_sessions?, max_total_mb?)` / `replay(session_id, dry_run?, speed?, stop_on_error?, target_pid?)`：默认关闭的可选轨迹录制与回放，内置密码/令牌自动脱敏（`[REDACTED]`）与 TTL/磁盘预算清理。

### `quiet-display`（8 工具）
- `quiet_status()` / `quiet_check()`：检查隔离区安全坐标、`browserKind`、浏览器 60fps 渲染健康度与暂停标记状态。
- `quiet_start(browser?, url?, size?, profile?)` / `quiet_stop()`：启动、切换（`"auto" | "chrome" | "edge"`）或关闭沙盒内常驻有头浏览器。
- `quiet_launch_app(app, args?, confine?, graceMs?)`：零置顶静默启动任意桌面应用并关入隔离区守护。
- `quiet_restart_app(target, confine?, args?, graceMs?)`：原子静默重启任意桌面应用，彻底杜绝重启跳到最顶层抢焦点。
- `quiet_confine_app(target)` / `quiet_release_app(target)`：将已运行应用关入隔离区或解除守护安全移回主屏。

### `quiet-browser`（19 工具）
- 沙盒与离屏宿主 CDP：`navigate`、`snapshot`、`click`、`type`、`press`、`scroll`（支持 `pages?` / `pixels?`）、`drag`、`screenshot`（支持 `full_page?`）、`batch`（支持 `if_exists` / `wait_text` / `find_click`）、`wait`、`eval`、`back`、`tabs`、`quit`。
- 免扩展宿主机日常浏览器附着（macOS Chrome/Safari/Edge/Brave & Windows Chrome/Edge/Brave）：`host_tabs`、`attach_host_browser`、`host_eval`。
- 可选通用快脑（OpenAI 兼容 / Gemini 含 Live / Anthropic / Ollama·LM Studio·MLX）：`fast_brain_config`、`fast_run`。

### `quiet-vm`（8 工具，跨平台按需强隔离）
- `vm_status`、`vm_assess_risk`、`vm_list`、`vm_create`、`vm_start`、`vm_stop`、`vm_exec`、`vm_destroy`（macOS 支持 `Virtualization.framework` / Lume；Windows 支持 WSL2 / Windows Sandbox `.wsb` / Hyper-V 探测与安全路由）。

### `gemini-web`（10 工具，跨平台网页优先）
- `gemini_web_status`、`gemini_web_open`、`gemini_web_new_chat`、`gemini_web_set_model`、`gemini_web_set_tool`、`gemini_web_send`、`gemini_web_read_reply`、`gemini_web_control`、`gemini_web_chats`、`gemini_web_upload`。

### `gemini-desktop`（macOS 可选，15 工具）
- `gemini_status`、`gemini_launch`、`gemini_new_chat`、`gemini_set_mode`、`gemini_set_model`、`gemini_set_tool`、`gemini_attach`、`gemini_screen_share`、`gemini_send`、`gemini_read_reply`、`gemini_control_generation`、`gemini_chats`、`gemini_navigate`、`gemini_window_mode`、`gemini_menu`。

---

## 平台边界说明

- **macOS 权限要求**：需在系统设置中为宿主应用开启「辅助功能」与「录屏与系统录音」，已在 macOS 15.3（Apple Silicon `arm64`）完整实机验证。
- **Windows UIPI 权限隔离**：普通权限运行的 `quiet-win.exe`、`quietwin.exe` 与 `quiet-cursor.exe` 无法操控管理员提权窗口；当前台为管理员窗口时无法读取被动双击 `ESC`，可通过状态胶囊 **`立即急停`** 或 `control(action: "abort")` 触发急停。
- **Windows 硬件加速窗口截图与拖拽**：`PrintWindow` 对 GDI 与 WPF 窗口可直接后台捕获，遇到全黑 DirectComposition 表面时 `shot` 与画中画会明确提示（网页操作与截图请使用 `quiet-browser` 的 `screenshot`）；后台 `PostMessageW` 拖拽适用于不依赖全局 `SetCapture` 校验的自绘画布。

## 贡献者与协作规范

<table>
  <tr>
    <td align="center" width="220">
      <a href="https://github.com/HeWhenJay">
        <img src="https://github.com/HeWhenJay.png?size=80" width="80" height="80" alt="HeWhenJay" /><br />
        <sub><b>@HeWhenJay</b></sub>
      </a><br />
      <sub>项目作者与维护者</sub>
    </td>
    <td align="center" width="380">
      <a href="https://github.com/sheng143998">
        <img src="https://github.com/sheng143998.png?size=80" width="80" height="80" alt="sheng143998" /><br />
        <sub><b>@sheng143998</b></sub>
      </a><br />
      <sub>核心贡献者 · PR #1 贡献零依赖 Windows 10/11 <code>quiet-win</code>、<code>quiet-cursor</code>、<code>quietwin</code> 离屏沙盒与跨平台 MCP 底座</sub>
    </td>
  </tr>
</table>

<p>
  <a href="https://github.com/HeWhenJay/better-quiet-computer-use/graphs/contributors">
    <img src="https://contrib.rocks/image?repo=HeWhenJay/better-quiet-computer-use" alt="Contributors" />
  </a>
</p>

### 协作与 PR 规范

- **分支保护：** `main` 分支已启用保护，所有外部改动均须通过 Pull Request 提交。
- **双平台 CI 门禁：** 每个 PR 均须自动通过 **macOS + Windows** 原生编译构建、Node 语法检查与 **LF** 换行符校验。
- **代码审阅：** 所有 PR 均须经由 `CODEOWNERS` 审阅通过后方可合并。

---

## 开源协议

[MIT](./LICENSE)
