---
name: quiet-computer-use
description: Zero-intrusion silent macOS & Windows Computer Use and invisible virtual-display / off-screen GUI & browser automation. Use whenever operating native desktop apps, menus, windows, local OCR screenshots, or running background headful Chrome/Edge/GUI apps without stealing focus, mouse cursor, or keyboard input.
---

# Quiet Computer Use（零打扰 macOS / Windows 桌面与沙盒控制指南）

本技能驱动 `quiet-computer-use` 插件内置的跨平台核心 MCP 服务（macOS 为 `quiet-mac` + `quiet-display` + `quiet-browser`；Windows 为 `quiet-win` + `quiet-display` + `quiet-browser`，均配备原生穿透 `quiet-cursor` 视觉光标与多窗画中画守护进程），实现 **100% 静默**的 Computer Use：不抢焦点、不弹控制台黑框、不动物理鼠标、不占全局键盘通道。

## 一、三大跨平台核心 MCP 服务分工

### 1. 原生桌面无障碍静默控制（macOS：`quiet-mac` / Windows：`quiet-win`）
基于零第三方依赖原生二进制（macOS `bin/quiet-mac` 与 Windows `bin/quiet-win.exe` **双端完全对称提供 16 个核心工具**）：
- `info(prompt?)`：检查运行环境、无障碍/UIA 权限、本地离线 OCR 语言与光标通道状态。macOS 未授权时传 `prompt: true` 触发系统引导；Windows 普通权限进程受 UIPI 限制无法操控管理员提权窗口。
- `apps()`：列出当前运行的桌面应用、`pid`、程序标识（macOS `bundleId` / Windows 进程名）及前台状态（绝不激活任何应用）。
- `windows(pid)`：列出目标 `pid` 的窗口索引、`wid`（macOS `CGWindowID` / Windows `HWND`）、坐标与尺寸（兼容虚拟屏/离屏沙盒，Windows 额外标注 `cloaked` 状态）。
- `tree(pid, window?, limit?, depth?, query?, role?, bounds?, interactive_only?)`：导出目标窗口紧凑无障碍/UIA 树并分配 `@a1, @a2...` 引用；macOS 自动静默解锁 Electron/Chromium 无障碍树，Windows 建议向 `window` 传入稳定的 `wid`（`HWND`）。
- `find(pid, window?, query?, role?, actionable?, visible_only?, limit?, max_nodes?, depth?, reset_refs?)`：免整树扫描，按「视口内可见优先、精确/前缀匹配优先」多级排序快速定位 `@aN` 控件。
- `ocr_find(pid, window?, query, match_index?, resolve_ax?, highlight?, limit?)`：面向终端、画布、Electron/WebView 与自绘界面，空白/标点容错本地离线 OCR（macOS Apple Vision / Windows WinRT `Windows.Media.Ocr`）定位并静默反查 `@aN`（支持 `match_index` 消歧，0 命中时附视口文本预览）。
- `press(ref?, pid?, window?, x?, y?, coord_space?, action?, button?, click_count?, auto_fallback?, fallback_click?, expect?)`：对 `@aN` 自动处理离屏滚入视口 + 语义原地点击，失败时自动降级到窗口级后台坐标点击（macOS `postToPid` / Windows `PostMessageW`），支持双击、右键与 `expect` 防误点校验（严禁置顶与抢焦点动作）。
- `set(ref, text, auto_fallback?, expect?, strict_verify?)`：原地写入控件值（macOS `AXValue` 异步退避回读 / Windows `ValuePattern` + `WM_SETTEXT` 兜底与回读校验），兼容 React/WebView 异步提交。
- `menu(pid, window?, click_path?)`：不传 `click_path` 时列出菜单栏完整路径；传入如 `"File > Save"` 或 `"文件 > 导出…"` 时直接在后台触发菜单命令，无需前置窗口或发全局快捷键。
- `scroll(ref?, pid?, window?, direction?, pages?, amount?, pixels?, to?, axis?, mode?, x?, y?, coord_space?)`：**后台静默鼠标滚轮与翻页主力工具**！在 WPS Office 文档/PDF/自绘视图中无需滚动条引用，直接传 `pid` + `direction: "down"|"up"` + `pages: 1`（或 `pixels`/`amount`）即可顺滑滚轮翻页，严格单页切换可传 `mode: "page_key"`；亦兼容无障碍/UIA 滚入视口与比例滚动。
- `drag(pid?, window?, from_ref?, to_ref?, from_x?, from_y?, to_x?, to_y?, dx?, dy?, coord_space?, button?, hold_ms?, duration_ms?, steps?)`：**后台静默左键按住拖拽**（0 焦点抢占、物理鼠标 0 移动），适用于滑块（Windows 优先 `RangeValuePattern`）、滚动条、画布平移、框选文本或元素拖拽（中途急停自动补发按键释放；网页拖拽请优先用 `quiet-browser`）。
- `batch(pid?, window?, steps, stop_on_error?, step_delay_ms?)`：单次调用顺序执行最多 50 步操作（顶层 `pid`/`window` 自动继承），支持 `find`/`ocr_find` 绑定 `$var` 引用供后续步骤复用，每步前实时检查急停哨兵。
- `shot(pid, window?, path?, ocr?, ocr_boxes?)`：静音按窗口句柄截取单个后台或沙盒窗口（macOS `screencapture -x -o -l <wid>` / Windows 1.5s 硬超时 `PrintWindow` + 全黑检测）。支持 `ocr: true` 返回纯文本，或 `ocr_boxes: true` 返回带坐标的 OCR 框。
- `cursor(action?, color?, show_label?, show_trail?, show_box?, show_status?, esc_abort?, layer_mode?, idle_timeout?, reset_status_position?)`：控制零打扰原生穿透 AI 光标与状态胶囊（`layer_mode: "window" | "always_top"`，默认目标窗口夹层渲染不遮挡用户当前窗；支持点击胶囊跳窗、拖拽记忆位置、一键隐藏顶栏、以及双击 `ESC` 急停）。
- `pip(action?, mode?, layout?, size?, corner?, wid?, fps?, idle_timeout?, pinned?, auto_follow?)`：控制 Codex 风格多窗口实时画中画预览（macOS `ScreenCaptureKit` / Windows 分层捕获），默认 `mode: "auto"`，支持 `focus`（单窗 + 底部切换条）与 `grid`（2 列画廊）切换，点击画中画虚拟屏窗口主体或任务栏/Dock 图标均可一键拉回主屏查看（暂停强拽），并支持 `bring_to_main` / `send_to_virtual` 一键往返。
- `control(action?, reason?, target?)`：查询安全状态、触发或解除跨进程全局急停（`abort` / `resume`，支持双击 `ESC` 急停）、管理密码管理器等敏感应用保护规则（`allow_app` / `block_app` / `guard_on` / `guard_off`）。

