import { describe, it, beforeEach, after } from "node:test";
import assert from "node:assert/strict";
import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import {
  FAST_BRAIN_END_TIP,
  clearFastBrainConfig,
  consumeFastBrainEndTipIfReady,
  evaluateTieredActionRisk,
  normalizeProvider,
  parseModelDecisionJson,
  readFastBrainConfig,
  recordSessionActivity,
  resetSessionHintState,
  resolveEffectiveConfig,
  sanitizeFastBrainConfig,
  saveFastBrainConfig,
} from "../mcp/fast-brain.mjs";

const ENV_KEYS = [
  "QUIET_FAST_BRAIN_CONFIG",
  "QUIET_FAST_BRAIN_PROVIDER",
  "QUIET_FAST_BRAIN_MODEL",
  "QUIET_FAST_BRAIN_BASE_URL",
  "QUIET_FAST_BRAIN_API_KEY",
  "GEMINI_API_KEY",
  "GOOGLE_API_KEY",
  "OPENAI_API_KEY",
  "ANTHROPIC_API_KEY",
];

const savedEnv = Object.fromEntries(ENV_KEYS.map((k) => [k, process.env[k]]));
const tempDir = mkdtempSync(join(tmpdir(), "quiet-fast-brain-test-"));
const tempConfigPath = join(tempDir, "fast-brain.json");

function resetIsolatedEnv() {
  for (const k of ENV_KEYS) {
    delete process.env[k];
  }
  process.env.QUIET_FAST_BRAIN_CONFIG = tempConfigPath;
}

after(() => {
  for (const [k, v] of Object.entries(savedEnv)) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  rmSync(tempDir, { recursive: true, force: true });
});

describe("fast-brain.mjs normalizeProvider", () => {
  it("maps aliases and falls back safely", () => {
    assert.equal(normalizeProvider("openai-compatible"), "openai");
    assert.equal(normalizeProvider("google"), "gemini");
    assert.equal(normalizeProvider("live"), "gemini-live");
    assert.equal(normalizeProvider("claude"), "anthropic");
    assert.equal(normalizeProvider("lm_studio"), "lmstudio");
    assert.equal(normalizeProvider("unknown-provider"), "openai");
    assert.equal(normalizeProvider(""), "");
  });
});

describe("fast-brain.mjs tiered safety gate", () => {
  it("allows L1_SAFE read-only and normal navigation actions", () => {
    assert.equal(evaluateTieredActionRisk({ op: "scroll", direction: "down" }).tier, "L1_SAFE");
    assert.equal(evaluateTieredActionRisk({ op: "observe" }).allowed, true);
    const nav = evaluateTieredActionRisk({ op: "click", label: "Next page" });
    assert.equal(nav.allowed, true);
    assert.equal(nav.tier, "L1_SAFE");
  });

  it("gates L2_BUSINESS_WRITE by allowBusinessActions flag", () => {
    const blocked = evaluateTieredActionRisk(
      { op: "click", label: "投递简历" },
      { url: "https://example.com/job/1" },
      false
    );
    assert.equal(blocked.allowed, false);
    assert.equal(blocked.tier, "L2_BUSINESS_WRITE");

    const allowed = evaluateTieredActionRisk(
      { op: "click", label: "投递简历" },
      { url: "https://example.com/job/1" },
      true
    );
    assert.equal(allowed.allowed, true);
    assert.equal(allowed.tier, "L2_BUSINESS_WRITE");

    const submitInput = evaluateTieredActionRisk(
      { op: "type", label: "留言内容", submit: true },
      { title: "提交表单" },
      false
    );
    assert.equal(submitInput.allowed, false);
    assert.equal(submitInput.tier, "L2_BUSINESS_WRITE");
  });

  it("always blocks L3_HARD_BLOCK even when allowBusinessActions is true", () => {
    const payHost = evaluateTieredActionRisk(
      { op: "navigate", url: "https://checkout.stripe.com/pay/cs_test" },
      {},
      true
    );
    assert.equal(payHost.allowed, false);
    assert.equal(payHost.tier, "L3_HARD_BLOCK");
    assert.equal(payHost.category, "payment_host");

    const payBtn = evaluateTieredActionRisk({ op: "click", label: "立即支付" }, {}, true);
    assert.equal(payBtn.allowed, false);
    assert.equal(payBtn.tier, "L3_HARD_BLOCK");
    assert.equal(payBtn.category, "payment_financial");

    const destructive = evaluateTieredActionRisk({ op: "click", label: "永久删除" }, {}, true);
    assert.equal(destructive.allowed, false);
    assert.equal(destructive.tier, "L3_HARD_BLOCK");
    assert.equal(destructive.category, "destructive_delete");

    const security = evaluateTieredActionRisk(
      { op: "click", label: "Open" },
      { appName: "System Settings" },
      true
    );
    assert.equal(security.allowed, false);
    assert.equal(security.tier, "L3_HARD_BLOCK");
    assert.equal(security.category, "system_security");
  });
});

