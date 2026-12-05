# Better Quiet Computer Use（零打扰静默 macOS & Windows Computer Use 插件）

[English](./README.md) | **简体中文**

专为 **Antigravity** 及其他支持 MCP 的 AI Agent 打造的**零打扰、跨平台（macOS & Windows）静默桌面操控、非激活实况画中画（Windows）与屏外有头浏览器自动化插件**。

---

## 核心特性

- **后台原地操控控件，零物理键鼠抢占**：
  - **macOS**：禁用 `activate`、`AXRaise` 与全局 `CGEventPost`，通过 `AXUIElement` 原地操控控件。
  - **Windows**：禁用 `SetForegroundWindow`、`SetFocus` 与全局 `SendInput`，通过 `UIAutomation`（`InvokePattern`、`ValuePattern` + `WM_SETTEXT` 写入回读、`RangeValuePattern`、`ScrollPattern`、`MenuBar`）配合窗口级 `PostMessageW` 点击、滚轮与画布拖拽兜底。
- **穿透 AI 光标、可移动可隐藏状态胶囊与默认 `auto` 画中画（Windows `quiet-cursor.exe`）**：
  - 独立无黑框守护进程提供 100% 鼠标穿透的逐像素 Alpha 光标轨迹、可自由拖动记忆位置且支持一键 **`隐藏顶栏`** 与空闲自动收起的无焦点状态胶囊，以及默认 `mode = "auto"` 的多窗口实况画中画——当 Agent 操控后台被遮挡窗口或屏外沙盒窗口时，自动在屏幕右下角工作区弹出非激活小窗预览，鼠标悬停或固定时保持常驻，连续空闲 **35 秒** 自动收起。
- **鼠标零误入沙盒与点击任务栏自动召回**：
  - **macOS**：创建右下斜对角 `CGVirtualDisplay` 虚拟屏，与物理屏幕零公共边，物理鼠标绝不会误滑入。
  - **Windows**：免驱动启用虚拟桌面包围盒外的屏外安全坐标沙盒；`quietwin watchdisp` 通过前台激活与任务栏最小化双边沿检测，在用户点击任务栏图标或 `Alt+Tab` 切换时自动将窗口无闪烁居中拉回主屏并暂停强拽（方便扫码或过验证码），点击画中画 **`移回沙盒`** 即可恢复屏外隔离。
- **Chrome / Edge 一键切换与可信 CDP 交互**：
  - `quiet_start(browser: "auto" | "chrome" | "edge")` 支持在 Chrome 与 Edge 间平滑切换并自动隔离 Profile、抑制首次同步模态框、清理旧守护进程；`quiet-browser` 支持 5 点避遮挡可信 `click`、内层容器感知 `scroll`、缓动 `drag`、原生亮白 `screenshot`（含 `full_page`）与 50 步 `batch`。
- **跨进程急停与敏感应用保护**：
  - 支持 AI 近期活动 8 秒内被动双击 `ESC` 急停（Windows `quiet-cursor.exe`）、状态胶囊一键急停、`control(action: "abort" | "resume")`，并默认拦截密码与凭据管理器（`1password`、`bitwarden`、`keepass`、`keepassxc`、`lastpass`、`dashlane`、`credwiz`）。
- **静音单窗截图 + 本地离线 OCR 与坐标反查（`shot` + `ocr_find`）**：
  - 调用系统内置离线 OCR（macOS Vision / Windows WinRT `Windows.Media.Ocr`，Windows `PrintWindow` 带 1.5s 硬超时保护）提取后台窗口文字，Windows 额外支持输出物理坐标框（`ocr_boxes: true`）或反查 `@aN` 控件引用（`ocr_find`）。
- **零外部第三方依赖**：
  - macOS 直接使用 `swiftc` + `clang` 编译；Windows 直接调用系统预装 `.NET Framework 4.x` `csc.exe` 编译（内置 `PerMonitorV2` 清单），Node.js（>= 18）层零 `npm install`。

---

## 架构与目录结构

