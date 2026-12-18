#!/usr/bin/env node
/**
 * fast-brain.mjs — Universal model-agnostic Fast-Brain adapter, Tiered Safety Gate,
 * Gemini 4 Live bidirectional WebSocket session, Desktop MCP bridge, and end-of-task
 * non-intrusive acceleration hint tracker for `better-quiet-computer-use`.
 *
 * Design principles:
 *  - Zero vendor lock-in & zero external npm dependencies.
 *  - Default 100% pass-through to the host Agent's main model when unconfigured.
 *  - Supports OpenAI-compatible APIs (OpenAI/OpenRouter/Groq/Cerebras/DeepSeek/Bailian/
 *    LM Studio/MLX/vLLM), Google Gemini REST, Google Gemini 4 Live (`gemini-4-live`
 *    over wss:// BidiGenerateContent), Anthropic Messages API, and local Ollama.
 *  - Hard-coded Tiered Safety Gate:
 *      * L3_HARD_BLOCK: payment, transfer, checkout, permanent delete, system security/credentials
 *        -> ALWAYS blocked and handed back to main model / user confirmation.
 *      * L2_BUSINESS_WRITE: submit, send, apply, greet, publish, soft delete
 *        -> Allowed only when `allowBusinessActions === true` (user explicitly instructed it),
 *           otherwise paused for confirmation.
 *      * L1_SAFE: navigate, click read-only links, scroll, filter, draft search text, wait.
 *  - Global double-ESC abort sentinel checked before/after every inference & action.
 */

import { spawn } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import {
  BIN_DIR,
  IS_WIN,
  PLUGIN_ROOT,
  connectWs,
  fastBrainConfigPath,
  readAbortSentinel,
  sendCursorIpc,
} from "./platform.mjs";

const VISION_MODEL_HINT_RE =
  /vl|vision|gemma3|gemma4|llava|minicpm|internvl|pixtral|qwen2\.5-?vl|qwen3-?vl|omni|gpt-4o|gpt-5|gpt-6|claude|gemini|mistral-small-?3/i;

const PROVIDER_DEFAULTS = {
  openai: {
    baseUrl: "https://api.openai.com/v1",
    apiKeyEnv: "OPENAI_API_KEY",
    defaultModel: "gpt-4o-mini",
  },
  openrouter: {
    baseUrl: "https://openrouter.ai/api/v1",
    apiKeyEnv: "OPENROUTER_API_KEY",
    defaultModel: "google/gemini-2.5-flash",
  },
  groq: {
    baseUrl: "https://api.groq.com/openai/v1",
    apiKeyEnv: "GROQ_API_KEY",
    defaultModel: "meta-llama/llama-4-scout-17b-16e-instruct",
  },
  cerebras: {
    baseUrl: "https://api.cerebras.ai/v1",
    apiKeyEnv: "CEREBRAS_API_KEY",
    defaultModel: "llama3.1-8b",
  },
  gemini: {
    baseUrl: "https://generativelanguage.googleapis.com/v1beta",
    apiKeyEnv: "GEMINI_API_KEY",
    defaultModel: "gemini-2.5-flash",
  },
  "gemini-live": {
    baseUrl: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent",
    apiKeyEnv: "GEMINI_API_KEY",
    defaultModel: "gemini-4-live",
  },
  anthropic: {
    baseUrl: "https://api.anthropic.com/v1",
    apiKeyEnv: "ANTHROPIC_API_KEY",
    defaultModel: "claude-3-5-haiku-latest",
  },
  ollama: {
    baseUrl: "http://127.0.0.1:11434",
    apiKeyEnv: "",
    defaultModel: "qwen2.5vl:7b",
  },
  lmstudio: {
    baseUrl: "http://127.0.0.1:1234/v1",
    apiKeyEnv: "",
    defaultModel: "local-model",
  },
  mlx: {
    baseUrl: "http://127.0.0.1:8080/v1",
    apiKeyEnv: "",
    defaultModel: "local-model",
  },
};

const VALID_PROVIDERS = new Set(Object.keys(PROVIDER_DEFAULTS));

export function normalizeProvider(raw) {
  const s = String(raw || "").trim().toLowerCase();
  if (!s) return "";
  if (s === "openai-compatible" || s === "openai_compatible" || s === "custom") return "openai";
  if (s === "google" || s === "google-gemini") return "gemini";
  if (s === "gemini_live" || s === "live") return "gemini-live";
  if (s === "claude") return "anthropic";
  if (s === "lm-studio" || s === "lm_studio") return "lmstudio";
  return VALID_PROVIDERS.has(s) ? s : "openai";
}

function maskSecret(val) {
  const s = String(val || "");
  if (!s) return "";
  if (s.length <= 8) return "****";
  return `${s.slice(0, 4)}...${s.slice(-4)}`;
}

/* ----------------------------------------------------------- Config Store --- */

export function readFastBrainConfig() {
  const cfgPath = fastBrainConfigPath();
  let fileCfg = null;
  if (existsSync(cfgPath)) {
    try {
      fileCfg = JSON.parse(readFileSync(cfgPath, "utf8"));
    } catch {}
  }

  const envProvider = normalizeProvider(process.env.QUIET_FAST_BRAIN_PROVIDER || "");
  const envModel = String(process.env.QUIET_FAST_BRAIN_MODEL || "").trim();
  const envBaseUrl = String(process.env.QUIET_FAST_BRAIN_BASE_URL || "").trim();
  const envApiKey = String(process.env.QUIET_FAST_BRAIN_API_KEY || "").trim();

  const provider = envProvider || normalizeProvider(fileCfg?.provider || "");
  const model = envModel || String(fileCfg?.model || "").trim();
  const defaults = PROVIDER_DEFAULTS[provider] || {};
  const baseUrl = envBaseUrl || String(fileCfg?.baseUrl || defaults.baseUrl || "").trim();
  const apiKeyEnv = String(fileCfg?.apiKeyEnv || defaults.apiKeyEnv || "").trim();
  const rawApiKey =
    envApiKey ||
    String(fileCfg?.apiKey || "").trim() ||
    (apiKeyEnv ? String(process.env[apiKeyEnv] || "").trim() : "") ||
    (provider === "gemini" || provider === "gemini-live"
      ? String(process.env.GEMINI_API_KEY || process.env.GOOGLE_API_KEY || "").trim()
      : "");

  const configured = Boolean(provider && model);
  return {
    configured,
    configPath: cfgPath,
    provider,
    model,
    baseUrl,
    apiKeyEnv,
    apiKey: rawApiKey,
    hasApiKey: Boolean(rawApiKey) || provider === "ollama" || provider === "lmstudio" || provider === "mlx",
    maxSteps: Number(fileCfg?.maxSteps || 12),
    timeoutSec: Number(fileCfg?.timeoutSec || 45),
    source: envProvider || envModel ? "env" : fileCfg ? "file" : "none",
  };
}

