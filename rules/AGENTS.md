# 静默 Computer Use 铁律（零打扰 macOS / Windows GUI 与浏览器自动化）

执行任何 macOS 或 Windows 桌面应用及后台浏览器操作时，**必须绝对静默**，严禁与用户抢夺键盘输入、抢夺物理鼠标光标、或把任何后台窗口突然聚焦/提到最顶层。

## 1. 严禁使用的打扰式操作
- **严禁聚焦或置顶窗口**：
  - macOS：禁止调用 `osascript -e 'tell application "..." to activate'`、禁止不带 `-g -j` 的 `open -a`、禁止 `AXRaise` / `kAXMainAttribute` / `NSRunningApplication.activate`。
  - Windows：禁止调用 `SetForegroundWindow`、`BringWindowToTop`、`SwitchToThisWindow`、`AutomationElement.SetFocus()` 或 `SW_RESTORE` / `SW_SHOWNORMAL` 激活窗口。
- **严禁注入全局键鼠事件**：
  - macOS：禁止使用 `CGEventPost`（HID tap）、`cliclick` 或 AppleScript `System Events` 的 `keystroke` / `key code`。
  - Windows：禁止使用 `SendInput`、`mouse_event`、`keybd_event`、`SetCursorPos` 或 WScript `SendKeys`（它们会直接灌入用户当前正在打字的前台窗口或抢走物理鼠标）。
- **严禁全屏有声或抢焦截屏**：
  - macOS 一律调用 `quiet-mac` 的 `shot`（底层 `screencapture -x -o -l <wid>`，静音且无需置顶）；Windows 一律调用 `quiet-win` 的 `shot`（底层 `PrintWindow` 单窗捕获 + 全黑表面检测）。读取终端或自绘画布文字时优先传 `ocr: true` 或调用 `ocr_find` 走本地离线 OCR，减少读图开销。

## 2. 标准静默操控通道
- **操作已有原生桌面应用**：
  - macOS 使用 `quiet-mac` MCP、Windows 使用 `quiet-win` MCP（双端对称 16 工具：`apps` -> `windows` -> `find` / `tree` / `ocr_find` -> `press` / `set` / `menu` / `scroll` / `drag` / `batch` / `shot` / `cursor` / `pip` / `control`）。
  - 所有文本写入原地提交并回读校验，菜单调用走后台菜单栏通道；WPS Office / PDF 视觉翻页直接用 `scroll`（`pages: 1` 或 `mode: "page_key"`），拖动滑块/画布/框选直接用 `drag`；Windows 定位多窗口时优先传稳定的 `wid`（`HWND`），多步操作优先用 `batch` 串联，全程遵守 `control` 急停哨兵与敏感应用保护。
- **启动/重启 GUI 应用或隐藏界面保活渲染（60fps）**：
  - 使用 `quiet-display` MCP 的 `quiet_launch_app`、`quiet_restart_app` 或 `quiet_confine_app`：macOS 内置预挂载 15ms 启动拦截护盾 + 跨 PID `watchdisp --bundle` 续盯 + 三端防误召回租约，严禁手工 `kill` + `open -a` 重启导致窗口跳到最顶层；Windows 通过免驱动离屏安全沙盒与 `SW_SHOWNOACTIVATE` 启动隔离，并支持用户点击任务栏或画中画自动拉回主屏。
- **后台静默网页操控**：
  - 使用 `quiet-display` 的 `quiet_start(browser: "auto" | "chrome" | "edge")` 管理常驻有头浏览器，并通过 `quiet-browser` MCP 执行可信 CDP `click`、`scroll`、`drag`、`screenshot` 与 `batch`。
- **静默操控 Gemini（网页版优先，桌面端作降级）**：
  - **优先通道（`gemini-web` MCP，跨平台 macOS / Windows）**：日常问答、代码/文档分析、Deep Research、Canvas、多媒体生成与文件上传，**一律优先调用 `gemini-web` MCP**（默认 `GEMINI_WEB_BROWSER_MODE=host-first`：优先附着用户日常已开启远程调试的 Chrome/Edge/Brave 复用现有 Google 登录态并便于实时查看进度，未开启时自动回退至 `quiet-display` 静默虚拟屏浏览器；由浏览器统一回收内存，避免原生桌面客户端长时运行卡顿或抢占桌面点击；闲置后可调用 `gemini_web_control(action: "close_tab")` 释放标签页内存）。
  - **降级通道（`gemini-desktop` MCP，仅 macOS）**：当 `gemini-web` 因未登录/浏览器不可用而自动触发降级（`backend: "auto"` 默认启用），或明确需要 macOS 原生桌面端专属能力（如任务模式本地文件夹挂载、屏幕共享、迷你对话）时，再降级使用 `gemini-desktop` MCP（15 个语义工具，严禁手工用底层 `quiet-mac` 拼装点击操作 Gemini 菜单；深度推理优先 `carbon`/`neon`，长思考采用 `wait_for_reply: false` 异步读取）。Windows 环境下仅使用 `gemini-web`。

## 3. 反卡死（NO-HANG）纪律
- 任何本地子进程、跨进程消息（如 Windows `SendMessageTimeoutW`、`PrintWindow` 后台抓取、命名管道读写）或网络请求必须携带硬超时；macOS 可用 `timeout` / 进程组超时包裹，Windows 子进程统一开启 `windowsHide: true` / `CreateNoWindow` 防止闪出控制台黑框。
- 页面动画探测禁止裸等 `requestAnimationFrame`（窗口若进入 hidden 会 0fps 永不回调），必须带 `Promise.race` 超时兜底。