| 组件 | macOS 实现 | Windows 实现 | 核心职责 |
| :--- | :--- | :--- | :--- |
| **`quiet-mac` / `quiet-win`** | `src/QuietMac.swift` → `bin/quiet-mac`（9 个核心工具） | `src/win/DesktopMcp/*.cs` → `bin/quiet-win.exe`（16 个工具） | 原生桌面无障碍 / UIA MCP 服务。 |
| **`quiet-cursor`** | 预留 Unix Socket 事件通知兼容（`/tmp/quiet-cursor-<uid>.sock`） | `src/win/Overlay/*.cs` → `bin/quiet-cursor.exe` | 穿透 AI 光标覆层、可拖动可隐藏状态胶囊、被动双击 ESC 急停与默认 `auto` 右下角多窗画中画。 |
| **`quiet-display`** | `mcp/quiet-display-mcp.mjs` + `src/vdisplay.m` + `src/quietwin.swift` | `mcp/quiet-display-mcp.mjs` + `src/win/WindowSandbox/*.cs`（`bin/quietwin.exe`） | 斜对角虚拟屏 / 屏外沙盒管理、Chrome/Edge 切换、任意桌面应用静默隔离与任务栏点击自动召回。 |
| **`quiet-browser`** | `mcp/quiet-browser-mcp.mjs` | `mcp/quiet-browser-mcp.mjs` | 零依赖可信 CDP 浏览器 MCP（`click`、`scroll`、`drag`、`screenshot`、`batch`、页内光标与画中画同步）。 |

```text
better-quiet-computer-use/
├── plugin.json                 # Antigravity 插件清单
├── mcp_config.example.json     # macOS 与 Windows MCP 配置示例
├── rules/AGENTS.md             # Agent 静默操控铁律
├── skills/quiet-computer-use/  # Agent 技能使用指南 (SKILL.md)
├── src/
│   ├── QuietMac.swift          # [macOS] 原生 AX 桌面 MCP 服务
│   ├── quietwin.swift          # [macOS] 虚拟屏窗口迁移与守护工具
│   ├── vdisplay.m              # [macOS] 斜对角 CGVirtualDisplay 守护进程
│   └── win/                    # [Windows] 零依赖 C# 原生模块（内置 csc.exe 编译）
│       ├── Common/             # PerMonitorV2 清单、Win32 P/Invoke、原子哨兵与命名管道客户端
│       ├── WindowSandbox/      # -> bin/quietwin.exe（快照差分启动、双边沿任务栏召回、recall/park）
│       ├── DesktopMcp/         # -> bin/quiet-win.exe（16 工具：UIA、后台滚轮/拖拽、OCR 反查、batch、风控）
│       └── Overlay/            # -> bin/quiet-cursor.exe（穿透光标、可移动可隐藏顶栏、默认 auto 右下角画中画）
├── mcp/
│   ├── platform.mjs            # 跨平台 Chrome/Edge 解析、IPC/哨兵路径与内置模态框消除工具
│   ├── quiet-display-mcp.mjs   # 虚拟屏 / 屏外沙盒与浏览器切换 MCP 服务
│   └── quiet-browser-mcp.mjs   # 可信 CDP 交互、平滑拖拽、截图与批处理 MCP 服务
└── scripts/
    ├── build.sh / install.sh   # [macOS] 编译与一键配置脚本
    └── build.ps1 / install.ps1 # [Windows] 内置 csc.exe 编译三大二进制与一键配置脚本
```

---

## 快速安装与配置

### Windows 10 / 11

```powershell
git clone https://github.com/HeWhenJay/better-quiet-computer-use.git "$HOME\.gemini\config\plugins\quiet-computer-use"
cd "$HOME\.gemini\config\plugins\quiet-computer-use"
powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1
```

执行 `install.ps1` 会自动调用系统自带 `csc.exe` 零警告编译 `bin\quietwin.exe`、`bin\quiet-win.exe` 与无控制台 GUI 守护进程 `bin\quiet-cursor.exe`，并生成 `mcp_config.json`。可随时运行自检：

```powershell
.\bin\quiet-win.exe --selftest
```

### macOS

```bash
git clone https://github.com/HeWhenJay/better-quiet-computer-use.git ~/.gemini/config/plugins/quiet-computer-use
cd ~/.gemini/config/plugins/quiet-computer-use
./scripts/install.sh
```

在 macOS **系统设置 → 隐私与安全性** 中为宿主应用授予 **辅助功能** 与 **录屏与系统录音** 权限，随后运行 `./bin/quiet-mac --selftest` 验证。

---

## MCP 工具清单