export function sanitizeFastBrainConfig(cfg) {
  return {
    configured: Boolean(cfg.configured),
    configPath: cfg.configPath,
    source: cfg.source,
    provider: cfg.provider || null,
    model: cfg.model || null,
    baseUrl: cfg.baseUrl || null,
    apiKeyEnv: cfg.apiKeyEnv || null,
    apiKeyPresent: Boolean(cfg.hasApiKey),
    apiKeyMasked: cfg.apiKey ? maskSecret(cfg.apiKey) : null,
    maxSteps: cfg.maxSteps,
    timeoutSec: cfg.timeoutSec,
  };
}

export function saveFastBrainConfig({
  provider,
  model,
  base_url,
  baseUrl,
  api_key,
  apiKey,
  api_key_env,
  apiKeyEnv,
  max_steps,
  timeout_sec,
} = {}) {
  const normProvider = normalizeProvider(provider);
  if (!normProvider) {
    throw new Error(
      `provider is required (${Object.keys(PROVIDER_DEFAULTS).join(" | ")})`
    );
  }
  const defaults = PROVIDER_DEFAULTS[normProvider] || {};
  const resolvedModel = String(model || defaults.defaultModel || "").trim();
  if (!resolvedModel) throw new Error("model is required");

  const resolvedBaseUrl = String(base_url || baseUrl || defaults.baseUrl || "").trim();
  const resolvedKeyEnv = String(api_key_env || apiKeyEnv || defaults.apiKeyEnv || "").trim();
  const resolvedKey = String(api_key || apiKey || "").trim();

  const payload = {
    version: 1,
    provider: normProvider,
    model: resolvedModel,
    baseUrl: resolvedBaseUrl,
    apiKeyEnv: resolvedKeyEnv,
    ...(resolvedKey ? { apiKey: resolvedKey } : {}),
    maxSteps: Math.max(2, Math.min(30, Number(max_steps || 12) || 12)),
    timeoutSec: Math.max(10, Math.min(180, Number(timeout_sec || 45) || 45)),
    updatedAt: new Date().toISOString(),
  };

  const cfgPath = fastBrainConfigPath();
  mkdirSync(dirname(cfgPath), { recursive: true, mode: IS_WIN ? undefined : 0o700 });
  writeFileSync(cfgPath, JSON.stringify(payload, null, 2) + "\n", {
    encoding: "utf8",
    mode: IS_WIN ? undefined : 0o600,
  });
  if (!IS_WIN) {
    try { chmodSync(cfgPath, 0o600); } catch {}
  }
  return sanitizeFastBrainConfig(readFastBrainConfig());
}

export function clearFastBrainConfig() {
  const cfgPath = fastBrainConfigPath();
  if (existsSync(cfgPath)) {
    rmSync(cfgPath, { force: true });
  }
  return sanitizeFastBrainConfig(readFastBrainConfig());
}

export function resolveEffectiveConfig(overrides = {}) {
  const base = readFastBrainConfig();
  const overrideProvider = normalizeProvider(overrides.provider || "");
  const overrideModel = String(overrides.model || "").trim();
  const provider = overrideProvider || base.provider;
  const defaults = PROVIDER_DEFAULTS[provider] || {};
  const model = overrideModel || (overrideProvider && overrideProvider !== base.provider ? defaults.defaultModel : base.model);
  const baseUrl =
    String(overrides.base_url || overrides.baseUrl || "").trim() ||
    (overrideProvider && overrideProvider !== base.provider ? defaults.baseUrl : base.baseUrl) ||
    defaults.baseUrl ||
    "";
  const apiKeyEnv = String(overrides.api_key_env || base.apiKeyEnv || defaults.apiKeyEnv || "").trim();
  const apiKey =
    String(overrides.api_key || overrides.apiKey || "").trim() ||
    (overrideProvider && overrideProvider !== base.provider
      ? (apiKeyEnv ? String(process.env[apiKeyEnv] || "").trim() : "")
      : base.apiKey) ||
    (apiKeyEnv ? String(process.env[apiKeyEnv] || "").trim() : "") ||
    (provider === "gemini" || provider === "gemini-live"
      ? String(process.env.GEMINI_API_KEY || process.env.GOOGLE_API_KEY || "").trim()
      : "");
  const isLocal = provider === "ollama" || provider === "lmstudio" || provider === "mlx" || /^https?:\/\/(127\.0\.0\.1|localhost)(:\d+)?/i.test(baseUrl);

  return {
    configured: Boolean(provider && model),
    provider,
    model,
    baseUrl,
    apiKeyEnv,
    apiKey,
    hasApiKey: Boolean(apiKey) || isLocal,
    isLocal,
    maxSteps: Math.max(1, Math.min(30, Number(overrides.max_steps || base.maxSteps || 12) || 12)),
    timeoutSec: Math.max(8, Math.min(180, Number(overrides.timeout_sec || base.timeoutSec || 45) || 45)),
  };
}

/* ----------------------------------------------------------- Local Probe --- */

async function fetchJsonFast(url, timeoutMs = 1200) {
  try {
    const res = await fetch(url, { signal: AbortSignal.timeout(timeoutMs) });
    if (!res.ok) return null;
    return await res.json();
  } catch {
    return null;
  }
}

