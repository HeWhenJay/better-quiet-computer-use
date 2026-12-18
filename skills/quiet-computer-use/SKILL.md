---
name: quiet-computer-use
description: Zero-intrusion silent macOS & Windows Computer Use and invisible virtual-display / off-screen GUI & browser automation. Use whenever operating native desktop apps, menus, windows, local OCR screenshots, or running background headful Chrome/Edge/GUI apps without stealing focus, mouse cursor, or keyboard input.
---

# Quiet Computer Use（零打扰 macOS / Windows 桌面与沙盒控制指南）

本技能驱动 `quiet-computer-use` 插件内置的跨平台核心 MCP 服务（macOS 为 `quiet-mac` + `quiet-display` + `quiet-browser`；Windows 为 `quiet-win` + `quiet-display` + `quiet-browser`，均配备原生穿透 `quiet-cursor` 视觉光标与多窗画中画守护进程），实现 **100% 静默**的 Computer Use：不抢焦点、不弹控制台黑框、不动物理鼠标、不占全局键盘通道。

## 一、三大跨平台核心 MCP 服务分工

### 1. 原生桌面无障碍静默控制（macOS：`quiet-mac` / Windows：`quiet-win`）
基于零第三方依赖原生二进制（macOS `bin/quiet-mac` 与 Windows `bin/quiet-win.exe` **双端完全对称提供 23 个工具**）：
- `info(prompt?)`：检查运行环境、无障碍/UIA 权限、本地离线 OCR 语言与光标通道状态。macOS 未授权时传 `prompt: true` 触发系统引导；Windows 普通权限进程受 UIPI 限制无法操控管理员提权窗口。
- `apps()`：列出当前运行的桌面应用、`pid`、程序标识（macOS `bundleId` / Windows 进程名）及前台状态（绝不激活任何应用）。
- `windows(pid)`：列出目标 `pid` 的窗口索引、`wid`（macOS `CGWindowID` / Windows `HWND`）、坐标与尺寸（兼容虚拟屏/离屏沙盒，Windows 额外标注 `cloaked` 状态）。
- `tree(pid, window?, limit?, depth?, query?, role?, bounds?, interactive_only?)`：导出目标窗口紧凑无障碍/UIA 树并分配 `@a1, @a2...` 引用；macOS 自动静默解锁 Electron/Chromium 无障碍树，Windows 建议向 `window` 传入稳定的 `wid`（`HWND`）。
- `find(pid, window?, query?, role?, actionable?, visible_only?, limit?, max_nodes?, depth?, reset_refs?)`：免整树扫描，按「视口内可见优先、精确/前缀匹配优先」多级排序快速定位 `@aN` 控件。
- `ocr_find(pid, window?, query, match_index?, resolve_ax?, highlight?, fast?, limit?)`：面向终端、画布、Electron/WebView 与自绘界面，基于零落盘 `ScreenCaptureKit` 内存热帧 + 本地离线 OCR（macOS Apple Vision 支持 `fast: true` 默认 4×–6× 极速模式 / Windows WinRT `Windows.Media.Ocr`）定位并静默反查 `@aN`（支持 `match_index` 消歧，0 命中时附视口文本预览）。
- `press(ref?, pid?, window?, x?, y?, coord_space?, action?, button?, click_count?, auto_fallback?, fallback_click?, expect?, delta?)`：对 `@aN` 自动处理离屏滚入视口 + 语义原地点击，失败时自动降级到窗口级后台坐标点击（macOS `postToPid` / Windows `PostMessageW`），支持双击、右键、`expect` 防误点校验，以及 `delta: true` 返回双通道增量状态（严禁置顶与抢焦点动作）。
- `set(ref, text, auto_fallback?, expect?, strict_verify?, delta?)`：原地写入控件值（macOS `AXValue` 异步退避回读 / Windows `ValuePattern` + `WM_SETTEXT` 兜底与回读校验），兼容 React/WebView 异步提交，可选 `delta: true`。
- `menu(pid, window?, click_path?)`：不传 `click_path` 时列出菜单栏完整路径；传入如 `"File > Save"` 或 `"文件 > 导出…"` 时直接在后台触发菜单命令，无需前置窗口或发全局快捷键。
- `scroll(ref?, pid?, window?, direction?, pages?, amount?, pixels?, to?, axis?, mode?, x?, y?, coord_space?)`：**后台静默鼠标滚轮与翻页主力工具**！在 WPS Office 文档/PDF/自绘视图中无需滚动条引用，直接传 `pid` + `direction: "down"|"up"` + `pages: 1`（或 `pixels`/`amount`）即可顺滑滚轮翻页，严格单页切换可传 `mode: "page_key"`；亦兼容无障碍/UIA 滚入视口与比例滚动。
- `drag(pid?, window?, from_ref?, to_ref?, from_x?, from_y?, to_x?, to_y?, dx?, dy?, coord_space?, button?, hold_ms?, duration_ms?, steps?)`：**后台静默左键按住拖拽**（0 焦点抢占、物理鼠标 0 移动），适用于滑块（Windows 优先 `RangeValuePattern`）、滚动条、画布平移、框选文本或元素拖拽（中途急停自动补发按键释放；网页拖拽请优先用 `quiet-browser`）。
- `batch(pid?, window?, steps, stop_on_error?, step_delay_ms?, final_delta?)`：单次调用顺序执行最多 50 步操作（默认步间延迟 25ms，顶层 `pid`/`window` 自动继承），支持 `find`/`ocr_find` 绑定 `$var`、条件分支 `if_found`（`then`/`else`）、像素差分等待 `wait_change`、双通道文本等待 `wait_text`，并在末尾自动附带双通道增量 `delta`（`final_delta: true`）。
- `shot(pid, window?, path?, ocr?, ocr_boxes?, fast_ocr?)`：静音按窗口句柄截取单个后台或沙盒窗口（macOS 优先 `ScreenCaptureKit` 零子进程内存直出 ~60ms，降级 `screencapture -x -o -l <wid>` / Windows 1.5s 硬超时 `PrintWindow` + 全黑检测）。支持 `ocr: true` / `ocr_boxes: true` 与 `fast_ocr: true`（默认极速内存 OCR）。
- `cursor(action?, color?, show_label?, show_trail?, show_box?, show_status?, esc_abort?, layer_mode?, idle_timeout?, reset_status_position?)`：控制零打扰原生穿透 AI 光标与状态胶囊（`layer_mode: "window" | "always_top"`，默认目标窗口夹层渲染不遮挡用户当前窗；支持点击胶囊跳窗、拖拽记忆位置、一键隐藏顶栏、以及双击 `ESC` 急停）。
- `pip(action?, mode?, layout?, size?, corner?, wid?, fps?, idle_timeout?, pinned?, auto_follow?)`：控制 Codex 风格多窗口实时画中画预览（macOS `ScreenCaptureKit` / Windows 分层捕获），默认 `mode: "auto"`，支持 `focus`（单窗 + 底部切换条）与 `grid`（2 列画廊）切换，点击画中画虚拟屏窗口主体或任务栏/Dock 图标均可一键拉回主屏查看（暂停强拽），并支持 `bring_to_main` / `send_to_virtual` 一键往返。
- `control(action?, reason?, target?, decision?, scope?, ttl_minutes?)`：查询安全状态、触发或解除跨进程全局急停（`abort` / `resume`，支持双击 `ESC` 急停）、管理敏感应用保护规则（`allow_app` / `block_app` / `guard_on` / `guard_off`），以及管理**高风险任务虚拟机隔离门禁**（`risk_status` / `confirm_risk` / `clear_risk_grants` / `risk_guard_on` / `risk_guard_off`）。
- **跨平台进阶融合工具（macOS & Windows 双端完全对称，对标并超越 Cua Driver，全部 0 抢焦）**：
  - `key(pid?, window?, ref?, key?, modifiers?, hotkey?, text?, count?)`：后台投递单键、组合快捷键（如 `cmd+s` / `ctrl+s`）或 Unicode 文本（macOS 使用独立 `.privateState` 事件源与 `postToPid`，Windows 使用窗口级 `PostMessageW`，不抢焦点、不污染物理键盘修饰位）。
  - `clipboard(action?, text?, image_path?, file_path?, auto_snapshot?, max_chars?)`：读写/探查系统剪贴板并支持全类型原子快照与还原（`snapshot` / `restore`）。
  - `hover(ref?, pid?, window?, x?, y?, reveal_alternate_ui?, dwell_ms?)`：0 物理鼠标移动后台悬停，支持 `@aN` / `@vN` 与坐标（macOS 支持 `AXShowAlternateUI`，Windows 使用 `WM_MOUSEMOVE` + `WM_MOUSEHOVER`）。
  - `observe(pid, window?, mode?, include_screenshot?, include_ocr?, limit?, depth?, bounds?)`：双通道高速观测——先探查无障碍树再自动分流：`mode: "auto"`（默认，AX 丰富走 `semantic_ax`，AX 稀疏自动切 `visual_stream` 热帧+像素差分+快速 OCR）、`"semantic"`（纯 AX 极速无截图）、`"visual"`（强制热帧视觉流）、`"full"`。
  - `perceive(pid?, window?, scope?, include_icons?, include_ax?, annotate?, fast?, max_regions?, backend?, endpoint?)`：零外部依赖本地视觉+图标区域感知（macOS 基于 `ScreenCaptureKit` 内存热帧 + Apple Vision + 像素差分，传 `fast: true` 可 ~115ms 极速返回；Windows WinRT OCR + 梯度连通域）融合 UI 控件定位，生成 Set-of-Mark 编号图并分配 `@v1..@vN`（无文字纯图标也可直接 `press(ref: "@vN")` 点击，并预留 `QUIET_PERCEPTION_ENDPOINT` 外部增强口）。
  - `record(action?, name?, session_id?, capture_screenshots?, ttl_days?, max_total_mb?)` / `replay(session_id, speed?, target_pid?, dry_run?)`：默认关闭、按需录制的 JSONL 轨迹与调速回放，内置敏感脱敏与 **TTL 过期/磁盘上限自动定期清理**。
  - `shot(..., scope?: "window" | "desktop")`：新增 `scope: "desktop"` 支持静音捕获主显示器并注册 `capture_id`。

