// Real Bun.* API extensions for Home's native zig-js runtime.
globalThis.__home_tool_bun_extras_factory = function(deps) {
  'use strict';
  const {
    bunApi, Buffer, cryptoApi, zlibApi, urlApi, posixPath, childProcess,
    timers, isDeepStrictEqual, isDeepEqual, inspectValue, fs,
  } = deps;

  bunApi.version = '1.4.4';
  bunApi.revision = 'home-zig-js';
  if (process.argv && process.argv.length > 1) bunApi.main = process.argv[1];

  function bunLooseDeepEquals(a, b, seen) {
    if (Object.is(a, b)) return true;
    if (a === null || b === null || typeof a !== 'object' || typeof b !== 'object') return false;
    if (Array.isArray(a) !== Array.isArray(b)) return false;
    if (a instanceof Date && b instanceof Date) return Object.is(a.getTime(), b.getTime());
    if (a instanceof RegExp && b instanceof RegExp) return a.source === b.source && a.flags === b.flags;
    if (ArrayBuffer.isView(a) && ArrayBuffer.isView(b)) return isDeepStrictEqual(a, b);
    if (!seen) seen = new Map();
    if (seen.get(a) === b) return true;
    seen.set(a, b);
    if (Array.isArray(a)) {
      if (a.length !== b.length) return false;
      for (let i = 0; i < a.length; i++) if (!bunLooseDeepEquals(a[i], b[i], seen)) return false;
      return true;
    }
    if (a instanceof Set && b instanceof Set) {
      if (a.size !== b.size) return false;
      for (const v of a) if (!b.has(v)) return false;
      return true;
    }
    if (a instanceof Map && b instanceof Map) {
      if (a.size !== b.size) return false;
      for (const [k, v] of a) if (!b.has(k) || !bunLooseDeepEquals(v, b.get(k), seen)) return false;
      return true;
    }
    const keysA = Object.keys(a).filter(k => a[k] !== undefined);
    const keysB = Object.keys(b).filter(k => b[k] !== undefined);
    if (keysA.length !== keysB.length) return false;
    for (const k of keysA) {
      if (!Object.prototype.hasOwnProperty.call(b, k) || !bunLooseDeepEquals(a[k], b[k], seen)) return false;
    }
    return true;
  }

  bunApi.deepEquals = function deepEquals(a, b, strict = false) {
    return strict ? isDeepStrictEqual(a, b) : bunLooseDeepEquals(a, b);
  };

  bunApi.escapeHTML = function escapeHTML(value) {
    const s = String(value);
    let out = '';
    let last = 0;
    for (let i = 0; i < s.length; i++) {
      const code = s.charCodeAt(i);
      let esc = null;
      if (code === 38) esc = '&amp;';
      else if (code === 60) esc = '&lt;';
      else if (code === 62) esc = '&gt;';
      else if (code === 34) esc = '&quot;';
      else if (code === 39) esc = '&#x27;';
      if (esc !== null) {
        if (i > last) out += s.slice(last, i);
        out += esc;
        last = i + 1;
      }
    }
    return last === 0 ? s : out + s.slice(last);
  };

  // ANSI-aware Unicode display width
  const ANSI_RE = /\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/g;
  function isWideCodePoint(cp) {
    return cp >= 0x1100 && (
      cp <= 0x115f || cp === 0x2329 || cp === 0x232a ||
      (cp >= 0x2e80 && cp <= 0x3247 && cp !== 0x303f) ||
      (cp >= 0x3250 && cp <= 0x4dbf) ||
      (cp >= 0x4e00 && cp <= 0xa4c6) ||
      (cp >= 0xa960 && cp <= 0xa97c) ||
      (cp >= 0xac00 && cp <= 0xd7a3) ||
      (cp >= 0xf900 && cp <= 0xfaff) ||
      (cp >= 0xfe10 && cp <= 0xfe19) ||
      (cp >= 0xfe30 && cp <= 0xfe6b) ||
      (cp >= 0xff01 && cp <= 0xff60) ||
      (cp >= 0xffe0 && cp <= 0xffe6) ||
      (cp >= 0x1b000 && cp <= 0x1b001) ||
      (cp >= 0x1f200 && cp <= 0x1f251) ||
      (cp >= 0x1f300 && cp <= 0x1f9ff) ||
      (cp >= 0x20000 && cp <= 0x3fffd)
    );
  }
  function isZeroWidthCodePoint(cp) {
    return cp <= 0x1f || (cp >= 0x7f && cp <= 0x9f) ||
      (cp >= 0x300 && cp <= 0x36f) ||
      (cp >= 0x200b && cp <= 0x200f) ||
      cp === 0xfeff || (cp >= 0xfe00 && cp <= 0xfe0f);
  }
  bunApi.stringWidth = function stringWidth(str, opts) {
    if (typeof str !== 'string') return 0;
    const countAnsi = opts && opts.countAnsiEscapeCodes === true;
    const clean = countAnsi ? str : str.replace(ANSI_RE, '');
    let width = 0;
    for (const ch of clean) {
      const cp = ch.codePointAt(0);
      if (isZeroWidthCodePoint(cp)) continue;
      width += isWideCodePoint(cp) ? 2 : 1;
    }
    return width;
  };

  // Fast non-cryptographic hashes (CRC32, Adler32, FNV-1a, Wyhash-style 64-bit)
  const crcTable = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    crcTable[n] = c >>> 0;
  }
  function hashBytes(input) {
    if (typeof input === 'string') return Buffer.from(input, 'utf8');
    if (input instanceof ArrayBuffer) return new Uint8Array(input);
    if (ArrayBuffer.isView(input)) return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
    throw new TypeError('Bun.hash expects a string, ArrayBuffer, or TypedArray');
  }
  function crc32(input) {
    const bytes = hashBytes(input);
    let c = 0xffffffff;
    for (let i = 0; i < bytes.length; i++) c = crcTable[(c ^ bytes[i]) & 0xff] ^ (c >>> 8);
    return (c ^ 0xffffffff) >>> 0;
  }
  function adler32(input) {
    const bytes = hashBytes(input);
    let a = 1, b = 0;
    for (let i = 0; i < bytes.length; i++) {
      a = (a + bytes[i]) % 65521;
      b = (b + a) % 65521;
    }
    return ((b << 16) | a) >>> 0;
  }
  function fnv1a32(input) {
    const bytes = hashBytes(input);
    let h = 0x811c9dc5;
    for (let i = 0; i < bytes.length; i++) {
      h ^= bytes[i];
      h = Math.imul(h, 0x01000193) >>> 0;
    }
    return h >>> 0;
  }
  function fnv1a64(input, seed = 0n) {
    const bytes = hashBytes(input);
    let h = (0xcbf29ce484222325n ^ BigInt(seed)) & 0xffffffffffffffffn;
    for (let i = 0; i < bytes.length; i++) {
      h ^= BigInt(bytes[i]);
      h = (h * 0x100000001b3n) & 0xffffffffffffffffn;
    }
    return h;
  }
  function bunHash(input, seed = 0n) {
    return fnv1a64(input, seed);
  }
  bunHash.crc32 = crc32;
  bunHash.adler32 = adler32;
  bunHash.wyhash = fnv1a64;
  bunHash.xxHash32 = fnv1a32;
  bunHash.xxHash64 = fnv1a64;
  bunHash.cityHash32 = fnv1a32;
  bunHash.cityHash64 = fnv1a64;
  bunApi.hash = bunHash;

  // Bun.CryptoHasher backed by native Zig std.crypto
  bunApi.CryptoHasher = class CryptoHasher {
    constructor(algorithm, hmacKey) {
      this._alg = String(algorithm);
      this._inner = hmacKey !== undefined ? cryptoApi.createHmac(this._alg, hmacKey) : cryptoApi.createHash(this._alg);
    }
    update(data, encoding) {
      this._inner.update(data, encoding);
      return this;
    }
    digest(encoding) {
      if (encoding === undefined) return new Uint8Array(this._inner.digest());
      if (encoding instanceof Uint8Array) {
        const res = this._inner.digest();
        encoding.set(res.subarray(0, encoding.length));
        return encoding;
      }
      return this._inner.digest(encoding);
    }
    copy() {
      const c = Object.create(CryptoHasher.prototype);
      c._alg = this._alg;
      c._inner = this._inner.copy();
      return c;
    }
    static hash(algorithm, data, encoding) {
      return new CryptoHasher(algorithm).update(data).digest(encoding);
    }
  };

  // Compression helpers
  bunApi.gzipSync = function gzipSync(data) {
    return new Uint8Array(zlibApi.gzipSync(data));
  };
  bunApi.gunzipSync = function gunzipSync(data) {
    return new Uint8Array(zlibApi.gunzipSync(data));
  };
  if (zlibApi.deflateRawSync) {
    bunApi.deflateSync = function deflateSync(data) {
      return new Uint8Array(zlibApi.deflateRawSync(data));
    };
  }
  if (zlibApi.inflateRawSync) {
    bunApi.inflateSync = function inflateSync(data) {
      return new Uint8Array(zlibApi.inflateRawSync(data));
    };
  }

  // Timing helpers
  bunApi.sleep = function sleep(ms) {
    const delay = ms instanceof Date ? Math.max(0, ms.getTime() - Date.now()) : Math.max(0, Number(ms) || 0);
    return new Promise(resolve => timers.setTimeout(resolve, delay));
  };
  bunApi.sleepSync = function sleepSync(ms) {
    const end = performance.now() + Math.max(0, Number(ms) || 0);
    while (performance.now() < end) {}
  };
  bunApi.nanoseconds = function nanoseconds() {
    return Math.round(performance.now() * 1e6);
  };

  // PATH executable lookup
  bunApi.which = function which(bin, opts) {
    if (typeof bin !== 'string' || bin.length === 0) return null;
    const cwd = (opts && opts.cwd) || process.cwd();
    const pathEnv = (opts && typeof opts.PATH === 'string') ? opts.PATH : (process.env.PATH || '');
    if (bin.includes('/')) {
      const resolved = posixPath.resolve(cwd, bin);
      try {
        fs.accessSync(resolved, fs.constants.X_OK);
        const st = fs.statSync(resolved);
        return st.isFile() ? resolved : null;
      } catch { return null; }
    }
    for (const dir of pathEnv.split(':')) {
      if (!dir) continue;
      const candidate = posixPath.join(dir, bin);
      try {
        fs.accessSync(candidate, fs.constants.X_OK);
        const st = fs.statSync(candidate);
        if (st.isFile()) return candidate;
      } catch {}
    }
    return null;
  };

  bunApi.pathToFileURL = urlApi.pathToFileURL;
  bunApi.fileURLToPath = urlApi.fileURLToPath;
  bunApi.inspect = function inspect(val, opts) { return inspectValue(val, opts, 0, null); };

  // Bun.semver (order + satisfies)
  function parseSemver(v) {
    const m = /^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/.exec(String(v).trim());
    if (!m) return null;
    return {
      major: Number(m[1]), minor: Number(m[2]), patch: Number(m[3]),
      pre: m[4] ? m[4].split('.').map(p => /^\d+$/.test(p) ? Number(p) : p) : [],
    };
  }
  function compareSemver(a, b) {
    const pa = parseSemver(a), pb = parseSemver(b);
    if (!pa || !pb) return 0;
    if (pa.major !== pb.major) return pa.major < pb.major ? -1 : 1;
    if (pa.minor !== pb.minor) return pa.minor < pb.minor ? -1 : 1;
    if (pa.patch !== pb.patch) return pa.patch < pb.patch ? -1 : 1;
    if (pa.pre.length === 0 && pb.pre.length === 0) return 0;
    if (pa.pre.length === 0) return 1;
    if (pb.pre.length === 0) return -1;
    const len = Math.max(pa.pre.length, pb.pre.length);
    for (let i = 0; i < len; i++) {
      if (i >= pa.pre.length) return -1;
      if (i >= pb.pre.length) return 1;
      const x = pa.pre[i], y = pb.pre[i];
      if (x === y) continue;
      if (typeof x === 'number' && typeof y === 'number') return x < y ? -1 : 1;
      if (typeof x === 'number') return -1;
      if (typeof y === 'number') return 1;
      return x < y ? -1 : 1;
    }
    return 0;
  }
  function matchSingleConstraint(ver, token) {
    token = token.trim();
    if (!token || token === '*' || token === 'x' || token === 'X') return true;
    const pv = parseSemver(ver);
    if (!pv) return false;
    if (token.startsWith('>=')) return compareSemver(ver, token.slice(2)) >= 0;
    if (token.startsWith('<=')) return compareSemver(ver, token.slice(2)) <= 0;
    if (token.startsWith('>')) return compareSemver(ver, token.slice(1)) > 0;
    if (token.startsWith('<')) return compareSemver(ver, token.slice(1)) < 0;
    if (token.startsWith('=')) return compareSemver(ver, token.slice(1)) === 0;
    if (token.startsWith('^')) {
      const base = parseSemver(token.slice(1));
      if (!base) return false;
      if (compareSemver(ver, token.slice(1)) < 0) return false;
      const upper = base.major > 0 ? `${base.major + 1}.0.0`
        : base.minor > 0 ? `0.${base.minor + 1}.0` : `0.0.${base.patch + 1}`;
      return compareSemver(ver, upper) < 0;
    }
    if (token.startsWith('~')) {
      const base = parseSemver(token.slice(1));
      if (!base) return false;
      if (compareSemver(ver, token.slice(1)) < 0) return false;
      return compareSemver(ver, `${base.major}.${base.minor + 1}.0`) < 0;
    }
    return compareSemver(ver, token) === 0;
  }
  bunApi.semver = {
    order: compareSemver,
    satisfies(version, range) {
      if (!parseSemver(version)) return false;
      return String(range).split('||').some(branch =>
        branch.trim().split(/\s+/).every(tok => matchSingleConstraint(version, tok)),
      );
    },
  };

  // Bun.JSONL
  bunApi.JSONL = {
    parse(input) {
      const text = typeof input === 'string' ? input : Buffer.from(input).toString('utf8');
      const results = [];
      for (const line of text.split(/\r?\n/)) {
        const trimmed = line.trim();
        if (trimmed.length > 0) results.push(JSON.parse(trimmed));
      }
      return results;
    },
    parseChunk(input) {
      const text = typeof input === 'string' ? input : Buffer.from(input).toString('utf8');
      const values = [];
      let read = 0;
      let start = 0;
      while (start < text.length) {
        const nl = text.indexOf('\n', start);
        if (nl === -1) break;
        const line = text.slice(start, nl).trim();
        if (line.length > 0) values.push(JSON.parse(line));
        read = nl + 1;
        start = nl + 1;
      }
      return { values, read, done: read === text.length, error: null };
    },
  };

  // Bun.JSON5
  bunApi.JSON5 = {
    parse(input) {
      const text = typeof input === 'string' ? input : Buffer.from(input).toString('utf8');
      // Strip single-line and multi-line comments outside strings, quote unquoted keys, strip trailing commas
      let out = '';
      let i = 0;
      const len = text.length;
      while (i < len) {
        const ch = text[i];
        if (ch === '"' || ch === "'") {
          const quote = ch;
          out += '"';
          i++;
          while (i < len && text[i] !== quote) {
            if (text[i] === '\\' && i + 1 < len) {
              const nxt = text[i + 1];
              if (nxt === '\n') { i += 2; continue; }
              if (nxt === '\r' && text[i + 2] === '\n') { i += 3; continue; }
              if (nxt === "'") { out += "'"; i += 2; continue; }
              out += text[i] + nxt;
              i += 2;
            } else if (text[i] === '"' && quote === "'") {
              out += '\\"';
              i++;
            } else {
              out += text[i++];
            }
          }
          out += '"';
          i++;
        } else if (ch === '/' && text[i + 1] === '/') {
          while (i < len && text[i] !== '\n') i++;
        } else if (ch === '/' && text[i + 1] === '*') {
          i += 2;
          while (i + 1 < len && !(text[i] === '*' && text[i + 1] === '/')) i++;
          i += 2;
        } else {
          out += text[i++];
        }
      }
      // Quote bare identifier keys and strip trailing commas
      out = out.replace(/([{,]\s*)([A-Za-z_$][A-Za-z0-9_$]*)(\s*:)/g, '$1"$2"$3');
      out = out.replace(/,\s*([}\]])/g, '$1');
      return JSON.parse(out);
    },
  };

  // Bun.TOML (practical TOML parser: tables, nested tables, arrays, strings, numbers, bools, inline tables)
  bunApi.TOML = {
    parse(input) {
      const text = typeof input === 'string' ? input : Buffer.from(input).toString('utf8');
      const root = {};
      let target = root;
      function parseVal(raw) {
        const s = raw.trim();
        if (s === 'true') return true;
        if (s === 'false') return false;
        if ((s.startsWith('"') && s.endsWith('"')) || (s.startsWith("'") && s.endsWith("'"))) {
          return s.startsWith('"') ? JSON.parse(s) : s.slice(1, -1);
        }
        if (s.startsWith('[') && s.endsWith(']')) {
          const inner = s.slice(1, -1).trim();
          if (!inner) return [];
          const items = [];
          let cur = '', depth = 0, inQ = null;
          for (let i = 0; i < inner.length; i++) {
            const c = inner[i];
            if (inQ) {
              cur += c;
              if (c === '\\' && inQ === '"') { cur += inner[++i] || ''; }
              else if (c === inQ) inQ = null;
            } else if (c === '"' || c === "'") { inQ = c; cur += c; }
            else if (c === '[' || c === '{') { depth++; cur += c; }
            else if (c === ']' || c === '}') { depth--; cur += c; }
            else if (c === ',' && depth === 0) { if (cur.trim()) items.push(parseVal(cur)); cur = ''; }
            else cur += c;
          }
          if (cur.trim()) items.push(parseVal(cur));
          return items;
        }
        if (s.startsWith('{') && s.endsWith('}')) {
          const obj = {};
          const inner = s.slice(1, -1).trim();
          if (!inner) return obj;
          for (const part of inner.split(',')) {
            const eq = part.indexOf('=');
            if (eq !== -1) obj[part.slice(0, eq).trim().replace(/^["']|["']$/g, '')] = parseVal(part.slice(eq + 1));
          }
          return obj;
        }
        const cleaned = s.replace(/_/g, '');
        if (/^[+-]?\d+$/.test(cleaned)) return Number(cleaned);
        if (/^[+-]?\d+\.\d+(?:[eE][+-]?\d+)?$/.test(cleaned)) return Number(cleaned);
        return s;
      }
      for (const rawLine of text.split(/\r?\n/)) {
        let line = '';
        let inQ = null;
        for (let i = 0; i < rawLine.length; i++) {
          const c = rawLine[i];
          if (inQ) {
            line += c;
            if (c === '\\' && inQ === '"') line += rawLine[++i] || '';
            else if (c === inQ) inQ = null;
          } else if (c === '"' || c === "'") { inQ = c; line += c; }
          else if (c === '#') break;
          else line += c;
        }
        line = line.trim();
        if (!line) continue;
        if (line.startsWith('[[') && line.endsWith(']]')) {
          const path = line.slice(2, -2).trim().split('.').map(p => p.trim().replace(/^["']|["']$/g, ''));
          let cur = root;
          for (let i = 0; i < path.length - 1; i++) {
            if (!cur[path[i]]) cur[path[i]] = {};
            cur = cur[path[i]];
          }
          const last = path[path.length - 1];
          if (!Array.isArray(cur[last])) cur[last] = [];
          const entry = {};
          cur[last].push(entry);
          target = entry;
          continue;
        }
        if (line.startsWith('[') && line.endsWith(']')) {
          const path = line.slice(1, -1).trim().split('.').map(p => p.trim().replace(/^["']|["']$/g, ''));
          let cur = root;
          for (const seg of path) {
            if (!cur[seg]) cur[seg] = {};
            cur = cur[seg];
          }
          target = cur;
          continue;
        }
        const eq = line.indexOf('=');
        if (eq !== -1) {
          const key = line.slice(0, eq).trim().replace(/^["']|["']$/g, '');
          target[key] = parseVal(line.slice(eq + 1));
        }
      }
      return root;
    },
  };

  // Bun.spawnSync backed by native child_process.spawnSync
  bunApi.spawnSync = function spawnSync(cmd, opts) {
    let argv, options;
    if (Array.isArray(cmd)) { argv = cmd; options = opts || {}; }
    else if (cmd && typeof cmd === 'object' && Array.isArray(cmd.cmd)) { argv = cmd.cmd; options = cmd; }
    else throw new TypeError('Bun.spawnSync expects a command array or options object with cmd');
    const res = childProcess.spawnSync(argv[0], argv.slice(1), {
      cwd: options.cwd,
      env: options.env,
      input: options.stdin && ArrayBuffer.isView(options.stdin) ? options.stdin : undefined,
    });
    return {
      exitCode: res.status === null ? 1 : res.status,
      signalCode: res.signal,
      stdout: res.stdout || Buffer.alloc(0),
      stderr: res.stderr || Buffer.alloc(0),
      success: res.status === 0 && res.signal === null,
      pid: res.pid || 0,
    };
  };

  bunApi.allocUnsafe = function allocUnsafe(size) {
    return Buffer.allocUnsafe(size);
  };
  bunApi.concatArrayBuffers = function concatArrayBuffers(chunks) {
    let total = 0;
    const views = [];
    for (const c of chunks) {
      const v = c instanceof ArrayBuffer ? new Uint8Array(c) : new Uint8Array(c.buffer, c.byteOffset, c.byteLength);
      views.push(v);
      total += v.byteLength;
    }
    const out = new Uint8Array(total);
    let offset = 0;
    for (const v of views) { out.set(v, offset); offset += v.byteLength; }
    return out.buffer;
  };

  async function collectStream(stream) {
    const chunks = [];
    if (stream && typeof stream.getReader === 'function') {
      const reader = stream.getReader();
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        if (value !== undefined) chunks.push(value);
      }
    } else if (stream && Symbol.asyncIterator in stream) {
      for await (const chunk of stream) chunks.push(chunk);
    }
    return chunks;
  }
  bunApi.readableStreamToArray = collectStream;
  bunApi.readableStreamToBytes = async function readableStreamToBytes(stream) {
    const chunks = await collectStream(stream);
    return new Uint8Array(bunApi.concatArrayBuffers(chunks.map(c => typeof c === 'string' ? Buffer.from(c) : c)));
  };
  bunApi.readableStreamToArrayBuffer = async function readableStreamToArrayBuffer(stream) {
    const bytes = await bunApi.readableStreamToBytes(stream);
    return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
  };
  bunApi.readableStreamToText = async function readableStreamToText(stream) {
    const bytes = await bunApi.readableStreamToBytes(stream);
    return Buffer.from(bytes).toString('utf8');
  };
  bunApi.readableStreamToJSON = async function readableStreamToJSON(stream) {
    return JSON.parse(await bunApi.readableStreamToText(stream));
  };

  // ---- Bun.stripANSI ----
  bunApi.stripANSI = function stripANSI(str) {
    return String(str).replace(/\x1b\[[0-?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/g, '');
  };

  // ---- Bun.randomUUIDv7 ----
  bunApi.randomUUIDv7 = function randomUUIDv7(encoding, timestamp) {
    if (typeof encoding === 'number') { timestamp = encoding; encoding = 'hex'; }
    const enc = encoding || 'hex';
    const ms = timestamp !== undefined ? Number(timestamp) : Date.now();
    const bytes = cryptoApi.randomBytes(16);
    const msBig = BigInt(Math.max(0, Math.floor(ms)));
    bytes[0] = Number((msBig >> 40n) & 0xffn);
    bytes[1] = Number((msBig >> 32n) & 0xffn);
    bytes[2] = Number((msBig >> 24n) & 0xffn);
    bytes[3] = Number((msBig >> 16n) & 0xffn);
    bytes[4] = Number((msBig >> 8n) & 0xffn);
    bytes[5] = Number(msBig & 0xffn);
    bytes[6] = (bytes[6] & 0x0f) | 0x70;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    if (enc === 'buffer') return Buffer.from(bytes);
    if (enc === 'base64') return Buffer.from(bytes).toString('base64');
    if (enc === 'base64url') return Buffer.from(bytes).toString('base64url');
    const hex = Buffer.from(bytes).toString('hex');
    return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
  };

  // ---- Bun.Cookie & Bun.CookieMap (RFC 6265) ----
  const COOKIE_NAME_RE = /^[^\x00-\x20\x7f()<>@,;:\\"\/\[\]?={}]+$/;
  const COOKIE_VALUE_RE = /^[^\x00-\x1f\x7f";,\\]*$/;
  class Cookie {
    constructor(nameOrOpts, value, options) {
      let opts;
      if (nameOrOpts && typeof nameOrOpts === 'object' && !(nameOrOpts instanceof Cookie)) {
        opts = nameOrOpts;
      } else if (nameOrOpts instanceof Cookie) {
        opts = {
          name: nameOrOpts.name, value: nameOrOpts.value, domain: nameOrOpts.domain,
          path: nameOrOpts.path, expires: nameOrOpts.expires, maxAge: nameOrOpts.maxAge,
          secure: nameOrOpts.secure, httpOnly: nameOrOpts.httpOnly, sameSite: nameOrOpts.sameSite,
          partitioned: nameOrOpts.partitioned,
        };
      } else {
        opts = { ...(options || {}), name: nameOrOpts, value: value === undefined ? '' : value };
      }
      const name = String(opts.name ?? '');
      if (!name || !COOKIE_NAME_RE.test(name)) throw new TypeError(`Invalid cookie name: ${JSON.stringify(name)}`);
      const val = String(opts.value ?? '');
      if (!COOKIE_VALUE_RE.test(val)) throw new TypeError(`Invalid cookie value`);
      this.name = name;
      this.value = val;
      this.domain = opts.domain != null ? String(opts.domain) : null;
      this.path = opts.path != null ? String(opts.path) : '/';
      if (opts.expires !== undefined && opts.expires !== null) {
        const exp = opts.expires;
        if (exp instanceof Date) {
          if (Number.isNaN(exp.getTime())) throw new TypeError('expires must be a valid Date (or Number)');
          this.expires = new Date(exp.getTime());
        } else if (typeof exp === 'number') {
          if (!Number.isFinite(exp)) throw new TypeError('expires must be a valid Number');
          this.expires = new Date(exp * 1000);
        } else if (typeof exp === 'string') {
          const d = new Date(exp);
          if (Number.isNaN(d.getTime())) throw new TypeError('Invalid cookie expiration date');
          this.expires = d;
        } else {
          const repr = Array.isArray(exp)
            ? `[ ${exp.join(', ')} ]`
            : (typeof exp === 'boolean' ? String(exp) : String(exp));
          throw new TypeError(`The argument 'expires' Invalid expires value. Must be a Date or a number. Received ${repr}`);
        }
      } else {
        this.expires = undefined;
      }
      this.maxAge = opts.maxAge != null ? Number(opts.maxAge) : undefined;
      this.secure = Boolean(opts.secure);
      this.httpOnly = Boolean(opts.httpOnly);
      this.partitioned = Boolean(opts.partitioned);
      const ss = opts.sameSite != null ? String(opts.sameSite).toLowerCase() : 'lax';
      if (ss !== 'strict' && ss !== 'lax' && ss !== 'none') throw new TypeError("Invalid sameSite value. Must be 'strict', 'lax', or 'none'");
      this.sameSite = ss;
    }
    isExpired() {
      if (this.maxAge !== undefined && this.maxAge <= 0) return true;
      if (this.expires !== undefined && this.expires.getTime() <= Date.now()) return true;
      return false;
    }
    serialize() {
      let s = `${this.name}=${this.value}`;
      if (this.domain) s += `; Domain=${this.domain}`;
      if (this.path) s += `; Path=${this.path}`;
      if (this.expires) s += `; Expires=${this.expires.toUTCString()}`;
      if (this.maxAge !== undefined && Number.isFinite(this.maxAge)) s += `; Max-Age=${Math.floor(this.maxAge)}`;
      if (this.secure) s += '; Secure';
      if (this.httpOnly) s += '; HttpOnly';
      if (this.partitioned) s += '; Partitioned';
      if (this.sameSite) s += `; SameSite=${this.sameSite[0].toUpperCase()}${this.sameSite.slice(1)}`;
      return s;
    }
    toString() { return this.serialize(); }
    toJSON() {
      const out = { name: this.name, value: this.value, path: this.path, secure: this.secure, httpOnly: this.httpOnly, sameSite: this.sameSite, partitioned: this.partitioned };
      if (this.domain !== null) out.domain = this.domain;
      if (this.expires !== undefined) out.expires = this.expires;
      if (this.maxAge !== undefined) out.maxAge = this.maxAge;
      return out;
    }
    static parse(cookieStr) {
      const str = String(cookieStr || '').trim();
      const parts = str.split(';').map(p => p.trim()).filter(Boolean);
      if (parts.length === 0) throw new TypeError('Empty cookie string');
      const eq = parts[0].indexOf('=');
      if (eq <= 0) throw new TypeError('Invalid cookie string');
      const opts = { name: parts[0].slice(0, eq).trim(), value: parts[0].slice(eq + 1).trim() };
      for (let i = 1; i < parts.length; i++) {
        const aEq = parts[i].indexOf('=');
        const k = (aEq >= 0 ? parts[i].slice(0, aEq) : parts[i]).trim().toLowerCase();
        const v = aEq >= 0 ? parts[i].slice(aEq + 1).trim() : '';
        if (k === 'domain') opts.domain = v;
        else if (k === 'path') opts.path = v;
        else if (k === 'expires') opts.expires = new Date(v);
        else if (k === 'max-age') opts.maxAge = Number(v);
        else if (k === 'secure') opts.secure = true;
        else if (k === 'httponly') opts.httpOnly = true;
        else if (k === 'partitioned') opts.partitioned = true;
        else if (k === 'samesite') opts.sameSite = v.toLowerCase();
      }
      return new Cookie(opts);
    }
    static from(name, value, options) { return new Cookie(name, value, options); }
  }

  class CookieMap {
    constructor(init) {
      this._map = new Map();
      this._changes = new Map();
      if (typeof init === 'string') {
        for (const pair of init.split(';')) {
          const t = pair.trim();
          if (!t) continue;
          const eq = t.indexOf('=');
          if (eq > 0) this._map.set(t.slice(0, eq).trim(), t.slice(eq + 1).trim());
        }
      } else if (Array.isArray(init)) {
        for (const [k, v] of init) this._map.set(String(k), String(v));
      } else if (init && typeof init === 'object') {
        for (const [k, v] of Object.entries(init)) this._map.set(k, String(v));
      }
    }
    get size() { return this._map.size; }
    get(name) { return this._map.get(String(name)) ?? null; }
    has(name) { return this._map.has(String(name)); }
    set(nameOrCookie, value, options) {
      if (nameOrCookie instanceof Cookie) {
        this._map.set(nameOrCookie.name, nameOrCookie.value);
        this._changes.set(nameOrCookie.name, nameOrCookie);
      } else if (nameOrCookie && typeof nameOrCookie === 'object') {
        const c = new Cookie(nameOrCookie);
        this._map.set(c.name, c.value);
        this._changes.set(c.name, c);
      } else {
        const c = new Cookie(String(nameOrCookie), String(value ?? ''), options);
        this._map.set(c.name, c.value);
        this._changes.set(c.name, c);
      }
    }
    delete(nameOrOpts, options) {
      const name = typeof nameOrOpts === 'object' && nameOrOpts ? String(nameOrOpts.name) : String(nameOrOpts);
      const opts = typeof nameOrOpts === 'object' && nameOrOpts ? nameOrOpts : (options || {});
      this._map.delete(name);
      this._changes.set(name, new Cookie({ ...opts, name, value: '', maxAge: 0, expires: new Date(0) }));
    }
    toJSON() {
      const out = {};
      for (const [k, v] of this._map.entries()) out[k] = v;
      return out;
    }
    toSetCookieHeaders() {
      const out = [];
      for (const c of this._changes.values()) out.push(c.serialize());
      return out;
    }
    entries() { return this._map.entries(); }
    keys() { return this._map.keys(); }
    values() { return this._map.values(); }
    forEach(fn, thisArg) { this._map.forEach((v, k) => fn.call(thisArg, v, k, this)); }
    [Symbol.iterator]() { return this._map.entries(); }
  }
  bunApi.Cookie = Cookie;
  bunApi.CookieMap = CookieMap;

  // ---- Bun.inspect.table ----
  bunApi.inspect.table = function table(tabularData, properties) {
    if (!Array.isArray(tabularData) || tabularData.length === 0) return '';
    const rows = tabularData.map((row, idx) => {
      if (row && typeof row === 'object') return { '(index)': idx, ...row };
      return { '(index)': idx, Values: row };
    });
    const cols = properties && Array.isArray(properties)
      ? ['(index)', ...properties]
      : Array.from(new Set(rows.flatMap(r => Object.keys(r))));
    const widths = cols.map(c => Math.max(c.length, ...rows.map(r => String(r[c] ?? '').length)));
    const sep = (l, m, r, f) => l + widths.map(w => f.repeat(w + 2)).join(m) + r;
    const fmtRow = vals => '│ ' + vals.map((v, i) => String(v).padEnd(widths[i])).join(' │ ') + ' │';
    const lines = [
      sep('┌', '┬', '┐', '─'),
      fmtRow(cols),
      sep('├', '┼', '┤', '─'),
      ...rows.map(r => fmtRow(cols.map(c => r[c] === undefined ? '' : String(r[c])))),
      sep('└', '┴', '┘', '─'),
    ];
    return lines.join('\n') + '\n';
  };

  // ---- Bun.ArrayBufferSink ----
  class ArrayBufferSink {
    constructor() {
      this._chunks = [];
      this._asUint8Array = false;
    }
    start(opts) {
      this._asUint8Array = Boolean(opts && opts.asUint8Array);
      this._chunks = [];
    }
    write(chunk) {
      if (typeof chunk === 'string') {
        const b = Buffer.from(chunk, 'utf8');
        this._chunks.push(new Uint8Array(b));
        return b.byteLength;
      }
      if (chunk instanceof ArrayBuffer) {
        this._chunks.push(new Uint8Array(chunk.slice(0)));
        return chunk.byteLength;
      }
      if (ArrayBuffer.isView(chunk)) {
        const u = new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength);
        this._chunks.push(new Uint8Array(u));
        return u.byteLength;
      }
      throw new TypeError('ArrayBufferSink.write expects string, ArrayBuffer, or ArrayBufferView');
    }
    flush() {
      const ab = bunApi.concatArrayBuffers(this._chunks);
      this._chunks = [];
      return this._asUint8Array ? new Uint8Array(ab) : ab;
    }
    end() {
      return this.flush();
    }
  }
  bunApi.ArrayBufferSink = ArrayBufferSink;

  // ---- Bun.peek ----
  function peek(val) {
    return val;
  }
  peek.status = function status(val) {
    return (val && typeof val.then === 'function') ? 'pending' : 'fulfilled';
  };
  bunApi.peek = peek;

  // ---- Bun.$ shell template tag ----
  function shellEscape(str) {
    const s = String(str);
    if (s.length === 0) return "''";
    if (/^[a-zA-Z0-9_./:@%+=,-]+$/.test(s)) return s;
    return "'" + s.replace(/'/g, "'\\''") + "'";
  }
  class ShellError extends Error {
    constructor(res) {
      super(`Failed with exit code ${res.exitCode}`);
      this.name = 'ShellError';
      this.exitCode = res.exitCode;
      this.stdout = res.stdout;
      this.stderr = res.stderr;
    }
    text(enc) { return this.stdout.toString(enc || 'utf8'); }
    json() { return JSON.parse(this.text()); }
    bytes() { return new Uint8Array(this.stdout); }
  }
  function createShell(defaults) {
    const baseOpts = {
      cwd: defaults && defaults.cwd,
      env: defaults && defaults.env,
      throws: defaults && defaults.throws !== undefined ? defaults.throws : true,
      quiet: defaults && defaults.quiet !== undefined ? defaults.quiet : false,
    };
    function buildCmd(strings, values) {
      if (typeof strings === 'string') return strings;
      let out = '';
      for (let i = 0; i < strings.length; i++) {
        out += strings[i];
        if (i < values.length) {
          const v = values[i];
          if (v && typeof v === 'object' && typeof v.raw === 'string') out += v.raw;
          else if (Buffer.isBuffer(v)) out += shellEscape(v.toString('utf8'));
          else if (v instanceof Uint8Array) out += shellEscape(Buffer.from(v).toString('utf8'));
          else if (v && typeof v === 'object' && Buffer.isBuffer(v.stdout) && typeof v.text === 'function') out += shellEscape(v.text());
          else if (Array.isArray(v)) out += v.map(shellEscape).join(' ');
          else if (v !== null && v !== undefined) out += shellEscape(v);
        }
      }
      return out;
    }
    function makeShellPromise(cmd) {
      const state = {
        cwd: baseOpts.cwd,
        env: baseOpts.env,
        throws: baseOpts.throws,
        quiet: baseOpts.quiet,
        ran: false,
        result: null,
      };
      function execOnce() {
        if (state.ran) return state.result;
        state.ran = true;
        const isWin = globalThis.process && globalThis.process.platform === 'win32';
        const shellExe = isWin ? ((globalThis.process.env && globalThis.process.env.COMSPEC) || 'cmd.exe') : '/bin/sh';
        const shellArgs = isWin ? ['/d', '/s', '/c', cmd] : ['-c', cmd];
        const r = childProcess.spawnSync(shellExe, shellArgs, {
          cwd: state.cwd,
          env: state.env,
          stdio: 'pipe',
        });
        const stdout = r.stdout ? (Buffer.isBuffer(r.stdout) ? r.stdout : Buffer.from(r.stdout)) : Buffer.alloc(0);
        const stderr = r.stderr ? (Buffer.isBuffer(r.stderr) ? r.stderr : Buffer.from(r.stderr)) : Buffer.alloc(0);
        const exitCode = r.status === null ? 1 : r.status;
        if (!state.quiet) {
          if (stdout.length > 0 && globalThis.process && globalThis.process.stdout) globalThis.process.stdout.write(stdout);
          if (stderr.length > 0 && globalThis.process && globalThis.process.stderr) globalThis.process.stderr.write(stderr);
        }
        const outObj = {
          exitCode,
          stdout,
          stderr,
          text(enc) { return stdout.toString(enc || 'utf8'); },
          json() { return JSON.parse(stdout.toString('utf8')); },
          bytes() { return new Uint8Array(stdout); },
          arrayBuffer() { return stdout.buffer.slice(stdout.byteOffset, stdout.byteOffset + stdout.byteLength); },
          blob() { return new Blob([stdout]); },
        };
        state.result = outObj;
        return outObj;
      }
      const sp = {
        cwd(dir) { state.cwd = dir; return sp; },
        env(e) { state.env = e; return sp; },
        quiet(q = true) { state.quiet = Boolean(q); return sp; },
        nothrow() { state.throws = false; return sp; },
        throws(t) { state.throws = Boolean(t); return sp; },
        then(onFulfilled, onRejected) {
          return Promise.resolve().then(() => {
            const out = execOnce();
            if (state.throws && out.exitCode !== 0) throw new ShellError(out);
            return out;
          }).then(onFulfilled, onRejected);
        },
        catch(onRejected) { return sp.then(undefined, onRejected); },
        finally(onFinally) { return sp.then(v => { onFinally(); return v; }, e => { onFinally(); throw e; }); },
        async text(enc) { state.quiet = true; const out = await sp; return out.text(enc); },
        async json() { state.quiet = true; const out = await sp; return out.json(); },
        async bytes() { state.quiet = true; const out = await sp; return out.bytes(); },
        async arrayBuffer() { state.quiet = true; const out = await sp; return out.arrayBuffer(); },
        async blob() { state.quiet = true; const out = await sp; return out.blob(); },
        async *lines() {
          state.quiet = true;
          const out = await sp;
          const raw = out.text();
          if (!raw) return;
          const parts = raw.split(/\r?\n/);
          if (parts.length > 0 && parts[parts.length - 1] === '') parts.pop();
          for (const line of parts) yield line;
        },
      };
      return sp;
    }
    function $(strings, ...values) {
      return makeShellPromise(buildCmd(strings, values));
    }
    $.cwd = function cwd(dir) { baseOpts.cwd = dir; return $; };
    $.env = function env(e) { baseOpts.env = e; return $; };
    $.quiet = function quiet(q = true) { baseOpts.quiet = Boolean(q); return $; };
    $.nothrow = function nothrow() { baseOpts.throws = false; return $; };
    $.throws = function throws(t) { baseOpts.throws = Boolean(t); return $; };
    $.escape = shellEscape;
    $.braces = function braces(pattern) { return [String(pattern)]; };
    $.ShellError = ShellError;
    return $;
  }
  bunApi.$ = createShell({});

  // Real POSIX PTY-backed Bun.Terminal (#503) + Bun.spawn({ terminal })
  const ptyOpen = globalThis.__home_tool_pty_open;
  const ptyResize = globalThis.__home_tool_pty_resize;
  const ptySetRawMode = globalThis.__home_tool_pty_set_raw_mode;
  const ptyRead = globalThis.__home_tool_pty_read;
  const ptyWrite = globalThis.__home_tool_pty_write;
  const ptyClose = globalThis.__home_tool_pty_close;
  const ptySpawn = globalThis.__home_tool_pty_spawn;
  const ptyWait = globalThis.__home_tool_pty_wait;
  const ptyKill = globalThis.__home_tool_pty_kill;

  class Terminal {
    constructor(options = {}) {
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw new TypeError('Bun.Terminal options must be an object');
      }
      if (typeof ptyOpen !== 'function') throw new Error('POSIX PTY host is unavailable on this platform');
      const cols = options.cols !== undefined ? Number(options.cols) : 80;
      const rows = options.rows !== undefined ? Number(options.rows) : 24;
      if (!Number.isInteger(cols) || cols < 1 || cols > 65535) throw new RangeError('Terminal cols must be an integer in [1, 65535]');
      if (!Number.isInteger(rows) || rows < 1 || rows > 65535) throw new RangeError('Terminal rows must be an integer in [1, 65535]');
      const opened = ptyOpen(cols, rows);
      if (!opened) throw new Error('openpty() failed');
      this._masterFd = opened.masterFd;
      this._slaveFd = opened.slaveFd;
      this._slaveName = opened.slaveName || '';
      this._cols = opened.cols;
      this._rows = opened.rows;
      this._closed = false;
      this._raw = false;
      this._onData = typeof options.data === 'function' ? options.data : null;
      this._onExit = typeof options.exit === 'function' ? options.exit : null;
      this._onDrain = typeof options.drain === 'function' ? options.drain : null;
      this._timer = null;
      this._persistent = true;
      this._startPolling();
    }
    _startPolling() {
      if (this._timer !== null || this._closed) return;
      this._timer = setInterval(() => {
        if (this._closed || this._masterFd < 0) { this._stopPolling(); return; }
        let reads = 0;
        while (reads++ < 16) {
          const hex = ptyRead(this._masterFd);
          if (hex === null) break;
          if (hex === false) {
            this.close();
            break;
          }
          if (typeof hex === 'string' && hex.length > 0 && this._onData) {
            const bytes = Buffer.from(hex, 'hex');
            this._onData(this, new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength));
          }
        }
      }, 10);
      if (!this._persistent && this._timer && typeof this._timer.unref === 'function') this._timer.unref();
    }
    _stopPolling() {
      if (this._timer !== null) {
        clearInterval(this._timer);
        this._timer = null;
      }
    }
    get closed() { return this._closed; }
    get cols() { return this._cols; }
    get rows() { return this._rows; }
    get name() { return this._slaveName; }
    write(chunk) {
      if (this._closed || this._masterFd < 0) return 0;
      const n = ptyWrite(this._masterFd, chunk);
      if (n > 0 && this._onDrain) this._onDrain(this);
      return n < 0 ? 0 : n;
    }
    resize(cols, rows) {
      if (this._closed || this._masterFd < 0) return;
      cols = Number(cols); rows = Number(rows);
      if (!Number.isInteger(cols) || cols < 1 || cols > 65535 || !Number.isInteger(rows) || rows < 1 || rows > 65535) {
        throw new RangeError('Terminal resize dimensions must be integers in [1, 65535]');
      }
      if (ptyResize(this._masterFd, cols, rows)) {
        this._cols = cols;
        this._rows = rows;
      }
    }
    setRawMode(flag) {
      if (this._closed || this._masterFd < 0) return;
      const targetFd = this._slaveFd >= 0 ? this._slaveFd : this._masterFd;
      if (ptySetRawMode(targetFd, Boolean(flag))) this._raw = Boolean(flag);
    }
    ref() {
      this._persistent = true;
      if (this._timer && typeof this._timer.ref === 'function') this._timer.ref();
      return this;
    }
    unref() {
      this._persistent = false;
      if (this._timer && typeof this._timer.unref === 'function') this._timer.unref();
      return this;
    }
    close() {
      if (this._closed) return;
      this._closed = true;
      this._stopPolling();
      if (this._slaveFd >= 0) { ptyClose(this._slaveFd); this._slaveFd = -1; }
      if (this._masterFd >= 0) { ptyClose(this._masterFd); this._masterFd = -1; }
      if (this._onExit) this._onExit(this, 0, null);
    }
    [Symbol.dispose]() { this.close(); }
    async [Symbol.asyncDispose]() { this.close(); }
  }
  bunApi.Terminal = Terminal;

  function spawnWithTerminal(argv, options) {
    if (typeof ptySpawn !== 'function') throw new Error('POSIX PTY spawn is unavailable on this platform');
    const ownsTerminal = !(options.terminal instanceof Terminal);
    const term = ownsTerminal ? new Terminal(typeof options.terminal === 'object' ? options.terminal : {}) : options.terminal;
    const pid = ptySpawn(JSON.stringify(argv.map(String)), options.cwd ? String(options.cwd) : '', term._slaveFd, term._masterFd);
    if (pid < 0) {
      if (ownsTerminal) term.close();
      throw new Error('Failed to spawn process in PTY');
    }
    // Close parent's copy of slaveFd so master gets EOF when child exits.
    if (term._slaveFd >= 0) { ptyClose(term._slaveFd); term._slaveFd = -1; }
    let exitCode = null;
    let killed = false;
    let resolveExited;
    const exited = new Promise((r) => { resolveExited = r; });
    const waitTimer = setInterval(() => {
      const res = ptyWait(pid);
      if (res !== null) {
        clearInterval(waitTimer);
        exitCode = res.exitCode;
        // Drain remaining bytes from PTY master before resolving exited.
        let drainReads = 0;
        while (drainReads++ < 32 && !term._closed && term._masterFd >= 0) {
          const hex = ptyRead(term._masterFd);
          if (!hex) break;
          if (term._onData) {
            const bytes = Buffer.from(hex, 'hex');
            term._onData(term, new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength));
          }
        }
        if (ownsTerminal) term.close();
        if (typeof options.onExit === 'function') options.onExit(proc, exitCode, null, null);
        resolveExited(exitCode);
      }
    }, 10);
    const proc = {
      pid,
      terminal: term,
      exited,
      get exitCode() { return exitCode; },
      get killed() { return killed; },
      kill(sig) {
        killed = true;
        const sigNum = typeof sig === 'number' ? sig : (sig === 'SIGKILL' ? 9 : 15);
        ptyKill(pid, sigNum);
      },
      ref() { term.ref(); },
      unref() { term.unref(); },
    };
    return proc;
  }
  globalThis.__home_tool_spawn_with_terminal = spawnWithTerminal;

  const prevSpawn = bunApi.spawn;
  bunApi.spawn = function spawn(cmd, opts) {
    let argv, options;
    if (Array.isArray(cmd)) { argv = cmd; options = opts || {}; }
    else if (cmd && typeof cmd === 'object' && Array.isArray(cmd.cmd)) { argv = cmd.cmd; options = cmd; }
    else if (typeof prevSpawn === 'function') return prevSpawn(cmd, opts);
    else throw new TypeError('Bun.spawn expects a command array or options object with cmd');

    if (options.terminal) return spawnWithTerminal(argv, options);
    if (typeof prevSpawn === 'function') return prevSpawn(cmd, opts);
    return bunApi.spawnSync(argv, options);
  };

  // Self-contained HTMLRewriter with zero external C library dependency (#199)
  function escapeHtmlText(str) {
    return String(str).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  }
  function escapeHtmlAttr(str) {
    return String(str).replace(/&/g, '&amp;').replace(/"/g, '&quot;');
  }
  const VOID_TAGS = new Set(['area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'param', 'source', 'track', 'wbr']);

  function matchSingleSelector(sel, tag, attrs) {
    const s = sel.trim();
    if (!s || s === '*') return true;
    let rest = s;
    const tagMatch = rest.match(/^[a-zA-Z][a-zA-Z0-9:-]*/);
    if (tagMatch) {
      if (tagMatch[0].toLowerCase() !== tag) return false;
      rest = rest.slice(tagMatch[0].length);
    }
    while (rest.length > 0) {
      if (rest[0] === '#') {
        const m = rest.match(/^#([a-zA-Z0-9_-]+)/);
        if (!m || attrs.get('id') !== m[1]) return false;
        rest = rest.slice(m[0].length);
      } else if (rest[0] === '.') {
        const m = rest.match(/^\.([a-zA-Z0-9_-]+)/);
        if (!m) return false;
        const classes = (attrs.get('class') || '').split(/\s+/);
        if (!classes.includes(m[1])) return false;
        rest = rest.slice(m[0].length);
      } else if (rest[0] === '[') {
        const end = rest.indexOf(']');
        if (end === -1) return false;
        const inner = rest.slice(1, end).trim();
        rest = rest.slice(end + 1);
        const eq = inner.indexOf('=');
        if (eq === -1) {
          if (!attrs.has(inner.toLowerCase())) return false;
        } else {
          let op = '=';
          let keyEnd = eq;
          if ('^$*~|'.includes(inner[eq - 1])) { op = inner[eq - 1] + '='; keyEnd = eq - 1; }
          const key = inner.slice(0, keyEnd).trim().toLowerCase();
          let val = inner.slice(eq + 1).trim();
          if ((val.startsWith('"') && val.endsWith('"')) || (val.startsWith("'") && val.endsWith("'"))) val = val.slice(1, -1);
          if (!attrs.has(key)) return false;
          const actual = attrs.get(key);
          if (op === '=' && actual !== val) return false;
          if (op === '^=' && !actual.startsWith(val)) return false;
          if (op === '$=' && !actual.endsWith(val)) return false;
          if (op === '*=' && !actual.includes(val)) return false;
        }
      } else {
        return false;
      }
    }
    return true;
  }

  function matchSelectorList(selector, stack, tag, attrs) {
    const groups = selector.split(',');
    for (let g = 0; g < groups.length; g++) {
      const expr = groups[g].trim();
      if (!expr) continue;
      if (expr.includes('>')) {
        const parts = expr.split('>').map((p) => p.trim());
        if (!matchSingleSelector(parts[parts.length - 1], tag, attrs)) continue;
        let ok = true;
        let idx = stack.length - 1;
        for (let p = parts.length - 2; p >= 0; p--) {
          if (idx < 0 || !matchSingleSelector(parts[p], stack[idx].tag, stack[idx].attrs)) { ok = false; break; }
          idx--;
        }
        if (ok) return true;
      } else if (/\s+/.test(expr)) {
        const parts = expr.split(/\s+/);
        if (!matchSingleSelector(parts[parts.length - 1], tag, attrs)) continue;
        let idx = stack.length - 1;
        let p = parts.length - 2;
        while (p >= 0 && idx >= 0) {
          if (matchSingleSelector(parts[p], stack[idx].tag, stack[idx].attrs)) p--;
          idx--;
        }
        if (p < 0) return true;
      } else if (matchSingleSelector(expr, tag, attrs)) {
        return true;
      }
    }
    return false;
  }

  function parseHtmlAttrs(raw) {
    const attrs = new Map();
    const re = /([a-zA-Z_:][a-zA-Z0-9_.:-]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
    let m;
    while ((m = re.exec(raw)) !== null) {
      const k = m[1].toLowerCase();
      const v = m[2] !== undefined ? m[2] : (m[3] !== undefined ? m[3] : (m[4] !== undefined ? m[4] : ''));
      attrs.set(k, v);
    }
    return attrs;
  }

  function rewriteHtmlString(html, elementHandlers, docHandlers) {
    let out = '';
    const stack = [];
    let pos = 0;
    const len = html.length;
    const fmt = (content, opts) => (opts && opts.html ? String(content) : escapeHtmlText(content));

    while (pos < len) {
      const lt = html.indexOf('<', pos);
      if (lt === -1) {
        const text = html.slice(pos);
        pos = len;
        if (!stack.some((f) => f.dropInner)) {
          let emitted = text;
          const chunk = {
            text,
            lastInTextNode: true,
            removed: false,
            _before: '',
            _after: '',
            _replaced: null,
            before(c, o) { this._before += fmt(c, o); return this; },
            after(c, o) { this._after += fmt(c, o); return this; },
            replace(c, o) { this._replaced = fmt(c, o); this.removed = true; return this; },
            remove() { this._replaced = ''; this.removed = true; return this; },
          };
          for (const f of stack) {
            for (const h of f.handlers) if (typeof h.text === 'function') h.text(chunk);
          }
          for (const dh of docHandlers) if (typeof dh.text === 'function') dh.text(chunk);
          out += chunk._before + (chunk._replaced !== null ? chunk._replaced : emitted) + chunk._after;
        }
        break;
      }
      if (lt > pos) {
        const text = html.slice(pos, lt);
        pos = lt;
        if (!stack.some((f) => f.dropInner)) {
          const chunk = {
            text,
            lastInTextNode: true,
            removed: false,
            _before: '',
            _after: '',
            _replaced: null,
            before(c, o) { this._before += fmt(c, o); return this; },
            after(c, o) { this._after += fmt(c, o); return this; },
            replace(c, o) { this._replaced = fmt(c, o); this.removed = true; return this; },
            remove() { this._replaced = ''; this.removed = true; return this; },
          };
          for (const f of stack) {
            for (const h of f.handlers) if (typeof h.text === 'function') h.text(chunk);
          }
          for (const dh of docHandlers) if (typeof dh.text === 'function') dh.text(chunk);
          out += chunk._before + (chunk._replaced !== null ? chunk._replaced : text) + chunk._after;
        }
      }
      // Comment
      if (html.startsWith('<!--', pos)) {
        const end = html.indexOf('-->', pos + 4);
        const closePos = end === -1 ? len : end + 3;
        const body = end === -1 ? html.slice(pos + 4) : html.slice(pos + 4, end);
        pos = closePos;
        if (!stack.some((f) => f.dropInner)) {
          const comment = {
            text: body,
            removed: false,
            _before: '',
            _after: '',
            _replaced: null,
            before(c, o) { this._before += fmt(c, o); return this; },
            after(c, o) { this._after += fmt(c, o); return this; },
            replace(c, o) { this._replaced = fmt(c, o); this.removed = true; return this; },
            remove() { this._replaced = ''; this.removed = true; return this; },
          };
          for (const f of stack) {
            for (const h of f.handlers) if (typeof h.comments === 'function') h.comments(comment);
          }
          for (const dh of docHandlers) if (typeof dh.comments === 'function') dh.comments(comment);
          out += comment._before + (comment._replaced !== null ? comment._replaced : `<!--${comment.text}-->`) + comment._after;
        }
        continue;
      }
      // Doctype
      if (/^<!doctype\b/i.test(html.slice(pos, pos + 12))) {
        const gt = html.indexOf('>', pos);
        const raw = gt === -1 ? html.slice(pos) : html.slice(pos, gt + 1);
        pos = gt === -1 ? len : gt + 1;
        const dt = { name: 'html', publicId: null, systemId: null };
        for (const dh of docHandlers) if (typeof dh.doctype === 'function') dh.doctype(dt);
        out += raw;
        continue;
      }
      const gt = html.indexOf('>', pos);
      if (gt === -1) {
        out += html.slice(pos);
        break;
      }
      const rawTag = html.slice(pos + 1, gt);
      pos = gt + 1;

      // Closing tag
      if (rawTag.startsWith('/')) {
        const closeName = rawTag.slice(1).trim().toLowerCase();
        let matchIdx = -1;
        for (let i = stack.length - 1; i >= 0; i--) {
          if (stack[i].origTag === closeName) { matchIdx = i; break; }
        }
        if (matchIdx !== -1) {
          while (stack.length - 1 >= matchIdx) {
            const frame = stack.pop();
            const suppressed = stack.some((f) => f.dropInner);
            if (!suppressed) {
              if (frame.endTagHandlers.length > 0 && !frame.removeAll && !frame.keepContentOnly) {
                const endTag = {
                  name: frame.tag,
                  _before: '',
                  _after: '',
                  _removed: false,
                  before(c, o) { this._before += fmt(c, o); return this; },
                  after(c, o) { this._after += fmt(c, o); return this; },
                  remove() { this._removed = true; return this; },
                };
                for (const fn of frame.endTagHandlers) fn(endTag);
                out += frame.append + endTag._before + (endTag._removed ? '' : `</${endTag.name}>`) + endTag._after + frame.after;
              } else if (frame.removeAll) {
                out += frame.after;
              } else if (frame.keepContentOnly) {
                out += frame.append + frame.after;
              } else {
                out += frame.append + `</${frame.tag}>` + frame.after;
              }
            }
          }
        } else if (!stack.some((f) => f.dropInner)) {
          out += `</${closeName}>`;
        }
        continue;
      }

      // Opening tag
      const selfClosing = rawTag.endsWith('/');
      const cleanRaw = selfClosing ? rawTag.slice(0, -1).trim() : rawTag.trim();
      const spaceIdx = cleanRaw.search(/\s/);
      const origTag = (spaceIdx === -1 ? cleanRaw : cleanRaw.slice(0, spaceIdx)).toLowerCase();
      const attrRaw = spaceIdx === -1 ? '' : cleanRaw.slice(spaceIdx + 1);
      const attrs = parseHtmlAttrs(attrRaw);
      const isVoid = selfClosing || VOID_TAGS.has(origTag);

      const matched = [];
      for (let i = 0; i < elementHandlers.length; i++) {
        if (matchSelectorList(elementHandlers[i].selector, stack, origTag, attrs)) {
          matched.push(elementHandlers[i].handlers);
        }
      }

      const frame = {
        origTag,
        tag: origTag,
        attrs,
        handlers: matched,
        before: '',
        after: '',
        prepend: '',
        append: '',
        innerReplacement: null,
        removeAll: false,
        keepContentOnly: false,
        dropInner: false,
        endTagHandlers: [],
      };

      const suppressed = stack.some((f) => f.dropInner);
      if (!suppressed && matched.length > 0) {
        const el = {
          get tagName() { return frame.tag; },
          set tagName(v) { frame.tag = String(v); },
          get removed() { return frame.removeAll || frame.keepContentOnly; },
          selfClosing: isVoid,
          namespaceURI: 'http://www.w3.org/1999/xhtml',
          get attributes() { return frame.attrs.entries(); },
          getAttribute(name) { const k = String(name).toLowerCase(); return frame.attrs.has(k) ? frame.attrs.get(k) : null; },
          hasAttribute(name) { return frame.attrs.has(String(name).toLowerCase()); },
          setAttribute(name, val) { frame.attrs.set(String(name).toLowerCase(), String(val)); return this; },
          removeAttribute(name) { frame.attrs.delete(String(name).toLowerCase()); return this; },
          before(c, o) { frame.before += fmt(c, o); return this; },
          after(c, o) { frame.after += fmt(c, o); return this; },
          prepend(c, o) { frame.prepend += fmt(c, o); return this; },
          append(c, o) { frame.append += fmt(c, o); return this; },
          setInnerContent(c, o) { frame.innerReplacement = fmt(c, o); frame.dropInner = true; return this; },
          replace(c, o) { frame.before += fmt(c, o); frame.removeAll = true; frame.dropInner = true; return this; },
          remove() { frame.removeAll = true; frame.dropInner = true; return this; },
          removeAndKeepContent() { frame.keepContentOnly = true; return this; },
          onEndTag(cb) { if (typeof cb === 'function') frame.endTagHandlers.push(cb); },
        };
        for (const h of matched) if (typeof h.element === 'function') h.element(el);
      }

      if (!suppressed) {
        let openHtml = '';
        if (!frame.removeAll && !frame.keepContentOnly) {
          openHtml = `<${frame.tag}`;
          for (const [k, v] of frame.attrs.entries()) {
            openHtml += ` ${k}="${escapeHtmlAttr(v)}"`;
          }
          openHtml += selfClosing ? '/>' : '>';
        }
        out += frame.before + openHtml + frame.prepend;
        if (frame.innerReplacement !== null && !frame.removeAll) {
          out += frame.innerReplacement;
        }
        if (isVoid) {
          out += frame.append + frame.after;
        }
      }
      if (!isVoid) stack.push(frame);
    }

    const docEnd = {
      _append: '',
      append(c, o) { this._append += fmt(c, o); return this; },
    };
    for (const dh of docHandlers) if (typeof dh.end === 'function') dh.end(docEnd);
    out += docEnd._append;
    return out;
  }

  class HTMLRewriter {
    constructor() {
      this._elementHandlers = [];
      this._docHandlers = [];
    }
    on(selector, handlers) {
      if (typeof selector !== 'string') throw new TypeError('HTMLRewriter selector must be a string');
      if (!handlers || typeof handlers !== 'object') throw new TypeError('HTMLRewriter handlers must be an object');
      this._elementHandlers.push({ selector, handlers });
      return this;
    }
    onDocument(handlers) {
      if (!handlers || typeof handlers !== 'object') throw new TypeError('HTMLRewriter document handlers must be an object');
      this._docHandlers.push(handlers);
      return this;
    }
    transform(input) {
      const elemHandlers = this._elementHandlers.slice();
      const docHandlers = this._docHandlers.slice();
      if (typeof input === 'string') {
        return rewriteHtmlString(input, elemHandlers, docHandlers);
      }
      if (input instanceof ArrayBuffer || ArrayBuffer.isView(input)) {
        const bytes = input instanceof ArrayBuffer ? new Uint8Array(input) : new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
        const rewritten = rewriteHtmlString(Buffer.from(bytes).toString('utf8'), elemHandlers, docHandlers);
        return Buffer.from(rewritten, 'utf8');
      }
      if (input && typeof input === 'object' && typeof input.text === 'function') {
        const RespCtor = globalThis.Response;
        const status = typeof input.status === 'number' ? input.status : 200;
        const statusText = typeof input.statusText === 'string' ? input.statusText : '';
        const headers = new globalThis.Headers(input.headers);
        headers.delete('content-length');
        const stream = new globalThis.ReadableStream({
          async start(controller) {
            try {
              const rawText = await input.text();
              const transformed = rewriteHtmlString(rawText, elemHandlers, docHandlers);
              controller.enqueue(new TextEncoder().encode(transformed));
              controller.close();
            } catch (err) {
              controller.error(err);
            }
          },
        });
        return new RespCtor(stream, { status, statusText, headers });
      }
      throw new TypeError('HTMLRewriter.transform expects a Response, string, ArrayBuffer, or TypedArray');
    }
  }
  bunApi.HTMLRewriter = HTMLRewriter;
  globalThis.HTMLRewriter = HTMLRewriter;
};
