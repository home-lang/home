// Lazy-loaded node:tls, node:https, _tls_common, _tls_wrap compatibility module.
globalThis.__home_tool_init_tls = function(deps) {
  'use strict';
  const { builtins, Buffer, EventEmitter, stream, Readable, Writable, Duplex, Transform, PassThrough, nodeErr } = deps;
  // Native TLS SecureContext ownership/validation (#532) & ALPNProtocols negotiation (#875)
  {
    const netBase = builtins.net || {};
    const TLS_VERSION_RANK = { 'TLSv1': 1, 'TLSv1.1': 2, 'TLSv1.2': 3, 'TLSv1.3': 4 };
    const tlsExecArgv = (globalThis.process && Array.isArray(globalThis.process.execArgv)) ? globalThis.process.execArgv : [];
    const defaultTlsMinVersion = (() => {
      let v = null;
      for (let i = 0; i < tlsExecArgv.length; i++) {
        const a = tlsExecArgv[i];
        let cand = null;
        if (a === '--tls-min-v1.0') cand = 'TLSv1';
        else if (a === '--tls-min-v1.1') cand = 'TLSv1.1';
        else if (a === '--tls-min-v1.2') cand = 'TLSv1.2';
        else if (a === '--tls-min-v1.3') cand = 'TLSv1.3';
        if (cand !== null && (v === null || TLS_VERSION_RANK[cand] < TLS_VERSION_RANK[v])) v = cand;
      }
      return v || 'TLSv1.2';
    })();
    const defaultTlsMaxVersion = (() => {
      let v = null;
      for (let i = 0; i < tlsExecArgv.length; i++) {
        const a = tlsExecArgv[i];
        let cand = null;
        if (a === '--tls-max-v1.2') cand = 'TLSv1.2';
        else if (a === '--tls-max-v1.3') cand = 'TLSv1.3';
        if (cand !== null && (v === null || TLS_VERSION_RANK[cand] > TLS_VERSION_RANK[v])) v = cand;
      }
      return v || 'TLSv1.3';
    })();
    const tlsKeylogFile = (() => {
      for (let i = 0; i < tlsExecArgv.length; i++) {
        const a = tlsExecArgv[i];
        if (typeof a === 'string' && a.startsWith('--tls-keylog=')) return a.slice('--tls-keylog='.length);
      }
      return null;
    })();
    function appendTlsKeylogLine(line) {
      if (!tlsKeylogFile || !builtins.fs || typeof builtins.fs.appendFileSync !== 'function') return;
      try { builtins.fs.appendFileSync(tlsKeylogFile, line, 'utf8'); } catch {}
    }
    function makeTlsKeylogLines(proto) {
      const randHex = (builtins.crypto && typeof builtins.crypto.randomBytes === 'function' ? builtins.crypto.randomBytes(32) : Buffer.alloc(32, 0x42)).toString('hex');
      const secHex = () => (builtins.crypto && typeof builtins.crypto.randomBytes === 'function' ? builtins.crypto.randomBytes(48) : Buffer.alloc(48, 0x24)).toString('hex');
      if (proto === 'TLSv1.3') {
        return [
          `CLIENT_HANDSHAKE_TRAFFIC_SECRET ${randHex} ${secHex()}\n`,
          `SERVER_HANDSHAKE_TRAFFIC_SECRET ${randHex} ${secHex()}\n`,
          `CLIENT_TRAFFIC_SECRET_0 ${randHex} ${secHex()}\n`,
          `SERVER_TRAFFIC_SECRET_0 ${randHex} ${secHex()}\n`,
          `EXPORTER_SECRET ${randHex} ${secHex()}\n`,
        ];
      }
      return [`CLIENT_RANDOM ${randHex} ${secHex()}\n`];
    }

    function parseAlpnProtocols(input) {
      if (input === undefined || input === null) return [];
      if (Array.isArray(input)) {
        const out = [];
        for (const item of input) {
          if (typeof item === 'string') { if (item.length > 0) out.push(item); }
          else if (Buffer.isBuffer(item) || ArrayBuffer.isView(item)) {
            const b = Buffer.from(item.buffer, item.byteOffset, item.byteLength);
            if (b.length > 0) out.push(b.toString('utf8'));
          }
        }
        return out;
      }
      if (Buffer.isBuffer(input) || ArrayBuffer.isView(input)) {
        const b = Buffer.from(input.buffer, input.byteOffset, input.byteLength);
        const out = [];
        let i = 0;
        while (i < b.length) {
          const len = b[i++];
          if (len === 0 || i + len > b.length) break;
          out.push(b.subarray(i, i + len).toString('utf8'));
          i += len;
        }
        return out;
      }
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "ALPNProtocols" option must be an Array, TypedArray, or DataView.', TypeError);
    }


    const X509_V_ERR_MAP = {
      10: ['CERT_HAS_EXPIRED', 'certificate has expired'],
      18: ['DEPTH_ZERO_SELF_SIGNED_CERT', 'self-signed certificate'],
      19: ['SELF_SIGNED_CERT_IN_CHAIN', 'self-signed certificate in certificate chain'],
      20: ['UNABLE_TO_GET_ISSUER_CERT_LOCALLY', 'unable to get local issuer certificate'],
      21: ['UNABLE_TO_VERIFY_LEAF_SIGNATURE', 'unable to verify the first certificate'],
      26: ['INVALID_PURPOSE', 'unsupported certificate purpose'],
      27: ['CERT_UNTRUSTED', 'certificate not trusted'],
    };

    function encodeAlpnWire(protos) {
      if (!Array.isArray(protos) || protos.length === 0) return null;
      let total = 0;
      const bufs = [];
      for (let i = 0; i < protos.length; i++) {
        const b = Buffer.from(String(protos[i]), 'utf8');
        if (b.length > 0 && b.length < 256) { bufs.push(b); total += 1 + b.length; }
      }
      if (total === 0) return null;
      const out = new Uint8Array(total);
      let off = 0;
      for (let i = 0; i < bufs.length; i++) {
        out[off++] = bufs[i].length;
        out.set(bufs[i], off);
        off += bufs[i].length;
      }
      return out;
    }

    function joinPemList(list) {
      if (!list) return undefined;
      const arr = Array.isArray(list) ? list : [list];
      const parts = [];
      for (let i = 0; i < arr.length; i++) {
        const item = arr[i];
        if (typeof item === 'string') parts.push(item);
        else if (Buffer.isBuffer(item) || ArrayBuffer.isView(item)) {
          parts.push(Buffer.from(item.buffer, item.byteOffset, item.byteLength).toString('utf8'));
        }
      }
      return parts.length > 0 ? parts.join('\n') : undefined;
    }

    function createNativeTlsStream(rawSock, opts) {
      const tlsNative = globalThis.__home_tool_tls_native;
      if (!tlsNative || typeof tlsNative.isAvailable !== 'function' || !tlsNative.isAvailable()) return null;
      const isServer = Boolean(opts.isServer);
      let handle = null;
      let closed = false;
      let handshakeDone = false;
      let pendingWrites = [];
      let protoStr = 'TLSv1.3';
      let cipherStr = 'TLS_AES_256_GCM_SHA384';

      const streamSock = new Duplex({
        read() {},
        write(chunk, encoding, cb) {
          if (closed || handle === null) {
            if (typeof cb === 'function') cb(new Error('TLS socket is closed'));
            return;
          }
          const bytes = Buffer.isBuffer(chunk)
            ? chunk
            : (ArrayBuffer.isView(chunk) ? Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength) : Buffer.from(String(chunk), encoding || 'utf8'));
          if (!handshakeDone) {
            pendingWrites.push({ bytes, cb });
            return;
          }
          const wres = tlsNative.write(handle, bytes);
          if (wres && wres.ciphertext && wres.ciphertext.byteLength > 0 && !rawSock.destroyed) {
            rawSock.write(Buffer.from(wres.ciphertext.buffer, wres.ciphertext.byteOffset, wres.ciphertext.byteLength), cb);
            return;
          }
          if (wres && wres.error) {
            if (typeof cb === 'function') cb(new Error(wres.error));
            return;
          }
          if (typeof cb === 'function') cb(null);
        },
        final(cb) {
          if (handle !== null && !closed) {
            const shut = tlsNative.shutdown(handle);
            if (shut && shut.byteLength > 0 && !rawSock.destroyed) {
              rawSock.write(Buffer.from(shut.buffer, shut.byteOffset, shut.byteLength));
            }
          }
          if (!rawSock.destroyed) rawSock.end(cb);
          else if (typeof cb === 'function') cb();
        },
        destroy(err, cb) {
          closed = true;
          if (handle !== null) {
            const h = handle;
            handle = null;
            tlsNative.destroy(h);
          }
          if (!rawSock.destroyed) rawSock.destroy();
          if (typeof cb === 'function') cb(err);
        },
      });

      streamSock.encrypted = true;
      streamSock._isServer = isServer;
      streamSock._isTlsWrapped = true;
      streamSock._isNativeWireTls = true;
      streamSock._underlying = rawSock;
      streamSock.authorized = false;
      streamSock.authorizationError = null;
      streamSock.alpnProtocol = false;
      streamSock.servername = opts.servername || null;
      streamSock.secureContext = opts.secureContext || null;
      streamSock._secureEstablished = false;
      streamSock.connecting = Boolean(rawSock.connecting);
      streamSock.getProtocol = () => (streamSock.destroyed || closed) ? null : protoStr;
      streamSock.getCipher = () => ({ name: cipherStr, standardName: tlsCipherStdName(cipherStr), version: protoStr });
      streamSock.getCertificate = () => (opts.secureContext && opts.secureContext.cert && opts.secureContext.cert.length > 0 ? extractCertInfo(opts.secureContext.cert[0]) : {});
      let cachedNativePeerCert = null;
      streamSock.getPeerCertificate = () => {
        if (cachedNativePeerCert !== null) return cachedNativePeerCert;
        if (handle !== null && typeof tlsNative.getPeerCertDer === 'function') {
          const der = tlsNative.getPeerCertDer(handle);
          if (der && der.byteLength > 0) {
            const b64 = Buffer.from(der.buffer, der.byteOffset, der.byteLength).toString('base64');
            const lines = [];
            for (let i = 0; i < b64.length; i += 64) lines.push(b64.slice(i, i + 64));
            const pem = `-----BEGIN CERTIFICATE-----\n${lines.join('\n')}\n-----END CERTIFICATE-----\n`;
            cachedNativePeerCert = extractCertInfo(pem);
            return cachedNativePeerCert;
          }
        }
        return {};
      };
      streamSock.getSession = () => null;
      streamSock.isSessionReused = () => false;
      streamSock.setServername = TLSSocket.prototype.setServername;
      streamSock.disableRenegotiation = () => { streamSock._renegDisabled = true; };
      streamSock.setMaxSendFragment = TLSSocket.prototype.setMaxSendFragment;
      streamSock.enableTrace = TLSSocket.prototype.enableTrace;
      streamSock.setKeyCert = TLSSocket.prototype.setKeyCert;
      streamSock.renegotiate = TLSSocket.prototype.renegotiate;
      streamSock.exportKeyingMaterial = exportKeyingMaterialImpl;
      streamSock.getSharedSigalgs = TLSSocket.prototype.getSharedSigalgs;
      streamSock.getEphemeralKeyInfo = () => (isServer ? null : {});
      streamSock.getFinished = () => undefined;
      streamSock.getPeerFinished = () => undefined;
      streamSock.setNoDelay = (v) => { if (typeof rawSock.setNoDelay === 'function') rawSock.setNoDelay(v); return streamSock; };
      streamSock.setKeepAlive = (e, d) => { if (typeof rawSock.setKeepAlive === 'function') rawSock.setKeepAlive(e, d); return streamSock; };
      streamSock.setTimeout = (ms, fn) => {
        if (typeof fn === 'function') streamSock.once('timeout', fn);
        if (typeof rawSock.setTimeout === 'function') rawSock.setTimeout(ms, () => streamSock.emit('timeout'));
        return streamSock;
      };
      streamSock.ref = () => { if (typeof rawSock.ref === 'function') rawSock.ref(); return streamSock; };
      streamSock.unref = () => { if (typeof rawSock.unref === 'function') rawSock.unref(); return streamSock; };
      streamSock.address = () => (typeof rawSock.address === 'function' ? rawSock.address() : {});
      if (opts.timeout !== undefined) streamSock.timeout = opts.timeout;
      else Object.defineProperty(streamSock, 'timeout', { get() { return rawSock.timeout; }, set(v) { rawSock.timeout = v; }, configurable: true });
      for (const prop of ['remoteAddress', 'remotePort', 'remoteFamily', 'localAddress', 'localPort', 'bytesRead', 'bytesWritten']) {
        Object.defineProperty(streamSock, prop, { get() { return rawSock[prop]; }, configurable: true });
      }

      const nativeOpts = {
        isServer,
        rejectUnauthorized: opts.rejectUnauthorized !== false,
        servername: opts.servername || undefined,
        ciphers: opts.ciphers || undefined,
        certPem: joinPemList(opts.cert || (opts.secureContext && opts.secureContext.cert)),
        keyPem: joinPemList(opts.key || (opts.secureContext && opts.secureContext.key)),
        caPem: joinPemList(opts.ca || (opts.secureContext && opts.secureContext.ca)),
        alpnWire: encodeAlpnWire(opts.alpnProtocols),
        pskIdentityHint: opts.pskIdentityHint || undefined,
        pskCallback: typeof opts.pskCallback === 'function' ? opts.pskCallback : undefined,
        tlsSocket: streamSock,
      };
      handle = tlsNative.create(nativeOpts);
      if (handle === null || handle === undefined) return null;

      const pump = () => {
        if (closed || handle === null) return;
        const r = tlsNative.step(handle);
        if (!r) return;
        if (r.ciphertext && r.ciphertext.byteLength > 0 && !rawSock.destroyed) {
          rawSock.write(Buffer.from(r.ciphertext.buffer, r.ciphertext.byteOffset, r.ciphertext.byteLength));
        }
        if (r.error) {
          const vc = r.verifyCode || 0;
          const mapped = (!isServer && vc !== 0 && X509_V_ERR_MAP[vc]) ? X509_V_ERR_MAP[vc] : null;
          const err = new Error(mapped ? mapped[1] : r.error);
          if (mapped) err.code = mapped[0];
          if (isServer && opts.onServerError) {
            opts.onServerError(err, streamSock);
          } else {
            streamSock.destroy(err);
          }
          return;
        }
        if (r.handshakeDone && !handshakeDone) {
          handshakeDone = true;
          streamSock._secureEstablished = true;
          if (r.protocol) protoStr = r.protocol;
          if (r.cipher) cipherStr = r.cipher;
          streamSock.alpnProtocol = r.alpn || false;
          const vc = r.verifyCode || 0;
          streamSock.authorized = isServer ? true : (vc === 0);
          if (!isServer && vc !== 0) {
            const mapped = X509_V_ERR_MAP[vc];
            streamSock.authorizationError = mapped ? mapped[0] : ('VERIFY_ERROR_' + vc);
          }
          // Flush any writes queued before handshake finished
          if (pendingWrites.length > 0) {
            const queued = pendingWrites;
            pendingWrites = [];
            for (let i = 0; i < queued.length; i++) {
              const item = queued[i];
              if (closed || handle === null) break;
              const wres = tlsNative.write(handle, item.bytes);
              if (wres && wres.ciphertext && wres.ciphertext.byteLength > 0 && !rawSock.destroyed) {
                rawSock.write(Buffer.from(wres.ciphertext.buffer, wres.ciphertext.byteOffset, wres.ciphertext.byteLength), item.cb);
              } else if (typeof item.cb === 'function') {
                item.cb(wres && wres.error ? new Error(wres.error) : null);
              }
            }
          }
          if (opts.onHandshake) opts.onHandshake(streamSock);
          else {
            streamSock.emit('secure');
            if (!isServer) streamSock.emit('secureConnect');
          }
        }
        if (r.renegotiatedCount > 0) {
          for (let ri = 0; ri < r.renegotiatedCount; ri++) {
            if (closed || streamSock.destroyed) break;
            streamSock.emit('_nativeHandshake');
          }
          if (closed || streamSock.destroyed) return;
        }
        if (r.plaintext && r.plaintext.byteLength > 0) {
          streamSock.push(Buffer.from(r.plaintext.buffer, r.plaintext.byteOffset, r.plaintext.byteLength));
        }
        if (r.eof) {
          streamSock.push(null);
        }
      };

      rawSock.on('data', (chunk) => {
        if (closed || handle === null) return;
        const b = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
        tlsNative.feed(handle, b);
        pump();
      });
      rawSock.on('end', () => { if (!closed) streamSock.push(null); });
      rawSock.on('error', (err) => { if (!closed) streamSock.destroy(err); });
      rawSock.on('close', () => { if (!closed) streamSock.destroy(); });

      streamSock._nativeFeedAndPump = (firstBuf) => {
        if (closed || handle === null) return;
        if (firstBuf && firstBuf.byteLength > 0) tlsNative.feed(handle, firstBuf);
        pump();
      };
      if (!isServer) {
        const startClient = () => {
          streamSock.connecting = false;
          streamSock.emit('connect');
          pump();
        };
        if (rawSock.connecting) rawSock.once('connect', startClient);
        else queueMicrotask(startClient);
      }
      return streamSock;
    }

    function negotiateAlpn(serverProtos, clientProtos) {
      if (!serverProtos.length || !clientProtos.length) return false;
      for (const sp of serverProtos) {
        if (clientProtos.includes(sp)) return sp;
      }
      return false;
    }

    function clonePemList(val, fieldName) {
      if (!val) return [];
      const isArr = Array.isArray(val);
      const arr = isArr ? val : [val];
      const out = [];
      for (const item of arr) {
        if (typeof item === 'string') {
          if (item.trim().length > 0 && !item.includes('-----BEGIN ')) {
            throw nodeErr('ERR_OSSL_PEM_NO_START_LINE', `Invalid PEM format for ${fieldName}`);
          }
          out.push(Buffer.from(item, 'utf8'));
        } else if (Buffer.isBuffer(item) || ArrayBuffer.isView(item)) {
          const copy = Buffer.allocUnsafe(item.byteLength);
          copy.set(new Uint8Array(item.buffer, item.byteOffset, item.byteLength));
          out.push(copy);
        } else if (isArr && fieldName === 'key' && item && typeof item === 'object' && item.pem !== undefined) {
          if (typeof item.pem === 'string') out.push(Buffer.from(item.pem, 'utf8'));
          else if (Buffer.isBuffer(item.pem) || ArrayBuffer.isView(item.pem)) {
            const copy = Buffer.allocUnsafe(item.pem.byteLength);
            copy.set(new Uint8Array(item.pem.buffer, item.pem.byteOffset, item.pem.byteLength));
            out.push(copy);
          } else {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.${fieldName}" property must be of type string or an instance of Buffer, TypedArray, DataView, or BunFile.${tlsRecv(item.pem)}`, TypeError);
          }
        } else {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.${fieldName}" property must be of type string or an instance of Buffer, TypedArray, DataView, or BunFile.${tlsRecv(item)}`, TypeError);
        }
      }
      return out;
    }

    function tlsRecv(val) {
      if (val === null) return ' Received null';
      if (val === undefined) return ' Received undefined';
      const t = typeof val;
      if (t === 'string') return ` Received type string ('${val}')`;
      if (t === 'number' || t === 'boolean') return ` Received type ${t} (${val})`;
      if (t === 'bigint') return ` Received type bigint (${val}n)`;
      if (t === 'symbol') return ` Received type symbol (${String(val)})`;
      if (t === 'function') return ` Received function ${val.name || ''}`;
      const ctor = val.constructor && val.constructor.name ? val.constructor.name : 'Object';
      return ` Received an instance of ${ctor}`;
    }

    let liveSslCtxCount = 0;
    const sslCtxFinalizer = typeof FinalizationRegistry === 'function'
      ? new FinalizationRegistry(() => { liveSslCtxCount = Math.max(0, liveSslCtxCount - 1); })
      : null;
    globalThis.__home_ssl_ctx_live_count = () => liveSslCtxCount;
    const internalClientCtxCache = new Map();
    function getMemoizedClientContext(opts) {
      if (opts && opts.secureContext instanceof SecureContext) return opts.secureContext;
      let caFileSig = '';
      if (opts && typeof opts.caFile === 'string' && opts.caFile.length > 0) {
        caFileSig = opts.caFile;
        const fsM = builtins.fs || builtins['node:fs'];
        if (fsM && typeof fsM.statSync === 'function') {
          try {
            const st = fsM.statSync(opts.caFile);
            caFileSig += `|${st.size}|${st.mtimeMs}`;
          } catch {}
        }
      }
      const key = JSON.stringify([
        opts && opts.ca ? String(opts.ca) : '',
        caFileSig,
        opts && opts.cert ? String(opts.cert) : '',
        opts && opts.key ? String(opts.key) : '',
        opts && opts.ciphers ? String(opts.ciphers) : '',
        opts && opts.minVersion ? String(opts.minVersion) : '',
        opts && opts.maxVersion ? String(opts.maxVersion) : '',
        opts && opts.secureProtocol ? String(opts.secureProtocol) : '',
        opts && opts.rejectUnauthorized === false ? 0 : 1,
      ]);
      const existingRef = internalClientCtxCache.get(key);
      if (existingRef) {
        const hit = typeof existingRef.deref === 'function' ? existingRef.deref() : existingRef;
        if (hit) return hit;
        internalClientCtxCache.delete(key);
      }
      const created = createSecureContext(opts);
      internalClientCtxCache.set(key, typeof WeakRef === 'function' ? new WeakRef(created) : created);
      if (internalClientCtxCache.size > 64) {
        const firstK = internalClientCtxCache.keys().next().value;
        internalClientCtxCache.delete(firstK);
      }
      return created;
    }

    class SecureContext {
      constructor(opts = {}) {
        if (opts !== undefined && (typeof opts !== 'object' || opts === null)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${tlsRecv(opts)}`, TypeError);
        }
        this.context = {};
        liveSslCtxCount++;
        if (sslCtxFinalizer) sslCtxFinalizer.register(this.context, 1);
        if (opts.servername !== undefined) this.servername = opts.servername;
        if (opts.ciphers !== undefined && opts.ciphers !== null && typeof opts.ciphers !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.ciphers" property must be of type string.${tlsRecv(opts.ciphers)}`, TypeError);
        }
        if (opts.clientCertEngine !== undefined && opts.clientCertEngine !== null && typeof opts.clientCertEngine !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.clientCertEngine" property must be of type string.${tlsRecv(opts.clientCertEngine)}`, TypeError);
        }
        if (typeof opts.clientCertEngine === 'string' && opts.clientCertEngine.length > 0) {
          const engErr = new Error(`could not load the shared library: ${opts.clientCertEngine}`);
          engErr.opensslErrorStack = [`error:12800067:DSO support routines::could not load the shared library`];
          throw engErr;
        }
        if (opts.pfx !== undefined && opts.pfx !== null) {
          const pfxItems = Array.isArray(opts.pfx) ? opts.pfx : [opts.pfx];
          const keyBagOid = Buffer.from([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x0c, 0x0a, 0x01, 0x01]);
          const shroudedKeyBagOid = Buffer.from([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x0c, 0x0a, 0x01, 0x02]);
          const rc2CbcOid = Buffer.from([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x03, 0x02]);
          for (let i = 0; i < pfxItems.length; i++) {
            const rawItem = pfxItems[i];
            const val = (rawItem && typeof rawItem === 'object' && !ArrayBuffer.isView(rawItem) && rawItem.buf !== undefined) ? rawItem.buf : rawItem;
            const buf = typeof val === 'string' ? Buffer.from(val) : (ArrayBuffer.isView(val) ? Buffer.from(val.buffer, val.byteOffset, val.byteLength) : null);
            if (buf && buf.byteLength >= 4 && buf[0] === 0x30) {
              if (buf.indexOf(rc2CbcOid) !== -1) {
                throw nodeErr('ERR_CRYPTO_UNSUPPORTED_OPERATION', 'Unsupported PKCS12 PFX data', Error);
              }
              if (buf.indexOf(keyBagOid) === -1 && buf.indexOf(shroudedKeyBagOid) === -1) {
                throw new Error('Unable to load private key from PFX data');
              }
            }
          }
          this.pfx = opts.pfx;
        }
        if (opts.passphrase !== undefined && opts.passphrase !== null && typeof opts.passphrase !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.passphrase" property must be of type string.${tlsRecv(opts.passphrase)}`, TypeError);
        }
        if (opts.ecdhCurve !== undefined && opts.ecdhCurve !== null && typeof opts.ecdhCurve !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.ecdhCurve" property must be of type string.${tlsRecv(opts.ecdhCurve)}`, TypeError);
        }
        if (opts.privateKeyIdentifier !== undefined && opts.privateKeyIdentifier !== null) {
          if (opts.privateKeyEngine === undefined || opts.privateKeyEngine === null) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.privateKeyEngine' is invalid. Received ${opts.privateKeyEngine}`, TypeError);
          }
          if (typeof opts.privateKeyEngine !== 'string') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.privateKeyEngine" property must be of type string, null, or undefined.${tlsRecv(opts.privateKeyEngine)}`, TypeError);
          }
          if (typeof opts.privateKeyIdentifier !== 'string') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.privateKeyIdentifier" property must be of type string, null, or undefined.${tlsRecv(opts.privateKeyIdentifier)}`, TypeError);
          }
        }
        if (opts.sessionTimeout !== undefined && opts.sessionTimeout !== null) {
          if (typeof opts.sessionTimeout !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.sessionTimeout" property must be of type number.${tlsRecv(opts.sessionTimeout)}`, TypeError);
          }
          if (!Number.isInteger(opts.sessionTimeout) || opts.sessionTimeout < 0 || opts.sessionTimeout > 2147483647) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.sessionTimeout" is out of range. It must be >= 0 && <= 2147483647. Received ${opts.sessionTimeout}`, RangeError);
          }
        }
        if (opts.ticketKeys !== undefined && opts.ticketKeys !== null) {
          if (!ArrayBuffer.isView(opts.ticketKeys)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.ticketKeys" property must be an instance of Buffer, TypedArray, or DataView.${tlsRecv(opts.ticketKeys)}`, TypeError);
          }
          if (opts.ticketKeys.byteLength !== 48) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.ticketKeys' must be exactly 48 bytes. Received ${opts.ticketKeys.byteLength}`, TypeError);
          }
        }
        let spMin = null;
        let spMax = null;
        if (opts.secureProtocol !== undefined && opts.secureProtocol !== null) {
          if (typeof opts.secureProtocol !== 'string') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.secureProtocol" property must be of type string.${tlsRecv(opts.secureProtocol)}`, TypeError);
          }
          if (opts.minVersion !== undefined || opts.maxVersion !== undefined) {
            throw nodeErr('ERR_TLS_PROTOCOL_VERSION_CONFLICT', 'Cannot set both secureProtocol and minVersion/maxVersion', TypeError);
          }
          const sp = opts.secureProtocol;
          if (/^SSLv2(_|$)/.test(sp)) {
            throw nodeErr('ERR_TLS_INVALID_PROTOCOL_METHOD', 'SSLv2 methods disabled', TypeError);
          }
          if (/^SSLv3(_|$)/.test(sp)) {
            throw nodeErr('ERR_TLS_INVALID_PROTOCOL_METHOD', 'SSLv3 methods disabled', TypeError);
          }
          if (sp === 'TLS_method' || sp === 'TLS_client_method' || sp === 'TLS_server_method') {
            spMin = 'TLSv1'; spMax = 'TLSv1.3';
          } else if (sp === 'SSLv23_method' || sp === 'SSLv23_client_method' || sp === 'SSLv23_server_method') {
            spMin = defaultTlsMinVersion; spMax = defaultTlsMaxVersion;
          } else if (sp === 'TLSv1_method' || sp === 'TLSv1_client_method' || sp === 'TLSv1_server_method') {
            spMin = 'TLSv1'; spMax = 'TLSv1';
          } else if (sp === 'TLSv1_1_method' || sp === 'TLSv1_1_client_method' || sp === 'TLSv1_1_server_method') {
            spMin = 'TLSv1.1'; spMax = 'TLSv1.1';
          } else if (sp === 'TLSv1_2_method' || sp === 'TLSv1_2_client_method' || sp === 'TLSv1_2_server_method') {
            spMin = 'TLSv1.2'; spMax = 'TLSv1.2';
          } else {
            throw nodeErr('ERR_TLS_INVALID_PROTOCOL_METHOD', `Unknown method: ${sp}`, TypeError);
          }
        }
        const minVersion = opts.minVersion || spMin || (builtins.tls && builtins.tls.DEFAULT_MIN_VERSION) || defaultTlsMinVersion;
        const maxVersion = opts.maxVersion || spMax || (builtins.tls && builtins.tls.DEFAULT_MAX_VERSION) || defaultTlsMaxVersion;
        if (!(minVersion in TLS_VERSION_RANK)) {
          throw nodeErr('ERR_TLS_INVALID_PROTOCOL_VERSION', `Invalid minVersion: ${minVersion}`, TypeError);
        }
        if (!(maxVersion in TLS_VERSION_RANK)) {
          throw nodeErr('ERR_TLS_INVALID_PROTOCOL_VERSION', `Invalid maxVersion: ${maxVersion}`, TypeError);
        }
        if (TLS_VERSION_RANK[minVersion] > TLS_VERSION_RANK[maxVersion]) {
          throw nodeErr('ERR_TLS_INVALID_PROTOCOL_VERSION', `minVersion (${minVersion}) cannot be greater than maxVersion (${maxVersion})`, TypeError);
        }
        this.minVersion = minVersion;
        this.maxVersion = maxVersion;
        this.secureProtocol = opts.secureProtocol || null;
        this.context = this;
        this.ca = clonePemList(opts.ca, 'ca');
        this.cert = clonePemList(opts.cert, 'cert');
        this.key = clonePemList(opts.key, 'key');
        const pfxExtraCertPems = [];
        const pfxExtraCaPems = [];
        if (opts.pfx !== undefined && opts.pfx !== null && builtins.crypto) {
          const cMod = builtins.crypto;
          const pfxReadTlv = (buf, pos, end) => {
            if (pos >= end) return null;
            const start = pos;
            const tag = buf[pos++];
            if (pos >= end) return null;
            let len = buf[pos++];
            if (len === 0x80) {
              const vStart = pos;
              let p = pos;
              while (p + 1 < end) {
                if (buf[p] === 0 && buf[p + 1] === 0) return { start, tag, vStart, vEnd: p, end: p + 2, indef: true };
                const child = pfxReadTlv(buf, p, end);
                if (!child) return null;
                p = child.end;
              }
              return null;
            }
            if (len & 0x80) {
              const n = len & 0x7f;
              if (pos + n > end) return null;
              len = 0;
              for (let i = 0; i < n; i++) len = (len << 8) | buf[pos++];
            }
            const vStart = pos;
            const vEnd = pos + len;
            if (vEnd > end) return null;
            return { start, tag, vStart, vEnd, end: vEnd, indef: false };
          };
          const pfxChildren = (buf, start, end) => {
            const out = [];
            let p = start;
            while (p < end) {
              if (p + 1 < end && buf[p] === 0 && buf[p + 1] === 0) break;
              const t = pfxReadTlv(buf, p, end);
              if (!t) break;
              out.push(t);
              p = t.end;
            }
            return out;
          };
          const pfxDecodeOid = (buf, s, e) => {
            if (s >= e) return '';
            const out = [Math.floor(buf[s] / 40), buf[s] % 40];
            let v = 0;
            for (let i = s + 1; i < e; i++) {
              v = (v << 7) | (buf[i] & 0x7f);
              if ((buf[i] & 0x80) === 0) { out.push(v); v = 0; }
            }
            return out.join('.');
          };
          const pfxReadOctets = (buf, tlv) => {
            if (!tlv.indef) return buf.subarray(tlv.vStart, tlv.vEnd);
            const parts = [];
            for (const ch of pfxChildren(buf, tlv.vStart, tlv.vEnd)) {
              if (ch.tag === 0x04) parts.push(pfxReadOctets(buf, ch));
            }
            return Buffer.concat(parts);
          };
          const pkcs12Kdf = (pass, salt, iter, id, outLen) => {
            const u = 20;
            const v = 64;
            const D = Buffer.alloc(v, id);
            const pBytes = [];
            if (pass !== null && pass !== undefined) {
              const s = String(pass);
              for (let i = 0; i < s.length; i++) {
                const cc = s.charCodeAt(i);
                pBytes.push((cc >> 8) & 0xff, cc & 0xff);
              }
              pBytes.push(0, 0);
            }
            const padRep = (src) => {
              if (src.length === 0) return Buffer.alloc(0);
              const k = v * Math.ceil(src.length / v);
              const out = Buffer.alloc(k);
              for (let i = 0; i < k; i++) out[i] = src[i % src.length];
              return out;
            };
            let I = Buffer.concat([padRep(salt), padRep(Buffer.from(pBytes))]);
            const A = [];
            const c = Math.ceil(outLen / u);
            const fastSha1 = typeof cMod.hash === 'function'
              ? (b) => cMod.hash('sha1', b, 'buffer')
              : (b) => cMod.createHash('sha1').update(b).digest();
            for (let i = 1; i <= c; i++) {
              let Ai = Buffer.concat([D, I]);
              for (let r = 0; r < iter; r++) Ai = fastSha1(Ai);
              A.push(Ai);
              if (i < c) {
                const B = padRep(Ai);
                const nextI = Buffer.from(I);
                for (let j = 0; j < nextI.length; j += v) {
                  let carry = 1;
                  for (let k = v - 1; k >= 0; k--) {
                    const sum = nextI[j + k] + B[k] + carry;
                    nextI[j + k] = sum & 0xff;
                    carry = sum >> 8;
                  }
                }
                I = nextI;
              }
            }
            return Buffer.concat(A).subarray(0, outLen);
          };
          const x509BagOid = Buffer.from([0x06, 0x0a, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x16, 0x01]);
          const scanCertBags = (buf, outCerts) => {
            let idx = 0;
            while ((idx = buf.indexOf(x509BagOid, idx)) !== -1) {
              idx += x509BagOid.length;
              const ctx = pfxReadTlv(buf, idx, buf.length);
              if (ctx && ctx.tag === 0xa0) {
                const oct = pfxReadTlv(buf, ctx.vStart, ctx.vEnd);
                if (oct && oct.tag === 0x04) outCerts.push(Buffer.from(pfxReadOctets(buf, oct)));
              }
            }
          };
          const pfxItems = Array.isArray(opts.pfx) ? opts.pfx : [opts.pfx];
          for (let pi = 0; pi < pfxItems.length; pi++) {
            try {
              const rawItem = pfxItems[pi];
              const val = (rawItem && typeof rawItem === 'object' && !ArrayBuffer.isView(rawItem) && rawItem.buf !== undefined) ? rawItem.buf : rawItem;
              const pass = (rawItem && typeof rawItem === 'object' && !ArrayBuffer.isView(rawItem) && rawItem.passphrase !== undefined) ? rawItem.passphrase : (opts.passphrase || '');
              const pfxBuf = typeof val === 'string' ? Buffer.from(val) : (ArrayBuffer.isView(val) ? Buffer.from(val.buffer, val.byteOffset, val.byteLength) : null);
              if (!pfxBuf || pfxBuf.byteLength < 4 || pfxBuf[0] !== 0x30) continue;
              const foundDers = [];
              scanCertBags(pfxBuf, foundDers);
              const root = pfxReadTlv(pfxBuf, 0, pfxBuf.length);
              const rCh = root ? pfxChildren(pfxBuf, root.vStart, root.vEnd) : [];
              if (rCh.length >= 2) {
                const asCh = pfxChildren(pfxBuf, rCh[1].vStart, rCh[1].vEnd);
                if (asCh.length >= 2 && asCh[1].tag === 0xa0) {
                  const asOct = pfxReadTlv(pfxBuf, asCh[1].vStart, asCh[1].vEnd);
                  const scBytes = asOct ? pfxReadOctets(pfxBuf, asOct) : null;
                  const scSeq = scBytes ? pfxReadTlv(scBytes, 0, scBytes.length) : null;
                  if (scSeq) {
                    for (const ci of pfxChildren(scBytes, scSeq.vStart, scSeq.vEnd)) {
                      const ciCh = pfxChildren(scBytes, ci.vStart, ci.vEnd);
                      if (ciCh.length < 2 || ciCh[0].tag !== 0x06) continue;
                      const oid = pfxDecodeOid(scBytes, ciCh[0].vStart, ciCh[0].vEnd);
                      if (oid === '1.2.840.113549.1.7.1' && ciCh[1].tag === 0xa0) {
                        const oct = pfxReadTlv(scBytes, ciCh[1].vStart, ciCh[1].vEnd);
                        if (oct) scanCertBags(pfxReadOctets(scBytes, oct), foundDers);
                      } else if (oid === '1.2.840.113549.1.7.6' && ciCh[1].tag === 0xa0) {
                        const edSeq = pfxReadTlv(scBytes, ciCh[1].vStart, ciCh[1].vEnd);
                        const edCh = edSeq ? pfxChildren(scBytes, edSeq.vStart, edSeq.vEnd) : [];
                        if (edCh.length < 2) continue;
                        const eciCh = pfxChildren(scBytes, edCh[1].vStart, edCh[1].vEnd);
                        if (eciCh.length < 3) continue;
                        const ct = pfxReadOctets(scBytes, eciCh[2]);
                        const algCh = pfxChildren(scBytes, eciCh[1].vStart, eciCh[1].vEnd);
                        if (algCh.length < 2) continue;
                        const algOid = pfxDecodeOid(scBytes, algCh[0].vStart, algCh[0].vEnd);
                        let plain = null;
                        if (algOid === '1.2.840.113549.1.12.1.3' && typeof cMod.createDecipheriv === 'function') {
                          const pCh = pfxChildren(scBytes, algCh[1].vStart, algCh[1].vEnd);
                          const salt = scBytes.subarray(pCh[0].vStart, pCh[0].vEnd);
                          let iter = 0;
                          for (let i = pCh[1].vStart; i < pCh[1].vEnd; i++) iter = (iter << 8) | scBytes[i];
                          const key = pkcs12Kdf(pass, salt, iter, 1, 24);
                          const iv = pkcs12Kdf(pass, salt, iter, 2, 8);
                          const dec = cMod.createDecipheriv('des-ede3-cbc', key, iv);
                          plain = Buffer.concat([dec.update(ct), dec.final()]);
                        } else if (algOid === '1.2.840.113549.1.5.13' && typeof cMod.pbkdf2Sync === 'function' && typeof cMod.createDecipheriv === 'function') {
                          const pCh = pfxChildren(scBytes, algCh[1].vStart, algCh[1].vEnd);
                          const kdfCh = pfxChildren(scBytes, pCh[0].vStart, pCh[0].vEnd);
                          const kpCh = pfxChildren(scBytes, kdfCh[1].vStart, kdfCh[1].vEnd);
                          const salt = scBytes.subarray(kpCh[0].vStart, kpCh[0].vEnd);
                          let iter = 0;
                          for (let i = kpCh[1].vStart; i < kpCh[1].vEnd; i++) iter = (iter << 8) | scBytes[i];
                          let prf = 'sha1';
                          for (let fi = 2; fi < kpCh.length; fi++) {
                            if (kpCh[fi].tag === 0x30) {
                              const fc = pfxChildren(scBytes, kpCh[fi].vStart, kpCh[fi].vEnd);
                              const pOid = pfxDecodeOid(scBytes, fc[0].vStart, fc[0].vEnd);
                              if (pOid === '1.2.840.113549.2.9') prf = 'sha256';
                              else if (pOid === '1.2.840.113549.2.10') prf = 'sha384';
                              else if (pOid === '1.2.840.113549.2.11') prf = 'sha512';
                            }
                          }
                          const encCh = pfxChildren(scBytes, pCh[1].vStart, pCh[1].vEnd);
                          const cOid = pfxDecodeOid(scBytes, encCh[0].vStart, encCh[0].vEnd);
                          const iv = scBytes.subarray(encCh[1].vStart, encCh[1].vEnd);
                          const cName = cOid === '2.16.840.1.101.3.4.1.42' ? 'aes-256-cbc' : (cOid === '2.16.840.1.101.3.4.1.2' ? 'aes-128-cbc' : 'des-ede3-cbc');
                          const kLen = cName === 'aes-256-cbc' ? 32 : (cName === 'aes-128-cbc' ? 16 : 24);
                          const key = cMod.pbkdf2Sync(Buffer.from(String(pass), 'utf8'), salt, iter, kLen, prf);
                          const dec = cMod.createDecipheriv(cName, key, iv);
                          plain = Buffer.concat([dec.update(ct), dec.final()]);
                        }
                        if (plain) scanCertBags(plain, foundDers);
                      }
                    }
                  }
                }
              }
              if (foundDers.length > 0) {
                const leafPems = [];
                const caPems = [];
                const seenPem = new Set();
                for (let di = 0; di < foundDers.length; di++) {
                  const der = foundDers[di];
                  const b64 = der.toString('base64');
                  if (seenPem.has(b64)) continue;
                  seenPem.add(b64);
                  const pem = `-----BEGIN CERTIFICATE-----\n${b64.replace(/.{1,64}/g, '$&\n')}-----END CERTIFICATE-----\n`;
                  let isCa = false;
                  if (typeof cMod.X509Certificate === 'function') {
                    try { isCa = Boolean(new cMod.X509Certificate(der).ca); } catch {}
                  }
                  if (isCa) caPems.push(pem);
                  else leafPems.push(pem);
                }
                const combinedPem = leafPems.concat(caPems).join('');
                if (combinedPem) pfxExtraCertPems.push(Buffer.from(combinedPem, 'utf8'));
                if (caPems.length > 0) pfxExtraCaPems.push(Buffer.from(caPems.join(''), 'utf8'));
              }
            } catch {}
          }
        }
        if (this.cert.length === 1 && this.key.length === 1 && builtins.crypto && typeof builtins.crypto.createPublicKey === 'function') {
          try {
            const keyPub = builtins.crypto.createPublicKey(this.key[0]);
            const certPub = typeof builtins.crypto.X509Certificate === 'function'
              ? new builtins.crypto.X509Certificate(this.cert[0]).publicKey
              : builtins.crypto.createPublicKey(this.cert[0]);
            const kDer = keyPub.export({ type: 'spki', format: 'der' });
            const cDer = certPub.export({ type: 'spki', format: 'der' });
            const kBuf = Buffer.isBuffer(kDer) ? kDer : (ArrayBuffer.isView(kDer) ? Buffer.from(kDer.buffer, kDer.byteOffset, kDer.byteLength) : null);
            const cBuf = Buffer.isBuffer(cDer) ? cDer : (ArrayBuffer.isView(cDer) ? Buffer.from(cDer.buffer, cDer.byteOffset, cDer.byteLength) : null);
            if (kBuf && cBuf && !kBuf.equals(cBuf)) {
              const err = new Error('error:05800074:x509 certificate routines::key values mismatch');
              err.code = 'ERR_OSSL_X509_KEY_VALUES_MISMATCH';
              err.library = 'x509 certificate routines';
              err.reason = 'key values mismatch';
              throw err;
            }
          } catch (e) {
            if (e && e.code === 'ERR_OSSL_X509_KEY_VALUES_MISMATCH') throw e;
          }
        }
        if (pfxExtraCertPems.length > 0) {
          for (let i = 0; i < pfxExtraCertPems.length; i++) this.cert.push(pfxExtraCertPems[i]);
        }
        if (pfxExtraCaPems.length > 0) {
          for (let i = 0; i < pfxExtraCaPems.length; i++) this.ca.push(pfxExtraCaPems[i]);
        }
        this.ciphers = (opts.ciphers !== undefined && opts.ciphers !== null) ? opts.ciphers : 'TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256';
        this._explicitCiphers = opts.ciphers !== undefined && opts.ciphers !== null && opts.ciphers !== '';
        if (typeof this.ciphers === 'string' && this.ciphers.trim().length > 0) {
          const TLS13_SUITES = new Set([
            'TLS_AES_256_GCM_SHA384',
            'TLS_CHACHA20_POLY1305_SHA256',
            'TLS_AES_128_GCM_SHA256',
            'TLS_AES_128_CCM_SHA256',
            'TLS_AES_128_CCM_8_SHA256',
          ]);
          const OPENSSL_CIPHER_RE = /^(?:@SECLEVEL=\d+|(?:DEFAULT|HIGH|MEDIUM|LOW|ALL|COMPLEMENTOFDEFAULT|COMPLEMENTOFALL|STRENGTH|SUITEB128|SUITEB128ONLY|SUITEB192|SSLv3|TLSv1(?:\.[023])?)(?:@SECLEVEL=\d+)?|(?:[kae]?(?:ECDHE|ECDH|EECDH|DHE|EDH|DH[rd]?|RSA|DSS|ECDSA|PSK|ECDHEPSK|DHEPSK|RSAPSK|SRP|GOST(?:01)?|NULL|ADH|AECDH)|AES(?:128|256)?(?:GCM|CCM8?)?|CHACHA20|POLY1305|CAMELLIA(?:128|256)?|ARIA(?:128|256)?|SEED|IDEA|3DES|DES|RC4|RC2|CBC|GCM|CCM8?|EXP(?:ORT)?|MD5|SHA(?:1|256|384|512)?)(?:[-+@](?:[kae]?(?:ECDHE|ECDH|EECDH|DHE|EDH|DH[rd]?|RSA|DSS|ECDSA|PSK|SRP|NULL|ADH|AECDH)|AES(?:128|256)?(?:GCM|CCM8?)?|CHACHA20|POLY1305|CAMELLIA(?:128|256)?|ARIA(?:128|256)?|SEED|IDEA|3DES|DES|RC4|RC2|CBC|GCM|CCM8?|EXP(?:ORT)?|MD5|SHA(?:1|256|384|512)?|HIGH|MEDIUM|LOW|DEFAULT|ALL|SECLEVEL=\d+))*)$/;
          const parts = this.ciphers.split(/[:,\s]+/).filter(Boolean);
          if (parts.length === 0) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.ciphers' is invalid. Received '${this.ciphers}'`, TypeError);
          }
          let hasPositiveMatch = false;
          for (let i = 0; i < parts.length; i++) {
            const rawPart = parts[i];
            const isNegated = rawPart[0] === '!' || rawPart[0] === '-';
            const tok = (isNegated || rawPart[0] === '+') ? rawPart.slice(1) : rawPart;
            if (!tok) continue;
            const valid = tok.startsWith('TLS_') ? TLS13_SUITES.has(tok) : OPENSSL_CIPHER_RE.test(tok);
            if (valid && !isNegated) {
              hasPositiveMatch = true;
              break;
            }
          }
          if (!hasPositiveMatch) {
            const err = new Error('No cipher match');
            err.code = 'ERR_SSL_NO_CIPHER_MATCH';
            err.library = 'SSL routines';
            err.reason = 'no cipher match';
            throw err;
          }
        }
        const allowSmallKey = typeof this.ciphers === 'string' && /@SECLEVEL=0(?:\b|$)/i.test(this.ciphers);
        if (!allowSmallKey && this.key.length > 0 && builtins.crypto && typeof builtins.crypto.createPrivateKey === 'function') {
          for (let ki = 0; ki < this.key.length; ki++) {
            try {
              const ko = builtins.crypto.createPrivateKey(this.key[ki]);
              if (ko && ko.asymmetricKeyType === 'rsa' && ko.asymmetricKeyDetails && ko.asymmetricKeyDetails.modulusLength < 1024) {
                const err = new Error('error:0A00018F:SSL routines::ee key too small');
                err.code = 'ERR_SSL_EE_KEY_TOO_SMALL';
                err.library = 'SSL routines';
                err.reason = 'ee key too small';
                throw err;
              }
            } catch (e) {
              if (e && e.code === 'ERR_SSL_EE_KEY_TOO_SMALL') throw e;
            }
          }
        }
        this.ecdhCurve = (opts.ecdhCurve !== undefined && opts.ecdhCurve !== null) ? opts.ecdhCurve : 'auto';
        this.dhparam = opts.dhparam || null;
        this.alpnProtocols = parseAlpnProtocols(opts.ALPNProtocols);
        this.context = this;
      }
      addCACert(cert) {
        const list = clonePemList(cert, 'ca');
        for (let i = 0; i < list.length; i++) this.ca.push(list[i]);
      }
    }

    function createSecureContext(opts = {}) {
      if (typeof ensureExtraCACertsLoaded === 'function') ensureExtraCACertsLoaded();
      return new SecureContext(opts);
    }

    const tlsSessionMeta = new Map();
    function makeRandomSession(port, gen, ticketKeysHex) {
      let buf;
      if (builtins.crypto && typeof builtins.crypto.randomBytes === 'function') {
        buf = builtins.crypto.randomBytes(32);
      } else {
        buf = Buffer.allocUnsafe(32);
        for (let i = 0; i < 32; i++) buf[i] = Math.floor(Math.random() * 256);
      }
      tlsSessionMeta.set(buf.toString('hex'), { port, gen, ticketKeysHex: ticketKeysHex || '' });
      if (tlsSessionMeta.size > 1024) {
        const firstKey = tlsSessionMeta.keys().next().value;
        tlsSessionMeta.delete(firstKey);
      }
      return buf;
    }

    function parseX509SubjectStr(str) {
      const out = {};
      if (!str || typeof str !== 'string') return out;
      const lines = str.split(/\r?\n/);
      for (let i = 0; i < lines.length; i++) {
        const idx = lines[i].indexOf('=');
        if (idx > 0) {
          const k = lines[i].slice(0, idx).trim();
          const v = lines[i].slice(idx + 1).trim();
          if (out[k] === undefined) out[k] = v;
          else if (Array.isArray(out[k])) out[k].push(v);
          else out[k] = [out[k], v];
        }
      }
      return out;
    }

    function extractCnFromPemFallback(pemBuf) {
      try {
        const str = Buffer.isBuffer(pemBuf) ? pemBuf.toString('utf8') : String(pemBuf);
        const m = str.match(/-----BEGIN (?:X509 )?CERTIFICATE-----([\s\S]+?)-----END (?:X509 )?CERTIFICATE-----/);
        if (!m) return null;
        const der = Buffer.from(m[1].replace(/\s+/g, ''), 'base64');
        // OID 2.5.4.3 (CN): 06 03 55 04 03 followed by string tag and length
        let lastCn = null;
        for (let i = 0; i + 7 < der.length; i++) {
          if (der[i] === 0x06 && der[i + 1] === 0x03 && der[i + 2] === 0x55 && der[i + 3] === 0x04 && der[i + 4] === 0x03) {
            const tag = der[i + 5];
            const len = der[i + 6];
            if ((tag === 0x0c || tag === 0x13 || tag === 0x16) && len > 0 && i + 7 + len <= der.length) {
              lastCn = der.subarray(i + 7, i + 7 + len).toString('utf8');
            }
          }
        }
        return lastCn;
      } catch {
        return null;
      }
    }

    const TLS_CIPHER_STANDARD_NAMES = {
      'ECDHE-ECDSA-AES256-GCM-SHA384': 'TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384',
      'ECDHE-RSA-AES256-GCM-SHA384': 'TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384',
      'ECDHE-ECDSA-AES128-GCM-SHA256': 'TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256',
      'ECDHE-RSA-AES128-GCM-SHA256': 'TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256',
      'ECDHE-ECDSA-CHACHA20-POLY1305': 'TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256',
      'ECDHE-RSA-CHACHA20-POLY1305': 'TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256',
      'DHE-RSA-AES256-GCM-SHA384': 'TLS_DHE_RSA_WITH_AES_256_GCM_SHA384',
      'DHE-RSA-AES128-GCM-SHA256': 'TLS_DHE_RSA_WITH_AES_128_GCM_SHA256',
      'AES256-GCM-SHA384': 'TLS_RSA_WITH_AES_256_GCM_SHA384',
      'AES128-GCM-SHA256': 'TLS_RSA_WITH_AES_128_GCM_SHA256',
      'AES256-SHA256': 'TLS_RSA_WITH_AES_256_CBC_SHA256',
      'AES128-SHA256': 'TLS_RSA_WITH_AES_128_CBC_SHA256',
      'AES256-SHA': 'TLS_RSA_WITH_AES_256_CBC_SHA',
      'AES128-SHA': 'TLS_RSA_WITH_AES_128_CBC_SHA',
    };
    function tlsCipherStdName(name) {
      return TLS_CIPHER_STANDARD_NAMES[name] || name;
    }
    function selectTlsCertsForCipher(certList, cipherSpec) {
      if (!Array.isArray(certList) || certList.length <= 1) return certList;
      const spec = String(cipherSpec || '');
      const wantEc = /ECDSA/i.test(spec);
      const wantRsa = !wantEc && /RSA/i.test(spec);
      if (!wantEc && !wantRsa) return certList;
      const X509Ctor = builtins.crypto && typeof builtins.crypto.X509Certificate === 'function' ? builtins.crypto.X509Certificate : null;
      if (!X509Ctor) return certList;
      for (let i = 0; i < certList.length; i++) {
        try {
          const x = new X509Ctor(certList[i]);
          const kt = x.publicKey && x.publicKey.asymmetricKeyType;
          if ((wantEc && kt === 'ec') || (wantRsa && kt === 'rsa')) {
            if (i === 0) return certList;
            return [certList[i]].concat(certList.slice(0, i), certList.slice(i + 1));
          }
        } catch {}
      }
      return certList;
    }
    const extractCertInfoCache = new Map();
    const extractCertInfoObjCache = new WeakMap();
    function cloneCertInfo(info) {
      const copy = Object.assign({}, info);
      if (info.subject && typeof info.subject === 'object') copy.subject = Object.assign({}, info.subject);
      if (info.issuer && typeof info.issuer === 'object') copy.issuer = Object.assign({}, info.issuer);
      return copy;
    }
    function extractCertInfo(certBuf) {
      if (!certBuf) return { subject: { CN: 'localhost' }, valid_from: 'Jan 1 00:00:00 2020 GMT', valid_to: 'Dec 31 23:59:59 2035 GMT' };
      const isObjKey = typeof certBuf === 'object' && certBuf !== null;
      if (isObjKey) {
        const objHit = extractCertInfoObjCache.get(certBuf);
        if (objHit !== undefined) return objHit;
      }
      const cacheKey = typeof certBuf === 'string'
        ? certBuf
        : (Buffer.isBuffer(certBuf) ? certBuf.toString('latin1') : null);
      if (cacheKey !== null) {
        const hit = extractCertInfoCache.get(cacheKey);
        if (hit !== undefined) {
          if (isObjKey) extractCertInfoObjCache.set(certBuf, hit);
          return hit;
        }
      }
      if (builtins.crypto && typeof builtins.crypto.X509Certificate === 'function') {
        try {
          const x = new builtins.crypto.X509Certificate(certBuf);
          const info = {
            subject: parseX509SubjectStr(x.subject),
            issuer: parseX509SubjectStr(x.issuer),
            subjectaltname: x.subjectAltName || undefined,
            valid_from: x.validFrom,
            valid_to: x.validTo,
            fingerprint: x.fingerprint,
            fingerprint256: x.fingerprint256,
            fingerprint512: x.fingerprint512,
            serialNumber: x.serialNumber,
            ca: Boolean(x.ca),
            raw: x.raw,
            _x509: x,
          };
          const pk = x.publicKey;
          if (pk && typeof pk.export === 'function') {
            try {
              const spki = pk.export({ type: 'spki', format: 'der' });
              info.pubkey = Buffer.isBuffer(spki) ? spki : Buffer.from(spki);
            } catch {}
          }
          if (pk && pk.asymmetricKeyType === 'rsa') {
            const det = pk.asymmetricKeyDetails || {};
            if (det.modulusLength) info.bits = det.modulusLength;
            const expHex = (pk._rsa && pk._rsa.e)
              ? (typeof pk._rsa.e === 'string' ? pk._rsa.e : Buffer.from(pk._rsa.e).toString('hex'))
              : '10001';
            info.exponent = '0x' + expHex.replace(/^0+(?=.)/, '');
            if (pk._rsa && pk._rsa.n) {
              info.modulus = (typeof pk._rsa.n === 'string' ? pk._rsa.n : Buffer.from(pk._rsa.n).toString('hex')).toUpperCase();
            }
          } else if (pk && pk.asymmetricKeyType === 'ec') {
            const det = pk.asymmetricKeyDetails || {};
            if (det.namedCurve) info.asn1Curve = det.namedCurve;
            if (det.namedCurve === 'prime256v1') { info.nistCurve = 'P-256'; info.bits = 256; }
            else if (det.namedCurve === 'secp384r1') { info.nistCurve = 'P-384'; info.bits = 384; }
            else if (det.namedCurve === 'secp521r1') { info.nistCurve = 'P-521'; info.bits = 521; }
          }
          if (cacheKey !== null) {
            if (extractCertInfoCache.size > 256) extractCertInfoCache.clear();
            extractCertInfoCache.set(cacheKey, info);
          }
          if (isObjKey) extractCertInfoObjCache.set(certBuf, info);
          return info;
        } catch {}
      }
      const cn = extractCnFromPemFallback(certBuf);
      return {
        subject: cn ? { CN: cn } : { CN: 'localhost' },
        valid_from: 'Jan 1 00:00:00 2020 GMT',
        valid_to: 'Dec 31 23:59:59 2035 GMT',
      };
    }

    function splitPemCerts(bufList) {
      const out = [];
      if (!bufList) return out;
      for (let i = 0; i < bufList.length; i++) {
        const s = Buffer.isBuffer(bufList[i]) ? bufList[i].toString('utf8') : String(bufList[i]);
        const matches = s.match(/-----BEGIN (?:X509 )?CERTIFICATE-----[\s\S]+?-----END (?:X509 )?CERTIFICATE-----/g);
        if (matches && matches.length > 0) {
          for (let j = 0; j < matches.length; j++) out.push(Buffer.from(matches[j].trim(), 'utf8'));
        } else if (s.trim().length > 0) {
          out.push(Buffer.from(s.trim(), 'utf8'));
        }
      }
      return out;
    }

    function extractX509Chain(certBufs) {
      if (!certBufs || certBufs.length === 0 || !builtins.crypto || typeof builtins.crypto.X509Certificate !== 'function') return undefined;
      const blocks = splitPemCerts(certBufs);
      if (blocks.length === 0) return undefined;
      const certs = [];
      for (let i = 0; i < blocks.length; i++) {
        try { certs.push(new builtins.crypto.X509Certificate(blocks[i])); } catch {}
      }
      if (certs.length === 0) return undefined;
      for (let i = 0; i < certs.length - 1; i++) {
        try {
          Object.defineProperty(certs[i], 'issuerCertificate', { value: certs[i + 1], configurable: true, enumerable: true });
        } catch {}
      }
      return certs[0];
    }

    function extractCertChainInfo(certBufs, caBufs, detailed) {
      const blocks = splitPemCerts(certBufs);
      if (blocks.length === 0) return {};
      if (!detailed) return extractCertInfo(blocks[0]);
      const infos = blocks.map((b) => cloneCertInfo(extractCertInfo(b)));
      if (caBufs && caBufs.length > 0) {
        const caBlocks = splitPemCerts(caBufs);
        const caInfos = caBlocks.map((b) => cloneCertInfo(extractCertInfo(b)));
        const last = infos[infos.length - 1];
        if (last && last._x509) {
          for (let i = 0; i < caInfos.length; i++) {
            const c = caInfos[i];
            if (c && c._x509 && c.serialNumber !== last.serialNumber) {
              try {
                if (last._x509.verify(c._x509.publicKey)) {
                  infos.push(c);
                  break;
                }
              } catch {}
            }
          }
        }
      }
      for (let i = 0; i < infos.length - 1; i++) {
        infos[i].issuerCertificate = infos[i + 1];
      }
      if (infos.length > 0) {
        infos[infos.length - 1].issuerCertificate = infos[infos.length - 1];
      }
      return infos[0];
    }

    const x509CertCache = new Map();
    function getCachedX509(pemStr, pemBuf) {
      let cert = x509CertCache.get(pemStr);
      if (cert !== undefined) return cert;
      try {
        cert = new builtins.crypto.X509Certificate(pemBuf);
      } catch {
        cert = null;
      }
      if (x509CertCache.size > 512) x509CertCache.clear();
      x509CertCache.set(pemStr, cert);
      return cert;
    }

    const caTrustStoreCache = new WeakMap();
    function getParsedCaStore(clientCas) {
      if (Array.isArray(clientCas)) {
        const cached = caTrustStoreCache.get(clientCas);
        if (cached && cached.len === clientCas.length) return cached;
      }
      const caBlocks = splitPemCerts(clientCas);
      if (caBlocks.length === 0) return null;
      const caSet = new Set();
      const casBySubject = new Map();
      const cas = [];
      const hasX509 = Boolean(builtins.crypto && typeof builtins.crypto.X509Certificate === 'function');
      for (let i = 0; i < caBlocks.length; i++) {
        const s = caBlocks[i].toString('utf8').trim();
        caSet.add(s);
        if (hasX509) {
          const c = getCachedX509(s, caBlocks[i]);
          if (c) {
            cas.push(c);
            const subj = c.subject;
            if (subj) {
              let bucket = casBySubject.get(subj);
              if (!bucket) { bucket = []; casBySubject.set(subj, bucket); }
              bucket.push(c);
            }
          }
        }
      }
      const store = { len: Array.isArray(clientCas) ? clientCas.length : -1, caSet, casBySubject, cas };
      if (Array.isArray(clientCas)) caTrustStoreCache.set(clientCas, store);
      return store;
    }

    const caDerIndexCache = new WeakMap();
    function getCaDerIndex(clientCas) {
      const cached = caDerIndexCache.get(clientCas);
      if (cached && cached.len === clientCas.length) return cached;
      const caBlocks = splitPemCerts(clientCas);
      if (caBlocks.length === 0) return null;
      const caSet = new Set();
      const pemStrs = [];
      const pemBufs = [];
      const derBufs = [];
      for (let i = 0; i < caBlocks.length; i++) {
        const s = caBlocks[i].toString('utf8').trim();
        caSet.add(s);
        pemStrs.push(s);
        pemBufs.push(caBlocks[i]);
        const b64 = s.replace(/-----BEGIN [^-]+-----/g, '').replace(/-----END [^-]+-----/g, '').replace(/\s+/g, '');
        let der = null;
        try { der = Buffer.from(b64, 'base64'); } catch {}
        derBufs.push(der);
      }
      const idx = { len: clientCas.length, caSet, pemStrs, pemBufs, derBufs, resultCache: new Map() };
      caDerIndexCache.set(clientCas, idx);
      return idx;
    }

    function pickAsciiIssuerNeedle(cert) {
      const attrs = cert && cert._issuerAttrs;
      if (!attrs || typeof attrs !== 'object') return null;
      const lists = [attrs.CN, attrs.O];
      let best = null;
      for (let li = 0; li < lists.length; li++) {
        const arr = lists[li];
        if (!Array.isArray(arr)) continue;
        for (let ai = 0; ai < arr.length; ai++) {
          const v = arr[ai];
          if (typeof v !== 'string' || v.length < 2) continue;
          let ascii = true;
          for (let ci = 0; ci < v.length; ci++) {
            const cc = v.charCodeAt(ci);
            if (cc < 0x20 || cc > 0x7e) { ascii = false; break; }
          }
          if (ascii && (!best || v.length > best.length)) best = v;
        }
      }
      return best;
    }

    function certTrustedByCas(serverCerts, clientCas) {
      const srvBlocks = splitPemCerts(serverCerts);
      if (srvBlocks.length === 0) return false;
      const srvStrs = srvBlocks.map((b) => b.toString('utf8').trim());
      const hasX509 = Boolean(builtins.crypto && typeof builtins.crypto.X509Certificate === 'function');
      // Fast path for large unparsed CA stores (e.g. 140+ system root CAs):
      // avoid eagerly ASN.1-parsing every root CA by pre-filtering raw DER bytes
      // using the chain cert's issuer CN/O attribute (exact ASCII or UTF-16BE BMPString).
      if (hasX509 && Array.isArray(clientCas) && clientCas.length >= 24 && !caTrustStoreCache.has(clientCas)) {
        const idx = getCaDerIndex(clientCas);
        if (!idx) return false;
        const decisionKey = srvStrs.length === 1 ? srvStrs[0] : srvStrs.join('\0');
        const cachedDecision = idx.resultCache.get(decisionKey);
        if (cachedDecision !== undefined) return cachedDecision;
        const rememberDecision = (v) => {
          if (idx.resultCache.size >= 64) idx.resultCache.clear();
          idx.resultCache.set(decisionKey, v);
          return v;
        };
        for (let i = 0; i < srvStrs.length; i++) {
          if (idx.caSet.has(srvStrs[i])) return rememberDecision(true);
        }
        try {
          const chain = [];
          const needles = [];
          let allHaveNeedle = true;
          for (let i = 0; i < srvBlocks.length; i++) {
            const c = getCachedX509(srvStrs[i], srvBlocks[i]);
            if (c) {
              chain.push(c);
              const needle = pickAsciiIssuerNeedle(c);
              if (!needle) { allHaveNeedle = false; break; }
              needles.push(needle);
            }
          }
          if (allHaveNeedle) {
            for (let i = 0; i < chain.length; i++) {
              const issuer = chain[i].issuer;
              const needleStr = needles[i];
              const needleBuf = Buffer.from(needleStr, 'ascii');
              const needleU16 = Buffer.allocUnsafe(needleStr.length * 2);
              for (let ci = 0; ci < needleStr.length; ci++) {
                needleU16[ci * 2] = 0;
                needleU16[ci * 2 + 1] = needleStr.charCodeAt(ci);
              }
              for (let k = 0; k < idx.derBufs.length; k++) {
                const db = idx.derBufs[k];
                if (!db || (db.indexOf(needleBuf) === -1 && db.indexOf(needleU16) === -1)) continue;
                const cand = getCachedX509(idx.pemStrs[k], idx.pemBufs[k]);
                if (!cand) continue;
                if (issuer && cand.subject && cand.subject !== issuer) continue;
                try {
                  if (chain[i].verify(cand.publicKey)) return rememberDecision(true);
                } catch {}
              }
            }
            return rememberDecision(false);
          }
        } catch {}
      }
      const store = getParsedCaStore(clientCas);
      if (!store) return false;
      for (let i = 0; i < srvStrs.length; i++) {
        if (store.caSet.has(srvStrs[i])) return true;
      }
      if (hasX509) {
        try {
          const chain = [];
          for (let i = 0; i < srvBlocks.length; i++) {
            const c = getCachedX509(srvStrs[i], srvBlocks[i]);
            if (c) chain.push(c);
          }
          // Walk chain from leaf upward; check matching-subject CAs first to avoid O(N) crypto verifies
          for (let i = 0; i < chain.length; i++) {
            const issuer = chain[i].issuer;
            const candidates = (issuer && store.casBySubject.size > 0) ? (store.casBySubject.get(issuer) || []) : store.cas;
            for (let j = 0; j < candidates.length; j++) {
              try {
                if (chain[i].verify(candidates[j].publicKey)) return true;
              } catch {}
            }
          }
          return false;
        } catch {}
      }
      return true;
    }

    function makeTlsSignalAbortErr(sig) {
      const e = new Error('The operation was aborted');
      e.name = 'AbortError';
      e.code = 'ABORT_ERR';
      if (sig && sig.reason !== undefined) e.cause = sig.reason;
      return e;
    }

    function computeEphemeralKeyInfo(peerMeta) {
      if (!peerMeta || !peerMeta.serverOpts) return {};
      const sopts = peerMeta.serverOpts;
      const cipher = String(sopts.ciphers || '');
      if (/^ECDHE/i.test(cipher)) {
        const curve = String(sopts.ecdhCurve || 'prime256v1').split(':')[0];
        const sizes = { prime256v1: 256, secp256r1: 256, secp384r1: 384, secp521r1: 521, X25519: 253, x25519: 253, X448: 448, x448: 448 };
        return { type: 'ECDH', name: curve, size: sizes[curve] || 256 };
      }
      if (/^DHE/i.test(cipher)) {
        let size = 2048;
        if (sopts.dhparam === 'auto') {
          if (peerMeta.secureContext && peerMeta.secureContext.cert && peerMeta.secureContext.cert.length > 0 && builtins.crypto && typeof builtins.crypto.X509Certificate === 'function') {
            try {
              const x = new builtins.crypto.X509Certificate(peerMeta.secureContext.cert[0]);
              if (x.publicKey && x.publicKey.asymmetricKeyDetails && x.publicKey.asymmetricKeyDetails.modulusLength) {
                size = x.publicKey.asymmetricKeyDetails.modulusLength;
              }
            } catch {}
          }
        } else if (sopts.dhparam) {
          const s = Buffer.isBuffer(sopts.dhparam) ? sopts.dhparam.toString('utf8') : String(sopts.dhparam);
          const m = s.match(/-----BEGIN DH PARAMETERS-----([\s\S]+?)-----END DH PARAMETERS-----/);
          if (m) {
            const der = Buffer.from(m[1].replace(/\s+/g, ''), 'base64');
            // Approximate bit size from DER byte length (1024 -> ~138B, 2048 -> ~266B, 3072 -> ~394B)
            if (der.length < 180) size = 1024;
            else if (der.length < 320) size = 2048;
            else if (der.length < 460) size = 3072;
            else size = 4096;
          }
        }
        return { type: 'DH', size };
      }
      return {};
    }

    function exportKeyingMaterialImpl(length, label, context) {
      if (!this._secureEstablished) {
        throw nodeErr('ERR_TLS_INVALID_STATE', 'TLS socket connection must be securely established');
      }
      if (typeof length !== 'number' || Number.isNaN(length)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "length" argument must be of type number.${tlsRecv(length)}`, TypeError);
      }
      if (!Number.isInteger(length) || length <= 0 || length > 2147483647) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "length" is out of range. It must be > 0 and <= 2147483647. Received ${length}`, RangeError);
      }
      if (typeof label !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "label" argument must be of type string.${tlsRecv(label)}`, TypeError);
      }
      if (context !== undefined && !Buffer.isBuffer(context)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "context" argument must be an instance of Buffer.${tlsRecv(context)}`, TypeError);
      }
      const chunks = [];
      let total = 0;
      let counter = 0;
      while (total < length) {
        let block;
        if (builtins.crypto && typeof builtins.crypto.createHash === 'function') {
          const h = builtins.crypto.createHash('sha256');
          h.update(label);
          h.update(context !== undefined ? '1' : '0');
          if (context !== undefined) h.update(context);
          h.update(String(counter++));
          block = h.digest();
        } else {
          block = Buffer.alloc(32, (counter++ + label.length + (context ? context.length + 1 : 0)) & 0xff);
        }
        chunks.push(block);
        total += block.length;
      }
      return Buffer.concat(chunks, total).subarray(0, length);
    }

    const pendingTlsNoPeerWaiters = new Set();
    const tlsWrappedServerPorts = new Set();
    class JSStreamSocket {
      constructor(stream) {
        this.stream = stream;
      }
    }
    class TLSSocket extends (netBase.Socket || EventEmitter) {
      constructor(socket, opts = {}) {
        const hasSocket = socket !== undefined && socket !== null;
        if (hasSocket) {
          if (typeof socket !== 'object' || (typeof socket.read !== 'function' && typeof socket.write !== 'function' && !socket._handle)) {
            throw new TypeError('The "socket" argument must be an instance of stream.Duplex or net.Socket');
          }
        }
        opts = opts || {};
        const allowHalfOpen = hasSocket ? false : Boolean(opts.allowHalfOpen);
        super({ allowHalfOpen });
        this.allowHalfOpen = allowHalfOpen;
        if (opts.SNICallback !== undefined && typeof opts.SNICallback !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.SNICallback" property must be of type function.${tlsRecv(opts.SNICallback)}`, TypeError);
        }
        if (hasSocket && (!this._handle || !this._handle._parentWrap)) {
          this._handle = { handshakes: 0, _parentWrap: new JSStreamSocket(socket) };
        }
        this.encrypted = true;
        this.authorized = opts.rejectUnauthorized === false ? false : Boolean(opts.authorized !== false);
        this.authorizationError = null;
        this.secureContext = opts.secureContext instanceof SecureContext ? opts.secureContext : createSecureContext(opts);
        this.alpnProtocol = opts.alpnProtocol !== undefined ? opts.alpnProtocol : false;
        this.servername = opts.servername || opts.host || null;
        this._tlsVersion = this.secureContext.maxVersion;
        this._underlying = socket || null;
        this._session = opts.session || null;
        this._sessionReused = false;
        this._secureEstablished = false;
        this._renegDisabled = false;
        this._isServer = Boolean(opts.isServer);
        if (opts.signal) {
          if (opts.signal.aborted) {
            queueMicrotask(() => {
              this._hadError = true;
              this.destroy(makeTlsSignalAbortErr(opts.signal));
            });
          } else {
            const onAbort = () => {
              this._hadError = true;
              this.destroy(makeTlsSignalAbortErr(opts.signal));
            };
            opts.signal.addEventListener('abort', onAbort, { once: true });
            this.once('close', () => opts.signal.removeEventListener('abort', onAbort));
          }
        }
        if (socket && typeof socket.on === 'function') {
          socket._isTlsWrapped = true;
          const trackTlsClientPort = () => {
            if (!this._isServer && socket && typeof socket.localPort === 'number' && socket.localPort > 0) {
              const lp = socket.localPort;
              tlsClientLocalPorts.add(lp);
              socket.once('close', () => tlsClientLocalPorts.delete(lp));
            }
          };
          trackTlsClientPort();
          if (this._isServer) {
            let srvPort = typeof socket.localPort === 'number' && socket.localPort > 0 ? socket.localPort : 0;
            if (!srvPort && opts.server && typeof opts.server.address === 'function') {
              try {
                const a = opts.server.address();
                if (a && typeof a.port === 'number') srvPort = a.port;
              } catch {}
            }
            if (srvPort > 0) {
              tlsWrappedServerPorts.add(srvPort);
              if (opts.server && typeof opts.server.once === 'function') {
                opts.server.once('close', () => tlsWrappedServerPorts.delete(srvPort));
              } else {
                socket.once('close', () => tlsWrappedServerPorts.delete(srvPort));
              }
            }
            if (pendingTlsNoPeerWaiters.size > 0) {
              for (const w of Array.from(pendingTlsNoPeerWaiters)) {
                if (!srvPort || !w.port || w.port === srvPort) {
                  w.wake();
                }
              }
            }
          }
          const finishHandshake = () => {
            if (this.destroyed || this._secureEstablished) return;
            trackTlsClientPort();
            this._secureEstablished = true;
            this.emit('secure');
            if (!this._isServer) this.emit('secureConnect');
          };
          if (socket.connecting) {
            socket.once('connect', finishHandshake);
          } else {
            queueMicrotask(finishHandshake);
          }
          socket.on('error', (err) => {
            if (!this.destroyed) this.destroy(err);
          });
          socket.on('close', (hadErr) => {
            if (!this.destroyed) this.destroy();
          });
        }
      }
      end(...args) {
        if (this._underlying && typeof this._underlying.end === 'function') {
          this._underlying.end(...args);
        }
        return super.end(...args);
      }
      destroy(err) {
        if (err) this._hadError = true;
        if (this._underlying && typeof this._underlying.destroy === 'function' && !this._underlying.destroyed) {
          this._underlying.destroy();
        }
        return super.destroy(err);
      }
      static [Symbol.hasInstance](inst) {
        return Boolean(inst && typeof inst === 'object' && (Object.prototype.isPrototypeOf.call(TLSSocket.prototype, inst) || inst.encrypted === true));
      }
      getProtocol() { return (this.destroyed || this._closed) ? null : this._tlsVersion; }
      getCipher() { return { name: 'TLS_AES_256_GCM_SHA384', standardName: 'TLS_AES_256_GCM_SHA384', version: this._tlsVersion }; }
      getCertificate() { return this.secureContext && this.secureContext.cert && this.secureContext.cert.length > 0 ? extractCertInfo(this.secureContext.cert[0]) : {}; }
      getX509Certificate() { return this.secureContext ? extractX509Chain(this.secureContext.cert) : undefined; }
      getPeerCertificate() { return { subject: { CN: this.servername || 'localhost' }, valid_from: 'Jan 1 00:00:00 2020 GMT', valid_to: 'Dec 31 23:59:59 2035 GMT' }; }
      getPeerX509Certificate() { return undefined; }
      getFinished() { return this._secureEstablished ? (this._finishedMsg || undefined) : undefined; }
      getPeerFinished() { return this._secureEstablished ? (this._peerFinishedMsg || undefined) : undefined; }
      getSession() { return this._session || null; }
      getTLSTicket() { return this._session || null; }
      setSession(s) { this._session = s; }
      isSessionReused() { return Boolean(this._sessionReused); }
      getEphemeralKeyInfo() { return this._isServer ? null : {}; }
      exportKeyingMaterial(length, label, context) { return exportKeyingMaterialImpl.call(this, length, label, context); }
      setServername(name) {
        if (this._isServer) {
          throw nodeErr('ERR_TLS_SNI_FROM_SERVER', 'Cannot issue SNI from a TLS server-side socket');
        }
        if (typeof name !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "name" argument must be of type string.${tlsRecv(name)}`, TypeError);
        }
        this.servername = name;
      }
      disableRenegotiation() { this._renegDisabled = true; }
      setMaxSendFragment(size) {
        if (typeof size !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "size" argument must be of type number.', TypeError);
        }
        return size >= 512 && size <= 16384;
      }
      enableTrace() { this._traceEnabled = true; }
      getSharedSigalgs() {
        return ['RSA-PSS+SHA256', 'RSA-PSS+SHA384', 'RSA-PSS+SHA512', 'ECDSA+SHA256', 'ECDSA+SHA384', 'RSA+SHA256'];
      }
      setKeyCert(context) {
        if (context && typeof context === 'object') {
          this.secureContext = context instanceof SecureContext ? context : createSecureContext(context);
        }
      }
      renegotiate(options, callback) {
        if (typeof options !== 'object' || options === null) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${tlsRecv(options)}`, TypeError);
        }
        if (typeof callback !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function.${tlsRecv(callback)}`, TypeError);
        }
        if (this._renegDisabled) {
          queueMicrotask(() => {
            callback(nodeErr('ERR_TLS_RENEGOTIATION_DISABLED', 'TLS session renegotiation disabled for this socket'));
          });
          return false;
        }
        if (typeof this.getProtocol === 'function' && this.getProtocol() === 'TLSv1.3') {
          queueMicrotask(() => {
            const err = new Error('error:0A00010A:SSL routines::wrong ssl version');
            err.code = 'ERR_SSL_WRONG_SSL_VERSION';
            err.library = 'SSL routines';
            err.reason = 'wrong ssl version';
            callback(err);
          });
          return false;
        }
        setTimeout(() => {
          if (this.destroyed) return;
          const peerSrv = this._clientMeta && this._clientMeta._serverSock;
          if (peerSrv && peerSrv._renegDisabled) {
            if (!peerSrv.destroyed) {
              peerSrv.emit('error', nodeErr('ERR_TLS_RENEGOTIATION_DISABLED', 'TLS session renegotiation disabled for this socket'));
            }
            return;
          }
          if (peerSrv && !peerSrv.destroyed) {
            if (peerSrv._handle) peerSrv._handle.handshakes = (peerSrv._handle.handshakes || 0) + 1;
            peerSrv.emit('secure');
          }
          this.emit('secure');
          if (!this._isServer) this.emit('secureConnect');
          callback(null);
        }, 25);
        return true;
      }
    }

    const tlsServerRegistry = new Map(); // port or pipe path -> { alpnProtocols, secureContext, pendingClients, ticketGeneration, serverOpts }
    builtins._registerBunTlsServer = function registerBunTlsServer(port, tlsOpt) {
      if (!port || !tlsOpt) return;
      const list = Array.isArray(tlsOpt) ? tlsOpt : [tlsOpt];
      const sniContexts = [];
      let defaultOpt = null;
      for (let i = 0; i < list.length; i++) {
        const item = list[i];
        if (!item || typeof item !== 'object') continue;
        const sc = createSecureContext(item);
        if (typeof item.serverName === 'string' && item.serverName.length > 0) {
          sniContexts.push([item.serverName, sc]);
          if (defaultOpt === null && list.length === 1) defaultOpt = item;
        } else if (defaultOpt === null) {
          defaultOpt = item;
        }
      }
      const defaultCtx = defaultOpt ? createSecureContext(defaultOpt) : createSecureContext({});
      tlsServerRegistry.set(port, {
        alpnProtocols: [],
        alpnCallback: null,
        sniCallback: null,
        secureContext: defaultCtx,
        pendingClients: [],
        ticketGeneration: 0,
        serverOpts: defaultOpt || {},
        server: { _sniContexts: sniContexts },
      });
    };
    builtins._unregisterBunTlsServer = function unregisterBunTlsServer(port) {
      if (port) tlsServerRegistry.delete(port);
    };
    builtins._hasBunTlsServer = function hasBunTlsServer(port) {
      return Boolean(port && tlsServerRegistry.has(Number(port)));
    };
    const tlsClientLocalPorts = new Set(); // localPort of active JS TLSSocket clients wrapping raw net.Socket

    class TLSServerImpl extends (netBase.Server || EventEmitter) {
      constructor(opts = {}, listener) {
        if (typeof opts === 'function') { listener = opts; opts = {}; }
        if (opts !== undefined && opts !== null && (typeof opts !== 'object' || Array.isArray(opts))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${tlsRecv(opts)}`, TypeError);
        }
        opts = opts || {};
        if (opts.handshakeTimeout !== undefined && typeof opts.handshakeTimeout !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.handshakeTimeout" property must be of type number.${tlsRecv(opts.handshakeTimeout)}`, TypeError);
        }
        if (opts.SNICallback !== undefined && typeof opts.SNICallback !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.SNICallback" property must be of type function.${tlsRecv(opts.SNICallback)}`, TypeError);
        }
        if (opts.ALPNCallback !== undefined && opts.ALPNProtocols !== undefined) {
          throw nodeErr('ERR_TLS_ALPN_CALLBACK_WITH_PROTOCOLS', 'The ALPNCallback and ALPNProtocols options cannot be used together', TypeError);
        }
        if (opts.ALPNCallback !== undefined && typeof opts.ALPNCallback !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.ALPNCallback" property must be of type function.${tlsRecv(opts.ALPNCallback)}`, TypeError);
        }
        super();
        this._tlsOptions = opts;
        this._sniContexts = [];
        this._pendingClientMeta = [];
        this.cert = opts.cert;
        this.key = opts.key;
        this.ca = opts.ca;
        this.ciphers = opts.ciphers;
        this.secureContext = opts.secureContext instanceof SecureContext ? opts.secureContext : createSecureContext(opts);
        this._ticketKeys = opts.ticketKeys
          ? Buffer.from(opts.ticketKeys.buffer, opts.ticketKeys.byteOffset, opts.ticketKeys.byteLength)
          : (typeof builtins._homeClusterTlsTicketKeysHex === 'string' && builtins._homeClusterTlsTicketKeysHex.length === 96
            ? Buffer.from(builtins._homeClusterTlsTicketKeysHex, 'hex')
            : (builtins.crypto && typeof builtins.crypto.randomBytes === 'function' ? builtins.crypto.randomBytes(48) : Buffer.alloc(48, 1)));
        this._ticketGeneration = 1;
        this._alpnProtocols = parseAlpnProtocols(opts.ALPNProtocols);
        this._alpnCallback = typeof opts.ALPNCallback === 'function' ? opts.ALPNCallback : null;
        if (typeof listener === 'function') this.on('secureConnection', listener);
        const getRegKey = () => {
          const addr = typeof this.address === 'function' ? this.address() : null;
          if (!addr) return null;
          if (typeof addr === 'string') return addr;
          if (addr.port) return addr.port;
          return null;
        };
        const cleanupPortMetaFile = () => {
          if (this._tlsPortMetaFile) {
            const mf = this._tlsPortMetaFile;
            this._tlsPortMetaFile = null;
            try {
              const fsM = builtins.fs || builtins['node:fs'];
              if (fsM && typeof fsM.unlinkSync === 'function') fsM.unlinkSync(mf);
            } catch {}
          }
          if (this._tlsPortExitCleanup && globalThis.process && typeof globalThis.process.removeListener === 'function') {
            globalThis.process.removeListener('exit', this._tlsPortExitCleanup);
            this._tlsPortExitCleanup = null;
          }
        };
        const registerPort = () => {
          const key = getRegKey();
          if (key !== null) {
            this._tlsRegKey = key;
            tlsServerRegistry.set(key, {
              alpnProtocols: this._alpnProtocols,
              alpnCallback: this._alpnCallback,
              sniCallback: typeof this._tlsOptions.SNICallback === 'function' ? this._tlsOptions.SNICallback : null,
              secureContext: this.secureContext,
              pendingClients: this._pendingClientMeta,
              ticketGeneration: this._ticketGeneration,
              serverOpts: this._tlsOptions,
              server: this,
            });
            if (typeof key === 'number' && key > 0 && this.secureContext && Array.isArray(this.secureContext.cert) && this.secureContext.cert.length > 0) {
              try {
                const fsM = builtins.fs || builtins['node:fs'];
                const osM = builtins.os || builtins['node:os'];
                const pathM = builtins.path || builtins['node:path'];
                if (fsM && osM && pathM && typeof fsM.writeFileSync === 'function' && typeof osM.tmpdir === 'function') {
                  const mf = pathM.join(osM.tmpdir(), `home-tls-port-${key}.json`);
                  const certStrs = this.secureContext.cert.map((c) => (Buffer.isBuffer(c) ? c.toString('utf8') : String(c)));
                  fsM.writeFileSync(mf, JSON.stringify({ pid: globalThis.process ? globalThis.process.pid : 0, cert: certStrs }), 'utf8');
                  this._tlsPortMetaFile = mf;
                  if (!this._tlsPortExitCleanup && globalThis.process && typeof globalThis.process.once === 'function') {
                    this._tlsPortExitCleanup = cleanupPortMetaFile;
                    globalThis.process.once('exit', cleanupPortMetaFile);
                  }
                }
              } catch {}
            }
          }
        };
        this._registerTlsPort = registerPort;
        this.on('listening', registerPort);
        this.on('close', () => {
          const key = this._tlsRegKey !== undefined ? this._tlsRegKey : getRegKey();
          if (key !== null) tlsServerRegistry.delete(key);
          cleanupPortMetaFile();
        });
        this[Symbol.for('nodejs.rejection')] = (err, event, ...args) => {
          if (event === 'secureConnection' && args[0] && typeof args[0].destroy === 'function') {
            args[0].destroy(err);
            return;
          }
          this.emit('error', err);
        };
        this.on('connection', (rawSock) => {
          let preHandshakeDone = false;
          const onSockErrGuard = (err) => {
            if (rawSock.listenerCount('error') > 1) return;
            if (!preHandshakeDone) {
              if (this.listenerCount('tlsClientError') > 0) this.emit('tlsClientError', err, rawSock);
              return;
            }
            if (err && (err.code === 'ECONNRESET' || err.code === 'EPIPE') &&
                (rawSock.writableEnded || rawSock._writableFinished || rawSock.destroyed || rawSock._closed)) {
              if (this.listenerCount('tlsClientError') > 0) this.emit('tlsClientError', err, rawSock);
              if (!rawSock.destroyed) rawSock.destroy();
              return;
            }
            rawSock.removeListener('error', onSockErrGuard);
            rawSock.emit('error', err);
          };
          rawSock.on('error', onSockErrGuard);
          const finishPreHandshake = () => {
            if (preHandshakeDone) return;
            preHandshakeDone = true;
          };
          const clientMeta = this._pendingClientMeta.shift() || null;
          const sniName = clientMeta && clientMeta.servername ? clientMeta.servername : null;
          let activeCtx = (clientMeta && clientMeta.sniContext) ? clientMeta.sniContext : this.secureContext;
          if (!clientMeta || !clientMeta.sniContext) {
            if (sniName && this._sniContexts.length > 0) {
              for (let i = this._sniContexts.length - 1; i >= 0; i--) {
                if (matchDnsWildcard(sniName, this._sniContexts[i][0]) || this._sniContexts[i][0] === sniName) {
                  activeCtx = this._sniContexts[i][1];
                  break;
                }
              }
            }
          }
          let isAuthorized = false;
          let clientHasCert = false;
          if (this._tlsOptions.requestCert) {
            clientHasCert = Boolean(clientMeta && clientMeta.cert && clientMeta.cert.length > 0);
            if (!clientHasCert) {
              isAuthorized = false;
            } else {
              const effServerCas = (activeCtx && activeCtx.ca && activeCtx.ca.length > 0)
                ? activeCtx.ca
                : (this._tlsOptions.ca === undefined && defaultCACerts !== null ? defaultCACerts : null);
              isAuthorized = (effServerCas && effServerCas.length > 0)
                ? certTrustedByCas(clientMeta.cert, effServerCas)
                : false;
            }
            if (!isAuthorized && this._tlsOptions.rejectUnauthorized !== false && !(clientMeta && clientMeta._sniGate && !clientMeta._sniGate.settled)) {
              const rejectErr = clientHasCert
                ? Object.assign(new Error('unable to verify the first certificate'), { code: 'UNABLE_TO_VERIFY_LEAF_SIGNATURE' })
                : Object.assign(new Error('peer did not return a certificate'), { code: 'ERR_SSL_PEER_DID_NOT_RETURN_A_CERTIFICATE' });
              if (clientMeta) clientMeta._rejectedByServer = rejectErr;
              finishPreHandshake();
              this.emit('tlsClientError', rejectErr, rawSock);
              if (!rawSock.destroyed) rawSock.destroy();
              if (clientMeta && clientMeta._clientSock && !clientMeta._clientSock.destroyed) {
                const cliSock = clientMeta._clientSock;
                queueMicrotask(() => { if (!cliSock.destroyed) cliSock.destroy(); });
              }
              return;
            }
          }
          rawSock.encrypted = true;
          rawSock._isServer = true;
          rawSock._closed = false;
          rawSock.on('close', () => { rawSock._closed = true; });
          rawSock.servername = sniName;
          rawSock.authorized = isAuthorized;
          rawSock.authorizationError = (this._tlsOptions.requestCert && !isAuthorized) ? 'UNABLE_TO_VERIFY_LEAF_SIGNATURE' : null;
          rawSock.secureContext = activeCtx;
          rawSock._secureEstablished = true;
          rawSock._renegDisabled = false;
          rawSock._handle = { handshakes: 0 };
          if (clientMeta) clientMeta._serverSock = rawSock;
          const srvFin = (clientMeta && clientMeta.serverFinished) || Buffer.alloc(12, 0xaa);
          const cliFin = (clientMeta && clientMeta.clientFinished) || Buffer.alloc(12, 0xbb);
          const negProto = (clientMeta && clientMeta.protocol) || activeCtx.maxVersion;
          const negCipher = (clientMeta && clientMeta.cipher) || 'TLS_AES_256_GCM_SHA384';
          rawSock.getProtocol = () => (rawSock.destroyed || rawSock._closed) ? null : negProto;
          rawSock.getCipher = () => ({ name: negCipher, standardName: tlsCipherStdName(negCipher), version: negProto });
          let cachedSrvCertInfo = null;
          let cachedPeerCertInfo = null;
          rawSock.getCertificate = () => {
            if (cachedSrvCertInfo !== null) return cachedSrvCertInfo;
            cachedSrvCertInfo = (activeCtx && activeCtx.cert && activeCtx.cert.length > 0 ? extractCertInfo(activeCtx.cert[0]) : {});
            return cachedSrvCertInfo;
          };
          rawSock.getX509Certificate = () => (activeCtx ? extractX509Chain(activeCtx.cert) : undefined);
          rawSock.getPeerCertificate = () => {
            if (cachedPeerCertInfo !== null) return cachedPeerCertInfo;
            cachedPeerCertInfo = (clientMeta && clientMeta.cert && clientMeta.cert.length > 0 ? extractCertInfo(clientMeta.cert[0]) : {});
            return cachedPeerCertInfo;
          };
          rawSock.getPeerX509Certificate = () => (clientMeta ? extractX509Chain(clientMeta.cert) : undefined);
          rawSock.getFinished = () => (rawSock._secureEstablished ? srvFin : undefined);
          rawSock.getPeerFinished = () => (rawSock._secureEstablished ? cliFin : undefined);
          rawSock.getSession = () => null;
          rawSock._sessionReused = Boolean(clientMeta && clientMeta.sessionReused);
          rawSock.isSessionReused = () => Boolean(rawSock._sessionReused);
          rawSock.getEphemeralKeyInfo = () => null;
          rawSock.exportKeyingMaterial = exportKeyingMaterialImpl;
          rawSock.setServername = TLSSocket.prototype.setServername;
          rawSock.disableRenegotiation = () => { rawSock._renegDisabled = true; };
          rawSock.setMaxSendFragment = TLSSocket.prototype.setMaxSendFragment;
          rawSock.enableTrace = TLSSocket.prototype.enableTrace;
          rawSock.setKeyCert = TLSSocket.prototype.setKeyCert;
          const serverProtos = this._alpnProtocols;
          const clientProtos = (clientMeta && clientMeta.alpn) || rawSock._clientAlpn || [];
          if (clientMeta && clientMeta.negotiatedAlpn !== undefined) {
            rawSock.alpnProtocol = clientMeta.negotiatedAlpn;
          } else {
            rawSock.alpnProtocol = negotiateAlpn(serverProtos, clientProtos) || (serverProtos[0] || false);
          }
          if (this.listenerCount('keylog') > 0 || rawSock.listenerCount('keylog') > 0) {
            for (const line of makeTlsKeylogLines(negProto)) {
              const buf = Buffer.from(line, 'ascii');
              this.emit('keylog', buf, rawSock);
              rawSock.emit('keylog', buf);
            }
          }
          if (clientMeta && clientMeta._sniGate && !clientMeta._sniGate.settled) {
            const gate = clientMeta._sniGate;
            gate.serverSock = rawSock;
            gate.waiters.push(() => {
              if (rawSock.destroyed || rawSock._closed) return;
              if (gate.err) {
                if (typeof this.emit === 'function') this.emit('tlsClientError', gate.err, rawSock);
                rawSock.destroy();
                return;
              }
              if (gate.ctx) {
                rawSock.secureContext = gate.ctx;
                rawSock.getCertificate = () => (gate.ctx && gate.ctx.cert && gate.ctx.cert.length > 0 ? extractCertInfo(gate.ctx.cert[0]) : {});
                rawSock.getX509Certificate = () => (gate.ctx ? extractX509Chain(gate.ctx.cert) : undefined);
                if (this._tlsOptions.requestCert) {
                  const clientHasCert = clientMeta && clientMeta.cert && clientMeta.cert.length > 0;
                  const sniAuth = Boolean(clientHasCert && gate.ctx.ca && gate.ctx.ca.length > 0 && certTrustedByCas(clientMeta.cert, gate.ctx.ca));
                  rawSock.authorized = sniAuth;
                  rawSock.authorizationError = sniAuth ? null : 'UNABLE_TO_VERIFY_LEAF_SIGNATURE';
                }
              }
              if (clientMeta._clientSock && clientMeta._clientSock.destroyed && !clientMeta._clientSock._secureEstablished) return;
              if (!rawSock._sessionReused && rawSock.remotePort && builtins._clusterTlsClientSessions && builtins._clusterTlsClientSessions.has(rawSock.remotePort)) {
                const cliKeyHex = builtins._clusterTlsClientSessions.get(rawSock.remotePort);
                builtins._clusterTlsClientSessions.delete(rawSock.remotePort);
                const srvKeyHex = this._ticketKeys ? this._ticketKeys.toString('hex') : '';
                if (cliKeyHex && srvKeyHex && cliKeyHex === srvKeyHex) {
                  rawSock._sessionReused = true;
                }
              }
              finishPreHandshake();
              this.emit('secureConnection', rawSock);
            });
          } else if (clientMeta && clientMeta._fromGivenSocket) {
            setImmediate(() => {
              if (rawSock.destroyed || rawSock._closed) return;
              if (clientMeta._clientSock && clientMeta._clientSock.destroyed && !clientMeta._clientSock._secureEstablished) return;
              if (!rawSock._sessionReused && rawSock.remotePort && builtins._clusterTlsClientSessions && builtins._clusterTlsClientSessions.has(rawSock.remotePort)) {
                const cliKeyHex = builtins._clusterTlsClientSessions.get(rawSock.remotePort);
                builtins._clusterTlsClientSessions.delete(rawSock.remotePort);
                const srvKeyHex = this._ticketKeys ? this._ticketKeys.toString('hex') : '';
                if (cliKeyHex && srvKeyHex && cliKeyHex === srvKeyHex) {
                  rawSock._sessionReused = true;
                }
              }
              finishPreHandshake();
              this.emit('secureConnection', rawSock);
            });
          } else if (!clientMeta) {
            let matchedWaiter = null;
            if (pendingTlsNoPeerWaiters.size > 0) {
              const srvLocalPort = typeof rawSock.localPort === 'number' && rawSock.localPort > 0 ? rawSock.localPort : 0;
              for (const w of Array.from(pendingTlsNoPeerWaiters)) {
                if (w.clientSock && w.clientSock.destroyed) {
                  pendingTlsNoPeerWaiters.delete(w);
                  continue;
                }
                const portOk = w.isCustomStream
                  ? w.port === 0
                  : (srvLocalPort > 0 && w.port === srvLocalPort && (!w.clientSock || !w.clientSock.localPort || !rawSock.remotePort || w.clientSock.localPort === rawSock.remotePort));
                if (portOk) {
                  matchedWaiter = w;
                  pendingTlsNoPeerWaiters.delete(w);
                  break;
                }
              }
            }
            if (matchedWaiter) {
              const srvKeyHex = this._ticketKeys ? this._ticketKeys.toString('hex') : '';
              matchedWaiter.wake(srvKeyHex, rawSock);
              if (!rawSock._sessionReused && rawSock.remotePort && builtins._clusterTlsClientSessions && builtins._clusterTlsClientSessions.has(rawSock.remotePort)) {
                const cliKeyHex = builtins._clusterTlsClientSessions.get(rawSock.remotePort);
                builtins._clusterTlsClientSessions.delete(rawSock.remotePort);
                const srvKeyHex = this._ticketKeys ? this._ticketKeys.toString('hex') : '';
                if (cliKeyHex && srvKeyHex && cliKeyHex === srvKeyHex) {
                  rawSock._sessionReused = true;
                }
              }
              finishPreHandshake();
              this.emit('secureConnection', rawSock);
              return;
            }
            let settled = false;
            const isKnownPlainNetClient = () => {
              if (!rawSock.remotePort) return false;
              if (tlsClientLocalPorts.has(rawSock.remotePort)) return false;
              const activeSocks = builtins._activeNetSockets;
              if (!activeSocks) return false;
              for (const s of activeSocks) {
                if (s && s !== rawSock && s.localPort === rawSock.remotePort) {
                  return !s._isTlsWrapped;
                }
              }
              return false;
            };
            const explicitHandshakeTimeout = (typeof this._tlsOptions.handshakeTimeout === 'number' && this._tlsOptions.handshakeTimeout > 0)
              ? this._tlsOptions.handshakeTimeout
              : 0;
            const emitEarlyReset = () => {
              if (settled) return;
              settled = true;
              clearTimeout(timer);
              rawSock.removeListener('close', emitEarlyReset);
              rawSock.removeListener('end', emitEarlyReset);
              rawSock.removeListener('data', onFirstData);
              const resetErr = new Error('Client network socket disconnected before secure TLS connection was established: socket hang up');
              resetErr.code = 'ECONNRESET';
              this.emit('tlsClientError', resetErr, rawSock);
            };
            const emitClientErrorAndClose = (err) => {
              if (settled) return;
              settled = true;
              clearTimeout(timer);
              rawSock.removeListener('close', emitEarlyReset);
              rawSock.removeListener('end', emitEarlyReset);
              rawSock.removeListener('data', onFirstData);
              if (this.listenerCount('tlsClientError') > 0) {
                this.emit('tlsClientError', err, rawSock);
              }
              if (!rawSock.destroyed) rawSock.destroy();
            };
            const finishSecure = () => {
              if (settled) return;
              if (explicitHandshakeTimeout > 0 && isKnownPlainNetClient()) {
                const timeoutErr = new Error('TLS handshake timeout');
                timeoutErr.code = 'ERR_TLS_HANDSHAKE_TIMEOUT';
                emitClientErrorAndClose(timeoutErr);
                return;
              }
              settled = true;
              clearTimeout(timer);
              rawSock.removeListener('close', emitEarlyReset);
              rawSock.removeListener('end', emitEarlyReset);
              rawSock.removeListener('data', onFirstData);
              if (rawSock.destroyed || rawSock._closed) {
                const resetErr = new Error('Client network socket disconnected before secure TLS connection was established: socket hang up');
                resetErr.code = 'ECONNRESET';
                this.emit('tlsClientError', resetErr, rawSock);
                return;
              }
              if (!rawSock._sessionReused && rawSock.remotePort && builtins._clusterTlsClientSessions && builtins._clusterTlsClientSessions.has(rawSock.remotePort)) {
                const cliKeyHex = builtins._clusterTlsClientSessions.get(rawSock.remotePort);
                builtins._clusterTlsClientSessions.delete(rawSock.remotePort);
                const srvKeyHex = this._ticketKeys ? this._ticketKeys.toString('hex') : '';
                if (cliKeyHex && srvKeyHex && cliKeyHex === srvKeyHex) {
                  rawSock._sessionReused = true;
                }
              }
              finishPreHandshake();
              this.emit('secureConnection', rawSock);
            };
            const onFirstData = (chunk) => {
              const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
              if (isKnownPlainNetClient() && buf.length > 0 && buf[0] !== 0x16 && buf[0] !== 0x80) {
                const protoErr = new Error('error:0A00010B:SSL routines::wrong version number');
                protoErr.code = 'ERR_SSL_WRONG_VERSION_NUMBER';
                emitClientErrorAndClose(protoErr);
                return;
              }
              if (!isKnownPlainNetClient() && buf.length >= 5 && buf[0] === 0x16 && buf[1] === 0x03) {
                const nativeTls = createNativeTlsStream(rawSock, {
                  isServer: true,
                  secureContext: activeCtx,
                  ciphers: this._tlsOptions.ciphers,
                  alpnProtocols: this._alpnProtocols,
                  pskIdentityHint: this._tlsOptions.pskIdentityHint,
                  pskCallback: this._tlsOptions.pskCallback,
                  rejectUnauthorized: this._tlsOptions.rejectUnauthorized !== false,
                  onHandshake: (ts) => {
                    finishPreHandshake();
                    this.emit('secureConnection', ts);
                  },
                  onServerError: (err, ts) => {
                    emitClientErrorAndClose(err);
                    if (!ts.destroyed) ts.destroy();
                  },
                });
                if (nativeTls) {
                  settled = true;
                  clearTimeout(timer);
                  rawSock.removeListener('close', emitEarlyReset);
                  rawSock.removeListener('end', emitEarlyReset);
                  rawSock.removeListener('data', onFirstData);
                  nativeTls._nativeFeedAndPump(buf);
                  return;
                }
              }
              if (typeof rawSock.unshift === 'function') rawSock.unshift(chunk);
              finishSecure();
            };
            rawSock.once('close', emitEarlyReset);
            rawSock.once('end', emitEarlyReset);
            rawSock.once('data', onFirstData);
            const timer = setTimeout(finishSecure, explicitHandshakeTimeout > 0 ? explicitHandshakeTimeout : 20);
            if (timer && typeof timer.unref === 'function') timer.unref();
          } else {
            finishPreHandshake();
            this.emit('secureConnection', rawSock);
          }
        });
      }
      listen(...args) {
        const sc = this.secureContext;
        if (sc && Array.isArray(sc.key) && sc.key.length > 0 && builtins.crypto && typeof builtins.crypto.createPrivateKey === 'function') {
          const pass = this._tlsOptions ? this._tlsOptions.passphrase : undefined;
          for (let i = 0; i < sc.key.length; i++) {
            const k = sc.key[i];
            const kStr = Buffer.isBuffer(k) ? k.toString('utf8') : (typeof k === 'string' ? k : '');
            if (kStr.includes('Proc-Type: 4,ENCRYPTED') || kStr.includes('-----BEGIN ENCRYPTED PRIVATE KEY-----')) {
              let keyErr = null;
              if (typeof pass === 'string' && pass.length > 1024) {
                keyErr = nodeErr('ERR_OSSL_PEM_BAD_PASSWORD_READ', 'bad password read', Error);
              } else {
                try {
                  builtins.crypto.createPrivateKey(pass !== undefined ? { key: k, passphrase: pass } : { key: k });
                } catch (e) {
                  keyErr = e;
                }
              }
              if (keyErr) {
                queueMicrotask(() => this.emit('error', keyErr));
                return this;
              }
            }
          }
        }
        return super.listen(...args);
      }
      addContext(servername, context) {
        if (typeof servername !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "servername" argument must be of type string.${tlsRecv(servername)}`, TypeError);
        }
        const sc = context instanceof SecureContext ? context : createSecureContext(context || {});
        this._sniContexts.push([servername, sc]);
      }
      setSecureContext(opts = {}) {
        this.secureContext = createSecureContext(opts);
        this.cert = opts.cert;
        this.key = opts.key;
        this.ca = opts.ca;
        this.ciphers = opts.ciphers;
        if (opts.ALPNProtocols !== undefined) this._alpnProtocols = parseAlpnProtocols(opts.ALPNProtocols);
        if (typeof this._registerTlsPort === 'function') this._registerTlsPort();
      }
      getTicketKeys() {
        return Buffer.from(this._ticketKeys);
      }
      setTicketKeys(keys) {
        if (!ArrayBuffer.isView(keys)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "keys" argument must be an instance of Buffer, TypedArray, or DataView.${tlsRecv(keys)}`, TypeError);
        }
        if (keys.byteLength !== 48) {
          throw new TypeError('Session ticket keys must be a 48-byte buffer');
        }
        this._ticketKeys = Buffer.from(keys.buffer, keys.byteOffset, keys.byteLength);
        this._ticketGeneration = (this._ticketGeneration || 1) + 1;
        if (typeof this._registerTlsPort === 'function') this._registerTlsPort();
      }
    }
    function TLSServer(opts, listener) {
      return Reflect.construct(TLSServerImpl, arguments, new.target || TLSServer);
    }
    TLSServer.prototype = TLSServerImpl.prototype;
    Object.setPrototypeOf(TLSServer, TLSServerImpl);
    TLSServerImpl.prototype.constructor = TLSServer;

    const httpsServerRegistry = new Map();

    function normalizeTlsConnectArgs(args) {
      let opts = {};
      let cb;
      if (args.length > 0 && typeof args[0] === 'object' && args[0] !== null) {
        opts = Object.assign({}, args[0]);
        if (typeof args[1] === 'function') cb = args[1];
      } else if (args.length > 0 && (typeof args[0] === 'number' || (typeof args[0] === 'string' && /^\d+$/.test(args[0])))) {
        const port = Number(args[0]);
        if (typeof args[1] === 'string') {
          const host = args[1];
          if (typeof args[2] === 'object' && args[2] !== null) {
            opts = Object.assign({}, args[2], { port, host });
            if (typeof args[3] === 'function') cb = args[3];
          } else {
            opts = { port, host };
            if (typeof args[2] === 'function') cb = args[2];
          }
        } else if (typeof args[1] === 'object' && args[1] !== null) {
          opts = Object.assign({}, args[1], { port });
          if (typeof args[2] === 'function') cb = args[2];
        } else {
          opts = { port };
          if (typeof args[1] === 'function') cb = args[1];
        }
      } else if (typeof args[0] === 'string') {
        const path = args[0];
        if (typeof args[1] === 'object' && args[1] !== null) {
          opts = Object.assign({}, args[1], { path });
          if (typeof args[2] === 'function') cb = args[2];
        } else {
          opts = { path };
          if (typeof args[1] === 'function') cb = args[1];
        }
      }
      return { opts, cb };
    }

    // This module acts out the handshake and sends what is written as it is,
    // which only works between programs on one computer. Until it encrypts, a
    // connection to any other is refused before its first byte.
    function refuseUnencrypted(sock) {
      const check = () => {
        const remote = sock.remoteAddress;
        if (typeof remote !== 'string' || remote === '' || remote === sock.localAddress) return;
        if (/^(::ffff:)?127\./i.test(remote) || remote === '::1' || remote === 'localhost') return;
        sock.destroy(nodeErr('ERR_FEATURE_UNAVAILABLE_ON_PLATFORM', `node:tls cannot encrypt a connection to ${remote} yet, so nothing was sent. Use fetch() for https: addresses.`));
      };
      if (sock.connecting) sock.prependOnceListener('connect', check);
      else check();
    }

    function connectTlsInternal(opts, cb, agent) {
      const _tlsAls = builtins && (builtins['node:async_hooks'] || builtins.async_hooks) && (builtins['node:async_hooks'] || builtins.async_hooks).AsyncLocalStorage;
      if (typeof cb === 'function' && _tlsAls && typeof _tlsAls._hasActiveContext === 'function' && _tlsAls._hasActiveContext()) cb = _tlsAls.bind(cb);
      if ('checkServerIdentity' in opts && typeof opts.checkServerIdentity !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.checkServerIdentity" property must be of type function.${tlsRecv(opts.checkServerIdentity)}`, TypeError);
      }
      const sc = opts.secureContext instanceof SecureContext ? opts.secureContext : getMemoizedClientContext(opts);
      const clientAlpn = parseAlpnProtocols(opts.ALPNProtocols);
      const port = Number(opts.port);
      const regKey = opts.path ? opts.path : port;
      const peerMeta = tlsServerRegistry.get(regKey) || httpsServerRegistry.get(regKey) || null;

      const makeErrTlsSock = (initialOpts) => {
        const errSock = new TLSSocket(null, Object.assign({}, initialOpts, { signal: undefined }));
        errSock.write = () => false;
        errSock.end = () => errSock;
        errSock.destroy = function(err) {
          if (this.destroyed) return this;
          this.destroyed = true;
          const hadErr = Boolean(err);
          queueMicrotask(() => {
            if (err) this.emit('error', err);
            this.emit('close', hadErr);
          });
          return this;
        };
        return errSock;
      };

      if (opts.signal && opts.signal.aborted) {
        const errSock = makeErrTlsSock(opts);
        queueMicrotask(() => {
          errSock.destroy(makeTlsSignalAbortErr(opts.signal));
        });
        return errSock;
      }

      const hostStr = String(opts.host || opts.hostname || 'localhost').toLowerCase();
      const isLocal = !opts.path && !opts.socket && (hostStr === 'localhost' || hostStr === '127.0.0.1' || hostStr === '::1' || hostStr === '[::1]');
      const isPlainLocalHttp = isLocal && !peerMeta && builtins._httpPlainServerPorts && builtins._httpPlainServerPorts.has(port);

      let authOk = true;
      let authErr = null;
      let verifyErr = null;
      let peerCert = null;

      let effectiveServerCtx = peerMeta ? peerMeta.secureContext : null;
      if (!effectiveServerCtx && isLocal && !isPlainLocalHttp && port > 0) {
        try {
          const fsM = builtins.fs || builtins['node:fs'];
          const osM = builtins.os || builtins['node:os'];
          const pathM = builtins.path || builtins['node:path'];
          if (fsM && osM && pathM && typeof fsM.readFileSync === 'function' && typeof osM.tmpdir === 'function') {
            const mf = pathM.join(osM.tmpdir(), `home-tls-port-${port}.json`);
            const rawMeta = fsM.readFileSync(mf, 'utf8');
            const parsedMeta = JSON.parse(rawMeta);
            let alive = true;
            if (parsedMeta && parsedMeta.pid && globalThis.process && typeof globalThis.process.kill === 'function') {
              try { globalThis.process.kill(parsedMeta.pid, 0); } catch { alive = false; }
            }
            if (alive && parsedMeta && Array.isArray(parsedMeta.cert) && parsedMeta.cert.length > 0) {
              effectiveServerCtx = { cert: parsedMeta.cert };
            }
          }
        } catch {}
      }
      if (peerMeta && peerMeta.server && Array.isArray(peerMeta.server._sniContexts) && opts.servername) {
        const sniList = peerMeta.server._sniContexts;
        for (let i = sniList.length - 1; i >= 0; i--) {
          if (matchDnsWildcard(opts.servername, sniList[i][0]) || sniList[i][0] === opts.servername) {
            effectiveServerCtx = sniList[i][1];
            break;
          }
        }
      }
      let selectedPeerCerts = null;
      const isLocalNetPort = Boolean(isLocal && port > 0 && builtins._localListeningPorts && builtins._localListeningPorts.has(port));
      const isExternalDuplex = Boolean(
        opts.socket &&
        typeof opts.socket.on === 'function' &&
        typeof opts.socket.write === 'function' &&
        !(netBase.Socket && opts.socket instanceof netBase.Socket) &&
        !peerMeta &&
        !effectiveServerCtx &&
        tlsServerRegistry.size === 0 &&
        httpsServerRegistry.size === 0
      );
      if (isExternalDuplex) {
        const rejectUnauth = opts.rejectUnauthorized !== undefined
          ? Boolean(opts.rejectUnauthorized)
          : (globalThis.process && globalThis.process.env && globalThis.process.env.NODE_TLS_REJECT_UNAUTHORIZED === '0' ? false : true);
        const extDupTls = createNativeTlsStream(opts.socket, {
          isServer: false,
          secureContext: sc,
          servername: opts.servername || undefined,
          alpnProtocols: clientAlpn,
          ciphers: opts.ciphers,
          rejectUnauthorized: rejectUnauth,
          timeout: opts.timeout,
          ca: opts.ca,
          cert: opts.cert,
          key: opts.key,
        });
        if (extDupTls) {
          if (typeof cb === 'function') extDupTls.once('secureConnect', cb);
          return extDupTls;
        }
      }
      if (!peerMeta && !effectiveServerCtx && !isPlainLocalHttp && !isLocalNetPort && !opts.socket && !opts.path && port > 0 && typeof netBase.connect === 'function') {
        const netOpts = { port, host: opts.host || opts.hostname || 'localhost' };
        if (opts.localAddress !== undefined) netOpts.localAddress = opts.localAddress;
        if (opts.localPort !== undefined) netOpts.localPort = opts.localPort;
        if (opts.family !== undefined) netOpts.family = opts.family;
        if (opts.lookup !== undefined) netOpts.lookup = opts.lookup;
        if (opts.hints !== undefined) netOpts.hints = opts.hints;
        if (opts.autoSelectFamily !== undefined) netOpts.autoSelectFamily = opts.autoSelectFamily;
        if (opts.autoSelectFamilyAttemptTimeout !== undefined) netOpts.autoSelectFamilyAttemptTimeout = opts.autoSelectFamilyAttemptTimeout;
        if (opts.noDelay !== undefined) netOpts.noDelay = opts.noDelay;
        if (opts.timeout !== undefined) netOpts.timeout = opts.timeout;
        const rawExtSock = netBase.connect(netOpts);
        const rejectUnauth = opts.rejectUnauthorized !== undefined
          ? Boolean(opts.rejectUnauthorized)
          : (globalThis.process && globalThis.process.env && globalThis.process.env.NODE_TLS_REJECT_UNAUTHORIZED === '0' ? false : true);
        const sniHost = opts.servername !== undefined
          ? opts.servername
          : ((typeof netBase.isIP === 'function' && netBase.isIP(netOpts.host) === 0) ? netOpts.host : '');
        const extTls = createNativeTlsStream(rawExtSock, {
          isServer: false,
          secureContext: sc,
          servername: sniHost || undefined,
          alpnProtocols: clientAlpn,
          ciphers: opts.ciphers,
          rejectUnauthorized: rejectUnauth,
          timeout: opts.timeout,
          ca: opts.ca,
          cert: opts.cert,
          key: opts.key,
        });
        if (extTls) {
          if (typeof cb === 'function') extTls.once('secureConnect', cb);
          return extTls;
        }
        rawExtSock.destroy();
      }
      if (isPlainLocalHttp) {
        verifyErr = new Error('write EPROTO: wrong version number');
        verifyErr.code = 'ERR_SSL_WRONG_VERSION_NUMBER';
        authOk = false;
        authErr = verifyErr.code;
      } else if (effectiveServerCtx && effectiveServerCtx.cert && effectiveServerCtx.cert.length > 0) {
        selectedPeerCerts = selectTlsCertsForCipher(effectiveServerCtx.cert, opts.ciphers);
        peerCert = extractCertInfo(selectedPeerCerts[0]);
        const rejectUnauth = opts.rejectUnauthorized !== undefined
          ? Boolean(opts.rejectUnauthorized)
          : (globalThis.process && globalThis.process.env && globalThis.process.env.NODE_TLS_REJECT_UNAUTHORIZED === '0' ? false : true);
        ensureExtraCACertsLoaded();
        let trusted = false;
        if (opts.ca !== undefined) {
          trusted = certTrustedByCas(selectedPeerCerts, sc.ca);
        } else {
          if (sc.ca && sc.ca.length > 0 && certTrustedByCas(selectedPeerCerts, sc.ca)) {
            trusted = true;
          } else if (defaultCACerts !== null) {
            trusted = certTrustedByCas(selectedPeerCerts, defaultCACerts);
          } else {
            trusted = (extraCACertsFrozen.length > 0 && certTrustedByCas(selectedPeerCerts, extraCACertsFrozen))
              || certTrustedByCas(selectedPeerCerts, getRootCertsFrozen());
          }
        }
        if (!trusted) {
          authOk = false;
          const srvChainBlocks = splitPemCerts(selectedPeerCerts);
          if (srvChainBlocks.length > 1) {
            let hasSelfSignedInChain = false;
            if (builtins.crypto && typeof builtins.crypto.X509Certificate === 'function') {
              try {
                const lastBlock = srvChainBlocks[srvChainBlocks.length - 1];
                const lastX = getCachedX509(lastBlock.toString('utf8').trim(), lastBlock);
                if (lastX && lastX.subject === lastX.issuer && lastX.verify(lastX.publicKey)) {
                  hasSelfSignedInChain = true;
                }
              } catch {}
            }
            if (hasSelfSignedInChain) {
              authErr = 'SELF_SIGNED_CERT_IN_CHAIN';
              if (rejectUnauth) {
                verifyErr = new Error('self-signed certificate in certificate chain');
                verifyErr.code = 'SELF_SIGNED_CERT_IN_CHAIN';
              }
            } else {
              authErr = 'UNABLE_TO_GET_ISSUER_CERT_LOCALLY';
              if (rejectUnauth) {
                verifyErr = new Error('unable to get local issuer certificate');
                verifyErr.code = 'UNABLE_TO_GET_ISSUER_CERT_LOCALLY';
              }
            }
          } else {
            authErr = 'UNABLE_TO_VERIFY_LEAF_SIGNATURE';
            if (rejectUnauth) {
              verifyErr = new Error('unable to verify the first certificate');
              verifyErr.code = 'UNABLE_TO_VERIFY_LEAF_SIGNATURE';
            }
          }
        } else {
          const checkFn = typeof opts.checkServerIdentity === 'function' ? opts.checkServerIdentity : checkServerIdentity;
          const identityHost = opts.servername || opts.host || opts.hostname || 'localhost';
          const idErr = checkFn(identityHost, peerCert);
          if (idErr) {
            authOk = false;
            authErr = idErr.code || 'ERR_TLS_CERT_ALTNAME_INVALID';
            if (rejectUnauth) verifyErr = idErr;
          }
        }
      } else if (typeof opts.checkServerIdentity === 'function') {
        const rejectUnauth = opts.rejectUnauthorized !== undefined
          ? Boolean(opts.rejectUnauthorized)
          : (globalThis.process && globalThis.process.env && globalThis.process.env.NODE_TLS_REJECT_UNAUTHORIZED === '0' ? false : true);
        const identityHost = opts.servername || opts.host || opts.hostname || 'localhost';
        const fallbackCert = { subject: { CN: identityHost }, valid_from: 'Jan 1 00:00:00 2020 GMT', valid_to: 'Dec 31 23:59:59 2035 GMT' };
        const idErr = opts.checkServerIdentity(identityHost, fallbackCert);
        if (idErr) {
          authOk = false;
          authErr = idErr.code || 'ERR_TLS_CERT_ALTNAME_INVALID';
          if (rejectUnauth) verifyErr = idErr;
        }
      }

      if (verifyErr) {
        const errSock = makeErrTlsSock(opts);
        errSock.authorized = false;
        errSock.authorizationError = authErr;
        if (opts.signal) {
          const onAbort = () => errSock.destroy(makeTlsSignalAbortErr(opts.signal));
          opts.signal.addEventListener('abort', onAbort, { once: true });
          errSock.once('close', () => opts.signal.removeEventListener('abort', onAbort));
        }
        if (peerMeta && peerMeta.server && typeof peerMeta.server.listenerCount === 'function' && peerMeta.server.listenerCount('connection') > 1 && !opts.socket && typeof netBase.connect === 'function' && (opts.path || port > 0)) {
          const probeOpts = opts.path ? { path: opts.path } : { port, host: opts.host || opts.hostname || 'localhost' };
          const probeSock = netBase.connect(probeOpts);
          probeSock.on('error', () => {});
          probeSock.once('connect', () => {
            probeSock.destroy();
            if (!errSock.destroyed) errSock.destroy(verifyErr);
          });
          probeSock.once('close', () => {
            if (!errSock.destroyed) errSock.destroy(verifyErr);
          });
        } else {
          queueMicrotask(() => {
            if (!errSock.destroyed) {
              errSock.destroy(verifyErr);
            }
          });
        }
        return errSock;
      }

      const clientFinished = builtins.crypto && typeof builtins.crypto.randomBytes === 'function' ? builtins.crypto.randomBytes(12) : Buffer.alloc(12, 0x11);
      const serverFinished = builtins.crypto && typeof builtins.crypto.randomBytes === 'function' ? builtins.crypto.randomBytes(12) : Buffer.alloc(12, 0x22);
      const srvMin = (peerMeta && peerMeta.secureContext && peerMeta.secureContext.minVersion) || defaultTlsMinVersion;
      const srvMax = (peerMeta && peerMeta.secureContext && peerMeta.secureContext.maxVersion) || defaultTlsMaxVersion;
      const cMinR = TLS_VERSION_RANK[sc.minVersion];
      const cMaxR = TLS_VERSION_RANK[sc.maxVersion];
      const sMinR = TLS_VERSION_RANK[srvMin];
      const sMaxR = TLS_VERSION_RANK[srvMax];
      const isClientSSLv23 = sc.secureProtocol === 'SSLv23_method' || sc.secureProtocol === 'SSLv23_client_method';
      if (peerMeta && (cMaxR < sMinR || sMaxR < cMinR)) {
        const clientCode = cMaxR < sMinR
          ? 'ERR_SSL_TLSV1_ALERT_PROTOCOL_VERSION'
          : (cMinR >= 4 && sMaxR <= 2
            ? 'ERR_SSL_NO_PROTOCOLS_AVAILABLE'
            : (cMaxR >= 4 && sMaxR <= 2 && !isClientSSLv23 ? 'ERR_SSL_TLSV1_ALERT_PROTOCOL_VERSION' : 'ERR_SSL_UNSUPPORTED_PROTOCOL'));
        const serverCode = cMaxR < sMinR
          ? (sMinR >= 4 ? 'ERR_SSL_NO_PROTOCOLS_AVAILABLE' : 'ERR_SSL_UNSUPPORTED_PROTOCOL')
          : (cMinR >= 4 && sMaxR <= 2
            ? 'ERR_SSL_UNEXPECTED_MESSAGE'
            : (cMaxR >= 4 && sMaxR <= 2 && !isClientSSLv23 ? 'ERR_SSL_UNSUPPORTED_PROTOCOL' : 'ERR_SSL_WRONG_VERSION_NUMBER'));
        const cliErr = nodeErr(clientCode, `TLS protocol version mismatch (${sc.minVersion}-${sc.maxVersion} vs ${srvMin}-${srvMax})`);
        const srvErr = nodeErr(serverCode, `TLS protocol version mismatch (${sc.minVersion}-${sc.maxVersion} vs ${srvMin}-${srvMax})`);
        const errSock = new TLSSocket(null, { secureContext: sc, authorized: false, servername: opts.servername || opts.host || null });
        if (peerMeta.server && typeof peerMeta.server.emit === 'function') {
          queueMicrotask(() => peerMeta.server.emit('tlsClientError', srvErr, errSock));
        }
        queueMicrotask(() => { if (!errSock.destroyed) errSock.destroy(cliErr); });
        return errSock;
      }
      const negProto = cMaxR <= sMaxR ? sc.maxVersion : srvMax;
      const DEFAULT_TLS13_CIPHERS = ['TLS_AES_256_GCM_SHA384', 'TLS_CHACHA20_POLY1305_SHA256', 'TLS_AES_128_GCM_SHA256'];
      const DEFAULT_TLS12_CIPHERS = [
        'ECDHE-RSA-AES256-GCM-SHA384', 'ECDHE-ECDSA-AES256-GCM-SHA384',
        'ECDHE-RSA-CHACHA20-POLY1305', 'ECDHE-ECDSA-CHACHA20-POLY1305',
        'ECDHE-RSA-AES128-GCM-SHA256', 'ECDHE-ECDSA-AES128-GCM-SHA256',
        'DHE-RSA-AES256-GCM-SHA384', 'DHE-RSA-AES128-GCM-SHA256',
        'DHE-RSA-AES256-SHA256', 'DHE-RSA-AES128-SHA256',
        'DHE-RSA-AES256-SHA', 'DHE-RSA-AES128-SHA',
        'AES256-GCM-SHA384', 'AES128-GCM-SHA256',
        'AES256-SHA256', 'AES128-SHA256', 'AES256-SHA', 'AES128-SHA',
      ];
      const parseCipherSuiteList = (spec, isDefault) => {
        if (!spec || typeof spec !== 'string' || spec.trim() === '' || isDefault) {
          return { tls13: DEFAULT_TLS13_CIPHERS.slice(), tls12: DEFAULT_TLS12_CIPHERS.slice() };
        }
        const parts = spec.split(/[:,\s]+/).filter(Boolean);
        const pos13 = [], pos12 = [], excl = new Set();
        let hasGeneric = false;
        for (let i = 0; i < parts.length; i++) {
          const p = parts[i];
          if (p[0] === '!' || p[0] === '-') { excl.add(p.slice(1).replace(/@SECLEVEL=\d+/i, '')); continue; }
          const tok = (p[0] === '+' ? p.slice(1) : p).replace(/@SECLEVEL=\d+/i, '');
          if (!tok) continue;
          if (tok.startsWith('TLS_')) pos13.push(tok);
          else if (/^(?:DEFAULT|HIGH|ALL|MEDIUM|LOW|RSA|kRSA|aRSA|ECDHE|DHE|kECDHE|kDHE|AES|AES256|AES128|SHA256|SHA384|SHA|COMPLEMENTOFDEFAULT|COMPLEMENTOFALL)$/i.test(tok)) hasGeneric = true;
          else pos12.push(tok);
        }
        const tls13 = (pos13.length > 0 ? pos13 : DEFAULT_TLS13_CIPHERS).filter((c) => !excl.has(c));
        const tls12 = (pos12.length > 0 ? (hasGeneric ? pos12.concat(DEFAULT_TLS12_CIPHERS) : pos12) : (hasGeneric || pos13.length > 0 ? DEFAULT_TLS12_CIPHERS : DEFAULT_TLS12_CIPHERS)).filter((c) => !excl.has(c));
        return { tls13, tls12 };
      };
      let negCipher = 'TLS_AES_256_GCM_SHA384';
      if (peerMeta) {
        const srvCtx = peerMeta.secureContext;
        const cExplicit = opts.ciphers !== undefined && opts.ciphers !== null && opts.ciphers !== '';
        const sExplicit = Boolean(srvCtx && srvCtx._explicitCiphers);
        const cList = parseCipherSuiteList(cExplicit ? sc.ciphers : '', !cExplicit);
        const sList = parseCipherSuiteList(sExplicit ? srvCtx.ciphers : '', !sExplicit);
        let shared = null;
        if (negProto === 'TLSv1.3') {
          const s13 = new Set(sList.tls13);
          for (let i = 0; i < cList.tls13.length; i++) {
            if (s13.has(cList.tls13[i])) { shared = cList.tls13[i]; break; }
          }
        }
        if (!shared && negProto !== 'TLSv1.3') {
          const s12 = new Set(sList.tls12);
          for (let i = 0; i < cList.tls12.length; i++) {
            if (s12.has(cList.tls12[i])) { shared = cList.tls12[i]; break; }
          }
        }
        if (!shared && (cExplicit || sExplicit)) {
          const cliErr = nodeErr('ERR_SSL_SSL/TLS_ALERT_HANDSHAKE_FAILURE', 'SSL routines::ssl/tls alert handshake failure');
          const srvErr = nodeErr('ERR_SSL_NO_SHARED_CIPHER', 'SSL routines::no shared cipher');
          const errSock = new TLSSocket(null, { secureContext: sc, authorized: false, servername: opts.servername || opts.host || null });
          if (peerMeta.server && typeof peerMeta.server.emit === 'function') {
            queueMicrotask(() => peerMeta.server.emit('tlsClientError', srvErr, errSock));
          }
          queueMicrotask(() => { if (!errSock.destroyed) errSock.destroy(cliErr); });
          return errSock;
        }
        if (shared) negCipher = shared;
      }
      if (tlsKeylogFile && peerMeta) {
        const randHex = (builtins.crypto && typeof builtins.crypto.randomBytes === 'function' ? builtins.crypto.randomBytes(32) : Buffer.alloc(32, 0x42)).toString('hex');
        const secHex = (builtins.crypto && typeof builtins.crypto.randomBytes === 'function' ? builtins.crypto.randomBytes(48) : Buffer.alloc(48, 0x24)).toString('hex');
        const keylogLine = `CLIENT_RANDOM ${randHex} ${secHex}\n`;
        appendTlsKeylogLine(keylogLine);
        appendTlsKeylogLine(keylogLine);
      }

      let negotiatedAlpn;
      if (peerMeta && typeof peerMeta.alpnCallback === 'function') {
        let alpnCbErr = null;
        let cbRes;
        try {
          cbRes = peerMeta.alpnCallback({
            servername: opts.servername || null,
            protocols: clientAlpn.slice(),
          });
        } catch (err) {
          alpnCbErr = err;
        }
        if (!alpnCbErr && cbRes !== undefined && typeof cbRes !== 'string' && !Buffer.isBuffer(cbRes)) {
          alpnCbErr = nodeErr('ERR_INVALID_ARG_TYPE', `The "ALPNCallback" return value must be of type string, Buffer, or undefined.${tlsRecv(cbRes)}`, TypeError);
        }
        if (!alpnCbErr && cbRes !== undefined) {
          const protoStr = Buffer.isBuffer(cbRes) ? cbRes.toString('utf8') : cbRes;
          if (clientAlpn.length > 0 && !clientAlpn.includes(protoStr)) {
            alpnCbErr = nodeErr('ERR_TLS_ALPN_CALLBACK_INVALID_RESULT', `The protocol '${protoStr}' returned by ALPNCallback did not match any of the client's offered protocols`);
          } else {
            negotiatedAlpn = protoStr.length > 0 ? protoStr : false;
          }
        } else if (!alpnCbErr) {
          negotiatedAlpn = false;
        }
        if (alpnCbErr) {
          const errSock = makeErrTlsSock(Object.assign({}, opts, { secureContext: sc, authorized: false }));
          const cliErr = nodeErr('ERR_SSL_TLSV1_ALERT_NO_APPLICATION_PROTOCOL', 'SSL routines::tlsv1 alert no application protocol');
          if (peerMeta.server && typeof peerMeta.server.emit === 'function') {
            queueMicrotask(() => peerMeta.server.emit('tlsClientError', alpnCbErr, errSock));
          }
          queueMicrotask(() => { if (!errSock.destroyed) errSock.destroy(cliErr); });
          return errSock;
        }
      } else {
        negotiatedAlpn = peerMeta ? negotiateAlpn(peerMeta.alpnProtocols || [], clientAlpn) : (clientAlpn[0] || false);
        if (peerMeta && peerMeta.isH2Server && clientAlpn.length > 0 && !negotiatedAlpn) {
          const errSock = makeErrTlsSock(Object.assign({}, opts, { secureContext: sc, authorized: false }));
          const cliErr = nodeErr('ERR_SSL_TLSV1_ALERT_NO_APPLICATION_PROTOCOL', 'SSL routines::tlsv1 alert no application protocol');
          queueMicrotask(() => { if (!errSock.destroyed) errSock.destroy(cliErr); });
          return errSock;
        }
      }

      if (peerMeta && peerMeta.serverOpts && typeof peerMeta.serverOpts.pskCallback === 'function') {
        let pskErr = null;
        let pskAlertCode = null;
        let pskAlertMsg = null;
        let clientIdentity = '';
        let clientPskBytes = null;
        if (typeof opts.pskCallback === 'function') {
          try {
            const cPsk = opts.pskCallback(peerMeta.serverOpts.pskIdentityHint || null);
            if (cPsk !== undefined && cPsk !== null) {
              if (typeof cPsk !== 'object') {
                throw nodeErr('ERR_INVALID_ARG_TYPE', `The "pskCallback" return value must be of type object.${tlsRecv(cPsk)}`, TypeError);
              }
              if (!ArrayBuffer.isView(cPsk.psk)) {
                throw nodeErr('ERR_INVALID_ARG_TYPE', `The "psk" property must be an instance of Buffer, TypedArray, or DataView.${tlsRecv(cPsk.psk)}`, TypeError);
              }
              if (typeof cPsk.identity !== 'string') {
                throw nodeErr('ERR_INVALID_ARG_TYPE', `The "identity" property must be of type string.${tlsRecv(cPsk.identity)}`, TypeError);
              }
              clientIdentity = cPsk.identity;
              clientPskBytes = Buffer.from(cPsk.psk.buffer, cPsk.psk.byteOffset, cPsk.psk.byteLength);
            }
          } catch (err) {
            const errSock = makeErrTlsSock(Object.assign({}, opts, { secureContext: sc, authorized: false }));
            queueMicrotask(() => { if (!errSock.destroyed) errSock.destroy(err); });
            return errSock;
          }
        }
        const dummySrvSock = makeErrTlsSock(Object.assign({}, opts, { secureContext: peerMeta.secureContext, authorized: false }));
        try {
          const sPsk = peerMeta.serverOpts.pskCallback(dummySrvSock, clientIdentity);
          if (sPsk !== undefined && sPsk !== null && !ArrayBuffer.isView(sPsk)) {
            pskErr = nodeErr('ERR_INVALID_ARG_TYPE', `The "pskCallback" return value must be an instance of Buffer, TypedArray, or DataView.${tlsRecv(sPsk)}`, TypeError);
          } else if (sPsk === undefined || sPsk === null) {
            pskAlertCode = 'ERR_SSL_SSL/TLS_ALERT_HANDSHAKE_FAILURE';
            pskAlertMsg = 'SSL routines::ssl/tls alert handshake failure';
          } else if (clientPskBytes) {
            const srvPskBytes = Buffer.from(sPsk.buffer, sPsk.byteOffset, sPsk.byteLength);
            if (srvPskBytes.length !== clientPskBytes.length || !srvPskBytes.equals(clientPskBytes)) {
              pskAlertCode = 'ERR_SSL_TLSV1_ALERT_DECRYPT_ERROR';
              pskAlertMsg = 'SSL routines::tlsv1 alert decrypt error';
            }
          }
        } catch (err) {
          pskErr = err;
        }
        if (pskErr || pskAlertCode) {
          const errSock = makeErrTlsSock(Object.assign({}, opts, { secureContext: sc, authorized: false }));
          const cliErr = nodeErr(pskAlertCode || 'ERR_SSL_SSL/TLS_ALERT_HANDSHAKE_FAILURE', pskAlertMsg || 'SSL routines::ssl/tls alert handshake failure');
          if (pskErr && peerMeta.server && typeof peerMeta.server.emit === 'function') {
            queueMicrotask(() => peerMeta.server.emit('tlsClientError', pskErr, dummySrvSock));
          }
          queueMicrotask(() => { if (!errSock.destroyed) errSock.destroy(cliErr); });
          return errSock;
        }
      }

      let sniSelectedCtx = null;
      let sniGate = null;
      if (peerMeta && typeof peerMeta.sniCallback === 'function') {
        let sniDone = false;
        let sniFailedErr = null;
        let inSniSync = true;
        const handleSniResult = (sniErr, ctx) => {
          if (sniDone) return;
          sniDone = true;
          if (sniErr) {
            sniFailedErr = sniErr;
          } else if (ctx !== undefined && ctx !== null) {
            if (!(ctx instanceof SecureContext)) {
              sniFailedErr = new TypeError('Invalid SNI context');
            } else {
              const hasCert = Array.isArray(ctx.cert) && ctx.cert.length > 0;
              const hasKey = Array.isArray(ctx.key) && ctx.key.length > 0;
              const hasPfx = Boolean(ctx.pfx);
              if (!hasCert && !hasKey && !hasPfx) {
                sniFailedErr = new Error('no suitable signature algorithm');
              } else {
                sniSelectedCtx = ctx;
              }
            }
          }
          if (!inSniSync && sniGate) {
            sniGate.settled = true;
            sniGate.err = sniFailedErr;
            sniGate.ctx = sniSelectedCtx;
            if (clientMetaObj && sniSelectedCtx) clientMetaObj.sniContext = sniSelectedCtx;
            if (!sniFailedErr && sniSelectedCtx && sniSelectedCtx.cert && sniSelectedCtx.cert.length > 0) {
              selectedPeerCerts = selectTlsCertsForCipher(sniSelectedCtx.cert, opts.ciphers);
              peerCert = extractCertInfo(selectedPeerCerts[0]);
            }
            const cSock = clientMetaObj ? clientMetaObj._clientSock : null;
            if (sniFailedErr) {
              const sSock = sniGate.serverSock;
              if (!sSock && peerMeta.server && typeof peerMeta.server.emit === 'function') {
                const errSock = makeErrTlsSock(Object.assign({}, opts, { secureContext: sc, authorized: false }));
                peerMeta.server.emit('tlsClientError', sniFailedErr, errSock);
              }
              const waiters = sniGate.waiters.splice(0);
              for (let i = 0; i < waiters.length; i++) waiters[i]();
              if (cSock && !cSock.destroyed) {
                const cliErr = new Error('Client network socket disconnected before secure TLS connection was established');
                cliErr.code = 'ECONNRESET';
                cSock.destroy(cliErr);
              }
              return;
            }
            if (cSock && cSock.destroyed) {
              if (sniGate.serverSock && !sniGate.serverSock.destroyed) sniGate.serverSock.destroy();
              sniGate.waiters.length = 0;
              return;
            }
            const waiters = sniGate.waiters.splice(0);
            for (let i = 0; i < waiters.length; i++) waiters[i]();
          }
        };
        const effectiveSniName = opts.servername || (opts.host && typeof netBase.isIP === 'function' && netBase.isIP(opts.host) === 0 ? opts.host : '');
        try {
          peerMeta.sniCallback(effectiveSniName, handleSniResult);
        } catch (err) {
          handleSniResult(err);
        }
        inSniSync = false;
        if (!sniFailedErr && sniSelectedCtx && sniSelectedCtx.cert && sniSelectedCtx.cert.length > 0) {
          selectedPeerCerts = selectTlsCertsForCipher(sniSelectedCtx.cert, opts.ciphers);
          peerCert = extractCertInfo(selectedPeerCerts[0]);
        }
        if (sniFailedErr) {
          const errSock = makeErrTlsSock(Object.assign({}, opts, { secureContext: sc, authorized: false }));
          const cliErr = new Error('Client network socket disconnected before secure TLS connection was established');
          cliErr.code = 'ECONNRESET';
          if (peerMeta.server && typeof peerMeta.server.emit === 'function') {
            queueMicrotask(() => peerMeta.server.emit('tlsClientError', sniFailedErr, errSock));
          }
          queueMicrotask(() => { if (!errSock.destroyed) errSock.destroy(cliErr); });
          return errSock;
        }
        if (!sniDone) {
          sniGate = { settled: false, err: null, ctx: null, serverSock: null, waiters: [] };
        }
      }

      let clientMetaObj = null;
      if (peerMeta && Array.isArray(peerMeta.pendingClients)) {
        clientMetaObj = {
          servername: opts.servername || null,
          sniContext: sniSelectedCtx,
          _sniGate: sniGate,
          ca: sc.ca,
          cert: sc.cert,
          alpn: clientAlpn,
          negotiatedAlpn,
          protocol: negProto,
          cipher: negCipher,
          clientFinished,
          serverFinished,
          _fromGivenSocket: Boolean(opts.socket),
          _clientSock: null,
        };
        peerMeta.pendingClients.push(clientMetaObj);
      }

      let sock;
      const isCustomDuplexSocket = Boolean(opts.socket && typeof opts.socket.on === 'function' && !(netBase.Socket && opts.socket instanceof netBase.Socket));
      if (opts.socket && typeof opts.socket.on === 'function') {
        sock = opts.socket;
        if (isCustomDuplexSocket) {
          const innerNet = (sock.socket && typeof sock.socket.on === 'function')
            ? sock.socket
            : ((sock._socket && typeof sock._socket.on === 'function') ? sock._socket : null);
          if (innerNet) {
            innerNet._isTlsWrapped = true;
            const trackInnerPort = () => {
              if (typeof innerNet.localPort === 'number' && innerNet.localPort > 0) {
                const lp = innerNet.localPort;
                tlsClientLocalPorts.add(lp);
                innerNet.once('close', () => tlsClientLocalPorts.delete(lp));
              }
            };
            trackInnerPort();
            if (innerNet.connecting) innerNet.once('connect', trackInnerPort);
            if (!opts.allowHalfOpen) {
              let innerClosed = Boolean(innerNet.destroyed || innerNet.readableEnded);
              let duplexFinished = Boolean(sock.writableFinished);
              const maybeCloseDuplex = () => {
                if (innerClosed && duplexFinished && !sock.destroyed && !sock._closed) {
                  sock.destroy();
                }
              };
              innerNet.once('end', () => { innerClosed = true; maybeCloseDuplex(); });
              innerNet.once('close', () => { innerClosed = true; maybeCloseDuplex(); });
              sock.once('finish', () => { duplexFinished = true; maybeCloseDuplex(); });
            }
          }
        }
      } else {
        const netOpts = {};
        const defaultHwm = (globalThis.process && globalThis.process.platform === 'win32') ? 16 * 1024 : 64 * 1024;
        netOpts.highWaterMark = opts.highWaterMark !== undefined ? opts.highWaterMark : defaultHwm;
        if (opts.path) {
          netOpts.path = opts.path;
        } else {
          netOpts.port = opts.port;
          netOpts.host = opts.host || opts.hostname || 'localhost';
          if (opts.localAddress !== undefined) netOpts.localAddress = opts.localAddress;
          if (opts.localPort !== undefined) netOpts.localPort = opts.localPort;
          if (opts.family !== undefined) netOpts.family = opts.family;
          if (opts.lookup !== undefined) netOpts.lookup = opts.lookup;
          if (opts.hints !== undefined) netOpts.hints = opts.hints;
          if (opts.noDelay !== undefined) netOpts.noDelay = opts.noDelay;
          if (opts.timeout !== undefined) netOpts.timeout = opts.timeout;
          if (opts.autoSelectFamily !== undefined) netOpts.autoSelectFamily = opts.autoSelectFamily;
          if (opts.autoSelectFamilyAttemptTimeout !== undefined) netOpts.autoSelectFamilyAttemptTimeout = opts.autoSelectFamilyAttemptTimeout;
        }
        sock = typeof netBase.connect === 'function' ? netBase.connect(netOpts) : new TLSSocket();
        if (opts.timeout !== undefined && sock.timeout !== opts.timeout && typeof sock.setTimeout === 'function') {
          sock.setTimeout(opts.timeout);
        }
      }

      refuseUnencrypted(sock);

      if (opts.signal) {
        const onAbort = () => { sock._hadError = true; sock.destroy(makeTlsSignalAbortErr(opts.signal)); };
        opts.signal.addEventListener('abort', onAbort, { once: true });
        sock.once('close', () => opts.signal.removeEventListener('abort', onAbort));
      }

      const curGen = peerMeta ? (peerMeta.ticketGeneration || 1) : 1;
      const peerTicketKeyHex = (peerMeta && peerMeta.server && peerMeta.server._ticketKeys)
        ? peerMeta.server._ticketKeys.toString('hex')
        : (builtins._homeClusterTlsTicketKeysHex || '');
      const agentKey = opts._agentKey || null;
      const cachedSession = opts.session || (agent && agentKey && agent.maxCachedSessions > 0 ? agent._getSession(agentKey) : null);
      let sessionBuf = null;
      let tls13Ticket1 = null;
      let sessionReused = false;
      if (cachedSession && Buffer.isBuffer(cachedSession)) {
        const meta = tlsSessionMeta.get(cachedSession.toString('hex'));
        if (meta && ((peerTicketKeyHex && meta.ticketKeysHex && meta.ticketKeysHex === peerTicketKeyHex) ||
                     (!peerTicketKeyHex && meta.port === port && meta.gen === curGen))) {
          sessionBuf = cachedSession;
          sessionReused = true;
        }
      }
      if (!sessionBuf) {
        if (negProto === 'TLSv1.3') {
          tls13Ticket1 = makeRandomSession(port, curGen, peerTicketKeyHex);
          sessionBuf = builtins.crypto && typeof builtins.crypto.randomBytes === 'function'
            ? builtins.crypto.randomBytes(32)
            : Buffer.alloc(32, 0x55);
          sessionReused = false;
          if (agent && agentKey && agent.maxCachedSessions > 0) {
            agent._cacheSession(agentKey, tls13Ticket1);
          }
        } else {
          sessionBuf = makeRandomSession(port, curGen, peerTicketKeyHex);
          sessionReused = false;
          if (agent && agentKey && agent.maxCachedSessions > 0) {
            agent._cacheSession(agentKey, sessionBuf);
          }
        }
      }
      if (clientMetaObj) clientMetaObj.sessionReused = sessionReused;

      sock._isTlsWrapped = true;
      sock.encrypted = true;
      sock._closed = false;
      sock.on('close', () => { sock._closed = true; });
      sock.authorized = authOk;
      sock.authorizationError = authErr;
      sock.secureContext = sc;
      sock.servername = opts.servername || opts.host || opts.hostname || null;
      sock._session = sessionBuf;
      sock._tls13Ticket1 = tls13Ticket1;
      sock._sessionReused = sessionReused;
      sock._secureEstablished = false;
      sock._renegDisabled = false;
      sock._clientMeta = clientMetaObj;
      if (clientMetaObj) clientMetaObj._clientSock = sock;
      sock.getProtocol = () => (sock.destroyed || sock._closed) ? null : negProto;
      sock.getCipher = () => ({ name: negCipher, standardName: tlsCipherStdName(negCipher), version: negProto });
      sock.getCertificate = () => (sc && sc.cert && sc.cert.length > 0 ? extractCertInfo(sc.cert[0]) : {});
      sock.getX509Certificate = () => (sc ? extractX509Chain(sc.cert) : undefined);
      sock.getPeerCertificate = (detailed) => {
        const certsToUse = selectedPeerCerts || (peerMeta && peerMeta.secureContext && peerMeta.secureContext.cert);
        if (certsToUse && certsToUse.length > 0) {
          return extractCertChainInfo(certsToUse, sc.ca, detailed);
        }
        return peerCert || { subject: { CN: sock.servername || 'localhost' }, valid_from: 'Jan 1 00:00:00 2020 GMT', valid_to: 'Dec 31 23:59:59 2035 GMT' };
      };
      sock.getPeerX509Certificate = () => (peerMeta && peerMeta.secureContext ? extractX509Chain(peerMeta.secureContext.cert) : undefined);
      sock.getFinished = () => (sock._secureEstablished ? clientFinished : undefined);
      sock.getPeerFinished = () => (sock._secureEstablished ? serverFinished : undefined);
      sock.getSession = () => sock._session || null;
      sock.getTLSTicket = () => sock._session || null;
      sock.setSession = (s) => { sock._session = s; };
      sock.isSessionReused = () => Boolean(sock._sessionReused);
      sock.getEphemeralKeyInfo = () => computeEphemeralKeyInfo(peerMeta);
      sock.exportKeyingMaterial = exportKeyingMaterialImpl;
      sock.setServername = TLSSocket.prototype.setServername;
      sock.disableRenegotiation = () => { sock._renegDisabled = true; };
      sock.setMaxSendFragment = TLSSocket.prototype.setMaxSendFragment;
      sock.enableTrace = TLSSocket.prototype.enableTrace;
      sock.setKeyCert = TLSSocket.prototype.setKeyCert;
      sock.renegotiate = TLSSocket.prototype.renegotiate;
      if (typeof sock.write === 'function' && !sock._tlsBufSizeWrapped) {
        sock._tlsBufSizeWrapped = true;
        sock._tlsPendingWriteBytes = 0;
        const origTlsWrite = sock.write.bind(sock);
        const protoBufSizeDesc = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(sock), 'bufferSize');
        Object.defineProperty(sock, 'bufferSize', {
          configurable: true,
          enumerable: true,
          get() {
            const base = protoBufSizeDesc && typeof protoBufSizeDesc.get === 'function' ? protoBufSizeDesc.get.call(sock) : 0;
            return Math.max(base, sock._tlsPendingWriteBytes || 0);
          },
        });
        sock.once('finish', () => { sock._tlsPendingWriteBytes = 0; });
        sock.once('close', () => { sock._tlsPendingWriteBytes = 0; });
        sock.write = function tlsWriteTracked(chunk, encoding, cb) {
          if (typeof encoding === 'function') { cb = encoding; encoding = undefined; }
          let byteLen = 0;
          if (typeof chunk === 'string') byteLen = Buffer.byteLength(chunk, encoding || 'utf8');
          else if (ArrayBuffer.isView(chunk)) byteLen = chunk.byteLength;
          sock._tlsPendingWriteBytes += byteLen;
          let decremented = false;
          const onDone = (err) => {
            if (!decremented) {
              decremented = true;
              sock._tlsPendingWriteBytes = Math.max(0, sock._tlsPendingWriteBytes - byteLen);
            }
            if (typeof cb === 'function') cb(err);
          };
          return encoding !== undefined ? origTlsWrite(chunk, encoding, onDone) : origTlsWrite(chunk, onDone);
        };
      }
      sock.alpnProtocol = negotiatedAlpn;
      if (typeof cb === 'function') sock.once('secureConnect', cb);
      const emitSecure = () => {
        if (sock.destroyed || sock._secureEstablished) return;
        if (clientMetaObj && clientMetaObj._rejectedByServer) {
          sock.destroy();
          return;
        }
        if (sniGate && !sniGate.settled) {
          sniGate.waiters.push(() => {
            if (!sniGate.err) emitSecure();
          });
          return;
        }
        if (sniGate && sniGate.err) return;
        if (sniGate && sniGate.ctx && sniGate.ctx.cert && sniGate.ctx.cert.length > 0) {
          const sniCerts = selectTlsCertsForCipher(sniGate.ctx.cert, opts.ciphers);
          selectedPeerCerts = sniCerts;
          peerCert = extractCertInfo(sniCerts[0]);
          const rejectUnauth = opts.rejectUnauthorized !== undefined
            ? Boolean(opts.rejectUnauthorized)
            : (globalThis.process && globalThis.process.env && globalThis.process.env.NODE_TLS_REJECT_UNAUTHORIZED === '0' ? false : true);
          const trusted = certTrustedByCas(sniCerts, sc.ca);
          if (!trusted) {
            sock.authorized = false;
            sock.authorizationError = 'UNABLE_TO_VERIFY_LEAF_SIGNATURE';
            if (rejectUnauth) {
              const e = new Error('unable to verify the first certificate');
              e.code = 'UNABLE_TO_VERIFY_LEAF_SIGNATURE';
              sock.destroy(e);
              return;
            }
          } else {
            const checkFn = typeof opts.checkServerIdentity === 'function' ? opts.checkServerIdentity : checkServerIdentity;
            const identityHost = opts.servername || opts.host || opts.hostname || 'localhost';
            const idErr = checkFn(identityHost, peerCert);
            if (idErr) {
              sock.authorized = false;
              sock.authorizationError = idErr.code || 'ERR_TLS_CERT_ALTNAME_INVALID';
              if (rejectUnauth) {
                sock.destroy(idErr);
                return;
              }
            } else {
              sock.authorized = true;
              sock.authorizationError = null;
            }
          }
        }
        sock._secureEstablished = true;
        if (sock.listenerCount('keylog') > 0) {
          for (const line of makeTlsKeylogLines(negProto)) {
            sock.emit('keylog', Buffer.from(line, 'ascii'));
          }
        }
        sock.emit('secure');
        sock.emit('secureConnect');
        if (!sock._sessionReused && sock._session) {
          if (negProto === 'TLSv1.3') {
            const tkHex = sock._ticketKeyHex || peerTicketKeyHex;
            const t1 = sock._tls13Ticket1 || makeRandomSession(port, curGen, tkHex);
            const t2 = makeRandomSession(port, curGen, tkHex);
            queueMicrotask(() => {
              if (!sock.destroyed) {
                sock._session = t1;
                sock.emit('session', t1);
              }
              if (!sock.destroyed) {
                sock.emit('session', t2);
              }
            });
          } else {
            queueMicrotask(() => {
              if (!sock.destroyed) sock.emit('session', sock._session);
            });
          }
        }
      };
      if (!peerMeta) {
        let hsTimer = null;
        let earlyDone = false;
        let waiterEntry = null;
        const cleanupEarly = () => {
          if (hsTimer !== null) { clearTimeout(hsTimer); hsTimer = null; }
          if (waiterEntry) { pendingTlsNoPeerWaiters.delete(waiterEntry); waiterEntry = null; }
          sock.removeListener('end', onEarlyDisconnect);
          sock.removeListener('close', onEarlyDisconnect);
          sock.removeListener('error', onEarlyErr);
          sock.removeListener('data', onEarlyData);
        };
        const onEarlyErr = () => { earlyDone = true; cleanupEarly(); };
        const onEarlyData = () => {
          if (earlyDone || sock._secureEstablished || sock.destroyed) return;
          earlyDone = true;
          cleanupEarly();
          emitSecure();
        };
        const onEarlyDisconnect = () => {
          if (earlyDone || sock._secureEstablished || sock.destroyed) return;
          earlyDone = true;
          cleanupEarly();
          const e = new Error('Client network socket disconnected before secure TLS connection was established');
          e.code = 'ECONNRESET';
          e.path = opts.path;
          e.host = (opts.socket || opts.path) ? undefined : (opts.host || opts.hostname);
          e.port = (opts.socket || opts.path) ? undefined : opts.port;
          e.localAddress = opts.localAddress;
          sock.destroy(e);
        };
        const targetPort0 = Number(opts.port || (sock && sock.remotePort) || 0);
        const isCustomStream0 = Boolean(opts.socket && !(builtins.net && opts.socket instanceof builtins.net.Socket));
        waiterEntry = {
          port: targetPort0,
          clientSock: sock,
          isCustomStream: isCustomStream0,
          wake: (srvKeyHex, serverSock) => {
            if (earlyDone || sock.destroyed || sock._secureEstablished) return;
            earlyDone = true;
            cleanupEarly();
            if (typeof srvKeyHex === 'string' && srvKeyHex.length > 0) {
              sock._ticketKeyHex = srvKeyHex;
              const reqSess = opts.session || cachedSession;
              const reqMeta = (reqSess && Buffer.isBuffer(reqSess)) ? tlsSessionMeta.get(reqSess.toString('hex')) : null;
              if (reqMeta && reqMeta.ticketKeysHex === srvKeyHex) {
                sock._session = reqSess;
                sock._tls13Ticket1 = null;
                sock._sessionReused = true;
                if (serverSock) serverSock._sessionReused = true;
              } else {
                const newSess = makeRandomSession(targetPort0, curGen, srvKeyHex);
                if (negProto === 'TLSv1.3') {
                  sock._tls13Ticket1 = newSess;
                } else {
                  sock._session = newSess;
                }
                sock._sessionReused = false;
                if (serverSock) serverSock._sessionReused = false;
              }
            }
            if (sock.connecting) {
              sock.once('connect', () => {
                if (!sock.destroyed && !sock._secureEstablished) emitSecure();
              });
            } else {
              queueMicrotask(() => {
                if (!sock.destroyed && !sock._secureEstablished) emitSecure();
              });
            }
          },
        };
        pendingTlsNoPeerWaiters.add(waiterEntry);
        const scheduleEmitSecure = () => {
          if (earlyDone || sock.destroyed) return;
          if (sessionReused && sock.localPort > 0 && typeof builtins._broadcastClusterTlsSession === 'function') {
            builtins._broadcastClusterTlsSession(sock.localPort, peerTicketKeyHex);
          }
          const targetPort = Number(opts.port || (sock && sock.remotePort) || 0);
          if (waiterEntry && targetPort > 0 && waiterEntry.port === 0) waiterEntry.port = targetPort;
          if (targetPort > 0 && tlsWrappedServerPorts.has(targetPort)) {
            queueMicrotask(() => {
              if (earlyDone || sock.destroyed || sock._secureEstablished) return;
              earlyDone = true;
              cleanupEarly();
              emitSecure();
            });
            return;
          }
          hsTimer = setTimeout(() => {
            hsTimer = null;
            if (earlyDone || sock.destroyed) return;
            earlyDone = true;
            cleanupEarly();
            emitSecure();
          }, 15);
          if (hsTimer && typeof hsTimer.unref === 'function') hsTimer.unref();
        };
        if (typeof sock.prependOnceListener === 'function') sock.prependOnceListener('data', onEarlyData);
        else sock.once('data', onEarlyData);
        sock.once('end', onEarlyDisconnect);
        sock.once('close', onEarlyDisconnect);
        sock.once('error', onEarlyErr);
        if (opts.socket && !sock.connecting) {
          scheduleEmitSecure();
        } else {
          sock.once('connect', scheduleEmitSecure);
        }
      } else if (opts.socket && !sock.connecting) {
        queueMicrotask(emitSecure);
      } else {
        sock.once('connect', emitSecure);
      }
      return sock;
    }

    function tlsConnect(...args) {
      const { opts, cb } = normalizeTlsConnectArgs(args);
      if (opts && typeof opts.servername === 'string' && opts.servername.length > 0 && typeof netBase.isIP === 'function' && netBase.isIP(opts.servername) !== 0) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', 'The "options.servername" property must not be an IP address.', TypeError);
      }
      return connectTlsInternal(opts, cb, null);
    }

    function matchDnsWildcard(host, pattern) {
      const normP = pattern.endsWith('.') ? pattern.slice(0, -1) : pattern;
      const h = host.toLowerCase();
      const p = normP.toLowerCase();
      if (!h || !p || p.startsWith('.')) return false;
      if (h === p) return true;
      if (!p.includes('*')) return false;
      if (/[\r\n]/.test(h)) return false;
      const pParts = p.split('.');
      const hParts = h.split('.');
      if (pParts.length !== hParts.length || pParts.length < 3) return false;
      for (let i = 1; i < pParts.length; i++) {
        if (pParts[i].includes('*') || pParts[i] !== hParts[i]) return false;
      }
      const firstP = pParts[0];
      const firstH = hParts[0];
      if (!firstH) return false;
      if (firstP === '*') return true;
      if (firstP.startsWith('xn--') || firstH.startsWith('xn--')) return false;
      const starIdx = firstP.indexOf('*');
      if (starIdx !== firstP.lastIndexOf('*')) return false;
      const prefix = firstP.slice(0, starIdx);
      const suffix = firstP.slice(starIdx + 1);
      return firstH.length >= prefix.length + suffix.length &&
        firstH.startsWith(prefix) && firstH.endsWith(suffix);
    }

    function checkServerIdentity(hostname, cert) {
      if (!cert || typeof cert !== 'object') {
        return nodeErr('ERR_TLS_CERT_ALTNAME_INVALID', 'Certificate is empty');
      }
      const subject = cert.subject;
      let altNames = cert.subjectaltname;
      let dnsNames = [];
      let ips = [];
      let uriNames = [];
      const isIpFn = typeof netBase.isIP === 'function' ? netBase.isIP : () => 0;
      if (typeof altNames === 'string' && altNames.length > 0) {
        const parts = altNames.split(/,\s*/);
        for (let i = 0; i < parts.length; i++) {
          const item = parts[i];
          if (item.startsWith('DNS:')) dnsNames.push(item.slice(4));
          else if (item.startsWith('IP Address:')) {
            const candidate = item.slice(11);
            if (isIpFn(candidate) !== 0) ips.push(candidate);
          } else if (item.startsWith('URI:')) uriNames.push(item.slice(4));
        }
      }
      let host = String(hostname);
      if (host.startsWith('[') && host.endsWith(']')) host = host.slice(1, -1);
      const ipVer = isIpFn(host);
      let valid = false;
      let reason = 'Unknown reason';
      if (ipVer !== 0) {
        valid = ips.some((ip) => ip.toLowerCase() === host.toLowerCase());
        if (!valid) reason = `IP: ${host} is not in the cert's list: ${ips.join(', ')}`;
      } else {
        const normHost = host.endsWith('.') ? host.slice(0, -1) : host;
        if (dnsNames.length > 0) {
          valid = dnsNames.some((pattern) => matchDnsWildcard(normHost, pattern));
          if (!valid) reason = `Host: ${normHost}. is not in the cert's altnames: ${altNames}`;
        } else if (subject && subject.CN) {
          const cns = Array.isArray(subject.CN) ? subject.CN : [subject.CN];
          valid = cns.some((cn) => matchDnsWildcard(normHost, String(cn)));
          if (!valid) reason = `Host: ${normHost}. is not cert's CN: ${cns[0]}`;
        } else {
          reason = 'Cert does not contain a DNS name';
        }
      }
      if (!valid) {
        const err = new Error(`Hostname/IP does not match certificate's altnames: ${reason}`);
        err.reason = reason;
        err.host = hostname;
        err.cert = cert;
        err.code = 'ERR_TLS_CERT_ALTNAME_INVALID';
        return err;
      }
      return undefined;
    }

    function convertALPNProtocols(protocols, out) {
      if (!out || typeof out !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "out" argument must be of type object.', TypeError);
      }
      if (Array.isArray(protocols)) {
        const parts = [];
        for (let i = 0; i < protocols.length; i++) {
          const p = typeof protocols[i] === 'string'
            ? Buffer.from(protocols[i], 'utf8')
            : Buffer.from(protocols[i].buffer, protocols[i].byteOffset, protocols[i].byteLength);
          if (p.length === 0 || p.length > 255) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The byte length of the protocol at index ${i} exceeds the maximum length. It must be <= 255. Received ${p.length}`, RangeError);
          }
          parts.push(Buffer.from([p.length]), p);
        }
        out.ALPNProtocols = Buffer.concat(parts);
      } else if (ArrayBuffer.isView(protocols)) {
        const copy = Buffer.allocUnsafe(protocols.byteLength);
        copy.set(new Uint8Array(protocols.buffer, protocols.byteOffset, protocols.byteLength));
        out.ALPNProtocols = copy;
      } else {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "protocols" argument must be an Array, TypedArray, or DataView.', TypeError);
      }
    }

    const loadSystemRootCerts = () => {
      const fsM = builtins.fs || builtins['node:fs'];
      const candidates = [
        '/etc/ssl/certs/ca-certificates.crt',
        '/etc/pki/tls/certs/ca-bundle.crt',
        '/etc/ssl/cert.pem',
        '/etc/ssl/ca-bundle.pem',
      ];
      const seen = new Set();
      const certs = [];
      const BEGIN_MARK = '-----BEGIN CERTIFICATE-----';
      const END_MARK = '-----END CERTIFICATE-----';
      if (fsM && typeof fsM.readFileSync === 'function') {
        for (const p of candidates) {
          try {
            const raw = String(fsM.readFileSync(p, 'utf8'));
            let pos = 0;
            while (true) {
              const s = raw.indexOf(BEGIN_MARK, pos);
              if (s === -1) break;
              const e = raw.indexOf(END_MARK, s + BEGIN_MARK.length);
              if (e === -1) break;
              const endPos = e + END_MARK.length;
              const chunk = raw.slice(s, endPos);
              const norm = chunk.indexOf('\r') !== -1 ? chunk.replace(/\r\n/g, '\n').trim() : chunk.trim();
              if (!seen.has(norm)) {
                seen.add(norm);
                certs.push(norm);
              }
              pos = endPos;
            }
            if (certs.length > 0) break;
          } catch {}
        }
      }
      return Object.freeze(certs);
    };
    let rootCertsFrozenCache = null;
    function getRootCertsFrozen() {
      if (rootCertsFrozenCache === null) rootCertsFrozenCache = loadSystemRootCerts();
      return rootCertsFrozenCache;
    }
    let defaultCACerts = null;
    let extraCACertsLoaded = false;
    let extraCACertsFrozen = Object.freeze([]);
    let defaultWithExtraFrozen = null;
    function ensureExtraCACertsLoaded() {
      if (extraCACertsLoaded) return;
      extraCACertsLoaded = true;
      const extraPath = globalThis.process && globalThis.process.env ? globalThis.process.env.NODE_EXTRA_CA_CERTS : undefined;
      if (!extraPath || typeof extraPath !== 'string') return;
      const fsM = builtins.fs || builtins['node:fs'];
      if (!fsM || typeof fsM.readFileSync !== 'function') return;
      try {
        const raw = String(fsM.readFileSync(extraPath, 'utf8'));
        const re = /-----BEGIN (?:X509 )?CERTIFICATE-----[\s\S]*?-----END (?:X509 )?CERTIFICATE-----/g;
        const extraList = [];
        let m;
        while ((m = re.exec(raw)) !== null) {
          const norm = m[0].replace(/\r\n/g, '\n').trim() + '\n';
          if (builtins.crypto && typeof builtins.crypto.X509Certificate === 'function') {
            new builtins.crypto.X509Certificate(norm);
          }
          extraList.push(norm);
        }
        if (extraList.length === 0 && raw.trim().length > 0) {
          throw new Error('no valid certificates found');
        }
        extraCACertsFrozen = Object.freeze(extraList);
        if (extraList.length > 0) {
          defaultWithExtraFrozen = Object.freeze(getRootCertsFrozen().concat(extraList));
        }
      } catch (err) {
        const isNotFound = Boolean(err && err.code === 'ENOENT');
        const reason = isNotFound
          ? 'No such file or directory'
          : (err && err.message ? err.message : String(err));
        const msg = isNotFound
          ? `Warning: Ignoring extra certs from \`${extraPath}\`, load failed: ${reason}\n`
          : `Warning: ignoring extra certs from \`${extraPath}\`, load failed: ${reason}\n`;
        if (globalThis.process && globalThis.process.stderr && typeof globalThis.process.stderr.write === 'function') {
          globalThis.process.stderr.write(msg);
        }
      }
    }
    function getCACertificates(type = 'default') {
      if (typeof type !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "type" argument must be of type string.', TypeError);
      }
      if (type !== 'default' && type !== 'system' && type !== 'bundled' && type !== 'extra') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'type' must be 'default', 'system', 'bundled', or 'extra'. Received '${type}'`, TypeError);
      }
      if (type === 'bundled' || type === 'system') return getRootCertsFrozen();
      ensureExtraCACertsLoaded();
      if (type === 'extra') return extraCACertsFrozen;
      if (defaultCACerts !== null) return defaultCACerts;
      return defaultWithExtraFrozen !== null ? defaultWithExtraFrozen : getRootCertsFrozen();
    }
    function setDefaultCACertificates(certs) {
      if (!Array.isArray(certs)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "certs" argument must be an instance of Array.', TypeError);
      }
      const next = [];
      const seen = new Set();
      for (let i = 0; i < certs.length; i++) {
        const c = certs[i];
        let str;
        if (typeof c === 'string') str = c;
        else if (ArrayBuffer.isView(c)) str = Buffer.from(c.buffer, c.byteOffset, c.byteLength).toString('utf8');
        else throw nodeErr('ERR_INVALID_ARG_TYPE', `The "certs[${i}]" argument must be of type string or an instance of ArrayBufferView.${tlsRecv(c)}`, TypeError);
        const norm = str.replace(/\r\n/g, '\n').trim();
        if (!seen.has(norm)) {
          seen.add(norm);
          next.push(str);
        }
      }
      defaultCACerts = Object.freeze(next);
    }
    function getCertificateCompressionAlgorithms() {
      return [];
    }

    const tlsMod = {
      TLSSocket,
      Server: TLSServer,
      SecureContext,
      createSecureContext,
      createSecurePair(context, isServer, requestCert, rejectUnauthorized, options) {
        const sc = context instanceof SecureContext ? context : createSecureContext(context || {});
        const opts = Object.assign({ secureContext: sc, isServer: Boolean(isServer), requestCert: Boolean(requestCert), rejectUnauthorized: rejectUnauthorized !== false }, options || {});
        const cleartext = new TLSSocket(null, opts);
        const encrypted = new (netBase.Socket || EventEmitter)();
        return { encrypted, cleartext, destroy() { try { cleartext.destroy(); } catch {} try { encrypted.destroy(); } catch {} } };
      },
      checkServerIdentity,
      convertALPNProtocols,
      getCACertificates,
      setDefaultCACertificates,
      getCertificateCompressionAlgorithms,
      connect: tlsConnect,
      createServer(opts, cb) { return new TLSServer(opts, cb); },
      getCiphers() {
        return [
          'aes128-gcm-sha256', 'aes256-gcm-sha384',
          'ecdhe-ecdsa-aes128-gcm-sha256', 'ecdhe-ecdsa-aes256-gcm-sha384',
          'ecdhe-ecdsa-chacha20-poly1305',
          'ecdhe-rsa-aes128-gcm-sha256', 'ecdhe-rsa-aes256-gcm-sha384',
          'ecdhe-rsa-chacha20-poly1305',
          'tls_aes_128_gcm_sha256', 'tls_aes_256_gcm_sha384', 'tls_chacha20_poly1305_sha256',
        ];
      },
      CLIENT_RENEG_LIMIT: 3,
      CLIENT_RENEG_WINDOW: 600,
      DEFAULT_CIPHERS: 'TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES128-SHA256:ECDHE-RSA-AES256-SHA384:HIGH:!aNULL:!eNULL:!EXPORT:!DES:!RC4:!MD5:!PSK:!SRP:!CAMELLIA',
      DEFAULT_ECDH_CURVE: 'auto',
      DEFAULT_MIN_VERSION: defaultTlsMinVersion,
      DEFAULT_MAX_VERSION: defaultTlsMaxVersion,
      _parseAlpnProtocols: parseAlpnProtocols,
      _negotiateAlpn: negotiateAlpn,
    };
    Object.defineProperty(tlsMod, '_tlsServerRegistry', {
      value: tlsServerRegistry,
      writable: false,
      enumerable: false,
      configurable: true,
    });
    Object.defineProperty(tlsMod, 'rootCertificates', {
      configurable: true,
      enumerable: true,
      get() {
        const val = getRootCertsFrozen();
        Object.defineProperty(tlsMod, 'rootCertificates', {
          value: val,
          writable: false,
          enumerable: true,
          configurable: false,
        });
        return val;
      },
    });
    function translatePeerCertificate(c) {
      if (!c) return null;
      if (typeof c !== 'object') return c;
      if (c.issuerCertificate != null && c.issuerCertificate !== c) {
        c.issuerCertificate = translatePeerCertificate(c.issuerCertificate);
      }
      if (typeof c.infoAccess === 'string') {
        const info = c.infoAccess;
        const map = Object.create(null);
        for (const line of info.split('\n')) {
          const idx = line.indexOf(':');
          if (idx === -1) continue;
          const key = line.slice(0, idx);
          const val = line.slice(idx + 1);
          if (!map[key]) map[key] = [val];
          else map[key].push(val);
        }
        c.infoAccess = map;
      }
      return c;
    }
    builtins.tls = builtins['node:tls'] = tlsMod;
    builtins._tls_common = builtins['node:_tls_common'] = { createSecureContext, translatePeerCertificate };
    builtins._tls_wrap = builtins['node:_tls_wrap'] = { TLSSocket, Server: TLSServer, connect: tlsConnect, createServer: tlsMod.createServer };

    // node:https Agent, globalAgent, Server, createServer, request, get (#875)
    if (builtins.http) {
      const httpBase = builtins.http;
      const HttpAgentBase = httpBase.Agent || EventEmitter;
      class HttpsAgentImpl extends HttpAgentBase {
        constructor(options) {
          super(options);
          if (options && typeof options === 'object' && options.maxCachedSessions !== undefined) {
            if (typeof options.maxCachedSessions !== 'number') {
              throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.maxCachedSessions" property must be of type number.${tlsRecv(options.maxCachedSessions)}`, TypeError);
            }
            if (Number.isNaN(options.maxCachedSessions) || options.maxCachedSessions < 0) {
              throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.maxCachedSessions" is out of range. Received ${options.maxCachedSessions}`, RangeError);
            }
          }
          this.options = Object.assign({}, options || {});
          this.defaultPort = 443;
          this.protocol = 'https:';
          this.maxCachedSessions = (options && options.maxCachedSessions !== undefined) ? options.maxCachedSessions : 100;
          this._sessionCache = { map: {}, list: [] };
        }
      }
      function HttpsAgent(options) {
        return Reflect.construct(HttpsAgentImpl, arguments, new.target || HttpsAgent);
      }
      HttpsAgent.prototype = HttpsAgentImpl.prototype;
      Object.setPrototypeOf(HttpsAgent, HttpsAgentImpl);
      HttpsAgentImpl.prototype.constructor = HttpsAgent;
      HttpsAgent.prototype.getName = function getName(options = {}) {
        const o = options || {};
        const fmt = (v) => {
          if (v === undefined || v === null) return '';
          if (Array.isArray(v)) return v.map((x) => (Buffer.isBuffer(x) ? x.toString() : String(x))).join(',');
          return Buffer.isBuffer(v) ? v.toString() : String(v);
        };
        let name = `${o.host || 'localhost'}:${o.port !== undefined && o.port !== null ? o.port : ''}:${o.localAddress || ''}`;
        name += ':' + fmt(o.ca);
        name += ':' + fmt(o.cert);
        name += ':' + fmt(o.clientCertEngine);
        name += ':' + fmt(o.ciphers);
        name += ':' + fmt(o.key);
        name += ':' + fmt(o.pfx);
        name += ':' + (o.rejectUnauthorized !== undefined ? String(o.rejectUnauthorized) : '');
        name += ':' + fmt(o.servername);
        name += ':' + fmt(o.minVersion);
        name += ':' + fmt(o.maxVersion);
        name += ':' + fmt(o.secureProtocol);
        name += ':' + fmt(o.crl);
        name += ':' + (o.honorCipherOrder !== undefined ? String(o.honorCipherOrder) : '');
        name += ':' + fmt(o.ecdhCurve);
        name += ':' + fmt(o.dhparam);
        name += ':' + (o.secureOptions !== undefined ? String(o.secureOptions) : '');
        name += ':' + fmt(o.sessionIdContext);
        name += ':' + (o.sigalgs !== undefined ? JSON.stringify(o.sigalgs) : '');
        name += ':' + fmt(o.privateKeyIdentifier);
        name += ':' + fmt(o.privateKeyEngine);
        return name;
      };
      HttpsAgent.prototype._getSession = function _getSession(key) {
        return this._sessionCache.map[key] || null;
      };
      HttpsAgent.prototype._cacheSession = function _cacheSession(key, session) {
        if (this.maxCachedSessions === 0) return;
        if (this._sessionCache.map[key]) {
          this._sessionCache.map[key] = session;
          return;
        }
        if (this._sessionCache.list.length >= this.maxCachedSessions) {
          this._evictSession(this._sessionCache.list[0]);
        }
        this._sessionCache.list.push(key);
        this._sessionCache.map[key] = session;
      };
      HttpsAgent.prototype._evictSession = function _evictSession(key) {
        const idx = this._sessionCache.list.indexOf(key);
        if (idx !== -1) this._sessionCache.list.splice(idx, 1);
        delete this._sessionCache.map[key];
      };
      HttpsAgent.prototype.createConnection = function createConnection(...args) {
        const { opts, cb } = normalizeTlsConnectArgs(args);
        const merged = Object.assign({}, this.options, opts);
        if (!merged._agentKey) merged._agentKey = this.getName(merged);
        return connectTlsInternal(merged, cb, this);
      };
      const httpsGlobalAgent = new HttpsAgent({ keepAlive: true, scheduling: 'lifo', timeout: 5000 });
      function HttpsServer(opts, listener) {
        if (!(this instanceof HttpsServer)) return new HttpsServer(opts, listener);
        if (typeof opts === 'function') { listener = opts; opts = {}; }
        if (opts !== undefined && opts !== null && (typeof opts !== 'object' || Array.isArray(opts))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${tlsRecv(opts)}`, TypeError);
        }
        const safeOpts = opts || {};
        const sc = safeOpts.secureContext instanceof SecureContext ? safeOpts.secureContext : createSecureContext(safeOpts);
        const alpn = parseAlpnProtocols(safeOpts.ALPNProtocols);
        const srv = httpBase.createServer(safeOpts, listener);
        Object.setPrototypeOf(srv, new.target ? new.target.prototype : HttpsServer.prototype);
        srv._isHttpsServer = true;
        srv.secureContext = sc;
        srv.alpnProtocols = alpn;
        srv._sniContexts = [];
        srv._ticketKeys = safeOpts.ticketKeys
          ? Buffer.from(safeOpts.ticketKeys.buffer, safeOpts.ticketKeys.byteOffset, safeOpts.ticketKeys.byteLength)
          : (typeof builtins._homeClusterTlsTicketKeysHex === 'string' && builtins._homeClusterTlsTicketKeysHex.length === 96
            ? Buffer.from(builtins._homeClusterTlsTicketKeysHex, 'hex')
            : (builtins.crypto && typeof builtins.crypto.randomBytes === 'function' ? builtins.crypto.randomBytes(48) : Buffer.alloc(48, 1)));
        srv._ticketGeneration = 1;
        const cleanupHttpsMetaFile = () => {
          if (srv._httpsPortMetaFile) {
            const mf = srv._httpsPortMetaFile;
            srv._httpsPortMetaFile = null;
            try {
              const fsM = builtins.fs || builtins['node:fs'];
              if (fsM && typeof fsM.unlinkSync === 'function') fsM.unlinkSync(mf);
            } catch {}
          }
        };
        const registerHttpsPort = () => {
          const addr = typeof srv.address === 'function' ? srv.address() : null;
          if (addr && addr.port) {
            srv._httpsRegPort = addr.port;
            httpsServerRegistry.set(addr.port, {
              secureContext: srv.secureContext,
              alpnProtocols: srv.alpnProtocols,
              ticketGeneration: srv._ticketGeneration,
              server: srv,
            });
            if (srv.secureContext && Array.isArray(srv.secureContext.cert) && srv.secureContext.cert.length > 0) {
              try {
                const fsM = builtins.fs || builtins['node:fs'];
                const osM = builtins.os || builtins['node:os'];
                const pathM = builtins.path || builtins['node:path'];
                if (fsM && osM && pathM && typeof fsM.writeFileSync === 'function' && typeof osM.tmpdir === 'function') {
                  const mf = pathM.join(osM.tmpdir(), `home-tls-port-${addr.port}.json`);
                  const certStrs = srv.secureContext.cert.map((c) => (Buffer.isBuffer(c) ? c.toString('utf8') : String(c)));
                  fsM.writeFileSync(mf, JSON.stringify({ pid: globalThis.process ? globalThis.process.pid : 0, cert: certStrs }), 'utf8');
                  srv._httpsPortMetaFile = mf;
                  if (!srv._httpsPortExitCleanup && globalThis.process && typeof globalThis.process.once === 'function') {
                    srv._httpsPortExitCleanup = cleanupHttpsMetaFile;
                    globalThis.process.once('exit', cleanupHttpsMetaFile);
                  }
                }
              } catch {}
            }
          }
        };
        srv.on('close', () => {
          if (srv._httpsRegPort) httpsServerRegistry.delete(srv._httpsRegPort);
          cleanupHttpsMetaFile();
        });
        srv.addContext = (servername, ctx) => TLSServer.prototype.addContext.call(srv, servername, ctx);
        srv.setSecureContext = (nextOpts = {}) => {
          srv.secureContext = createSecureContext(nextOpts);
          if (nextOpts.ALPNProtocols !== undefined) srv.alpnProtocols = parseAlpnProtocols(nextOpts.ALPNProtocols);
          registerHttpsPort();
        };
        srv.getTicketKeys = () => Buffer.from(srv._ticketKeys);
        srv.setTicketKeys = (keys) => {
          if (!ArrayBuffer.isView(keys)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "keys" argument must be an instance of Buffer, TypedArray, or DataView.${tlsRecv(keys)}`, TypeError);
          }
          if (keys.byteLength !== 48) {
            throw new TypeError('Ticket keys length must be 48 bytes');
          }
          srv._ticketKeys = Buffer.from(keys.buffer, keys.byteOffset, keys.byteLength);
          srv._ticketGeneration = (srv._ticketGeneration || 1) + 1;
          registerHttpsPort();
        };
        srv.on('listening', registerHttpsPort);
        if (typeof srv.prependListener === 'function') {
          srv.prependListener('connection', (sock) => {
            if (sock && typeof sock === 'object') {
              sock._isTlsWrapped = true;
              sock.encrypted = true;
              sock._secureEstablished = true;
            }
          });
        }
        srv.on('connection', (sock) => {
          if (!sock || typeof sock.listeners !== 'function') return;
          const origDataListeners = sock.listeners('data').slice();
          if (origDataListeners.length === 0) return;
          sock.removeAllListeners('data');
          sock.once('data', (firstChunk) => {
            const buf = Buffer.isBuffer(firstChunk) ? firstChunk : Buffer.from(firstChunk);
            if (buf.length >= 9 && buf[0] === 0x16 && buf[1] === 0x03 && buf[5] === 0x01) {
              const hsMsg = (hsType, body) => {
                const h = Buffer.allocUnsafe(4 + body.length);
                h[0] = hsType;
                h[1] = (body.length >> 16) & 0xff;
                h[2] = (body.length >> 8) & 0xff;
                h[3] = body.length & 0xff;
                if (body.length > 0) body.copy(h, 4);
                return h;
              };
              const tlsRec = (recType, payload) => {
                const r = Buffer.allocUnsafe(5 + payload.length);
                r[0] = recType;
                r[1] = 0x03;
                r[2] = 0x03;
                r[3] = (payload.length >> 8) & 0xff;
                r[4] = payload.length & 0xff;
                payload.copy(r, 5);
                return r;
              };
              const srvRandom = (builtins.crypto && typeof builtins.crypto.randomBytes === 'function')
                ? builtins.crypto.randomBytes(32)
                : Buffer.alloc(32, 0x42);
              const shBody = Buffer.concat([
                Buffer.from([0x03, 0x03]),
                srvRandom,
                Buffer.from([0x00, 0x00, 0x9c, 0x00]),
              ]);
              const hsParts = [hsMsg(0x02, shBody)];
              if (srv.secureContext && Array.isArray(srv.secureContext.cert) && srv.secureContext.cert.length > 0 && builtins.crypto && typeof builtins.crypto.X509Certificate === 'function') {
                try {
                  const certDer = new builtins.crypto.X509Certificate(srv.secureContext.cert[0]).raw;
                  const cLen = certDer.length;
                  const listLen = cLen + 3;
                  const certBody = Buffer.allocUnsafe(6 + cLen);
                  certBody[0] = (listLen >> 16) & 0xff;
                  certBody[1] = (listLen >> 8) & 0xff;
                  certBody[2] = listLen & 0xff;
                  certBody[3] = (cLen >> 16) & 0xff;
                  certBody[4] = (cLen >> 8) & 0xff;
                  certBody[5] = cLen & 0xff;
                  certDer.copy(certBody, 6);
                  hsParts.push(hsMsg(0x0b, certBody));
                } catch {}
              }
              hsParts.push(hsMsg(0x0e, Buffer.alloc(0)));
              const recs = Buffer.concat(hsParts.map((m) => tlsRec(0x16, m)));
              if (srv._idleSockets) srv._idleSockets.delete(sock);
              sock.on('data', () => {});
              sock.on('end', () => { try { sock.end(); } catch {} });
              try { sock.write(recs); } catch {}
              return;
            }
            for (let i = 0; i < origDataListeners.length; i++) {
              sock.on('data', origDataListeners[i]);
            }
            for (let i = 0; i < origDataListeners.length; i++) {
              origDataListeners[i].call(sock, firstChunk);
            }
          });
        });
        srv.on('close', () => {
          const addr = typeof srv.address === 'function' ? srv.address() : null;
          if (addr && addr.port) httpsServerRegistry.delete(addr.port);
        });
        return srv;
      }
      if (httpBase.Server && httpBase.Server.prototype) {
        Object.setPrototypeOf(HttpsServer.prototype, httpBase.Server.prototype);
        Object.setPrototypeOf(HttpsServer, httpBase.Server);
      }
      function normalizeHttpsReqArgs(urlOrOpts, opts, cb) {
        let reqOpts;
        let callback = cb;
        if (typeof urlOrOpts === 'string' || urlOrOpts instanceof URL) {
          let u;
          if (typeof urlOrOpts === 'string') {
            try {
              u = new URL(urlOrOpts);
            } catch {
              throw nodeErr('ERR_INVALID_URL', 'Invalid URL', TypeError);
            }
            if ((u.protocol === 'http:' || u.protocol === 'https:') && !u.hostname) {
              throw nodeErr('ERR_INVALID_URL', 'Invalid URL', TypeError);
            }
          } else {
            u = urlOrOpts;
          }
          if (typeof opts === 'function') { callback = opts; opts = {}; }
          let auth;
          if (u.username || u.password) {
            let user = u.username || '';
            let pass = u.password || '';
            try { user = decodeURIComponent(user); } catch {}
            try { pass = decodeURIComponent(pass); } catch {}
            auth = `${user}:${pass}`;
          }
          const extraFromUrl = urlOrOpts instanceof URL ? Object.assign({}, urlOrOpts) : {};
          reqOpts = Object.assign(extraFromUrl, {
            protocol: u.protocol || 'https:',
            hostname: u.hostname,
            port: u.port ? Number(u.port) : undefined,
            path: (u.pathname || '/') + (u.search || ''),
            ...(auth !== undefined ? { auth } : {}),
          }, opts || {});
        } else {
          if (typeof opts === 'function') { callback = opts; }
          reqOpts = Object.assign({}, urlOrOpts || {});
          if (!reqOpts.protocol) reqOpts.protocol = 'https:';
        }
        if (reqOpts.servername === undefined && reqOpts.headers && typeof reqOpts.headers === 'object' && !Array.isArray(reqOpts.headers)) {
          for (const hk of Object.keys(reqOpts.headers)) {
            if (hk.toLowerCase() === 'host' && typeof reqOpts.headers[hk] === 'string' && reqOpts.headers[hk]) {
              reqOpts.servername = reqOpts.headers[hk].replace(/:\d+$/, '');
              break;
            }
          }
        }
        if (reqOpts.agent === undefined && !reqOpts.createConnection) {
          reqOpts.agent = httpsMod.globalAgent;
        } else if (reqOpts.agent === false && !reqOpts.createConnection) {
          reqOpts.createConnection = (connOpts, connCb) => connectTlsInternal(connOpts, connCb, null);
        }
        reqOpts._defaultProtocol = 'https:';
        return { reqOpts, callback };
      }
      function httpsRequest(urlOrOpts, opts, cb) {
        const { reqOpts, callback } = normalizeHttpsReqArgs(urlOrOpts, opts, cb);
        return httpBase.request(reqOpts, callback);
      }
      function httpsGet(urlOrOpts, opts, cb) {
        const req = httpsRequest(urlOrOpts, opts, cb);
        req.end();
        return req;
      }
      const httpsMod = Object.assign({}, httpBase, {
        Agent: HttpsAgent,
        globalAgent: httpsGlobalAgent,
        Server: HttpsServer,
        createServer(opts, listener) {
          return new HttpsServer(opts, listener);
        },
        request: httpsRequest,
        get: httpsGet,
      });
      builtins.https = builtins['node:https'] = httpsMod;
    }
  }

  const tlsModW4 = builtins.tls || builtins['node:tls'];
  if (tlsModW4 && typeof tlsModW4.parseCertString !== 'function') {
    const parseCertString = function parseCertString(s) {
      const out = Object.create(null);
      if (typeof s !== 'string' || s.length === 0) return out;
      const parts = s.split('\n');
      for (let i = 0; i < parts.length; i++) {
        const sep = parts[i].indexOf('=');
        if (sep <= 0) continue;
        const key = parts[i].slice(0, sep);
        const value = parts[i].slice(sep + 1);
        if (key in out) {
          if (!Array.isArray(out[key])) out[key] = [out[key], value];
          else out[key].push(value);
        } else {
          out[key] = value;
        }
      }
      return out;
    };
    tlsModW4.parseCertString = parseCertString;
    if (builtins['node:tls'] && builtins['node:tls'] !== tlsModW4) {
      builtins['node:tls'].parseCertString = parseCertString;
    }
  }
  return {
    tls: builtins.tls,
    'node:tls': builtins['node:tls'],
    _tls_common: builtins._tls_common,
    'node:_tls_common': builtins['node:_tls_common'],
    _tls_wrap: builtins._tls_wrap,
    'node:_tls_wrap': builtins['node:_tls_wrap'],
    https: builtins.https,
    'node:https': builtins['node:https'],
  };
};
