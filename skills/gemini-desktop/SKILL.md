---
name: gemini-desktop
description: "[macOS only — 降级/原生专属通道，常规场景优先使用 gemini-web MCP] 静默操控原生 macOS Gemini 桌面端（com.google.GeminiMacOS），完整封装对话模式、任务模式、云端电脑（远程浏览器）、屏幕共享、模型与思考强度切换、Deep Research、Canvas、多媒体生成、附件/文件夹接入、定时任务、Gems、迷你对话、生成控制与无损 Markdown 回复读取，并内置 NSMenu 虚拟屏自动防置顶护盾。"
---

# Gemini Desktop 静默全能力操控技能（`gemini-desktop` · macOS 降级与原生专属通道）

> **优先级说明（Web First）**：常规问答、代码分析、Deep Research、Canvas、文件上传等请**优先使用 `gemini-web` MCP**（基于静默浏览器的网页版，避免原生客户端长时运行高 CPU/卡顿及桌面点击拦截）。仅当 `gemini-web` 不可用（自动降级）或明确需要原生桌面端专属能力（任务模式本地文件夹挂载、屏幕共享、迷你对话）时，再使用本技能。

> **平台边界（Platform Scope）**：本技能仅适用于已安装原生 `Gemini.app`（`com.google.GeminiMacOS`）且已注册 `gemini-desktop` MCP 的 **macOS** 环境。在 **Windows** 或未启用 `gemini-desktop` MCP 的环境中请完全忽略本技能。

本技能驱动 `quiet-computer-use` 插件内置的可选 **`gemini-desktop`** MCP Server（`bin/gemini-desktop-mcp`，由 macOS `scripts/install.sh` 检测到 `Gemini.app` 后自动启用），底层基于原生 macOS `AXUIElement` + `_AXUIElementGetWindow` + `AXMenuBar` + 原子剪贴板快照 + `QuietVirtualDisplay` 自动防置顶护盾，零打扰操控原生 **Google Gemini macOS 桌面应用（`com.google.GeminiMacOS`）**。

## 一、核心原则与零置顶保障机制

1. **为什么之前偶尔出现 Gemini 顶到最上层？以及如何彻底根治**
   - 经 200Hz CoreGraphics WindowServer 实测确认：当 `Gemini.app` 留在**主屏后台**时，触发原生 AppKit `NSMenu` 的按钮（如 `附加 (+)`、`共享屏幕`、`更多`）会弹出 `layer=101` 菜单并顺带把 `Gemini` 主窗口（`layer=0`）永久提升到主屏最顶层（即使 `frontmost` 未变）。
   - **内置自动虚拟屏防置顶护盾**：当 `Gemini.app` 不在前台却停留在主屏时，调用任何会触发 `NSMenu` 或模态弹窗的操作（`gemini_set_tool` 开启工具、`gemini_attach`、`gemini_screen_share` 选窗/框选、`gemini_navigate` 进入 `gems`/`videos`/`settings`、`gemini_window_mode` 开启迷你对话）前，MCP 会**自动将 Gemini 静默迁入斜对角 `QuietVirtualDisplay`**（若虚拟屏未开则自动拉起 `vdisplay`），再执行菜单点击——主屏 **0 帧置顶、0 帧弹窗侵入、0 帧抢焦点**。
   - 同时写入 `/tmp/quiet-win-parked-<uid>-<pid>`，用户随时点击 Dock 图标、`Cmd+Tab` 或画中画主体仍可一键拉回主屏；若当前用户正在前台查看 Gemini（`frontmost == Gemini`），护盾绝不会把窗口从用户眼前拽走。
2. **默认优先开启「任务」按钮（`mode: "task"`）**：在普通对话（`chat`）模式下，Gemini 偶尔会对复杂/代理类请求回复「我是一个语言模型，这超出了我的设计用途」。因此**发起新会话与发送提示词时默认优先使用非临时对话并开启「任务」按钮（`mode: "task"`）**——`gemini_new_chat` 与 `gemini_send` 在未显式传 `mode` 且 `temporary: false` 时会自动优先点击「任务」按钮；仅在明确要求纯对话或临时无痕对话时才传 `mode: "chat"` 或 `temporary: true`。
3. **高阶模型优先**：执行架构分析、底层排障、方案设计或代码评审时，默认选用 `model: "carbon", thinking: "high"` 或 `model: "neon", thinking: "high"` / `"medium"`，避免用 `hydrogen` 处理复杂任务。
4. **长思考异步读取**：复杂问题用 `gemini_send(..., wait_for_reply: false)` 异步提交，随后用 `gemini_read_reply(wait: false, save_to: "<path>")` 拉取无损 Markdown；需提前出结论可调 `gemini_control_generation(action: "answer_now")`。
5. **临时对话与任务模式取舍**：临时对话（`temporary: true`）界面没有「任务」模式开关；若任务需要避免语言模型拒答或使用本地文件夹/多步执行，请保持 `temporary: false` 以启用「任务」模式。

---