describe("fast-brain.mjs isolated config persistence and sanitization", () => {
  beforeEach(() => {
    resetIsolatedEnv();
    rmSync(tempConfigPath, { force: true });
    resetSessionHintState();
  });

  it("reads empty default when isolated config does not exist", () => {
    const cfg = readFastBrainConfig();
    assert.equal(cfg.configured, false);
    assert.equal(cfg.configPath, tempConfigPath);
    assert.equal(cfg.source, "none");
  });

  it("saves, clamps, masks secrets, resolves overrides, and clears config", () => {
    const saved = saveFastBrainConfig({
      provider: "openai",
      model: "gpt-4o-mini",
      api_key: "test-placeholder-value-123456",
      max_steps: 99,
      timeout_sec: 1,
    });
    assert.equal(existsSync(tempConfigPath), true);
    assert.equal(saved.configured, true);
    assert.equal(saved.provider, "openai");
    assert.equal(saved.model, "gpt-4o-mini");
    assert.equal(saved.maxSteps, 30);
    assert.equal(saved.timeoutSec, 10);
    assert.equal(saved.apiKeyPresent, true);
    assert.equal(saved.apiKeyMasked, "test...3456");
    assert.equal("apiKey" in saved, false);

    const sanitizedShort = sanitizeFastBrainConfig({
      configured: true,
      configPath: tempConfigPath,
      source: "file",
      provider: "openai",
      model: "m",
      apiKey: "short",
      hasApiKey: true,
      maxSteps: 5,
      timeoutSec: 20,
    });
    assert.equal(sanitizedShort.apiKeyMasked, "****");

    const eff = resolveEffectiveConfig({ provider: "ollama" });
    assert.equal(eff.provider, "ollama");
    assert.equal(eff.isLocal, true);
    assert.equal(eff.hasApiKey, true);

    const cleared = clearFastBrainConfig();
    assert.equal(cleared.configured, false);
    assert.equal(existsSync(tempConfigPath), false);
  });

  it("delivers end-of-task tip once when unconfigured and suppresses when configured", () => {
    recordSessionActivity({ count: 2 });
    assert.equal(consumeFastBrainEndTipIfReady(), null);
    recordSessionActivity({ count: 1 });
    assert.equal(consumeFastBrainEndTipIfReady(), FAST_BRAIN_END_TIP);
    assert.equal(consumeFastBrainEndTipIfReady(), null);

    resetSessionHintState();
    saveFastBrainConfig({ provider: "ollama", model: "qwen2.5vl:7b" });
    recordSessionActivity({ isVisual: true, count: 5 });
    assert.equal(consumeFastBrainEndTipIfReady(), null);
  });
});

describe("fast-brain.mjs parseModelDecisionJson", () => {
  it("parses raw JSON, fenced JSON, and JSON surrounded by prose", () => {
    const raw = parseModelDecisionJson('{"status":"act","actions":[{"op":"scroll"}],"thought":"next"}');
    assert.equal(raw.status, "act");
    assert.equal(raw.actions.length, 1);

    const fenced = parseModelDecisionJson('```json\n{"status":"done","summary":"finished"}\n```');
    assert.equal(fenced.status, "done");
    assert.equal(fenced.summary, "finished");

    const wrapped = parseModelDecisionJson('Plan: {"action":{"op":"wait"}} done.');
    assert.equal(wrapped.status, "done");
    assert.equal(wrapped.actions.length, 1);

    assert.throws(() => parseModelDecisionJson(""), /empty response/);
    assert.throws(() => parseModelDecisionJson("not json at all"), /non-JSON/);
  });
});