export async function probeAvailableFastModels() {
  const current = sanitizeFastBrainConfig(readFastBrainConfig());

  const [ollamaRes, lmStudioRes, mlxRes] = await Promise.all([
    fetchJsonFast("http://127.0.0.1:11434/api/tags", 1200),
    fetchJsonFast("http://127.0.0.1:1234/v1/models", 1200),
    fetchJsonFast("http://127.0.0.1:8080/v1/models", 1200),
  ]);

  const localCandidates = [];
  if (ollamaRes && Array.isArray(ollamaRes.models)) {
    for (const m of ollamaRes.models) {
      const name = String(m.name || m.model || "").trim();
      if (!name) continue;
      localCandidates.push({
        provider: "ollama",
        model: name,
        baseUrl: "http://127.0.0.1:11434",
        visionLikely: VISION_MODEL_HINT_RE.test(name),
        cost: "free-local",
      });
    }
  }
  if (lmStudioRes && Array.isArray(lmStudioRes.data)) {
    for (const m of lmStudioRes.data) {
      const id = String(m.id || "").trim();
      if (!id) continue;
      localCandidates.push({
        provider: "lmstudio",
        model: id,
        baseUrl: "http://127.0.0.1:1234/v1",
        visionLikely: VISION_MODEL_HINT_RE.test(id),
        cost: "free-local",
      });
    }
  }
  if (mlxRes && Array.isArray(mlxRes.data)) {
    for (const m of mlxRes.data) {
      const id = String(m.id || "").trim();
      if (!id) continue;
      localCandidates.push({
        provider: "mlx",
        model: id,
        baseUrl: "http://127.0.0.1:8080/v1",
        visionLikely: VISION_MODEL_HINT_RE.test(id),
        cost: "free-local",
      });
    }
  }

  const cloudEnvReady = [];
  const envChecks = [
    { env: "GEMINI_API_KEY", providers: ["gemini", "gemini-live"], suggestedModels: ["gemini-2.5-flash", "gemini-4-live"] },
    { env: "GOOGLE_API_KEY", providers: ["gemini", "gemini-live"], suggestedModels: ["gemini-2.5-flash", "gemini-4-live"] },
    { env: "OPENAI_API_KEY", providers: ["openai"], suggestedModels: ["gpt-4o-mini", "gpt-5-mini"] },
    { env: "OPENROUTER_API_KEY", providers: ["openrouter"], suggestedModels: ["google/gemini-2.5-flash", "openai/gpt-4o-mini"] },
    { env: "ANTHROPIC_API_KEY", providers: ["anthropic"], suggestedModels: ["claude-3-5-haiku-latest"] },
    { env: "GROQ_API_KEY", providers: ["groq"], suggestedModels: ["meta-llama/llama-4-scout-17b-16e-instruct"] },
    { env: "CEREBRAS_API_KEY", providers: ["cerebras"], suggestedModels: ["llama3.1-8b"] },
  ];
  const seenEnv = new Set();
  for (const item of envChecks) {
    if (process.env[item.env] && String(process.env[item.env]).trim() && !seenEnv.has(item.env)) {
      seenEnv.add(item.env);
      cloudEnvReady.push({
        apiKeyEnv: item.env,
        providers: item.providers,
        suggestedModels: item.suggestedModels,
      });
    }
  }

  return {
    current,
    localModelsFound: localCandidates,
    cloudEnvKeysDetected: cloudEnvReady,
    supportedProviders: Object.keys(PROVIDER_DEFAULTS),
    usageNote:
      "未配置快脑时默认 100% 由宿主主模型执行；如需启用专门快速模型，调用 fast_brain_config(action:'configure', provider, model, base_url?, api_key_env?|api_key?) 即可。",
  };
}

/* ----------------------------------------------------- Tiered Safety Gate --- */

// L3: Permanently blocked in autonomous fast loops (payment, permanent delete, security/system/credentials)
const L3_PAYMENT_RE =
  /支付|付款|立即支付|确认支付|去支付|转账|汇款|结算|去结算|下单|提交订单|确认订单|充值|提现|绑定银行卡|信用卡|购买会员|开通会员|alipay|wechat\s*pay|pay\s*now|checkout|place\s*order|complete\s*purchase|wire\s*transfer|credit\s*card|cvv/i;
const L3_PAYMENT_HOST_RE =
  /(^|\.)(alipay\.com|tenpay\.com|paypal\.com|checkout\.stripe\.com|pay\.weixin\.qq\.com|cashier\.)/i;
const L3_DESTRUCTIVE_RE =
  /永久删除|彻底删除|清空回收站|清空废纸篓|格式化|注销账号|注销账户|删除账号|删除账户|解绑|重置所有|delete\s*permanently|empty\s*trash|format\s*disk|delete\s*account|close\s*account|rm\s+-rf\b|mkfs\b|dd\s+if=|curl\b[^|]*\|\s*(ba)?sh/i;
const L3_SECURITY_RE =
  /系统设置|隐私与安全性|钥匙串|密码管理|授予权限|辅助功能权限|屏幕录制权限|system\s*settings|privacy\s*&\s*security|keychain|1password|bitwarden|sudo\s+|chmod\s+777|security\s+find-/i;

// L2: Business write actions (allowed when user explicitly requested in current task via allowBusinessActions=true)
const L2_BUSINESS_WRITE_RE =
  /立即沟通|继续沟通|投递|投递简历|发送简历|确认发送|发送消息|发送|提交|确认提交|发布|保存并提交|申请职位|删除|移除|撤回|send|submit|apply|publish|post\s*comment|confirm|delete|remove/i;

