# 静默 Computer Use 铁律（零打扰 GUI / 浏览器自动化）

执行任何 macOS 或 Windows 桌面应用及后台浏览器操作时，**必须保持静默**，严禁与用户抢夺键盘输入、抢夺物理鼠标光标、或把后台窗口突然聚焦置顶。

## 1. 严禁使用的打扰式操作
- **严禁聚焦或置顶窗口**：
  - macOS：禁止调用 `osascript -e 'tell application "..." to activate'`、禁止不带 `-g -j` 的 `open -a`、禁止 `AXRaise` / `kAXMainAttribute` / `NSRunningApplication.activate`。
  - Windows：禁止调用 `SetForegroundWindow`、`BringWindowToTop`、`SwitchToThisWindow`、`AutomationElement.SetFocus()` 或 `SW_RESTORE` / `SW_SHOWNORMAL` 激活窗口。
- **严禁注入全局键鼠事件**：
  - macOS：禁止使用 `CGEventPost`（HID tap）、`cliclick` 或 AppleScript `System Events` 的 `keystroke` / `key code`。
  - Windows：禁止使用 `SendInput`、`mouse_event`、`keybd_event`、`SetCursorPos` 或 WScript `SendKeys`（它们会直接灌入用户当前正在输入的前台窗口或抢走物理光标）。
- **严禁全屏有声或抢焦截屏**：
  - macOS 一律调用 `quiet-mac` 的 `shot`（底层 `screencapture -x -o -l <wid>`）；Windows 一律调用 `quiet-win` 的 `shot`（底层 `PrintWindow` 单窗捕获 + 全黑表面检测）。读取终端或自绘画布文字时优先传 `ocr: true` 或调用 `ocr_find` 走系统本地离线 OCR，减少读图开销。

## 2. 标准静默操控通道
- **操作已有原生桌面应用**：
  - macOS 使用 `quiet-mac` MCP（`apps` -> `windows` -> `tree` -> `press` / `set` / `menu` / `scroll` / `shot`），Windows 使用 `quiet-win` MCP（标准流程：`apps` -> `windows` -> `tree` / `find` / `ocr_find` -> `press` / `set` / `menu` / `scroll` / `drag` / `batch` / `shot`）。
  - Windows 下定位多窗口应用时优先向 `window` 参数传入稳定的 `wid`（`HWND`）；连续多步操作优先用 `batch` 串联，每步遵守 `control` 急停哨兵与敏感应用保护。
- **启动新 GUI 应用或隐藏界面保活渲染（60fps）**：
  - 使用 `quiet-display` MCP 的 `quiet_launch_app` 或 `quiet_confine_app` 关入斜对角 `CGVirtualDisplay`（macOS）或虚拟桌面包围盒外的屏外安全沙盒（Windows，`quietwin watchdisp` 支持用户点击任务栏自动拉回主屏暂停守护）；Windows 下后台与屏外操作默认由 `quiet-cursor.exe` 在右下角弹出 `auto` 非激活画中画实时展示并在空闲 35 秒后自动收起。
- **后台静默网页操控**：
  - 使用 `quiet-display` 的 `quiet_start(browser: "auto" | "chrome" | "edge")` 管理常驻有头浏览器，并通过 `quiet-browser` MCP 执行可信 CDP `click`、`scroll`、`drag`、`screenshot` 与 `batch`。

## 3. 反卡死（NO-HANG）纪律
- 任何本地子进程、跨进程消息（如 `SendMessageTimeoutW`、`PrintWindow` 后台抓取、命名管道读写）或网络请求必须携带硬超时，Windows 下子进程调用统一开启 `windowsHide: true` / `CreateNoWindow` 防止闪出控制台黑框。
- 页面动画探测禁止裸等 `requestAnimationFrame`，必须带 `Promise.race` 超时兜底。