### 4. `quiet-vm`（跨平台按需虚拟机 / 沙盒强隔离，默认关闭，高风险先问用户，8 工具）
- macOS 基于零依赖原生 Swift `Virtualization.framework`（`bin/quiet-vm`）并兼容 `lume`；Windows 原生支持 WSL2、Windows Sandbox（`.wsb`）与 Hyper-V 探测及路由：
  - `vm_status()` / `vm_assess_risk(task, target_app?, url?, commands?)`：检查硬件虚拟化/沙盒能力，或评估任务风险并输出智能分流建议。
  - `vm_list()` / `vm_create(name, os?, ...)` / `vm_start(name)` / `vm_stop(name)` / `vm_exec(name, ...)` / `vm_destroy(name)`：按需懒加载，零后台常驻开销。
- **双保险铁律**：用户未主动要求隔离时默认不用 VM；遇到高风险任务或 MCP 返回 `NEEDS_ISOLATION_CONFIRMATION` 时，必须先向用户确认在宿主机继续（`control(action: "confirm_risk", decision: "host")`）还是切入 `quiet-vm` 强隔离。

### 5. 免扩展接管本机日常浏览器、可选多厂商快脑与 CLI / SDK
- `quiet-browser` 默认启用 `PI_BROWSER_MODE=host-first`（共 19 工具，含 `host_tabs(browser?)`、`attach_host_browser(mode: "host"|"sandbox", ...)`、`host_eval(...)`、`fast_brain_config(...)`、`fast_run(...)`）：只要用户日常 Chrome / Edge / Brave 已开启 `chrome://inspect/#remote-debugging` 本地远程调试，即自动零抢焦复用该浏览器并在虚拟屏离屏专属窗口中执行任务（彻底避免双开两个 Chrome、绝不篡改用户主屏窗口与标签页）；未开启时平滑回退到 `quiet-display` 虚拟屏沙盒浏览器。
- **可选多厂商快脑（零模型绑定，默认退回主模型）**：
  - `fast_brain_config(action?: "status"|"probe"|"configure"|"clear", provider?, model?, base_url?, api_key_env?|api_key?)`：自动探测本机 `Ollama` / `LM Studio` / `MLX` 及常见云端环境变量，配置任意 OpenAI 兼容 / Google Gemini（含 `gemini-live` `Gemini 4 Live` 双向 WebSocket）/ Anthropic / 本机模型；凭据默认仅存环境变量名或 `0600` 本地配置 `~/.quiet-computer-use/fast-brain.json`。
  - `fast_run(goal, target?: "browser"|"desktop", pid?, window?, allow_business_actions?, vision?, max_steps?, timeout_sec?)`：跨浏览器与桌面双目标的高速自主微循环，内置硬编码分级安全刹车（L3 支付/永久删除/系统权限永久拦截；L2 投简历/常规表单提交仅当 `allow_business_actions: true` 时放行；全局双击 `Esc` 秒停）。未配置快脑时优雅返回 `not_configured` 交回当前主模型；多步/纯视觉任务中**绝不中途打断提问**，仅在任务全部完成后若返回了 `fast_brain_tip` 才于末尾附一句轻量加速提示。
