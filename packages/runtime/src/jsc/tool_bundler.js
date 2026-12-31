// Real multi-file JS/TS/JSX bundler backing `Bun.build(...)` on Home's
// native zig-js runtime, using Home's real module resolver and TS/TSX emitter.
// https://bun.sh/docs/bundler
(function() {
  'use strict';
  const rawResolve = globalThis.__home_tool_resolve_module;
  const rawTranspile = globalThis.__home_tool_bundle_transpile;
  delete globalThis.__home_tool_resolve_module;
  delete globalThis.__home_tool_bundle_transpile;

  if (!globalThis.Bun || typeof rawResolve !== 'function' || typeof rawTranspile !== 'function') return;

  const fs = Home.require('node:fs');
  const path = Home.require('node:path');
  const crypto = Home.require('node:crypto');

  const NODE_BUILTINS = new Set([
    'assert', 'assert/strict', 'async_hooks', 'buffer', 'child_process', 'cluster',
    'console', 'constants', 'crypto', 'dgram', 'diagnostics_channel', 'dns',
    'dns/promises', 'domain', 'events', 'fs', 'fs/promises', 'http', 'http2',
    'https', 'inspector', 'inspector/promises', 'module', 'net', 'os', 'path',
    'path/posix', 'path/win32', 'perf_hooks', 'process', 'punycode', 'querystring',
    'readline', 'readline/promises', 'repl', 'stream', 'stream/consumers',
    'stream/promises', 'stream/web', 'string_decoder', 'sys', 'timers',
    'timers/promises', 'tls', 'trace_events', 'tty', 'url', 'util', 'util/types',
    'v8', 'vm', 'wasi', 'worker_threads', 'zlib',
  ]);

  const IDENT_RE = /^[A-Za-z_$][A-Za-z0-9_$]*$/;
  const RESERVED_WORDS = new Set([
    'break', 'case', 'catch', 'class', 'const', 'continue', 'debugger', 'default',
    'delete', 'do', 'else', 'enum', 'export', 'extends', 'false', 'finally', 'for',
    'function', 'if', 'import', 'in', 'instanceof', 'new', 'null', 'return', 'super',
    'switch', 'this', 'throw', 'true', 'try', 'typeof', 'var', 'void', 'while', 'with',
    'yield', 'let', 'static', 'implements', 'interface', 'package', 'private',
    'protected', 'public', 'await',
  ]);

  function unsupported(message) {
    const error = new Error(message);
    error.code = 'ERR_HOME_UNSUPPORTED';
    return error;
  }

  function makeBuildLog(level, message, position) {
    const log = new Error(message);
    log.name = 'BuildMessage';
    log.level = level;
    log.position = position || null;
    return log;
  }

  function isBuiltinSpecifier(spec) {
    if (typeof spec !== 'string') return false;
    if (spec === 'bun' || spec.startsWith('bun:') || spec.startsWith('node:')) return true;
    return NODE_BUILTINS.has(spec);
  }

  function isRelativeOrAbsolute(spec) {
    return spec === '.' || spec === '..' ||
      spec.startsWith('./') || spec.startsWith('../') ||
      spec.startsWith('/') || spec.startsWith('#');
  }

  function compileExternalMatcher(list) {
    const matchers = [];
    for (const pattern of list) {
      if (typeof pattern !== 'string' || pattern.length === 0) continue;
      if (pattern.includes('*')) {
        const escaped = pattern.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*');
        const re = new RegExp(`^${escaped}$`);
        matchers.push(s => re.test(s));
      } else {
        const prefix = pattern.endsWith('/') ? pattern : `${pattern}/`;
        matchers.push(s => s === pattern || s.startsWith(prefix));
      }
    }
    return matchers;
  }

  function inferLoader(filePath, customLoaders) {
    const ext = path.extname(filePath).toLowerCase();
    if (customLoaders && Object.prototype.hasOwnProperty.call(customLoaders, ext)) {
      return customLoaders[ext];
    }
    switch (ext) {
      case '.ts':
      case '.mts':
      case '.cts':
        return 'ts';
      case '.tsx':
        return 'tsx';
      case '.jsx':
        return 'jsx';
      case '.js':
      case '.mjs':
      case '.cjs':
        return 'js';
      case '.json':
        return 'json';
      case '.txt':
        return 'text';
      case '.html':
      case '.htm':
        return 'html';
      case '.css':
        return 'css';
      default:
        return 'js';
    }
  }

  function stripShebang(source) {
    if (source.startsWith('#!')) {
      const nl = source.indexOf('\n');
      if (nl === -1) return { shebang: source, body: '' };
      return { shebang: source.slice(0, nl + 1), body: source.slice(nl + 1) };
    }
    return { shebang: '', body: source };
  }

  // Scan JS/TS source skipping comments, strings, and template literal text,
  // returning statically determinable `require("...")` string literals.
  // Uses native `indexOf` jumps so large minified bundles do not burn VM step budget.
  function scanStaticRequires(source) {
    let nReq = source.indexOf('require');
    if (nReq === -1) return [];
    const out = [];
    const len = source.length;
    let i = 0;
    let nSq = -2;
    let nDq = -2;
    let nBt = -2;
    let nSl = -2;

    function isIdentChar(code) {
      return (code >= 65 && code <= 90) || (code >= 97 && code <= 122) ||
        (code >= 48 && code <= 57) || code === 95 || code === 36;
    }

    function skipQuoted(start, q) {
      let pos = start;
      while (pos < len) {
        const endQ = source.indexOf(q, pos);
        if (endQ === -1) return len;
        // Count preceding backslashes to distinguish escaped quotes.
        let bs = 0;
        let k = endQ - 1;
        while (k >= pos && source.charCodeAt(k) === 92) { bs++; k--; }
        if ((bs & 1) === 0) return endQ + 1;
        pos = endQ + 1;
      }
      return len;
    }

    function skipTemplate(start) {
      let pos = start;
      let depth = 0;
      while (pos < len) {
        const b = source.indexOf('`', pos);
        const d = source.indexOf('${', pos);
        const c = depth > 0 ? source.indexOf('}', pos) : -1;
        let hit = len;
        if (b !== -1 && b < hit) hit = b;
        if (d !== -1 && d < hit) hit = d;
        if (c !== -1 && c < hit) hit = c;
        if (hit === len) return len;
        let bs = 0;
        let k = hit - 1;
        while (k >= pos && source.charCodeAt(k) === 92) { bs++; k--; }
        if ((bs & 1) === 1) {
          pos = hit + 1;
          continue;
        }
        if (hit === b) {
          if (depth === 0) return hit + 1;
          pos = skipTemplate(hit + 1);
          continue;
        }
        if (hit === d) {
          depth++;
          pos = hit + 2;
          continue;
        }
        depth--;
        pos = hit + 1;
      }
      return len;
    }

    while (i < len) {
      if (nReq < i) {
        nReq = source.indexOf('require', i);
        if (nReq === -1) break;
      }
      if (nSq !== -1 && nSq < i) nSq = source.indexOf('\'', i);
      if (nDq !== -1 && nDq < i) nDq = source.indexOf('"', i);
      if (nBt !== -1 && nBt < i) nBt = source.indexOf('`', i);
      if (nSl !== -1 && nSl < i) nSl = source.indexOf('/', i);

      let next = nReq;
      if (nSq !== -1 && nSq < next) next = nSq;
      if (nDq !== -1 && nDq < next) next = nDq;
      if (nBt !== -1 && nBt < next) next = nBt;
      if (nSl !== -1 && nSl < next) next = nSl;

      i = next;
      if (i === nSq) {
        i = skipQuoted(i + 1, '\'');
        continue;
      }
      if (i === nDq) {
        i = skipQuoted(i + 1, '"');
        continue;
      }
      if (i === nBt) {
        i = skipTemplate(i + 1);
        continue;
      }
      if (i === nSl) {
        const c2 = i + 1 < len ? source.charCodeAt(i + 1) : 0;
        if (c2 === 47) {
          const nl = source.indexOf('\n', i + 2);
          i = nl === -1 ? len : nl + 1;
          continue;
        }
        if (c2 === 42) {
          const end = source.indexOf('*/', i + 2);
          i = end === -1 ? len : end + 2;
          continue;
        }
        i += 1;
        continue;
      }

      // i === nReq
      let p = i - 1;
      while (p >= 0) {
        const pc = source.charCodeAt(p);
        if (pc === 32 || pc === 9 || pc === 13 || pc === 10) { p--; continue; }
        break;
      }
      const prevDot = p >= 0 && source.charCodeAt(p) === 46;
      const beforeOk = i === 0 || !isIdentChar(source.charCodeAt(i - 1));
      const afterOk = i + 7 >= len || !isIdentChar(source.charCodeAt(i + 7));
      if (!prevDot && beforeOk && afterOk) {
        let j = i + 7;
        while (j < len) {
          const jc = source.charCodeAt(j);
          if (jc === 32 || jc === 9 || jc === 13 || jc === 10) { j++; continue; }
          break;
        }
        if (j < len && source.charCodeAt(j) === 40) {
          j++;
          while (j < len) {
            const jc = source.charCodeAt(j);
            if (jc === 32 || jc === 9 || jc === 13 || jc === 10) { j++; continue; }
            break;
          }
          const q = j < len ? source[j] : '';
          if (q === '\'' || q === '"') {
            j++;
            let spec = '';
            let ok = false;
            while (j < len) {
              const ch = source[j];
              if (ch === '\\' && j + 1 < len) {
                spec += source[j + 1];
                j += 2;
                continue;
              }
              if (ch === q) {
                j++;
                ok = true;
                break;
              }
              if (ch === '\n') break;
              spec += ch;
              j++;
            }
            if (ok) {
              while (j < len) {
                const jc = source.charCodeAt(j);
                if (jc === 32 || jc === 9 || jc === 13 || jc === 10) { j++; continue; }
                break;
              }
              if (j < len && source.charCodeAt(j) === 41) {
                if (spec.length > 0 && !out.includes(spec)) out.push(spec);
                i = j + 1;
                continue;
              }
            }
          }
        }
      }
      i += 7;
    }
    return out;
  }

  // Apply compile-time `define` substitutions outside strings, comments, and
  function isIdentStartCode(c) {
    return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c === 95 || c === 36;
  }

  function isIdentPartCode(c) {
    return isIdentStartCode(c) || (c >= 48 && c <= 57);
  }

  // template literal text (while still transforming `${...}` expressions).
  function applyDefines(source, defineEntries) {
    if (!defineEntries || defineEntries.length === 0) return source;
    const chunks = [];
    const len = source.length;
    let i = 0;
    let segStart = 0;
    let prevSig = '';
    const tplStack = [];
    function scanTemplateChunk() {
      while (i < len) {
        const c = source.charCodeAt(i);
        if (c === 92) { i += 2; continue; }
        if (c === 36 && i + 1 < len && source.charCodeAt(i + 1) === 123) {
          i += 2;
          tplStack.push(0);
          prevSig = '{';
          return;
        }
        if (c === 96) {
          i++;
          prevSig = '`';
          return;
        }
        i++;
      }
      prevSig = '`';
    }
    while (i < len) {
      const code = source.charCodeAt(i);
      const nextCode = i + 1 < len ? source.charCodeAt(i + 1) : 0;
      if (code === 47 && nextCode === 47) {
        i += 2;
        while (i < len && source.charCodeAt(i) !== 10) i++;
        continue;
      }
      if (code === 47 && nextCode === 42) {
        i += 2;
        while (i + 1 < len && !(source.charCodeAt(i) === 42 && source.charCodeAt(i + 1) === 47)) i++;
        i = Math.min(len, i + 2);
        continue;
      }
      if (code === 39 || code === 34) {
        const q = code;
        i++;
        while (i < len) {
          const sc = source.charCodeAt(i);
          if (sc === 92) { i += 2; continue; }
          if (sc === q) { i++; break; }
          i++;
        }
        prevSig = q === 39 ? '\'' : '"';
        continue;
      }
      if (code === 96) {
        i++;
        scanTemplateChunk();
        continue;
      }
      if (tplStack.length > 0) {
        if (code === 123) {
          tplStack[tplStack.length - 1]++;
          prevSig = '{';
          i++;
          continue;
        }
        if (code === 125) {
          if (tplStack[tplStack.length - 1] === 0) {
            tplStack.pop();
            i++;
            scanTemplateChunk();
            continue;
          }
          tplStack[tplStack.length - 1]--;
          prevSig = '}';
          i++;
          continue;
        }
      }
      if (prevSig !== '.' && isIdentStartCode(code)) {
        const start = i;
        i++;
        while (i < len) {
          const tc = source.charCodeAt(i);
          if (isIdentPartCode(tc) || tc === 46) i++;
          else break;
        }
        const token = source.slice(start, i);
        let replaced = null;
        for (let k = 0; k < defineEntries.length; k++) {
          if (token === defineEntries[k][0]) {
            replaced = defineEntries[k][1];
            break;
          }
        }
        if (replaced !== null) {
          if (start > segStart) chunks.push(source.slice(segStart, start));
          chunks.push(replaced);
          segStart = i;
        }
        prevSig = token[token.length - 1];
        continue;
      }
      if (code !== 32 && code !== 9 && code !== 13 && code !== 10) prevSig = source[i];
      i++;
    }
    if (chunks.length === 0) return source;
    if (segStart < len) chunks.push(source.slice(segStart, len));
    return chunks.join('');
  }

  const REGEX_PRECEDING_KEYWORDS = new Set([
    'return', 'case', 'throw', 'typeof', 'void', 'delete', 'in', 'of',
    'new', 'instanceof', 'await', 'yield', 'else', 'do',
  ]);

  function canAllowRegex(lastSig, lastWord) {
    if (!lastSig) return true;
    const c = lastSig.charCodeAt(0);
    if (isIdentPartCode(c)) return REGEX_PRECEDING_KEYWORDS.has(lastWord);
    return lastSig !== ')' && lastSig !== ']' && lastSig !== '\'' && lastSig !== '"' && lastSig !== '`';
  }

  // O(N) ASI-safe whitespace and comment stripper for `minify: true` / `minify.whitespace`.
  function minifyWhitespace(source) {
    const chunks = [];
    const len = source.length;
    let i = 0;
    let segStart = 0;
    let atLineStart = true;
    let lastSig = '';
    let lastWord = '';
    const tplStack = [];
    function flush(upTo) {
      if (upTo > segStart) chunks.push(source.slice(segStart, upTo));
    }
    function scanTemplateChunk() {
      while (i < len) {
        const c = source.charCodeAt(i);
        if (c === 92) { i += 2; continue; }
        if (c === 36 && i + 1 < len && source.charCodeAt(i + 1) === 123) {
          i += 2;
          tplStack.push(0);
          atLineStart = false;
          lastSig = '{';
          lastWord = '';
          return;
        }
        if (c === 96) {
          i++;
          atLineStart = false;
          lastSig = '`';
          lastWord = '';
          return;
        }
        i++;
      }
      atLineStart = false;
      lastSig = '`';
      lastWord = '';
    }
    while (i < len) {
      const code = source.charCodeAt(i);
      const nextCode = i + 1 < len ? source.charCodeAt(i + 1) : 0;
      if (atLineStart && (code === 32 || code === 9 || code === 13 || code === 10)) {
        flush(i);
        i++;
        segStart = i;
        continue;
      }
      if (code === 47 && nextCode === 47 && !(atLineStart && source.startsWith('//#', i))) {
        flush(i);
        i += 2;
        while (i < len && source.charCodeAt(i) !== 10) i++;
        segStart = i;
        continue;
      }
      if (code === 47 && nextCode === 42) {
        flush(i);
        i += 2;
        while (i + 1 < len && !(source.charCodeAt(i) === 42 && source.charCodeAt(i + 1) === 47)) i++;
        i = Math.min(len, i + 2);
        if (!atLineStart) chunks.push(' ');
        segStart = i;
        continue;
      }
      if (code === 47 && nextCode !== 47 && nextCode !== 42 && canAllowRegex(lastSig, lastWord)) {
        i++;
        let inClass = false;
        while (i < len && source.charCodeAt(i) !== 10) {
          const rc = source.charCodeAt(i);
          if (rc === 92) { i += 2; continue; }
          if (rc === 91) { inClass = true; i++; continue; }
          if (rc === 93) { inClass = false; i++; continue; }
          if (rc === 47 && !inClass) { i++; break; }
          i++;
        }
        while (i < len) {
          const fc = source.charCodeAt(i);
          if ((fc >= 65 && fc <= 90) || (fc >= 97 && fc <= 122)) i++;
          else break;
        }
        atLineStart = false;
        lastSig = '/';
        lastWord = '';
        continue;
      }
      if (code === 39 || code === 34) {
        const q = code;
        i++;
        while (i < len) {
          const sc = source.charCodeAt(i);
          if (sc === 92) { i += 2; continue; }
          if (sc === q) { i++; break; }
          i++;
        }
        atLineStart = false;
        lastSig = q === 39 ? '\'' : '"';
        lastWord = '';
        continue;
      }
      if (code === 96) {
        i++;
        scanTemplateChunk();
        continue;
      }
      if (tplStack.length > 0) {
        if (code === 123) {
          tplStack[tplStack.length - 1]++;
          atLineStart = false;
          lastSig = '{';
          lastWord = '';
          i++;
          continue;
        }
        if (code === 125) {
          if (tplStack[tplStack.length - 1] === 0) {
            tplStack.pop();
            i++;
            scanTemplateChunk();
            continue;
          }
          tplStack[tplStack.length - 1]--;
          atLineStart = false;
          lastSig = '}';
          lastWord = '';
          i++;
          continue;
        }
      }
      if (code === 10) {
        atLineStart = true;
        i++;
        continue;
      }
      if (code === 13) {
        flush(i);
        i++;
        segStart = i;
        continue;
      }
      if (isIdentStartCode(code)) {
        const start = i;
        i++;
        while (i < len && isIdentPartCode(source.charCodeAt(i))) i++;
        const word = source.slice(start, i);
        atLineStart = false;
        lastSig = word[word.length - 1];
        lastWord = word;
        continue;
      }
      atLineStart = false;
      if (code !== 32 && code !== 9) {
        lastSig = source[i];
        lastWord = '';
      }
      i++;
    }
    if (chunks.length === 0 && segStart === 0) return source;
    flush(len);
    return chunks.length === 1 ? chunks[0] : chunks.join('');
  }

  function commonParentDir(absPaths) {
    if (absPaths.length === 0) return process.cwd();
    if (absPaths.length === 1) return path.dirname(absPaths[0]);
    const parts = absPaths.map(p => path.dirname(p).split('/'));
    const minLen = Math.min(...parts.map(a => a.length));
    const shared = [];
    for (let i = 0; i < minLen; i++) {
      const seg = parts[0][i];
      if (parts.every(a => a[i] === seg)) shared.push(seg);
      else break;
    }
    return shared.length <= 1 ? '/' : shared.join('/');
  }

  function contentHash(text) {
    return crypto.createHash('sha256').update(text).digest('hex').slice(0, 8);
  }

  function formatNaming(template, vars) {
    let result = template
      .replace(/\[dir\]/g, vars.dir)
      .replace(/\[name\]/g, vars.name)
      .replace(/\[ext\]/g, vars.ext)
      .replace(/\[hash\]/g, vars.hash);
    result = result.replace(/\/+/g, '/').replace(/^\/+/, '');
    if (result.startsWith('./')) result = result.slice(2);
    return result;
  }

  function makeBuildArtifact(artifactPath, kind, loader, hash, contentStr, mimeType, sourcemapArtifact) {
    const bytes = Buffer.from(contentStr, 'utf8');
    const artifact = {
      path: artifactPath,
      kind,
      loader,
      hash,
      size: bytes.length,
      type: mimeType || 'text/javascript;charset=utf-8',
      sourcemap: sourcemapArtifact || null,
      async text() {
        return contentStr;
      },
      async arrayBuffer() {
        return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
      },
      async bytes() {
        return new Uint8Array(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength));
      },
      async blob() {
        if (typeof globalThis.Blob === 'function') {
          return new globalThis.Blob([bytes], { type: artifact.type });
        }
        return artifact;
      },
      stream() {
        if (typeof globalThis.ReadableStream === 'function') {
          return new globalThis.ReadableStream({
            start(controller) {
              controller.enqueue(new Uint8Array(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)));
              controller.close();
            },
          });
        }
        throw unsupported('ReadableStream is unavailable in this profile');
      },
    };
    return artifact;
  }

  function emitRuntimePrelude(format) {
    // Hoisted function declarations ensure `__importDefault` and `__importStar`
    // are callable even when the host lowers static `import * as __ext_N`
    // statements above the prelude.
    const lines = [
      'var __defProp = Object.defineProperty;',
      'var __hasOwn = Object.prototype.hasOwnProperty;',
      'function __importDefault(v) { return v && v.__esModule ? v : { default: v }; }',
      'function __importStar(v) {',
      '  if (v && v.__esModule) return v;',
      '  var ns = {};',
      '  if (v != null) {',
      '    var ks = Object.keys(Object(v));',
      '    for (var i = 0; i < ks.length; i++) {',
      '      var k = ks[i];',
      '      if (k === "default") continue;',
      '      (function(key) { Object.defineProperty(ns, key, { enumerable: true, get: function() { return v[key]; } }); })(k);',
      '    }',
      '  }',
      '  Object.defineProperty(ns, "default", { enumerable: true, value: v });',
      '  return ns;',
      '}',
    ];
    if (format === 'esm') {
      lines.push(
        'function __ext(ns) {',
        '  if (!ns || (typeof ns !== "object" && typeof ns !== "function")) return { __esModule: true, default: ns };',
        '  var out = {};',
        '  Object.defineProperty(out, "__esModule", { value: true });',
        '  var ks = Object.keys(ns);',
        '  for (var i = 0; i < ks.length; i++) {',
        '    (function(key) { Object.defineProperty(out, key, { enumerable: true, get: function() { return ns[key]; } }); })(ks[i]);',
        '  }',
        '  if (!Object.prototype.hasOwnProperty.call(out, "default")) Object.defineProperty(out, "default", { enumerable: true, value: ns });',
        '  return out;',
        '}',
        'function __extReq(ns) {',
        '  if (ns && (typeof ns === "object" || typeof ns === "function") && "default" in ns && ns.default !== undefined) return ns.default;',
        '  return ns;',
        '}',
      );
    }
    return lines.join('\n');
  }

  function emitModuleFactory(mod, format, extIdMap, isAsyncMod) {
    const metaName = mod.metaBinding || '__home_meta';
    const modName = mod.moduleBinding || 'module';
    const importName = mod.importBinding || '__home_imp';
    const dynName = mod.dynamicImportBinding || '__home_dyn';
    const evalDepsName = mod.evalDepsBinding || '__home_eval_deps';
    const hasHoist = mod.esModule && mod.evalDepsBinding && mod.code.includes(mod.evalDepsBinding) ? 1 : 0;
    const staticIds = `[${(mod.staticDepIds || []).join(',')}]`;

    // Map specifiers resolved from this module to bundled IDs or externals.
    const staticDepEntries = [];
    for (const [spec, dep] of mod.depMap.entries()) {
      if (dep.external) {
        if (format === 'esm') {
          const extVar = extIdMap.get(dep.specifier);
          staticDepEntries.push(`${JSON.stringify(spec)}:{e:${extVar}}`);
        } else {
          staticDepEntries.push(`${JSON.stringify(spec)}:{r:${JSON.stringify(dep.specifier)}}`);
        }
      } else {
        staticDepEntries.push(`${JSON.stringify(spec)}:{i:${dep.id}}`);
      }
    }

    const strict = mod.esModule ? '"use strict";\n' : '';
    const fnPrefix = isAsyncMod ? 'async function' : 'function';
    const depObj = `{${staticDepEntries.join(',')}}`;
    // Give bundled ESM modules their own inner arrow scope so top-level
    // `const require = createRequire(import.meta.url)` (or local `exports` /
    // `__filename` / `__dirname`) does not collide with the factory parameters.
    const body = mod.esModule
      ? `${strict}return (${isAsyncMod ? 'async ' : ''}() => {\n${mod.code}\n})();`
      : mod.code;

    return `${mod.id}:[${depObj},${mod.esModule ? 1 : 0},${isAsyncMod ? 1 : 0},${fnPrefix}(exports,require,${modName},__filename,__dirname,${metaName},${importName},${dynName},${evalDepsName}){\n${body}\n},${hasHoist},${staticIds}]`;
  }

  function emitLoaderFunctions(format, hasAsync, usesMeta) {
    const metaExpr = format === 'esm'
      ? (usesMeta ? '(typeof import.meta === "object" && import.meta ? import.meta : {})' : '{}')
      : format === 'cjs'
        ? '{ url: "file://" + __filename, path: __filename, filename: __filename, dir: __dirname, dirname: __dirname, env: typeof process !== "undefined" ? process.env : {}, main: typeof require !== "undefined" && require.main === module }'
        : '{ url: typeof location !== "undefined" ? location.href : "" }';
    const filenameExpr = format === 'cjs'
      ? '__filename'
      : '(__meta.filename || __meta.path || "")';
    const dirnameExpr = format === 'cjs'
      ? '__dirname'
      : '(__meta.dirname || __meta.dir || "")';
    const fallbackReq = format === 'cjs'
      ? 'return require(s);'
      : 'if (typeof require === "function") return require(s); throw new Error("Cannot dynamically require external module: " + s);';
    const fallbackDyn = format === 'cjs'
      ? 'return Promise.resolve().then(function() { return require(s); });'
      : 'return import(s);';
    const extStatic = format === 'esm' ? '__ext(d.e)' : 'require(d.r)';
    const extCjs = format === 'esm' ? '__extReq(d.e)' : 'require(d.r)';

    const lines = [
      `var __meta = ${metaExpr};`,
      'var __st = {};',
      'function __noop() {}',
      'function __makeReq(deps) {',
      '  return function __req(s) {',
      '    var d = deps[s];',
      `    if (d) { if ("i" in d) { var ex = __load(d.i); return (__m[d.i] && __m[d.i][1] && ex && typeof ex === "object" && __hasOwn.call(ex, "module.exports")) ? ex["module.exports"] : ex; } return ${extCjs}; }`,
      `    ${fallbackReq}`,
      '  };',
      '}',
      'function __makeImp(deps) {',
      '  return function __imp(s) {',
      '    var d = deps[s];',
      `    if (d) { if ("i" in d) return __load(d.i); return ${extStatic}; }`,
      `    ${fallbackReq}`,
      '  };',
      '}',
      'function __makeDyn(deps) {',
      '  return function __dyn(s) {',
      '    var d = deps[s];',
      '    if (d && "i" in d) {',
      hasAsync
        ? '      return __loadAsync(d.i).then(function(ex) { return __importStar(ex); });'
        : '      return Promise.resolve(__importStar(__load(d.i)));',
      '    }',
      `    ${fallbackDyn}`,
      '  };',
      '}',
      'function __callMod(rec, mod, evalDeps) {',
      `  return rec[3].call(rec[1] ? undefined : mod.exports, mod.exports, __makeReq(rec[0]), mod, ${filenameExpr}, ${dirnameExpr}, __meta, __makeImp(rec[0]), __makeDyn(rec[0]), evalDeps || __noop);`,
      '}',
      // Modules once seen to reach no cycle stay that way, so loading a long
      // import chain walks each edge once.
      'var __acyclic = {};',
      'function __hasCycle(rootId) {',
      '  var visiting = {};',
      '  function dfs(id) {',
      '    if (__st[id] === 2 || __st[id] === 3) return false;',
      '    var rec = __m[id];',
      '    if (!rec || rec[2]) return false;',
      '    if (visiting[id]) return true;',
      '    if (__acyclic[id]) return false;',
      '    visiting[id] = 1;',
      '    var sdeps = rec[5] || [];',
      '    for (var i = 0; i < sdeps.length; i++) { if (dfs(sdeps[i])) return true; }',
      '    delete visiting[id];',
      '    __acyclic[id] = 1;',
      '    return false;',
      '  }',
      '  return dfs(rootId);',
      '}',
      'function __loadCyclic(rootId) {',
      '  var postOrder = [], seen = {};',
      '  function collect(id) {',
      '    if (seen[id] || __st[id] === 2 || __st[id] === 3) return;',
      '    var rec = __m[id];',
      '    if (!rec || rec[2]) return;',
      '    seen[id] = 1;',
      '    var sdeps = rec[5] || [];',
      '    for (var i = 0; i < sdeps.length; i++) collect(sdeps[i]);',
      '    postOrder.push(id);',
      '  }',
      '  collect(rootId);',
      '  if (postOrder.length === 0) return __c[rootId].exports;',
      '  for (var i = 0; i < postOrder.length; i++) {',
      '    var pid = postOrder[i], prec = __m[pid];',
      '    if (prec[1] && !__hasOwn.call(__c, pid)) {',
      '      var pm = { exports: {} };',
      '      __defProp(pm.exports, "__esModule", { value: true });',
      '      __c[pid] = pm;',
      '      __st[pid] = 1;',
      '    }',
      '  }',
      '  var wirers = [], entered = [];',
      '  function evalSingle(mid) {',
      '    if (__st[mid] === 2 || __st[mid] === 3) return;',
      '    var mrec = __m[mid];',
      '    var m = __hasOwn.call(__c, mid) ? __c[mid] : { exports: {} };',
      '    if (mrec[1] && !__hasOwn.call(__c, mid)) __defProp(m.exports, "__esModule", { value: true });',
      '    __c[mid] = m;',
      '    __st[mid] = 2;',
      '    try {',
      '      __callMod(mrec, m, __noop);',
      '      __st[mid] = 3;',
      '    } catch (e) {',
      '      __st[mid] = 4;',
      '      if (!mrec[1]) delete __c[mid];',
      '      throw e;',
      '    }',
      '  }',
      '  function runStep(idx) {',
      '    var cur = idx;',
      '    while (cur >= 0 && !(__m[postOrder[cur]] && __m[postOrder[cur]][4])) cur--;',
      '    if (cur < 0) {',
      '      for (var pass = 0; pass < 8 && wirers.length > 0; pass++) {',
      '        var before = 0;',
      '        for (var a = 0; a < entered.length; a++) before += Object.keys(__c[entered[a]].exports).length;',
      '        for (var w = 0; w < wirers.length; w++) wirers[w]();',
      '        var after = 0;',
      '        for (var b = 0; b < entered.length; b++) after += Object.keys(__c[entered[b]].exports).length;',
      '        if (after === before) break;',
      '      }',
      '      for (var j = 0; j <= idx; j++) evalSingle(postOrder[j]);',
      '      return;',
      '    }',
      '    var mid = postOrder[cur], mrec = __m[mid];',
      '    var m = __hasOwn.call(__c, mid) ? __c[mid] : { exports: {} };',
      '    if (mrec[1] && !__hasOwn.call(__c, mid)) __defProp(m.exports, "__esModule", { value: true });',
      '    __c[mid] = m;',
      '    __st[mid] = 2;',
      '    entered.push(mid);',
      '    try {',
      '      __callMod(mrec, m, function(wire) {',
      '        if (typeof wire === "function") wirers.push(wire);',
      '        runStep(cur - 1);',
      '      });',
      '      __st[mid] = 3;',
      '    } catch (e) {',
      '      __st[mid] = 4;',
      '      if (!mrec[1]) delete __c[mid];',
      '      throw e;',
      '    }',
      '    for (var j = cur + 1; j <= idx; j++) evalSingle(postOrder[j]);',
      '  }',
      '  try {',
      '    runStep(postOrder.length - 1);',
      '  } catch (err) {',
      '    for (var k = 0; k < postOrder.length; k++) {',
      '      var cid = postOrder[k];',
      '      if (__st[cid] === 1) { delete __st[cid]; delete __c[cid]; }',
      '    }',
      '    throw err;',
      '  }',
      '  return __c[rootId].exports;',
      '}',
      'function __load(id) {',
      '  if (__st[id] === 1 || __st[id] === 2 || __st[id] === 3) return __c[id].exports;',
      '  if (__hasOwn.call(__c, id) && __st[id] !== 4) return __c[id].exports;',
      '  var rec = __m[id];',
      '  if (!rec) throw new Error("Missing bundled module #" + id);',
      '  if (rec[1] && __hasCycle(id)) return __loadCyclic(id);',
      '  var mod = { exports: {} };',
      '  if (rec[1]) __defProp(mod.exports, "__esModule", { value: true });',
      '  __c[id] = mod;',
      '  __st[id] = 2;',
      '  try {',
      '    if (rec[4]) {',
      '      __callMod(rec, mod, function() {',
      '        var sdeps = rec[5] || [];',
      '        for (var i = 0; i < sdeps.length; i++) __load(sdeps[i]);',
      '      });',
      '    } else {',
      '      __callMod(rec, mod, __noop);',
      '    }',
      '    __st[id] = 3;',
      '  } catch (e) {',
      '    __st[id] = 4;',
      '    if (!rec[1]) delete __c[id];',
      '    throw e;',
      '  }',
      '  return mod.exports;',
      '}',
    ];
    if (hasAsync) {
      lines.push(
        'var __p = {};',
        'async function __loadAsync(id) {',
        '  if (__hasOwn.call(__p, id)) return __p[id];',
        '  if (__st[id] === 2 || __st[id] === 3) return __c[id].exports;',
        '  if (__hasOwn.call(__c, id) && __st[id] !== 4) return __c[id].exports;',
        '  var rec = __m[id];',
        '  if (!rec) throw new Error("Missing bundled module #" + id);',
        '  var deps = rec[0];',
        '  var depKeys = Object.keys(deps);',
        '  for (var k = 0; k < depKeys.length; k++) {',
        '    var dep = deps[depKeys[k]];',
        '    if ("i" in dep && __m[dep.i] && __m[dep.i][2]) await __loadAsync(dep.i);',
        '  }',
        '  var mod = { exports: {} };',
        '  if (rec[1]) __defProp(mod.exports, "__esModule", { value: true });',
        '  __c[id] = mod;',
        '  __st[id] = 2;',
        '  var p = Promise.resolve(__callMod(rec, mod, __noop)).then(function() { __st[id] = 3; return mod.exports; }, function(e) { __st[id] = 4; if (!rec[1]) delete __c[id]; throw e; });',
        '  __p[id] = p;',
        '  return p;',
        '}',
      );
    }
    return lines.join('\n');
  }

  function makeSourcemapJson(outBasename, sources) {
    return JSON.stringify({
      version: 3,
      file: outBasename,
      sources,
      names: [],
      mappings: '',
    });
  }

  async function bunBuild(options) {
    if (options === null || typeof options !== 'object' || Array.isArray(options)) {
      throw new TypeError('Bun.build requires an options object');
    }
    if (options.compile) {
      throw unsupported('Bun.build({ compile }) standalone executable compilation is not implemented; use `home build --compile`');
    }
    if (!Array.isArray(options.entrypoints) || options.entrypoints.length === 0) {
      throw new TypeError('Bun.build requires a non-empty entrypoints array');
    }

    const cwd = process.cwd();
    const target = options.target || 'browser';
    if (target !== 'browser' && target !== 'bun' && target !== 'node') {
      throw new TypeError(`Invalid Bun.build target: ${String(target)}`);
    }
    const format = options.format || 'esm';
    if (format !== 'esm' && format !== 'cjs' && format !== 'iife') {
      throw new TypeError(`Invalid Bun.build format: ${String(format)}`);
    }
    const packagesMode = options.packages || 'bundle';
    if (packagesMode !== 'bundle' && packagesMode !== 'external') {
      throw new TypeError(`Invalid Bun.build packages option: ${String(packagesMode)}`);
    }
    const shouldThrow = options.throw !== false;
    const splitting = !!options.splitting && format === 'esm' && options.entrypoints.length > 1;
    const minifyOpt = options.minify;
    const doMinify = minifyOpt === true || (minifyOpt && typeof minifyOpt === 'object' && !!minifyOpt.whitespace);
    const sourcemapOpt = options.sourcemap === true ? 'linked' : (options.sourcemap || 'none');
    const outdir = options.outdir ? path.resolve(cwd, String(options.outdir)) : null;
    const rawEntrypoints = options.entrypoints.map(ep => String(ep));
    const externalList = Array.isArray(options.external) ? options.external : [];
    const externalMatchers = compileExternalMatcher(externalList);
    const customLoaders = options.loader && typeof options.loader === 'object' ? options.loader : null;
    const defineEntries = options.define && typeof options.define === 'object'
      ? Object.entries(options.define).sort((a, b) => b[0].length - a[0].length)
      : [];
    const banner = typeof options.banner === 'string' && options.banner.length > 0 ? options.banner : '';
    const footer = typeof options.footer === 'string' && options.footer.length > 0 ? options.footer : '';

    const namingOpt = options.naming;
    const entryNaming = typeof namingOpt === 'string'
      ? namingOpt
      : (namingOpt && typeof namingOpt.entry === 'string' ? namingOpt.entry : '[dir]/[name].[ext]');
    const chunkNaming = namingOpt && typeof namingOpt === 'object' && typeof namingOpt.chunk === 'string'
      ? namingOpt.chunk
      : '[name]-[hash].[ext]';

    const targetConditions = target === 'bun'
      ? ['bun', 'node', 'import', 'default']
      : target === 'node'
        ? ['node', 'import', 'default']
        : ['browser', 'module', 'import', 'default'];
    const customConditions = Array.isArray(options.conditions) ? options.conditions.map(String) : [];
    const allConditions = Array.from(new Set([...customConditions, ...targetConditions]));
    const conditionsJson = JSON.stringify(allConditions);

    const logs = [];
    const onStartCbs = [];
    const onResolveCbs = [];
    const onLoadCbs = [];
    const onEndCbs = [];
    const onDisposeCbs = [];

    const buildConfig = Object.assign({}, options, {
      entrypoints: options.entrypoints.slice(),
      outdir: options.outdir,
      root: options.root,
      target,
      format,
      splitting: !!options.splitting,
      minify: options.minify,
      sourcemap: options.sourcemap,
      external: externalList.slice(),
      plugins: Array.isArray(options.plugins) ? options.plugins.slice() : [],
    });

    function nativeResolvePath(specifier, importer, isImport) {
      const res = rawResolve(specifier, importer || '', true, !!isImport, conditionsJson);
      if (!res || res.error || typeof res.path !== 'string') return null;
      return res.path;
    }

    const pluginBuilder = {
      config: buildConfig,
      initialOptions: buildConfig,
      onStart(cb) {
        if (typeof cb === 'function') onStartCbs.push(cb);
      },
      onResolve(opts, cb) {
        if (opts && opts.filter instanceof RegExp && typeof cb === 'function') {
          onResolveCbs.push({ filter: opts.filter, namespace: opts.namespace || null, cb });
        }
      },
      onLoad(opts, cb) {
        if (opts && opts.filter instanceof RegExp && typeof cb === 'function') {
          onLoadCbs.push({ filter: opts.filter, namespace: opts.namespace || 'file', cb });
        }
      },
      onEnd(cb) {
        if (typeof cb === 'function') onEndCbs.push(cb);
      },
      onDispose(cb) {
        if (typeof cb === 'function') onDisposeCbs.push(cb);
      },
      resolve(specifier, opts) {
        const importer = opts && opts.importer ? String(opts.importer) : '';
        const resolved = nativeResolvePath(String(specifier), importer, true);
        if (!resolved) throw new Error(`Cannot resolve ${specifier} from ${importer}`);
        return resolved;
      },
    };

    function failBuild() {
      const output = { success: false, outputs: [], logs };
      if (shouldThrow) {
        const msg = logs.length > 0 ? logs[0].message : 'Bun.build failed';
        const agg = typeof globalThis.AggregateError === 'function'
          ? new globalThis.AggregateError(logs, msg)
          : new Error(msg);
        agg.errors = logs;
        agg.logs = logs;
        throw agg;
      }
      return output;
    }

    // 1. Run plugin setup() hooks (supports async plugins such as bun-plugin-dtsx)
    try {
      const plugins = Array.isArray(options.plugins) ? options.plugins : [];
      for (const plugin of plugins) {
        if (plugin && typeof plugin.setup === 'function') {
          await plugin.setup(pluginBuilder);
        }
      }
      for (const cb of onStartCbs) {
        await cb();
      }
    } catch (err) {
      logs.push(makeBuildLog('error', err && err.message ? err.message : String(err)));
      return failBuild();
    }

    function isExternal(specifier) {
      for (let i = 0; i < externalMatchers.length; i++) {
        if (externalMatchers[i](specifier)) return true;
      }
      if (packagesMode === 'external' && !isRelativeOrAbsolute(specifier)) return true;
      if ((target === 'bun' || target === 'node') && isBuiltinSpecifier(specifier)) return true;
      return false;
    }

    async function resolveDependency(specifier, importer, importerNamespace, kind) {
      for (let i = 0; i < onResolveCbs.length; i++) {
        const hook = onResolveCbs[i];
        if (hook.namespace && hook.namespace !== importerNamespace) continue;
        if (!hook.filter.test(specifier)) continue;
        const res = await hook.cb({
          path: specifier,
          importer,
          namespace: importerNamespace,
          resolveDir: importer ? path.dirname(importer) : cwd,
          kind,
        });
        if (res && typeof res === 'object') {
          if (res.external) return { external: true, specifier: res.path || specifier };
          if (typeof res.path === 'string') {
            return { external: false, path: res.path, namespace: res.namespace || 'file' };
          }
        }
      }
      if (isExternal(specifier)) {
        return { external: true, specifier };
      }
      if (target === 'browser' && isBuiltinSpecifier(specifier)) {
        return { external: false, path: specifier, namespace: 'home-browser-builtin' };
      }
      const resolved = nativeResolvePath(specifier, importer, kind !== 'require-call');
      if (!resolved) {
        // Optional dynamic/CJS require in try/catch: leave external if require-call
        if (kind === 'require-call') {
          return { external: true, specifier };
        }
        return { error: `Cannot resolve "${specifier}" from "${importer}"` };
      }
      if (resolved.endsWith('.node')) {
        return { external: true, specifier };
      }
      return { external: false, path: resolved, namespace: 'file' };
    }

    const modulesByKey = new Map();
    const modulesById = [];
    const entryModIds = [];
    const entryShebangs = [];
    const entryLoaders = [];

    async function loadModule(modPath, namespace) {
      const key = `${namespace}\0${modPath}`;
      if (modulesByKey.has(key)) return modulesByKey.get(key);

      const mod = {
        id: modulesById.length,
        key,
        path: modPath,
        namespace,
        loader: 'js',
        code: '',
        esModule: false,
        topLevelAwait: false,
        usesMeta: false,
        metaBinding: null,
        moduleBinding: null,
        importBinding: null,
        dynamicImportBinding: null,
        exportNames: [],
        starExports: [],
        depMap: new Map(),
        shebang: '',
      };
      modulesByKey.set(key, mod);
      modulesById.push(mod);

      let loaded = null;
      for (let i = 0; i < onLoadCbs.length; i++) {
        const hook = onLoadCbs[i];
        if (hook.namespace && hook.namespace !== namespace) continue;
        if (!hook.filter.test(modPath)) continue;
        const res = await hook.cb({ path: modPath, namespace });
        if (res && typeof res === 'object') {
          loaded = res;
          break;
        }
      }

      let rawSource = null;
      let loader = null;
      if (loaded) {
        loader = loaded.loader || inferLoader(modPath, customLoaders);
        if (loader === 'object' && loaded.exports !== undefined) {
          mod.loader = 'object';
          mod.esModule = false;
          mod.code = `module.exports = ${JSON.stringify(loaded.exports)};`;
          return mod;
        }
        if (typeof loaded.contents === 'string') {
          rawSource = loaded.contents;
        } else if (loaded.contents instanceof Uint8Array || loaded.contents instanceof ArrayBuffer) {
          rawSource = Buffer.from(loaded.contents).toString('utf8');
        } else {
          rawSource = String(loaded.contents ?? '');
        }
      } else if (namespace === 'home-browser-builtin') {
        mod.loader = 'js';
        mod.esModule = false;
        mod.code = 'module.exports = {};';
        return mod;
      } else {
        if (namespace !== 'file') {
          logs.push(makeBuildLog('error', `No onLoad plugin handled virtual module "${namespace}:${modPath}"`));
          return null;
        }
        if (!fs.existsSync(modPath)) {
          logs.push(makeBuildLog('error', `Entrypoint or module not found: ${modPath}`));
          return null;
        }
        rawSource = fs.readFileSync(modPath, 'utf8');
        loader = inferLoader(modPath, customLoaders);
      }

      mod.loader = loader;
      if (loader === 'json') {
        try {
          const parsed = JSON.parse(rawSource);
          mod.esModule = false;
          mod.code = `module.exports = ${JSON.stringify(parsed)};`;
        } catch (err) {
          logs.push(makeBuildLog('error', `Invalid JSON in ${modPath}: ${err.message}`));
          return null;
        }
        return mod;
      }
      if (loader === 'text') {
        mod.esModule = false;
        mod.code = `module.exports = ${JSON.stringify(rawSource)};`;
        return mod;
      }
      if (loader === 'html') {
        mod.esModule = false;
        mod.htmlContent = rawSource;
        mod.code = `module.exports = ${JSON.stringify(rawSource)};`;
        return mod;
      }
      if (loader === 'css') {
        logs.push(makeBuildLog('error', `Bun.build CSS bundling is not implemented: ${modPath}`));
        return null;
      }

      const stripped = stripShebang(rawSource);
      mod.shebang = stripped.shebang;
      const definedSource = applyDefines(stripped.body, defineEntries);
      const isTsx = loader === 'tsx' || loader === 'jsx';
      const virtualPath = namespace === 'file' ? modPath : `${modPath}.${loader === 'ts' || loader === 'tsx' || loader === 'jsx' ? loader : 'js'}`;

      const transpiled = rawTranspile(definedSource, virtualPath, isTsx);
      if (!transpiled || transpiled.error) {
        logs.push(makeBuildLog('error', (transpiled && transpiled.error) || `Failed to transpile ${modPath}`));
        return null;
      }

      mod.code = transpiled.source;
      mod.esModule = !!transpiled.esModule;
      mod.topLevelAwait = !!transpiled.topLevelAwait;
      mod.metaBinding = transpiled.metaBinding || null;
      mod.usesMeta = Boolean(mod.metaBinding && mod.code.includes(mod.metaBinding));
      mod.moduleBinding = transpiled.moduleBinding || null;
      mod.importBinding = transpiled.importBinding || null;
      mod.dynamicImportBinding = transpiled.dynamicImportBinding || null;
      mod.evalDepsBinding = transpiled.evalDepsBinding || null;
      mod.staticDepIds = [];
      mod.exportNames = JSON.parse(transpiled.exportNames || '[]');
      mod.starExports = JSON.parse(transpiled.starExports || '[]');

      const staticImports = JSON.parse(transpiled.staticImports || '[]');
      const reqImports = scanStaticRequires(mod.code);

      for (const spec of staticImports) {
        if (mod.depMap.has(spec)) continue;
        const resolved = await resolveDependency(spec, modPath, namespace, 'import-statement');
        if (resolved.error) {
          logs.push(makeBuildLog('error', resolved.error));
          return null;
        }
        if (resolved.external) {
          mod.depMap.set(spec, { external: true, specifier: resolved.specifier });
        } else {
          const child = await loadModule(resolved.path, resolved.namespace);
          if (!child) return null;
          mod.depMap.set(spec, { external: false, id: child.id });
          mod.staticDepIds.push(child.id);
        }
      }

      for (const spec of reqImports) {
        if (mod.depMap.has(spec)) continue;
        const resolved = await resolveDependency(spec, modPath, namespace, 'require-call');
        if (resolved.error) {
          logs.push(makeBuildLog('error', resolved.error));
          return null;
        }
        if (resolved.external) {
          mod.depMap.set(spec, { external: true, specifier: resolved.specifier });
        } else {
          const child = await loadModule(resolved.path, resolved.namespace);
          if (!child) return null;
          mod.depMap.set(spec, { external: false, id: child.id });
        }
      }

      return mod;
    }

    // 2. Resolve and build module graphs for all entrypoints (supporting virtual onResolve entrypoints)
    const resolvedEntries = [];
    for (let e = 0; e < rawEntrypoints.length; e++) {
      const rawEp = rawEntrypoints[e];
      let entry = null;
      for (let i = 0; i < onResolveCbs.length; i++) {
        const hook = onResolveCbs[i];
        if (hook.namespace && hook.namespace !== 'file') continue;
        if (!hook.filter.test(rawEp)) continue;
        const res = await hook.cb({
          path: rawEp,
          importer: '',
          namespace: 'file',
          resolveDir: cwd,
          kind: 'entry-point',
        });
        if (res && typeof res === 'object' && typeof res.path === 'string') {
          const ns = res.namespace || 'file';
          entry = { path: ns === 'file' ? path.resolve(cwd, res.path) : res.path, namespace: ns, virtual: ns !== 'file' };
          break;
        }
      }
      if (!entry) {
        entry = { path: path.resolve(cwd, rawEp), namespace: 'file', virtual: false };
      }
      resolvedEntries.push(entry);
      const mod = await loadModule(entry.path, entry.namespace);
      if (!mod) return failBuild();
      entryModIds.push(mod.id);
      entryShebangs.push(mod.shebang);
      entryLoaders.push(mod.loader);
    }
    const fileEntryPaths = resolvedEntries.filter(r => !r.virtual).map(r => r.path);
    const rootDir = options.root
      ? path.resolve(cwd, String(options.root))
      : commonParentDir(fileEntryPaths.length > 0 ? fileEntryPaths : [cwd]);

    // Propagate topLevelAwait across static dependency edges
    let asyncChanged = true;
    while (asyncChanged) {
      asyncChanged = false;
      for (const mod of modulesById) {
        if (mod.topLevelAwait) continue;
        for (const dep of mod.depMap.values()) {
          if (!dep.external && modulesById[dep.id].topLevelAwait) {
            mod.topLevelAwait = true;
            asyncChanged = true;
            break;
          }
        }
      }
    }

    function collectReachable(rootId) {
      const order = [];
      const seen = new Set();
      function visit(id) {
        if (seen.has(id)) return;
        seen.add(id);
        const mod = modulesById[id];
        for (const dep of mod.depMap.values()) {
          if (!dep.external) visit(dep.id);
        }
        order.push(id);
      }
      visit(rootId);
      return order;
    }

    function collectEntryExports(entryId) {
      const names = [];
      const seenNames = new Set();
      const visitedStars = new Set();
      function addName(n) {
        if (!n || seenNames.has(n)) return;
        seenNames.add(n);
        names.push(n);
      }
      function visit(id, isRoot) {
        const mod = modulesById[id];
        for (const n of mod.exportNames) {
          if (!isRoot && n === 'default') continue;
          addName(n);
        }
        for (const starSpec of mod.starExports) {
          const dep = mod.depMap.get(starSpec);
          if (!dep || dep.external) continue;
          if (visitedStars.has(dep.id)) continue;
          visitedStars.add(dep.id);
          visit(dep.id, false);
        }
      }
      visit(entryId, true);
      return names;
    }

    function collectExternals(modIds) {
      const externals = [];
      const extMap = new Map();
      for (const id of modIds) {
        const mod = modulesById[id];
        for (const dep of mod.depMap.values()) {
          if (dep.external && !extMap.has(dep.specifier)) {
            const varName = `__ext_${externals.length}`;
            extMap.set(dep.specifier, varName);
            externals.push({ specifier: dep.specifier, varName });
          }
        }
      }
      return { externals, extMap };
    }

    function emitEsmExports(entryMod, exportNames) {
      const lines = [];
      let idx = 0;
      let hasDefault = false;
      const specifiers = [];
      for (const name of exportNames) {
        if (name === 'default') {
          hasDefault = true;
          continue;
        }
        const local = `__exp_${idx++}`;
        lines.push(`var ${local} = __entry[${JSON.stringify(name)}];`);
        if (IDENT_RE.test(name) && !RESERVED_WORDS.has(name)) {
          specifiers.push(`${local} as ${name}`);
        } else {
          specifiers.push(`${local} as ${JSON.stringify(name)}`);
        }
      }
      if (specifiers.length > 0) {
        lines.push(`export { ${specifiers.join(', ')} };`);
      }
      if (hasDefault) {
        lines.push('export default __entry.default;');
      } else if (!entryMod.esModule && exportNames.length === 0) {
        lines.push('export default __entry;');
      }
      return lines.join('\n');
    }

    // 3. Determine splitting (shared chunk when splitting:true and modules are shared)
    const reachByEntry = entryModIds.map(id => collectReachable(id));
    const sharedSet = new Set();
    if (splitting) {
      const counts = new Map();
      for (const ids of reachByEntry) {
        for (const id of ids) {
          counts.set(id, (counts.get(id) || 0) + 1);
        }
      }
      const entryIdSet = new Set(entryModIds);
      for (const [id, count] of counts.entries()) {
        if (count >= 2 && !entryIdSet.has(id)) sharedSet.add(id);
      }
    }

    const outputs = [];
    const writtenFiles = [];
    let sharedChunkInfo = null;

    if (sharedSet.size > 0) {
      const sharedIds = Array.from(sharedSet).sort((a, b) => a - b);
      const hasAsyncShared = modulesById.some(m => m.topLevelAwait);
      const usesMetaShared = modulesById.some(m => m.usesMeta);
      const { externals, extMap } = collectExternals(sharedIds);
      const parts = [];
      for (const ext of externals) {
        parts.push(`import * as ${ext.varName} from ${JSON.stringify(ext.specifier)};`);
      }
      parts.push(emitRuntimePrelude('esm'));
      parts.push('var __c = {};');
      parts.push('var __m = {');
      parts.push(sharedIds.map(id => emitModuleFactory(modulesById[id], 'esm', extMap, modulesById[id].topLevelAwait)).join(',\n'));
      parts.push('};');
      parts.push(emitLoaderFunctions('esm', hasAsyncShared, usesMetaShared));
      parts.push('function __reg(mods) { var ks = Object.keys(mods); for (var i = 0; i < ks.length; i++) __m[ks[i]] = mods[ks[i]]; }');
      parts.push(hasAsyncShared
        ? 'export { __m, __c, __load, __loadAsync, __reg, __importDefault, __importStar, __ext, __extReq };'
        : 'export { __m, __c, __load, __reg, __importDefault, __importStar, __ext, __extReq };');
      let chunkCode = parts.join('\n') + '\n';
      if (doMinify) chunkCode = minifyWhitespace(chunkCode);
      const hash = contentHash(chunkCode);
      const relChunk = formatNaming(chunkNaming, { dir: '', name: 'chunk', ext: 'js', hash });
      const chunkPath = outdir ? path.resolve(outdir, relChunk) : `./${relChunk}`;
      sharedChunkInfo = { relPath: relChunk, absPath: chunkPath, hasAsync: hasAsyncShared };
      if (outdir) {
        fs.mkdirSync(path.dirname(chunkPath), { recursive: true });
        fs.writeFileSync(chunkPath, chunkCode, 'utf8');
        writtenFiles.push(chunkPath);
      }
      outputs.push(makeBuildArtifact(chunkPath, 'chunk', 'js', hash, chunkCode, 'text/javascript;charset=utf-8', null));
    }

    // 4. Emit each entrypoint bundle
    for (let e = 0; e < resolvedEntries.length; e++) {
      const entry = resolvedEntries[e];
      const ep = entry.path;
      const entryId = entryModIds[e];
      const entryMod = modulesById[entryId];
      const allIds = reachByEntry[e];
      const localIds = sharedChunkInfo ? allIds.filter(id => !sharedSet.has(id)) : allIds;
      const hasAsync = allIds.some(id => modulesById[id].topLevelAwait);
      const usesMeta = allIds.some(id => modulesById[id].usesMeta);
      const { externals, extMap } = collectExternals(localIds);

      const relFromRoot = entry.virtual ? ep.replace(/^\/+/, '') : path.relative(rootDir, ep);
      const parsedRel = path.parse(relFromRoot);
      const relDir = parsedRel.dir === '.' ? '' : parsedRel.dir;

      if (entryMod.loader === 'html') {
        const html = typeof entryMod.htmlContent === 'string' ? entryMod.htmlContent : '';
        const hash = contentHash(html);
        const relOut = formatNaming(entryNaming, { dir: relDir, name: parsedRel.name, ext: 'html', hash });
        const outPath = outdir ? path.resolve(outdir, relOut) : `./${relOut}`;
        if (outdir) {
          fs.mkdirSync(path.dirname(outPath), { recursive: true });
          fs.writeFileSync(outPath, html, 'utf8');
          writtenFiles.push(outPath);
        }
        outputs.push(makeBuildArtifact(outPath, 'entry-point', 'html', hash, html, 'text/html;charset=utf-8', null));
        continue;
      }

      const defaultExt = 'js';

      const parts = [];
      if (entryShebangs[e]) parts.push(entryShebangs[e].replace(/\n$/, ''));
      if (banner) parts.push(banner);

      if (format === 'esm') {
        if (sharedChunkInfo) {
          const entryPrelimRel = formatNaming(entryNaming, { dir: relDir, name: parsedRel.name, ext: defaultExt, hash: '00000000' });
          const entryPrelimAbs = outdir ? path.resolve(outdir, entryPrelimRel) : path.resolve(cwd, entryPrelimRel);
          let relToChunk = path.relative(path.dirname(entryPrelimAbs), sharedChunkInfo.absPath).replace(/\\/g, '/');
          if (!relToChunk.startsWith('.')) relToChunk = `./${relToChunk}`;
          parts.push(sharedChunkInfo.hasAsync
            ? `import { __load, __loadAsync, __reg, __importDefault, __importStar, __ext, __extReq } from ${JSON.stringify(relToChunk)};`
            : `import { __load, __reg, __importDefault, __importStar, __ext, __extReq } from ${JSON.stringify(relToChunk)};`);
        }
        for (const ext of externals) {
          parts.push(`import * as ${ext.varName} from ${JSON.stringify(ext.specifier)};`);
        }
        if (sharedChunkInfo) {
          parts.push('__reg({');
          parts.push(localIds.map(id => emitModuleFactory(modulesById[id], 'esm', extMap, modulesById[id].topLevelAwait)).join(',\n'));
          parts.push('});');
        } else {
          parts.push(emitRuntimePrelude('esm'));
          parts.push('var __c = {};');
          parts.push('var __m = {');
          parts.push(localIds.map(id => emitModuleFactory(modulesById[id], 'esm', extMap, modulesById[id].topLevelAwait)).join(',\n'));
          parts.push('};');
          parts.push(emitLoaderFunctions('esm', hasAsync, usesMeta));
        }
        parts.push(hasAsync ? `var __entry = await __loadAsync(${entryId});` : `var __entry = __load(${entryId});`);
        const exportNames = collectEntryExports(entryId);
        const exportBlock = emitEsmExports(entryMod, exportNames);
        if (exportBlock) parts.push(exportBlock);
      } else if (format === 'cjs') {
        parts.push('"use strict";');
        parts.push(emitRuntimePrelude('cjs'));
        parts.push('var __c = {};');
        parts.push('var __m = {');
        parts.push(localIds.map(id => emitModuleFactory(modulesById[id], 'cjs', extMap, modulesById[id].topLevelAwait)).join(',\n'));
        parts.push('};');
        parts.push(emitLoaderFunctions('cjs', hasAsync));
        // Nothing outside can wait for top-level await in this format, but the
        // program itself runs, as one made by `home build --compile` must.
        parts.push(`module.exports = ${hasAsync ? '__loadAsync' : '__load'}(${entryId});`);
      } else {
        // iife
        parts.push('(function() {');
        parts.push('"use strict";');
        parts.push(emitRuntimePrelude('iife'));
        parts.push('var __c = {};');
        parts.push('var __m = {');
        parts.push(localIds.map(id => emitModuleFactory(modulesById[id], 'iife', extMap, modulesById[id].topLevelAwait)).join(',\n'));
        parts.push('};');
        parts.push(emitLoaderFunctions('iife', hasAsync));
        parts.push(`${hasAsync ? '__loadAsync' : '__load'}(${entryId});`);
        parts.push('})();');
      }

      if (footer) parts.push(footer);
      let code = parts.join('\n') + '\n';
      if (doMinify) {
        if (entryShebangs[e]) {
          const split = stripShebang(code);
          code = split.shebang + minifyWhitespace(split.body);
        } else {
          code = minifyWhitespace(code);
        }
      }

      const hash = contentHash(code);
      const relOut = formatNaming(entryNaming, { dir: relDir, name: parsedRel.name, ext: defaultExt, hash });
      const outPath = outdir ? path.resolve(outdir, relOut) : `./${relOut}`;
      const outBase = path.basename(outPath);

      let sourcemapArtifact = null;
      if (sourcemapOpt && sourcemapOpt !== 'none') {
        const sources = allIds.map(id => path.relative(path.dirname(outPath), modulesById[id].path));
        const mapJson = makeSourcemapJson(outBase, sources);
        if (sourcemapOpt === 'inline') {
          const b64 = Buffer.from(mapJson, 'utf8').toString('base64');
          code += `//# sourceMappingURL=data:application/json;base64,${b64}\n`;
        } else {
          const mapPath = `${outPath}.map`;
          if (sourcemapOpt === 'linked' || sourcemapOpt === 'both') {
            code += `//# sourceMappingURL=${outBase}.map\n`;
          }
          if (outdir) {
            fs.mkdirSync(path.dirname(mapPath), { recursive: true });
            fs.writeFileSync(mapPath, mapJson, 'utf8');
            writtenFiles.push(mapPath);
          }
          sourcemapArtifact = makeBuildArtifact(mapPath, 'sourcemap', 'file', contentHash(mapJson), mapJson, 'application/json;charset=utf-8', null);
          outputs.push(sourcemapArtifact);
        }
      }

      if (outdir) {
        fs.mkdirSync(path.dirname(outPath), { recursive: true });
        fs.writeFileSync(outPath, code, 'utf8');
        writtenFiles.push(outPath);
      }

      outputs.push(makeBuildArtifact(outPath, 'entry-point', entryLoaders[e], hash, code, 'text/javascript;charset=utf-8', sourcemapArtifact));
    }

    const result = { success: true, outputs, logs };
    try {
      for (const cb of onEndCbs) {
        await cb(result);
      }
      for (const cb of onDisposeCbs) {
        await cb();
      }
    } catch (err) {
      logs.push(makeBuildLog('error', err && err.message ? err.message : String(err)));
      return failBuild();
    }

    return result;
  }

  globalThis.Bun.build = bunBuild;
})();
