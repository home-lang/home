// Full bun:test runner and Jest/Bun-compatible expect() matcher engine for `home-tool test`.
// Only activates when globalThis.__home_tool_test_mode === true so `home-tool run` preserves
// the strict `{ mock, spyOn }` function-mocks profile contract verbatim.
globalThis.__home_tool_bun_test_factory = function(baseMocks, isDeepEqual, isDeepStrictEqual, inspectValue, isProxyFn) {
  const isProxyVal = (v) => Boolean(typeof isProxyFn === 'function' && v && (typeof v === 'object' || typeof v === 'function') && isProxyFn(v));
  'use strict';

  const rootSuite = {
    name: '',
    tests: [],
    suites: [],
    items: [],
    beforeAll: [],
    afterAll: [],
    beforeEach: [],
    afterEach: [],
    only: false,
    skip: false,
  };
  let currentSuite = rootSuite;
  const suiteNameStack = [];
  let hasOnly = false;
  let defaultTimeoutOverride = undefined;

  function resolveDeclaredTimeout(timeoutArg) {
    if (typeof timeoutArg === 'number' && Number.isFinite(timeoutArg) && timeoutArg >= 0) return timeoutArg;
    if (timeoutArg && typeof timeoutArg === 'object' && typeof timeoutArg.timeout === 'number' && Number.isFinite(timeoutArg.timeout) && timeoutArg.timeout >= 0) {
      return timeoutArg.timeout;
    }
    return defaultTimeoutOverride;
  }

  function parseTestRetryRepeats(rawOpts) {
    if (!rawOpts || typeof rawOpts !== 'object') return { retry: 0, repeats: 0 };
    const hasRetry = rawOpts.retry !== undefined;
    const hasRepeats = rawOpts.repeats !== undefined;
    if (hasRetry && hasRepeats) {
      throw new Error('Cannot set both retry and repeats');
    }
    const retry = hasRetry && typeof rawOpts.retry === 'number' && rawOpts.retry > 0 ? Math.floor(rawOpts.retry) : 0;
    const repeats = hasRepeats && typeof rawOpts.repeats === 'number' && rawOpts.repeats > 0 ? Math.floor(rawOpts.repeats) : 0;
    return { retry, repeats };
  }

  function addTest(name, fn, opts) {
    const rr = parseTestRetryRepeats(opts);
    const entry = {
      name: String(name),
      fn,
      skip: Boolean(opts && opts.skip),
      todo: Boolean(opts && opts.todo),
      only: Boolean(opts && opts.only),
      failing: Boolean(opts && opts.failing),
      concurrent: (opts && opts.concurrent !== undefined) ? Boolean(opts.concurrent) : undefined,
      timeout: (opts && opts.timeout !== undefined) ? opts.timeout : defaultTimeoutOverride,
      retry: rr.retry,
      repeats: rr.repeats,
    };
    if (entry.only) hasOnly = true;
    currentSuite.tests.push(entry);
    currentSuite.items.push({ kind: 'test', entry });
  }

  function makeEach(registerFn) {
    return function each(table) {
      const bindFor = (targetReg) => {
        const runner = function(name, body) {
          if (!Array.isArray(table)) return;
          for (let i = 0; i < table.length; i++) {
            const row = table[i];
            const args = Array.isArray(row) ? row : [row];
            let idx = 0;
            let title = String(name).replace(/%[sdfijop#]/g, m => {
              if (m === '%#') return String(i);
              const v = args[idx++];
              return m === '%j' ? JSON.stringify(v) : String(v);
            });
            title = title.replace(/\$#/g, String(i));
            if (row !== null && typeof row === 'object' && !Array.isArray(row)) {
              title = title.replace(/\$([A-Za-z_$][\w$.]*)/g, (match, keyPath) => {
                const parts = keyPath.split('.');
                let cur = row;
                for (let k = 0; k < parts.length; k++) {
                  if (cur === null || cur === undefined || !(parts[k] in Object(cur))) return match;
                  cur = cur[parts[k]];
                }
                return String(cur);
              });
            }
            const wantsDone = typeof body === 'function' && body.length > args.length;
            targetReg(title, wantsDone ? function(done) { return body(...args, done); } : () => body(...args));
          }
        };
        if (targetReg && typeof targetReg === 'function') {
          for (const mod of ['skip', 'only', 'todo', 'failing', 'concurrent', 'serial']) {
            if (mod in targetReg) {
              Object.defineProperty(runner, mod, { get() { return bindFor(targetReg[mod]); }, configurable: true });
            }
          }
          if (typeof targetReg.if === 'function') runner.if = (cond) => bindFor(targetReg.if(cond));
          if (typeof targetReg.skipIf === 'function') runner.skipIf = (cond) => bindFor(targetReg.skipIf(cond));
          if (typeof targetReg.todoIf === 'function') runner.todoIf = (cond) => bindFor(targetReg.todoIf(cond));
          if (typeof targetReg.concurrentIf === 'function') runner.concurrentIf = (cond) => bindFor(targetReg.concurrentIf(cond));
          if (typeof targetReg.failingIf === 'function') runner.failingIf = (cond) => bindFor(targetReg.failingIf(cond));
        }
        return runner;
      };
      return bindFor(registerFn);
    };
  }

  function makeTestFn(defaults) {
    const base = defaults || {};
    function fn(name, body, _timeout) {
      if (typeof body === 'object' && body !== null && typeof _timeout === 'function') {
        const o = body;
        addTest(name, _timeout, {
          ...base,
          skip: Boolean(base.skip || o.skip),
          todo: Boolean(base.todo || o.todo),
          only: Boolean(base.only || o.only),
          retry: o.retry,
          repeats: o.repeats,
          timeout: resolveDeclaredTimeout(o),
        });
        return;
      }
      if (typeof body !== 'function' && !base.todo) {
        if (base.failing) {
          throw new TypeError('test.failing expects a function as the second argument');
        }
        addTest(name, null, { ...base, todo: true });
        return;
      }
      const extraOpts = (_timeout && typeof _timeout === 'object') ? { retry: _timeout.retry, repeats: _timeout.repeats } : {};
      addTest(name, body, { ...base, ...extraOpts, timeout: resolveDeclaredTimeout(_timeout) });
    }
    const derive = (extra) => makeTestFn({ ...base, ...extra });
    let skipFn, onlyFn, todoFn, failingFn, concFn, serFn;
    Object.defineProperties(fn, {
      skip: { get() { return skipFn || (skipFn = derive({ skip: true })); }, configurable: true },
      only: { get() { return onlyFn || (onlyFn = derive({ only: true })); }, configurable: true },
      todo: { get() { return todoFn || (todoFn = derive({ todo: true })); }, configurable: true },
      failing: { get() { return failingFn || (failingFn = derive({ failing: true })); }, configurable: true },
      concurrent: { get() { return concFn || (concFn = derive({ concurrent: true })); }, configurable: true },
      serial: { get() { return serFn || (serFn = derive({ concurrent: false })); }, configurable: true },
    });
    fn.if = function(cond) { return cond ? fn : fn.skip; };
    fn.concurrentIf = function(cond) { return cond ? fn.concurrent : fn.skip; };
    fn.skipIf = function(cond) { return cond ? fn.skip : fn; };
    fn.todoIf = function(cond) { return cond ? fn.todo : fn; };
    fn.failingIf = function(cond) { return cond ? fn.failing : fn; };
    fn.each = makeEach(fn);
    return fn;
  }

  const test = makeTestFn({});
  const it = test;
  const xtest = test.skip;
  const xit = test.skip;
  function setDefaultTimeout(ms) {
    if (typeof ms === 'number' && Number.isFinite(ms) && ms > 0) {
      defaultTimeoutOverride = ms;
    } else {
      defaultTimeoutOverride = undefined;
    }
  }

  function makeDescribe(defaults) {
    const base = defaults || {};
    function desc(name, body) {
      const suite = {
        name: String(name),
        tests: [],
        suites: [],
        items: [],
        beforeAll: [],
        afterAll: [],
        beforeEach: [],
        afterEach: [],
        only: Boolean(base.only),
        skip: Boolean(base.skip),
        todo: Boolean(base.todo),
        concurrent: base.concurrent !== undefined ? Boolean(base.concurrent) : undefined,
      };
      if (suite.only) hasOnly = true;
      currentSuite.suites.push(suite);
      currentSuite.items.push({ kind: 'suite', suite });
      const prev = currentSuite;
      currentSuite = suite;
      suiteNameStack.push(suite.name);
      try {
        if (typeof body === 'function') body();
      } finally {
        suiteNameStack.pop();
        currentSuite = prev;
      }
    }
    const derive = (extra) => makeDescribe({ ...base, ...extra });
    let skipDesc, onlyDesc, todoDesc, concDesc, serDesc;
    Object.defineProperties(desc, {
      skip: { get() { return skipDesc || (skipDesc = derive({ skip: true })); }, configurable: true },
      only: { get() { return onlyDesc || (onlyDesc = derive({ only: true })); }, configurable: true },
      todo: { get() { return todoDesc || (todoDesc = derive({ todo: true })); }, configurable: true },
      concurrent: { get() { return concDesc || (concDesc = derive({ concurrent: true })); }, configurable: true },
      serial: { get() { return serDesc || (serDesc = derive({ concurrent: false })); }, configurable: true },
    });
    desc.if = function(cond) { return cond ? desc : desc.skip; };
    desc.skipIf = function(cond) { return cond ? desc.skip : desc; };
    desc.todoIf = function(cond) { return cond ? desc.todo : desc; };
    desc.each = makeEach(desc);
    return desc;
  }
  const describe = makeDescribe({});
  const xdescribe = describe.skip;

  let currentTestInnerAfterAllHooks = null;
  let currentTestFinishedHooks = null;
  let currentTestIsConcurrent = false;
  function beforeAll(fn) { currentSuite.beforeAll.push(fn); }
  function afterAll(fn) {
    if (currentTestInnerAfterAllHooks !== null) {
      if (typeof fn === 'function') currentTestInnerAfterAllHooks.push(fn);
      return;
    }
    currentSuite.afterAll.push(fn);
  }
  function beforeEach(fn) { currentSuite.beforeEach.push(fn); }
  function afterEach(fn) { currentSuite.afterEach.push(fn); }
  function onTestFinished(fn) {
    if (currentTestIsConcurrent) {
      throw new Error('Cannot call onTestFinished() here. It cannot be called inside a concurrent test. Use test.serial or remove test.concurrent.');
    }
    if (currentTestFinishedHooks === null) {
      throw new Error('onTestFinished must be called inside a test');
    }
    if (typeof fn === 'function') {
      currentTestFinishedHooks.push(fn);
    }
  }

  // ---- Asymmetric matchers ----
  const ASYM = Symbol('home.asymmetricMatcher');
  function asymmetric(check, label) {
    return { [ASYM]: true, match: check, asymmetricMatch: check, label };
  }

  function isSpecialObject(v) {
    return v instanceof Date || v instanceof RegExp || v instanceof Map || v instanceof Set ||
      v instanceof Error || v instanceof ArrayBuffer || ArrayBuffer.isView(v) ||
      (typeof URL === 'function' && v instanceof URL);
  }

  function matchEqual(actual, expected, strict, seen) {
    if (expected && typeof expected === 'object' && expected[ASYM]) {
      return expected.match(actual);
    }
    if (strict ? isDeepStrictEqual(actual, expected) : isDeepEqual(actual, expected)) return true;
    if (actual && expected && typeof actual === 'object' && typeof expected === 'object') {
      if (!seen) seen = new WeakMap();
      let mapped = seen.get(actual);
      if (mapped && mapped.has(expected)) return true;
      if (!mapped) {
        mapped = new WeakSet();
        seen.set(actual, mapped);
      }
      mapped.add(expected);
      const tagA = Object.prototype.toString.call(actual);
      const tagE = Object.prototype.toString.call(expected);
      if (tagA === '[object Set]' && tagE === '[object Set]') {
        if (actual.size !== expected.size) return false;
        const aVals = Array.from(actual);
        const eVals = Array.from(expected);
        const used = new Uint8Array(aVals.length);
        for (let i = 0; i < eVals.length; i++) {
          let found = false;
          for (let j = 0; j < aVals.length; j++) {
            if (!used[j] && matchEqual(aVals[j], eVals[i], strict, seen)) {
              used[j] = 1;
              found = true;
              break;
            }
          }
          if (!found) return false;
        }
        return true;
      }
      if (tagA === '[object Map]' && tagE === '[object Map]') {
        if (actual.size !== expected.size) return false;
        const aEnts = Array.from(actual.entries());
        const eEnts = Array.from(expected.entries());
        const used = new Uint8Array(aEnts.length);
        for (let i = 0; i < eEnts.length; i++) {
          let found = false;
          for (let j = 0; j < aEnts.length; j++) {
            if (!used[j] && matchEqual(aEnts[j][0], eEnts[i][0], strict, seen) && matchEqual(aEnts[j][1], eEnts[i][1], strict, seen)) {
              used[j] = 1;
              found = true;
              break;
            }
          }
          if (!found) return false;
        }
        return true;
      }
      if (Array.isArray(actual) && Array.isArray(expected)) {
        if (actual.length !== expected.length) return false;
        for (let i = 0; i < expected.length; i++) {
          if (strict && ((i in actual) !== (i in expected))) return false;
          if (!matchEqual(actual[i], expected[i], strict, seen)) return false;
        }
        return true;
      }
      if (!Array.isArray(actual) && !Array.isArray(expected) &&
          !isSpecialObject(actual) && !isSpecialObject(expected)) {
        if (strict) {
          if (Object.getPrototypeOf(actual) !== Object.getPrototypeOf(expected)) return false;
          const ak = Object.keys(actual), ek = Object.keys(expected);
          if (ak.length !== ek.length) return false;
          return ek.every(k => Object.prototype.hasOwnProperty.call(actual, k) && matchEqual(actual[k], expected[k], true, seen));
        }
        const ak = Object.keys(actual);
        const ek = Object.keys(expected);
        const allKeys = new Set([...ak, ...ek]);
        for (const k of allKeys) {
          const inA = Object.prototype.hasOwnProperty.call(actual, k);
          const inE = Object.prototype.hasOwnProperty.call(expected, k);
          if (inA && inE) {
            if (!matchEqual(actual[k], expected[k], false, seen)) return false;
          } else if (inA) {
            if (actual[k] !== undefined) return false;
          } else {
            const ev = expected[k];
            if (ev && typeof ev === 'object' && ev[ASYM]) {
              if (!ev.match(undefined)) return false;
            } else if (ev !== undefined) {
              return false;
            }
          }
        }
        return true;
      }
    }
    return false;
  }

  function matchSubset(actual, subset) {
    if (subset && typeof subset === 'object' && subset[ASYM]) return subset.match(actual);
    if (subset instanceof RegExp) return subset.test(String(actual));
    if (subset === null || typeof subset !== 'object') return Object.is(actual, subset);
    if (actual === null || typeof actual !== 'object') return false;
    if (Array.isArray(subset)) {
      if (!Array.isArray(actual) || actual.length !== subset.length) return false;
      return subset.every((v, i) => matchSubset(actual[i], v));
    }
    for (const key of Object.keys(subset)) {
      if (!(key in actual)) return false;
      if (!matchSubset(actual[key], subset[key])) return false;
    }
    return true;
  }

  function getPath(obj, path) {
    const parts = Array.isArray(path) ? path : String(path).split('.');
    let cur = obj;
    for (let i = 0; i < parts.length; i++) {
      if (cur === null || cur === undefined) return { found: false, value: undefined };
      const key = parts[i];
      if (!(key in Object(cur))) return { found: false, value: undefined };
      cur = cur[key];
    }
    return { found: true, value: cur };
  }

  function fmt(v) {
    try { return inspectValue(v, { depth: 3 }, 0, null); } catch { return String(v); }
  }

  // ---- Bun .snap v1 snapshot engine & bunfig.toml [test] preload loader ----
  let currentTestSnapBase = '';
  let currentTestFilePath = '';
  const snapCounters = new Map();
  const snapFileCache = new Map();

  function formatSnapInner(val, depth, seen) {
    if (val === null) return 'null';
    if (val === undefined) return 'undefined';
    const t = typeof val;
    if (t === 'boolean' || t === 'number') return Object.is(val, -0) ? '-0' : String(val);
    if (t === 'bigint') return `${val}n`;
    if (t === 'symbol') return String(val);
    if (t === 'function') return val.name ? `[Function: ${val.name}]` : '[Function]';
    if (t === 'string') {
      const normalized = val.replace(/\r\n/g, '\n');
      return normalized.includes('\n') ? `\n"${normalized}"\n` : `"${normalized}"`;
    }
    if (val instanceof RegExp) return String(val);
    if (val instanceof Date) return Number.isNaN(val.getTime()) ? 'Invalid Date' : val.toISOString();
    if (val instanceof Error) return val.message ? `[${val.name || 'Error'}: ${val.message}]` : `[${val.name || 'Error'}]`;
    if (val && typeof val === 'object' && val[ASYM]) return val.label || 'Anything';
    if (seen.has(val)) return '[Circular]';
    seen.add(val);
    const pad = '  '.repeat(depth + 1);
    const closePad = '  '.repeat(depth);
    try {
      if (Array.isArray(val)) {
        if (val.length === 0) return '[]';
        let out = '[\n';
        for (let i = 0; i < val.length; i++) {
          const item = i in val ? formatSnapInner(val[i], depth + 1, seen) : '';
          out += `${pad}${item},\n`;
        }
        return out + closePad + ']';
      }
      if (val instanceof Set) {
        if (val.size === 0) return 'Set {}';
        let out = '\nSet {\n';
        for (const item of val) out += `${pad}${formatSnapInner(item, depth + 1, seen)},\n`;
        return out + closePad + '}\n';
      }
      if (val instanceof Map) {
        if (val.size === 0) return 'Map {}';
        let out = '\nMap {\n';
        for (const [k, v] of val.entries()) {
          out += `${pad}${formatSnapInner(k, depth + 1, seen)} => ${formatSnapInner(v, depth + 1, seen)},\n`;
        }
        return out + closePad + '}\n';
      }
      const ctor = val.constructor;
      const prefix = ctor && ctor.name && ctor.name !== 'Object' ? `${ctor.name} ` : '';
      const keys = Object.keys(val).sort();
      if (keys.length === 0) return `${prefix}{}`;
      let out = `${prefix}{\n`;
      for (let i = 0; i < keys.length; i++) {
        const k = keys[i];
        out += `${pad}"${k}": ${formatSnapInner(val[k], depth + 1, seen)},\n`;
      }
      return out + closePad + '}';
    } finally {
      seen.delete(val);
    }
  }

  function formatBunSnapshot(val) {
    const inner = formatSnapInner(val, 0, new Set());
    if (!inner.startsWith('\n') && inner.includes('\n')) return `\n${inner}\n`;
    return inner;
  }

  function applyPropertyMatchers(val, matchers) {
    if (!matchers || typeof matchers !== 'object' || !val || typeof val !== 'object') return val;
    if (Array.isArray(val) && Array.isArray(matchers)) {
      return val.map((el, idx) => idx < matchers.length ? applyPropertyMatchers(el, matchers[idx]) : el);
    }
    const clone = Object.assign({}, val);
    for (const k of Object.keys(matchers)) {
      const m = matchers[k];
      if (m && typeof m === 'object' && m[ASYM]) clone[k] = m;
      else if (m && typeof m === 'object' && clone[k] && typeof clone[k] === 'object') {
        clone[k] = applyPropertyMatchers(clone[k], m);
      }
    }
    return clone;
  }

  function getFsAndPath() {
    const builtins = globalThis.__home_tool_builtins;
    if (builtins && (builtins['node:fs'] || builtins.fs) && (builtins['node:path'] || builtins.path)) {
      return { fs: builtins['node:fs'] || builtins.fs, path: builtins['node:path'] || builtins.path };
    }
    const req = (globalThis.Home && typeof globalThis.Home.require === 'function')
      ? globalThis.Home.require
      : (typeof globalThis.require === 'function' ? globalThis.require : null);
    if (req) {
      try {
        return { fs: req('node:fs'), path: req('node:path') };
      } catch {}
    }
    return { fs: null, path: null };
  }

  function loadSnapExports(testFile) {
    const { fs, path } = getFsAndPath();
    if (!fs || !path || !testFile) {
      throw new Error('Snapshot runtime missing fs/path context');
    }
    const snapPath = path.join(path.dirname(testFile), '__snapshots__', `${path.basename(testFile)}.snap`);
    if (snapFileCache.has(snapPath)) return { snapPath, exportsObj: snapFileCache.get(snapPath) };
    if (!fs.existsSync(snapPath)) {
      return { snapPath, exportsObj: null };
    }
    const raw = fs.readFileSync(snapPath, 'utf8');
    const exportsObj = Object.create(null);
    const loader = new Function('exports', raw);
    loader(exportsObj);
    snapFileCache.set(snapPath, exportsObj);
    return { snapPath, exportsObj };
  }

  function stripTomlComment(line) {
    let inSingle = false;
    let inDouble = false;
    for (let i = 0; i < line.length; i++) {
      const ch = line[i];
      if (ch === '\\' && inDouble) { i++; continue; }
      if (ch === "'" && !inDouble) inSingle = !inSingle;
      else if (ch === '"' && !inSingle) inDouble = !inDouble;
      else if (ch === '#' && !inSingle && !inDouble) return line.slice(0, i);
    }
    return line;
  }

  function extractTomlStrings(src) {
    const out = [];
    let i = 0;
    while (i < src.length) {
      const ch = src[i];
      if (ch === '"' || ch === "'") {
        const quote = ch;
        i++;
        let buf = '';
        while (i < src.length && src[i] !== quote) {
          if (quote === '"' && src[i] === '\\' && i + 1 < src.length) {
            const esc = src[++i];
            if (esc === 'n') buf += '\n';
            else if (esc === 'r') buf += '\r';
            else if (esc === 't') buf += '\t';
            else buf += esc;
          } else {
            buf += src[i];
          }
          i++;
        }
        i++; // closing quote
        if (buf.length > 0) out.push(buf);
      } else {
        i++;
      }
    }
    return out;
  }

  function discoverBunfigPreloads(noConfig, customConfigPath) {
    if (noConfig) return [];
    const { fs, path } = getFsAndPath();
    const proc = globalThis.process;
    if (!fs || !path || !proc || typeof proc.cwd !== 'function') return [];
    const cwd = proc.cwd();
    let bunfigPath = '';
    if (customConfigPath) {
      bunfigPath = path.resolve(cwd, String(customConfigPath));
      if (!fs.existsSync(bunfigPath)) return [];
    } else {
      let dir = cwd;
      while (true) {
        const cand = path.join(dir, 'bunfig.toml');
        if (fs.existsSync(cand)) {
          bunfigPath = cand;
          break;
        }
        const parent = path.dirname(dir);
        if (parent === dir) break;
        dir = parent;
      }
      if (!bunfigPath) return [];
    }
    const bunfigDir = path.dirname(bunfigPath);
    let content;
    try { content = fs.readFileSync(bunfigPath, 'utf8'); } catch { return []; }
    const lines = content.split(/\r?\n/);
    let section = '';
    const rawSpecs = [];
    for (let idx = 0; idx < lines.length; idx++) {
      const clean = stripTomlComment(lines[idx]).trim();
      if (!clean) continue;
      if (clean.startsWith('[') && !clean.startsWith('[[')) {
        const hm = /^\[\s*([^\]]+?)\s*\]$/.exec(clean);
        if (hm) {
          section = hm[1].trim();
          continue;
        }
      }
      let rhs = null;
      if (section === 'test') {
        const km = /^preload\s*=\s*(.*)$/.exec(clean);
        if (km) rhs = km[1].trim();
      } else if (section === '') {
        const dm = /^test\.preload\s*=\s*(.*)$/.exec(clean);
        if (dm) rhs = dm[1].trim();
      }
      if (rhs === null) continue;
      if (rhs.startsWith('[')) {
        let collected = rhs;
        let depth = 0;
        let inS = false, inD = false;
        const countBrackets = (str) => {
          for (let j = 0; j < str.length; j++) {
            const c = str[j];
            if (c === '\\' && inD) { j++; continue; }
            if (c === "'" && !inD) inS = !inS;
            else if (c === '"' && !inS) inD = !inD;
            else if (!inS && !inD) {
              if (c === '[') depth++;
              else if (c === ']') depth--;
            }
          }
        };
        countBrackets(rhs);
        while (depth > 0 && idx + 1 < lines.length) {
          const nextClean = stripTomlComment(lines[++idx]);
          collected += '\n' + nextClean;
          countBrackets(nextClean);
        }
        for (const s of extractTomlStrings(collected)) rawSpecs.push(s);
      } else {
        for (const s of extractTomlStrings(rhs)) rawSpecs.push(s);
      }
    }
    const resolved = [];
    const homeObj = globalThis.Home;
    for (const spec of rawSpecs) {
      if (homeObj && typeof homeObj.resolveModule === 'function') {
        try {
          resolved.push(homeObj.resolveModule(spec, bunfigPath));
          continue;
        } catch {}
      }
      if (spec.startsWith('.') || spec.startsWith('/')) {
        resolved.push(path.resolve(bunfigDir, spec));
      } else {
        const localCand = path.resolve(bunfigDir, spec);
        resolved.push(fs.existsSync(localCand) ? localCand : spec);
      }
    }
    return resolved;
  }
  globalThis.__home_tool_discover_bunfig_preloads = discoverBunfigPreloads;

  function buildMatchers(actual, negated, customMessage) {
    function withCustomMessage(msg) {
      if (customMessage !== undefined && customMessage !== null) {
        const prefix = String(customMessage);
        if (prefix.length > 0) return `${prefix}\n\n${msg}`;
      }
      return msg;
    }
    function check(pass, msg) {
      if (negated ? pass : !pass) {
        const text = typeof msg === 'function' ? msg() : msg;
        const err = new Error(withCustomMessage(negated ? `Expected NOT: ${text}` : text));
        err.name = 'ExpectError';
        throw err;
      }
    }
    const m = {
      get not() { return buildMatchers(actual, !negated, customMessage); },
      get resolves() {
        return new Proxy({}, {
          get(_, prop) {
            if (prop === 'not') {
              return new Proxy({}, {
                get(__, innerProp) {
                  return async (...args) => {
                    const resolved = await actual;
                    return buildMatchers(resolved, !negated, customMessage)[innerProp](...args);
                  };
                },
              });
            }
            return async (...args) => {
              const resolved = await actual;
              return buildMatchers(resolved, negated, customMessage)[prop](...args);
            };
          },
        });
      },
      get rejects() {
        return new Proxy({}, {
          get(_, prop) {
            if (prop === 'not') {
              return new Proxy({}, {
                get(__, innerProp) {
                  return async (...args) => {
                    let rejected = false, reason;
                    try { await actual; } catch (e) { rejected = true; reason = e; }
                    if (!rejected) throw new Error(withCustomMessage('Expected promise to reject, but it resolved'));
                    return buildMatchers(reason, !negated, customMessage)[innerProp](...args);
                  };
                },
              });
            }
            return async (...args) => {
              let rejected = false, reason;
              try { await actual; } catch (e) { rejected = true; reason = e; }
              if (!rejected) {
                if (prop === 'toThrow' && negated) return;
                throw new Error(withCustomMessage('Expected promise to reject, but it resolved'));
              }
              if (prop === 'toThrow' || prop === 'toThrowError') {
                return buildMatchers(() => { throw reason; }, negated, customMessage)[prop](...args);
              }
              return buildMatchers(reason, negated, customMessage)[prop](...args);
            };
          },
        });
      },
      toBe(expected) { check(Object.is(actual, expected), () => `Expected ${fmt(actual)} to be ${fmt(expected)}`); },
      toEqual(expected) {
        if (expected && typeof expected === 'object' && expected[ASYM] && typeof expected._tryMatch === 'function') {
          const r = expected._tryMatch(actual);
          if (r && typeof r.then === 'function') {
            return r.then((ok) => {
              check(Boolean(ok), () => `Expected ${fmt(actual)} to equal ${fmt(expected)}`);
            });
          }
          check(Boolean(r), () => `Expected ${fmt(actual)} to equal ${fmt(expected)}`);
          return;
        }
        check(matchEqual(actual, expected, false), () => `Expected ${fmt(actual)} to equal ${fmt(expected)}`);
      },
      toStrictEqual(expected) { check(matchEqual(actual, expected, true), () => `Expected ${fmt(actual)} to strictly equal ${fmt(expected)}`); },
      toBeDefined() { check(actual !== undefined, `Expected value to be defined, got undefined`); },
      toBeUndefined() { check(actual === undefined, () => `Expected ${fmt(actual)} to be undefined`); },
      toBeNull() { check(actual === null, () => `Expected ${fmt(actual)} to be null`); },
      toBeNil() { check(actual === null || actual === undefined, () => `Expected ${fmt(actual)} to be null or undefined`); },
      toBeTruthy() { check(Boolean(actual), () => `Expected ${fmt(actual)} to be truthy`); },
      toBeFalsy() { check(!actual, () => `Expected ${fmt(actual)} to be falsy`); },
      toBeNaN() { check(Number.isNaN(actual), () => `Expected ${fmt(actual)} to be NaN`); },
      toBeTrue() { check(actual === true, () => `Expected ${fmt(actual)} to be true`); },
      toBeFalse() { check(actual === false, () => `Expected ${fmt(actual)} to be false`); },
      toBeGreaterThan(n) { check(actual > n, () => `Expected ${fmt(actual)} > ${fmt(n)}`); },
      toBeGreaterThanOrEqual(n) { check(actual >= n, () => `Expected ${fmt(actual)} >= ${fmt(n)}`); },
      toBeLessThan(n) { check(actual < n, () => `Expected ${fmt(actual)} < ${fmt(n)}`); },
      toBeLessThanOrEqual(n) { check(actual <= n, () => `Expected ${fmt(actual)} <= ${fmt(n)}`); },
      toBeWithin(start, end) { check(typeof actual === 'number' && actual >= start && actual < end, () => `Expected ${fmt(actual)} to be within [${fmt(start)}, ${fmt(end)})`); },
      toBeCloseTo(n, digits = 2) {
        const diff = Math.abs(actual - n);
        const tol = Math.pow(10, -digits) / 2;
        check(diff < tol, () => `Expected ${fmt(actual)} to be close to ${fmt(n)} (precision ${digits})`);
      },
      toContain(item) {
        const ok = typeof actual === 'string' ? actual.includes(String(item))
          : Array.isArray(actual) ? actual.includes(item)
          : (actual && typeof actual.has === 'function') ? actual.has(item)
          : (actual && Symbol.iterator in Object(actual)) ? Array.from(actual).includes(item)
          : false;
        check(ok, () => `Expected ${fmt(actual)} to contain ${fmt(item)}`);
      },
      toContainEqual(item) {
        const arr = actual && Symbol.iterator in Object(actual) ? Array.from(actual) : [];
        check(arr.some(el => matchEqual(el, item, false)), () => `Expected ${fmt(actual)} to contain equal ${fmt(item)}`);
      },
      toContainKey(key) {
        const ok = actual != null && (typeof actual === 'object' || typeof actual === 'function') && Object.getOwnPropertyDescriptor(actual, key) !== undefined;
        check(ok, () => `Expected ${fmt(actual)} to contain key ${fmt(key)}`);
      },
      toContainKeys(keys) {
        const isObj = actual != null && (typeof actual === 'object' || typeof actual === 'function');
        let ok = isObj && Array.isArray(keys);
        if (ok) {
          for (let i = 0; i < keys.length; i++) {
            if (!(i in keys) || Object.getOwnPropertyDescriptor(actual, keys[i]) === undefined) { ok = false; break; }
          }
        }
        check(ok, () => `Expected ${fmt(actual)} to contain keys ${fmt(keys)}`);
      },
      toContainAnyKeys(keys) {
        const isObj = actual != null && (typeof actual === 'object' || typeof actual === 'function');
        let ok = false;
        if (isObj && Array.isArray(keys)) {
          for (let i = 0; i < keys.length; i++) {
            if (!(i in keys)) continue;
            if (Object.getOwnPropertyDescriptor(actual, keys[i]) !== undefined) { ok = true; break; }
          }
        }
        check(ok, () => `Expected ${fmt(actual)} to contain any keys ${fmt(keys)}`);
      },
      toContainAllKeys(keys) {
        const isObj = actual != null && (typeof actual === 'object' || typeof actual === 'function');
        let ok = isObj && Array.isArray(keys);
        if (ok) {
          const own = Object.keys(actual);
          ok = own.length === keys.length && keys.every((k, i) => (i in keys) && Object.getOwnPropertyDescriptor(actual, k) !== undefined);
        }
        check(ok, () => `Expected ${fmt(actual)} to contain all keys ${fmt(keys)}`);
      },
      toContainValue(val) {
        const isObj = actual != null && typeof actual === 'object';
        const ok = isObj && Object.values(actual).some(v => matchEqual(v, val, false));
        check(ok, () => `Expected ${fmt(actual)} to contain value ${fmt(val)}`);
      },
      toContainValues(vals) {
        const isObj = actual != null && typeof actual === 'object';
        const objVals = isObj ? Object.values(actual) : [];
        const ok = isObj && Array.isArray(vals) && vals.every(v => objVals.some(ov => matchEqual(ov, v, false)));
        check(ok, () => `Expected ${fmt(actual)} to contain values ${fmt(vals)}`);
      },
      toContainAnyValues(vals) {
        const isObj = actual != null && typeof actual === 'object';
        const objVals = isObj ? Object.values(actual) : [];
        const ok = isObj && Array.isArray(vals) && vals.some(v => objVals.some(ov => matchEqual(ov, v, false)));
        check(ok, () => `Expected ${fmt(actual)} to contain any values ${fmt(vals)}`);
      },
      toContainAllValues(vals) {
        const isObj = actual != null && typeof actual === 'object';
        const objVals = isObj ? Object.values(actual) : [];
        const ok = isObj && Array.isArray(vals) && objVals.length === vals.length && vals.every(v => objVals.some(ov => matchEqual(ov, v, false)));
        check(ok, () => `Expected ${fmt(actual)} to contain all values ${fmt(vals)}`);
      },
      toHaveLength(len) {
        const got = actual != null
          ? (actual.length !== undefined ? actual.length : (actual.size !== undefined ? actual.size : actual.byteLength))
          : undefined;
        check(got === len, `Expected length ${len}, got ${got}`);
      },
      toHaveProperty(path, val) {
        const r = getPath(actual, path);
        if (arguments.length >= 2) check(r.found && matchEqual(r.value, val, false), () => `Expected property ${fmt(path)} to equal ${fmt(val)}, got ${fmt(r.value)}`);
        else check(r.found, () => `Expected object to have property ${fmt(path)}`);
      },
      toMatch(pattern) {
        const ok = pattern instanceof RegExp ? pattern.test(String(actual)) : String(actual).includes(String(pattern));
        check(ok, () => `Expected ${fmt(actual)} to match ${fmt(pattern)}`);
      },
      toMatchObject(subset) {
        const ok = subset && subset[ASYM] ? Boolean(subset.match(actual)) : matchSubset(actual, subset);
        check(ok, () => `Expected ${fmt(actual)} to match object ${fmt(subset)}`);
      },
      toStartWith(prefix) { check(typeof actual === 'string' && actual.startsWith(prefix), () => `Expected ${fmt(actual)} to start with ${fmt(prefix)}`); },
      toEndWith(suffix) { check(typeof actual === 'string' && actual.endsWith(suffix), () => `Expected ${fmt(actual)} to end with ${fmt(suffix)}`); },
      toInclude(substr) { check(typeof actual === 'string' && actual.includes(substr), () => `Expected ${fmt(actual)} to include ${fmt(substr)}`); },
      toIncludeRepeated(substr, times) {
        if (typeof substr !== 'string' || substr.length === 0) {
          throw new TypeError('toIncludeRepeated requires a non-empty string');
        }
        if (typeof times !== 'number' || !Number.isInteger(times) || times < 0 || Object.is(times, -0)) {
          throw new RangeError('toIncludeRepeated requires a non-negative integer count');
        }
        const sub = substr;
        let count = 0;
        if (typeof actual === 'string') {
          let pos = 0;
          while ((pos = actual.indexOf(sub, pos)) !== -1) {
            count++;
            pos += sub.length;
          }
        }
        check(typeof actual === 'string' && count === times, () => `Expected ${fmt(actual)} to include ${fmt(sub)} ${times} times, got ${count}`);
      },
      toBeInstanceOf(ctor) { check(actual instanceof ctor, () => `Expected ${fmt(actual)} to be instance of ${ctor && ctor.name}`); },
      toBeArray() { check(Array.isArray(actual), () => `Expected ${fmt(actual)} to be an array`); },
      toBeString() { check(typeof actual === 'string', () => `Expected ${fmt(actual)} to be a string`); },
      toBeNumber() { check(typeof actual === 'number' && !Number.isNaN(actual), () => `Expected ${fmt(actual)} to be a number`); },
      toBeBoolean() { check(typeof actual === 'boolean', () => `Expected ${fmt(actual)} to be a boolean`); },
      toBeFunction() { check(typeof actual === 'function', () => `Expected ${fmt(actual)} to be a function`); },
      toBeObject() { check(actual !== null && typeof actual === 'object' && !Array.isArray(actual), () => `Expected ${fmt(actual)} to be an object`); },
      toBeInteger() { check(Number.isInteger(actual), () => `Expected ${fmt(actual)} to be an integer`); },
      toBeEmpty() {
        const empty = typeof actual === 'string' || Array.isArray(actual) ? actual.length === 0
          : actual instanceof Set || actual instanceof Map ? actual.size === 0
          : actual && typeof actual === 'object' ? Object.keys(actual).length === 0 : false;
        check(empty, () => `Expected ${fmt(actual)} to be empty`);
      },
      toBeEmptyObject() {
        check(actual !== null && typeof actual === 'object' && !Array.isArray(actual) && Object.keys(actual).length === 0, () => `Expected ${fmt(actual)} to be an empty object`);
      },
      toSatisfy(pred) { check(Boolean(pred(actual)), () => `Expected ${fmt(actual)} to satisfy predicate`); },
      pass() { check(true, 'Expected pass'); },
      fail(msg) { check(false, msg !== undefined ? String(msg) : 'expect().fail() called'); },
      toRun(expectedStdout) {
        const args = Array.isArray(actual) ? actual.map(String) : [String(actual)];
        const proc = globalThis.Bun && typeof globalThis.Bun.spawnSync === 'function'
          ? globalThis.Bun.spawnSync({ cmd: [process.execPath, ...args], stdout: 'pipe', stderr: 'pipe' })
          : null;
        if (!proc) {
          check(false, 'toRun requires Bun.spawnSync');
          return;
        }
        const out = proc.stdout ? proc.stdout.toString() : '';
        const err = proc.stderr ? proc.stderr.toString() : '';
        check(proc.exitCode === 0, `Expected [${args.join(', ')}] to exit 0, got ${proc.exitCode}\nstdout: ${out}\nstderr: ${err}`);
        if (expectedStdout !== undefined) {
          check(out === expectedStdout, () => `Expected stdout ${fmt(out)} to equal ${fmt(expectedStdout)}`);
        }
      },
      toThrow(expected) {
        const matchThrown = (err) => {
          if (expected === undefined) { check(true, 'Expected function not to throw'); return; }
          let ok = false;
          const msg = err && err.message !== undefined ? String(err.message) : String(err);
          const errCode = err && err.code !== undefined ? String(err.code) : '';
          const full = errCode ? `${errCode}: ${msg}` : msg;
          if (typeof expected === 'string') ok = msg.includes(expected) || errCode === expected || full.includes(expected);
          else if (expected instanceof RegExp) ok = expected.test(msg) || (errCode !== '' && expected.test(errCode)) || expected.test(full);
          else if (typeof expected === 'function') ok = err instanceof expected;
          else if (expected && expected[ASYM]) ok = Boolean(expected.match(err));
          else if (expected instanceof Error) ok = err === expected || (err instanceof expected.constructor && msg === expected.message);
          else if (expected && typeof expected === 'object') ok = matchSubset(err, expected);
          check(ok, () => `Expected thrown error (${msg}) to match ${fmt(expected)}`);
        };
        let threw = false, err, ret;
        try { ret = actual(); } catch (e) { threw = true; err = e; }
        if (!threw && ret && typeof ret.then === 'function' && (!negated || (actual && actual.constructor && actual.constructor.name === 'AsyncFunction'))) {
          const p = ret.then(
            () => { check(false, 'Expected function to throw'); },
            (e) => { matchThrown(e); },
          );
          pendingExpectations.push(p);
          return p;
        }
        if (!threw) { check(false, 'Expected function to throw'); return; }
        matchThrown(err);
      },
      toThrowError(expected) { return m.toThrow(expected); },
      toThrowErrorMatchingInlineSnapshot(expected) {
        let threw = false, err;
        try { actual(); } catch (e) { threw = true; err = e; }
        if (!threw) { check(false, 'Expected function to throw'); return; }
        if (expected === undefined) { check(true, 'Expected function not to throw'); return; }
        const msg = err && err.message !== undefined ? String(err.message) : String(err);
        const normExp = normalizeInlineSnapshot(expected);
        const quoted = JSON.stringify(msg);
        check(msg === normExp || quoted === normExp || `\`${msg}\`` === normExp || `"${msg}"` === normExp, `Expected thrown error (${quoted}) to match inline snapshot (${normExp})`);
      },
      toHaveBeenCalled() { check(actual && actual.mock && actual.mock.calls.length > 0, 'Expected mock to have been called'); },
      toBeCalled() { return m.toHaveBeenCalled(); },
      toHaveBeenCalledTimes(n) {
        const got = actual && actual.mock ? actual.mock.calls.length : -1;
        check(got === n, `Expected mock to be called ${n} times, got ${got}`);
      },
      toBeCalledTimes(n) { return m.toHaveBeenCalledTimes(n); },
      toHaveBeenCalledWith(...expectedArgs) {
        const calls = actual && actual.mock ? actual.mock.calls : [];
        check(calls.some(args => matchEqual(args, expectedArgs, false)), () => `Expected mock to have been called with ${fmt(expectedArgs)}`);
      },
      toBeCalledWith(...expectedArgs) { return m.toHaveBeenCalledWith(...expectedArgs); },
      toHaveBeenLastCalledWith(...expectedArgs) {
        const last = actual && actual.mock ? actual.mock.lastCall : undefined;
        check(last !== undefined && matchEqual(last, expectedArgs, false), () => `Expected last call to match ${fmt(expectedArgs)}, got ${fmt(last)}`);
      },
      lastCalledWith(...expectedArgs) { return m.toHaveBeenLastCalledWith(...expectedArgs); },
      toHaveBeenNthCalledWith(n, ...expectedArgs) {
        const call = actual && actual.mock ? actual.mock.calls[n - 1] : undefined;
        check(call !== undefined && matchEqual(call, expectedArgs, false), () => `Expected call #${n} to match ${fmt(expectedArgs)}, got ${fmt(call)}`);
      },
      nthCalledWith(n, ...expectedArgs) { return m.toHaveBeenNthCalledWith(n, ...expectedArgs); },
      toHaveReturned() {
        const res = actual && actual.mock ? actual.mock.results : [];
        check(res.some(r => r.type === 'return'), 'Expected mock to have returned');
      },
      toReturn() { return m.toHaveReturned(); },
      toHaveReturnedTimes(n) {
        const res = actual && actual.mock ? actual.mock.results.filter(r => r.type === 'return').length : -1;
        check(res === n, `Expected mock to have returned ${n} times, got ${res}`);
      },
      toReturnTimes(n) { return m.toHaveReturnedTimes(n); },
      toHaveReturnedWith(val) {
        if (!actual || !actual.mock) throw new Error('Expected value must be a mock function');
        if (arguments.length === 0) throw new Error('toHaveReturnedWith requires an expected value');
        const res = actual.mock.results || [];
        check(res.some(r => r.type === 'return' && matchEqual(r.value, val, false)), () => `Expected mock to have returned ${fmt(val)}`);
      },
      toReturnWith(val) { return m.toHaveReturnedWith(val); },
      toHaveLastReturnedWith(val) {
        const res = actual && actual.mock ? actual.mock.results : [];
        const last = res.length > 0 ? res[res.length - 1] : undefined;
        check(last && last.type === 'return' && matchEqual(last.value, val, false), () => `Expected last return to match ${fmt(val)}`);
      },
      toHaveNthReturnedWith(n, val) {
        const res = actual && actual.mock ? actual.mock.results : [];
        const item = res[n - 1];
        check(item && item.type === 'return' && matchEqual(item.value, val, false), () => `Expected return #${n} to match ${fmt(val)}`);
      },
      toBeOneOf(list) {
        const arr = Array.isArray(list) ? list : Array.from(list || []);
        check(arr.some(item => Object.is(actual, item) || matchEqual(actual, item, false)), () => `Expected ${fmt(actual)} to be one of ${fmt(arr)}`);
      },
      toBeDate() { check(actual instanceof Date, () => `Expected ${fmt(actual)} to be a Date`); },
      toBeValidDate() { check(actual instanceof Date && !Number.isNaN(actual.getTime()), () => `Expected ${fmt(actual)} to be a valid Date`); },
      toBeEmpty() {
        let empty = false;
        if (actual == null) {
          empty = false;
        } else if (typeof actual === 'string' || actual instanceof String || Array.isArray(actual)) {
          empty = actual.length === 0;
        } else if (actual instanceof Set || actual instanceof Map) {
          empty = actual.size === 0;
        } else if (ArrayBuffer.isView(actual) || actual instanceof ArrayBuffer) {
          empty = actual.byteLength === 0;
        } else if (typeof actual === 'object') {
          if (typeof actual.size === 'number' && typeof actual.arrayBuffer === 'function') {
            empty = actual.size === 0;
          } else if (typeof actual[Symbol.iterator] === 'function') {
            const it = actual[Symbol.iterator]();
            empty = Boolean(it.next().done);
          } else {
            empty = Object.keys(actual).length === 0;
          }
        }
        check(empty, () => `Expected ${fmt(actual)} to be empty`);
      },
      toBeEmptyObject() { check(actual !== null && typeof actual === 'object' && !Array.isArray(actual) && Object.keys(actual).length === 0, () => `Expected ${fmt(actual)} to be empty object`); },
      toBeArray() { check(Array.isArray(actual), () => `Expected ${fmt(actual)} to be an Array`); },
      toBeArrayOfSize(n) { check(Array.isArray(actual) && actual.length === n, `Expected array of size ${n}, got ${Array.isArray(actual) ? actual.length : typeof actual}`); },
      toBeObject() { check(actual !== null && typeof actual === 'object' && !Array.isArray(actual), () => `Expected ${fmt(actual)} to be an Object`); },
      toBeString() { check(typeof actual === 'string' || actual instanceof String, () => `Expected ${fmt(actual)} to be a string`); },
      toBeNumber() { check(typeof actual === 'number' || actual instanceof Number, () => `Expected ${fmt(actual)} to be a number`); },
      toBeFinite() { check(typeof actual === 'number' && Number.isFinite(actual), () => `Expected ${fmt(actual)} to be finite`); },
      toBeInteger() { check(Number.isInteger(actual), () => `Expected ${fmt(actual)} to be an integer`); },
      toBePositive() { check(typeof actual === 'number' && actual > 0 && Number.isFinite(actual), () => `Expected ${fmt(actual)} to be positive`); },
      toBeNegative() { check(typeof actual === 'number' && actual < 0 && Number.isFinite(actual), () => `Expected ${fmt(actual)} to be negative`); },
      toBeEven() {
        const ok = typeof actual === 'bigint' ? (actual % 2n === 0n) : (typeof actual === 'number' && Number.isFinite(actual) && actual % 2 === 0);
        check(ok, () => `Expected ${fmt(actual)} to be even`);
      },
      toBeOdd() {
        const ok = typeof actual === 'bigint' ? (actual % 2n === 1n || actual % 2n === -1n) : (typeof actual === 'number' && Number.isFinite(actual) && Math.abs(actual % 2) === 1);
        check(ok, () => `Expected ${fmt(actual)} to be odd`);
      },
      toBeBoolean() { check(typeof actual === 'boolean', () => `Expected ${fmt(actual)} to be a boolean`); },
      toBeTrue() { check(actual === true, () => `Expected ${fmt(actual)} to be true`); },
      toBeFalse() { check(actual === false, () => `Expected ${fmt(actual)} to be false`); },
      toBeFunction() { check(typeof actual === 'function', () => `Expected ${fmt(actual)} to be a function`); },
      toBeSymbol() { check(typeof actual === 'symbol', () => `Expected ${fmt(actual)} to be a symbol`); },
      toBeNil() { check(actual === null || actual === undefined, () => `Expected ${fmt(actual)} to be null or undefined`); },
      toBeTypeOf(expectedType) { check(typeof actual === expectedType, () => `Expected typeof ${fmt(actual)} to be ${expectedType}, got ${typeof actual}`); },
      toInclude(sub) { check(typeof actual === 'string' && actual.includes(sub), () => `Expected ${fmt(actual)} to include ${fmt(sub)}`); },
      toStartWith(prefix) { check(typeof actual === 'string' && actual.startsWith(prefix), () => `Expected ${fmt(actual)} to start with ${fmt(prefix)}`); },
      toEndWith(suffix) { check(typeof actual === 'string' && actual.endsWith(suffix), () => `Expected ${fmt(actual)} to end with ${fmt(suffix)}`); },
      toEqualIgnoringWhitespace(expected) {
        if (typeof expected !== 'string') {
          throw new TypeError('toEqualIgnoringWhitespace requires argument to be a string');
        }
        const ok = typeof actual === 'string' && actual.replace(/\s+/g, '') === expected.replace(/\s+/g, '');
        check(ok, () => `Expected ${fmt(actual)} to equal ${fmt(expected)} ignoring whitespace`);
      },
      toHaveBeenCalledOnce() {
        const calls = actual && actual.mock ? actual.mock.calls : [];
        check(calls.length === 1, () => `Expected mock to have been called once, got ${calls.length}`);
      },
      toSatisfy(pred) {
        let ok;
        try {
          ok = Boolean(pred(actual));
        } catch (err) {
          throw new Error(`predicate threw an exception: ${err && err.message ? err.message : String(err)}`);
        }
        check(ok, () => `Expected ${fmt(actual)} to satisfy predicate`);
      },
      pass(msg) {
        if (msg !== undefined && typeof msg !== 'string') {
          throw new TypeError("Expected message to be a string for 'pass'.");
        }
        check(true, msg !== undefined ? msg : 'passes by .pass() assertion');
      },
      fail(msg) {
        if (msg !== undefined && typeof msg !== 'string') {
          throw new TypeError("Expected message to be a string for 'fail'.");
        }
        check(false, msg !== undefined ? msg : 'fails by .fail() assertion');
      },
      toRun(expectedStdout) {
        const args = Array.isArray(actual) ? actual.map(String) : [String(actual)];
        const proc = globalThis.Bun && typeof globalThis.Bun.spawnSync === 'function'
          ? globalThis.Bun.spawnSync({ cmd: [process.execPath, ...args], stdout: 'pipe', stderr: 'pipe' })
          : null;
        if (!proc) {
          check(false, 'toRun requires Bun.spawnSync');
          return;
        }
        const out = proc.stdout ? proc.stdout.toString() : '';
        const err = proc.stderr ? proc.stderr.toString() : '';
        check(proc.exitCode === 0, `Expected [${args.join(', ')}] to exit 0, got ${proc.exitCode}\nstdout: ${out}\nstderr: ${err}`);
        if (expectedStdout !== undefined) {
          check(out === expectedStdout, () => `Expected stdout ${fmt(out)} to equal ${fmt(expectedStdout)}`);
        }
      },
      toMatchSnapshot(propOrHint, maybeHint) {
        let propMatchers = null;
        let hint = '';
        if (typeof propOrHint === 'string') {
          hint = propOrHint;
        } else if (propOrHint && typeof propOrHint === 'object') {
          propMatchers = propOrHint;
          if (typeof maybeHint === 'string') hint = maybeHint;
        }
        if (propMatchers) {
          check(matchSubset(actual, propMatchers), () => `Expected ${fmt(actual)} to match snapshot property matchers ${fmt(propMatchers)}`);
        }
        const testFile = currentTestFilePath || (globalThis.process && Array.isArray(globalThis.process.argv) ? globalThis.process.argv[1] : '');
        const baseName = currentTestSnapBase || 'unknown';
        const counterBase = hint ? `${baseName}: ${hint}` : baseName;
        const count = (snapCounters.get(counterBase) || 0) + 1;
        snapCounters.set(counterBase, count);
        const snapKey = `${counterBase} ${count}`;
        const { snapPath, exportsObj } = loadSnapExports(testFile);
        if (!exportsObj) {
          check(false, `Snapshot file not found: ${snapPath} (for "${snapKey}")`);
          return;
        }
        if (!Object.prototype.hasOwnProperty.call(exportsObj, snapKey)) {
          check(false, `Snapshot "${snapKey}" not found in ${snapPath}`);
          return;
        }
        const expectedSnap = String(exportsObj[snapKey]).replace(/\r\n/g, '\n');
        const effectiveVal = propMatchers ? applyPropertyMatchers(actual, propMatchers) : actual;
        const actualSnap = formatBunSnapshot(effectiveVal);
        const ok = actualSnap === expectedSnap;
        check(ok, `Snapshot "${snapKey}" mismatch:\n  Expected: ${JSON.stringify(expectedSnap)}\n  Received: ${JSON.stringify(actualSnap)}`);
      },
      toThrowErrorMatchingSnapshot(hint) {
        let threw = false, err;
        try { actual(); } catch (e) { threw = true; err = e; }
        if (!threw) { check(false, 'Expected function to throw'); return; }
        const msg = err && err.message !== undefined ? String(err.message) : String(err);
        return buildMatchers(msg, negated, customMessage).toMatchSnapshot(hint);
      },
      toMatchInlineSnapshot(propOrExpected, maybeExpected) {
        let propMatchers = null;
        let expected = propOrExpected;
        if (maybeExpected !== undefined && propOrExpected && typeof propOrExpected === 'object') {
          propMatchers = propOrExpected;
          expected = maybeExpected;
        }
        if (expected === undefined) return;
        const normExp = normalizeInlineSnapshot(expected);
        const effectiveVal = propMatchers ? applyPropertyMatchers(actual, propMatchers) : actual;
        const snapInner = formatSnapInner(effectiveVal, 0, new Set()).trim();
        const serialized = typeof effectiveVal === 'string' ? JSON.stringify(effectiveVal) : fmt(effectiveVal);
        const rawQuoted = typeof effectiveVal === 'string' ? `"${effectiveVal}"` : serialized;
        const ok = snapInner === normExp || serialized === normExp || rawQuoted === normExp || (typeof effectiveVal === 'string' && effectiveVal === normExp);
        check(ok, `Inline snapshot mismatch:\n  Expected: ${normExp}\n  Received: ${snapInner}`);
      },
    };
    const makeMatcherContext = (isNotFlag) => ({
      isNot: isNotFlag,
      equals: (a, b) => matchEqual(a, b, false),
      promise: '',
      utils: {
        matcherHint: (name) => String(name || ''),
        printExpected: fmt,
        printReceived: fmt,
        stringify: fmt,
        RECEIVED_COLOR: (s) => String(s),
        EXPECTED_COLOR: (s) => String(s),
        DIM_COLOR: (s) => String(s),
        INVERTED_COLOR: (s) => String(s),
        BOLD_WEIGHT: (s) => String(s),
      },
    });
    for (const [k, fn] of Object.entries(customMatchers)) {
      m[k] = (...args) => {
        const applyResult = (resolved) => {
          if (!resolved || typeof resolved !== 'object' || !('pass' in resolved)) {
            let valStr;
            if (resolved === undefined) valStr = 'undefined';
            else if (resolved === null) valStr = 'null';
            else if (typeof resolved === 'object') {
              try { valStr = JSON.stringify(resolved); } catch { valStr = String(resolved); }
            } else {
              valStr = String(resolved);
            }
            const err = new Error(
              `Unexpected return from matcher function \`${k}\`.\n` +
              `Matcher functions should return an object in the following format:\n` +
              `  {message?: string | function, pass: boolean}\n` +
              `'${valStr}' was returned`
            );
            err.name = 'ExpectError';
            throw err;
          }
          const ok = Boolean(resolved.pass);
          if (negated ? ok : !ok) {
            let rawMsg;
            if (typeof resolved.message === 'function') {
              rawMsg = `${resolved.message()}`;
            } else if (resolved.message !== undefined) {
              rawMsg = `${resolved.message}`;
            } else {
              rawMsg = 'No message was specified for this matcher.';
            }
            const err = new Error(withCustomMessage(rawMsg));
            err.name = 'ExpectError';
            throw err;
          }
        };
        const matcherContext = makeMatcherContext(negated);
        const res = fn.call(matcherContext, actual, ...args);
        if (res && (typeof res === 'object' || typeof res === 'function') && typeof res.then === 'function') {
          return Promise.resolve(res).then(applyResult);
        }
        applyResult(res);
      };
    }
    return m;
  }

  const customMatchers = Object.create(null);
  let assertionCount = 0;
  let expectedAssertionCount = null;
  let requireAtLeastOneAssertion = false;
  let pendingExpectations = [];

  function normalizeInlineSnapshot(expected) {
    let s = String(expected);
    if (!s.includes('\n')) return s.trim();
    const lines = s.split('\n');
    if (lines.length > 0 && lines[0].trim() === '') lines.shift();
    if (lines.length > 0 && lines[lines.length - 1].trim() === '') lines.pop();
    let minIndent = Infinity;
    for (const line of lines) {
      if (line.trim() === '') continue;
      const m = /^(\s*)/.exec(line);
      if (m && m[1].length < minIndent) minIndent = m[1].length;
    }
    if (minIndent > 0 && Number.isFinite(minIndent)) {
      return lines.map(l => l.slice(minIndent)).join('\n');
    }
    return lines.join('\n');
  }

  function expect(actual, customMessage) {
    assertionCount++;
    return buildMatchers(actual, false, customMessage);
  }
  expect.extend = function extend(matchers) {
    if (!matchers || typeof matchers !== 'object') {
      throw new TypeError('expect.extend requires an object of matchers');
    }
    const seen = new Set();
    const entries = [];
    let cur = matchers;
    while (cur && cur !== Object.prototype) {
      const keys = Object.getOwnPropertyNames(cur);
      for (let i = 0; i < keys.length; i++) {
        const k = keys[i];
        if (k === 'constructor' || seen.has(k)) continue;
        seen.add(k);
        entries.push([k, matchers[k]]);
      }
      cur = Object.getPrototypeOf(cur);
    }
    for (let i = 0; i < entries.length; i++) {
      const [k, v] = entries[i];
      if (typeof v !== 'function' || /^class\b/.test(Function.prototype.toString.call(v))) {
        const tname = v === null ? 'null' : typeof v;
        throw new TypeError(`expect.extend: \`${k}\` is not a valid matcher. Must be a function, is "${tname}"`);
      }
    }
    const makeAsyncCtx = (isNotFlag) => ({
      isNot: isNotFlag,
      equals: (a, b) => matchEqual(a, b, false),
      promise: '',
      utils: {
        matcherHint: (name) => String(name || ''),
        printExpected: fmt,
        printReceived: fmt,
        stringify: fmt,
        RECEIVED_COLOR: (s) => String(s),
        EXPECTED_COLOR: (s) => String(s),
        DIM_COLOR: (s) => String(s),
        INVERTED_COLOR: (s) => String(s),
        BOLD_WEIGHT: (s) => String(s),
      },
    });
    for (const [k, v] of entries) {
      if (typeof v === 'function') {
        customMatchers[k] = v;
        const makeCustomAsym = (isNotFlag, label) => (...expectedArgs) => {
          const evalSyncOrAsync = (actual) => {
            const fn = customMatchers[k] || v;
            const res = fn.call(makeAsyncCtx(isNotFlag), actual, ...expectedArgs);
            if (res && (typeof res === 'object' || typeof res === 'function') && typeof res.then === 'function') {
              return Promise.resolve(res).then((resolved) => {
                const ok = Boolean(resolved && resolved.pass);
                return isNotFlag ? !ok : ok;
              });
            }
            const ok = Boolean(res && res.pass);
            return isNotFlag ? !ok : ok;
          };
          const obj = asymmetric(
            actual => {
              const r = evalSyncOrAsync(actual);
              return (r && typeof r.then === 'function') ? true : Boolean(r);
            },
            label,
          );
          obj._tryMatch = evalSyncOrAsync;
          return obj;
        };
        expect[k] = makeCustomAsym(false, k);
        if (expect.not) {
          expect.not[k] = makeCustomAsym(true, `Not${k}`);
        }
      }
    }
  };
  expect.assertions = function assertions(n) { expectedAssertionCount = n; };
  expect.hasAssertions = function hasAssertions() { requireAtLeastOneAssertion = true; };
  expect.anything = () => asymmetric(v => v !== null && v !== undefined, 'Anything');
  expect.any = ctor => asymmetric(v => {
    if (ctor === String) return typeof v === 'string' || v instanceof String;
    if (ctor === Number) return typeof v === 'number' || v instanceof Number;
    if (ctor === Boolean) return typeof v === 'boolean' || v instanceof Boolean;
    if (ctor === Function) return typeof v === 'function';
    if (ctor === Object) return v !== null && typeof v === 'object';
    if (ctor === Array) return Array.isArray(v);
    if (ctor === Symbol) return typeof v === 'symbol';
    if (ctor === BigInt) return typeof v === 'bigint';
    return v instanceof ctor;
  }, `Any<${ctor && ctor.name}>`);
  expect.objectContaining = obj => asymmetric(v => matchSubset(v, obj), `ObjectContaining`);
  expect.arrayContaining = arr => asymmetric(v => !isProxyVal(v) && !isProxyVal(arr) && Array.isArray(v) && Array.isArray(arr) && arr.every(item => v.some(el => matchEqual(el, item, false))), `ArrayContaining`);
  expect.stringContaining = s => asymmetric(v => typeof v === 'string' && v.includes(s), `StringContaining(${s})`);
  expect.stringMatching = p => asymmetric(v => typeof v === 'string' && (p instanceof RegExp ? p.test(v) : v.includes(p)), `StringMatching`);
  expect.closeTo = (n, digits = 2) => asymmetric(v => typeof v === 'number' && Math.abs(v - n) < Math.pow(10, -digits) / 2, `CloseTo(${n})`);
  expect.not = {
    objectContaining: obj => asymmetric(v => !matchSubset(v, obj), 'NotObjectContaining'),
    arrayContaining: arr => asymmetric(v => !(!isProxyVal(v) && !isProxyVal(arr) && Array.isArray(v) && Array.isArray(arr) && arr.every(item => v.some(el => matchEqual(el, item, false)))), 'NotArrayContaining'),
    stringContaining: s => asymmetric(v => !(typeof v === 'string' && v.includes(s)), `NotStringContaining(${s})`),
    stringMatching: p => asymmetric(v => !(typeof v === 'string' && (p instanceof RegExp ? p.test(v) : v.includes(p))), 'NotStringMatching'),
  };
  expect.unreachable = msg => {
    if (msg instanceof Error) throw msg;
    throw new Error(msg !== undefined ? String(msg) : 'reached unreachable code');
  };

  function invokeHookOrTest(fn) {
    if (fn.length >= 1) {
      return new Promise((resolve, reject) => {
        let settled = false;
        const done = err => {
          if (settled) return;
          settled = true;
          if (err) reject(err); else resolve();
        };
        try {
          const ret = fn(done);
          if (ret && typeof ret.then === 'function') ret.then(() => done(), done);
        } catch (e) { done(e); }
      });
    }
    return fn();
  }

  function escapeXml(str) {
    return String(str)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&apos;');
  }

  function formatJunitXml(filePath, stats) {
    const total = stats.pass + stats.fail + stats.skip + stats.todo;
    const totalTimeSec = ((stats.durationMs || 0) / 1000).toFixed(4);
    let xml = '<?xml version="1.0" encoding="UTF-8"?>\n';
    xml += `<testsuites name="home test" tests="${total}" failures="${stats.fail}" skipped="${stats.skip + stats.todo}" time="${totalTimeSec}">\n`;
    xml += `  <testsuite name="${escapeXml(filePath)}" file="${escapeXml(filePath)}" tests="${total}" failures="${stats.fail}" skipped="${stats.skip + stats.todo}" time="${totalTimeSec}">\n`;
    for (const c of stats.cases) {
      const tSec = ((c.durationMs || 0) / 1000).toFixed(4);
      xml += `    <testcase classname="${escapeXml(c.classname)}" name="${escapeXml(c.name)}" time="${tSec}"`;
      if (c.status === 'pass') {
        xml += ' />\n';
      } else if (c.status === 'skip' || c.status === 'todo') {
        xml += `>\n      <skipped message="${escapeXml(c.status)}" />\n    </testcase>\n`;
      } else {
        xml += `>\n      <failure message="${escapeXml(c.error || 'Assertion failed')}">${escapeXml(c.error || '')}</failure>\n    </testcase>\n`;
      }
    }
    xml += '  </testsuite>\n</testsuites>\n';
    return xml;
  }

  async function runAllTests(runOpts) {
    const opts = Object.assign({}, globalThis.__home_tool_test_options || {}, runOpts || {});
    const nameRegex = opts.testNamePattern ? new RegExp(opts.testNamePattern) : null;
    const bailLimit = opts.bail === true ? 1 : (typeof opts.bail === 'number' && opts.bail > 0 ? opts.bail : 0);
    const timeoutMs = typeof opts.timeout === 'number' && opts.timeout > 0 ? opts.timeout : 0;
    const rerunEach = typeof opts.rerunEach === 'number' && opts.rerunEach > 1 ? Math.floor(opts.rerunEach) : 1;
    const runTodo = Boolean(opts.todo);

    const nowReal = () => (realTimers && realTimers.Date ? realTimers.Date.now() : Date.now());
    const runStart = nowReal();
    const stats = { pass: 0, fail: 0, skip: 0, todo: 0, filtered: 0, bailed: false, durationMs: 0, failures: [], cases: [] };
    currentTestFilePath = (globalThis.process && Array.isArray(globalThis.process.argv) && globalThis.process.argv[1]) || '';
    snapCounters.clear();

    function suiteHasOnly(s) {
      return s.only || s.tests.some(t => t.only) || s.suites.some(suiteHasOnly);
    }

    function invokeWithTimeout(fn, perTestTimeout) {
      const res = invokeHookOrTest(fn);
      if (!(res && typeof res.then === 'function')) return res;
      const effectiveMs = perTestTimeout !== undefined ? perTestTimeout : timeoutMs;
      if (effectiveMs <= 0) return res;
      const setTimer = (realTimers && typeof realTimers.setTimeout === 'function') ? realTimers.setTimeout : setTimeout;
      const clearTimer = (realTimers && typeof realTimers.clearTimeout === 'function') ? realTimers.clearTimeout : clearTimeout;
      let timer;
      return Promise.race([
        res,
        new Promise((_, reject) => {
          timer = setTimer.call(globalThis, () => {
            const err = new Error(`Test timed out after ${effectiveMs}ms`);
            err.code = 'ERR_TEST_TIMEOUT';
            reject(err);
          }, effectiveMs);
          if (timer && typeof timer.unref === 'function') timer.unref();
        }),
      ]).finally(() => {
        if (timer !== undefined) clearTimer.call(globalThis, timer);
      });
    }

    async function runSuite(suite, prefix, snapPrefix, inheritedBeforeEach, inheritedAfterEach, parentOnly, parentSkip, parentConcurrent, parentTodo) {
      if (stats.bailed) return;
      const fullPrefix = suite.name ? (prefix ? `${prefix} > ${suite.name}` : suite.name) : prefix;
      const fullSnapPrefix = suite.name ? (snapPrefix ? `${snapPrefix} ${suite.name}` : suite.name) : snapPrefix;
      const effectiveSkip = parentSkip || suite.skip;
      const effectiveTodo = Boolean(parentTodo || suite.todo);
      const suiteChildrenHaveOnly = suite.tests.some(t => t.only) || suite.suites.some(suiteHasOnly);
      const effectiveOnly = suiteChildrenHaveOnly ? false : (parentOnly || suite.only);
      const effectiveConcurrent = suite.concurrent !== undefined ? suite.concurrent : Boolean(parentConcurrent);
      if (hasOnly && !effectiveOnly && !suiteHasOnly(suite)) return;

      const myBeforeEach = inheritedBeforeEach.concat(suite.beforeEach);
      const myAfterEach = suite.afterEach.concat(inheritedAfterEach);

      if (!effectiveSkip && (!effectiveTodo || runTodo)) {
        for (let i = 0; i < suite.beforeAll.length; i++) await invokeHookOrTest(suite.beforeAll[i]);
      }

      const runSingleTest = async (t) => {
        const label = fullPrefix ? `${fullPrefix} > ${t.name}` : t.name;
        const totalRepeats = 1 + (t.repeats || 0);
        const maxAttempts = 1 + (t.retry || 0);
        for (let runIdx = 0; runIdx < rerunEach; runIdx++) {
          if (stats.bailed) break;
          const caseStart = nowReal();
          let finalErr = null;
          let succeeded = false;
          for (let rep = 0; rep < totalRepeats; rep++) {
            let repOk = false;
            let repErr = null;
            for (let attempt = 0; attempt < maxAttempts; attempt++) {
              const innerAfterAllHooks = [];
              const finishedHooks = [];
              try {
                for (let hi = 0; hi < myBeforeEach.length; hi++) await invokeHookOrTest(myBeforeEach[hi]);
                assertionCount = 0;
                expectedAssertionCount = null;
                requireAtLeastOneAssertion = false;
                pendingExpectations = [];
                currentTestSnapBase = fullSnapPrefix ? `${fullSnapPrefix} ${t.name}` : t.name;
                currentTestInnerAfterAllHooks = innerAfterAllHooks;
                currentTestFinishedHooks = finishedHooks;
                currentTestIsConcurrent = Boolean(t.concurrent);
                try {
                  if (typeof globalThis.__home_post_microtask_flush === 'function') {
                    globalThis.__home_post_microtask_flush();
                  }
                  if (typeof t.fn === 'function') await invokeWithTimeout(t.fn, t.timeout);
                  if (pendingExpectations.length > 0) {
                    const pending = pendingExpectations.splice(0);
                    await Promise.all(pending);
                  }
                  if (expectedAssertionCount !== null && assertionCount !== expectedAssertionCount) {
                    throw new Error(`Expected ${expectedAssertionCount} assertions, got ${assertionCount}`);
                  }
                  if (requireAtLeastOneAssertion && assertionCount === 0) {
                    throw new Error('Expected at least one assertion to be called');
                  }
                } finally {
                  currentTestInnerAfterAllHooks = null;
                  currentTestFinishedHooks = null;
                  currentTestIsConcurrent = false;
                  currentTestSnapBase = '';
                  for (let fi = 0; fi < innerAfterAllHooks.length; fi++) await invokeHookOrTest(innerAfterAllHooks[fi]);
                  for (let hi = 0; hi < myAfterEach.length; hi++) await invokeHookOrTest(myAfterEach[hi]);
                  for (let fi = 0; fi < finishedHooks.length; fi++) await invokeHookOrTest(finishedHooks[fi]);
                }
                repOk = true;
                repErr = null;
                break;
              } catch (err) {
                repErr = err;
              }
            }
            if (!repOk) {
              finalErr = repErr;
              succeeded = false;
              break;
            }
            succeeded = true;
          }
          const isTodoTest = Boolean(effectiveTodo || t.todo);
          if (isTodoTest && runTodo) {
            if (succeeded) {
              stats.fail++;
              const msg = 'Error: this test is marked as todo but passes';
              stats.failures.push({ label, error: msg });
              stats.cases.push({ classname: fullPrefix || 'root', name: t.name, status: 'fail', durationMs: nowReal() - caseStart, error: msg });
              if (bailLimit > 0 && stats.fail >= bailLimit) stats.bailed = true;
              console.error(`FAIL ${label} (todo)\n  ${msg}`);
            } else {
              stats.todo++;
              stats.cases.push({ classname: fullPrefix || 'root', name: t.name, status: 'todo', durationMs: nowReal() - caseStart });
            }
          } else if (t.failing) {
            if (succeeded) {
              stats.fail++;
              const msg = 'Error: Expected failing test to fail, but it passed';
              stats.failures.push({ label, error: msg });
              stats.cases.push({ classname: fullPrefix || 'root', name: t.name, status: 'fail', durationMs: nowReal() - caseStart, error: msg });
              if (bailLimit > 0 && stats.fail >= bailLimit) stats.bailed = true;
              console.error(`FAIL ${label}\n  ${msg}`);
            } else if (finalErr && finalErr.code === 'ERR_TEST_TIMEOUT') {
              stats.fail++;
              const msg = finalErr && finalErr.stack ? finalErr.stack : String(finalErr);
              stats.failures.push({ label, error: msg });
              stats.cases.push({ classname: fullPrefix || 'root', name: t.name, status: 'fail', durationMs: nowReal() - caseStart, error: msg });
              if (bailLimit > 0 && stats.fail >= bailLimit) stats.bailed = true;
              console.error(`FAIL ${label}\n  ${msg}`);
            } else {
              stats.pass++;
              stats.cases.push({ classname: fullPrefix || 'root', name: t.name, status: 'pass', durationMs: nowReal() - caseStart });
            }
          } else if (succeeded) {
            stats.pass++;
            stats.cases.push({ classname: fullPrefix || 'root', name: t.name, status: 'pass', durationMs: nowReal() - caseStart });
          } else {
            stats.fail++;
            const msg = finalErr && finalErr.stack ? finalErr.stack : String(finalErr);
            stats.failures.push({ label, error: msg });
            stats.cases.push({ classname: fullPrefix || 'root', name: t.name, status: 'fail', durationMs: nowReal() - caseStart, error: msg });
            if (bailLimit > 0 && stats.fail >= bailLimit) stats.bailed = true;
            console.error(`FAIL ${label}\n  ${msg}`);
          }
          if (typeof realTimers.setImmediate === 'function' && ((stats.pass + stats.fail) & 7) === 7) {
            await new Promise(resolve => realTimers.setImmediate(resolve));
          }
        }
      };

      const canRunConcurrently = myBeforeEach.length === 0 && myAfterEach.length === 0 && rerunEach === 1;
      const isTestConcurrent = (t) => canRunConcurrently && (t.concurrent !== undefined ? t.concurrent : effectiveConcurrent);

      try {
        const items = suite.items;
        let ii = 0;
        while (ii < items.length) {
          if (stats.bailed) break;
          const node = items[ii];
          if (node.kind === 'suite') {
            ii++;
            await runSuite(node.suite, fullPrefix, fullSnapPrefix, myBeforeEach, myAfterEach, effectiveOnly, effectiveSkip, effectiveConcurrent, effectiveTodo);
            continue;
          }
          const t = node.entry;
          const label = fullPrefix ? `${fullPrefix} > ${t.name}` : t.name;
          if (nameRegex && !nameRegex.test(label)) {
            stats.filtered++;
            ii++;
            continue;
          }
          if ((effectiveTodo || t.todo) && !runTodo) {
            stats.todo++;
            stats.cases.push({ classname: fullPrefix || 'root', name: t.name, status: 'todo', durationMs: 0 });
            ii++;
            continue;
          }
          if (effectiveSkip || t.skip || (hasOnly && !effectiveOnly && !t.only)) {
            stats.skip++;
            stats.cases.push({ classname: fullPrefix || 'root', name: t.name, status: 'skip', durationMs: 0 });
            ii++;
            continue;
          }
          if (isTestConcurrent(t)) {
            const batch = [];
            while (ii < items.length && items[ii].kind === 'test') {
              const cand = items[ii].entry;
              const candLabel = fullPrefix ? `${fullPrefix} > ${cand.name}` : cand.name;
              if (nameRegex && !nameRegex.test(candLabel)) { stats.filtered++; ii++; continue; }
              if (cand.todo && !runTodo) { stats.todo++; stats.cases.push({ classname: fullPrefix || 'root', name: cand.name, status: 'todo', durationMs: 0 }); ii++; continue; }
              if (effectiveSkip || cand.skip || (hasOnly && !effectiveOnly && !cand.only)) { stats.skip++; stats.cases.push({ classname: fullPrefix || 'root', name: cand.name, status: 'skip', durationMs: 0 }); ii++; continue; }
              if (!isTestConcurrent(cand)) break;
              batch.push(cand);
              ii++;
            }
            const MAX_CONC = 6;
            let nextIdx = 0;
            const worker = async () => {
              while (nextIdx < batch.length && !stats.bailed) {
                const item = batch[nextIdx++];
                await runSingleTest(item);
              }
            };
            const workers = [];
            const numWorkers = Math.min(MAX_CONC, batch.length);
            for (let w = 0; w < numWorkers; w++) workers.push(worker());
            await Promise.all(workers);
            continue;
          }
          await runSingleTest(t);
          ii++;
        }
      } finally {
        if (!effectiveSkip) {
          for (let i = 0; i < suite.afterAll.length; i++) await invokeHookOrTest(suite.afterAll[i]);
        }
      }
    }

    await runSuite(rootSuite, '', '', [], [], false, false);
    stats.durationMs = nowReal() - runStart;
    stats.formatJunitXml = (filePath) => formatJunitXml(filePath, stats);
    return stats;
  }

  const createdMocks = new Set();
  const wrappedMock = function mock(impl) {
    const fn = baseMocks.mock(impl);
    createdMocks.add(fn);
    return fn;
  };
  if (typeof baseMocks.mock === 'function') {
    for (const k of Object.getOwnPropertyNames(baseMocks.mock)) {
      if (!(k in wrappedMock)) {
        try { wrappedMock[k] = baseMocks.mock[k]; } catch {}
      }
    }
  }
  function resolveMockCallerPath() {
    const stack = String((new Error()).stack || '');
    const lines = stack.split('\n');
    for (let i = 1; i < lines.length; i++) {
      const ln = lines[i];
      if (ln.includes('home:tool-') || ln.includes('mockModule')) continue;
      const fileUrlMatch = ln.match(/file:\/\/(\/[^\s:?#)]+)/);
      if (fileUrlMatch && fileUrlMatch[1]) {
        try { return decodeURIComponent(fileUrlMatch[1]); } catch { return fileUrlMatch[1]; }
      }
      const absPathMatch = ln.match(/\(?(\/[^\s:)]+):\d+:\d+\)?/);
      if (absPathMatch && absPathMatch[1] && !absPathMatch[1].startsWith('/<')) {
        return absPathMatch[1];
      }
    }
    return (typeof process !== 'undefined' && process && Array.isArray(process.argv) && process.argv[1]) || '';
  }

  wrappedMock.module = function mockModule(specifier, factory) {
    if (typeof Home === 'undefined' || typeof Home.mockModule !== 'function') {
      throw new Error('Home.mockModule is unavailable in this runtime');
    }
    return Home.mockModule(specifier, resolveMockCallerPath(), factory);
  };
  const wrappedSpyOn = function spyOn(obj, prop) {
    const spy = baseMocks.spyOn(obj, prop);
    createdMocks.add(spy);
    return spy;
  };
  wrappedMock.restore = function restore() {
    for (const m of createdMocks) {
      if (m && typeof m.mockRestore === 'function') m.mockRestore();
    }
    createdMocks.clear();
  };
  wrappedMock.clearAllMocks = function clearAllMocks() {
    for (const m of createdMocks) {
      if (m && typeof m.mockClear === 'function') m.mockClear();
    }
  };

  // ---- Fake Timers (jest.useFakeTimers / vi.useFakeTimers) ----
  let fakeTimersActive = false;
  let fakeNow = Date.now();
  let nextFakeId = 1;
  const fakeQueue = new Map();
  const fakeEntries = new WeakMap();
  const realTimers = {
    setTimeout: globalThis.setTimeout,
    clearTimeout: globalThis.clearTimeout,
    setInterval: globalThis.setInterval,
    clearInterval: globalThis.clearInterval,
    setImmediate: globalThis.setImmediate,
    clearImmediate: globalThis.clearImmediate,
    Date: globalThis.Date,
    performanceNow: globalThis.performance && globalThis.performance.now ? globalThis.performance.now.bind(globalThis.performance) : null,
  };
  let fakePerfStart = 0;

  function FakeDate(...args) {
    if (!new.target) return new realTimers.Date(Math.floor(fakeNow)).toString();
    const inst = args.length === 0 ? new realTimers.Date(Math.floor(fakeNow)) : new realTimers.Date(...args);
    if (new.target !== FakeDate && new.target.prototype) {
      Object.setPrototypeOf(inst, new.target.prototype);
    }
    return inst;
  }
  FakeDate.prototype = realTimers.Date.prototype;
  FakeDate.now = () => Math.floor(fakeNow);
  FakeDate.parse = realTimers.Date.parse;
  FakeDate.UTC = realTimers.Date.UTC;
  Object.setPrototypeOf(FakeDate, realTimers.Date);

  function disposeFakeEntry(entry) {
    if (!entry) return;
    entry.cleared = true;
    entry.refed = false;
    entry.fn = null;
    entry.args = null;
    if (entry.handle) entry.handle._destroyed = true;
    fakeQueue.delete(entry.id);
  }

  function clearAllFakeEntries() {
    for (const entry of fakeQueue.values()) {
      entry.cleared = true;
      entry.refed = false;
      entry.fn = null;
      entry.args = null;
      if (entry.handle) entry.handle._destroyed = true;
    }
    fakeQueue.clear();
  }

  function scheduleFake(fn, delay, interval, args) {
    const id = nextFakeId++;
    const ms = Math.max(0, Number(delay) || 0);
    const entry = { id, fn, delay: ms, runAt: fakeNow + ms, interval: interval ? Math.max(1, ms) : 0, args, refed: true, fired: false, cleared: false, handle: null };
    const handle = {
      _id: id,
      _destroyed: false,
      ref() { if (!entry.cleared) entry.refed = true; return handle; },
      unref() { entry.refed = false; return handle; },
      hasRef() { return !entry.cleared && !entry.fired && entry.refed; },
      refresh() {
        if (entry.cleared || !fakeTimersActive) return handle;
        entry.runAt = fakeNow + entry.delay;
        entry.fired = false;
        handle._destroyed = false;
        fakeQueue.set(id, entry);
        return handle;
      },
      [Symbol.toPrimitive]() { return id; },
    };
    entry.handle = handle;
    fakeEntries.set(handle, entry);
    fakeQueue.set(id, entry);
    return handle;
  }
  function clearFake(idOrHandle) {
    // A timer that has fired has left the queue, but clearing it still counts.
    const entry = fakeEntries.get(idOrHandle) ?? fakeQueue.get(idOrHandle);
    if (entry) disposeFakeEntry(entry);
  }
  function nextDueTimer(limitTime) {
    let best = null;
    for (const t of fakeQueue.values()) {
      if (!t.cleared && t.runAt <= limitTime && (!best || t.runAt < best.runAt || (t.runAt === best.runAt && t.id < best.id))) {
        best = t;
      }
    }
    return best;
  }
  function runFakeTimer(t) {
    fakeNow = t.runAt;
    const fn = t.fn;
    const args = t.args;
    if (t.interval > 0) {
      t.runAt = fakeNow + t.interval;
    } else {
      // Unlike a cleared timer, one that has fired can still be refreshed.
      t.fired = true;
      if (t.handle) t.handle._destroyed = true;
      fakeQueue.delete(t.id);
    }
    if (typeof fn === 'function') fn(...args);
  }

  const jestApi = {
    fn: wrappedMock,
    mock: wrappedMock.module,
    spyOn: wrappedSpyOn,
    clearAllMocks: wrappedMock.clearAllMocks,
    resetAllMocks() {
      for (const m of createdMocks) {
        if (m && typeof m.mockReset === 'function') m.mockReset();
      }
    },
    restoreAllMocks: wrappedMock.restore,
    setTimeout: setDefaultTimeout,
    useFakeTimers(opts) {
      let parsedNow;
      if (opts !== undefined) {
        if (opts === null || typeof opts !== 'object') {
          throw new TypeError('Expected options to be an object');
        }
        const rawNow = opts.now;
        if (rawNow !== undefined) {
          if (typeof rawNow === 'number') {
            if (!Number.isFinite(rawNow)) throw new TypeError('Expected options.now to be a finite number or Date');
            parsedNow = rawNow;
          } else if (rawNow instanceof realTimers.Date) {
            const t = rawNow.getTime();
            if (!Number.isFinite(t)) throw new TypeError('Expected options.now to be a valid Date');
            parsedNow = t;
          } else {
            throw new TypeError('Expected options.now to be a number or Date');
          }
        }
      }
      if (fakeTimersActive) jestApi.useRealTimers();
      fakeTimersActive = true;
      clearAllFakeEntries();
      fakeNow = parsedNow !== undefined ? parsedNow : realTimers.Date.now();
      fakePerfStart = fakeNow;
      globalThis.Date = FakeDate;
      const fakeSetTimeout = (fn, delay = 0, ...args) => scheduleFake(fn, delay, false, args);
      fakeSetTimeout.clock = true;
      const fakeSetInterval = (fn, delay = 0, ...args) => scheduleFake(fn, delay, true, args);
      fakeSetInterval.clock = true;
      const fakeSetImmediate = (fn, ...args) => scheduleFake(fn, 0, false, args);
      fakeSetImmediate.clock = true;
      globalThis.setTimeout = fakeSetTimeout;
      globalThis.clearTimeout = clearFake;
      globalThis.setInterval = fakeSetInterval;
      globalThis.clearInterval = clearFake;
      globalThis.setImmediate = fakeSetImmediate;
      globalThis.clearImmediate = clearFake;
      if (globalThis.performance) globalThis.performance.now = () => fakeNow - fakePerfStart;
      return jestApi;
    },
    useRealTimers() {
      if (!fakeTimersActive) return jestApi;
      fakeTimersActive = false;
      clearAllFakeEntries();
      globalThis.Date = realTimers.Date;
      globalThis.setTimeout = realTimers.setTimeout;
      globalThis.clearTimeout = realTimers.clearTimeout;
      globalThis.setInterval = realTimers.setInterval;
      globalThis.clearInterval = realTimers.clearInterval;
      globalThis.setImmediate = realTimers.setImmediate;
      globalThis.clearImmediate = realTimers.clearImmediate;
      if (globalThis.performance && realTimers.performanceNow) globalThis.performance.now = realTimers.performanceNow;
      return jestApi;
    },
    isFakeTimers() { return fakeTimersActive; },
    setSystemTime(now) {
      const val = now === undefined ? realTimers.Date.now() : (now instanceof realTimers.Date ? now.getTime() : Number(now));
      fakeNow = val;
      if (!fakeTimersActive) {
        globalThis.Date = FakeDate;
      }
      return jestApi;
    },
    getRealSystemTime() { return realTimers.Date.now(); },
    now() { return fakeTimersActive ? Math.floor(fakeNow) : realTimers.Date.now(); },
    getTimerCount() { return fakeQueue.size; },
    clearAllTimers() { clearAllFakeEntries(); return jestApi; },
    advanceTimersByTime(ms) {
      const target = fakeNow + Number(ms || 0);
      let steps = 0;
      while (steps++ < 100000) {
        const next = nextDueTimer(target);
        if (!next) break;
        runFakeTimer(next);
      }
      fakeNow = target;
      return jestApi;
    },
    async advanceTimersByTimeAsync(ms) {
      const target = fakeNow + Number(ms || 0);
      let steps = 0;
      while (steps++ < 100000) {
        await Promise.resolve();
        const next = nextDueTimer(target);
        if (!next) break;
        runFakeTimer(next);
        await Promise.resolve();
      }
      fakeNow = target;
      return jestApi;
    },
    advanceTimersToNextTimer(steps = 1) {
      for (let i = 0; i < steps; i++) {
        const next = nextDueTimer(Infinity);
        if (!next) break;
        runFakeTimer(next);
      }
      return jestApi;
    },
    runAllTimers() {
      let steps = 0;
      while (fakeQueue.size > 0 && steps++ < 100000) {
        const next = nextDueTimer(Infinity);
        if (!next) break;
        runFakeTimer(next);
      }
      return jestApi;
    },
    runOnlyPendingTimers() {
      const snapIds = new Set(fakeQueue.keys());
      let steps = 0;
      while (steps++ < 100000) {
        let best = null;
        for (const t of fakeQueue.values()) {
          if (snapIds.has(t.id) && (!best || t.runAt < best.runAt || (t.runAt === best.runAt && t.id < best.id))) best = t;
        }
        if (!best) break;
        snapIds.delete(best.id);
        runFakeTimer(best);
      }
      return jestApi;
    },
  };

  // node:test compatibility adapter (active in test mode).
  const nodeMockDisposers = [];
  function createNodeMockTracker(localDisposers) {
    const disposers = localDisposers || nodeMockDisposers;
    const track = (restoreFn) => {
      disposers.push(restoreFn);
      return restoreFn;
    };
    const timers = {
      enable(opts) {
        const nowOpt = opts && opts.now !== undefined ? opts.now : undefined;
        jestApi.useFakeTimers(nowOpt !== undefined ? { now: nowOpt } : undefined);
      },
      reset() { jestApi.useRealTimers(); },
      tick(ms) { jestApi.advanceTimersByTime(ms); },
      runAll() { jestApi.runAllTimers(); },
      setTime(now) { jestApi.setSystemTime(now); },
    };
    if (typeof Symbol.dispose === 'symbol') {
      timers[Symbol.dispose] = () => timers.reset();
    }
    const mockObj = {
      fn(original, implementation, options) {
        if (typeof original === 'object' && original !== null) {
          options = original;
          original = undefined;
          implementation = undefined;
        } else if (typeof implementation === 'object' && implementation !== null) {
          options = implementation;
          implementation = undefined;
        }
        if (options !== undefined && (typeof options !== 'object' || options === null)) {
          throw Object.assign(new TypeError('The "options" argument must be of type object.'), { code: 'ERR_INVALID_ARG_TYPE' });
        }
        let remainingTimes = Infinity;
        if (options && options.times !== undefined) {
          if (typeof options.times !== 'number' || !Number.isInteger(options.times) || options.times < 1) {
            throw Object.assign(new RangeError('The value of "options.times" is out of range.'), { code: 'ERR_OUT_OF_RANGE' });
          }
          remainingTimes = options.times;
        }
        const origFn = typeof original === 'function' ? original : (() => undefined);
        let activeImpl = typeof implementation === 'function' ? implementation : origFn;
        const onceEntries = [];
        const calls = [];
        let onTimesExhausted = null;
        const wrapped = function(...args) {
          const callIndex = calls.length;
          let targetFn = null;
          for (let i = 0; i < onceEntries.length; i++) {
            if (onceEntries[i].onCall === callIndex) {
              targetFn = onceEntries.splice(i, 1)[0].fn;
              break;
            }
          }
          if (!targetFn) {
            if (remainingTimes > 0) {
              targetFn = activeImpl;
              if (remainingTimes !== Infinity) {
                remainingTimes--;
                if (remainingTimes === 0) {
                  activeImpl = origFn;
                  if (typeof onTimesExhausted === 'function') onTimesExhausted();
                }
              }
            } else {
              targetFn = origFn;
            }
          }
          let result;
          let error;
          try {
            result = targetFn.apply(this, args);
          } catch (e) {
            error = e;
          }
          calls.push({ arguments: args, error, result, stack: new Error(), target: new.target, this: this });
          if (error !== undefined) throw error;
          return result;
        };
        const restoreFn = () => {
          activeImpl = origFn;
        };
        wrapped.mock = {
          get calls() { return calls; },
          callCount() { return calls.length; },
          mockImplementation(next) {
            if (typeof next !== 'function') {
              throw Object.assign(new TypeError('The "implementation" argument must be of type function.'), { code: 'ERR_INVALID_ARG_TYPE' });
            }
            activeImpl = next;
            remainingTimes = Infinity;
          },
          mockImplementationOnce(next, onCall) {
            if (typeof next !== 'function') {
              throw Object.assign(new TypeError('The "implementation" argument must be of type function.'), { code: 'ERR_INVALID_ARG_TYPE' });
            }
            const targetIdx = onCall === undefined ? calls.length : onCall;
            if (typeof targetIdx !== 'number' || !Number.isInteger(targetIdx) || targetIdx < calls.length) {
              throw Object.assign(new RangeError('The value of "onCall" is out of range.'), { code: 'ERR_OUT_OF_RANGE' });
            }
            onceEntries.push({ fn: next, onCall: targetIdx });
          },
          resetCalls() { calls.length = 0; },
          restore() { restoreFn(); },
        };
        wrapped._setTimesExhausted = (cb) => { onTimesExhausted = cb; };
        track(() => wrapped.mock.restore());
        return wrapped;
      },
      method(obj, methodName, implementation, options) {
        if ((typeof obj !== 'object' && typeof obj !== 'function') || obj === null) {
          throw Object.assign(new TypeError('The "object" argument must be of type object or function.'), { code: 'ERR_INVALID_ARG_TYPE' });
        }
        if (typeof implementation === 'object' && implementation !== null && options === undefined) {
          options = implementation;
          implementation = undefined;
        }
        if (options !== undefined && (typeof options !== 'object' || options === null)) {
          throw Object.assign(new TypeError('The "options" argument must be of type object.'), { code: 'ERR_INVALID_ARG_TYPE' });
        }
        if (options && options.getter && options.setter) {
          throw Object.assign(new TypeError('The property "options.setter" cannot be used with "options.getter".'), { code: 'ERR_INVALID_ARG_VALUE' });
        }
        if (options && options.getter) return mockObj.getter(obj, methodName, implementation, options);
        if (options && options.setter) return mockObj.setter(obj, methodName, implementation, options);
        const desc = Object.getOwnPropertyDescriptor(obj, methodName);
        const orig = obj[methodName];
        const mocked = mockObj.fn(typeof orig === 'function' ? orig : undefined, implementation, options);
        const restore = () => {
          if (desc) Object.defineProperty(obj, methodName, desc);
          else delete obj[methodName];
        };
        mocked.mock.restore = restore;
        if (typeof mocked._setTimesExhausted === 'function') mocked._setTimesExhausted(restore);
        obj[methodName] = mocked;
        return mocked;
      },
      getter(obj, prop, implementation, options) {
        if ((typeof obj !== 'object' && typeof obj !== 'function') || obj === null) {
          throw Object.assign(new TypeError('The "object" argument must be of type object or function.'), { code: 'ERR_INVALID_ARG_TYPE' });
        }
        if (typeof implementation === 'object' && implementation !== null && options === undefined) {
          options = implementation;
          implementation = undefined;
        }
        if (options !== undefined && (typeof options !== 'object' || options === null)) {
          throw Object.assign(new TypeError('The "options" argument must be of type object.'), { code: 'ERR_INVALID_ARG_TYPE' });
        }
        if (options && (options.getter === false || options.setter === true)) {
          throw Object.assign(new TypeError('The property "options.getter" is invalid.'), { code: 'ERR_INVALID_ARG_VALUE' });
        }
        const desc = Object.getOwnPropertyDescriptor(obj, prop);
        const origGet = desc && desc.get;
        const mocked = mockObj.fn(origGet, implementation, options);
        const restore = () => {
          if (desc) Object.defineProperty(obj, prop, desc);
          else delete obj[prop];
        };
        mocked.mock.restore = restore;
        if (typeof mocked._setTimesExhausted === 'function') mocked._setTimesExhausted(restore);
        Object.defineProperty(obj, prop, { get: mocked, set: desc && desc.set, configurable: true, enumerable: desc ? desc.enumerable : true });
        return mocked;
      },
      setter(obj, prop, implementation, options) {
        if ((typeof obj !== 'object' && typeof obj !== 'function') || obj === null) {
          throw Object.assign(new TypeError('The "object" argument must be of type object or function.'), { code: 'ERR_INVALID_ARG_TYPE' });
        }
        if (typeof implementation === 'object' && implementation !== null && options === undefined) {
          options = implementation;
          implementation = undefined;
        }
        if (options !== undefined && (typeof options !== 'object' || options === null)) {
          throw Object.assign(new TypeError('The "options" argument must be of type object.'), { code: 'ERR_INVALID_ARG_TYPE' });
        }
        if (options && (options.setter === false || options.getter === true)) {
          throw Object.assign(new TypeError('The property "options.setter" is invalid.'), { code: 'ERR_INVALID_ARG_VALUE' });
        }
        const desc = Object.getOwnPropertyDescriptor(obj, prop);
        const origSet = desc && desc.set;
        const mocked = mockObj.fn(origSet, implementation, options);
        const restore = () => {
          if (desc) Object.defineProperty(obj, prop, desc);
          else delete obj[prop];
        };
        mocked.mock.restore = restore;
        if (typeof mocked._setTimesExhausted === 'function') mocked._setTimesExhausted(restore);
        Object.defineProperty(obj, prop, { get: desc && desc.get, set: mocked, configurable: true, enumerable: desc ? desc.enumerable : true });
        return mocked;
      },
      property(obj, prop, value) {
        if ((typeof obj !== 'object' && typeof obj !== 'function') || obj === null) {
          throw Object.assign(new TypeError('The "object" argument must be of type object or function.'), { code: 'ERR_INVALID_ARG_TYPE' });
        }
        const desc = Object.getOwnPropertyDescriptor(obj, prop);
        let accessCount = 0;
        let current = arguments.length >= 3 ? value : (desc && 'value' in desc ? desc.value : obj[prop]);
        const restore = () => {
          if (desc) Object.defineProperty(obj, prop, desc);
          else delete obj[prop];
        };
        Object.defineProperty(obj, prop, {
          configurable: true,
          enumerable: desc ? desc.enumerable : true,
          get() { accessCount++; return current; },
          set(v) { current = v; },
        });
        track(restore);
        return {
          mock: {
            accessCount() { return accessCount; },
            mockImplementation(v) { current = v; },
            mockImplementationOnce(v) { current = v; },
            resetAccesses() { accessCount = 0; },
            restore,
          },
        };
      },
      timers,
      restoreAll() {
        for (let i = disposers.length - 1; i >= 0; i--) {
          try { disposers[i](); } catch {}
        }
        wrappedMock.restore();
      },
      reset() {
        mockObj.restoreAll();
        disposers.length = 0;
        jestApi.resetAllMocks();
        timers.reset();
      },
    };
    return mockObj;
  }

  function buildNodeTestContext(name, parentFullName, localDisposers) {
    const fullName = parentFullName ? `${parentFullName} > ${name}` : String(name);
    const ac = typeof AbortController === 'function' ? new AbortController() : null;
    const afterHooks = [];
    const beforeEachHooks = [];
    const afterEachHooks = [];
    let planned = null;
    let actualSubtestsOrAsserts = 0;
    const ctxMock = createNodeMockTracker(localDisposers);
    const baseAssert = typeof require === 'function' ? (() => { try { return require('node:assert'); } catch { return null; } })() : null;
    const ctxAssert = {};
    if (baseAssert) {
      const uncopiedKeys = { AssertionError: 1, CallTracker: 1, strict: 1 };
      for (const k of Object.keys(baseAssert)) {
        if (uncopiedKeys[k]) continue;
        if (typeof baseAssert[k] === 'function') {
          ctxAssert[k] = function(...args) {
            actualSubtestsOrAsserts++;
            return baseAssert[k].apply(this, args);
          };
        } else {
          ctxAssert[k] = baseAssert[k];
        }
      }
    }
    if (!Object.prototype.hasOwnProperty.call(ctxAssert, 'snapshot')) {
      ctxAssert.snapshot = function snapshot(value) {
        actualSubtestsOrAsserts++;
        return value;
      };
    }
    if (!Object.prototype.hasOwnProperty.call(ctxAssert, 'fileSnapshot')) {
      ctxAssert.fileSnapshot = function fileSnapshot(value) {
        actualSubtestsOrAsserts++;
        return value;
      };
    }
    const ctx = {
      name: String(name),
      fullName,
      filePath: currentTestFilePath || (globalThis.process && Array.isArray(globalThis.process.argv) && globalThis.process.argv[1]) || undefined,
      signal: ac ? ac.signal : undefined,
      assert: ctxAssert,
      plan(count) {
        if (typeof count !== 'number' || !Number.isInteger(count) || count < 0) {
          throw Object.assign(new RangeError('The value of "count" is out of range.'), { code: 'ERR_OUT_OF_RANGE' });
        }
        planned = count;
      },
      skip() {},
      todo() {},
      diagnostic() {},
      before(fn) { if (typeof fn === 'function') fn(); },
      after(fn) { if (typeof fn === 'function') afterHooks.push(fn); },
      beforeEach(fn) { if (typeof fn === 'function') beforeEachHooks.push(fn); },
      afterEach(fn) { if (typeof fn === 'function') afterEachHooks.push(fn); },
      mock: ctxMock,
      async test(subName, subOptsOrFn, subMaybeFn) {
        const parsedSub = normalizeNodeTestArgs(subName, subOptsOrFn, subMaybeFn);
        subName = parsedSub.name;
        const subOpts = parsedSub.opts;
        const subFn = parsedSub.fn;
        actualSubtestsOrAsserts++;
        if (subOpts.skip || subOpts.todo || typeof subFn !== 'function') return;
        const subDisposers = [];
        const sub = buildNodeTestContext(String(subName), fullName, subDisposers);
        try {
          for (const h of beforeEachHooks) await h(sub.ctx);
          if (subFn.length >= 2) {
            await new Promise((resolve, reject) => {
              const done = err => err ? reject(err) : resolve();
              try {
                const r = subFn(sub.ctx, done);
                if (r && typeof r.then === 'function') r.then(() => done(), done);
              } catch (e) { done(e); }
            });
          } else {
            await subFn(sub.ctx);
          }
          await sub.finish();
        } finally {
          for (const h of afterEachHooks) { try { await h(sub.ctx); } catch {} }
          sub.cleanup();
        }
      },
    };
    const finish = async () => {
      while (afterHooks.length > 0) {
        const h = afterHooks.pop();
        await h(ctx);
      }
      if (planned !== null && actualSubtestsOrAsserts !== planned) {
        throw new Error(`test plan !== count (${planned} !== ${actualSubtestsOrAsserts})`);
      }
    };
    const cleanup = () => {
      try { ctxMock.restoreAll(); } catch {}
      if (ac) { try { ac.abort(); } catch {} }
    };
    return { ctx, finish, cleanup };
  }

  function normalizeNodeTestArgs(name, optsOrFn, maybeFn) {
    let opts = {};
    let fn;
    if (typeof name === 'function') {
      fn = name;
      name = fn.name || '<anonymous>';
    } else if (typeof name === 'object' && name !== null) {
      opts = name;
      fn = typeof optsOrFn === 'function' ? optsOrFn : maybeFn;
      name = (typeof fn === 'function' && fn.name) ? fn.name : '<anonymous>';
    } else {
      if (name === undefined) name = '<anonymous>';
      if (typeof optsOrFn === 'function') {
        fn = optsOrFn;
      } else {
        if (typeof optsOrFn === 'object' && optsOrFn !== null) opts = optsOrFn;
        fn = maybeFn;
      }
    }
    return { name: String(name), opts, fn };
  }

  function nodeTest(name, optsOrFn, maybeFn) {
    if (typeof process !== 'undefined' && process) process._homeNodeTestUsed = true;
    const parsed = normalizeNodeTestArgs(name, optsOrFn, maybeFn);
    name = parsed.name;
    const opts = parsed.opts;
    const fn = parsed.fn;
    if (opts.skip || opts.todo || typeof fn !== 'function') {
      test.skip(name, () => {});
      return undefined;
    }
    const parentFull = suiteNameStack.join(' > ');
    const runner = fn.length === 0 ? fn : async () => {
      const localDisposers = [];
      const built = buildNodeTestContext(name, parentFull, localDisposers);
      try {
        if (fn.length >= 2) {
          await new Promise((resolve, reject) => {
            const done = err => err ? reject(err) : resolve();
            try {
              const r = fn(built.ctx, done);
              if (r && typeof r.then === 'function') r.then(() => done(), done);
            } catch (e) { done(e); }
          });
        } else {
          await fn(built.ctx);
        }
        await built.finish();
      } finally {
        built.cleanup();
      }
    };
    if (opts.only) test.only(name, runner);
    else test(name, runner);
    return Promise.resolve();
  }
  const nodeDescribe = function nodeDescribe(name, optsOrFn, maybeFn) {
    if (typeof process !== 'undefined' && process) process._homeNodeTestUsed = true;
    const parsed = normalizeNodeTestArgs(name, optsOrFn, maybeFn);
    name = parsed.name;
    const opts = parsed.opts;
    const fn = parsed.fn;
    if (opts.skip || opts.todo || typeof fn !== 'function') {
      return describe.skip(String(name), () => {});
    }
    if (opts.only) return describe.only(String(name), fn);
    return describe(String(name), fn);
  };
  nodeDescribe.skip = (name, fn) => describe.skip(String(name), typeof fn === 'function' ? fn : () => {});
  nodeDescribe.only = (name, fn) => describe.only(String(name), typeof fn === 'function' ? fn : () => {});
  nodeDescribe.todo = (name) => describe.skip(String(name), () => {});

  nodeTest.skip = test.skip;
  nodeTest.only = test.only;
  nodeTest.todo = test.todo;
  nodeTest.describe = nodeDescribe;
  nodeTest.suite = nodeDescribe;
  nodeTest.it = nodeTest;
  nodeTest.before = beforeAll;
  nodeTest.after = afterAll;
  nodeTest.beforeEach = beforeEach;
  nodeTest.afterEach = afterEach;
  nodeTest.mock = createNodeMockTracker(nodeMockDisposers);
  nodeTest.run = function run() {
    const events = [];
    return {
      on() { return this; },
      once() { return this; },
      off() { return this; },
      pipe(dest) { return dest; },
      compose(tr) { return typeof tr === 'function' ? tr(this) : this; },
      async *[Symbol.asyncIterator]() { for (const e of events) yield e; },
    };
  };
  nodeTest.test = nodeTest;
  nodeTest.default = nodeTest;

  // Compile-time type assertion helper (runtime no-op chainable proxy)
  const expectTypeOfProxy = new Proxy(function expectTypeOf() { return expectTypeOfProxy; }, {
    get(_target, prop) {
      if (prop === 'then') return undefined;
      return expectTypeOfProxy;
    },
    apply() { return expectTypeOfProxy; },
  });
  function expectTypeOf() { return expectTypeOfProxy; }
  if (typeof globalThis.expectTypeOf !== 'function') globalThis.expectTypeOf = expectTypeOf;

  return {
    mock: wrappedMock,
    spyOn: wrappedSpyOn,
    jest: jestApi,
    vi: jestApi,
    describe,
    xdescribe,
    test,
    xtest,
    it,
    xit,
    expect,
    expectTypeOf,
    beforeAll,
    afterAll,
    beforeEach,
    afterEach,
    onTestFinished,
    setDefaultTimeout,
    setSystemTime: jestApi.setSystemTime,
    __nodeTest: nodeTest,
    __runAllTests: runAllTests,
  };
};