### `quiet-mac`（macOS，9 个核心工具）/ `quiet-win`（Windows，16 个工具）
- **跨平台通用核心工具（`quiet-mac` & `quiet-win`）**：
  - `info(prompt?)`：检查运行环境、权限状态、本地离线 OCR 语言包与光标管道路径。
  - `apps()` / `windows(pid)`：列出运行中的桌面应用与窗口（索引、`wid`、坐标、尺寸；Windows 额外包含 `cloaked` 状态）。
  - `tree(pid, window?, limit?, depth?, interactive_only?)`：导出紧凑控件树并分配 `@aN` 引用（Windows 支持 `limit` 与 `interactive_only` 过滤）。
  - `press(ref?, pid?, window?, x?, y?, action?, button?, click_count?, fallback_click?, expect?)`：原地触发无障碍/UIA 动作（Windows 额外支持 `expect` 校验与后台窗口坐标点击兜底）。
  - `set(ref, text)`：原地写入文本（Windows 采用 `ValuePattern` + `WM_SETTEXT` 双通道并自动回读校验）。
  - `menu(pid, window?, click_path?)`：列出或后台触发顶部菜单命令。
  - `scroll(ref?, pid?, window?, direction?, amount?, axis?, pixels?, to?, mode?, x?, y?)`：静默滚动（`quiet-mac` 支持 `ref?`、`to?`、`direction?`；`quiet-win` 支持 `uia`、后台 `wheel` 的 `amount?`/`axis?`/`pixels?` 及 `page_key`）。
  - `shot(pid, window?, path?, ocr?, ocr_boxes?)`：静音单窗截图，传 `ocr: true` 直接返回本地离线 OCR 文本（Windows 传 `ocr_boxes: true` 返回每行物理屏幕坐标框）。
- **Windows 增强工具（`quiet-win`）**：
  - `find(pid, window?, query, role?, limit?)`：按可见优先、精确匹配优先检索控件 `@aN`。
  - `ocr_find(pid, window?, query, match_index?, resolve_ax?, highlight?, limit?)`：静默截图离线 OCR 检索文本物理屏幕坐标并反查 `@aN` 引用。
  - `drag(pid?, window?, from_ref?, to_ref?, from_x?, from_y?, to_x?, to_y?, dx?, dy?, steps?, duration_ms?)`：后台静默拖动滑块（优先 `RangeValuePattern`）或自绘画布。
  - `batch(pid?, window?, steps, stop_on_error?, step_delay_ms?)`：单次最多执行 50 步操作，支持 `$var` 动态绑定与每步前急停拦截。
  - `cursor(...)`：配置穿透 AI 光标与可拖动、可一键「隐藏顶栏」及空闲自动收起的状态胶囊（支持 `show_status`、`reset_status_position`）。
  - `pip(...)`：控制多窗口实况画中画（默认 `mode: "auto"`，操控后台或屏外窗口时右下角非激活弹出，空闲 35 秒自动收起；支持 `focus`/`grid`、`bring_to_main`/`send_to_virtual`）。
  - `control(action?, reason?, target?)`：管理跨进程急停（`abort`/`resume`）与敏感应用拦截规则。

### `quiet-display`
- `quiet_status()` / `quiet_check()`：检查沙盒坐标、`browserKind`、浏览器 60fps 渲染健康度与暂停标记状态。
- `quiet_start(browser?, url?, size?, profile?)` / `quiet_stop()`：启动、切换（`"auto" | "chrome" | "edge"`）或关闭沙盒内常驻有头浏览器。
- `quiet_launch_app(app, args?)` / `quiet_confine_app(target)` / `quiet_release_app(target)`：静默启动、关押守护或释放桌面应用。

### `quiet-browser`
- `navigate`、`snapshot`、`click`、`type`、`press`、`scroll`（支持 `pages?` / `pixels?`）、`drag`、`screenshot`（支持 `full_page?`）、`batch`、`wait`、`eval`、`back`、`tabs`、`quit`。

---

## 平台边界说明

- **Windows UIPI 权限隔离**：普通权限运行的 `quiet-win.exe`、`quietwin.exe` 与 `quiet-cursor.exe` 无法操控管理员提权窗口；当前台为管理员窗口时无法读取被动双击 `ESC`，可通过状态胶囊 **`立即急停`** 或 `control(action: "abort")` 触发急停。
- **Windows 硬件加速窗口截图与拖拽**：`PrintWindow` 对 GDI 与 WPF 窗口可直接后台捕获，遇到全黑 DirectComposition 表面时 `shot` 与画中画会明确提示（网页操作与截图请使用 `quiet-browser` 的 `screenshot`）；后台 `PostMessageW` 拖拽适用于不依赖全局 `SetCapture` 校验的自绘画布。

## 开源协议

[MIT](./LICENSE)