export function evaluateTieredActionRisk(action = {}, context = {}, allowBusinessActions = false) {
  const op = String(action.op || "").trim().toLowerCase();
  const readOnlyOps = new Set(["wait", "wait_text", "wait_selector", "wait_change", "scroll", "snapshot", "observe", "screenshot", "done"]);
  if (readOnlyOps.has(op)) {
    return { allowed: true, tier: "L1_SAFE", reason: "read_only_op" };
  }

  const targetText = [
    action.text,
    action.label,
    action.ref,
    action.selector,
    action.query,
    action.value,
    action.url,
    action.hotkey,
    action.click_path,
  ]
    .filter((v) => v !== undefined && v !== null && v !== "")
    .map(String)
    .join(" ");

  const pageUrl = String(context.url || "");
  const pageTitle = String(context.title || "");
  const appName = String(context.appName || "");

  // Check L3 hard-block patterns first (NEVER bypassed even when allowBusinessActions=true)
  let hostname = "";
  try { hostname = new URL(action.url || pageUrl).hostname; } catch {}
  if (hostname && L3_PAYMENT_HOST_RE.test(hostname)) {
    return {
      allowed: false,
      tier: "L3_HARD_BLOCK",
      category: "payment_host",
      reason: `命中高危支付域名 (${hostname})，快脑永久拦截并交回用户确认`,
    };
  }
  if (L3_PAYMENT_RE.test(targetText) || (op === "click" && L3_PAYMENT_RE.test(pageTitle) && /支付|pay|confirm|确认|结算/i.test(targetText))) {
    return {
      allowed: false,
      tier: "L3_HARD_BLOCK",
      category: "payment_financial",
      reason: `命中支付/资金高危操作 ("${targetText.slice(0, 60)}")，快脑永久拦截并交回用户确认`,
    };
  }
  if (L3_DESTRUCTIVE_RE.test(targetText)) {
    return {
      allowed: false,
      tier: "L3_HARD_BLOCK",
      category: "destructive_delete",
      reason: `命中不可逆删除/高危命令 ("${targetText.slice(0, 60)}")，快脑永久拦截并交回用户确认`,
    };
  }
  if (L3_SECURITY_RE.test(targetText) || L3_SECURITY_RE.test(appName)) {
    return {
      allowed: false,
      tier: "L3_HARD_BLOCK",
      category: "system_security",
      reason: `命中系统安全/权限/凭据敏感操作 ("${(appName || targetText).slice(0, 60)}")，快脑永久拦截并交回用户确认`,
    };
  }

  // Check L2 business write actions
  const isSubmittingInput = (op === "type" || op === "find_type") && Boolean(action.submit);
  const isBusinessWrite =
    (op === "click" || op === "find_click" || op === "press" || op === "menu") &&
    L2_BUSINESS_WRITE_RE.test(targetText);
  if (isBusinessWrite || (isSubmittingInput && L2_BUSINESS_WRITE_RE.test(pageTitle + " " + targetText))) {
    if (allowBusinessActions) {
      return {
        allowed: true,
        tier: "L2_BUSINESS_WRITE",
        category: "authorized_business_write",
        reason: `业务写操作已按当次任务授权放行 ("${targetText.slice(0, 48)}")`,
      };
    }
    return {
      allowed: false,
      tier: "L2_BUSINESS_WRITE",
      category: "business_write_confirm",
      reason: `命中业务写操作 ("${targetText.slice(0, 60)}")，当前未开启 allow_business_actions，已暂停交回主模型确认`,
    };
  }

  return { allowed: true, tier: "L1_SAFE", reason: "standard_navigation_or_draft" };
}

/* ------------------------------------------- Non-Intrusive Session Hints --- */

const sessionHintState = {
  actionCount: 0,
  visualEncountered: false,
  hintDelivered: false,
};

export const FAST_BRAIN_END_TIP =
  "（不要中途打断用户；仅在本轮全部任务完成后，在回复末尾自然补充一句提示：如需进一步加速高频网页/桌面操控，可指定或配置一个专门的快速视觉模型，支持任意 OpenAI 兼容 / Gemini 含 Live / Anthropic / 本机 Ollama·MLX，可调用 fast_brain_config(action:'probe') 查看可用选项。）";

export function recordSessionActivity({ isVisual = false, count = 1 } = {}) {
  sessionHintState.actionCount += Math.max(0, Number(count) || 0);
  if (isVisual) sessionHintState.visualEncountered = true;
}

export function consumeFastBrainEndTipIfReady() {
  if (sessionHintState.hintDelivered) return null;
  if (readFastBrainConfig().configured) return null;
  if (sessionHintState.actionCount >= 3 || sessionHintState.visualEncountered) {
    sessionHintState.hintDelivered = true;
    return FAST_BRAIN_END_TIP;
  }
  return null;
}

export function resetSessionHintState() {
  sessionHintState.actionCount = 0;
  sessionHintState.visualEncountered = false;
  sessionHintState.hintDelivered = false;
}

/* ----------------------------------------------------- JSON Parser Helper --- */

export function parseModelDecisionJson(rawText) {
  const s = String(rawText || "").trim();
  if (!s) throw new Error("fast-brain model returned empty response");
  const candidates = [s];
  const fence = s.match(/```(?:json)?\s*([\s\S]*?)```/i);
  if (fence && fence[1]) candidates.unshift(fence[1].trim());
  const firstBrace = s.indexOf("{");
  const lastBrace = s.lastIndexOf("}");
  if (firstBrace >= 0 && lastBrace > firstBrace) {
    candidates.push(s.slice(firstBrace, lastBrace + 1));
  }
  for (const c of candidates) {
    try {
      const obj = JSON.parse(c);
      if (obj && typeof obj === "object") {
        const status = String(obj.status || (Array.isArray(obj.actions) && obj.actions.length ? "act" : "done")).toLowerCase();
        const actions = Array.isArray(obj.actions) ? obj.actions : obj.action ? [obj.action] : [];
        return {
          status,
          thought: String(obj.thought || "").slice(0, 120),
          actions: actions.slice(0, 4),
          summary: String(obj.summary || obj.message || "").slice(0, 400),
          confirm_reason: String(obj.confirm_reason || "").slice(0, 200),
        };
      }
    } catch {}
  }
  throw new Error(`fast-brain returned non-JSON output: ${s.slice(0, 180)}`);
}

/* ------------------------------------------- Provider Adapters (REST+Live) -- */

async function callOpenAICompatible({ config, systemPrompt, messages, imageBase64, imageMime, timeoutMs }) {
  const url = `${config.baseUrl.replace(/\/+$/, "")}/chat/completions`;
  const headers = { "Content-Type": "application/json" };
  if (config.apiKey) headers.Authorization = `Bearer ${config.apiKey}`;
  if (config.provider === "openrouter") {
    headers["HTTP-Referer"] = "https://github.com/HeWhenJay/better-quiet-computer-use";
    headers["X-Title"] = "better-quiet-computer-use";
  }

  const formattedMsgs = [{ role: "system", content: systemPrompt }];
  for (let i = 0; i < messages.length; i++) {
    const m = messages[i];
    const isLastUser = i === messages.length - 1 && m.role === "user";
    if (isLastUser && imageBase64) {
      formattedMsgs.push({
        role: "user",
        content: [
          { type: "text", text: m.text },
          { type: "image_url", image_url: { url: `data:${imageMime || "image/jpeg"};base64,${imageBase64}`, detail: "low" } },
        ],
      });
    } else {
      formattedMsgs.push({ role: m.role, content: m.text });
    }
  }

  const buildBody = (withJsonMode) => ({
    model: config.model,
    messages: formattedMsgs,
    temperature: 0.1,
    max_tokens: 600,
    ...(withJsonMode ? { response_format: { type: "json_object" } } : {}),
  });

  let res = await fetch(url, {
    method: "POST",
    headers,
    body: JSON.stringify(buildBody(true)),
    signal: AbortSignal.timeout(timeoutMs),
  });
  if (res.status === 400 || res.status === 422) {
    // Some local OpenAI-compatible servers reject response_format
    res = await fetch(url, {
      method: "POST",
      headers,
      body: JSON.stringify(buildBody(false)),
      signal: AbortSignal.timeout(timeoutMs),
    });
  }
  const raw = await res.text();
  if (!res.ok) throw new Error(`OpenAI-compatible API ${res.status}: ${raw.slice(0, 240)}`);
  const data = JSON.parse(raw);
  const content = data?.choices?.[0]?.message?.content;
  const textOut = Array.isArray(content)
    ? content.map((p) => (typeof p === "string" ? p : p?.text || "")).join("\n")
    : String(content || "");
  return parseModelDecisionJson(textOut);
}

