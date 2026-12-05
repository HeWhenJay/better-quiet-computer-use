---
name: quiet-computer-use
description: Zero-intrusion silent macOS & Windows Computer Use and invisible virtual-display / off-screen GUI & browser automation. Use whenever operating native desktop apps, menus, windows, local OCR screenshots, or running background headful Chrome/Edge/GUI apps without stealing focus, mouse cursor, or keyboard input.
---

# Quiet Computer Use（零打扰 macOS / Windows 桌面与沙盒控制指南）

本技能驱动 `quiet-computer-use` 插件内置的三大 MCP 服务（以及 Windows 下的 `quiet-cursor.exe` 穿透覆层与画中画守护进程），在 macOS 与 Windows 上实现零打扰 Computer Use：不抢焦点、不弹控制台黑框、不动物理鼠标、不占全局键盘通道。

## 一、三大 MCP 服务分工

### 1. 原生桌面无障碍静默控制（macOS 为 `quiet-mac`，Windows 为 `quiet-win`）
基于零第三方依赖原生二进制（macOS `bin/quiet-mac` 提供 9 个核心工具；Windows `bin/quiet-win.exe` + `bin/quiet-cursor.exe` 提供全部 16 个工具）：
- **双平台核心工具（`quiet-mac` & `quiet-win`）**：
  - `info(prompt?)`：检查运行环境、无障碍/UIA 状态、本地离线 OCR 语言与光标管道路径。Windows 普通权限进程受 UIPI 限制无法操控以管理员身份运行的提权窗口。
  - `apps()`：列出当前运行的桌面应用、`pid`、程序标识与前台状态（绝不激活任何应用）。
  - `windows(pid)`：列出目标 `pid` 的窗口、`wid`（macOS `CGWindowID` / Windows `HWND`）、坐标与尺寸（Windows 额外标注 `cloaked` 状态）。
  - `tree(pid, window?, limit?, depth?, interactive_only?)`：导出目标窗口紧凑控件树并分配 `@a1, @a2...` 引用。Windows 建议将 `windows` 返回的 `wid`（`HWND`）传入 `window` 以获得跨调用稳定定位。
  - `press(ref?, pid?, window?, x?, y?, coord_space?, action?, button?, click_count?, fallback_click?, expect?)`：原地触发无障碍/UIA 动作；Windows 额外支持离屏 `ScrollIntoView`、`expect` 防误点校验及窗口级后台坐标点击回退（严禁置顶与抢焦点动作）。
  - `set(ref, text)`：直接写入控件值（macOS `AXValue`；Windows `ValuePattern` 加 `WM_SETTEXT` 兜底并自动回读校验）。
  - `menu(pid, window?, click_path?)`：不传 `click_path` 时列出菜单栏路径；传入如 `"File > Save"` 或 `"文件 > 保存"` 时直接在后台触发菜单命令。
  - `scroll(ref?, pid?, window?, direction?, amount?, axis?, pixels?, to?, mode?, x?, y?, coord_space?)`：静默滚动（`quiet-mac` 支持 `ref?`、`to?`、`direction?`；`quiet-win` 支持 `mode: "uia"`、`"wheel"` 的 `amount?`/`axis?`/`pixels?` 及 `"page_key"` 窗口级翻页键）。
  - `shot(pid, window?, path?, ocr?, ocr_boxes?)`：静音截取单个后台或屏外窗口。读取终端、画布或无 UIA 文本界面时请直接传 `ocr: true`（Windows 传 `ocr_boxes: true` 可获取每行文字物理坐标框）走系统本地离线 OCR。
