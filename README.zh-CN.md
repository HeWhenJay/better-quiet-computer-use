# Better Quiet Computer Use（零打扰静默 macOS & Windows Computer Use 插件）

[English](./README.md) | **简体中文**

专为 **Antigravity** 及其他支持 MCP 的 AI Agent 打造的**零打扰、跨平台（macOS & Windows）静默桌面操控与屏外有头浏览器自动化插件**。

---

## 为什么做 Quiet Computer Use？

常见的桌面自动化工具通常会强行置顶窗口、抢走你的物理鼠标、往你正在打字的前台窗口乱塞键盘事件，或者把虚拟屏幕紧贴主屏右边缘导致鼠标一甩就滑进去丢失光标。

**Quiet Computer Use** 围绕「静默零打扰」设计，双平台共享同一套架构理念：

- **后台原地操控控件，不动物理键鼠**：
  - **macOS**：禁用 `activate`、`AXRaise` 与全局 `CGEventPost`，全部通过 `AXUIElement` 原地执行 `AXPress`、`AXValue` 写入回读、`AXMenuBar` 与 `AXScrollBar`。
  - **Windows**：禁用 `SetForegroundWindow`、`SetFocus` 与全局 `SendInput`，全部通过 `UIAutomation`（`CacheRequest` 批量树、`InvokePattern`、`ValuePattern` + `WM_SETTEXT` 双通道写入回读、`ScrollPattern`、`MenuBar`）原地完成。
- **物理鼠标零误入的隐藏渲染沙盒**：
  - **macOS**：通过 `CGVirtualDisplay` 创建 1920×1080 虚拟屏，置于物理屏右下斜对角 `(maxRightX + 120, maxBottomY + 120)`，与物理屏零共享边。
  - **Windows**：免安装任何驱动与管理员提权，默认启用「屏外安全坐标沙盒」（置于所有显示器虚拟桌面包围盒右下角外侧并做 `< 28000` 上限钳制兼容 `int16` 老应用；物理鼠标受限于虚拟桌面矩形无法滑入；若系统已装包围盒外虚拟显示器则自动复用）。
- **60fps 常驻有头浏览器与任意 GUI 隔离**：
  - 支持无焦点启动任意桌面应用或常驻有头 Chrome / Edge（macOS 走 `open -g -j`；Windows 走 `SW_SHOWNOACTIVATE` + 启动前后顶层 `HWND` 快照差分，兼容单实例浏览器与 `ApplicationFrameHost` 应用），配合 `SWP_NOSENDCHANGING | SWP_ASYNCWINDOWPOS` 与 0.5 秒轻量守护保持 `visibilityState = "visible"` 与 60fps 渲染（Windows 下 `SW_SHOWNOACTIVATE` 覆盖首次 `ShowWindow` 使常规应用不抢焦点；若个别应用内部显式调用 `SetForegroundWindow`，`frontmostUnchanged` 字段会如实反映）。
- **静音单窗截屏 + 系统本地离线 OCR**：
  - **macOS**：`screencapture -x -o -l <wid>` 静音抓单窗 + Apple Vision 离线中英文识别。
  - **Windows**：`PrintWindow(PW_RENDERFULLCONTENT)` 抓取 GDI/WPF 后台单窗（内置 DirectComposition 全黑表面采样检测）+ 专用 MTA 线程运行 `Windows.Media.Ocr` 离线识别，节省视觉 Token。
- **零外部第三方依赖**：
  - macOS 使用 Xcode Command Line Tools（`swiftc` + `clang`）直接编译；Windows 直接调用系统内置 `.NET Framework 4.x` `csc.exe` 编译（嵌入 `PerMonitorV2` 高分屏清单），Node.js（>= 18）层无需执行 `npm install`。

---

## 架构与三大 MCP 服务

