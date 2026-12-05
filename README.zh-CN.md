# Better Quiet Computer Use（零打扰静默 macOS Computer Use 插件）

[English](./README.md) | **简体中文**

专为 **Antigravity** 及其他支持 MCP 的 AI Agent 打造的**零打扰、100% 静默 macOS 桌面操控与虚拟屏浏览器自动化插件**。

> [!IMPORTANT]
> **平台实测说明**：本项目**仅在 macOS 上实测过**（实测环境：macOS 15.3 / Apple Silicon `arm64`）。底层直接依赖 macOS 原生框架（`AXUIElement`、`CGVirtualDisplay`、`CoreGraphics`、`AppKit`、`ScreenCaptureKit`、`Vision`），**未在 Windows、Linux 或 Intel Mac 上测试**，亦不保证非 macOS 环境的兼容性。

---

## 实机演示（macOS 15.3 真实录屏）

全程在 **macOS 15.3（Apple Silicon）** 上一镜到底实机录制：调用真实 `bin/quiet-mac` MCP 工具操控后台及虚拟屏窗口，实时联动 `quiet-cursor` 原生 AI 光标、顶部状态胶囊与 Codex 风格 `ScreenCaptureKit` 多窗画中画 —— **0 次抢焦点、物理鼠标 0 像素移动**：

![Better Quiet Computer Use 实机演示](./assets/demo.gif)

> **演示环节一览（一镜到底实录 · [查看 1080p 高清原片 MP4](./assets/demo.mp4)）：**
> 1. **00:00–00:05 · 零焦点抢占 + 后台静默写入与点击**：前台工作区完全不受打扰（实时遥测 `AI Focus Stolen: 0`、`AI Physical Mouse Hijack: 0 px`），后台静默完成 `AXValue` 写入校验与 `AXPress` 点击。
> 2. **00:05–00:10 · 后台静默鼠标滚轮翻页**：无需 `AXScrollBar` 引用，直接通过单通道连续像素滚轮 `scroll(pid, direction: "down")` 顺滑翻阅多页文档（适配 WPS / PDF / 自绘视图）。
> 3. **00:10–00:16 · 后台左键按住平滑拖拽**：通过 `drag()` 静默按住拖动后台滑块（`18% → 86%`）并将看板卡片跨列拖入 `Verified ✓`，主屏与画中画同步渲染粉色虚线拖拽轨迹。
> 4. **00:16–00:20 · Codex 风格多窗实况画中画（单窗 → 2 列网格）与静音截屏 OCR**：画中画一键切换双窗同屏实况网格，静音截屏的青色取景框与 AI 光标由 WindowServer 硬件夹层裁剪在前台工作窗之后，绝不浮在用户当前窗口之上。

---

## 为什么做 Quiet Computer Use？

常见的桌面自动化工具通常会强行置顶窗口、抢走你的物理鼠标、往你正在打字的前台窗口乱塞键盘事件，或者把虚拟显示器紧贴主屏右边缘导致鼠标一甩就“掉进黑洞”。

**Quiet Computer Use** 围绕“绝对零打扰”设计：