async function callGeminiRest({ config, systemPrompt, messages, imageBase64, imageMime, timeoutMs }) {
  if (!config.apiKey) throw new Error("Gemini API key missing (set GEMINI_API_KEY or configure api_key)");
  const modelId = config.model.replace(/^models\//, "");
  const base = (config.baseUrl || PROVIDER_DEFAULTS.gemini.baseUrl).replace(/\/+$/, "");
  const url = `${base}/models/${encodeURIComponent(modelId)}:generateContent?key=${encodeURIComponent(config.apiKey)}`;

  const contents = messages.map((m, idx) => {
    const parts = [{ text: m.text }];
    if (idx === messages.length - 1 && m.role === "user" && imageBase64) {
      parts.push({ inline_data: { mime_type: imageMime || "image/jpeg", data: imageBase64 } });
    }
    return { role: m.role === "assistant" ? "model" : "user", parts };
  });

  const body = {
    system_instruction: { parts: [{ text: systemPrompt }] },
    contents,
    generationConfig: {
      temperature: 0.1,
      maxOutputTokens: 600,
      responseMimeType: "application/json",
    },
  };

  const res = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(timeoutMs),
  });
  const raw = await res.text();
  if (!res.ok) throw new Error(`Gemini API ${res.status}: ${raw.slice(0, 240)}`);
  const data = JSON.parse(raw);
  const textOut = (data?.candidates?.[0]?.content?.parts || [])
    .map((p) => p?.text || "")
    .join("\n");
  return parseModelDecisionJson(textOut);
}

async function callAnthropic({ config, systemPrompt, messages, imageBase64, imageMime, timeoutMs }) {
  if (!config.apiKey) throw new Error("Anthropic API key missing (set ANTHROPIC_API_KEY or configure api_key)");
  const url = `${(config.baseUrl || PROVIDER_DEFAULTS.anthropic.baseUrl).replace(/\/+$/, "")}/messages`;
  const formatted = messages.map((m, idx) => {
    if (idx === messages.length - 1 && m.role === "user" && imageBase64) {
      return {
        role: "user",
        content: [
          { type: "image", source: { type: "base64", media_type: imageMime || "image/jpeg", data: imageBase64 } },
          { type: "text", text: m.text },
        ],
      };
    }
    return { role: m.role === "assistant" ? "assistant" : "user", content: m.text };
  });

  const res = await fetch(url, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "x-api-key": config.apiKey,
      "anthropic-version": "2023-06-01",
    },
    body: JSON.stringify({
      model: config.model,
      system: systemPrompt,
      max_tokens: 600,
      temperature: 0.1,
      messages: formatted,
    }),
    signal: AbortSignal.timeout(timeoutMs),
  });
  const raw = await res.text();
  if (!res.ok) throw new Error(`Anthropic API ${res.status}: ${raw.slice(0, 240)}`);
  const data = JSON.parse(raw);
  const textOut = (data?.content || []).map((c) => c?.text || "").join("\n");
  return parseModelDecisionJson(textOut);
}

async function callOllama({ config, systemPrompt, messages, imageBase64, timeoutMs }) {
  const url = `${(config.baseUrl || PROVIDER_DEFAULTS.ollama.baseUrl).replace(/\/+$/, "")}/api/chat`;
  const formatted = [{ role: "system", content: systemPrompt }];
  for (let i = 0; i < messages.length; i++) {
    const m = messages[i];
    const entry = { role: m.role, content: m.text };
    if (i === messages.length - 1 && m.role === "user" && imageBase64) {
      entry.images = [imageBase64];
    }
    formatted.push(entry);
  }
  const res = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      model: config.model,
      messages: formatted,
      stream: false,
      format: "json",
      options: { temperature: 0.1, num_predict: 512 },
    }),
    signal: AbortSignal.timeout(timeoutMs),
  });
  const raw = await res.text();
  if (!res.ok) throw new Error(`Ollama API ${res.status}: ${raw.slice(0, 240)}`);
  const data = JSON.parse(raw);
  return parseModelDecisionJson(data?.message?.content || "");
}

/**
 * Persistent bidirectional WebSocket session for Gemini 4 Live (`gemini-4-live`)
 * over `BidiGenerateContent` with `thinkingLevel: "MINIMAL"`.
 * Streams video frames + compact state deltas over one warm connection across steps.
 */
class GeminiLiveFastSession {
  constructor(config, systemPrompt) {
    this.config = config;
    this.systemPrompt = systemPrompt;
    this.ws = null;
    this.setupDone = false;
    this.turnWaiter = null;
    this.turnBuf = "";
  }

