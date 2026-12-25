import { describe, it } from "node:test";
import assert from "node:assert/strict";
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { invokeMcpOnce, resolveServerSpec } from "../cli/quiet-cli.mjs";
import { McpStdioClient } from "../sdk/ts/index.mjs";

const IS_WIN = process.platform === "win32";

describe("cli/quiet-cli.mjs", () => {
  it("resolveServerSpec maps known servers and rejects unknown names", () => {
    const desktop = resolveServerSpec("desktop", "/tmp/fake-root");
    assert.equal(desktop.name, IS_WIN ? "quiet-win" : "quiet-mac");
    assert.equal(resolveServerSpec("gemini-web", "/tmp/fake-root").name, "gemini-web");
    assert.equal(resolveServerSpec("gemini", "/tmp/fake-root").name, IS_WIN ? "gemini-web" : "gemini-desktop");
    assert.throws(() => resolveServerSpec("no-such-server", "/tmp/fake-root"), /Unknown server/);
  });

  it("invokeMcpOnce fails fast with stderr when child exits early", { skip: IS_WIN }, async () => {
    const tmpRoot = mkdtempSync(join(tmpdir(), "quiet-cli-test-"));
    try {
      const binDir = join(tmpRoot, "bin");
      mkdirSync(binDir, { recursive: true });
      const fakeBin = join(binDir, "quiet-mac");
      writeFileSync(fakeBin, "#!/bin/sh\necho 'simulated startup boom' >&2\nexit 1\n", "utf8");
      chmodSync(fakeBin, 0o755);

      const started = Date.now();
      await assert.rejects(
        () => invokeMcpOnce("desktop", "tools/list", {}, { rootDir: tmpRoot, timeoutMs: 15000 }),
        /simulated startup boom/
      );
      const elapsed = Date.now() - started;
      assert.ok(elapsed < 2000, `expected fast exit rejection, took ${elapsed}ms`);
    } finally {
      rmSync(tmpRoot, { recursive: true, force: true });
    }
  });
});

describe("sdk/ts/index.mjs McpStdioClient", () => {
  it("rejects immediately with stderr when server exits during initialize", async () => {
    const client = new McpStdioClient(process.execPath, [
      "-e",
      "console.error('ts-sdk-crash'); process.exit(2);",
    ]);
    const started = Date.now();
    try {
      await assert.rejects(() => client.start(), /ts-sdk-crash/);
      const elapsed = Date.now() - started;
      assert.ok(elapsed < 2000, `expected fast crash rejection, took ${elapsed}ms`);
    } finally {
      client.close();
    }
  });

  it("rejects pending in-flight request immediately on close()", async () => {
    const script = [
      "const readline = require('node:readline');",
      "const rl = readline.createInterface({ input: process.stdin });",
      "rl.on('line', (line) => {",
      "  const msg = JSON.parse(line);",
      "  if (msg.method === 'initialize') {",
      "    process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { protocolVersion: '2025-11-25' } }) + '\\n');",
      "  }",
      "});",
    ].join("\n");
    const client = new McpStdioClient(process.execPath, ["-e", script]);
    await client.start();
    const pendingCall = client.callTool("never_replies", {});
    const started = Date.now();
    setTimeout(() => client.close(), 20);
    await assert.rejects(() => pendingCall, /MCP client closed/);
    const elapsed = Date.now() - started;
    assert.ok(elapsed < 1500, `expected fast close rejection, took ${elapsed}ms`);
  });

  it("completes initialize and tools/call round-trip cleanly", async () => {
    const script = [
      "const readline = require('node:readline');",
      "const rl = readline.createInterface({ input: process.stdin });",
      "rl.on('line', (line) => {",
      "  const msg = JSON.parse(line);",
      "  if (msg.method === 'initialize') {",
      "    process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { protocolVersion: '2025-11-25' } }) + '\\n');",
      "  } else if (msg.method === 'tools/call') {",
      "    process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { content: [{ type: 'text', text: 'echo:' + msg.params.arguments.msg }] } }) + '\\n');",
      "  }",
      "});",
    ].join("\n");
    const client = new McpStdioClient(process.execPath, ["-e", script]);
    try {
      const out = await client.callTool("echo", { msg: "ok" });
      assert.equal(out, "echo:ok");
    } finally {
      client.close();
    }
  });
});