- **绝不抢焦点、绝不置顶窗口**：代码层彻底禁用 `NSRunningApplication.activate`、`AXRaise`、`kAXMainAttribute` 与前台 `open -a`。
- **绝不触碰物理鼠标与键盘**：严禁全局 HID `CGEventPost`、`cliclick` 或 AppleScript `keystroke`。原生控件首选 `AXUIElement` 原地操控（`AXPress`、`AXSelected`、`AXValue` 写入回读校验、`AXMenuBar`、`AXScrollBar`），并在需要时通过进程定向窗口级 `CGEvent.postToPid`（`kCGSEventWindowIDField` + `CGEventSetWindowLocation`）实现 Qt/WPS/Electron/画布的后台静默点击兜底、平滑左键按住拖拽（`drag`）与连续鼠标滚轮（`scroll`），全程 0 焦点抢占、物理光标 0 像素移动。
- **右下斜对角防鼠标误入虚拟显示器**：通过 `CGVirtualDisplay` 创建 1920×1080 虚拟屏，并自动摆放在所有物理屏幕右下斜对角偏移 `(maxRightX + 120, maxBottomY + 120)` 处——与物理屏幕**不共享任何水平或垂直边**，物理鼠标绝不会滑入虚拟屏。
- **任意原生 GUI 与 60fps 真实 Chrome 后台隔离（全局程序坞点击自动召回主屏）**：支持用 `open -g -j` 无焦点启动任意 macOS 应用或常驻 headful Chrome，并由智能守护进程 `quietwin watchdisp` 锁定在虚拟屏中；保持 `visibilityState = "visible"` 与真实 60fps 渲染，主屏 0 像素打扰。`vdisplay` 与 `quiet-cursor` 均内置全局程序坞（Dock）点击与应用激活召回守护：哪怕某个软件（如 UTM 虚拟机、Chrome 等）已被移入虚拟屏且很长时间未被 Agent 使用、没有 `watchdisp` 也不开画中画，只要你点击底部程序坞（Dock）图标、`Cmd+Tab` 切换，或点击画中画窗口主体，都会立刻暂停虚拟屏强拽并将窗口缩放居中拉回你的主屏；拉回后画中画保留 **`回虚拟屏`** 与 **`跳转 ↗`** 两个功能按钮。
- **静音单窗截屏 + 本地 Apple Vision OCR**：通过 `screencapture -x -o -l <wid>` 按窗口 ID 后台静音抓取单窗口（兼容虚拟屏窗口），支持开启 `ocr: true` 直接调用 macOS 本地 Vision 引擎提取中/英文文本，大幅节省视觉 Token。
- **专属 AI 视觉光标与行动轨迹覆层（`quiet-cursor`）**：内置零打扰原生透明覆层（`.nonactivatingPanel` + `ignoresMouseEvents = true`，100% 鼠标穿透、绝不抢焦点），在后台执行点击/输入/滚动/菜单/截屏时绘制独立 AI 光标、贝塞尔平滑轨迹拖尾、目标控件高亮框、点击波纹与操作标签，空闲后自动淡出且具备父进程退出看门狗，杜绝“幽灵光标”残留。
- **Codex 风格多窗口画中画（PiP）实况监视器（`QuietPiP`）**：基于 macOS 原生 `ScreenCaptureKit`（`SCScreenshotManager`，约 45ms 全内存零落盘抓取、零快门声、绝不抢焦点）的非激活悬浮画中画窗口，自动汇总展示 Agent 当前通过 `quiet-mac`、`quiet-browser`、`quiet-display` 正在操控的**全部界面**（涵盖被前台遮挡的后台窗口与虚拟屏窗口）。支持 **聚焦单窗（Focus）+ 底部多窗芯片切换条** 与 **多窗同屏网格（Grid，2 列实况画廊）** 一键切换，在缩略实况画面上实时叠加迷你 AI 光标/元素高亮框/点击波纹，支持自由拖拽、S/M/L 尺寸切换、图钉固定、一键跳转目标窗（`↗`）、急停以及与顶部状态胶囊的 `画中画` 按钮双向联动（环境变量 `QUIET_PIP=auto|always|manual|off`）。
- **悬浮状态胶囊、点击直达目标窗、跨进程急停与敏感应用保护**：屏幕顶部非激活玻璃胶囊实时显示当前后台操作的应用与动作——点击胶囊主体（`↗`）可一键精确跳转到当前正在操作的窗口，点击 `画中画` 按钮可随时开关多窗实况预览，点击右侧按钮或全局被动**双击 `ESC`** 可通过共享哨兵瞬间阻断 `quiet-mac` 与 `quiet-browser`；默认拦截钥匙串访问、Apple 密码、1Password、Bitwarden 等敏感凭证应用。
- **多步执行效率大幅优化（`find` + `batch`）**：无需每次导出整棵大树，可直接用 `find` 按关键词/角色秒级定位控件；支持 `batch` 单次往返串联最多 50 步操作（含 `find` 绑定 `$var` 动态引用、`ocr_find`、`assert` 校验与可中断 `wait`），每步前均实时检查急停状态。
- **自绘 / Electron / WebView 控件静默兼容**：对 Electron / Chromium / Qt 等应用自动静默解锁 `AXManualAccessibility` / `AXEnhancedUserInterface`；提供 Vision OCR 坐标框定位并静默反查底层无障碍节点（`ocr_find` + `AXUIElementCopyElementAtPosition`）、虚拟列表 `AXScrollToVisible` 滚动，以及 `press` / `set` / `scroll` 的智能子/父节点静默回退——全程仍严格遵守零焦点抢占、零 `CGEventPost` 铁律。
- **零外部第三方依赖**：纯原生 Swift / Objective-C 编译二进制 + 零依赖 Node.js（>= 18）MCP 服务，无需 `npm install`。

---

## 架构与四大 MCP 服务

本插件在 `feat/gemini-desktop` 专属分支中内置四个协同工作的 MCP 服务：