- 根目录提供统一 CLI（`cli/quiet-cli` / `cli/quiet-cli.cmd`，支持 `fast-brain status|probe|set|clear` 与 `export-config --target mcp|claude-code|cursor|codex|windsurf|antigravity`）与零外部依赖 Python SDK（`sdk/python`）及 TypeScript/ESM SDK（`sdk/ts`）。

### 2. `quiet-display`（虚拟显示器 / 离屏安全沙盒 + 零置顶启动与原子重启，8 工具）
- **macOS**：创建位于物理屏幕右下对角偏移 `(maxRightX + 120, maxBottomY + 120)` 的 `CGVirtualDisplay`（无共享边，物理鼠标绝不会误入），配合 `quietwin` 四层零置顶启动/重启护盾与 Dock 点击自动召回。
- **Windows**：免驱动启用虚拟桌面包围盒外的「屏外安全坐标沙盒」，`quietwin.exe watchdisp` 通过前台激活与最小化双边沿检测支持用户点击任务栏或 `Alt+Tab` 自动拉回主屏暂停强拽。
- **全部 8 个工具**：
  - `quiet_status()` / `quiet_check()`：检查隔离区安全坐标、浏览器 `browserKind`、60fps `rAF` 渲染健康度、受控应用列表及前台完整性。
  - `quiet_start(browser?, url?, size?, profile?)` / `quiet_stop()`：启动或关闭沙盒内的常驻有头浏览器，支持 `browser: "auto" | "chrome" | "edge"` 一键切换（自动清理旧守护并隔离 `edge-profile`）。
  - `quiet_launch_app(app, args?, confine?, graceMs?)`：零闪屏、零置顶后台启动任意桌面应用并关入隔离区持续守护（macOS 支持 `confine: false` 静默启动在当前前台窗之后）。
  - `quiet_restart_app(target, confine?, args?, graceMs?)`：原子零置顶静默重启任意应用（支持名称 / PID / macOS BundleID / 可执行路径），先解析路径/优雅退出旧实例，再无焦点冷启动并重新挂载守护，彻底杜绝重启跳到最顶层抢焦点！
  - `quiet_confine_app(target)` / `quiet_release_app(target)`：将已运行应用关入隔离区（清除暂停标记），或解除守护安全移回主屏。