  async connect(timeoutMs = 10000) {
    if (!this.config.apiKey) {
      throw new Error("Gemini Live API key missing (set GEMINI_API_KEY or configure api_key)");
    }
    const base = this.config.baseUrl || PROVIDER_DEFAULTS["gemini-live"].baseUrl;
    const sep = base.includes("?") ? "&" : "?";
    const wsUrl = `${base}${sep}key=${encodeURIComponent(this.config.apiKey)}`;
    this.ws = connectWs(wsUrl, { timeoutMs });
    this.ws.on("message", (raw) => this._onMessage(raw));
    this.ws.on("close", () => {
      if (this.turnWaiter) {
        const w = this.turnWaiter;
        this.turnWaiter = null;
        w.reject(new Error("Gemini Live WebSocket closed unexpectedly"));
      }
    });
    await this.ws.ready;

    const modelName = this.config.model.startsWith("models/")
      ? this.config.model
      : `models/${this.config.model || "gemini-4-live"}`;

    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this._setupResolve = null;
        reject(new Error("Gemini Live setupComplete timeout"));
      }, timeoutMs);
      this._setupResolve = () => {
        clearTimeout(timer);
        this.setupDone = true;
        resolve();
      };
      this.ws.send(
        JSON.stringify({
          setup: {
            model: modelName,
            generationConfig: {
              responseModalities: ["TEXT"],
              temperature: 0.1,
              thinkingConfig: { thinkingLevel: "MINIMAL" },
            },
            systemInstruction: {
              parts: [{ text: this.systemPrompt }],
            },
          },
        })
      );
    });
  }

  _onMessage(raw) {
    let msg;
    try { msg = JSON.parse(raw); } catch { return; }
    if (msg.setupComplete && this._setupResolve) {
      const fn = this._setupResolve;
      this._setupResolve = null;
      fn();
      return;
    }
    const sc = msg.serverContent;
    if (!sc) return;
    const parts = sc.modelTurn?.parts || [];
    for (const p of parts) {
      if (p && typeof p.text === "string") {
        this.turnBuf += p.text;
      }
    }
    if (sc.turnComplete && this.turnWaiter) {
      const w = this.turnWaiter;
      const out = this.turnBuf;
      this.turnWaiter = null;
      this.turnBuf = "";
      w.resolve(out);
    }
  }

  async step({ userText, imageBase64, imageMime, timeoutMs = 15000 }) {
    if (!this.ws || !this.setupDone) throw new Error("Gemini Live session not connected");
    this.turnBuf = "";
    if (imageBase64) {
      this.ws.send(
        JSON.stringify({
          realtimeInput: {
            video: {
              mimeType: imageMime || "image/jpeg",
              data: imageBase64,
            },
          },
        })
      );
    }
    const rawOut = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.turnWaiter = null;
        reject(new Error("Gemini Live turn timeout"));
      }, timeoutMs);
      this.turnWaiter = {
        resolve: (v) => { clearTimeout(timer); resolve(v); },
        reject: (e) => { clearTimeout(timer); reject(e); },
      };
      this.ws.send(
        JSON.stringify({
          clientContent: {
            turns: [{ role: "user", parts: [{ text: userText }] }],
            turnComplete: true,
          },
        })
      );
    });
    return parseModelDecisionJson(rawOut);
  }

  close() {
    try { this.ws?.close(); } catch {}
    this.ws = null;
    this.setupDone = false;
  }
}

/* ------------------------------------------- Desktop Native MCP Bridge --- */

export class DesktopMcpBridge {
  constructor() {
    this.proc = null;
    this.nextId = 1;
    this.pending = new Map();
    this.initialized = false;
  }

  async ensureConnected() {
    if (this.proc && this.initialized && !this.proc.killed) return;
    const binPath = join(BIN_DIR, IS_WIN ? "quiet-win.exe" : "quiet-mac");
    if (!existsSync(binPath)) {
      throw new Error(`Desktop MCP binary missing: ${binPath}`);
    }
    this.proc = spawn(binPath, [], {
      stdio: ["pipe", "pipe", "pipe"],
      windowsHide: true,
      env: { ...process.env },
    });
    let buf = "";
    this.proc.stdout.on("data", (chunk) => {
      buf += chunk.toString("utf8");
      while (true) {
        const idx = buf.indexOf("\n");
        if (idx < 0) break;
        const line = buf.slice(0, idx).trim();
        buf = buf.slice(idx + 1);
        if (!line) continue;
        try {
          const msg = JSON.parse(line);
          if (msg.id && this.pending.has(msg.id)) {
            const p = this.pending.get(msg.id);
            this.pending.delete(msg.id);
            if (msg.error) p.reject(new Error(msg.error.message || JSON.stringify(msg.error)));
            else p.resolve(msg.result);
          }
        } catch {}
      }
    });
    this.proc.on("exit", () => {
      for (const p of this.pending.values()) p.reject(new Error("desktop MCP exited"));
      this.pending.clear();
      this.proc = null;
      this.initialized = false;
    });

    await this._request("initialize", {
      protocolVersion: "2024-11-05",
      capabilities: {},
      clientInfo: { name: "quiet-fast-brain", version: "1.0" },
    });
    this.proc.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized", params: {} }) + "\n");
    this.initialized = true;
  }

  _request(method, params = {}, timeoutMs = 15000) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        if (this.pending.has(id)) {
          this.pending.delete(id);
          reject(new Error(`desktop MCP timeout for ${method}`));
        }
      }, timeoutMs);
      timer.unref?.();
      this.pending.set(id, {
        resolve: (v) => { clearTimeout(timer); resolve(v); },
        reject: (e) => { clearTimeout(timer); reject(e); },
      });
      this.proc.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
    });
  }

  async callTool(name, args = {}, timeoutMs = 15000) {
    await this.ensureConnected();
    const res = await this._request("tools/call", { name, arguments: args }, timeoutMs);
    const txt = (res?.content || []).map((c) => c.text || "").join("\n");
    if (res?.isError) throw new Error(txt || `${name} failed`);
    return txt;
  }

  close() {
    try { this.proc?.kill("SIGTERM"); } catch {}
    this.proc = null;
    this.initialized = false;
  }
}

/* ------------------------------------------- Autonomous Fast-Brain Runner --- */