| MCP 服务 | 实现源码 | 核心职责 |
| :--- | :--- | :--- |
| **`quiet-mac`** | `src/QuietMac.swift` → `bin/quiet-mac` | 基于 macOS 无障碍树的后台原生 App 操控：窗口枚举、紧凑 `@aN` 控件树、`AXPress` 点击与窗口级静默点击兜底、`AXValue` 写入校验、后台顶部菜单触发、后台鼠标滚轮（`scroll`）与平滑左键按住拖拽（`drag`）、静音截屏与本地 Vision OCR。 |
| **`quiet-display`** | `mcp/quiet-display-mcp.mjs` + `src/vdisplay.m` + `src/quietwin.swift` | 创建并维护斜对角防误入 `CGVirtualDisplay`，管理虚拟屏常驻静默 Chrome 以及任意 macOS GUI 应用的零置顶静默启动/原子重启（`quiet_launch_app`、`quiet_restart_app`）、跨 PID 续盯与释放。 |
| **`quiet-browser`** | `mcp/quiet-browser-mcp.mjs` | 零依赖 Chrome DevTools Protocol (CDP) MCP 服务，自动挂载虚拟屏上的常驻 headful Chrome，提供紧凑网页 DOM 快照、可信 CDP 点击/容器滚动/平滑拖拽与 `@eN` 交互操作。 |
| **`gemini-desktop`** | `src/GeminiDesktopMCP.swift` → `bin/gemini-desktop-mcp` | 原生 Google Gemini macOS 客户端（`com.google.GeminiMacOS`）全能力静默控制器（15 工具）：对话/任务模式、模型与思考强度（自动/Hydrogen/Neon/Carbon × 低/中/高）、云端电脑（远程浏览器）、Deep Research、Canvas、生图/生视频/音乐、屏幕共享、附件与文件夹接入、生成控制、带原子剪贴板快照还原的无损 Markdown 读取，以及内置 **`NSMenu` / 模态弹窗虚拟屏自动防置顶护盾**（主屏 0 帧置顶侵入）。 |

### 目录结构

```text
quiet-computer-use/
├── plugin.json                 # Antigravity 插件清单
├── mcp_config.example.json     # MCP 服务配置示例
├── rules/AGENTS.md             # Agent 静默操控与 Gemini 协作铁律
├── skills/
│   ├── quiet-computer-use/     # Quiet Computer Use 技能使用指南 (SKILL.md)
│   └── gemini-desktop/         # 原生 Gemini 桌面端全能力技能指南 (SKILL.md)
├── src/
│   ├── QuietMac.swift          # 原生无障碍 + Vision OCR MCP 服务源码
│   ├── QuietCursor.swift       # 零打扰专属 AI 光标、顶部状态胶囊与 IPC 守护进程源码
│   ├── QuietPiP.swift          # Codex 风格多窗口画中画（ScreenCaptureKit）实时预览模块源码
│   ├── quietwin.swift          # 毫秒级窗口/屏幕探测、零置顶启动/重启与隔离守护 CLI 源码
│   ├── GeminiDesktopMCP.swift  # 原生 Gemini 桌面端全功能静默 MCP 服务源码（15 工具 + 防置顶护盾）
│   └── vdisplay.m              # 斜对角防误入 CGVirtualDisplay 守护进程源码
├── mcp/
│   ├── quiet-display-mcp.mjs   # 虚拟屏与 App 静默隔离 MCP 服务
│   ├── quiet-browser-mcp.mjs   # 零依赖 CDP 静默浏览器 MCP 服务
│   └── run-node.sh             # 自适应 Node.js (>=18) 启动包装脚本
└── scripts/
    ├── build.sh                # 原生编译脚本（输出至 bin/）
    └── install.sh              # 一键编译并生成本机绝对路径 mcp_config.json
```

---

## 环境要求

- **macOS**（仅在 macOS 15.3 / Apple Silicon 实测通过；需安装 Xcode Command Line Tools 以提供 `swiftc` 与 `clang`）
- **Node.js >= 18**（用于运行 `quiet-display` 与 `quiet-browser`）
- **Google Chrome**（可选，使用 `quiet-browser` 和 `quiet_start` / `quiet_check` 时需要）

---

## 快速安装与配置

### 1. 作为 Antigravity 插件安装

```bash
git clone https://github.com/HeWhenJay/better-quiet-computer-use.git ~/.gemini/config/plugins/quiet-computer-use
cd ~/.gemini/config/plugins/quiet-computer-use
./scripts/install.sh
```

