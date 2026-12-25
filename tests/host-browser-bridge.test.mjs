import { describe, it, after } from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import http from "node:http";
import net from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";

// Explicitly simulate Node 18/20 where globalThis.WebSocket is absent.
const savedGlobalWebSocket = Object.getOwnPropertyDescriptor(globalThis, "WebSocket");
Object.defineProperty(globalThis, "WebSocket", {
  value: undefined,
  writable: true,
  configurable: true,
});

const bridge = await import("../mcp/host-browser-bridge.mjs");
const { HOST_BROWSERS, cdpWsSession, normalizeBrowserId, probeHostCdp } = bridge;

const WS_MAGIC_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

function encodeServerFrame(opcode, payloadBuf) {
  const b0 = 0x80 | (opcode & 0x0f);
  const len = payloadBuf.length;
  let header;
  if (len < 126) {
    header = Buffer.allocUnsafe(2);
    header[0] = b0;
    header[1] = len;
  } else {
    header = Buffer.allocUnsafe(4);
    header[0] = b0;
    header[1] = 126;
    header.writeUInt16BE(len, 2);
  }
  return Buffer.concat([header, payloadBuf]);
}

function decodeClientFrames(state) {
  const frames = [];
  for (;;) {
    if (state.buf.length < 2) break;
    const opcode = state.buf[0] & 0x0f;
    const masked = (state.buf[1] & 0x80) !== 0;
    let len = state.buf[1] & 0x7f;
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
      const copy = Buffer.allocUnsafe(len);
      for (let i = 0; i < len; i++) copy[i] = payload[i] ^ mask[i & 3];
      payload = copy;
    }
    frames.push({ opcode, payload });
  }
  return frames;
}

async function startMockCdpServer(handler) {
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
        if (handler.onHandshake && handler.onHandshake(sock, head) === false) return;
        const keyMatch = head.match(/Sec-WebSocket-Key:\s*([^\r\n]+)/i);
        const accept = crypto
          .createHash("sha1")
          .update((keyMatch ? keyMatch[1].trim() : "") + WS_MAGIC_GUID)
          .digest("base64");
        sock.write(
          "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            `Sec-WebSocket-Accept: ${accept}\r\n\r\n`
        );
        state.upgraded = true;
      }

      for (const frame of decodeClientFrames(state)) {
        if (frame.opcode === 0x8) {
          try {
            sock.end(encodeServerFrame(0x8, Buffer.alloc(0)));
          } catch {}
          return;
        }
        if (frame.opcode === 0x1) {
          let msg;
          try {
            msg = JSON.parse(frame.payload.toString("utf8"));
          } catch {
            continue;
          }
          handler.onCommand?.(sock, msg);
        }
      }
    });
  });

  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  return {
    port,
    url: `ws://127.0.0.1:${port}/devtools/browser/test`,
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

after(() => {
  if (savedGlobalWebSocket) {
    Object.defineProperty(globalThis, "WebSocket", savedGlobalWebSocket);
  } else {
    delete globalThis.WebSocket;
  }
});

describe("host-browser-bridge.mjs pure helpers (WebSocket=undefined)", () => {
  it("runs with globalThis.WebSocket explicitly undefined", () => {
    assert.equal(globalThis.WebSocket, undefined);
    assert.equal(typeof bridge.listHostBrowserTabs, "function");
    assert.equal(typeof bridge.executeHostBrowserAction, "function");
    assert.equal(typeof bridge.cdpWsSession, "function");
    assert.ok(HOST_BROWSERS.chrome);
  });

  it("normalizeBrowserId maps known browser names", () => {
    assert.equal(normalizeBrowserId(""), "all");
    assert.equal(normalizeBrowserId("AUTO"), "all");
    assert.equal(normalizeBrowserId("Google Chrome"), "chrome");
    assert.equal(normalizeBrowserId("msedge"), "edge");
    assert.equal(normalizeBrowserId("Safari"), "safari");
    assert.equal(normalizeBrowserId("Brave Browser"), "brave");
    assert.equal(normalizeBrowserId("firefox"), "firefox");
  });

  it("probeHostCdp discovers both HTTP /json/version and Chrome 136+ passive WS endpoints", async () => {
    const tmpUserData = mkdtempSync(join(tmpdir(), "quiet-host-cdp-test-"));
    const httpServer = http.createServer((req, res) => {
      if (req.url === "/json/version") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(
          JSON.stringify({
            Browser: "MockChrome/136.0",
            webSocketDebuggerUrl: `ws://127.0.0.1:${httpServer.address().port}/devtools/browser/mock`,
          })
        );
        return;
      }
      res.writeHead(404);
      res.end();
    });
    const tcpOnly = net.createServer((sock) => {
      sock.on("error", () => {});
    });

    try {
      await new Promise((resolve) => httpServer.listen(0, "127.0.0.1", resolve));
      const httpPort = httpServer.address().port;
      writeFileSync(join(tmpUserData, "DevToolsActivePort"), `${httpPort}\n/devtools/browser/http\n`, "utf8");

      const httpHit = await probeHostCdp(
        { kind: "chromium", appName: "Chrome", userDataDir: tmpUserData },
        async (url) => {
          const r = await fetch(url);
          return r.json();
        }
      );
      assert.equal(httpHit.port, httpPort);
      assert.equal(httpHit.httpAvailable, true);
      assert.equal(httpHit.source, "DevToolsActivePort");

      await new Promise((resolve) => tcpOnly.listen(0, "127.0.0.1", resolve));
      const tcpPort = tcpOnly.address().port;
      writeFileSync(join(tmpUserData, "DevToolsActivePort"), `${tcpPort}\n/devtools/browser/ws\n`, "utf8");

      const wsHit = await probeHostCdp(
        { kind: "chromium", appName: "Chrome", userDataDir: tmpUserData },
        async () => {
          throw new Error("HTTP disabled");
        }
      );
      assert.equal(wsHit.port, tcpPort);
      assert.equal(wsHit.httpAvailable, false);
      assert.equal(wsHit.source, "DevToolsActivePort_ws");
      assert.equal(wsHit.wsUrl, `ws://127.0.0.1:${tcpPort}/devtools/browser/ws`);
    } finally {
      await new Promise((resolve) => httpServer.close(() => resolve()));
      await new Promise((resolve) => tcpOnly.close(() => resolve()));
      rmSync(tmpUserData, { recursive: true, force: true });
    }
  });
});