| MCP 服务 | macOS 实现 | Windows 实现 | 核心职责 |
| :--- | :--- | :--- | :--- |
| **`quiet-mac` / `quiet-win`** | `src/QuietMac.swift` → `bin/quiet-mac` | `src/win/DesktopMcp/*.cs` → `bin/quiet-win.exe` | 原生无障碍树查看（`tree` / `find`）、原地点击（`press`）、文本写入回读（`set`）、后台菜单（`menu`）、静默滚动（`scroll`）、单窗截图与本地离线 OCR（`shot`）。 |
| **`quiet-display`** | `mcp/quiet-display-mcp.mjs` + `src/vdisplay.m` + `src/quietwin.swift` | `mcp/quiet-display-mcp.mjs` + `src/win/WindowSandbox/*.cs`（`bin/quietwin.exe`） | 管理斜对角虚拟屏（macOS）或屏外安全坐标沙盒（Windows），负责常驻有头 Chrome/Edge 及任意桌面 GUI 应用的静默启动、关押守护与释放。 |
| **`quiet-browser`** | `mcp/quiet-browser-mcp.mjs` | `mcp/quiet-browser-mcp.mjs` | 零依赖 Chrome DevTools Protocol (CDP) MCP 服务，自动挂载隔离区内的常驻有头 Chrome / Edge，提供紧凑 DOM 快照与 `@eN` 交互。 |

### 目录结构

```text
better-quiet-computer-use/
├── plugin.json                 # Antigravity 插件清单
├── mcp_config.example.json     # macOS 与 Windows MCP 配置示例
├── rules/AGENTS.md             # Agent 静默操控铁律
├── skills/quiet-computer-use/  # Agent 技能使用指南 (SKILL.md)
├── src/
│   ├── QuietMac.swift          # [macOS] 原生无障碍 + Vision OCR MCP 服务
│   ├── quietwin.swift          # [macOS] 窗口/屏幕探测与隔离守护 CLI
│   ├── vdisplay.m              # [macOS] 斜对角 CGVirtualDisplay 守护进程
│   └── win/                    # [Windows] 零依赖 C# 原生模块（内置 csc.exe 编译）
│       ├── Common/             # PerMonitorV2 清单、UTF-8 流与 Win32 P/Invoke
│       ├── WindowSandbox/      # 编译为 bin/quietwin.exe（快照差分启动、端口查 PID、屏外关押）
│       └── DesktopMcp/         # 编译为 bin/quiet-win.exe（UIA 树、双通道输入、截图与 MTA OCR）
├── mcp/
│   ├── platform.mjs            # 跨平台浏览器探测与进程树管理工具
│   ├── quiet-display-mcp.mjs   # 虚拟屏 / 屏外沙盒与 App 静默隔离 MCP 服务
│   ├── quiet-browser-mcp.mjs   # 零依赖 CDP 静默浏览器 MCP 服务
│   └── run-node.sh             # [macOS] 自适应 Node.js (>=18) 启动包装脚本
└── scripts/
    ├── build.sh / install.sh   # [macOS] 原生编译与一键生成配置脚本
    └── build.ps1 / install.ps1 # [Windows] 内置 csc.exe 编译与一键生成配置脚本
```

---

## 环境要求

### Windows 10 / 11
- **Windows 10 / 11**（直接使用系统预装的 `.NET Framework 4.x` `csc.exe` 与 WinRT OCR 组件，无需安装 Visual Studio 或 `.NET SDK`）
- **Node.js >= 18**（用于运行 `quiet-display` 与 `quiet-browser`）
- **Google Chrome 或 Microsoft Edge**（使用 `quiet-browser` 与 `quiet_start` 时自动探测）

### macOS
- **macOS**（需安装 Xcode Command Line Tools 提供 `swiftc` 与 `clang`）
- **Node.js >= 18**
- **Google Chrome**（可选）

---

## 快速安装与配置

### Windows 安装

```powershell
git clone https://github.com/sheng143998/better-quiet-computer-use.git "$HOME\.gemini\config\plugins\quiet-computer-use"
cd "$HOME\.gemini\config\plugins\quiet-computer-use"
powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1
```

执行 `install.ps1` 会自动完成：
1. 调用系统自带 `csc.exe` 编译 `bin\quietwin.exe` 与 `bin\quiet-win.exe`（内置 `PerMonitorV2` 高分屏感知）；
2. 解析本机 `node.exe`（>= 18）绝对路径并生成无 BOM UTF-8 的 `mcp_config.json`。

可通过以下命令自检 UIAutomation 与本地 OCR 语言状态：

