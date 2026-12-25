import { describe, it, after } from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import net from "node:net";
import { join } from "node:path";

import {
  IS_WIN,
  PLUGIN_ROOT,
  PLUGIN_VERSION,
  connectWs,
  isInternalModalDialogUrl,
  listLiveVdisplayLeases,
  removeVdisplayLease,
  sanitizeToken,
  vdisplayLeasePath,
  writeVdisplayLease,
} from "../mcp/platform.mjs";

const WS_MAGIC_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

function encodeServerFrame(opcode, payloadBuf, fin = true) {
  const b0 = (fin ? 0x80 : 0x00) | (opcode & 0x0f);
  const len = payloadBuf.length;
  let header;
  if (len < 126) {
    header = Buffer.allocUnsafe(2);
    header[0] = b0;
    header[1] = len;
  } else if (len < 65536) {
    header = Buffer.allocUnsafe(4);
    header[0] = b0;
    header[1] = 126;
    header.writeUInt16BE(len, 2);
  } else {
    header = Buffer.allocUnsafe(10);
    header[0] = b0;
    header[1] = 127;
    header.writeBigUInt64BE(BigInt(len), 2);
  }
  return Buffer.concat([header, payloadBuf]);
}

function decodeClientFrames(state) {
  const messages = [];
  for (;;) {
    if (state.buf.length < 2) break;
    const b0 = state.buf[0];
    const b1 = state.buf[1];
    const opcode = b0 & 0x0f;
    const masked = (b1 & 0x80) !== 0;
    let len = b1 & 0x7f;
    let off = 2;
    if (len === 126) {
      if (state.buf.length < off + 2) break;
      len = state.buf.readUInt16BE(off);
      off += 2;
    } else if (len === 127) {
      if (state.buf.length < off + 8) break;
      len = Number(state.buf.readBigUInt64BE(off));
      off += 8;
    }
    let mask = null;
    if (masked) {
      if (state.buf.length < off + 4) break;
      mask = state.buf.subarray(off, off + 4);
      off += 4;
    }
    if (state.buf.length < off + len) break;
    let payload = state.buf.subarray(off, off + len);
    state.buf = state.buf.subarray(off + len);
    if (masked) {
      const out = Buffer.allocUnsafe(len);
      for (let i = 0; i < len; i++) out[i] = payload[i] ^ mask[i & 3];
      payload = out;
    }
    messages.push({ opcode, payload });
  }
  return messages;
}

async function startMockWsServer(handler) {
  const sockets = new Set();
  const server = net.createServer((sock) => {
    sockets.add(sock);
    sock.on("close", () => sockets.delete(sock));
    sock.on("error", () => {});
    const state = { upgraded: false, buf: Buffer.alloc(0) };

    sock.on("data", (chunk) => {
      state.buf = state.buf.length ? Buffer.concat([state.buf, chunk]) : chunk;
      if (!state.upgraded) {
        const idx = state.buf.indexOf("\r\n\r\n");
        if (idx < 0) return;
        const head = state.buf.subarray(0, idx).toString("latin1");
        state.buf = state.buf.subarray(idx + 4);
        const keyMatch = head.match(/Sec-WebSocket-Key:\s*([^\r\n]+)/i);
        const key = keyMatch ? keyMatch[1].trim() : "";
        const accept = crypto
          .createHash("sha1")
          .update(key + WS_MAGIC_GUID)
          .digest("base64");

        if (handler.onHandshake) {
          const handled = handler.onHandshake(sock, head, accept);
          if (handled === false) return;
        }
        sock.write(
          "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            `Sec-WebSocket-Accept: ${accept}\r\n\r\n`
        );
        state.upgraded = true;
        handler.onOpen?.(sock);
      }

      for (const frame of decodeClientFrames(state)) {
        if (frame.opcode === 0x8) {
          try {
            sock.end(encodeServerFrame(0x8, Buffer.alloc(0)));
          } catch {}
          return;
        }
        if (frame.opcode === 0x1) {
          handler.onText?.(sock, frame.payload.toString("utf8"));
        }
      }
    });
  });

  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  return {
    port,
    url: `ws://127.0.0.1:${port}/ws`,
    close: async () => {
      for (const s of sockets) {
        try {
          s.destroy();
        } catch {}
      }
      await new Promise((resolve) => server.close(() => resolve()));
    },
  };
}

describe("platform.mjs core helpers", () => {
  it("PLUGIN_VERSION matches plugin.json version", () => {
    const pluginJson = JSON.parse(readFileSync(join(PLUGIN_ROOT, "plugin.json"), "utf8"));
    assert.equal(PLUGIN_VERSION, pluginJson.version);
    assert.match(PLUGIN_VERSION, /^\d+\.\d+\.\d+/);
  });

  it("sanitizeToken normalizes values and honors fallback", () => {
    assert.equal(sanitizeToken("  Hello World! "), "hello_world");
    assert.equal(sanitizeToken("__My-App_01__"), "my-app_01");
    assert.equal(sanitizeToken("!!!", "fallback"), "fallback");
    assert.equal(sanitizeToken("", "dflt"), "dflt");
    assert.equal(sanitizeToken(null), "default");
  });

  it("isInternalModalDialogUrl identifies browser modal pages only", () => {
    assert.equal(isInternalModalDialogUrl("chrome://sync-confirmation/"), true);
    assert.equal(isInternalModalDialogUrl("edge://profile-picker/"), true);
    assert.equal(isInternalModalDialogUrl("chrome://signin-dialog/confirm"), true);
    assert.equal(isInternalModalDialogUrl("https://example.com"), false);
  });
});

