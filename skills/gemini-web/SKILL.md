---
name: gemini-web
description: 静默操控 Google Gemini 网页版（https://gemini.google.com/app，基于 quiet-display 虚拟屏 Chrome/Edge CDP 通道，跨 macOS 与 Windows），优先使用网页版以避免原生桌面端长时运行卡顿；在 macOS 上支持网页版不可用时自动降级到 gemini-desktop MCP。
---

# Gemini 网页版静默操控指南（`gemini-web` MCP，网页优先 + 桌面端降级）

通过 `gemini-web` MCP 提供的 10 个语义工具，可在不抢焦点、不碰系统剪贴板、不触发原生客户端高 CPU/卡死的情况下操控 `https://gemini.google.com/app`。

---

## 一、通道优先级策略

1. **网页版优先（默认 `backend: "auto"`）**：
   - 所有对话、模型切换、Deep Research / Canvas / 图片视频生成、无损 Markdown 读取、静默文件上传均优先走 `gemini-web`（复用 `quiet-display` 管理的后台有头 Chrome/Edge）。
   - 相比原生桌面端，网页版由 Chrome 统一做内存与垃圾回收，绝不会挂载系统级全局快捷键/辅助功能钩子导致桌面点不动。
2. **桌面端自动降级（仅 macOS）**：
   - 当 `backend: "auto"`（默认）且网页版出现 `BROWSER_UNAVAILABLE`、`LOGIN_REQUIRED`（未登录 Google 账号）或页面超时时，若本机已安装 `bin/gemini-desktop-mcp` 且 `GEMINI_WEB_DESKTOP_FALLBACK=1`，`gemini-web` 会自动通过 stdio JSON-RPC 降级调用 `gemini-desktop` 对应工具，并在返回结果中标注 `"backend": "desktop_fallback"` 与 `fallbackReason`。
   - 若需要原生桌面端专属功能（如本地文件夹挂载、屏幕共享、原生任务模式），可显式传 `backend: "desktop"` 或直接调用 `gemini-desktop` MCP。
3. **长驻内存防膨胀**：
   - 一次性查询优先 `temporary: true`；批量任务结束后可调用 `gemini_web_control(action: "close_tab")` 释放标签页内存。

---

## 二、10 个 MCP 工具速查表

| 工具名 | 作用 | 常用参数 |
| :--- | :--- | :--- |
| `gemini_web_status` | 检查网页版登录状态、当前模型、是否生成中、激活工具及降级通道可用性 | `backend`: `"auto"` \| `"web"` \| `"desktop"` |
| `gemini_web_open` | 在静默浏览器中打开或复用 `gemini.google.com/app` 标签页 | `url`; `new_tab`; `reload` |
| `gemini_web_new_chat` | 发起新对话或临时对话，可一步切模型/开工具 | `temporary`; `model`; `tool`; `backend` |
| `gemini_web_set_model` | 模糊匹配切换网页版模型（如 `pro` / `thinking` / `flash` / `carbon` / `neon`） | `model`（必填）; `thinking`; `backend` |
| `gemini_web_set_tool` | 开启或取消网页版扩展工具 | `tool`: `"deep_research"` \| `"canvas"` \| `"image"` \| `"video"` \| `"music"` \| `"guided_learning"` \| `"none"` |
| `gemini_web_send` | 静默输入并提交提示词，可选等待完整 Markdown 回复或异步返回 | `prompt`（必填）; `submit`; `new_chat`; `temporary`; `model`; `tool`; `wait_for_reply`; `timeout_sec`; `save_to`; `backend` |
| `gemini_web_read_reply` | 直接从 DOM 无损提取最新回复为标准 Markdown（不动系统剪贴板） | `wait`; `timeout_sec`; `save_to`; `backend` |
| `gemini_web_control` | 控制生成或释放标签页内存 | `action`: `"stop"` \| `"regenerate"` \| `"scroll_bottom"` \| `"reload"` \| `"close_tab"` |
| `gemini_web_chats` | 列出或打开侧边栏历史对话、切换侧边栏 | `action`: `"list"` \| `"open"` \| `"toggle_sidebar"`; `title`; `url` |
| `gemini_web_upload` | 通过 CDP `DOM.setFileInputFiles` 静默上传本地文件（不弹系统文件框） | `file` 或 `files` |

---

## 三、首次登录提示

若 `gemini_web_status` 返回 `loginRequired: true`：
- 方式 1：将静默浏览器临时拉回主屏（`quiet_release_app`）登录一次 Google 账号，之后即可长期复用登录态 Cookie；
- 方式 2：保持 `backend: "auto"`，在 macOS 上会自动平滑降级至 `gemini-desktop`。
