---
name: quiet-computer-use
description: Zero-intrusion silent macOS Computer Use and virtual-display GUI/browser automation. Use whenever operating native macOS desktop apps, menus, windows, Vision OCR screenshots, or running background headful Chrome/GUI apps without stealing focus, mouse cursor, or keyboard input.
---

# Quiet Computer Use（零打扰 macOS 桌面与虚拟屏控制指南）

本技能驱动 `quiet-computer-use` 插件内置的三个 MCP 服务，实现**100% 静默**的 Computer Use：不抢焦点、不弹窗口、不动物理鼠标、不占键盘通道。

## 一、三大 MCP 服务分工

### 1. `quiet-mac`（原生 macOS 无障碍静默控制）
基于编译好的原生二进制 `bin/quiet-mac`，直接通过 `AXUIElement` 原地操控任意后台窗口：
- `info(prompt?)`：检查辅助功能（Accessibility）授权状态。若返回 `NOT granted`，可传 `prompt: true` 触发系统授权弹窗，提醒用户为 **Antigravity** 勾选「辅助功能」（若需 `shot` 截图则勾选「屏幕录制」）。
- `apps()`：列出当前运行的 App、`pid`、`bundleId`、是否隐藏及当前最前应用（绝不激活任何应用）。
- `windows(pid)`：列出目标 `pid` 的窗口索引、`wid`、坐标与尺寸（兼容虚拟屏窗口）。
- `tree(pid, window?, limit?, depth?, query?, role?, bounds?)`：导出目标窗口紧凑无障碍树并分配 `@a1, @a2...` 引用；支持 `query`/`role` 过滤与 Electron/Chromium 树自动静默解锁。
- `find(pid, window?, query?, role?, actionable?, visible_only?, limit?, max_nodes?, depth?, reset_refs?)`：免整树扫描，按「视口内可见 > `[offscreen]`、`[exact]` > `[prefix]` > 子串」多级排序定位 `@aN` 控件。
- `batch(pid?, window?, steps, stop_on_error?, step_delay_ms?)`：单次调用串联多步操作（含 `press`/`set`/`scroll`/`drag`/`menu`/`find`/`ocr_find`/`shot`），顶层 `pid`/`window` 自动继承给所有步骤；支持 `$var` 动态绑定、连续滚动自动留渲染间隔与每步急停检查。
- `ocr_find(pid, window?, query?, resolve_ax?, highlight?, limit?)`：面向自绘/Electron/WebView 控件，标点/空白容错 Vision OCR 定位并静默反查 `@aN`（0 命中时返回视口识别样本预览）。
- `press(ref?, pid?, window?, x?, y?, coord_space?, action?, button?, click_count?, auto_fallback?, fallback_click?, expect?)`：对 `@aN` 自动处理离屏 `AXScrollToVisible` + 语义 `AXPress`/`AXSelected`/子父回退，失败时自动降级到后台窗口定向 `postToPid` 静默点击（解决 Qt/WPS/Electron 偶发点不动）；亦支持直接传 `(pid, x, y)`、双击（`click_count:2`）、右键（`button:"right"`）与 `action:"click"` 强制坐标点（已封禁 `AXRaise`）。
- `set(ref, text, auto_fallback?, expect?, strict_verify?)`：写入 `AXValue` 并阶梯异步轮询回读（兼容 React/WebView 异步提交，消除假阴性），支持 `expect` 校验与内嵌输入框回退。
- `menu(pid, click_path?)`：不传 `click_path` 时列出目标 App 顶部菜单栏完整路径；传入如 `"File > Save"` 或 `"文件 > 导出…"` 时直接在后台触发菜单命令，无需前置窗口或发送快捷键！
- `scroll(ref?, pid?, window?, direction?, pages?, pixels?, to?, axis?, mode?, x?, y?, coord_space?)`：**后台静默鼠标滚轮与翻页主力工具**！在 WPS Office 文档/PDF/自绘视图中**无需 `AXScrollBar` 引用**，直接传 `pid` + `direction: "down"|"up"` + `pages: 1`（可选 `x`/`y` 指定正文区中心）即可顺滑滚轮翻页，严格单页切换可传 `mode: "page_key"`；亦兼容 `ref` + `to`(0..1) 与 `direction: "visible"`（`AXScrollToVisible`）。
- `drag(pid?, window?, from_ref?, to_ref?, from_x?, from_y?, to_x?, to_y?, dx?, dy?, coord_space?, button?, hold_ms?, duration_ms?, steps?)`：**后台静默左键按住拖拽**（0 焦点抢占、物理鼠标 0 移动），适用于拖动滑块/滚动条滑块（`from_ref` + `dx`/`dy`）、画布平移、框选文本或元素拖拽（`from_ref` + `to_ref` 或窗口局部坐标）。
- `shot(pid, window?, path?, ocr?, ocr_boxes?)`：按 `windowId` 静默截取单个后台/虚拟屏窗口（`screencapture -x -o -l <wid>`）。支持 `ocr: true` 返回纯文本，或 `ocr_boxes: true` 返回带屏幕坐标的 OCR 框。
- `cursor(action?, color?, show_label?, show_trail?, show_box?, show_status?, esc_abort?, layer_mode?, idle_timeout?)`：控制原生专属 AI 视觉光标与顶部状态胶囊（`quiet-cursor`），默认 `layer_mode: "window"`（目标窗口夹层渲染 + 被遮挡自动隐藏，绝不浮在用户当前工作窗上；可选 `"visible_only"` / `"always_top"`），点击顶部状态胶囊主体（`↗`）可一键跳转到当前正在操作的窗口，点击胶囊 `画中画` 按钮可一键开关多窗画中画，右侧按钮及双击 `ESC` 支持急停。
- `control(action?, reason?, target?)`：查看安全控制状态、触发/恢复跨进程急停（`abort`/`resume`）、管理敏感应用保护白/黑名单（`allow_app`/`block_app`）。
- `pip(action?, mode?, layout?, size?, corner?, wid?, fps?, idle_timeout?, pinned?, auto_follow?)`：控制 Codex 风格多窗口实时画中画预览（基于原生 `ScreenCaptureKit` 零焦点抓取），支持 `focus`（聚焦单窗 + 底部多窗切换条）与 `grid`（2 列同屏多窗实况画廊）一键切换，自动汇聚 `quiet-mac`、`quiet-browser` 与 `quiet-display` 正在操控的所有后台及虚拟屏界面，并在缩略画面中实时叠加迷你 AI 光标与高亮框；点击画中画虚拟屏窗口主体、状态胶囊或在 Dock 点击虚拟屏应用时均会自动将窗口搬回主屏居中查看（暂停强拽），拉回后展示 `回虚拟屏` 与 `跳转 ↗` 按钮，亦支持 `bring_to_main` / `send_to_virtual` 一键往返（默认 `mode: "auto"`，可通过 `QUIET_PIP=auto|always|manual|off` 配置）。