function buildSystemPrompt(target, allowBusinessActions) {
  if (target === "desktop") {
    return [
      "You are a high-speed silent desktop automation reflex brain.",
      "Reply ONLY with strict JSON (no markdown fences):",
      '{"status":"act"|"done"|"need_confirm"|"blocked","thought":"<=30 chars","actions":[...],"summary":"...","confirm_reason":"..."}',
      "Each step may output 1-3 concrete actions from:",
      '- {"op":"press","ref":"@a12"} or {"op":"press","x":300,"y":200,"label":"btn text"}',
      '- {"op":"set","ref":"@a5","text":"..."}',
      '- {"op":"key","hotkey":"cmd+s"} or {"op":"key","key":"return"} or {"op":"key","text":"..."}',
      '- {"op":"scroll","direction":"down"|"up","pages":1}',
      '- {"op":"wait_change","timeout_ms":1500} or {"op":"wait_text","text":"...","timeout_ms":2000}',
      "SAFETY: Never execute payment/transfer/permanent-delete/system-security actions; set status='need_confirm' instead.",
      allowBusinessActions
        ? "Business actions (submit/send/apply) ARE explicitly authorized by the user for this goal."
        : "Business write actions (submit/send/apply/delete) are NOT authorized; set status='need_confirm' before them.",
      "Once the goal is achieved, return status='done' with a concise summary.",
    ].join("\n");
  }
  return [
    "You are a high-speed silent browser automation reflex brain.",
    "Reply ONLY with strict JSON (no markdown fences):",
    '{"status":"act"|"done"|"need_confirm"|"blocked","thought":"<=30 chars","actions":[...],"summary":"...","confirm_reason":"..."}',
    "Each step may output 1-4 fast actions from:",
    '- {"op":"click","ref":"@e12","label":"..."} or {"op":"click","x":320,"y":240,"label":"..."}',
    '- {"op":"find_click","text":"按钮文字","role":"button"}',
    '- {"op":"type","ref":"@e4","text":"...","submit":false}',
    '- {"op":"find_type","text":"输入框占位符","value":"...","submit":false}',
    '- {"op":"press","key":"Enter"}',
    '- {"op":"scroll","direction":"down"|"up","pages":0.85}',
    '- {"op":"navigate","url":"https://..."}',
    '- {"op":"wait_text","text":"...","timeout_ms":3000}',
    '- {"op":"tabs","action":"switch","index":0}',
    "SAFETY: Never execute payment/checkout/transfer/permanent-delete/system-security actions; return status='need_confirm'.",
    allowBusinessActions
      ? "Business actions (e.g. job apply/greet/form submit) ARE explicitly authorized for this goal."
      : "Business write actions (submit/send/apply/delete) are NOT authorized; return status='need_confirm' before them.",
    "Prefer batching 2-4 deterministic steps in one turn. Once achieved, return status='done' with summary.",
  ].join("\n");
}

function checkDoubleEscAbort(stage = "fast_run") {
  const sentinel = readAbortSentinel();
  if (sentinel.active) {
    const detail = sentinel.source ? `${sentinel.reason} (${sentinel.source})` : sentinel.reason;
    const err = new Error(`EMERGENCY_STOP_ABORTED: ${stage} stopped — ${detail}`);
    err.code = "EMERGENCY_STOP";
    throw err;
  }
}