- **Windows 增强工具（`quiet-win`）**：
  - `find(pid, window?, query, role?, limit?)`：按视口内可见优先、精确匹配优先快速检索目标控件并返回 `@aN`。
  - `ocr_find(pid, window?, query, match_index?, resolve_ax?, highlight?, limit?)`：面向终端、画布与自绘界面，对静默窗口截图做空白/标点容错离线 OCR 匹配，换算物理屏幕坐标并反查 `@aN` 引用（支持 `match_index` 消歧同名文本，0 命中时附视口文本摘要）。
  - `drag(pid?, window?, from_ref?, to_ref?, from_x?, from_y?, to_x?, to_y?, dx?, dy?, coord_space?, hold_ms?, duration_ms?, steps?)`：零焦点抢占后台拖拽。对 `RangeValuePattern` 滑块优先直接更新控件值，自绘画布走窗口级平滑步进消息（中途急停自动补发按键释放；网页拖拽请使用 `quiet-browser`）。
  - `batch(pid?, window?, steps, stop_on_error?, step_delay_ms?)`：单次调用顺序执行最多 50 步操作，支持 `find`/`ocr_find` 绑定局部 `$var` 引用供后续步骤复用，每步前实时检查急停哨兵。
  - `cursor(...)`：控制穿透 AI 光标与无焦点状态胶囊（`layer_mode: "window" | "always_top"`；胶囊支持无激活拖拽移动记忆位置、一键「隐藏顶栏」与空闲自动收起，可通过 `show_status` 或 `reset_status_position` 配置）。
  - `pip(...)`：控制多窗口实时画中画预览。默认 `mode: "auto"`（当 Agent 操控后台或屏外沙盒窗口时，自动在屏幕右下角弹出非激活小窗预览，悬停或固定时常驻，空闲 `35` 秒自动收起；支持单窗与双列网格切换，以及 `bring_to_main` / `send_to_virtual` 一键拉回主屏或移回沙盒）。
  - `control(action?, reason?, target?)`：查询安全状态、触发或解除跨进程全局急停（`abort` / `resume`，近期活动 8 秒内亦支持双击 `ESC` 急停）、管理密码管理器等敏感应用保护规则（`allow_app` / `block_app` / `guard_on` / `guard_off`）。

### 2. `quiet-display`（虚拟显示器 / 屏外安全沙盒 + 任务栏自动召回）
- macOS：创建置于物理屏幕右下对角偏移 `(maxRightX + 120, maxBottomY + 120)` 的 `CGVirtualDisplay`。
- Windows：免驱动启用虚拟桌面包围盒外的「屏外安全坐标沙盒」，当用户在任务栏点击受控图标或 `Alt+Tab` 切换时，`quietwin watchdisp` 通过前台激活与最小化双边沿检测自动将窗口居中拉回主屏并暂停强拽（方便扫码或人工接管），点画中画 **`移回沙盒`** 或再次调用 `quiet_confine_app` 即可恢复隔离。
- 核心工具：
  - `quiet_status()` / `quiet_check()`：检查沙盒安全坐标、浏览器 `browserKind`、60fps 渲染健康度、暂停状态及前台完整性。
  - `quiet_start(browser?, url?, size?, profile?)` / `quiet_stop()`：启动或关闭沙盒内的常驻有头浏览器，支持 `browser: "auto" | "chrome" | "edge"` 一键切换（切换时自动停止旧守护并隔离 `edge-profile`）。
  - `quiet_launch_app(app, args?)`：无焦点启动任意桌面应用并关入沙盒持续守护。
  - `quiet_confine_app(target)` / `quiet_release_app(target)`：将已运行应用关入沙盒（自动清除暂停标记），或解除守护移回主屏。

### 3. `quiet-browser`（常驻静默有头 Chrome / Edge 可信 CDP 控制）
自动挂载 `quiet-display` 维护的有头 Chrome 或 Edge（`visibilityState = "visible"`，60fps 渲染，主屏 0 像素打扰）：
- 标准工作流：`navigate` -> `snapshot`（获取 `@e1, @e2...`）-> `click`（可信 CDP 点击 + 5 点避遮挡校验，支持坐标、左右中键与双击） / `type` / `press` / `scroll`（支持 `pages?` / `pixels?`，内层滚动容器感知 + 可信 `mouseWheel`） / `drag`（可信 CDP 缓动按住拖拽） / `screenshot`（CDP `Page.captureScreenshot` 原生亮白网页截图，支持 `full_page`） / `batch`（最多 50 步串联与 `$var` 绑定） / `eval` / `tabs`。

## 二、典型使用范式

1. **后台读写原生桌面应用**
   - 先调 `apps` 找 `pid` -> `windows` 拿 `wid` -> Windows 下优先用 `find` / `ocr_find`（macOS 用 `tree` / `shot(ocr: true)`）-> Windows 多步连续交互优先用 `batch` 串联 `set` / `press` / `scroll` / `drag`。
2. **后台运行浏览器或新开 GUI 软件**
   - 浏览器自动化先调 `quiet_start(browser: "edge")`（或默认 `"auto"`），再用 `quiet-browser` 操作页面；桌面软件先调 `quiet_launch_app` 关入沙盒，再用 `quiet-win` / `quiet-mac` 原地操控，Windows 下右下角非激活画中画会自动弹出展示实时进展并在空闲 35 秒后自动收起。
