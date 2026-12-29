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
  - macOS 使用 `quiet-mac` MCP、Windows 使用 `quiet-win` MCP（双端对称 23 工具：`apps` -> `windows` -> `observe` / `perceive` / `find` / `tree` / `ocr_find` -> `press` / `set` / `key` / `hover` / `menu` / `scroll` / `drag` / `clipboard` / `batch` / `shot` / `record` / `replay` / `cursor` / `pip` / `control`）。
  - 所有文本写入原地提交并回读校验，菜单调用走后台菜单栏通道；WPS Office / PDF 视觉翻页直接用 `scroll`（`pages: 1` 或 `mode: "page_key"`），拖动滑块/画布/框选直接用 `drag`；Windows 定位多窗口时优先传稳定的 `wid`（`HWND`），多步操作优先用 `batch` 串联，全程遵守 `control` 急停哨兵与敏感应用保护。
- **启动/重启 GUI 应用或隐藏界面保活渲染（60fps）**：
  - 使用 `quiet-display` MCP 的 `quiet_launch_app`、`quiet_restart_app` 或 `quiet_confine_app`：macOS 内置预挂载 15ms 启动拦截护盾 + 跨 PID `watchdisp --bundle` 续盯 + 三端防误召回租约，严禁手工 `kill` + `open -a` 重启导致窗口跳到最顶层；Windows 通过免驱动离屏安全沙盒与 `SW_SHOWNOACTIVATE` 启动隔离，并支持用户点击任务栏或画中画自动拉回主屏。
- **后台静默网页操控（默认复用日常浏览器离屏专属窗口，杜绝双开与抢焦）**：
  - 常规网页操作**直接调用 `quiet-browser` MCP**（默认 `PI_BROWSER_MODE=host-first`：复用日常 Chrome/Edge/Brave 登录态，首次打开 Agent 页面时在同一进程内创建虚拟屏专属离屏窗口并挂载 `quietwin guard-host` 防抢焦护盾，绝不篡改用户主屏窗口与标签页、绝不双开第二个浏览器；严禁绕过 `quiet-browser` 手写裸 `osascript` 操作 Chrome）；**不要在常规任务前盲目先调 `quiet_start`**。
  - 仅当用户未开启日常浏览器远程调试（自动平滑回退），或明确需要干净隔离配置目录/独立沙盒窗口时，才使用 `quiet-display` 的 `quiet_start(browser: "auto" | "chrome" | "edge")` 或 `attach_host_browser(mode: "sandbox")` 启动虚拟屏常驻浏览器。
- **极速双通道与可选快脑原则（不绑死模型、执行中不打断）**：
  - 默认用当前宿主主模型执行，充分利用动作增量 `delta`、条件宏 `batch` 与双通道自动分流（语义通道 vs 热帧视觉通道）提速；**执行过程中严禁中途打断用户询问是否更换模型**。
  - 仅当本轮任务全部完成后、且工具返回值携带了 `fast_brain_tip` 时，在最终回复末尾自然补充一句轻量提示（告知用户可指定/配置专门的快速视觉模型来进一步提速，支持 OpenAI 兼容 / Gemini 含 Live / Anthropic / 本机 Ollama·MLX）。
  - 若用户已配置或明确指定快脑模型，可调用 `fast_run` 执行多步/纯视觉高速微循环（硬编码分级门控：支付/永久删除/系统安全永久拦截，投简历/表单提交仅在用户当次明确授权时放行，全局双击 `Esc` 随时秒停）。