describe("platform.mjs vdisplay leases", () => {
  const createdKeys = [];
  after(() => {
    for (const k of createdKeys) {
      removeVdisplayLease(k);
    }
  });

  it("writes, lists (without pruning unrelated files), and removes a unique lease", { skip: IS_WIN }, () => {
    const key = `unit-test-${process.pid}-${Date.now()}-${crypto.randomBytes(4).toString("hex")}`;
    createdKeys.push(key);
    const leasePath = vdisplayLeasePath(key);

    assert.equal(
      writeVdisplayLease({
        key,
        kind: "unit-test",
        ttlMs: 15000,
        pid: process.pid,
        reason: "node_test",
      }),
      true
    );
    assert.equal(existsSync(leasePath), true);

    const live = listLiveVdisplayLeases({ prune: false });
    const entry = live.find((item) => item.key === key);
    assert.ok(entry, "expected newly written test lease to appear in live leases");
    assert.equal(entry.kind, "unit-test");
    assert.equal(entry.pid, process.pid);
    assert.equal(entry.reason, "node_test");
    assert.ok(entry.expiresAtMs > Date.now());

    assert.equal(removeVdisplayLease(key), true);
    assert.equal(existsSync(leasePath), false);
    const afterRemove = listLiveVdisplayLeases({ prune: false });
    assert.equal(afterRemove.some((item) => item.key === key), false);
  });
});

describe("platform.mjs connectWs (RFC 6455)", () => {
  it("exchanges short, extended (126-len), and fragmented text frames", async () => {
    const longPayload = "A".repeat(320);
    const mock = await startMockWsServer({
      onText(sock, text) {
        if (text === "ping-short") {
          sock.write(encodeServerFrame(0x1, Buffer.from("pong-short")));
        } else if (text === "ping-long") {
          sock.write(encodeServerFrame(0x1, Buffer.from(longPayload)));
        } else if (text === "ping-frag") {
          sock.write(encodeServerFrame(0x1, Buffer.from("hello "), false));
          sock.write(encodeServerFrame(0x0, Buffer.from("fragmented"), true));
        }
      },
    });
    const ws = connectWs(mock.url, { timeoutMs: 3000 });
    const received = [];
    const done = new Promise((resolve) => {
      ws.on("message", (msg) => {
        received.push(msg);
        if (received.length === 3) resolve();
      });
    });

    try {
      await ws.ready;
      ws.send("ping-short");
      ws.send("ping-long");
      ws.send("ping-frag");
      await done;
      assert.deepEqual(received, ["pong-short", longPayload, "hello fragmented"]);
    } finally {
      ws.close();
      await mock.close();
    }
  });

  it("emits close event when server sends RFC 6455 close frame (0x8)", async () => {
    const mock = await startMockWsServer({
      onOpen(sock) {
        setTimeout(() => {
          sock.write(encodeServerFrame(0x8, Buffer.alloc(0)));
        }, 20);
      },
    });
    const ws = connectWs(mock.url, { timeoutMs: 3000 });
    const closed = new Promise((resolve, reject) => {
      const t = setTimeout(() => reject(new Error("close event was not emitted")), 1500);
      ws.on("close", () => {
        clearTimeout(t);
        resolve(true);
      });
    });
    try {
      await ws.ready;
      assert.equal(await closed, true);
    } finally {
      ws.close();
      await mock.close();
    }
  });

  it("rejects ready on HTTP handshake failure", async () => {
    const mock = await startMockWsServer({
      onHandshake(sock) {
        sock.end("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n");
        return false;
      },
    });
    const ws = connectWs(mock.url, { timeoutMs: 3000 });
    try {
      await assert.rejects(() => ws.ready, /handshake failed: HTTP\/1\.1 403/);
    } finally {
      ws.close();
      await mock.close();
    }
  });

  it("rejects ready on invalid or missing Sec-WebSocket-Accept header", async () => {
    const mockBad = await startMockWsServer({
      onHandshake(sock) {
        sock.write(
          "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: invalid-accept-value==\r\n\r\n"
        );
        return false;
      },
    });
    const wsBad = connectWs(mockBad.url, { timeoutMs: 3000 });
    try {
      await assert.rejects(() => wsBad.ready, /invalid Sec-WebSocket-Accept/);
    } finally {
      wsBad.close();
      await mockBad.close();
    }

    const mockMissing = await startMockWsServer({
      onHandshake(sock) {
        sock.write(
          "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n\r\n"
        );
        return false;
      },
    });
    const wsMissing = connectWs(mockMissing.url, { timeoutMs: 3000 });
    try {
      await assert.rejects(() => wsMissing.ready, /invalid Sec-WebSocket-Accept/);
    } finally {
      wsMissing.close();
      await mockMissing.close();
    }
  });

  it("rejects ready on handshake timeout without hanging", async () => {
    const mock = await startMockWsServer({
      onHandshake() {
        return false; // Hold socket open without replying
      },
    });
    const ws = connectWs(mock.url, { timeoutMs: 150 });
    try {
      await assert.rejects(() => ws.ready, /timeout/i);
    } finally {
      ws.close();
      await mock.close();
    }
  });

  it("throws on unsupported URL protocol", () => {
    assert.throws(() => connectWs("http://127.0.0.1:9999/ws"), /unsupported ws url/);
  });
});