### 3. `quiet-browser`（默认复用日常浏览器离屏专属窗口 + 极速语义双通道 + 可选快脑，19 工具）
默认 `PI_BROWSER_MODE=host-first`：优先复用用户日常 Chrome / Edge / Brave 的登录态（不双开第二个浏览器、不碰用户原有主屏窗口，首次打开 Agent 页面时默认在同一进程内创建虚拟屏专属离屏窗口，并由 `quietwin guard-host` 拦截任何自激活与 Z-order 弹层）；未开启远程调试或显式切到 `sandbox` 时自动回退到 `quiet-display` 虚拟屏沙盒浏览器（`visibilityState = "visible"`，60fps 全速渲染，无 headless 指纹，主屏 0 像素打扰）：
- **极速工作流**：`navigate`/`click`/`type`/`press`/`back` 默认采用 `MutationObserver` 事件驱动稳定等待并自动返回紧凑 `delta`（含 `channel: "semantic_dom" | "visual_canvas"`、新标签页与新增可点击 `@eN` 元素），无需每点一步就补一次 `snapshot`；`wait` 原生支持 `selector`/`text`/`absent` 事件等待。
- **超级条件宏 `batch`**：单次调用最多串联 50 步（支持 `navigate`/`click`/`type`/`press`/`scroll`/`drag`/`wait`/`tabs`/`snapshot`/`screenshot`/`back`/`eval` + 宏指令 `find_click`、`find_type`、`wait_text`、`wait_selector`、`wait_change`、`if_exists` 条件分支），末尾自动附带统一 `FINAL DELTA`，将 8–10 轮云端思考压成 1 轮本地毫秒级连贯执行。