执行 `./scripts/install.sh` 会自动完成：
1. 原生编译 `bin/quiet-mac`、`bin/quietwin`、`bin/vdisplay`；
2. 根据当前目录路径自动生成 `mcp_config.json`。

### 2. 接入其他 MCP 客户端

如果你使用其他支持 MCP 的客户端（如 Cursor、Claude Desktop、Codex CLI 等）：

1. 将本仓库克隆到本地任意路径，执行 `./scripts/build.sh` 编译原生二进制；
2. 参考 `mcp_config.example.json` 将配置复制到客户端的 MCP 配置中，并将 `/ABSOLUTE/PATH/TO/quiet-computer-use` 替换为你的本地绝对路径。

### 3. 授予 macOS 系统权限

由于底层依赖 macOS 辅助功能与窗口截图能力，请在 **系统设置 → 隐私与安全性** 中为你的 **宿主应用**（如 `Antigravity.app`、终端或对应 MCP 客户端）开启以下权限：

1. **辅助功能（Accessibility）**：`quiet-mac` 与 `quietwin` 后台操控必需；
2. **录屏与系统录音（Screen & System Audio Recording）**：`quiet-mac` 的 `shot` 单窗截图与 Vision OCR 必需。

可通过命令行快速自检权限与环境：

```bash
./bin/quiet-mac --selftest
```

---

## MCP 工具清单

### `quiet-mac`
- `info(prompt?)`：检查辅助功能授权状态与当前二进制路径；传 `prompt: true` 可唤起系统授权引导。
- `apps()`：列出正在运行的常规 macOS 应用（`pid`、`bundleId`、隐藏/前台状态）。
- `windows(pid)`：列出指定应用的所有窗口（索引、`wid`、标题、坐标、尺寸，兼容虚拟屏窗口）。
- `tree(pid, window?, limit?, depth?, query?, role?, bounds?)`：导出目标窗口紧凑无障碍树并分配 `@aN` 引用（支持按 `query`/`role` 过滤、附带 `bounds` 坐标，以及自动解锁 Electron/Chromium 无障碍树）。
- `find(pid, window?, query?, role?, actionable?, visible_only?, limit?, max_nodes?, depth?, reset_refs?)`：免整树导出，按「视口内可见 > 离屏/折叠（`[offscreen]`）、精确（`[exact]`）> 前缀（`[prefix]`）> 子串」多级排序返回 `@aN` 引用、真实坐标与可用动作。
- `batch(pid?, window?, steps, stop_on_error?, step_delay_ms?)`：单次 MCP 调用顺序执行多步操作（支持 `press`、`set`、`scroll`、`drag`、`menu`、`wait`、`find` 绑定 `$var`、`find_and_press`、`find_and_set`、`ocr_find`、`assert`、`shot`），支持顶层传入 `pid`/`window` 自动继承，并在连续滚动或滚动接截屏间自动留出 140ms 渲染间隔。
- `ocr_find(pid, window?, query?, resolve_ax?, highlight?, limit?)`：通过静音窗口截屏 + 空白/标点容错 Apple Vision OCR 定位自绘/Electron/WebView 文字（0 命中时附带当前视口文本预览），并用 `AXUIElementCopyElementAtPosition` 静默反查 `@aN`。
- `press(ref?, pid?, window?, x?, y?, coord_space?, action?, button?, click_count?, auto_fallback?, fallback_click?, expect?)`：支持按 `@aN` 引用（离屏自动 `AXScrollToVisible`，依次尝试 `AXPress`/`AXSelected`/`AXConfirm`/子父节点，失败时自动静默 `postToPid` 后台坐标点击兜底）或直接按 `(pid, x, y)` 点击自绘/WPS/画布控件；支持双击/三击（`click_count`）、右键（`button: "right"`）与 `expect` 防误点校验（封禁 `AXRaise`）。
- `set(ref, text, auto_fallback?, expect?, strict_verify?)`：直接写入 `AXValue` 并采用阶梯异步轮询回读（消除 React/WebView 假阴性），支持 `expect` 校验与内嵌输入框/`AXSelectedText` 静默回退。
- `menu(pid, click_path?)`：列出或直接在后台触发应用顶部菜单项（如 `"文件 > 导出…"`）。
- `scroll(ref?, pid?, window?, direction?, pages?, pixels?, to?, axis?, mode?, x?, y?, coord_space?)`：支持后台静默连续像素滚轮（`mode: "auto"`/`"wheel"`/`"wheel_line"`）、WPS/PDF 严格按页翻页（`mode: "page_key"`）、`AXScrollBar` 位置设置（`to`/`mode: "ax"`）及 `AXScrollToVisible`（`direction: "visible"`）；在 WPS Office 文档画布、PDF 与自绘视图中无需 `AXScrollBar` 引用即可直接按 `pid + direction + pages` 顺滑翻页。
- `drag(pid?, window?, from_ref?, to_ref?, from_x?, from_y?, to_x?, to_y?, dx?, dy?, coord_space?, button?, hold_ms?, duration_ms?, steps?)`：零焦点、零物理鼠标移动的后台按住拖拽（平滑插值 + 共享 `mouseEventNumber` + 显式 `deltaX/Y` + 释放前防惯性停顿 + 滚动条滑块 `AXValue` 同步），支持 `@ref→@ref`、`@ref+(dx,dy)` 与窗口坐标模式。
- `shot(pid, window?, path?, ocr?, ocr_boxes?)`：按 `windowId` 静音抓取单窗口，支持返回纯文本 OCR（`ocr: true`）或带屏幕坐标框的 OCR（`ocr_boxes: true`）。
- `cursor(action?, color?, show_label?, show_trail?, show_box?, show_status?, esc_abort?, layer_mode?, idle_timeout?)`：查看、开关、隐藏、停止或配置专属 AI 光标与顶部状态胶囊；默认 `layer_mode: "window"` 将光标夹层在目标窗口正上方并在被前台窗口遮挡时自动隐藏（绝不浮现在当前工作窗之上），需要录屏演示时可切为 `"always_top"`（环境变量 `QUIET_CURSOR=0` 关闭桌面光标，`PI_BROWSER_CURSOR=0` 关闭浏览器页内光标）。
- `control(action?, reason?, target?)`：管理跨进程急停（`status` / `abort` / `resume`）与敏感应用保护白/黑名单（`allow_app` / `block_app` / `guard_on` / `guard_off`）。
- `pip(action?, mode?, layout?, size?, corner?, wid?, fps?, idle_timeout?, pinned?, auto_follow?)`：控制 Codex 风格多窗口实时画中画预览（`status` / `show` / `hide` / `toggle` / `grid` / `focus` / `pin` / `unpin` / `select` / `remove` / `clear` / `config`）；实时追踪并同屏呈现 Agent 正在操控的全部原生后台窗与虚拟屏窗口（支持 `QUIET_PIP=auto|always|manual|off`）。

