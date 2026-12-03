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
- `tree(pid, window?, limit?, depth?)`：导出目标窗口的紧凑无障碍树，分配 `@a1, @a2...` 引用。
- `press(ref, action?)`：在后台直接触发控件动作（默认 `AXPress`，支持 `AXConfirm`、`AXIncrement` 等，已封禁 `AXRaise`）。
- `set(ref, text)`：直接向输入框写入 `AXValue` 并自动回读校验，零键盘事件泄露。
- `menu(pid, click_path?)`：不传 `click_path` 时列出目标 App 顶部菜单栏完整路径；传入如 `"File > Save"` 或 `"文件 > 导出…"` 时直接在后台触发菜单命令，无需前置窗口或发送快捷键！
- `scroll(ref, to?, direction?)`：直接修改后台滚动条 `AXValue`（`0.0`~`1.0` 或 `up`/`down`/`top`/`bottom`），不产生鼠标滚轮事件。
- `shot(pid, window?, path?, ocr?)`：按 `windowId` 静默截取单个后台/虚拟屏窗口（`screencapture -x -o -l <wid>`）。设 `ocr: true` 时直接用 macOS Vision 提取中文/英文文本返回，无需加载图片附件。
- `cursor(action?, color?, show_label?, show_trail?, show_box?, idle_timeout?)`：控制原生专属 AI 视觉光标覆层（`quiet-cursor`），支持 `status`/`on`/`off`/`hide`/`config`/`stop`；全程鼠标穿透、不抢焦点、空闲自动淡出。

### 2. `quiet-display`（右下对角防误入虚拟显示器 + 任意 App 静默沙盒）
通过 `CGVirtualDisplay` 创建一块物理屏幕不显示的 1920x1080 虚拟屏，并自动放置在所有物理屏幕**右下对角偏移 `(maxRightX + 120, maxBottomY + 120)`**（与物理屏无共享边，用户甩鼠标绝不会滑进虚拟屏！）：
- `quiet_status()` / `quiet_check()`：检查虚拟屏对角安全坐标、静默 Chrome 60fps 渲染健康度、受控原生 App 列表及最前窗口状态。
- `quiet_launch_app(app, args?)`：用 `open -g -j` 不抢焦点启动任意 macOS 应用（如 `"Notes"`、`"Safari"`），立即将其窗口压入虚拟屏并启动 0.5 秒守护进程 `quietwin watchdisp`。
- `quiet_confine_app(target)`：将已运行的 App（传 `pid` 或名称）搬离用户主屏、关进虚拟屏并持续守护新弹窗。
- `quiet_release_app(target)`：解除守护并将窗口移回主屏。
- `quiet_start()` / `quiet_stop()`：启动或关闭虚拟屏上的常驻静默 headful Chrome。

### 3. `quiet-browser`（虚拟屏常驻静默 Chrome 页内控制）
自动连接 `quiet-display` 维护的虚拟屏 headful Chrome（`visibilityState = "visible"`，60fps 全速渲染，无 headless 指纹特征，主屏 0 像素打扰）：
- 标准工作流：`navigate` -> `snapshot`（拿 `@e1, @e2...`）-> `click` / `type` / `press` / `scroll` / `eval` / `tabs`。

## 二、典型使用范式

1. **后台读写原生应用（如备忘录、WPS、微信、访达等）**
   - 先调 `quiet-mac` 的 `apps` 找到 `pid` -> `windows` -> `tree` -> 对 `@aN` 调 `set` / `press` 或对 `pid` 调 `menu`。
   - 如果需要启动一个当前没开的应用且不想让用户看到窗口闪现：先调 `quiet-display` 的 `quiet_launch_app`，再用 `quiet-mac` 操作它。
2. **首次权限引导**
   - 若 `quiet-mac` 的 `info` 显示 `accessibility: NOT granted`，说明父进程 **Antigravity** 尚未在「系统设置 -> 隐私与安全性 -> 辅助功能」中被勾选。调用一次 `info(prompt: true)` 弹出系统指引，让用户点一下开关即可实时生效（无需重启）。
