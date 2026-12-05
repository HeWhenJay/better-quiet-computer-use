---
name: quiet-computer-use
description: Zero-intrusion silent macOS & Windows Computer Use and invisible virtual-display / off-screen GUI & browser automation. Use whenever operating native desktop apps, menus, windows, local OCR screenshots, or running background headful Chrome/Edge/GUI apps without stealing focus, mouse cursor, or keyboard input.
---

# Quiet Computer Use（零打扰 macOS / Windows 桌面与沙盒控制指南）

本技能驱动 `quiet-computer-use` 插件内置的 MCP 服务，在 macOS 与 Windows 上实现静默 Computer Use：不抢焦点、不弹黑框、不动物理鼠标、不占键盘通道。

## 一、三大 MCP 服务分工

### 1. 原生桌面无障碍静默控制（macOS 为 `quiet-mac`，Windows 为 `quiet-win`）
基于各自平台的零依赖原生二进制（macOS `bin/quiet-mac` 基于 `AXUIElement` + `Vision`；Windows `bin/quiet-win.exe` 基于 `UIAutomation` + `PrintWindow` + `Windows.Media.Ocr`）：
- `info(prompt?)`：检查运行环境、权限状态与本地离线 OCR 语言。macOS 若显示 `NOT granted` 可传 `prompt: true` 引导开启辅助功能；Windows 无需系统隐私弹窗，但普通权限进程受 UIPI 限制无法操控以管理员身份运行的提权窗口。
- `apps()`：列出当前运行的桌面应用、`pid`、程序标识与前台状态（绝不激活任何应用）。
- `windows(pid)`：列出目标 `pid` 的窗口、`wid`（macOS `CGWindowID` / Windows `HWND`）、坐标与尺寸（Windows 额外标注 `cloaked` 状态）。
- `tree(pid, window?, limit?, depth?)`：导出目标窗口的紧凑控件树，分配 `@a1, @a2...` 引用。Windows 下建议将 `windows` 返回的 `wid`（`HWND`）传入 `window` 以获得跨调用稳定定位。
- `find(pid, window?, query, role?, limit?)`（`quiet-win` 支持）：针对节点数上千的大型窗口，按可见优先、精确匹配优先快速检索目标控件并返回 `@aN`。
- `press(ref, action?)`：在后台直接触发控件动作（macOS `AXPress`，Windows `Invoke` / `Toggle` / `Select` / `Expand` / `Collapse`；显式禁止置顶与抢焦点动作）。
- `set(ref, text)`：直接写入控件值（macOS `AXValue`；Windows `ValuePattern` 加 `WM_SETTEXT` 兜底）并自动回读校验，零全局键盘事件。
- `menu(pid, click_path?)`：不传 `click_path` 时列出菜单栏路径；传入如 `"File > Save"` 或 `"文件 > 保存"` 时直接在后台触发菜单命令。
- `scroll(ref, to?, direction?)`：直接调整滚动百分比或调用 `ScrollIntoView`，不产生鼠标滚轮事件。
- `shot(pid, window?, path?, ocr?)`：静音截取单个后台或屏外窗口。设 `ocr: true` 时直接用系统本地离线 OCR 提取中英文文本返回。注意在 Windows 下，`PrintWindow` 对 GDI/WPF 窗口直接有效，若遇到 DirectComposition 全黑表面会明确报错（网页截图与解析请直接使用 `quiet-browser`）。

### 2. `quiet-display`（虚拟显示器 / 屏外安全沙盒 + 任意 App 静默关押）
- macOS：创建一块置于物理屏幕右下对角偏移 `(maxRightX + 120, maxBottomY + 120)` 的 `CGVirtualDisplay`。
- Windows：若系统已安装外部虚拟显示器且位于物理屏包围盒外则自动复用，否则默认启用免驱动的「屏外安全坐标沙盒」`(maxRightX + 2000, maxBottomY + 2000)`（上限钳制兼容 int16 老应用；物理鼠标受限于虚拟桌面包围盒无法滑入）。
- 核心工具：
  - `quiet_status()` / `quiet_check()`：检查隔离沙盒安全坐标、静默浏览器 60fps 渲染健康度、受控原生 App 列表及前台应用状态。
  - `quiet_launch_app(app, args?)`：无焦点启动任意桌面应用（macOS `open -g -j`；Windows `CreateProcessW(SW_SHOWNOACTIVATE)` + 顶层 `HWND` 快照差分捕获），立即压入隔离区并启动 0.5 秒 `quietwin watchdisp` 守护。
  - `quiet_confine_app(target)` / `quiet_release_app(target)`：将已运行应用搬入隔离区守护，或解除守护移回主屏。
  - `quiet_start(url?, size?, profile?)` / `quiet_stop()`：启动或关闭隔离区内的常驻静默有头 Chrome / Edge。

### 3. `quiet-browser`（常驻静默有头浏览器 CDP 控制）
自动挂载 `quiet-display` 维护的有头 Chrome / Edge（`visibilityState = "visible"`，60fps 渲染，无 headless 指纹，主屏 0 像素打扰）：
- 标准工作流：`navigate` -> `snapshot`（拿 `@e1, @e2...`）-> `click` / `type` / `press` / `scroll` / `eval` / `tabs`。

## 二、典型使用范式

1. **后台读写原生桌面应用**
   - 根据当前操作系统选择 `quiet-mac`（macOS）或 `quiet-win`（Windows）：先调 `apps` 找到 `pid` -> `windows` 拿 `wid` -> `tree`（或 `find`）-> 对 `@aN` 调 `set` / `press` / `scroll` 或调 `menu`。
2. **后台新开 GUI 软件且不遮挡主屏**
   - 先调 `quiet-display` 的 `quiet_launch_app` 拿到 `pid` 与窗口句柄，再用 `quiet-mac` / `quiet-win` 原地操控。