- **静默操控 Gemini（优先开启任务按钮，网页版与桌面端协同）**：
  - **优先开启任务模式（`任务` 按钮 / `mode: "task"`）**：调用 Gemini 执行任务、代码分析、排障、网页/文件处理或复杂推理时，**默认优先使用非临时对话并开启「任务」按钮（`mode: "task"`）**，避免普通对话模式下触发「我是一个语言模型，这超出了我的设计用途」类拒答（`gemini_new_chat` 与 `gemini_send` 在非临时新对话下已默认自动优先开启 `task` 模式；仅在明确需要无痕临时问答 `temporary: true` 或纯闲聊时才传 `mode: "chat"`）。若在网页版或普通对话中遇到此类拒答，在 macOS 上应立即改走 `gemini-desktop` 并以 `mode: "task"`（开启「任务」按钮）重试。
  - **优先通道（`gemini-web` MCP，跨平台 macOS / Windows）**：常规网页问答、Deep Research、Canvas、多媒体生成与文件上传可走 `gemini-web` MCP（默认 `GEMINI_WEB_BROWSER_MODE=host-first`：复用日常 Chrome/Edge/Brave 登录态，未开启时回退至 `quiet-display` 静默虚拟屏浏览器；闲置后可调用 `gemini_web_control(action: "close_tab")` 释放内存）；触发自动降级至桌面端时默认透传 `mode: "task"`。
  - **原生桌面端与降级通道（`gemini-desktop` MCP，仅 macOS）**：需要原生「任务」模式（含本地文件夹挂载、避免普通对话拒答）、屏幕共享、迷你对话，或 `gemini-web` 不可用/拒答时，直接调用 `gemini-desktop` MCP（15 个语义工具，严禁手工用底层 `quiet-mac` 拼装点击操作 Gemini 菜单；新建对话与发送默认优先开启 `mode: "task"`，深度推理优先 `carbon`/`neon`，长思考采用 `wait_for_reply: false` 异步读取）。Windows 环境下仅使用 `gemini-web`。

## 3. 虚拟机强隔离双保险纪律（默认关闭，高风险必须先询问用户）
- **默认绝不启用虚拟机**：对于常规桌面/浏览器/办公自动化任务，只要用户未明确提出「虚拟机隔离 / 沙盒隔离」，**严禁自行创建或拉起 `quiet-vm` 虚拟机**，直接在本机静默通道完成任务。
- **遇到高风险任务必须先向用户询问**：当任务涉及以下任意情形，或 MCP 底层风险哨兵返回 `NEEDS_ISOLATION_CONFIRMATION` 时，必须先暂停操作并明确询问用户**「在宿主机继续静默执行」还是「启用 `quiet-vm` 虚拟机强隔离执行」**：
  - 下载、挂载或运行来源不明的 `.dmg` / `.pkg` / 可执行程序 / 不可信脚本（如 `curl | sh`）；
  - 修改系统安全、隐私与权限设置（`System Settings` / `sudo` / 证书 / SIP）；
  - 访问高风险/可疑网页，或涉及敏感金融、支付、私钥/凭据输入；
  - 可能造成不可逆破坏的磁盘或文件系统操作。
- **按用户授权执行与智能分流**：
  - 若用户选择**宿主机直跑**：调用 `control(action: "confirm_risk", decision: "host", scope: "<scope>")` 记录本次授权后继续静默执行；
  - 若用户选择**启用 `quiet-vm` 强隔离**：调用 `control(action: "confirm_risk", decision: "vm", scope: "<scope>")`，并优先按智能分流策略选用镜像（网页/脚本/CLI 默认轻量 ARM64 Linux VM，仅运行 macOS 专属 `.app`/`.dmg` 时再按需启用 macOS VM）。

## 4. 反卡死（NO-HANG）纪律
- 任何本地子进程、跨进程消息（如 Windows `SendMessageTimeoutW`、`PrintWindow` 后台抓取、命名管道读写）或网络请求必须携带硬超时；macOS 可用 `timeout` / 进程组超时包裹，Windows 子进程统一开启 `windowsHide: true` / `CreateNoWindow` 防止闪出控制台黑框。
- 页面动画探测禁止裸等 `requestAnimationFrame`（窗口若进入 hidden 会 0fps 永不回调），必须带 `Promise.race` 超时兜底。