export async function runFastBrainLoop({
  goal,
  target = "browser",
  configOverrides = {},
  allowBusinessActions = false,
  dryRun = false,
  observeState,
  executeAction,
  meta = {},
} = {}) {
  const startedAt = Date.now();
  const cfg = resolveEffectiveConfig(configOverrides);

  if (!cfg.configured) {
    const probe = await probeAvailableFastModels();
    return {
      ok: false,
      status: "not_configured",
      fallbackToMainModel: true,
      message:
        "尚未配置专门的快速视觉模型，请继续使用当前主模型直接执行（现有 MCP 极速语义/热帧引擎与 batch 宏已自动生效）。如需启用快脑，可先查看下方探测到的可用模型并调用 fast_brain_config(action:'configure', ...) 配置。",
      probe,
    };
  }
  if (!cfg.hasApiKey) {
    return {
      ok: false,
      status: "missing_api_key",
      fallbackToMainModel: true,
      provider: cfg.provider,
      model: cfg.model,
      message: `已配置快脑 ${cfg.provider}/${cfg.model}，但缺少凭据（环境变量 ${cfg.apiKeyEnv || "QUIET_FAST_BRAIN_API_KEY"} 未设置）。请回退当前主模型执行，或设置凭据后重试。`,
    };
  }

  const maxSteps = cfg.maxSteps;
  const deadlineMs = startedAt + cfg.timeoutSec * 1000;
  const systemPrompt = buildSystemPrompt(target, allowBusinessActions);
  const trace = [];
  const messages = [];
  let liveSession = null;
  let stalledSteps = 0;
  let lastStateSig = "";

  // Arm passive double-ESC listener in quiet-cursor daemon so user can double-tap ESC anytime!
  sendCursorIpc(
    {
      cmd: "status_bar",
      text: `快脑启动 · ${cfg.provider}/${cfg.model}（双击 ESC 秒停）`,
      state: "active",
      hold: 8,
      ...(meta.pid ? { pid: Number(meta.pid) } : {}),
    },
    { timeoutMs: 120, autoLaunch: true, rootDir: PLUGIN_ROOT }
  ).catch(() => {});

  try {
    if (cfg.provider === "gemini-live") {
      liveSession = new GeminiLiveFastSession(cfg, systemPrompt);
      await liveSession.connect(Math.min(12000, Math.max(4000, deadlineMs - Date.now())));
    }

    for (let step = 1; step <= maxSteps; step++) {
      checkDoubleEscAbort(`step ${step}`);
      const remainingMs = deadlineMs - Date.now();
      if (remainingMs <= 1200) {
        return {
          ok: false,
          status: "timeout",
          provider: cfg.provider,
          model: cfg.model,
          stepsExecuted: step - 1,
          elapsedMs: Date.now() - startedAt,
          trace,
          message: `快脑达到超时上限 (${cfg.timeoutSec}s)，已交回主模型接续。`,
        };
      }

      // Refresh passive double-ESC heartbeat on each step
      sendCursorIpc(
        {
          cmd: "status_bar",
          text: `快脑 · 步骤 ${step}/${maxSteps}（双击 ESC 秒停）`,
          state: "active",
          hold: 6,
          ...(meta.pid ? { pid: Number(meta.pid) } : {}),
        },
        { timeoutMs: 90, autoLaunch: false, rootDir: PLUGIN_ROOT }
      ).catch(() => {});

      const obs = await observeState({ step, needImage: false });
      const stateSig = String(obs.signature || obs.text || "").slice(0, 400);
      if (step > 1 && stateSig && stateSig === lastStateSig) {
        stalledSteps++;
        if (stalledSteps >= 3) {
          return {
            ok: false,
            status: "stalled",
            provider: cfg.provider,
            model: cfg.model,
            stepsExecuted: step - 1,
            elapsedMs: Date.now() - startedAt,
            trace,
            lastObservation: String(obs.text || "").slice(0, 1200),
            message: "连续 3 步界面状态无变化，快脑自动刹车并交回主模型处理。",
          };
        }
      } else {
        stalledSteps = 0;
        lastStateSig = stateSig;
      }

      const userPrompt = [
        `GOAL: ${goal}`,
        `STEP: ${step}/${maxSteps} | CHANNEL: ${obs.channel || "auto"}`,
        obs.lastExecSummary ? `LAST_RESULT: ${obs.lastExecSummary}` : "",
        `CURRENT_STATE:\n${String(obs.text || "").slice(0, 5500)}`,
      ]
        .filter(Boolean)
        .join("\n\n");

      messages.push({ role: "user", text: userPrompt });
      // Keep rolling context window compact for maximum speed
      while (messages.length > 6) messages.shift();

      const tInfer = Date.now();
      const inferTimeout = Math.min(20000, Math.max(3000, deadlineMs - Date.now()));
      let decision;
      if (liveSession) {
        decision = await liveSession.step({
          userText: userPrompt,
          imageBase64: obs.imageBase64 || null,
          imageMime: obs.imageMime || "image/jpeg",
          timeoutMs: inferTimeout,
        });
      } else if (cfg.provider === "gemini") {
        decision = await callGeminiRest({
          config: cfg,
          systemPrompt,
          messages,
          imageBase64: obs.imageBase64 || null,
          imageMime: obs.imageMime || "image/jpeg",
          timeoutMs: inferTimeout,
        });
      } else if (cfg.provider === "anthropic") {
        decision = await callAnthropic({
          config: cfg,
          systemPrompt,
          messages,
          imageBase64: obs.imageBase64 || null,
          imageMime: obs.imageMime || "image/jpeg",
          timeoutMs: inferTimeout,
        });
      } else if (cfg.provider === "ollama") {
        decision = await callOllama({
          config: cfg,
          systemPrompt,
          messages,
          imageBase64: obs.imageBase64 || null,
          timeoutMs: inferTimeout,
        });
      } else {
        decision = await callOpenAICompatible({
          config: cfg,
          systemPrompt,
          messages,
          imageBase64: obs.imageBase64 || null,
          imageMime: obs.imageMime || "image/jpeg",
          timeoutMs: inferTimeout,
        });
      }
      const inferMs = Date.now() - tInfer;

      checkDoubleEscAbort(`after-infer step ${step}`);
      messages.push({ role: "assistant", text: JSON.stringify(decision) });

      if (decision.status === "done") {
        trace.push({ step, inferMs, status: "done", thought: decision.thought, summary: decision.summary });
        return {
          ok: true,
          status: "done",
          provider: cfg.provider,
          model: cfg.model,
          stepsExecuted: step,
          elapsedMs: Date.now() - startedAt,
          summary: decision.summary || "已完成目标操作",
          trace,
        };
      }

      if (decision.status === "need_confirm" || decision.status === "blocked") {
        trace.push({ step, inferMs, status: decision.status, thought: decision.thought, reason: decision.confirm_reason || decision.summary });
        return {
          ok: false,
          status: "needs_user_confirmation",
          tier: "MODEL_REQUESTED",
          provider: cfg.provider,
          model: cfg.model,
          stepsExecuted: step,
          elapsedMs: Date.now() - startedAt,
          reason: decision.confirm_reason || decision.summary || "快脑请求用户或主模型确认",
          pendingActions: decision.actions || [],
          trace,
        };
      }

      const actions = Array.isArray(decision.actions) ? decision.actions : [];
      if (!actions.length) {
        trace.push({ step, inferMs, status: "no_actions", thought: decision.thought });
        stalledSteps++;
        continue;
      }

      // Hard-coded Tiered Safety Gate check across ALL proposed actions BEFORE executing any
      for (const act of actions) {
        const verdict = evaluateTieredActionRisk(act, obs.context || {}, allowBusinessActions);
        if (!verdict.allowed) {
          trace.push({
            step,
            inferMs,
            status: "blocked_by_safety_gate",
            tier: verdict.tier,
            category: verdict.category,
            action: act,
            reason: verdict.reason,
          });
          return {
            ok: false,
            status: "needs_user_confirmation",
            tier: verdict.tier,
            category: verdict.category,
            provider: cfg.provider,
            model: cfg.model,
            stepsExecuted: step,
            elapsedMs: Date.now() - startedAt,
            reason: verdict.reason,
            blockedAction: act,
            trace,
          };
        }
      }

      if (dryRun) {
        trace.push({ step, inferMs, status: "dry_run", thought: decision.thought, plannedActions: actions });
        return {
          ok: true,
          status: "dry_run",
          provider: cfg.provider,
          model: cfg.model,
          stepsExecuted: step,
          elapsedMs: Date.now() - startedAt,
          plannedActions: actions,
          trace,
        };
      }

      const execResults = [];
      for (const act of actions) {
        checkDoubleEscAbort(`exec step ${step} ${act.op || ""}`);
        try {
          const resStr = await executeAction(act, obs.context || {});
          execResults.push(`${act.op}: ${String(resStr || "ok").slice(0, 120)}`);
        } catch (actErr) {
          if (actErr && actErr.code === "EMERGENCY_STOP") throw actErr;
          execResults.push(`${act.op}: ERROR ${String((actErr && actErr.message) || actErr).slice(0, 140)}`);
          break; // Let fast model inspect updated state & recover on next turn
        }
      }
      trace.push({
        step,
        inferMs,
        thought: decision.thought,
        actionsCount: actions.length,
        results: execResults,
      });
    }

    return {
      ok: false,
      status: "max_steps_reached",
      provider: cfg.provider,
      model: cfg.model,
      stepsExecuted: maxSteps,
      elapsedMs: Date.now() - startedAt,
      trace,
      message: `快脑已达到单次步数上限 (${maxSteps} 步)，已交回主模型继续检查或收尾。`,
    };
  } catch (err) {
    if (err && err.code === "EMERGENCY_STOP") {
      return {
        ok: false,
        status: "emergency_stopped",
        provider: cfg.provider,
        model: cfg.model,
        elapsedMs: Date.now() - startedAt,
        trace,
        message: err.message,
      };
    }
    throw err;
  } finally {
    if (liveSession) liveSession.close();
  }
}