describe("host-browser-bridge.mjs cdpWsSession (Node 18/20 compatible)", () => {
  it("runs multi-step CDP JSON-RPC commands with sessionId", async () => {
    const seen = [];
    const mock = await startMockCdpServer({
      onCommand(sock, msg) {
        seen.push(msg);
        if (msg.method === "Target.attachToTarget") {
          sock.write(encodeServerFrame(0x1, Buffer.from(JSON.stringify({ id: msg.id, result: { sessionId: "sid-1" } }))));
        } else if (msg.method === "Runtime.evaluate") {
          sock.write(
            encodeServerFrame(
              0x1,
              Buffer.from(JSON.stringify({ id: msg.id, result: { result: { value: `ok:${msg.sessionId}` } } }))
            )
          );
        }
      },
    });
    try {
      const out = await cdpWsSession(
        mock.url,
        async (sendCmd) => {
          const attached = await sendCmd("Target.attachToTarget", { targetId: "t1", flatten: true });
          const ev = await sendCmd("Runtime.evaluate", { expression: "1+1" }, attached.sessionId);
          return ev.result.value;
        },
        3000
      );
      assert.equal(out, "ok:sid-1");
      assert.equal(seen.length, 2);
      assert.equal(seen[1].sessionId, "sid-1");
    } finally {
      await mock.close();
    }
  });

  it("propagates CDP RPC errors cleanly", async () => {
    const mock = await startMockCdpServer({
      onCommand(sock, msg) {
        sock.write(
          encodeServerFrame(0x1, Buffer.from(JSON.stringify({ id: msg.id, error: { message: "target vanished" } })))
        );
      },
    });
    try {
      await assert.rejects(
        () => cdpWsSession(mock.url, (sendCmd) => sendCmd("Target.getTargets", {}), 2000),
        /target vanished/
      );
    } finally {
      await mock.close();
    }
  });

  it("rejects pending RPC promptly when server sends Close frame", async () => {
    const mock = await startMockCdpServer({
      onCommand(sock) {
        sock.write(encodeServerFrame(0x8, Buffer.alloc(0)));
      },
    });
    try {
      await assert.rejects(
        () => cdpWsSession(mock.url, (sendCmd) => sendCmd("Target.getTargets", {}), 3000),
        /WebSocket closed/i
      );
    } finally {
      await mock.close();
    }
  });

  it("rejects on session timeout when server stops replying", async () => {
    const mock = await startMockCdpServer({
      onCommand() {
        // Intentionally never reply
      },
    });
    try {
      await assert.rejects(
        () => cdpWsSession(mock.url, (sendCmd) => sendCmd("Target.getTargets", {}), 150),
        /timed out/i
      );
    } finally {
      await mock.close();
    }
  });

  it("rejects cleanly on handshake failure, callback error, and invalid URL", async () => {
    await assert.rejects(() => cdpWsSession("http://127.0.0.1:1/bad", async () => 1, 500), /unsupported ws url/);

    const mockFail = await startMockCdpServer({
      onHandshake(sock) {
        sock.end("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n");
        return false;
      },
    });
    try {
      await assert.rejects(
        () => cdpWsSession(mockFail.url, async () => 1, 2000),
        /handshake failed: HTTP\/1\.1 403/
      );
    } finally {
      await mockFail.close();
    }

    const mockThrow = await startMockCdpServer({});
    try {
      await assert.rejects(
        () =>
          cdpWsSession(
            mockThrow.url,
            async () => {
              throw new Error("boom inside callback");
            },
            2000
          ),
        /boom inside callback/
      );
    } finally {
      await mockThrow.close();
    }
  });
});