```powershell
.\bin\quiet-win.exe --selftest
```

### macOS 安装

```bash
git clone https://github.com/sheng143998/better-quiet-computer-use.git ~/.gemini/config/plugins/quiet-computer-use
cd ~/.gemini/config/plugins/quiet-computer-use
./scripts/install.sh
```

在 macOS 上请前往 **系统设置 → 隐私与安全性** 为宿主应用（如 `Antigravity.app` 或终端）授予 **辅助功能（Accessibility）** 与 **录屏与系统录音（Screen Recording）** 权限，随后运行 `./bin/quiet-mac --selftest` 验证。

### 接入其他 MCP 客户端（Cursor / Claude Desktop / Claude Code / Codex CLI）

运行对应系统的安装脚本后，打开生成的本地 `mcp_config.json`（或参考 `mcp_config.example.json`），将 `mcpServers` 条目复制到你的 MCP 客户端配置中即可。

---

## MCP 工具清单

### `quiet-mac`（macOS）/ `quiet-win`（Windows）
- `info(prompt?)`：检查运行环境、权限状态与本地离线 OCR 语言包。
- `apps()`：列出正在运行的桌面应用（`pid`、程序标识、前台状态）。
- `windows(pid)`：列出指定应用的所有窗口（索引、`wid`、标题、坐标、尺寸；Windows 含 `cloaked` 状态）。
- `tree(pid, window?, limit?, depth?)`：导出目标窗口紧凑无障碍树并分配 `@aN` 引用（Windows 支持直接将 `wid` `HWND` 传入 `window` 以保持稳定定位）。
- `find(pid, window?, query, role?, limit?)`（`quiet-win`）：按可见优先、精确匹配优先在复杂窗口中快速检索控件 `@aN`。
- `press(ref, action?)`：后台原地触发控件动作（已封禁置顶与聚焦操作）。
- `set(ref, text)`：原地写入文本（macOS `AXValue`；Windows `ValuePattern` + `WM_SETTEXT` 兜底）并自动回读校验。
- `menu(pid, click_path?)`：列出或直接在后台触发应用顶部菜单项（如 `"文件 > 保存"`）。
- `scroll(ref, to?, direction?)`：静默调整滚动位置或滚动目标元素至可见区，不产生鼠标滚轮事件。
- `shot(pid, window?, path?, ocr?)`：按窗口标识静音抓取单窗，设 `ocr: true` 直接返回系统本地离线 OCR 识别文本。

### `quiet-display`
- `quiet_status()` / `quiet_check()`：检查虚拟屏或屏外沙盒安全坐标、静默浏览器 60fps 渲染帧率、受控原生 App 列表及前台应用状态。
- `quiet_start(url?, size?, profile?)` / `quiet_stop()`：启动或关闭隔离区内的常驻静默有头 Chrome / Edge。
- `quiet_launch_app(app, args?)`：无焦点启动任意桌面 GUI 应用并立即关入隔离区持续守护。
- `quiet_confine_app(target)` / `quiet_release_app(target)`：将已运行应用搬入隔离区守护，或解除守护移回主屏。

### `quiet-browser`
- `navigate`、`snapshot`、`click`、`type`、`press`、`scroll`、`wait`、`eval`、`back`、`tabs`、`quit`。

---

## 平台边界说明

- **Windows UIPI 权限隔离**：以普通用户权限运行的 `quiet-win.exe` / `quietwin.exe` 无法移动或注入以管理员（Elevated）身份运行的窗口，遇到此类窗口工具会返回明确的权限级别提示。
- **Windows DirectComposition 窗口截图**：`PrintWindow` 对 GDI 与 WPF 窗口可直接后台捕获；部分采用 DirectComposition 渲染的窗口（如浏览器或 WinUI3 应用）在屏外可能返回全黑表面，`shot` 会自动采样拦截并给出提示（浏览网页内容请直接使用 `quiet-browser` 的 `snapshot`）。
- **macOS 私有类说明**：`src/vdisplay.m` 通过 Objective-C 运行时调用 `CGVirtualDisplay*` 私有接口，macOS 大版本升级可能改变其行为。

## 开源协议

[MIT](./LICENSE)
