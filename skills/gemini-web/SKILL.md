---
name: gemini-web
description: 静默操控 Google Gemini 网页版（https://gemini.google.com/app，基于 quiet-display 虚拟屏 Chrome/Edge CDP 通道，跨 macOS 与 Windows），优先使用网页版以避免原生桌面端长时运行卡顿；在 macOS 上支持网页版不可用时自动降级到 gemini-desktop MCP。
---

# Gemini 网页版静默操控指南（`gemini-web` MCP，网页优先 + 桌面端降级）

通过 `gemini-web` MCP 提供的 10 个语义工具，可在不抢焦点、不碰系统剪贴板、不触发原生客户端高 CPU/卡死的情况下操控 `https://gemini.google.com/app`。

---

## 一、通道优先级策略（三级自动切换）

1. **第一优先：用户日常可见浏览器（`browser_mode: "host-first"` 默认）**：
   - 自动探测用户正在运行的日常 Chrome / Edge / Brave 的本地远程调试端口（兼容 Chrome 136+ `chrome://inspect/#remote-debugging` 的 `DevToolsActivePort` 直连与 `--remote-debugging-port=9222`）。
   - **直接复用主浏览器的 Google 登录态**，无需重新登录，且用户可随时切到该标签页实时查看生成进度；默认不抢切当前活动标签页、绝不重启或置顶主浏览器。
2. **第二优先：`quiet-display` 后台静默浏览器（`quiet`）**：
   - 若用户主浏览器未开启远程调试，自动回退到 `quiet-display` 管理的虚拟屏 Chrome/Edge（固定持久化 Profile，登录一次即可长期免登）。
3. **第三优先：macOS 原生 `gemini-desktop` 自动降级（`desktop_fallback`）**：
   - 当 `backend: "auto"`（默认）且网页版出现 `BROWSER_UNAVAILABLE`、`LOGIN_REQUIRED` 或超时时，若本机为 macOS 且存在 `bin/gemini-desktop-mcp`，自动降级调用原生桌面端并在结果中标注 `"backend": "desktop_fallback"` 与 `fallbackReason`。
4. **优先开启任务模式防拒答**：若在网页版普通对话中遇到「我是一个语言模型，这超出了我的设计用途」类拒答，在 macOS 上请改传 `backend: "desktop", mode: "task"`（或直接调用 `gemini-desktop`）开启原生「任务」按钮重试；通过 `gemini-web` 自动降级到桌面端时（非临时对话），默认已自动透传 `mode: "task"`。
5. **长驻内存防膨胀**：
   - 批量任务结束后可调用 `gemini_web_control(action: "close_tab")` 释放标签页内存；轻量纯查询可用 `temporary: true`（注：桌面端临时对话不支持「任务」按钮）。

---

## 二、10 个 MCP 工具速查表

| 工具名 | 作用 | 常用参数 |
| :--- | :--- | :--- |
| `gemini_web_status` | 检查网页版登录状态、当前模型、是否生成中、激活工具及降级通道可用性 | `backend`: `"auto"` \| `"web"` \| `"desktop"` |
| `gemini_web_open` | 在静默浏览器中打开或复用 `gemini.google.com/app` 标签页 | `url`; `new_tab`; `reload` |
| `gemini_web_new_chat` | 发起新对话或临时对话，可一步切模式/模型/开工具 | `temporary`; `mode`: `"task"`（桌面降级默认）\|`"chat"`; `model`; `tool`; `backend` |
| `gemini_web_set_model` | 模糊匹配切换网页版模型（如 `pro` / `thinking` / `flash` / `carbon` / `neon`） | `model`（必填）; `thinking`; `backend` |
| `gemini_web_set_tool` | 开启或取消网页版扩展工具 | `tool`: `"deep_research"` \| `"canvas"` \| `"image"` \| `"video"` \| `"music"` \| `"guided_learning"` \| `"none"` |
| `gemini_web_send` | 静默输入并提交提示词，可选等待完整 Markdown 回复或异步返回 | `prompt`（必填）; `submit`; `new_chat`; `temporary`; `mode`: `"task"`（桌面降级默认）\|`"chat"`; `model`; `tool`; `wait_for_reply`; `timeout_sec`; `save_to`; `backend` |
| `gemini_web_read_reply` | 直接从 DOM 无损提取最新回复为标准 Markdown（不动系统剪贴板） | `wait`; `timeout_sec`; `save_to`; `backend` |
| `gemini_web_control` | 控制生成或释放标签页内存 | `action`: `"stop"` \| `"regenerate"` \| `"scroll_bottom"` \| `"reload"` \| `"close_tab"` |
| `gemini_web_chats` | 列出或打开侧边栏历史对话、切换侧边栏 | `action`: `"list"` \| `"open"` \| `"toggle_sidebar"`; `title`; `url` |
| `gemini_web_upload` | 通过 CDP `DOM.setFileInputFiles` 静默上传本地文件（不弹系统文件框） | `file` 或 `files` |

---

## 三、首次使用引导（必读）

当 `gemini_web_status` 返回 `hostBrowserDetected: false` 或工具返回 `HOST_DEBUG_SETUP_REQUIRED` 时，**务必先提示用户完成下面一步授权，而不要让用户在无头/隐藏浏览器里重新登录一遍（既麻烦又看不到实时进度）**：
1. 在你日常使用的 Chrome 地址栏输入并打开：`chrome://inspect/#remote-debugging`
2. 勾选开启 **本地远程调试（Allow remote debugging for this browser instance）**（无需重启 Chrome，立即生效）；
3. 首次连接时，Chrome 窗口会弹出一次 **“允许远程调试？”** 确认框，点击 **允许** 后即可直接复用你已登录的 Google/Gemini 账号，并随时在自己的浏览器标签页实时查看生成进度。

> 如你明确不需要查看界面、希望完全隔离在后台运行，可显式传 `browser_mode: "quiet"` 使用 `quiet-display` 虚拟屏浏览器。