## 二、15 个 MCP 工具速查表

### 1. 状态与生命周期
| 工具名 | 作用 | 常用参数 |
| :--- | :--- | :--- |
| `gemini_status` | 获取实时完整状态：`running`、`pid`、精确 `wid`、`virtualDisplay`、`mode`（`chat`/`task`）、`model`、`thinking`、`hasActiveToolPill`、`generating`、`canAnswerNow` | 无 |
| `gemini_launch` | 借助同目录 `quietwin` 零置顶启动或原子重启 `Gemini.app` | `confine`: `true`（默认，压入虚拟屏）或 `false`（主屏后台层）；`restart`: `true`/`false` |

### 2. 对话、模式、模型与思考强度
| 工具名 | 作用 | 常用参数 |
| :--- | :--- | :--- |
| `gemini_new_chat` | 发起新对话或临时对话，可一步指定模式（非临时对话默认自动优先开启 `task` 任务模式）、模型、思考强度与工具 | `temporary`；`mode`: `"task"`（默认）/`"chat"`；`model`: `"auto"`/`"hydrogen"`/`"neon"`/`"carbon"`；`thinking`: `"low"`/`"medium"`/`"high"`；`tool` |
| `gemini_set_mode` | 精确切换**对话模式（`chat`）**与**任务模式（`task`）**（仅严格匹配按钮主标题，绝不误触搜索框） | `mode`: `"chat"` 或 `"task"` |
| `gemini_set_model` | 静默切换模型与思考强度（仅搜索模型选择按钮子树的弹层项，自动等待 SwiftUI 动画收敛） | `model`: `"auto"` \| `"hydrogen"` \| `"neon"` \| `"carbon"`；`thinking`: `"low"` \| `"medium"` \| `"high"` |

### 3. 云端电脑、扩展工具、附件与屏幕共享（全自带防置顶护盾）
| 工具名 | 作用 | 常用参数 |
| :--- | :--- | :--- |
| `gemini_set_tool` | 开启或清除扩展工具（开启前自动触发虚拟屏防置顶护盾） | `tool`: `"remote_browser"` / `"cloud_computer"`（云端电脑/远程浏览器，对话与任务模式均支持）\| `"deep_research"` \| `"canvas"` \| `"image"` \| `"video"` \| `"music"` \| `"guided_learning"` \| `"personalization"` \| `"none"` |
| `gemini_attach` | 触发附件与上下文接入（自带防置顶护盾） | `source`: `"file"` \| `"drive"` \| `"photos"` \| `"camera"` \| `"notebook"` \| `"maps"` \| `"folder"`（任务模式本地文件夹） |
| `gemini_screen_share` | 查询或操控**共享屏幕**（选窗/框选自带防置顶护盾） | `action`: `"status"` \| `"select_window"` \| `"select_region"` |

### 4. 静默提问、无损 Markdown 读取与生成控制
| 工具名 | 作用 | 常用参数 |
| :--- | :--- | :--- |
| `gemini_send` | 静默写入并提交提示词（支持 `@` 提及关联应用/Skill），可选一步新建对话/切模式/切模型/开工具，支持同步或异步及 `save_to` 落盘 | `prompt`（必填）；`submit`；`new_chat`；`temporary`；`mode`；`model`；`thinking`；`tool`；`wait_for_reply`；`timeout_sec`；`save_to` |
| `gemini_read_reply` | 点击 `Copy response` 无损读取完整 Markdown（自动原子快照并完整恢复用户剪贴板所有数据类型，失败时降级静音 Vision OCR） | `wait`；`timeout_sec`；`save_to`；`include_ocr_fallback` |
| `gemini_control_generation` | 生成控制 | `action`: `"answer_now"`（立即回答）\| `"stop"`（停止生成）\| `"regenerate"`（重新生成）\| `"scroll_bottom"`（滚动到底部） |

### 5. 侧边栏、导航、窗口形态与全菜单
| 工具名 | 作用 | 常用参数 |
| :--- | :--- | :--- |
| `gemini_chats` | 管理侧边栏历史对话 | `action`: `"list"` \| `"open"`（配合 `title` 子串）\| `"search"` \| `"filter"` \| `"toggle_sidebar"` |
| `gemini_navigate` | 导航至功能板块（`gems`/`videos`/`settings` 自带防置顶护盾） | `section`: `"library"` \| `"images"` \| `"scheduled"` \| `"student"` \| `"gems"` \| `"videos"` \| `"new_notebook"` \| `"settings"` |
| `gemini_window_mode` | 窗口隔离/召回与桌面形态切换 | `action`: `"confine_virtual"`（静默迁入虚拟屏）\| `"bring_to_main"`（安全拉回主屏）\| `"toggle_mini"` \| `"open_mini"` \| `"toggle_antigravity"` \| `"reload"` |
| `gemini_menu` | 枚举或后台静默执行全部 90+ 菜单栏命令 | 留空列出全部路径；传 `click_path`（如 `"编辑 > 下一个模型"`）静默执行 |