## 二、典型使用范式

1. **极速双通道铁律（省轮次 + 自动分流）**
   - **浏览器多步连操**：优先把确定性的输入/点击/等待/弹窗分支打包进一次 `batch`（直接用 `find_type`/`find_click`/`wait_text`/`if_exists`，不必先 `snapshot` 拿 `@ref`）；单步操作后直接利用返回的 `delta.added` 下一步点击，仅在页面大变或首次进入复杂页时调 `snapshot`；若 `channel` 返回 `visual_canvas`，切 `screenshot` + 坐标点击。
   - **原生桌面应用**：常规控件先用 `observe(mode: "semantic")` 或 `find` 走极速语义通道，多步连操打包进 `batch`（内置 `if_found` / `wait_change` / `wait_text` 与末尾 `final_delta`）；自绘画布/WPS/Electron/无控件树界面直接用 `observe(mode: "auto"|"visual")`、`ocr_find(fast: true)` 或 `perceive(fast: true)` 走零落盘 `ScreenCaptureKit` 热帧通道。
2. **后台读写原生应用（备忘录、WPS、微信、记事本、资源管理器/访达等）**
   - 先调 `apps` 找到 `pid` -> `windows` 拿稳定 `wid` -> `find` / `tree` / `ocr_find` -> 调 `set` / `press` / `menu` / `scroll` / `drag`，连续多步优先用 `batch` 串联。
   - **WPS Office / PDF / 长文档视觉翻页铁律**：严禁反复点击微小滚动条箭头！直接调 `scroll(pid, direction: "down", pages: 1)`（PPT/PDF 严格按页跳转传 `mode: "page_key"`），再 `shot` 检查渲染效果。
   - **启动或重启桌面应用**：必须调用 `quiet_launch_app` / `quiet_restart_app`，严禁手工 `kill` + 直接拉起导致窗口抢焦点置顶。
3. **后台运行浏览器**
   - 常规网页自动化**直接调用 `quiet-browser`**（默认复用用户日常 Chrome/Edge 登录态，并在离屏专属窗口静默执行，无需先调 `quiet_start`，避免双开浏览器）；仅当需要全新隔离配置或未开启远程调试时才按需使用 `quiet_start` / `attach_host_browser(mode: "sandbox")`。需要保存高保真整页视觉快照时直接调 `screenshot(full_page: true)`。
4. **首次权限引导（macOS）**
   - 若 `quiet-mac` 的 `info` 显示 `accessibility: NOT granted`，调用 `info(prompt: true)` 弹出系统指引，在「系统设置 -> 隐私与安全性 -> 辅助功能 / 屏幕录制」勾选宿主应用即可实时生效。
