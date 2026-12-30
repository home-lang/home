// Lazy-loaded misc Node/Bun compat helpers (path.matchesGlob, util.styleText, Bun.CSRF, node:test/reporters, node:sea).
globalThis.__home_tool_init_misc_ext = function(deps) {
  'use strict';
  const { Buffer, builtins, argError, formatReceivedType, posixPath, win32Path, utilApi, origStripVT, assert, strict, AssertionError } = deps;
  const out = {};
  // ---- node:path matchesGlob ----
  function globToRegExp(pattern, isWin32) {
    const p = isWin32 ? pattern.replace(/\\/g, '/') : pattern;
    function compile(src) {
      let re = '';
      for (let i = 0; i < src.length; i++) {
        const ch = src[i];
        if (ch === '\\' && !isWin32 && i + 1 < src.length) {
          re += '\\' + src[++i];
        } else if (ch === '*') {
          if (src[i + 1] === '*') {
            if (src[i + 2] === '/') { re += '(?:.*/)?'; i += 2; }
            else { re += '.*'; i++; }
          } else {
            re += '[^/]*';
          }
        } else if (ch === '?') {
          re += '[^/]';
        } else if (ch === '[') {
          let j = i + 1;
          let cls = '[';
          if (j < src.length && (src[j] === '!' || src[j] === '^')) { cls += '^'; j++; }
          if (j < src.length && src[j] === ']') { cls += '\\]'; j++; }
          let closed = false;
          while (j < src.length) {
            if (src[j] === ']') { closed = true; break; }
            if (src[j] === '\\' && j + 1 < src.length) { cls += '\\' + src[++j]; j++; continue; }
            cls += src[j++];
          }
          if (closed) { re += cls + ']'; i = j; }
          else re += '\\[';
        } else if (ch === '{') {
          let depth = 1, j = i + 1, cur = '', parts = [];
          while (j < src.length && depth > 0) {
            if (src[j] === '{') { depth++; cur += '{'; }
            else if (src[j] === '}') { depth--; if (depth > 0) cur += '}'; }
            else if (src[j] === ',' && depth === 1) { parts.push(cur); cur = ''; }
            else cur += src[j];
            j++;
          }
          if (depth === 0) {
            parts.push(cur);
            re += '(?:' + parts.map(compile).join('|') + ')';
            i = j - 1;
          } else {
            re += '\\{';
          }
        } else if ('.+^$()|\\'.includes(ch)) {
          re += '\\' + ch;
        } else {
          re += ch;
        }
      }
      return re;
    }
    return new RegExp('^' + compile(p) + '$', isWin32 ? 'i' : '');
  }
  out.posixMatchesGlob = function matchesGlob(pathStr, pattern) {
    if (typeof pathStr !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string.');
    if (typeof pattern !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "pattern" argument must be of type string.');
    return globToRegExp(pattern, false).test(pathStr);
  };
  if (globalThis.__home_tool_test_mode === true && win32Path) {
    out.win32MatchesGlob = function matchesGlob(pathStr, pattern) {
      if (typeof pathStr !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string.');
      if (typeof pattern !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "pattern" argument must be of type string.');
      return globToRegExp(pattern, true).test(pathStr.replace(/\\/g, '/'));
    };
  }
  if (typeof posixPath.toNamespacedPath !== 'function') {
    posixPath.toNamespacedPath = function toNamespacedPath(p) {
      return p;
    };
  }
  if (typeof posixPath._makeLong !== 'function') {
    posixPath._makeLong = posixPath.toNamespacedPath;
  }

  if (typeof Error.captureStackTrace !== 'function') {
    Error.captureStackTrace = function captureStackTrace(targetObject, constructorOpt) {
      if (targetObject === null || (typeof targetObject !== 'object' && typeof targetObject !== 'function')) {
        throw new TypeError('targetObject must be an object');
      }
      const holder = new Error();
      let stack = typeof holder.stack === 'string' ? holder.stack : '';
      if (typeof constructorOpt === 'function' && constructorOpt.name && stack) {
        const lines = stack.split('\n');
        const idx = lines.findIndex(line => line.includes(constructorOpt.name));
        if (idx >= 0) stack = lines.slice(idx + 1).join('\n');
      }
      const desc = Object.create(null);
      desc.value = stack;
      desc.writable = true;
      desc.enumerable = false;
      desc.configurable = true;
      Object.defineProperty(targetObject, 'stack', desc);
    };
  }

  let callTrackerExiting = false;
  let callTrackerExitHooked = false;
  function noop() {}
  class CallTracker {
    constructor() {
      this._calls = [];
      this._byFn = new WeakMap();
      if (!callTrackerExitHooked && globalThis.process && typeof globalThis.process.prependListener === 'function') {
        callTrackerExitHooked = true;
        globalThis.process.prependListener('exit', () => { callTrackerExiting = true; });
      }
    }
    calls(fn, exact) {
      if (callTrackerExiting || (globalThis.process && globalThis.process._exiting)) {
        const err = new Error('Cannot call CallTracker.calls() during process exit');
        err.code = 'ERR_UNAVAILABLE_DURING_EXIT';
        throw err;
      }
      if (typeof fn === 'number') { exact = fn; fn = noop; }
      else if (fn === undefined) { fn = noop; }
      else if (typeof fn !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function');
      const expected = exact === undefined ? 1 : exact;
      if (typeof expected !== 'number') argError('ERR_INVALID_ARG_TYPE', 'The "exact" argument must be of type number');
      if (!Number.isInteger(expected) || expected < 1) argError('ERR_OUT_OF_RANGE', 'The value of "exact" is out of range. It must be >= 1', true);
      const name = (fn && typeof fn.name === 'string' && fn.name) ? fn.name : 'noop';
      const entry = { name, expected, actual: 0, calls: [], stack: new Error().stack };
      this._calls.push(entry);
      const handler = Object.create(null);
      handler.apply = function apply(target, thisArg, argList) {
        entry.actual++;
        const frozenArgs = Object.freeze(Array.prototype.slice.call(argList));
        entry.calls.push(Object.freeze({ thisArg, arguments: frozenArgs }));
        return Reflect.apply(target, thisArg, argList);
      };
      const tracked = new Proxy(fn, handler);
      this._byFn.set(tracked, entry);
      return tracked;
    }
    getCalls(fn) {
      const entry = (fn && (typeof fn === 'function' || typeof fn === 'object')) ? this._byFn.get(fn) : undefined;
      if (!entry) argError('ERR_INVALID_ARG_VALUE', 'The argument "fn" must be a tracked function');
      return Object.freeze(entry.calls.slice());
    }
    report() {
      const out = [];
      for (let i = 0; i < this._calls.length; i++) {
        const c = this._calls[i];
        if (c.actual !== c.expected) {
          out.push({
            message: `Expected the ${c.name} function to be executed ${c.expected} time(s) but was executed ${c.actual} time(s).`,
            actual: c.actual,
            expected: c.expected,
            operator: c.name,
            stack: c.stack,
          });
        }
      }
      return out;
    }
    verify() {
      const Ctor = (assert && typeof assert.AssertionError === 'function') ? assert.AssertionError : AssertionError;
      const errors = this.report();
      if (errors.length === 1) {
        const opts = Object.create(null);
        opts.message = errors[0].message;
        opts.actual = errors[0].actual;
        opts.expected = errors[0].expected;
        opts.operator = errors[0].operator;
        throw new Ctor(opts);
      }
      if (errors.length > 1) {
        const opts = Object.create(null);
        opts.message = 'Functions were not called the expected number of times';
        opts.operator = 'CallTracker';
        throw new Ctor(opts);
      }
    }
    reset(fn) {
      if (fn !== undefined) {
        const entry = (fn && (typeof fn === 'function' || typeof fn === 'object')) ? this._byFn.get(fn) : undefined;
        if (!entry) argError('ERR_INVALID_ARG_VALUE', 'The argument "fn" must be a tracked function');
        entry.actual = 0;
        entry.calls.length = 0;
        return;
      }
      for (let i = 0; i < this._calls.length; i++) {
        this._calls[i].actual = 0;
        this._calls[i].calls.length = 0;
      }
    }
  }
  out.CallTracker = CallTracker;
  Object.defineProperty(assert, 'CallTracker', { value: CallTracker, writable: true, enumerable: true, configurable: true });
  Object.defineProperty(strict, 'CallTracker', { value: CallTracker, writable: true, enumerable: true, configurable: true });

  if (typeof utilApi.getCallSites !== 'function') {
    utilApi.getCallSites = function getCallSites(frameCountOrOpts, maybeOpts) {
      let frameCount = 10;
      let opts = maybeOpts;
      if (typeof frameCountOrOpts === 'object' && frameCountOrOpts !== null) {
        opts = frameCountOrOpts;
      } else if (frameCountOrOpts !== undefined) {
        if (typeof frameCountOrOpts !== 'number') {
          argError('ERR_INVALID_ARG_TYPE', 'The "frameCount" argument must be of type number.');
        }
        if (!Number.isInteger(frameCountOrOpts) || frameCountOrOpts < 1 || frameCountOrOpts > 200) {
          argError('ERR_OUT_OF_RANGE', 'The value of "frameCount" is out of range. It must be >= 1 and <= 200.', true);
        }
        frameCount = frameCountOrOpts;
      }
      if (opts !== undefined && (typeof opts !== 'object' || opts === null)) {
        argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
      }
      const err = new Error();
      const stack = typeof err.stack === 'string' ? err.stack : '';
      const lines = stack.split('\n');
      const frames = [];
      let skippedSelf = false;
      for (let i = 0; i < lines.length && frames.length < frameCount; i++) {
        const line = lines[i].trim();
        if (!line || line === 'Error' || line.startsWith('Error:')) continue;
        let fnName = '';
        let scriptName = '';
        let lineNumber = 0;
        let columnNumber = 0;
        // V8 format: "at fn (script:line:col)" or "at script:line:col"
        const v8WithFn = /^at\s+(.+?)\s+\((.+):(\d+):(\d+)\)$/.exec(line);
        const v8NoFn = !v8WithFn && /^at\s+(.+):(\d+):(\d+)$/.exec(line);
        // JSC / zig-js format: "fn@script:line:col" or "@script:line:col"
        const jscMatch = !v8WithFn && !v8NoFn && /^(.*?)@(.*):(\d+):(\d+)$/.exec(line);
        if (v8WithFn) {
          fnName = v8WithFn[1];
          scriptName = v8WithFn[2];
          lineNumber = Number(v8WithFn[3]);
          columnNumber = Number(v8WithFn[4]);
        } else if (v8NoFn) {
          scriptName = v8NoFn[1];
          lineNumber = Number(v8NoFn[2]);
          columnNumber = Number(v8NoFn[3]);
        } else if (jscMatch) {
          fnName = jscMatch[1] || '';
          scriptName = jscMatch[2] || '';
          lineNumber = Number(jscMatch[3]);
          columnNumber = Number(jscMatch[4]);
        } else {
          continue;
        }
        if (!skippedSelf && (fnName === 'getCallSites' || fnName.endsWith('.getCallSites'))) {
          skippedSelf = true;
          continue;
        }
        const entry = Object.create(null);
        entry.functionName = fnName;
        entry.scriptId = '0';
        entry.scriptName = scriptName;
        entry.lineNumber = lineNumber;
        entry.columnNumber = columnNumber;
        entry.column = columnNumber;
        frames.push(entry);
      }
      return frames;
    };
  }
  if (typeof utilApi.getCallSite !== 'function') utilApi.getCallSite = utilApi.getCallSites;
  if (typeof utilApi.markPromiseAsHandled !== 'function') {
    utilApi.markPromiseAsHandled = function markPromiseAsHandled(promise) {
      if (promise && typeof promise.then === 'function') {
        promise.then(undefined, () => {});
      }
    };
  }
  if (typeof utilApi.deprecate !== 'function') {
    const warnedCodes = new Set();
    utilApi.deprecate = function deprecate(fn, msg, code) {
      if (typeof fn !== 'function') argError('ERR_INVALID_ARG_TYPE', 'The "fn" argument must be of type function');
      if (code !== undefined && typeof code !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "code" argument must be of type string');
      let warned = false;
      return function deprecated(...args) {
        if (!warned && (!code || !warnedCodes.has(code))) {
          warned = true;
          if (code) warnedCodes.add(code);
          if (globalThis.process && typeof globalThis.process.emitWarning === 'function') {
            globalThis.process.emitWarning(String(msg || ''), 'DeprecationWarning', code);
          }
        }
        return fn.apply(this, args);
      };
    };
  }
  {
    out.stripVTControlCharacters = function stripVTControlCharacters(str) {
      if (typeof str !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "str" argument must be of type string.' + formatReceivedType(str));
      if (origStripVT) return origStripVT(str);
      return str.replace(/(?:\x1b\][\s\S]*?(?:\x07|\x1b\\|\x9c))|[\x1b\x9b][[\]()#;?]*(?:\d{1,4}(?:[;:]\d{0,4})*)?[\dA-PR-TZcf-nq-uy=><~]/g, '');
    };
  }
  {
    const ANSI = {
      reset: [0, 0], bold: [1, 22], dim: [2, 22], italic: [3, 23], underline: [4, 24], blink: [5, 25], inverse: [7, 27], hidden: [8, 28], strikethrough: [9, 29],
      doubleunderline: [21, 24], framed: [51, 54], overlined: [53, 55],
      black: [30, 39], red: [31, 39], green: [32, 39], yellow: [33, 39], blue: [34, 39], magenta: [35, 39], cyan: [36, 39], white: [37, 39],
      gray: [90, 39], grey: [90, 39], blackBright: [90, 39],
      redBright: [91, 39], greenBright: [92, 39], yellowBright: [93, 39], blueBright: [94, 39], magentaBright: [95, 39], cyanBright: [96, 39], whiteBright: [97, 39],
      bgBlack: [40, 49], bgRed: [41, 49], bgGreen: [42, 49], bgYellow: [43, 49], bgBlue: [44, 49], bgMagenta: [45, 49], bgCyan: [46, 49], bgWhite: [47, 49],
      bgGray: [100, 49], bgGrey: [100, 49], bgBlackBright: [100, 49],
      bgRedBright: [101, 49], bgGreenBright: [102, 49], bgYellowBright: [103, 49], bgBlueBright: [104, 49], bgMagentaBright: [105, 49], bgCyanBright: [106, 49], bgWhiteBright: [107, 49],
    };
    out.styleText = function styleText(fmt, text, options) {
      if (typeof text !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "text" argument must be of type string.');
      if (typeof fmt !== 'string' && !Array.isArray(fmt)) {
        argError('ERR_INVALID_ARG_VALUE', 'The argument \'format\' is invalid.');
      }
      let validateStream = false;
      let stream = globalThis.process && globalThis.process.stdout;
      if (options !== undefined) {
        if (options === null || typeof options !== 'object' || Array.isArray(options)) {
          argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
        }
        if (options.validateStream !== undefined) {
          if (typeof options.validateStream !== 'boolean') {
            argError('ERR_INVALID_ARG_TYPE', 'The "options.validateStream" property must be of type boolean.');
          }
          validateStream = options.validateStream;
        } else if (options.stream !== undefined) {
          validateStream = true;
        }
        if (options.stream !== undefined) {
          if (options.stream === null || typeof options.stream !== 'object') {
            argError('ERR_INVALID_ARG_TYPE', 'The "options.stream" property must be of type object.');
          }
          stream = options.stream;
        }
      }
      const formats = Array.isArray(fmt) ? fmt : [fmt];
      for (let i = 0; i < formats.length; i++) {
        const f = formats[i];
        if (typeof f !== 'string' || !Object.prototype.hasOwnProperty.call(ANSI, f)) {
          argError('ERR_INVALID_ARG_VALUE', 'The argument \'format\' is invalid.');
        }
      }
      if (validateStream) {
        const env = (globalThis.process && globalThis.process.env) || {};
        const forceColor = env.FORCE_COLOR !== undefined && env.FORCE_COLOR !== '' && env.FORCE_COLOR !== '0' && env.FORCE_COLOR !== 'false';
        const noColor = (env.NO_COLOR !== undefined && env.NO_COLOR !== '') || (env.NODE_DISABLE_COLORS !== undefined && env.NODE_DISABLE_COLORS !== '');
        const hasColors = stream && typeof stream.hasColors === 'function' ? stream.hasColors() : Boolean(stream && stream.isTTY);
        if (!forceColor && (noColor || (stream && stream.isTTY === false && !hasColors))) {
          return text;
        }
      }
      let out = text;
      for (let i = formats.length - 1; i >= 0; i--) {
        const codes = ANSI[formats[i]];
        const open = `\x1b[${codes[0]}m`;
        const close = `\x1b[${codes[1]}m`;
        if (out.includes(close)) {
          out = out.split(close).join(close + open);
        }
        out = `${open}${out}${close}`;
      }
      return out;
    };
  }


  out.createCsrf = function createCsrf() {
    // Bun.CSRF (HMAC-based signed tokens with expiresIn, maxAge, encoding, algorithm, sessionId)
    if (builtins.crypto) {
      const crypto = builtins.crypto;
      const defaultSecret = crypto.randomBytes(32).toString('hex');
      const ALG_TO_HMAC = {
        'blake2b256': 'sha256',
        'blake2b512': 'sha512',
        'sha256': 'sha256',
        'sha384': 'sha384',
        'sha512': 'sha512',
        'sha512-256': 'sha256',
      };
      const VALID_ENCODINGS = new Set(['base64url', 'base64', 'hex']);
      function signPayload(secret, algName, payloadBuf) {
        const hmacAlg = ALG_TO_HMAC[algName] || 'sha256';
        return crypto.createHmac(hmacAlg, `${secret}\0${algName}`).update(payloadBuf).digest();
      }
      function encodeBuf(buf, enc) {
        if (enc === 'hex') return buf.toString('hex');
        if (enc === 'base64') return buf.toString('base64');
        return buf.toString('base64url');
      }
      function decodeStrict(token, enc) {
        if (enc === 'hex') {
          if (token.length % 2 !== 0 || !/^[0-9a-fA-F]+$/.test(token)) return null;
          return Buffer.from(token, 'hex');
        }
        if (enc === 'base64') {
          if (!/^[A-Za-z0-9+/]+={0,2}$/.test(token)) return null;
          return Buffer.from(token, 'base64');
        }
        if (!/^[A-Za-z0-9_-]+$/.test(token)) return null;
        return Buffer.from(token, 'base64url');
      }
      const CSRF = {
        generate(secret, options) {
          if (secret !== undefined && typeof secret === 'object' && secret !== null && options === undefined) {
            options = secret;
            secret = options.secret;
          }
          const opts = options && typeof options === 'object' ? options : {};
          const effSecret = secret === undefined ? defaultSecret : secret;
          if (typeof effSecret !== 'string' || effSecret.length === 0) {
            throw new TypeError('CSRF secret must be a non-empty string');
          }
          const encoding = opts.encoding !== undefined ? String(opts.encoding) : 'base64url';
          if (!VALID_ENCODINGS.has(encoding)) throw new TypeError(`Invalid CSRF encoding: ${encoding}`);
          const algorithm = opts.algorithm !== undefined ? String(opts.algorithm) : 'blake2b256';
          if (!(algorithm in ALG_TO_HMAC)) throw new TypeError(`Invalid CSRF algorithm: ${algorithm}`);
          const expiresIn = opts.expiresIn !== undefined ? Number(opts.expiresIn) : 24 * 60 * 60 * 1000;
          if (!Number.isFinite(expiresIn) || expiresIn < 0) throw new RangeError('Invalid expiresIn');
          let sessionId = '';
          let hasSession = 0;
          if (opts.sessionId !== undefined) {
            if (typeof opts.sessionId !== 'string' || opts.sessionId.length === 0) {
              throw new TypeError('CSRF sessionId must be a non-empty string');
            }
            sessionId = opts.sessionId;
            hasSession = 1;
          }
          const now = Date.now();
          const exp = now + Math.floor(expiresIn);
          const nonce = crypto.randomBytes(16);
          const meta = Buffer.alloc(17);
          meta[0] = hasSession;
          meta.writeDoubleBE(now, 1);
          meta.writeDoubleBE(exp, 9);
          const payload = Buffer.concat([meta, nonce]);
          const sigInput = hasSession ? Buffer.concat([payload, Buffer.from('\0' + sessionId, 'utf8')]) : payload;
          const sig = signPayload(effSecret, algorithm, sigInput);
          return encodeBuf(Buffer.concat([payload, sig]), encoding);
        },
        verify(token, options) {
          if (typeof token !== 'string' || token.length === 0) {
            throw new TypeError('CSRF token must be a non-empty string');
          }
          const opts = options && typeof options === 'object' ? options : {};
          const effSecret = opts.secret === undefined ? defaultSecret : opts.secret;
          if (typeof effSecret !== 'string' || effSecret.length === 0) {
            throw new TypeError('CSRF secret must be a non-empty string');
          }
          const encoding = opts.encoding !== undefined ? String(opts.encoding) : 'base64url';
          if (!VALID_ENCODINGS.has(encoding)) throw new TypeError(`Invalid CSRF encoding: ${encoding}`);
          const algorithm = opts.algorithm !== undefined ? String(opts.algorithm) : 'blake2b256';
          if (!(algorithm in ALG_TO_HMAC)) throw new TypeError(`Invalid CSRF algorithm: ${algorithm}`);
          let sessionId = '';
          let hasSession = 0;
          if (opts.sessionId !== undefined) {
            if (typeof opts.sessionId !== 'string' || opts.sessionId.length === 0) {
              throw new TypeError('CSRF sessionId must be a non-empty string');
            }
            sessionId = opts.sessionId;
            hasSession = 1;
          }
          const raw = decodeStrict(token, encoding);
          if (!raw || raw.byteLength < 33 + 32) return false;
          const payload = raw.subarray(0, 33);
          const sig = raw.subarray(33);
          const tokenHasSession = payload[0];
          if (tokenHasSession !== hasSession) return false;
          const sigInput = hasSession ? Buffer.concat([payload, Buffer.from('\0' + sessionId, 'utf8')]) : payload;
          const expected = signPayload(effSecret, algorithm, sigInput);
          if (sig.byteLength !== expected.byteLength) return false;
          if (!crypto.timingSafeEqual(sig, expected)) return false;
          const issuedAt = payload.readDoubleBE(1);
          const expAt = payload.readDoubleBE(9);
          const now = Date.now();
          if (now > expAt) return false;
          if (opts.maxAge !== undefined) {
            const maxAge = Number(opts.maxAge);
            if (!Number.isFinite(maxAge) || now - issuedAt > maxAge) return false;
          }
          return true;
        },
      };
      return CSRF;
    }

    return null;
  };

  out.initReportersAndSea = function initReportersAndSea() {
    let outRep = null, outSea = null;
    const Transform = builtins.stream && builtins.stream.Transform;
    const nodeErr = (code, msg, Ctor = Error) => { const e = new Ctor(msg); e.code = code; return e; };
  // node:test/reporters (prefix-only module: tap, spec, dot, junit, lcov)
  {
    async function* tap(source) {
      yield 'TAP version 13\n';
      let idx = 0;
      for await (const event of source) {
        if (!event || typeof event !== 'object') continue;
        const d = event.data || {};
        if (event.type === 'test:pass') {
          idx++;
          yield `ok ${idx} - ${d.name || 'test'}\n`;
        } else if (event.type === 'test:fail') {
          idx++;
          yield `not ok ${idx} - ${d.name || 'test'}\n`;
        } else if (event.type === 'test:diagnostic') {
          yield `# ${d.message || ''}\n`;
        } else if (event.type === 'test:plan') {
          yield `1..${d.count || idx}\n`;
        }
      }
    }
    async function* dot(source) {
      let count = 0;
      for await (const event of source) {
        if (!event || typeof event !== 'object') continue;
        if (event.type === 'test:pass') { count++; yield '.'; }
        else if (event.type === 'test:fail') { count++; yield 'X'; }
      }
      if (count > 0) yield '\n';
    }
    function spec(source) {
      if (!(this instanceof spec) && source && typeof source[Symbol.asyncIterator] === 'function') {
        return (async function* () {
          for await (const event of source) {
            if (!event || typeof event !== 'object') continue;
            const d = event.data || {};
            const pad = '  '.repeat(d.nesting || 0);
            if (event.type === 'test:pass') yield `${pad}✔ ${d.name || 'test'}\n`;
            else if (event.type === 'test:fail') yield `${pad}✖ ${d.name || 'test'}\n`;
            else if (event.type === 'test:diagnostic') yield `${pad}ℹ ${d.message || ''}\n`;
          }
        })();
      }
      const tr = new Transform({
        objectMode: true,
        transform(event, _enc, cb) {
          if (event && typeof event === 'object') {
            const d = event.data || {};
            const pad = '  '.repeat(d.nesting || 0);
            if (event.type === 'test:pass') this.push(`${pad}✔ ${d.name || 'test'}\n`);
            else if (event.type === 'test:fail') this.push(`${pad}✖ ${d.name || 'test'}\n`);
            else if (event.type === 'test:diagnostic') this.push(`${pad}ℹ ${d.message || ''}\n`);
          }
          cb();
        },
      });
      return tr;
    }
    Object.setPrototypeOf(spec.prototype, Transform.prototype);
    async function* junit(source) {
      const esc = (s) => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
      yield '<?xml version="1.0" encoding="utf-8"?>\n<testsuites>\n';
      for await (const event of source) {
        if (!event || typeof event !== 'object') continue;
        const d = event.data || {};
        const name = esc(d.name || 'test');
        const time = ((d.details && d.details.duration_ms) || 0) / 1000;
        if (event.type === 'test:pass') {
          yield `\t<testcase name="${name}" time="${time.toFixed(6)}" classname="test"/>\n`;
        } else if (event.type === 'test:fail') {
          const msg = esc((d.details && d.details.error && d.details.error.message) || 'failure');
          yield `\t<testcase name="${name}" time="${time.toFixed(6)}" classname="test">\n\t\t<failure message="${msg}"/>\n\t</testcase>\n`;
        }
      }
      yield '</testsuites>\n';
    }
    function lcov() {
      return new Transform({
        objectMode: true,
        transform(event, _enc, cb) {
          if (event && event.type === 'test:coverage' && event.data && event.data.summary && Array.isArray(event.data.summary.files)) {
            let out = '';
            for (const f of event.data.summary.files) {
              out += `TN:\nSF:${f.path || ''}\nLF:${f.totalLineCount || 0}\nLH:${f.coveredLineCount || 0}\nend_of_record\n`;
            }
            if (out) this.push(out);
          }
          cb();
        },
      });
    }
    Object.setPrototypeOf(lcov.prototype, Transform.prototype);
    outRep = { dot, junit, spec, tap, lcov };
  }

  // node:sea (prefix-only module: Single Executable Applications API)
  {
    const notSeaErr = () => nodeErr(
      'ERR_NOT_IN_SINGLE_EXECUTABLE_APPLICATION',
      'Operation cannot be invoked when not in a single-executable application',
      Error
    );
    outSea = {
      isSea() { return false; },
      getAsset() { throw notSeaErr(); },
      getAssetAsBlob() { throw notSeaErr(); },
      getRawAsset() { throw notSeaErr(); },
      getAssetKeys() { throw notSeaErr(); },
    };
  }



    return { testReporters: outRep, seaMod: outSea };
  };

  return out;
};
