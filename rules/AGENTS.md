# 静默 Computer Use 铁律（零打扰 GUI / 浏览器自动化）

执行任何 macOS 桌面应用或后台浏览器操作时，**必须绝对静默**，严禁与用户抢夺键盘输入、抢夺物理鼠标光标、或把任何窗口突然聚焦/提到最顶层。

## 1. 严禁使用的打扰式操作
- **严禁聚焦或置顶窗口**：禁止调用 `osascript -e 'tell application "..." to activate'`、禁止不带 `-g -j` 的 `open -a`、禁止 `AXRaise` / `kAXMainAttribute` / `NSRunningApplication.activate`。
- **严禁注入全局键鼠事件**：禁止使用 `CGEventPost`（HID tap）、`cliclick`、或 AppleScript `System Events` 的 `keystroke` / `key code`（它们会直接灌入用户当前正在打字的前台窗口，或抢走物理鼠标）。
- **严禁全屏快门声截屏**：抓窗口一律用 `quiet-mac` 的 `shot`（底层 `screencapture -x -o -l <wid>`，静音且无需置顶窗口），优先开启 `ocr: true` 直接提取 Vision 文字，减少读图开销。

## 2. 标准静默操控通道
- **操作已有原生 macOS 应用**：优先使用 `quiet-mac` MCP（`apps` -> `windows` -> `find`/`tree` -> `press` / `set` / `menu` / `scroll` / `drag` / `shot`）。所有输入走 `AXValue` 原地写入并校验，菜单调用走后台 `AXMenuBar`；WPS Office/PDF 视觉翻页直接用 `scroll(pid, direction: "down", pages: 1)`（或 `mode: "page_key"`），拖动滑块/画布/框选直接用 `drag`，全程不动焦点与物理光标。
- **启动/重启 GUI 应用或需要完全隐藏界面且保活渲染（60fps）**：使用 `quiet-display` MCP 的 `quiet_launch_app`、`quiet_restart_app` 或 `quiet_confine_app`（内置预挂载 15ms 启动拦截护盾 + 跨 PID `watchdisp --bundle` 续盯 + 三端防误召回租约），严禁手工 `kill` + `open -a` 重启导致窗口跳到最顶层！
- **后台静默网页操控**：需要完全隐形且真实 60fps 渲染时，使用 `quiet-browser` MCP（连接对角虚拟屏上的常驻静默 Chrome）。
- **静默操控原生 Gemini 桌面端（`com.google.GeminiMacOS`）**：直接使用本插件内置的 `gemini-desktop` MCP（15 个语义工具），严禁手工用底层 `quiet-mac` 拼装点击来操作 Gemini 菜单；深度推理优先选用 `carbon`（思考等级 `high`）或 `neon`（`high`/`medium`），长思考采用 `wait_for_reply: false` 异步读取（内置剪贴板快照还原与 `NSMenu` 虚拟屏自动防置顶护盾，绝不把 Gemini 弹到主屏最上层）。

## 3. 反卡死（NO-HANG）纪律
- 任何可能挂起或阻塞的本地 shell 子进程，使用进程组硬超时工具包裹（如 `~/.pi/agent/bin/rt <秒数> <命令...>` 或 `timeout`）。
- 页面动画探测禁止裸等 `requestAnimationFrame`（窗口若进入 hidden 会 0fps 永不回调），必须带 `Promise.race` 超时兜底。