### 2. `quiet-display`（右下对角防误入虚拟显示器 + 任意 App 静默沙盒）
通过 `CGVirtualDisplay` 创建一块物理屏幕不显示的 1920x1080 虚拟屏，并自动放置在所有物理屏幕**右下对角偏移 `(maxRightX + 120, maxBottomY + 120)`**（与物理屏无共享边，用户甩鼠标绝不会滑进虚拟屏！）：
- `quiet_status()` / `quiet_check()`：检查虚拟屏对角安全坐标、静默 Chrome 60fps 渲染健康度、受控原生 App 列表及最前窗口状态。
- `quiet_launch_app(app, args?, confine?)`：通过预挂载 `NSWorkspace.OpenConfiguration` + `AXObserver` 15ms 启动护盾零置顶启动任意 macOS 应用并压入虚拟屏（传 `confine: false` 可静默启动在当前前台窗之后），同时启动跨 PID `watchdisp --bundle` 守护。
- `quiet_restart_app(target, confine?, args?)`：原子零置顶静默重启任意应用（支持名称/PID/BundleID），预写三端防误召回租约、优雅退出旧 PID 并在护盾下静默重建，彻底杜绝重启跳到最上层抢焦点。
- `quiet_confine_app(target)`：将已运行的 App（传 `pid` 或名称）搬离用户主屏、关进虚拟屏并持续守护新弹窗。
- `quiet_release_app(target)`：解除守护并将窗口移回主屏。
- `quiet_start()` / `quiet_stop()`：启动或关闭虚拟屏上的常驻静默 headful Chrome。

### 3. `quiet-browser`（虚拟屏常驻静默 Chrome 页内控制）
自动连接 `quiet-display` 维护的虚拟屏 headful Chrome（`visibilityState = "visible"`，60fps 全速渲染，无 headless 指纹特征，主屏 0 像素打扰）：
- 标准工作流：`navigate` -> `snapshot`（拿 `@e1, @e2...`）-> `click`（可信 CDP 点击 + 5 点防遮挡） / `type` / `press` / `scroll`（容器感知可信 CDP `mouseWheel`，SPA 内嵌滚动面板直接生效） / `drag`（可信 CDP 平滑按住拖拽） / `eval` / `tabs` / `batch`。

## 二、典型使用范式

1. **后台读写原生应用（如备忘录、WPS、微信、访达等）**
   - 先调 `quiet-mac` 的 `apps` 找到 `pid` -> `windows` -> `find`/`tree` -> 对 `@aN` 调 `set` / `press` 或对 `pid` 调 `menu`。
   - **WPS Office / PDF / 长文档视觉翻页铁律**：严禁反复点击微小滚动条箭头！直接调 `scroll(pid, direction: "down", pages: 1)`（正文在多栏布局时传正文中心 `x`, `y`；PPT/PDF 严格按页跳转传 `mode: "page_key"`），再 `shot` 检查渲染效果。
   - **拖拽/滑块/选区/画布平移**：直接调 `drag`（支持 `from_ref` + `dx`/`dy`、`from_ref` + `to_ref` 或窗口坐标 `from_x`/`from_y` -> `to_x`/`to_y`），不要用多次点击模拟拖动。
   - 如果需要启动一个当前没开的应用且不想让用户看到窗口闪现：先调 `quiet-display` 的 `quiet_launch_app`，再用 `quiet-mac` 操作它。
2. **首次权限引导**
   - 若 `quiet-mac` 的 `info` 显示 `accessibility: NOT granted`，说明父进程 **Antigravity** 尚未在「系统设置 -> 隐私与安全性 -> 辅助功能」中被勾选。调用一次 `info(prompt: true)` 弹出系统指引，让用户点一下开关即可实时生效（无需重启）。