### `quiet-display`
- `quiet_status()` / `quiet_check()`：检查虚拟屏斜对角安全坐标、静默 Chrome 60fps 渲染健康度、受控原生 App 列表及前台应用是否被干扰。
- `quiet_start(url?, size?, profile?)` / `quiet_stop()`：启动或关闭虚拟屏上的常驻静默 headful Chrome 与虚拟显示器。
- `quiet_launch_app(app, args?, confine?)`：基于预挂载 `NSWorkspace.OpenConfiguration` + `AXObserver` 启动护盾、框架首帧坐标参数与跨 PID `watchdisp --bundle` 守护，零置顶静默启动任意 macOS 应用至虚拟屏（传 `confine: false` 时静默启动在用户当前前台窗口之后）。
- `quiet_restart_app(target, confine?, args?)`：原子零置顶静默重启任意 macOS 应用——先跨三端（`quietwin`/`QuietCursor`/`vdisplay`）预写防误召回租约、优雅退出旧 PID、在 15ms 高频护盾下静默重建新进程并维持跨 PID 续盯（支持 200Hz `quietwin audit` 实机验收主屏 0 置顶入侵）。
- `quiet_confine_app(target)` / `quiet_release_app(target)`：将已运行应用搬入虚拟屏守护，或解除守护移回主屏。

### `quiet-browser`
- `navigate`、`snapshot`、`click`（可信 CDP 鼠标事件 + 5 点避遮挡探测 + 直接坐标/多击 + JS 兜底）、`type`、`press`、`scroll`（容器感知可信 CDP `mouseWheel` + 嵌套滚动容器兜底）、`drag`（平滑可信 CDP 左/右键按住拖拽）、`wait`、`eval`、`back`、`tabs`、`batch`、`quit`（窗口拉回主屏自动联动原生 AI 光标无重影 + 画中画同步 + 跨进程急停）。

---

## 注意事项

- `src/vdisplay.m` 通过 Objective-C 运行时调用 macOS 私有类 `CGVirtualDisplay*`，未来 macOS 大版本更新可能会导致私有接口行为变化。
- 再次提醒：**目前仅在 macOS 上实测过**，欢迎提交 Issue 或 PR 交流改进！

## 开源协议

[MIT](./LICENSE)