### 2. `quiet-display`（虚拟显示器 / 离屏安全沙盒 + 零置顶启动与原子重启，8 工具）
- **macOS**：创建位于物理屏幕右下对角偏移 `(maxRightX + 120, maxBottomY + 120)` 的 `CGVirtualDisplay`（无共享边，物理鼠标绝不会误入），配合 `quietwin` 四层零置顶启动/重启护盾与 Dock 点击自动召回。
- **Windows**：免驱动启用虚拟桌面包围盒外的「屏外安全坐标沙盒」，`quietwin.exe watchdisp` 通过前台激活与最小化双边沿检测支持用户点击任务栏或 `Alt+Tab` 自动拉回主屏暂停强拽。
- **全部 8 个工具**：
  - `quiet_status()` / `quiet_check()`：检查隔离区安全坐标、浏览器 `browserKind`、60fps `rAF` 渲染健康度、受控应用列表及前台完整性。
  - `quiet_start(browser?, url?, size?, profile?)` / `quiet_stop()`：启动或关闭沙盒内的常驻有头浏览器，支持 `browser: "auto" | "chrome" | "edge"` 一键切换（自动清理旧守护并隔离 `edge-profile`）。
  - `quiet_launch_app(app, args?, confine?, graceMs?)`：零闪屏、零置顶后台启动任意桌面应用并关入隔离区持续守护（macOS 支持 `confine: false` 静默启动在当前前台窗之后）。
  - `quiet_restart_app(target, confine?, args?, graceMs?)`：原子零置顶静默重启任意应用（支持名称 / PID / macOS BundleID / 可执行路径），先解析路径/优雅退出旧实例，再无焦点冷启动并重新挂载守护，彻底杜绝重启跳到最顶层抢焦点！
  - `quiet_confine_app(target)` / `quiet_release_app(target)`：将已运行应用关入隔离区（清除暂停标记），或解除守护安全移回主屏。

### 3. `quiet-browser`（沙盒常驻有头 Chrome / Edge 可信 CDP 控制，14 工具）
自动挂载 `quiet-display` 维护的有头 Chrome 或 Edge（`visibilityState = "visible"`，60fps 全速渲染，无 headless 指纹，自动压制 Edge 隐式登录弹窗，主屏 0 像素打扰）：
- 标准工作流：`navigate` -> `snapshot`（获取 `@e1, @e2...`）-> `click`（可信 CDP 点击 + 5 点防遮挡校验，支持坐标、左/中/右键与双击） / `type` / `press` / `scroll`（容器感知可信 CDP `mouseWheel`，SPA 内嵌面板直接生效） / `drag`（可信 CDP 缓动按住拖拽） / `screenshot`（原生 CDP `Page.captureScreenshot`，支持 `full_page`） / `batch`（最多 50 步串联与 `$var` 绑定） / `eval` / `back` / `tabs` / `wait` / `quit`。

## 二、典型使用范式

1. **后台读写原生应用（备忘录、WPS、微信、记事本、资源管理器/访达等）**
   - 先调 `apps` 找到 `pid` -> `windows` 拿稳定 `wid` -> `find` / `tree` / `ocr_find` -> 调 `set` / `press` / `menu` / `scroll` / `drag`，连续多步优先用 `batch` 串联。
   - **WPS Office / PDF / 长文档视觉翻页铁律**：严禁反复点击微小滚动条箭头！直接调 `scroll(pid, direction: "down", pages: 1)`（PPT/PDF 严格按页跳转传 `mode: "page_key"`），再 `shot` 检查渲染效果。
   - **启动或重启桌面应用**：必须调用 `quiet_launch_app` / `quiet_restart_app`，严禁手工 `kill` + 直接拉起导致窗口抢焦点置顶。
2. **后台运行浏览器**
   - 先调 `quiet_start`（可选 `browser: "chrome" | "edge" | "auto"`），再用 `quiet-browser` 操作页面；需要保存高保真整页视觉快照时直接调 `screenshot(full_page: true)`。
3. **首次权限引导（macOS）**
   - 若 `quiet-mac` 的 `info` 显示 `accessibility: NOT granted`，调用 `info(prompt: true)` 弹出系统指引，在「系统设置 -> 隐私与安全性 -> 辅助功能 / 屏幕录制」勾选宿主应用即可实时生效。
