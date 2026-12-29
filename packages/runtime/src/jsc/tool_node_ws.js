// Lazy-loaded RFC 6455 WebSocket client and Bun.serve({ websocket }) server.
globalThis.__home_tool_init_ws = function(deps) {
  'use strict';
  const { builtins, Buffer } = deps;
  // ---- 9. RFC 6455 WebSocket client, Bun.cron.parse, node:tls/http2/inspector ----
  if (typeof globalThis.WebSocket !== 'function' && builtins.net && builtins.crypto) {
    const net = builtins.net;
    const crypto = builtins.crypto;
    const wsStates = new WeakMap();
    function getWsState(ws) {
      const s = wsStates.get(ws);
      if (!s) throw new TypeError('Invalid WebSocket receiver');
      return s;
    }
    class WebSocket extends EventTarget {
      constructor(url, protocols) {
        super();
        const u = new URL(String(url));
        if (u.protocol !== 'ws:' && u.protocol !== 'wss:') {
          throw new SyntaxError(`The URL's scheme must be either 'ws' or 'wss'. '${u.protocol}' is not allowed.`);
        }

        const ah = globalThis.__home_async_hooks_internal;
        const alsCtor = builtins.async_hooks && builtins.async_hooks.AsyncLocalStorage;
        const wsAlsRun = (alsCtor && typeof alsCtor.snapshot === 'function') ? alsCtor.snapshot() : null;
        const wsFrame = ah ? ah.captureFrame() : undefined;
        const wsAsyncId = ah ? ah.allocId() : 0;
        const wsTriggerId = ah ? ah.executionAsyncId() : 0;
        if (ah && wsAsyncId > 0) ah.emitInit(wsAsyncId, 'WebSocket', wsTriggerId, this);
        const runInWsScope = (fn) => {
          const runBody = () => {
            if (ah && wsAsyncId > 0) {
              return ah.runWithScope(wsAsyncId, wsTriggerId, this, wsFrame, fn, this, []);
            }
            return fn();
          };
          return wsAlsRun ? wsAlsRun(runBody) : runBody();
        };

        const port = Number(u.port) || (u.protocol === 'wss:' ? 443 : 80);
        const host = u.hostname || '127.0.0.1';
        const key = crypto.randomBytes(16).toString('base64');
        const sock = net.connect(port, host);
        const state = {
          url: u.href,
          protocol: '',
          extensions: '',
          bufferedAmount: 0,
          binaryType: 'blob',
          readyState: 0, // CONNECTING
          onopen: null,
          onmessage: null,
          onerror: null,
          onclose: null,
          runInWsScope,
          wsAsyncId,
          sock,
        };
        wsStates.set(this, state);
        let upgraded = false;
        let rxChunks = [];
        let rxLen = 0;
        const compactRx = () => {
          if (rxChunks.length === 0) return Buffer.alloc(0);
          if (rxChunks.length === 1) return rxChunks[0];
          const flat = Buffer.concat(rxChunks, rxLen);
          rxChunks = [flat];
          return flat;
        };
        const peekRxByte = (idx) => {
          let rem = idx;
          for (let i = 0; i < rxChunks.length; i++) {
            const c = rxChunks[i];
            if (rem < c.byteLength) return c[rem];
            rem -= c.byteLength;
          }
          return 0;
        };
        const consumeRx = (n) => {
          if (n <= 0) return;
          if (n >= rxLen) { rxChunks = []; rxLen = 0; return; }
          rxLen -= n;
          let rem = n;
          while (rem > 0 && rxChunks.length > 0) {
            const head = rxChunks[0];
            if (rem >= head.byteLength) {
              rem -= head.byteLength;
              rxChunks.shift();
            } else {
              rxChunks[0] = head.subarray(rem);
              rem = 0;
            }
          }
        };

        sock.on('connect', () => {
          const path = (u.pathname || '/') + (u.search || '');
          let req = `GET ${path} HTTP/1.1\r\nHost: ${u.host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: 13\r\n`;
          if (protocols) {
            if (typeof protocols === 'string') {
              req += `Sec-WebSocket-Protocol: ${protocols}\r\n`;
            } else if (Array.isArray(protocols)) {
              if (protocols.length > 0) req += `Sec-WebSocket-Protocol: ${protocols.join(', ')}\r\n`;
            } else if (typeof protocols === 'object') {
              if (protocols.protocols) {
                const p = protocols.protocols;
                req += `Sec-WebSocket-Protocol: ${Array.isArray(p) ? p.join(', ') : String(p)}\r\n`;
              }
              if (protocols.headers && typeof protocols.headers === 'object') {
                const h = protocols.headers;
                const pairs = typeof h.forEach === 'function'
                  ? (() => { const a = []; h.forEach((v, k) => a.push([k, v])); return a; })()
                  : Object.entries(h);
                for (let i = 0; i < pairs.length; i++) {
                  const hk = String(pairs[i][0]);
                  const hv = pairs[i][1];
                  if (hv !== undefined && hv !== null) req += `${hk}: ${String(hv)}\r\n`;
                }
              }
            }
          }
          req += '\r\n';
          sock.write(req);
        });

        let fragOpcode = 0;
        let fragChunks = [];
        const expectedAccept = crypto.createHash('sha1').update(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');

        sock.on('data', (chunk) => {
          const piece = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
          if (piece.byteLength > 0) {
            rxChunks.push(piece);
            rxLen += piece.byteLength;
          }
          if (!upgraded) {
            const buf = compactRx();
            const idx = buf.indexOf('\r\n\r\n');
            if (idx === -1) return;
            const head = buf.subarray(0, idx).toString('utf8');
            consumeRx(idx + 4);
            if (!head.startsWith('HTTP/1.1 101')) {
              runInWsScope(() => this._fail(new Error('WebSocket handshake failed'), 1002));
              return;
            }
            const hdrLines = head.split('\r\n').slice(1);
            let gotAccept = null;
            for (const line of hdrLines) {
              const colon = line.indexOf(':');
              if (colon <= 0) continue;
              const hk = line.slice(0, colon).trim().toLowerCase();
              const hv = line.slice(colon + 1).trim();
              if (hk === 'sec-websocket-accept') gotAccept = hv;
              else if (hk === 'sec-websocket-protocol') state.protocol = hv;
              else if (hk === 'sec-websocket-extensions') state.extensions = hv;
            }
            if (gotAccept !== expectedAccept) {
              runInWsScope(() => this._fail(new Error('Invalid Sec-WebSocket-Accept header'), 1002));
              return;
            }
            upgraded = true;
            state.readyState = 1; // OPEN
            const ev = new Event('open');
            runInWsScope(() => {
              if (typeof state.onopen === 'function') state.onopen.call(this, ev);
              this.dispatchEvent(ev);
            });
          }
          // Parse RFC 6455 frames in O(N) by only compacting once a complete frame has arrived
          while (rxLen >= 2) {
            const b0 = peekRxByte(0), b1 = peekRxByte(1);
            const fin = (b0 & 0x80) !== 0;
            const opcode = b0 & 0x0f;
            const masked = (b1 & 0x80) !== 0;
            let len = b1 & 0x7f;
            let off = 2;
            if (len === 126) {
              if (rxLen < 4) break;
              len = (peekRxByte(2) << 8) | peekRxByte(3);
              off = 4;
            } else if (len === 127) {
              if (rxLen < 10) break;
              let big = 0;
              for (let k = 2; k < 10; k++) big = big * 256 + peekRxByte(k);
              len = big;
              off = 10;
            }
            const maskLen = masked ? 4 : 0;
            const frameTotal = off + maskLen + len;
            if (rxLen < frameTotal) break;
            const buf = compactRx();
            let payload = buf.subarray(off + maskLen, frameTotal);
            if (masked) {
              const mask = buf.subarray(off, off + 4);
              const unmasked = Buffer.allocUnsafe(len);
              for (let i = 0; i < len; i++) unmasked[i] = payload[i] ^ mask[i & 3];
              payload = unmasked;
            } else {
              payload = Buffer.from(payload);
            }
            consumeRx(frameTotal);
            if (opcode === 0x8) {
              const code = payload.byteLength >= 2 ? ((payload[0] << 8) | payload[1]) : 1005;
              const reason = payload.byteLength > 2 ? payload.subarray(2).toString('utf8') : '';
              runInWsScope(() => this._finishClose(code, reason, true));
              if (ah && wsAsyncId > 0) ah.emitDestroy(wsAsyncId);
              return;
            } else if (opcode === 0x9) {
              this._sendFrame(0xA, payload); // pong
            } else if (opcode === 0xA) {
              // pong received
            } else if (opcode === 0x1 || opcode === 0x2 || opcode === 0x0) {
              let finalOpcode = opcode;
              let finalPayload = payload;
              if (opcode !== 0x0 && !fin) {
                fragOpcode = opcode;
                fragChunks = [payload];
                continue;
              } else if (opcode === 0x0) {
                fragChunks.push(payload);
                if (!fin) continue;
                finalOpcode = fragOpcode || 0x2;
                finalPayload = Buffer.concat(fragChunks);
                fragOpcode = 0;
                fragChunks = [];
              }
              const data = finalOpcode === 0x1
                ? finalPayload.toString('utf8')
                : (state.binaryType === 'arraybuffer'
                    ? finalPayload.buffer.slice(finalPayload.byteOffset, finalPayload.byteOffset + finalPayload.byteLength)
                    : (state.binaryType === 'nodebuffer' ? finalPayload : new Blob([finalPayload])));
              const ev = new MessageEvent('message', { data });
              runInWsScope(() => {
                if (typeof state.onmessage === 'function') state.onmessage.call(this, ev);
                this.dispatchEvent(ev);
              });
            }
          }
        });

        sock.on('error', (err) => runInWsScope(() => this._fail(err, 1006)));
        sock.on('close', () => {
          if (state.readyState !== 3) {
            runInWsScope(() => this._finishClose(1006, '', false));
          }
          if (ah && wsAsyncId > 0) ah.emitDestroy(wsAsyncId);
        });
      }

      get url() { return getWsState(this).url; }
      get protocol() { return getWsState(this).protocol; }
      get extensions() { return getWsState(this).extensions; }
      get bufferedAmount() { return getWsState(this).bufferedAmount; }
      get readyState() { return getWsState(this).readyState; }
      get binaryType() { return getWsState(this).binaryType; }
      set binaryType(val) { getWsState(this).binaryType = String(val); }
      get onopen() { return getWsState(this).onopen; }
      set onopen(fn) { getWsState(this).onopen = typeof fn === 'function' ? fn : null; }
      get onmessage() { return getWsState(this).onmessage; }
      set onmessage(fn) { getWsState(this).onmessage = typeof fn === 'function' ? fn : null; }
      get onerror() { return getWsState(this).onerror; }
      set onerror(fn) { getWsState(this).onerror = typeof fn === 'function' ? fn : null; }
      get onclose() { return getWsState(this).onclose; }
      set onclose(fn) { getWsState(this).onclose = typeof fn === 'function' ? fn : null; }

      _sendFrame(opcode, payloadBuf) {
        const state = getWsState(this);
        if (!state.sock || (state.readyState !== 1 && !(opcode === 0x8 && state.readyState === 2))) return;
        const len = payloadBuf.byteLength;
        const mask = crypto.randomBytes(4);
        let header;
        if (len < 126) {
          header = Buffer.from([0x80 | opcode, 0x80 | len]);
        } else if (len < 65536) {
          header = Buffer.from([0x80 | opcode, 0x80 | 126, (len >> 8) & 0xff, len & 0xff]);
        } else {
          header = Buffer.alloc(10);
          header[0] = 0x80 | opcode;
          header[1] = 0x80 | 127;
          header.writeBigUInt64BE(BigInt(len), 2);
        }
        const masked = Buffer.allocUnsafe(len);
        for (let i = 0; i < len; i++) masked[i] = payloadBuf[i] ^ mask[i & 3];
        state.sock.write(Buffer.concat([header, mask, masked]));
      }

      send(data) {
        const state = getWsState(this);
        if (state.readyState === 0) throw new DOMException('WebSocket is still in CONNECTING state.', 'InvalidStateError');
        if (state.readyState !== 1) return;
        if (typeof data === 'string') {
          this._sendFrame(0x1, Buffer.from(data, 'utf8'));
        } else if (ArrayBuffer.isView(data)) {
          this._sendFrame(0x2, Buffer.from(data.buffer, data.byteOffset, data.byteLength));
        } else if (data instanceof ArrayBuffer) {
          this._sendFrame(0x2, Buffer.from(data));
        } else {
          this._sendFrame(0x1, Buffer.from(String(data), 'utf8'));
        }
      }

      close(code, reason = '') {
        const state = getWsState(this);
        if (state.readyState >= 2) return;
        const wasOpen = state.readyState === 1;
        state.readyState = 2;
        if (wasOpen) {
          const rBuf = Buffer.from(String(reason), 'utf8');
          // Without a code the frame is empty, and both ends report 1005.
          const payload = Buffer.alloc(code === undefined ? 0 : 2 + rBuf.byteLength);
          if (code !== undefined) {
            payload.writeUInt16BE(code, 0);
            rBuf.copy(payload, 2);
          }
          try { this._sendFrame(0x8, payload); } catch {}
        }
        this._finishClose(code === undefined ? 1005 : code, String(reason), true);
      }

      _fail(err, closeCode = 1006) {
        const state = getWsState(this);
        const ev = new Event('error');
        ev.error = err;
        ev.message = err && err.message || '';
        if (typeof state.onerror === 'function') state.onerror.call(this, ev);
        this.dispatchEvent(ev);
        this._finishClose(closeCode, '', false);
      }

      _finishClose(code, reason, wasClean) {
        const state = getWsState(this);
        if (state.readyState === 3) return;
        state.readyState = 3;
        if (state.sock && !state.sock.destroyed) {
          if (wasClean) {
            try { state.sock.end(); } catch { state.sock.destroy(); }
          } else {
            state.sock.destroy();
          }
        }
        const ev = new Event('close');
        ev.code = code;
        ev.reason = reason;
        ev.wasClean = wasClean;
        if (typeof state.onclose === 'function') state.onclose.call(this, ev);
        this.dispatchEvent(ev);
      }
    }
    WebSocket.CONNECTING = 0;
    WebSocket.OPEN = 1;
    WebSocket.CLOSING = 2;
    WebSocket.CLOSED = 3;
    globalThis.WebSocket = WebSocket;
  }

  // ---- 9b. Real RFC 6455 Bun.serve({ websocket }) HTTP/1.1 + WebSocket server ----
  if (globalThis.Bun && typeof globalThis.Bun.serve === 'function' && builtins.net && builtins.crypto) {
    const origBunServe = globalThis.Bun.serve;
    const netMod = builtins.net;
    const cryptoMod = builtins.crypto;
    const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
    const DETACH = Symbol.for('home.serve.detach');
    // Windows has a server of its own that cannot give a connection away yet.
    const canDetach = globalThis.process.platform !== 'win32';
    const HTTP_REASONS = {
      101: 'Switching Protocols', 200: 'OK', 201: 'Created', 202: 'Accepted', 204: 'No Content',
      301: 'Moved Permanently', 302: 'Found', 304: 'Not Modified', 307: 'Temporary Redirect', 308: 'Permanent Redirect',
      400: 'Bad Request', 401: 'Unauthorized', 403: 'Forbidden', 404: 'Not Found', 405: 'Method Not Allowed',
      409: 'Conflict', 413: 'Payload Too Large', 426: 'Upgrade Required', 429: 'Too Many Requests',
      500: 'Internal Server Error', 502: 'Bad Gateway', 503: 'Service Unavailable',
    };

    function encodeServerWsFrame(opcode, payloadBuf) {
      const len = payloadBuf.byteLength;
      let header;
      if (len < 126) {
        header = Buffer.from([0x80 | opcode, len]);
      } else if (len < 65536) {
        header = Buffer.from([0x80 | opcode, 126, (len >> 8) & 0xff, len & 0xff]);
      } else {
        header = Buffer.alloc(10);
        header[0] = 0x80 | opcode;
        header[1] = 127;
        header.writeBigUInt64BE(BigInt(len), 2);
      }
      return len > 0 ? Buffer.concat([header, payloadBuf]) : header;
    }

    function decodeChunkedBody(raw) {
      const chunks = [];
      let off = 0;
      while (off < raw.byteLength) {
        const crlf = raw.indexOf('\r\n', off);
        if (crlf === -1) return null;
        const sizeLine = raw.subarray(off, crlf).toString('ascii').split(';')[0].trim();
        const size = parseInt(sizeLine, 16);
        if (Number.isNaN(size) || size < 0) return null;
        off = crlf + 2;
        if (size === 0) {
          if (off + 2 > raw.byteLength) return null;
          return { body: Buffer.concat(chunks), consumed: off + 2 };
        }
        if (off + size + 2 > raw.byteLength) return null;
        chunks.push(raw.subarray(off, off + size));
        off += size + 2;
      }
      return null;
    }

    // The WebSocket half of a server: its open sockets, their topics and frames.
    // `open` takes over a connection once the server has read its request.
    function createServerSockets(initialHandler) {
      let handler = initialHandler || {};
      const active = new Set();
      const topics = new Map();

      const call = (name, ...args) => {
        if (typeof handler[name] !== 'function') return;
        try {
          const result = handler[name](...args);
          if (result && typeof result.catch === 'function') result.catch(() => {});
        } catch {}
      };
      const bytesOf = (data) => {
        if (data instanceof ArrayBuffer) return Buffer.from(data);
        if (ArrayBuffer.isView(data)) return Buffer.from(data.buffer, data.byteOffset, data.byteLength);
        return Buffer.from(String(data), 'utf8');
      };
      const isBinary = (data) => data instanceof ArrayBuffer || ArrayBuffer.isView(data);

      function publish(topic, data, sender) {
        const members = topics.get(String(topic));
        if (!members) return 0;
        let reached = false;
        for (const member of Array.from(members)) {
          if (member !== sender && member.send(data) !== 0) reached = true;
        }
        return reached ? bytesOf(data).byteLength : 0;
      }

      function open(connection) {
        const { header, options } = connection;
        const key = header('sec-websocket-key');
        if (!key || !(header('upgrade') || '').toLowerCase().includes('websocket')) return false;
        const taken = connection.take();
        if (!taken) return false;
        const sock = taken.socket;

        const accept = cryptoMod.createHash('sha1').update(key.trim() + WS_GUID).digest('base64');
        const lines = [
          'HTTP/1.1 101 Switching Protocols',
          'Upgrade: websocket',
          'Connection: Upgrade',
          `Sec-WebSocket-Accept: ${accept}`,
        ];
        const extra = options && options.headers;
        if (extra && typeof extra.forEach === 'function') extra.forEach((v, k) => lines.push(`${k}: ${v}`));
        else if (extra && typeof extra === 'object') {
          for (const [k, v] of Object.entries(extra)) {
            if (v !== undefined && v !== null) lines.push(`${k}: ${v}`);
          }
        }
        sock.write(lines.join('\r\n') + '\r\n\r\n');

        const joined = new Set();
        let closed = false;
        let blocked = false;
        let buf = Buffer.from(taken.rest);
        let fragOpcode = 0;
        let fragChunks = [];

        const finishClose = (code, reason) => {
          if (closed) return;
          closed = true;
          ws.readyState = 3;
          active.delete(ws);
          for (const topic of Array.from(joined)) leave(topic);
          call('close', ws, code, reason);
        };
        const leave = (topic) => {
          joined.delete(topic);
          const members = topics.get(topic);
          if (!members) return;
          members.delete(ws);
          if (members.size === 0) topics.delete(topic);
        };
        // As in Bun: the size when it went out, -1 when it is waiting for the
        // reader, and 0 when it was dropped.
        const sendFrame = (opcode, payload) => {
          if (closed || ws.readyState !== 1 || sock.destroyed) return 0;
          const limit = handler.backpressureLimit === undefined ? 16 * 1024 * 1024 : Number(handler.backpressureLimit);
          if (sock.writableLength > limit) return 0;
          sock.write(encodeServerWsFrame(opcode, payload));
          if (sock.writableLength === 0) return payload.byteLength;
          blocked = true;
          return -1;
        };

        const ws = {
          data: options && options.data !== undefined ? options.data : undefined,
          readyState: 1,
          binaryType: 'nodebuffer',
          remoteAddress: sock.remoteAddress || '127.0.0.1',
          get subscriptions() { return Array.from(joined); },
          send(data) { return sendFrame(isBinary(data) ? 0x2 : 0x1, bytesOf(data)); },
          sendText(text) { return sendFrame(0x1, bytesOf(String(text))); },
          sendBinary(bytes) { return sendFrame(0x2, bytesOf(bytes)); },
          ping(data) { return sendFrame(0x9, data === undefined ? Buffer.alloc(0) : bytesOf(data)); },
          pong(data) { return sendFrame(0xA, data === undefined ? Buffer.alloc(0) : bytesOf(data)); },
          getBufferedAmount() { return sock.writableLength; },
          cork(fn) { return fn(ws); },
          close(code = 1000, reason = '') {
            if (closed) return;
            const text = Buffer.from(String(reason || ''), 'utf8');
            const payload = Buffer.alloc(2 + text.byteLength);
            payload.writeUInt16BE(code, 0);
            text.copy(payload, 2);
            try {
              if (!sock.destroyed) sock.write(encodeServerWsFrame(0x8, payload));
            } catch {}
            // Invoke websocket.close synchronously per Bun's ServerWebSocket contract
            finishClose(code, String(reason || ''));
            try { sock.end(); } catch {}
          },
          terminate() {
            if (closed) return;
            finishClose(1006, '');
            try { sock.destroy(); } catch {}
          },
          subscribe(topic) {
            const name = String(topic);
            joined.add(name);
            let members = topics.get(name);
            if (!members) topics.set(name, members = new Set());
            members.add(ws);
            return true;
          },
          unsubscribe(topic) { leave(String(topic)); return true; },
          isSubscribed(topic) { return joined.has(String(topic)); },
          publish(topic, data) { return publish(topic, data, ws); },
          publishText(topic, text) { return publish(topic, String(text), ws); },
          publishBinary(topic, bytes) { return publish(topic, bytes, ws); },
        };
        const typed = (payload) => {
          if (ws.binaryType === 'uint8array') return new Uint8Array(payload);
          if (ws.binaryType === 'arraybuffer') return new Uint8Array(payload).buffer;
          return payload;
        };

        function readFrames() {
          while (!closed && buf.byteLength >= 2) {
            const fin = (buf[0] & 0x80) !== 0;
            const opcode = buf[0] & 0x0f;
            const masked = (buf[1] & 0x80) !== 0;
            let len = buf[1] & 0x7f;
            let off = 2;
            if (len === 126) {
              if (buf.byteLength < 4) return;
              len = buf.readUInt16BE(2);
              off = 4;
            } else if (len === 127) {
              if (buf.byteLength < 10) return;
              len = Number(buf.readBigUInt64BE(2));
              off = 10;
            }
            if (len > (handler.maxPayloadLength === undefined ? 16 * 1024 * 1024 : Number(handler.maxPayloadLength))) {
              ws.terminate();
              return;
            }
            const start = off + (masked ? 4 : 0);
            if (buf.byteLength < start + len) return;
            const payload = Buffer.from(buf.subarray(start, start + len));
            if (masked) {
              for (let i = 0; i < len; i++) payload[i] ^= buf[off + (i & 3)];
            }
            buf = buf.subarray(start + len);

            if (opcode === 0x8) {
              const code = payload.byteLength >= 2 ? payload.readUInt16BE(0) : 1005;
              try {
                if (!sock.destroyed) sock.write(encodeServerWsFrame(0x8, payload));
              } catch {}
              finishClose(code, payload.byteLength > 2 ? payload.subarray(2).toString('utf8') : '');
              try { sock.end(); } catch {}
            } else if (opcode === 0x9) {
              sendFrame(0xA, payload);
              call('ping', ws, payload);
            } else if (opcode === 0xA) {
              call('pong', ws, payload);
            } else if (opcode <= 0x2) {
              if (opcode !== 0x0) {
                fragOpcode = opcode;
                fragChunks = [];
              }
              fragChunks.push(payload);
              if (!fin) continue;
              const whole = fragChunks.length === 1 ? payload : Buffer.concat(fragChunks);
              fragChunks = [];
              call('message', ws, fragOpcode === 0x1 ? whole.toString('utf8') : typed(whole));
            }
          }
        }

        sock.on('close', () => finishClose(1006, ''));
        sock.on('error', () => finishClose(1006, ''));
        sock.on('drain', () => {
          if (!blocked || closed) return;
          blocked = false;
          call('drain', ws);
        });
        active.add(ws);
        // Bun runs `open` before `upgrade` returns, so nothing arrives ahead of it.
        call('open', ws);
        sock.on('data', (chunk) => {
          buf = buf.byteLength > 0 ? Buffer.concat([buf, chunk]) : Buffer.from(chunk);
          readFrames();
        });
        if (buf.byteLength > 0) queueMicrotask(readFrames);
        return true;
      }

      return {
        open,
        publish: (topic, data) => publish(topic, data, null),
        subscriberCount: (topic) => { const members = topics.get(String(topic)); return members ? members.size : 0; },
        get size() { return active.size; },
        closeAll() { for (const ws of Array.from(active)) ws.terminate(); },
        reload(next) { handler = next || {}; },
      };
    }

    function serveWithWebSocket(options) {
      const hostname = options.hostname || '0.0.0.0';
      const requestedPort = options.port !== undefined ? Number(options.port) : 3000;
      let fetchHandler = typeof options.fetch === 'function' ? options.fetch : () => new Response('Not Found', { status: 404 });
      let errorHandler = typeof options.error === 'function' ? options.error : null;
      const sockets = createServerSockets(options.websocket);

      const upgradeCtxMap = new WeakMap();
      const activeSockets = new Set();
      let pendingCount = 0;
      let stopped = false;

      async function writeHttpResponse(socket, resp, keepAlive) {
        if (socket.destroyed) return;
        const status = Number((resp && resp.status) || 200);
        const reason = (resp && resp.statusText) || HTTP_REASONS[status] || 'OK';
        let bodyBuf = Buffer.alloc(0);
        if (resp) {
          if (resp._bodyBytes instanceof Uint8Array) {
            bodyBuf = Buffer.from(resp._bodyBytes.buffer, resp._bodyBytes.byteOffset, resp._bodyBytes.byteLength);
          } else if (typeof resp.arrayBuffer === 'function') {
            try {
              const ab = await resp.arrayBuffer();
              bodyBuf = Buffer.from(ab);
            } catch {}
          }
        }
        if (socket.destroyed) return;
        const headerLines = [`HTTP/1.1 ${status} ${reason}`];
        let hasContentLength = false;
        let hasConnection = false;
        if (resp && resp.headers && typeof resp.headers.forEach === 'function') {
          resp.headers.forEach((v, k) => {
            const lk = String(k).toLowerCase();
            if (lk === 'content-length') hasContentLength = true;
            if (lk === 'connection') hasConnection = true;
            headerLines.push(`${k}: ${v}`);
          });
        }
        if (!hasContentLength) headerLines.push(`content-length: ${bodyBuf.byteLength}`);
        if (!hasConnection) headerLines.push(`connection: ${keepAlive ? 'keep-alive' : 'close'}`);
        const headBuf = Buffer.from(headerLines.join('\r\n') + '\r\n\r\n', 'utf8');
        socket.write(bodyBuf.byteLength > 0 ? Buffer.concat([headBuf, bodyBuf]) : headBuf);
        if (!keepAlive) socket.end();
      }

      function onTcpConnection(socket) {
        activeSockets.add(socket);
        let buf = Buffer.alloc(0);
        let upgraded = false;

        socket.on('close', () => { activeSockets.delete(socket); });
        socket.on('error', () => {});

        function pumpHttp() {
          while (!upgraded && !socket.destroyed) {
            const headEnd = buf.indexOf('\r\n\r\n');
            if (headEnd === -1) return;
            const headStr = buf.subarray(0, headEnd).toString('utf8');
            const lines = headStr.split('\r\n');
            if (lines.length === 0) { socket.destroy(); return; }
            const reqLine = lines[0].split(' ');
            const method = (reqLine[0] || 'GET').toUpperCase();
            const target = reqLine[1] || '/';
            const headersObj = Object.create(null);
            const headerPairs = [];
            for (let i = 1; i < lines.length; i++) {
              const colon = lines[i].indexOf(':');
              if (colon <= 0) continue;
              const k = lines[i].slice(0, colon).trim();
              const v = lines[i].slice(colon + 1).trim();
              const lk = k.toLowerCase();
              headersObj[lk] = lk in headersObj ? `${headersObj[lk]}, ${v}` : v;
              headerPairs.push([k, v]);
            }

            const bodyStart = headEnd + 4;
            const te = (headersObj['transfer-encoding'] || '').toLowerCase();
            let bodyBytes = null;
            let consumed = bodyStart;
            if (te.includes('chunked')) {
              const decoded = decodeChunkedBody(buf.subarray(bodyStart));
              if (!decoded) return;
              bodyBytes = decoded.body;
              consumed = bodyStart + decoded.consumed;
            } else if (headersObj['content-length'] !== undefined) {
              const cl = parseInt(headersObj['content-length'], 10) || 0;
              if (buf.byteLength < bodyStart + cl) return;
              bodyBytes = cl > 0 ? Buffer.from(buf.subarray(bodyStart, bodyStart + cl)) : null;
              consumed = bodyStart + cl;
            }
            buf = buf.subarray(consumed);

            const reqHost = headersObj.host || `${displayHost}:${actualPort}`;
            const fullUrl = target.startsWith('http://') || target.startsWith('https://')
              ? target
              : `http://${reqHost}${target.startsWith('/') ? target : '/' + target}`;
            const keepAlive = (headersObj.connection || '').toLowerCase() !== 'close';
            const req = new globalThis.Request(fullUrl, {
              method,
              headers: headerPairs,
              body: (method === 'GET' || method === 'HEAD') ? null : bodyBytes,
            });
            const upCtx = {
              socket,
              headers: headersObj,
              upgraded: false,
              // The WebSocket reads this connection from here on.
              takeRest() {
                upgraded = true;
                const rest = buf;
                buf = Buffer.alloc(0);
                return rest;
              },
            };
            upgradeCtxMap.set(req, upCtx);
            pendingCount++;

            const handleResult = (resp) => {
              pendingCount = Math.max(0, pendingCount - 1);
              if (upCtx.upgraded) return;
              if (resp && typeof resp === 'object') {
                writeHttpResponse(socket, resp, keepAlive).catch(() => {});
              } else {
                writeHttpResponse(socket, new Response('Internal Server Error', { status: 500 }), false).catch(() => {});
              }
            };
            const handleErr = (err) => {
              pendingCount = Math.max(0, pendingCount - 1);
              if (upCtx.upgraded) return;
              if (errorHandler) {
                try {
                  Promise.resolve(errorHandler(err)).then(
                    r => writeHttpResponse(socket, r, keepAlive).catch(() => {}),
                    () => writeHttpResponse(socket, new Response('Internal Server Error', { status: 500 }), false).catch(() => {}),
                  );
                  return;
                } catch {}
              }
              writeHttpResponse(socket, new Response(err && err.message ? String(err.message) : 'Internal Server Error', { status: 500 }), false).catch(() => {});
            };

            try {
              const res = fetchHandler(req, server);
              if (res && typeof res.then === 'function') {
                res.then(handleResult, handleErr);
                return;
              }
              handleResult(res);
              if (upCtx.upgraded) return;
            } catch (err) {
              handleErr(err);
              return;
            }
          }
        }

        socket.on('data', (chunk) => {
          if (upgraded) return;
          buf = Buffer.concat([buf, Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)]);
          pumpHttp();
        });
      }

      const tcpServer = netMod.createServer(onTcpConnection);
      tcpServer.listen({ port: requestedPort, host: hostname });
      if (!tcpServer.listening) {
        const err = new Error(`Failed to start server on ${hostname}:${requestedPort}`);
        err.code = 'EADDRINUSE';
        throw err;
      }
      const addr = tcpServer.address();
      const actualPort = addr && typeof addr === 'object' ? addr.port : requestedPort;
      const displayHost = hostname === '0.0.0.0' ? 'localhost' : hostname;

      const server = {
        port: actualPort,
        hostname,
        url: typeof URL === 'function' ? new URL(`http://${displayHost}:${actualPort}/`) : `http://${displayHost}:${actualPort}/`,
        development: Boolean(options.development),
        get pendingRequests() { return pendingCount; },
        get pendingWebSockets() { return sockets.size; },
        requestIP(req) {
          const ctx = req && typeof req === 'object' ? upgradeCtxMap.get(req) : null;
          if (!ctx || !ctx.socket) return null;
          const addr = ctx.socket.remoteAddress || '127.0.0.1';
          const fam = ctx.socket.remoteFamily || (String(addr).includes(':') ? 'IPv6' : 'IPv4');
          const port = Number(ctx.socket.remotePort) || 0;
          return { address: String(addr), family: fam, port };
        },
        upgrade(req, upgradeOpts) {
          const ctx = upgradeCtxMap.get(req);
          if (!ctx || ctx.upgraded || ctx.socket.destroyed) return false;
          ctx.upgraded = sockets.open({
            take: () => ({ socket: ctx.socket, rest: ctx.takeRest() }),
            header: name => ctx.headers[name],
            options: upgradeOpts,
          });
          return ctx.upgraded;
        },
        publish: sockets.publish,
        subscriberCount: sockets.subscriberCount,
        stop(closeActiveConnections) {
          if (stopped) return;
          stopped = true;
          try { tcpServer.close(); } catch {}
          if (closeActiveConnections) {
            sockets.closeAll();
            for (const sock of Array.from(activeSockets)) {
              try { sock.destroy(); } catch {}
            }
          } else {
            for (const sock of Array.from(activeSockets)) {
              try { if (typeof sock.unref === 'function') sock.unref(); } catch {}
            }
          }
        },
        reload(nextOpts) {
          if (nextOpts && typeof nextOpts.fetch === 'function') fetchHandler = nextOpts.fetch;
          if (nextOpts && typeof nextOpts.error === 'function') errorHandler = nextOpts.error;
          if (nextOpts && nextOpts.websocket) sockets.reload(nextOpts.websocket);
        },
        fetch(reqOrUrl, init) {
          const req = (typeof globalThis.Request === 'function' && reqOrUrl instanceof globalThis.Request)
            ? reqOrUrl
            : new globalThis.Request(reqOrUrl, init);
          try {
            return Promise.resolve(fetchHandler(req, server)).catch((err) => {
              if (errorHandler) return Promise.resolve(errorHandler(err));
              throw err;
            });
          } catch (err) {
            if (errorHandler) return Promise.resolve(errorHandler(err));
            return Promise.reject(err);
          }
        },
        ref() { try { tcpServer.ref(); } catch {} },
        unref() { try { tcpServer.unref(); } catch {} },
      };
      if (typeof Symbol !== 'undefined' && Symbol.dispose) {
        server[Symbol.dispose] = function() { this.stop(true); };
      }
      return server;
    }

    // The normal server, which can also give a connection to its WebSockets.
    function serveAndUpgrade(options) {
      const sockets = createServerSockets(options.websocket);
      const server = origBunServe(options);
      const stop = server.stop;
      const reload = server.reload;
      Object.defineProperty(server, 'pendingWebSockets', { get: () => sockets.size, enumerable: true, configurable: true });
      return Object.assign(server, {
        upgrade(req, upgradeOpts) {
          return sockets.open({
            take: () => {
              const connection = server[DETACH](req);
              return connection && { socket: new netMod.Socket({ fd: connection.fd, readable: true, writable: true }), rest: connection.rest };
            },
            header: name => req.headers.get(name),
            options: upgradeOpts,
          });
        },
        publish: sockets.publish,
        subscriberCount: sockets.subscriberCount,
        stop(closeActiveConnections) {
          if (closeActiveConnections) sockets.closeAll();
          return stop.call(server, closeActiveConnections);
        },
        reload(next) {
          reload.call(server, next);
          if (next && next.websocket) sockets.reload(next.websocket);
        },
      });
    }

    const wrappedServe = function serve(options) {
      let serveOpts = options;
      const alsMod = builtins.async_hooks || builtins['node:async_hooks'];
      const alsBind = alsMod && alsMod.AsyncLocalStorage && typeof alsMod.AsyncLocalStorage.bind === 'function'
        ? alsMod.AsyncLocalStorage.bind
        : null;
      if (alsBind && options && typeof options === 'object') {
        const bound = Object.assign({}, options);
        if (typeof options.fetch === 'function') bound.fetch = alsBind(options.fetch);
        if (typeof options.error === 'function') bound.error = alsBind(options.error);
        if (options.websocket && typeof options.websocket === 'object') {
          const wsBound = Object.assign({}, options.websocket);
          for (const k of ['open', 'message', 'close', 'drain', 'ping', 'pong']) {
            if (typeof wsBound[k] === 'function') wsBound[k] = alsBind(wsBound[k]);
          }
          bound.websocket = wsBound;
        }
        serveOpts = bound;
      }
      const wantsSockets = Boolean(serveOpts && typeof serveOpts === 'object' && serveOpts.websocket);
      const srv = !wantsSockets
        ? origBunServe(serveOpts)
        : canDetach ? serveAndUpgrade(serveOpts) : serveWithWebSocket(serveOpts);
      if (srv && typeof Symbol !== 'undefined' && Symbol.dispose && typeof srv[Symbol.dispose] !== 'function') {
        srv[Symbol.dispose] = function() { if (typeof this.stop === 'function') this.stop(true); };
      }
      return srv;
    };
    globalThis.Bun.serve = wrappedServe;
    if (globalThis.Home && typeof globalThis.Home.serve === 'function') {
      globalThis.Home.serve = wrappedServe;
    }
  }

};
