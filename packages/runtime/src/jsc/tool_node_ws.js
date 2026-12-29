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

      close(code = 1000, reason = '') {
        const state = getWsState(this);
        if (state.readyState >= 2) return;
        const wasOpen = state.readyState === 1;
        state.readyState = 2;
        if (wasOpen) {
          const rBuf = Buffer.from(String(reason), 'utf8');
          const payload = Buffer.alloc(2 + rBuf.byteLength);
          payload[0] = (code >> 8) & 0xff;
          payload[1] = code & 0xff;
          rBuf.copy(payload, 2);
          try { this._sendFrame(0x8, payload); } catch {}
        }
        this._finishClose(code, String(reason), true);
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

    function serveWithWebSocket(options) {
      const hostname = options.hostname || '0.0.0.0';
      const requestedPort = options.port !== undefined ? Number(options.port) : 3000;
      let fetchHandler = typeof options.fetch === 'function' ? options.fetch : () => new Response('Not Found', { status: 404 });
      let errorHandler = typeof options.error === 'function' ? options.error : null;
      let wsHandler = options.websocket || {};

      const upgradeCtxMap = new WeakMap();
      const activeSockets = new Set();
      const activeWs = new Set();
      const topicSubs = new Map();
      let pendingCount = 0;
      let stopped = false;

      function unsubscribeAll(ws) {
        for (const [topic, set] of topicSubs.entries()) {
          set.delete(ws);
          if (set.size === 0) topicSubs.delete(topic);
        }
      }

      function publishToTopic(topic, data, excludeWs) {
        const set = topicSubs.get(String(topic));
        if (!set || set.size === 0) return 0;
        let bytes = 0;
        for (const target of Array.from(set)) {
          if (target === excludeWs || target.readyState !== 1) continue;
          bytes += target.send(data);
        }
        return bytes;
      }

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
        let wsState = null;

        socket.on('close', () => {
          activeSockets.delete(socket);
          if (wsState && !wsState.closed) {
            wsState.finishClose(1006, '');
          }
        });
        socket.on('error', () => {
          if (wsState && !wsState.closed) {
            wsState.finishClose(1006, '');
          }
        });

        function pumpWsFrames() {
          if (!wsState || wsState.closed) return;
          while (buf.byteLength >= 2) {
            const b0 = buf[0], b1 = buf[1];
            const fin = (b0 & 0x80) !== 0;
            const opcode = b0 & 0x0f;
            const masked = (b1 & 0x80) !== 0;
            let len = b1 & 0x7f;
            let off = 2;
            if (len === 126) {
              if (buf.byteLength < 4) break;
              len = (buf[2] << 8) | buf[3];
              off = 4;
            } else if (len === 127) {
              if (buf.byteLength < 10) break;
              len = Number(buf.readBigUInt64BE(2));
              off = 10;
            }
            const maskLen = masked ? 4 : 0;
            if (buf.byteLength < off + maskLen + len) break;
            let payload = buf.subarray(off + maskLen, off + maskLen + len);
            if (masked) {
              const mask = buf.subarray(off, off + 4);
              const unmasked = Buffer.allocUnsafe(len);
              for (let i = 0; i < len; i++) unmasked[i] = payload[i] ^ mask[i & 3];
              payload = unmasked;
            } else {
              payload = Buffer.from(payload);
            }
            buf = buf.subarray(off + maskLen + len);

            if (opcode === 0x8) {
              const code = payload.byteLength >= 2 ? ((payload[0] << 8) | payload[1]) : 1005;
              const reason = payload.byteLength > 2 ? payload.subarray(2).toString('utf8') : '';
              try {
                if (!socket.destroyed) socket.write(encodeServerWsFrame(0x8, payload));
              } catch {}
              wsState.finishClose(code, reason);
              try { socket.end(); } catch {}
              return;
            } else if (opcode === 0x9) {
              try {
                if (!socket.destroyed) socket.write(encodeServerWsFrame(0xA, payload));
              } catch {}
              if (typeof wsHandler.ping === 'function') {
                try { wsHandler.ping(wsState.ws, payload); } catch {}
              }
            } else if (opcode === 0xA) {
              if (typeof wsHandler.pong === 'function') {
                try { wsHandler.pong(wsState.ws, payload); } catch {}
              }
            } else if (opcode === 0x1 || opcode === 0x2 || opcode === 0x0) {
              let finalOpcode = opcode;
              let finalPayload = payload;
              if (opcode !== 0x0 && !fin) {
                wsState.fragOpcode = opcode;
                wsState.fragChunks = [payload];
                continue;
              } else if (opcode === 0x0) {
                wsState.fragChunks.push(payload);
                if (!fin) continue;
                finalOpcode = wsState.fragOpcode || 0x2;
                finalPayload = Buffer.concat(wsState.fragChunks);
                wsState.fragOpcode = 0;
                wsState.fragChunks = [];
              }
              if (typeof wsHandler.message === 'function') {
                const msg = finalOpcode === 0x1 ? finalPayload.toString('utf8') : finalPayload;
                try {
                  const res = wsHandler.message(wsState.ws, msg);
                  if (res && typeof res.catch === 'function') res.catch(() => {});
                } catch {}
              }
            }
          }
        }

        function pumpHttp() {
          while (!wsState && !socket.destroyed) {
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
              attachWs(state) {
                wsState = state;
                wsState.pump = pumpWsFrames;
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
          buf = Buffer.concat([buf, Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)]);
          if (wsState) pumpWsFrames();
          else pumpHttp();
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
        get pendingWebSockets() { return activeWs.size; },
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
          const upg = (ctx.headers.upgrade || '').toLowerCase();
          const wsKey = ctx.headers['sec-websocket-key'];
          if (!upg.includes('websocket') || !wsKey) return false;

          const accept = cryptoMod.createHash('sha1').update(wsKey.trim() + WS_GUID).digest('base64');
          const lines = [
            'HTTP/1.1 101 Switching Protocols',
            'Upgrade: websocket',
            'Connection: Upgrade',
            `Sec-WebSocket-Accept: ${accept}`,
          ];
          if (upgradeOpts && upgradeOpts.headers) {
            const h = upgradeOpts.headers;
            if (typeof h.forEach === 'function') h.forEach((v, k) => lines.push(`${k}: ${v}`));
            else if (typeof h === 'object') {
              for (const [k, v] of Object.entries(h)) {
                if (v !== undefined && v !== null) lines.push(`${k}: ${v}`);
              }
            }
          }
          ctx.socket.write(lines.join('\r\n') + '\r\n\r\n');
          ctx.upgraded = true;

          const sock = ctx.socket;
          const subs = new Set();
          let closed = false;

          const ws = {
            data: upgradeOpts && upgradeOpts.data !== undefined ? upgradeOpts.data : undefined,
            readyState: 1,
            remoteAddress: sock.remoteAddress || '127.0.0.1',
            send(data) {
              if (closed || ws.readyState !== 1 || sock.destroyed) return 0;
              let frame;
              if (typeof data === 'string') {
                const b = Buffer.from(data, 'utf8');
                frame = encodeServerWsFrame(0x1, b);
              } else if (ArrayBuffer.isView(data)) {
                const b = Buffer.from(data.buffer, data.byteOffset, data.byteLength);
                frame = encodeServerWsFrame(0x2, b);
              } else if (data instanceof ArrayBuffer) {
                frame = encodeServerWsFrame(0x2, Buffer.from(data));
              } else {
                const b = Buffer.from(String(data), 'utf8');
                frame = encodeServerWsFrame(0x1, b);
              }
              sock.write(frame);
              return frame.byteLength;
            },
            sendText(str) { return ws.send(String(str)); },
            sendBinary(bytes) {
              if (closed || ws.readyState !== 1 || sock.destroyed) return 0;
              const b = bytes instanceof ArrayBuffer ? Buffer.from(bytes) : (ArrayBuffer.isView(bytes) ? Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength) : Buffer.from(String(bytes)));
              const frame = encodeServerWsFrame(0x2, b);
              sock.write(frame);
              return frame.byteLength;
            },
            ping(data) {
              if (closed || ws.readyState !== 1 || sock.destroyed) return 0;
              const b = data === undefined ? Buffer.alloc(0) : (typeof data === 'string' ? Buffer.from(data, 'utf8') : Buffer.from(data));
              const frame = encodeServerWsFrame(0x9, b);
              sock.write(frame);
              return frame.byteLength;
            },
            pong(data) {
              if (closed || ws.readyState !== 1 || sock.destroyed) return 0;
              const b = data === undefined ? Buffer.alloc(0) : (typeof data === 'string' ? Buffer.from(data, 'utf8') : Buffer.from(data));
              const frame = encodeServerWsFrame(0xA, b);
              sock.write(frame);
              return frame.byteLength;
            },
            close(code = 1000, reason = '') {
              if (closed) return;
              const rBuf = Buffer.from(String(reason || ''), 'utf8');
              const payload = Buffer.alloc(2 + rBuf.byteLength);
              payload[0] = (code >> 8) & 0xff;
              payload[1] = code & 0xff;
              rBuf.copy(payload, 2);
              try {
                if (!sock.destroyed) sock.write(encodeServerWsFrame(0x8, payload));
              } catch {}
              // Invoke websocket.close synchronously per Bun's ServerWebSocket contract
              state.finishClose(code, String(reason || ''));
              try { sock.end(); } catch {}
            },
            terminate() {
              if (closed) return;
              state.finishClose(1006, '');
              try { sock.destroy(); } catch {}
            },
            subscribe(topic) {
              const t = String(topic);
              subs.add(t);
              let set = topicSubs.get(t);
              if (!set) { set = new Set(); topicSubs.set(t, set); }
              set.add(ws);
            },
            unsubscribe(topic) {
              const t = String(topic);
              subs.delete(t);
              const set = topicSubs.get(t);
              if (set) {
                set.delete(ws);
                if (set.size === 0) topicSubs.delete(t);
              }
            },
            isSubscribed(topic) { return subs.has(String(topic)); },
            publish(topic, data) { return publishToTopic(topic, data, ws); },
            publishText(topic, str) { return publishToTopic(topic, String(str), ws); },
            publishBinary(topic, bytes) { return publishToTopic(topic, bytes, ws); },
          };

          const state = {
            ws,
            get closed() { return closed; },
            fragOpcode: 0,
            fragChunks: [],
            pump: null,
            finishClose(code, reason) {
              if (closed) return;
              closed = true;
              ws.readyState = 3;
              activeWs.delete(ws);
              unsubscribeAll(ws);
              if (typeof wsHandler.close === 'function') {
                try { wsHandler.close(ws, code, reason); } catch {}
              }
            },
          };

          activeWs.add(ws);
          ctx.attachWs(state);
          queueMicrotask(() => {
            if (!closed && typeof wsHandler.open === 'function') {
              try {
                const res = wsHandler.open(ws);
                if (res && typeof res.catch === 'function') res.catch(() => {});
              } catch {}
            }
            if (!closed && state.pump) state.pump();
          });
          return true;
        },
        publish(topic, data) {
          return publishToTopic(topic, data, null);
        },
        stop(closeActiveConnections) {
          if (stopped) return;
          stopped = true;
          try { tcpServer.close(); } catch {}
          if (closeActiveConnections) {
            for (const ws of Array.from(activeWs)) {
              try { ws.close(1001, ''); } catch {}
            }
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
          if (nextOpts && nextOpts.websocket) wsHandler = nextOpts.websocket;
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
      const srv = (serveOpts && typeof serveOpts === 'object' && serveOpts.websocket)
        ? serveWithWebSocket(serveOpts)
        : origBunServe(serveOpts);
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
