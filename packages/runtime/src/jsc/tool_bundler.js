// Real multi-file JS/TS/JSX bundler backing `Bun.build(...)` on Home's
// native zig-js runtime, using Home's real module resolver and TS/TSX emitter.
// https://bun.sh/docs/bundler
(function() {
  'use strict';
  const rawResolve = globalThis.__home_tool_resolve_module;
  const rawTranspile = globalThis.__home_tool_bundle_transpile;
  delete globalThis.__home_tool_resolve_module;
  const rawPack = globalThis.__home_tool_pack_standalone;
  delete globalThis.__home_tool_bundle_transpile;
  delete globalThis.__home_tool_pack_standalone;
  const rawNodeFallback = globalThis.__home_tool_node_fallback;
  delete globalThis.__home_tool_node_fallback;
  if (globalThis.__home_tool_transpiler_edits) globalThis.__home_tool_transpiler_edits({ applyDefines, minifyWhitespace });
  delete globalThis.__home_tool_transpiler_edits;

  if (!globalThis.Bun || typeof rawResolve !== 'function' || typeof rawTranspile !== 'function') return;

  const fs = Home.require('node:fs');
  const path = Home.require('node:path');
  const { isArrayBuffer } = Home.require('node:util/types');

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

  // How Bun's messages name each kind of import.
  const IMPORT_VERBS = { 'require-call': 'require()', 'dynamic-import': 'import()', 'require-resolve': 'require.resolve()' };

  const IDENT_RE = /^[A-Za-z_$][A-Za-z0-9_$]*$/;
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

  const DEFAULT_LOADERS = {
    '.js': 'jsx', '.jsx': 'jsx', '.mjs': 'js', '.cjs': 'js', '.ts': 'ts', '.tsx': 'tsx', '.mts': 'ts', '.cts': 'ts',
    '.css': 'css', '.html': 'html', '.htm': 'html', '.json': 'json', '.jsonc': 'jsonc', '.json5': 'json5', '.toml': 'toml',
    '.yaml': 'yaml', '.yml': 'yaml', '.txt': 'text', '.text': 'text', '.md': 'md', '.markdown': 'md', '.wasm': 'wasm',
    '.node': 'napi',
  };

  // Loaders that `with { type: ... }` may ask for.
  const IMPORT_TYPES = new Set(['js', 'jsx', 'ts', 'tsx', 'css', 'html', 'json', 'jsonc', 'json5', 'toml', 'yaml', 'text', 'md', 'file']);

  function inferLoader(filePath, customLoaders) {
    const ext = path.extname(filePath).toLowerCase();
    if (customLoaders && Object.prototype.hasOwnProperty.call(customLoaders, ext)) {
      return customLoaders[ext];
    }
    return Object.prototype.hasOwnProperty.call(DEFAULT_LOADERS, ext) ? DEFAULT_LOADERS[ext] : 'file';
  }

  function stripShebang(source) {
    if (source.startsWith('#!')) {
      const nl = source.indexOf('\n');
      if (nl === -1) return { shebang: source, body: '' };
      return { shebang: source.slice(0, nl + 1), body: source.slice(nl + 1) };
    }
    return { shebang: '', body: source };
  }

  function isIdentStartCode(c) {
    return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c === 95 || c === 36;
  }

  function isIdentPartCode(c) {
    return isIdentStartCode(c) || (c >= 48 && c <= 57);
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

  // Whether the `{` before `start` and the `}` at `end` hold a JSX expression.
  // An attribute's value follows `name=` and is followed by another attribute
  // or the end of the tag; a child stands between text and a tag.
  function isJsxContainer(source, start, end) {
    let at = start - 1;
    while (at >= 0 && source[at] !== '{') at--;
    let before = at - 1;
    while (before >= 0 && /\s/.test(source[before])) before--;
    const following = source.slice(end + 1, end + 256).trimStart();
    if (source[before] === '=') {
      const name = /<[\w$.:-]*(?:[^<>;]|=>)*?\s[\w$:-]+$/.exec(source.slice(Math.max(0, before - 2048), before));
      return name !== null && /^(?:\/?>|[\w$:-]+[\s=/>]|\{\s*\.\.\.)/.test(following);
    }
    // `=> {X}` and `) {X}` open a block, where a shorthand cannot stand either.
    return source[before] === '>' || (source[before] === '}' && /^[^;,)\]]*<\/?[\w$>]/.test(following)) || /^[^;,)\]}]*<\//.test(following);
  }

  // Applies compile-time `define` substitutions outside strings, comments,
  // regular expressions and template text (while still visiting `${...}`).
  // `edits`, when given, receives the surviving source ranges.
  function applyDefines(source, defines, edits) {
    if (defines.size === 0) {
      if (edits) edits.push([0, 0, source.length]);
      return source;
    }
    const heads = new Set([...defines.keys()].map(key => key.split('.')[0]));
    const chunks = [];
    const len = source.length;
    const brackets = [];
    let outLength = 0;
    let i = 0;
    let segStart = 0;
    let prevSig = '';
    let spread = false;
    let lastWord = '';
    function keep(end) {
      if (end <= segStart) return;
      if (edits) edits.push([outLength, segStart, end - segStart]);
      chunks.push(source.slice(segStart, end));
      outLength += end - segStart;
    }
    function significant(char) {
      prevSig = char;
      spread = false;
      lastWord = '';
    }
    function scanTemplateChunk() {
      while (i < len) {
        const c = source.charCodeAt(i);
        if (c === 92) { i += 2; continue; }
        if (c === 36 && source.charCodeAt(i + 1) === 123) {
          i += 2;
          brackets.push('$');
          significant('{');
          return;
        }
        i++;
        if (c === 96) break;
      }
      significant('`');
    }
    function nextSignificant(at) {
      while (at < len) {
        const c = source.charCodeAt(at);
        if (c === 32 || c === 9 || c === 10 || c === 13) at++;
        else if (c === 47 && source.charCodeAt(at + 1) === 42) {
          const end = source.indexOf('*/', at + 2);
          at = end === -1 ? len : end + 2;
        } else if (c === 47 && source.charCodeAt(at + 1) === 47) {
          const end = source.indexOf('\n', at);
          at = end === -1 ? len : end;
        } else break;
      }
      return at;
    }
    while (i < len) {
      const code = source.charCodeAt(i);
      const next = i + 1 < len ? source.charCodeAt(i + 1) : 0;
      if (code === 32 || code === 9 || code === 13 || code === 10) { i++; continue; }
      if (code === 47 && (next === 47 || next === 42)) {
        const end = source.indexOf(next === 47 ? '\n' : '*/', i + 2);
        i = end === -1 ? len : next === 47 ? end : end + 2;
        continue;
      }
      if (code === 47 && canAllowRegex(prevSig, lastWord)) {
        i = skipRegex(source, i);
        significant('/');
        continue;
      }
      if (code === 39 || code === 34) {
        i++;
        while (i < len) {
          const c = source.charCodeAt(i);
          if (c === 92) { i += 2; continue; }
          i++;
          if (c === code) break;
        }
        significant(code === 39 ? '\'' : '"');
        continue;
      }
      if (code === 96) { i++; scanTemplateChunk(); continue; }
      if (code === 40 || code === 91 || code === 123) {
        brackets.push(source[i]);
        significant(source[i++]);
        continue;
      }
      if (code === 41 || code === 93 || code === 125) {
        const open = brackets.pop();
        i++;
        if (code === 125 && open === '$') scanTemplateChunk();
        else significant(source[i - 1]);
        continue;
      }
      if (isIdentStartCode(code)) {
        const start = i;
        i++;
        while (i < len && isIdentPartCode(source.charCodeAt(i))) i++;
        const word = source.slice(start, i);
        const isMember = prevSig === '.' && !spread;
        const declares = lastWord === 'const' || lastWord === 'let' || lastWord === 'var' || lastWord === 'function' || lastWord === 'class';
        if (!isMember && !declares && heads.has(word)) {
          let end = i;
          let matchEnd = defines.has(word) ? i : -1;
          let match = word;
          let name = word;
          while (source.charCodeAt(end) === 46 && isIdentStartCode(source.charCodeAt(end + 1) || 0)) {
            const from = end + 1;
            end = from + 1;
            while (end < len && isIdentPartCode(source.charCodeAt(end))) end++;
            name += `.${source.slice(from, end)}`;
            if (defines.has(name)) { match = name; matchEnd = end; }
          }
          if (matchEnd !== -1) {
            const after = nextSignificant(matchEnd);
            const a = source[after];
            const inBraces = brackets[brackets.length - 1] === '{' && (prevSig === '{' || prevSig === ',');
            // `<a b={X}>` and `<a>{X}</a>` hold an expression, not an object.
            const inJsxBraces = prevSig === '{' && a === '}' && isJsxContainer(source, start, after);
            const assigned = a === '=' && source[after + 1] !== '=' && source[after + 1] !== '>';
            const isKey = match === word && inBraces && a === ':';
            if (!assigned && !isKey) {
              keep(start);
              const shorthand = match === word && inBraces && !inJsxBraces && (a === ',' || a === '}');
              const text = shorthand ? `${word}: ${defines.get(match)}` : defines.get(match);
              if (edits) edits.push([outLength, start, 0]);
              chunks.push(text);
              outLength += text.length;
              segStart = i = matchEnd;
              significant(')');
              continue;
            }
          }
        }
        significant(word[word.length - 1]);
        lastWord = word;
        continue;
      }
      if (code === 46) {
        spread = next === 46 && source.charCodeAt(i + 2) === 46;
        prevSig = '.';
        lastWord = '';
        i += spread ? 3 : 1;
        continue;
      }
      significant(source[i]);
      i++;
    }
    if (chunks.length === 0) {
      if (edits) edits.push([0, 0, len]);
      return source;
    }
    keep(len);
    return chunks.join('');
  }

  // `at` points at the opening slash; returns the index after the flags.
  function skipRegex(source, at) {
    let inClass = false;
    let i = at + 1;
    while (i < source.length && source.charCodeAt(i) !== 10) {
      const c = source.charCodeAt(i);
      if (c === 92) { i += 2; continue; }
      i++;
      if (c === 91) inClass = true;
      else if (c === 93) inClass = false;
      else if (c === 47 && !inClass) break;
    }
    while (i < source.length && isIdentPartCode(source.charCodeAt(i))) i++;
    return i;
  }

  // O(N) ASI-safe whitespace and comment stripper for `minify: true` / `minify.whitespace`.
  function minifyWhitespace(source, edits) {
    const chunks = [];
    let outLength = 0;
    const len = source.length;
    let i = 0;
    let segStart = 0;
    let atLineStart = true;
    let lastSig = '';
    let lastWord = '';
    const tplStack = [];
    function flush(upTo) {
      if (upTo <= segStart) return;
      if (edits) edits.push([outLength, segStart, upTo - segStart]);
      chunks.push(source.slice(segStart, upTo));
      outLength += upTo - segStart;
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
        if (!atLineStart) {
          chunks.push(' ');
          outLength++;
        }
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
    // ContentHasher and bun.fmt.truncatedHash32.
    const bytes = typeof text === 'string' ? Buffer.from(text, 'utf8') : text;
    const length = Buffer.alloc(8);
    length.writeBigUInt64LE(BigInt(bytes.length));
    let hash = globalThis.Bun.hash.xxHash64(Buffer.concat([length, bytes]), 0n);
    let out = '';
    for (let i = 0; i < 8; i++, hash >>= 8n) out += '0123456789abcdefghjkmnpqrstvwxyz'[Number(hash & 31n)];
    return out;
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

  // https://bun.sh/docs/bundler#outputs — a Blob with build metadata.
  function makeBuildArtifact(fields) {
    const exact = () => {
      const bytes = fields.read();
      return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
    };
    const artifact = {
      path: fields.path,
      kind: fields.kind,
      loader: fields.loader,
      hash: fields.hash,
      size: fields.size,
      type: fields.type,
      sourcemap: fields.sourcemap || null,
      async text() { return fields.read().toString('utf8'); },
      async json() { return JSON.parse(fields.read().toString('utf8')); },
      async arrayBuffer() { return exact(); },
      async bytes() { return new Uint8Array(exact()); },
      async blob() { return new Blob([exact()], { type: fields.type }); },
      slice(start, end, type) { return new Blob([exact()], { type: fields.type }).slice(start, end, type); },
      stream() { return new Blob([exact()], { type: fields.type }).stream(); },
    };
    return artifact;
  }

  // ---- Source maps ----------------------------------------------------------
  // https://tc39.es/ecma426/ (base64 VLQ segments, UTF-16 columns)

  const VLQ_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  const VLQ_VALUES = new Int8Array(128).fill(-1);
  for (let i = 0; i < 64; i++) VLQ_VALUES[VLQ_CHARS.charCodeAt(i)] = i;

  function encodeVlq(value) {
    let rest = value < 0 ? (-value * 2) + 1 : value * 2;
    let out = '';
    do {
      let digit = rest % 32;
      rest = Math.floor(rest / 32);
      if (rest > 0) digit += 32;
      out += VLQ_CHARS[digit];
    } while (rest > 0);
    return out;
  }

  function lineStartsOf(text) {
    const starts = [0];
    let at = text.indexOf('\n');
    while (at !== -1) {
      starts.push(at + 1);
      at = text.indexOf('\n', at + 1);
    }
    return starts;
  }

  // The native emitter counts UTF-8 bytes. Convert a byte column to an offset
  // in the JS string, line by line; ASCII-only lines need no conversion.
  function makeByteLocator(text) {
    const starts = lineStartsOf(text);
    const tables = new Map();
    function tableFor(line) {
      if (tables.has(line)) return tables.get(line);
      const end = line + 1 < starts.length ? starts[line + 1] : text.length;
      let table = null;
      for (let i = starts[line]; i < end; i++) {
        if (text.charCodeAt(i) > 127) { table = []; break; }
      }
      if (table) {
        for (let i = starts[line]; i < end; i++) {
          const unit = text.charCodeAt(i);
          const paired = unit >= 0xD800 && unit <= 0xDBFF && i + 1 < end;
          const width = unit < 0x80 ? 1 : unit < 0x800 ? 2 : paired ? 4 : 3;
          for (let b = 0; b < width; b++) table.push(i - starts[line]);
          if (paired) i++;
        }
      }
      tables.set(line, table);
      return table;
    }
    return function locate(line, byteColumn) {
      if (line >= starts.length) return text.length;
      const table = tableFor(line);
      const column = !table ? byteColumn : byteColumn < table.length
        ? table[byteColumn]
        : (table.length > 0 ? table[table.length - 1] + 1 : 0);
      return Math.min(starts[line] + column, text.length);
    };
  }

  // An edit list records which ranges of an input survive in an output:
  // [outputStart, inputStart, length], ascending in both.
  function lastSegmentAt(segments, key, offset) {
    let lo = 0;
    let hi = segments.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      if (segments[mid][key] <= offset) lo = mid + 1;
      else hi = mid;
    }
    return lo - 1;
  }

  function mapThrough(segments, from, to, offset) {
    if (!segments) return offset;
    const index = lastSegmentAt(segments, from, offset);
    if (index < 0) return segments.length > 0 ? segments[0][to] : 0;
    const segment = segments[index];
    return segment[to] + Math.min(offset - segment[from], segment[2]);
  }

  // Decodes one module's mappings into per-output-line lists of
  // [outputColumn, sourceLine, sourceColumn] for its final (minified) text.
  function composeModuleMappings(mappings, emitted, minifyEdits, finalCode, transpiledSource, defineEdits, sourceOffset, original) {
    const locateOut = makeByteLocator(emitted);
    const locateSrc = makeByteLocator(transpiledSource);
    const finalStarts = lineStartsOf(finalCode);
    const originalStarts = lineStartsOf(original);
    const lines = finalStarts.map(() => []);
    let outLine = 0;
    let genLine = 0;
    let genCol = 0;
    let srcLine = 0;
    let srcCol = 0;
    let at = 0;
    const fields = [0, 0, 0, 0, 0];
    while (at < mappings.length) {
      const code = mappings.charCodeAt(at);
      if (code === 59) { genLine++; genCol = 0; at++; continue; }
      if (code === 44) { at++; continue; }
      let count = 0;
      while (at < mappings.length) {
        const start = mappings.charCodeAt(at);
        if (start === 59 || start === 44) break;
        let value = 0;
        let scale = 1;
        let digit;
        do {
          digit = VLQ_VALUES[mappings.charCodeAt(at++)];
          value += (digit & 31) * scale;
          scale *= 32;
        } while (digit & 32);
        fields[count++] = value % 2 === 1 ? -((value - 1) / 2) : value / 2;
      }
      genCol += fields[0];
      if (count < 4) continue;
      srcLine += fields[2];
      srcCol += fields[3];
      const finalOffset = mapThrough(minifyEdits, 1, 0, locateOut(genLine, genCol));
      const originalOffset = sourceOffset + mapThrough(defineEdits, 0, 1, locateSrc(srcLine, srcCol));
      while (outLine + 1 < finalStarts.length && finalStarts[outLine + 1] <= finalOffset) outLine++;
      const originalLine = Math.max(0, lastLineAt(originalStarts, originalOffset));
      const line = lines[outLine];
      const column = finalOffset - finalStarts[outLine];
      const entry = [column, originalLine, originalOffset - originalStarts[originalLine]];
      if (line.length > 0 && line[line.length - 1][0] === column) line[line.length - 1] = entry;
      else line.push(entry);
    }
    return lines;
  }

  function lastLineAt(starts, offset) {
    let lo = 0;
    let hi = starts.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      if (starts[mid] <= offset) lo = mid + 1;
      else hi = mid;
    }
    return lo - 1;
  }

  // Accumulates generated text while tracking where each module's code lands.
  function makeChunkWriter() {
    const parts = [];
    const placed = [];
    let line = 0;
    function countLines(text) {
      let count = 0;
      let at = text.indexOf('\n');
      while (at !== -1) {
        count++;
        at = text.indexOf('\n', at + 1);
      }
      return count;
    }
    return {
      placed,
      push(text) {
        parts.push(text);
        line += countLines(text) + 1;
      },
      pushModule(mod) {
        placed.push({ mod, line });
        this.push(mod.code);
      },
      toString() {
        return parts.length > 0 ? `${parts.join('\n')}\n` : '';
      },
    };
  }

  function makeSourcemapJson(outPath, placed) {
    const sources = [];
    const sourcesContent = [];
    const pieces = [];
    let line = 0;
    let prevSource = 0;
    let prevLine = 0;
    let prevColumn = 0;
    for (const { mod, line: firstLine } of placed) {
      if (!mod.mappings) continue;
      const sourceIndex = sources.length;
      sources.push(mod.namespace === 'file'
        ? path.relative(path.dirname(outPath), mod.path).replace(/\\/g, '/')
        : `${mod.namespace}:${mod.path}`);
      sourcesContent.push(mod.original);
      for (let i = 0; i < mod.mappings.length; i++) {
        const entries = mod.mappings[i];
        if (entries.length === 0) continue;
        const target = firstLine + i;
        if (target > line) {
          pieces.push(';'.repeat(target - line));
          line = target;
        }
        let prevGenerated = 0;
        for (let k = 0; k < entries.length; k++) {
          const entry = entries[k];
          pieces.push(`${k > 0 ? ',' : ''}${encodeVlq(entry[0] - prevGenerated)}${encodeVlq(sourceIndex - prevSource)}${encodeVlq(entry[1] - prevLine)}${encodeVlq(entry[2] - prevColumn)}`);
          prevGenerated = entry[0];
          prevSource = sourceIndex;
          prevLine = entry[1];
          prevColumn = entry[2];
        }
      }
    }
    return JSON.stringify({ version: 3, sources, sourcesContent, mappings: pieces.join(''), names: [] });
  }

  // ---- CSS ------------------------------------------------------------------
  // `tool_css_link.zig` parses, orders and prints stylesheets. This side reads
  // files and resolves the references between them.

  const CSS_REMOTE_RE = /^(?:[a-z][a-z0-9+.-]*:|\/\/|#)/i;
  // What `@import` and `url()` may not name (LinkerContext.scanCSSImports).
  const NOT_FOR_CSS = new Set(['js', 'jsx', 'ts', 'tsx', 'napi', 'json', 'jsonc', 'json5', 'yaml', 'html', 'md']);
  const CSS_PROBES = ['', '.css', '/index.css'];
  const CSS_REFERENCE_KINDS = { at: 'import-rule', at_conditional: 'import-rule', url: 'url-token', composes: 'composes' };

  function askStylesheets(request) {
    const answer = globalThis.__home_tool_css(JSON.stringify(request));
    if (typeof answer !== 'string') throw new Error('Internal error: malformed stylesheet request');
    return JSON.parse(answer);
  }

  // Positions as in Bun: the parser counts lines from 0 and errors are shown
  // from 1, while warnings keep the parser's number.
  function stylesheetPosition(mod, message, isError) {
    const position = { lineText: '', file: mod.path, namespace: mod.namespace, line: 0, column: 0, length: message.length || 0, offset: 0 };
    const lines = mod.css.source.split(/\r\n|[\n\r\f]/);
    if (typeof message.offset === 'number') {
      // Bun reports a missing class with a position from the other file, so it
      // may lie past the end of this one.
      const bytes = Buffer.from(mod.css.source, 'utf8');
      const before = bytes.subarray(0, Math.max(0, Math.min(message.offset, bytes.length - 1))).toString('utf8').split(/\r\n|[\n\r\f]/);
      return Object.assign(position, { lineText: lines[before.length - 1], line: before.length, column: before[before.length - 1].length + 1, offset: message.offset });
    }
    if (typeof message.line !== 'number') return null;
    position.lineText = lines[message.line] || '';
    position.line = message.line + (isError ? 1 : 0);
    position.column = message.column;
    return position;
  }

  // ---- Generated runtime ----------------------------------------------------
  // Module records are [deps, isEsm, isAsync, factory, env]. `env` carries what
  // must be evaluated in the file that contains the module: import.meta,
  // import() and require().

  function emitRuntime(format, hasAsync) {
    const lines = [
      'var __defProp = Object.defineProperty;',
      'var __hasOwn = Object.prototype.hasOwnProperty;',
      // Function declarations stay callable when a host lowers static imports
      // to statements above this prelude.
      'function __importDefault(v) { return v && v.__esModule ? v : { default: v }; }',
      'function __importStar(v) {',
      '  if (v && v.__esModule) return v;',
      '  var ns = {};',
      '  if (v != null) {',
      '    Object.keys(Object(v)).forEach(function(key) {',
      '      if (key !== "default") __defProp(ns, key, { enumerable: true, get: function() { return v[key]; } });',
      '    });',
      '  }',
      '  __defProp(ns, "default", { enumerable: true, value: v });',
      '  return ns;',
      '}',
    ];
    if (format === 'esm') {
      lines.push(
        'function __ext(ns) {',
        '  if (!ns || (typeof ns !== "object" && typeof ns !== "function")) return { __esModule: true, default: ns };',
        '  var out = {};',
        '  __defProp(out, "__esModule", { value: true });',
        '  Object.keys(ns).forEach(function(key) { __defProp(out, key, { enumerable: true, get: function() { return ns[key]; } }); });',
        '  if (!__hasOwn.call(out, "default")) __defProp(out, "default", { enumerable: true, value: ns });',
        '  return out;',
        '}',
        'function __extReq(ns) {',
        '  if (ns && (typeof ns === "object" || typeof ns === "function") && "default" in ns && ns.default !== undefined) return ns.default;',
        '  return ns;',
        '}',
      );
    }
    const external = format === 'esm' ? '"e" in d ? __EXT__(d.e) : env.r(d.r)' : 'env.r(d.r)';
    lines.push(
      'var __c = {}, __m = {}, __e = {};',
      'function __reg(mods, env) { Object.keys(mods).forEach(function(id) { mods[id][4] = env; __m[id] = mods[id]; }); }',
      'function __makeReq(deps, env) {',
      '  return function(s) {',
      '    var d = deps[s];',
      '    if (!d || "x" in d && !("e" in d)) return env.r(s);',
      '    if ("i" in d) {',
      '      var x = __load(d.i);',
      '      return __m[d.i][1] && Object.prototype.hasOwnProperty.call(x, "module.exports") ? x["module.exports"] : x;',
      '    }',
      `    return ${external.replace('__EXT__', '__extReq')};`,
      '  };',
      '}',
      'function __makeImp(deps, env) {',
      '  function imp(s) {',
      '    var d = deps[s];',
      '    if (!d) return env.r(s);',
      `    return "i" in d ? __load(d.i) : ${external.replace('__EXT__', '__ext')};`,
      '  }',
      '  imp.toDefault = __importDefault;',
      '  imp.toStar = __importStar;',
      '  return imp;',
      '}',
      'function __makeDyn(deps, env) {',
      '  return function(s) {',
      '    var d = deps[s];',
      '    if (!d || !("i" in d)) return env.i(d && "x" in d ? d.x : s);',
      `    return (d.c ? d.c() : Promise.resolve()).then(function() { return ${hasAsync ? '__loadAsync(d.i)' : '__load(d.i)'}; }).then(__importStar);`,
      '  };',
      '}',
      'function __record(id) {',
      '  var rec = __m[id];',
      '  if (!rec) throw new Error("Missing bundled module #" + id);',
      '  var mod = { exports: {} };',
      '  if (rec[1]) __defProp(mod.exports, "__esModule", { value: true });',
      '  __c[id] = mod;',
      '  return mod;',
      '}',
      'function __run(id, mod) {',
      '  var rec = __m[id], deps = rec[0], env = rec[4];',
      // Only the entry module may observe import.meta.main === true.
      '  var meta = __hasOwn.call(__e, id) ? __e[id] : env.n || (env.n = Object.create(env.m, { main: { value: false, enumerable: true } }));',
      '  return rec[3].call(rec[1] ? undefined : mod.exports, mod.exports, __makeReq(deps, env), mod, env.f, env.d, meta, __makeImp(deps, env), __makeDyn(deps, env));',
      '}',
      'function __load(id) {',
      '  if (__hasOwn.call(__c, id)) return __c[id].exports;',
      '  var mod = __record(id);',
      '  __run(id, mod);',
      '  return mod.exports;',
      '}',
    );
    if (hasAsync) {
      lines.push(
        'var __p = {};',
        'function __loadAsync(id, parents) {',
        '  if (__hasOwn.call(__p, id)) return __p[id];',
        '  if (__hasOwn.call(__c, id)) return Promise.resolve(__c[id].exports);',
        // The record exists before dependencies run, so a cycle observes
        // unfinished exports instead of evaluating this module again.
        '  var chain = (parents || []).concat(id), mod = __record(id);',
        '  return __p[id] = (async function() {',
        '    var deps = __m[id][0], keys = Object.keys(deps);',
        '    for (var k = 0; k < keys.length; k++) {',
        '      var dep = deps[keys[k]];',
        '      if ("i" in dep && !dep.d && chain.indexOf(dep.i) === -1 && __m[dep.i] && __m[dep.i][2]) await __loadAsync(dep.i, chain);',
        '    }',
        '    await __run(id, mod);',
        '    return mod.exports;',
        '  })();',
        '}',
      );
    }
    return lines.join('\n');
  }

  function runtimeExportNames(hasAsync) {
    const names = ['__e', '__ext', '__extReq', '__load', '__reg'];
    if (hasAsync) names.push('__loadAsync');
    return names.join(', ');
  }

  // ---- Loaders --------------------------------------------------------------

  const MIME_TYPES = {
    '.apng': 'image/apng', '.avif': 'image/avif', '.bmp': 'image/bmp', '.css': 'text/css;charset=utf-8',
    '.eot': 'application/vnd.ms-fontobject', '.gif': 'image/gif', '.html': 'text/html;charset=utf-8',
    '.ico': 'image/x-icon', '.jpeg': 'image/jpeg', '.jpg': 'image/jpeg', '.js': 'text/javascript;charset=utf-8',
    '.json': 'application/json;charset=utf-8', '.mp3': 'audio/mpeg', '.mp4': 'video/mp4', '.otf': 'font/otf',
    '.pdf': 'application/pdf', '.png': 'image/png', '.svg': 'image/svg+xml', '.ttf': 'font/ttf',
    '.txt': 'text/plain;charset=utf-8', '.wasm': 'application/wasm', '.wav': 'audio/wav', '.webm': 'video/webm',
    '.webp': 'image/webp', '.woff': 'font/woff', '.woff2': 'font/woff2', '.xml': 'application/xml',
  };

  function mimeTypeOf(file) {
    return MIME_TYPES[path.extname(file).toLowerCase()] || 'application/octet-stream';
  }

  const DATA_PARSERS = {
    json: text => JSON.parse(text),
    jsonc: text => globalThis.Bun.JSONC.parse(text),
    json5: text => globalThis.Bun.JSON5.parse(text),
    toml: text => globalThis.Bun.TOML.parse(text),
    yaml: text => globalThis.Bun.YAML.parse(text),
  };

  function dataModuleCode(value) {
    // JSON text is an expression, except that an own `__proto__` key must stay data.
    const json = JSON.stringify(value);
    if (json === undefined) return 'module.exports = undefined;';
    if (json.includes('"__proto__"')) return `module.exports = JSON.parse(${JSON.stringify(json)});`;
    // Small data is laid out as Bun prints it; for large files that is not worth the time.
    const text = json.length < 65536 ? printData(JSON.parse(json), '') : json;
    return `module.exports = ${text.replace(/\u2028/g, '\\u2028').replace(/\u2029/g, '\\u2029')};`;
  }

  function printData(value, pad) {
    if (Array.isArray(value)) return `[${value.map(item => printData(item, pad)).join(', ')}]`;
    if (value === null || typeof value !== 'object') return JSON.stringify(value);
    const keys = Object.keys(value);
    if (keys.length === 0) return '{}';
    const lines = keys.map(key => `${pad}  ${/^[A-Za-z_$][\w$]*$/.test(key) ? key : JSON.stringify(key)}: ${printData(value[key], `${pad}  `)}`);
    return `{\n${lines.join(',\n')}\n${pad}}`;
  }

  async function toBytes(contents) {
    if (typeof contents === 'string') return Buffer.from(contents, 'utf8');
    if (isArrayBuffer(contents)) return Buffer.from(new Uint8Array(contents));
    if (ArrayBuffer.isView(contents)) return Buffer.from(new Uint8Array(contents.buffer, contents.byteOffset, contents.byteLength));
    if (contents && typeof contents.arrayBuffer === 'function') return Buffer.from(new Uint8Array(await contents.arrayBuffer()));
    throw new TypeError('Expected file content to be a string, Blob, File, TypedArray, or ArrayBuffer');
  }

  const FILE_PROBES = ['', '.tsx', '.jsx', '.ts', '.mts', '.cts', '.js', '.mjs', '.cjs', '.json',
    '/index.tsx', '/index.jsx', '/index.ts', '/index.js', '/index.mjs', '/index.cjs'];

  const ASSET_COPY_THRESHOLD = 128 * 1024;

  function optionString(options, key) {
    const value = options[key];
    if (value === undefined || value === null) return '';
    if (typeof value !== 'string') throw new TypeError(`Expected ${key} to be a string`);
    return value;
  }

  function environmentDefines(env) {
    if (env === undefined || env === null || env === false || env === 0 || env === 'disable') return [];
    let prefix = '';
    if (typeof env === 'string' && env !== 'inline') {
      const star = env.indexOf('*');
      if (star === -1) throw new TypeError("env must be 'inline', 'disable', or a string with a '*' character");
      prefix = env.slice(0, star);
    } else if (env !== true && env !== 1 && env !== 'inline') {
      throw new TypeError("env must be 'inline', 'disable', or a string with a '*' character");
    }
    return Object.keys(process.env)
      .filter(key => key.startsWith(prefix) && IDENT_RE.test(key))
      .map(key => [`process.env.${key}`, JSON.stringify(process.env[key])]);
  }

  // ---- Standalone executables -----------------------------------------------

  async function buildStandalone(options, compile) {
    if (options.entrypoints.length !== 1) throw new TypeError('Bun.build({ compile }) accepts a single entrypoint');
    if (typeof rawPack !== 'function') throw unsupported('This Home executable cannot produce standalone executables');
    const target = compile.target === undefined ? null : String(compile.target);
    if (target && !rawPack(target)) throw unsupported(`Cross-compilation target '${target}' is not supported on this host`);
    if (Array.isArray(compile.execArgv) && compile.execArgv.length > 0) {
      throw unsupported('Bun.build({ compile: { execArgv } }) is not implemented');
    }
    if (compile.windows) throw unsupported('Bun.build({ compile: { windows } }) requires a Windows target');
    const executable = compile.executablePath ? path.resolve(String(compile.executablePath)) : '';
    if (executable && !fs.existsSync(executable)) throw new TypeError('executablePath must be a valid path to a Home executable');

    const result = await bundle(Object.assign({}, options, {
      target: 'bun', format: 'cjs', outdir: undefined, splitting: false, sourcemap: 'none', metafile: false,
    }), true);
    if (!result.success) return result;
    const body = stripShebang(await result.outputs[0].text()).body;
    const payload = [
      'var __filename = process.execPath, __dirname = require("node:path").dirname(process.execPath), module = { exports: {} }, exports = module.exports;',
      body,
    ].join('\n');
    const name = compile.outfile ? String(compile.outfile) : path.parse(String(options.entrypoints[0])).name;
    const outfile = path.resolve(options.outdir ? String(options.outdir) : '.', name);
    fs.mkdirSync(path.dirname(outfile), { recursive: true });
    const error = rawPack(outfile, payload, !!options.bytecode, executable);
    if (error) throw new Error(`Failed to write standalone executable ${outfile}: ${error}`);
    result.outputs = [makeBuildArtifact({
      path: outfile, kind: 'entry-point', loader: result.outputs[0].loader, hash: result.outputs[0].hash,
      size: fs.statSync(outfile).size, read: () => fs.readFileSync(outfile), type: 'application/octet-stream',
    })];
    return result;
  }

  async function bunBuild(options) {
    if (options === null || typeof options !== 'object' || Array.isArray(options)) {
      throw new TypeError('Bun.build requires an options object');
    }
    if (!Array.isArray(options.entrypoints) || options.entrypoints.length === 0) {
      throw new TypeError('Bun.build requires a non-empty entrypoints array');
    }
    const target = options.target;
    let compile = options.compile;
    if (typeof target === 'string' && target.startsWith('bun-')) compile = Object.assign({ target }, compile);
    if (compile) {
      if (compile === true) compile = {};
      else if (typeof compile === 'string') compile = { target: compile };
      else if (typeof compile !== 'object') throw new TypeError('Expected compile to be a boolean or string or options object');
      return buildStandalone(options, compile);
    }
    return bundle(options, false);
  }

  // ---- Bundling -------------------------------------------------------------

  async function bundle(options, standalone) {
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
    const splitting = !!options.splitting && format === 'esm';
    const minifyOpt = options.minify;
    const doMinify = minifyOpt === true || !!(minifyOpt && typeof minifyOpt === 'object' && minifyOpt.whitespace);
    const outdir = options.outdir ? path.resolve(cwd, String(options.outdir)) : null;
    const sourcemapOpt = options.sourcemap === true ? (outdir ? 'linked' : 'inline') : (options.sourcemap || 'none');
    if (!['none', 'linked', 'inline', 'external', 'both'].includes(sourcemapOpt)) {
      throw new TypeError(`Invalid Bun.build sourcemap: ${String(sourcemapOpt)}`);
    }
    const wantMap = sourcemapOpt !== 'none';
    const rawEntrypoints = options.entrypoints.map(ep => String(ep));
    const externalList = Array.isArray(options.external) ? options.external : [];
    const externalMatchers = compileExternalMatcher(externalList);
    // A relative path means one file, however it is imported.
    const externalFiles = new Set(externalList.map(String).filter(item => isRelativeOrAbsolute(item) && !item.includes('*')).map(item => path.resolve(cwd, item)));
    const customLoaders = options.loader && typeof options.loader === 'object' ? options.loader : null;
    if (customLoaders) {
      for (const ext of Object.keys(customLoaders)) {
        if (!ext.startsWith('.') || ext.length < 2) throw new TypeError("loader property names must be file extensions, such as '.txt'");
      }
    }
    const publicPath = optionString(options, 'publicPath');
    const banner = optionString(options, 'banner');
    const footer = optionString(options, 'footer');

    // Explicit defines win over inlined environment variables, which win over
    // the NODE_ENV/BUN_ENV defaults (definesFromTransformOptions in Bun).
    const defines = new Map();
    const nodeEnv = JSON.stringify(process.env.BUN_ENV || process.env.NODE_ENV || 'development');
    defines.set('process.env.NODE_ENV', nodeEnv);
    defines.set('process.env.BUN_ENV', nodeEnv);
    if (target === 'browser') defines.set('process.browser', 'true');
    for (const [key, value] of environmentDefines(options.env)) defines.set(key, value);
    if (options.define && typeof options.define === 'object') {
      for (const [key, value] of Object.entries(options.define)) {
        if (typeof value !== 'string') throw new TypeError(`define "${key}" must be a JSON string`);
        defines.set(key, value === '' ? '""' : value);
      }
    }

    if (options.jsx !== undefined && options.jsx !== null && typeof options.jsx !== 'object') throw new TypeError('Expected jsx to be an object');
    const jsx = options.jsx || {};
    const jsxJson = JSON.stringify({
      runtime: jsx.runtime, factory: jsx.factory, fragment: jsx.fragment, importSource: jsx.importSource,
      production: jsx.development === undefined ? defines.get('process.env.NODE_ENV') === '"production"' : !jsx.development,
    });

    const naming = options.naming;
    if (naming !== undefined && naming !== null && typeof naming !== 'string' && typeof naming !== 'object') {
      throw new TypeError('Expected naming to be a string or an object');
    }
    const namingOf = (key, fallback) => (naming && typeof naming === 'object' && typeof naming[key] === 'string' ? naming[key] : fallback);
    const entryNaming = typeof naming === 'string' ? naming : namingOf('entry', '[dir]/[name].[ext]');
    const chunkNaming = namingOf('chunk', '[name]-[hash].[ext]');
    const assetNaming = namingOf('asset', '[name]-[hash].[ext]');

    const targetConditions = target === 'bun'
      ? ['bun', 'node', 'import', 'default']
      : target === 'node'
        ? ['node', 'import', 'default']
        : ['browser', 'module', 'import', 'default'];
    const customConditions = typeof options.conditions === 'string'
      ? [options.conditions]
      : Array.isArray(options.conditions) ? options.conditions.map(String) : [];
    const conditionsJson = JSON.stringify(Array.from(new Set([...customConditions, ...targetConditions])));
    const styleConditionsJson = JSON.stringify(Array.from(new Set(['style', ...customConditions, ...targetConditions])));
    const requireConditionsJson = JSON.stringify(Array.from(new Set([
      ...customConditions, ...targetConditions.map(name => (name === 'import' ? 'require' : name)),
    ])));

    const virtualFiles = new Map();
    if (options.files && typeof options.files === 'object') {
      for (const [name, contents] of Object.entries(options.files)) {
        virtualFiles.set(path.resolve(cwd, name), await toBytes(contents));
        if (!isRelativeOrAbsolute(name)) virtualFiles.set(name, virtualFiles.get(path.resolve(cwd, name)));
      }
    }

    const logs = [];
    const onStartCbs = [];
    const onResolveCbs = [];
    const onLoadCbs = [];
    const onEndCbs = [];
    const onDisposeCbs = [];
    if (Array.isArray(options.drop) && options.drop.length > 0) {
      logs.push(makeBuildLog('warning', `Bun.build "drop" is not implemented; kept: ${options.drop.map(String).join(', ')}`));
    }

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

    function nativeResolvePath(specifier, importer, isImport, conditions) {
      const res = rawResolve(specifier, importer || '', true, !!isImport, conditions || (isImport ? conditionsJson : requireConditionsJson));
      if (!res || res.error || typeof res.path !== 'string') return null;
      return res.path;
    }

    function addHook(list, opts, cb, namespace) {
      if (!opts || !(opts.filter instanceof RegExp)) throw new TypeError('Expected build hook to have a RegExp filter');
      if (typeof cb !== 'function') throw new TypeError('Expected build hook callback to be a function');
      list.push({ filter: opts.filter, namespace: opts.namespace || namespace, cb });
    }

    const pluginBuilder = {
      config: buildConfig,
      initialOptions: buildConfig,
      onStart(cb) { if (typeof cb === 'function') onStartCbs.push(cb); return this; },
      onResolve(opts, cb) { addHook(onResolveCbs, opts, cb, null); return this; },
      onLoad(opts, cb) { addHook(onLoadCbs, opts, cb, 'file'); return this; },
      onEnd(cb) { if (typeof cb === 'function') onEndCbs.push(cb); return this; },
      onDispose(cb) { if (typeof cb === 'function') onDisposeCbs.push(cb); return this; },
      resolve(specifier, opts) {
        const importer = opts && opts.importer ? String(opts.importer) : '';
        const resolved = nativeResolvePath(String(specifier), importer, true);
        if (!resolved) throw new Error(`Cannot resolve ${specifier} from ${importer}`);
        return resolved;
      },
    };

    function failBuild() {
      const errors = logs.filter(log => log.level === 'error');
      if (shouldThrow) {
        const message = errors.length > 0 ? errors[0].message : 'Bun.build failed';
        const failure = new AggregateError(errors, message);
        failure.logs = logs;
        throw failure;
      }
      return { success: false, outputs: [], logs };
    }
    function logError(message, name, position) {
      const log = makeBuildLog('error', message, position);
      if (name) log.name = name;
      logs.push(log);
      return null;
    }

    try {
      for (const plugin of Array.isArray(options.plugins) ? options.plugins : []) {
        if (plugin && typeof plugin.setup === 'function') await plugin.setup(pluginBuilder);
      }
      for (const cb of onStartCbs) await cb();
    } catch (err) {
      logError(err && err.message ? err.message : String(err));
      return failBuild();
    }

    function isExternal(specifier) {
      if (externalMatchers.some(matches => matches(specifier))) return true;
      if (packagesMode === 'external' && !isRelativeOrAbsolute(specifier)) return true;
      return (target === 'bun' || target === 'node') && isBuiltinSpecifier(specifier);
    }

    function resolveVirtual(specifier, importer) {
      if (virtualFiles.size === 0) return null;
      if (virtualFiles.has(specifier)) return specifier;
      if (!isRelativeOrAbsolute(specifier)) return null;
      const base = path.resolve(importer ? path.dirname(importer) : cwd, specifier);
      for (const probe of FILE_PROBES) {
        if (virtualFiles.has(base + probe)) return base + probe;
      }
      return null;
    }

    async function runResolveHooks(specifier, importer, namespace, kind) {
      for (const hook of onResolveCbs) {
        if (hook.namespace && hook.namespace !== namespace) continue;
        hook.filter.lastIndex = 0;
        if (!hook.filter.test(specifier)) continue;
        const res = await hook.cb({
          path: specifier,
          importer,
          namespace,
          resolveDir: importer ? path.dirname(importer) : cwd,
          kind,
        });
        if (!res || typeof res !== 'object') continue;
        if (res.external) return { external: true, specifier: res.path || specifier };
        if (typeof res.path === 'string') return { path: res.path, namespace: res.namespace || 'file' };
      }
      return null;
    }

    // Mirrors Bun's resolver for browser targets: a module Bun has a polyfill
    // for is bundled, `fs` and other `node:` modules are empty, and the rest
    // cannot be bundled.
    function resolveBrowserBuiltin(specifier, kind) {
      if (specifier === 'bun' || specifier.startsWith('bun:')) {
        return { error: `Browser build cannot ${IMPORT_VERBS[kind] || 'import'} Bun builtin: "${specifier}". When bundling for Bun, set target to 'bun'` };
      }
      const prefixed = specifier.startsWith('node:');
      const name = prefixed ? specifier.slice(5) : specifier;
      if (rawNodeFallback(name) !== undefined) return { path: name, namespace: 'node' };
      if ((prefixed && NODE_BUILTINS.has(name)) || name === 'fs' || name.startsWith('fs/')) {
        return kind === 'dynamic-import' ? { external: true, specifier } : { path: name, namespace: 'node' };
      }
      if (prefixed || !NODE_BUILTINS.has(name)) return null;
      return { error: `Browser build cannot ${IMPORT_VERBS[kind] || 'import'} Node.js builtin: "${specifier}". To use Node.js builtins, set target to 'node' or 'bun'` };
    }

    // References in stylesheets are relative even without a leading `./`, and
    // may end in a `?query` or `#fragment` that is not part of the file's name.
    function resolveStylesheetReference(specifier, from) {
      const cut = specifier.search(/[?#]/);
      for (const length of cut > 0 ? [specifier.length, cut] : [specifier.length]) {
        const request = specifier.slice(0, length);
        const base = path.resolve(path.dirname(from), request);
        if (externalFiles.has(base)) return { external: true, specifier };
        const suffix = specifier.slice(length);
        for (const probe of CSS_PROBES) {
          const file = base + probe;
          if (virtualFiles.has(file) || (fs.existsSync(file) && fs.statSync(file).isFile())) return { path: file, namespace: 'file', suffix };
        }
        const resolved = nativeResolvePath(request, from, true, styleConditionsJson);
        if (resolved) return { path: resolved, namespace: 'file', suffix };
      }
      const hint = isRelativeOrAbsolute(specifier) ? '' : '. Maybe you need to "bun install"?';
      return { error: `Could not resolve: "${specifier}"${hint}` };
    }

    // `handled` requests that cannot be resolved are left for run time.
    async function resolveDependency(specifier, importer, namespace, kind, handled) {
      const hooked = await runResolveHooks(specifier, importer, namespace, kind);
      if (hooked) return hooked;
      if (isExternal(specifier)) return { external: true, specifier };
      const from = namespace === 'file' ? importer : path.join(cwd, '[virtual]');
      if (kind === 'url-token' || kind === 'import-rule' || kind === 'composes') return resolveStylesheetReference(specifier, from);
      if (isRelativeOrAbsolute(specifier) && externalFiles.has(path.resolve(path.dirname(from), specifier))) return { external: true, specifier };
      const virtual = resolveVirtual(specifier, importer);
      if (virtual) return { path: virtual, namespace: 'file' };
      if (target === 'browser' && !isRelativeOrAbsolute(specifier)) {
        const builtin = resolveBrowserBuiltin(specifier, kind);
        if (builtin) return builtin.error && handled ? { external: true, specifier } : builtin;
      }
      const resolved = nativeResolvePath(specifier, from, kind !== 'require-call');
      if (!resolved) {
        if (handled) return { external: true, specifier };
        const hint = isRelativeOrAbsolute(specifier) ? '' : '. Maybe you need to "bun install"?';
        return { error: `Could not resolve: "${specifier}"${hint}` };
      }
      if (standalone && resolved.endsWith('.node')) return { external: true, specifier };
      return { path: resolved, namespace: 'file' };
    }

    const modulesByKey = new Map();
    const modules = [];
    const assets = [];

    function addAsset(mod, bytes) {
      if (standalone) return logError(`Embedding assets in standalone executables is not implemented: ${mod.path}`);
      const asset = { index: assets.length, source: mod.path, bytes, hash: contentHash(bytes), relPath: '' };
      assets.push(asset);
      return asset;
    }
    const assetToken = asset => `@@HOME_ASSET_${asset.index}@@`;
    const chunkToken = chunk => `@@HOME_CHUNK_${chunk.index}@@`;

    async function addDependency(mod, specifier, kind, handled) {
      if (mod.deps.has(specifier)) return true;
      // `with { type }` travels with the specifier; see the emitter bridge.
      const [request, type] = specifier.split('#home:type=');
      const resolved = await resolveDependency(request, mod.path, mod.namespace, kind, handled);
      if (resolved.error) {
        logError(resolved.error, 'ResolveMessage');
        return false;
      }
      if (resolved.external) {
        mod.deps.set(specifier, { kind, external: true, specifier: resolved.specifier });
        return true;
      }
      const child = await loadModule(resolved.path, resolved.namespace, type);
      if (!child) return false;
      mod.deps.set(specifier, { kind, external: false, id: child.id });
      return true;
    }

    const moduleLabel = mod => (mod.namespace === 'file' ? path.relative(cwd, mod.path).replace(/\\/g, '/') : mod.path);

    // The stylesheets that `roots` reach, as a request sees them.
    function stylesheetFiles(roots) {
      const list = [...new Set(roots)];
      const indexOf = new Map(list.map((mod, index) => [mod.id, index]));
      for (let i = 0; i < list.length; i++) {
        for (const record of list[i].css.records) {
          if (record.id === undefined || indexOf.has(record.id)) continue;
          indexOf.set(record.id, list.length);
          list.push(modules[record.id]);
        }
      }
      const files = list.map(mod => ({
        path: moduleLabel(mod),
        source: mod.css.source,
        modules: mod.css.modules,
        records: mod.css.records.map(record => (record.id === undefined ? { url: record.url, other: record.other } : { file: indexOf.get(record.id) })),
      }));
      return { list, files, roots: roots.map(mod => indexOf.get(mod.id)) };
    }

    function reportStylesheets(list, answer) {
      for (const message of answer.errors) logError(message.text, undefined, stylesheetPosition(list[message.file], message, true));
      return answer.errors.length > 0;
    }

    async function loadStylesheet(mod, text) {
      const source = text.replace(/^\uFEFF/, '');
      const label = moduleLabel(mod);
      mod.css = { source, modules: label.length > '.module.css'.length && label.endsWith('.module.css'), records: [], unusable: [] };
      mod.code = 'module.exports = {};';
      const scan = askStylesheets({ op: 'scan', target, files: [{ path: label, source, modules: mod.css.modules }] });
      for (const message of scan.warnings) logs.push(makeBuildLog('warn', message.text, stylesheetPosition(mod, message, false)));
      if (reportStylesheets([mod], scan)) return null;

      let complete = true;
      for (const reference of scan.records) {
        const kind = CSS_REFERENCE_KINDS[reference.kind];
        const { url } = reference;
        if (CSS_REMOTE_RE.test(url) || isExternal(url)) {
          mod.css.records.push({ url });
          continue;
        }
        const resolved = url ? await resolveDependency(url, mod.path, mod.namespace, kind, false) : { error: 'Could not resolve: "". Maybe you need to "bun install"?' };
        if (resolved.error) {
          logError(resolved.error, 'ResolveMessage', stylesheetPosition(mod, reference, true));
          complete = false;
          continue;
        }
        if (resolved.external) {
          mod.css.records.push({ url: resolved.specifier });
          continue;
        }
        const loader = inferLoader(resolved.path, customLoaders);
        if (NOT_FOR_CSS.has(loader)) mod.css.unusable.push({ loader, offset: reference.offset });
        if (kind !== 'url-token') {
          const isPlugin = resolved.namespace !== 'file' || onLoadCbs.length > 0;
          const child = loader === 'css' || isPlugin ? await loadModule(resolved.path, resolved.namespace) : null;
          if ((loader === 'css' || isPlugin) && !child) complete = false;
          else if (child && child.css) mod.css.records.push({ id: child.id });
          else mod.css.records.push({ other: moduleLabel(resolved) });
          continue;
        }
        const suffix = resolved.suffix === undefined ? /[?#][\s\S]*$|$/.exec(url)[0] : resolved.suffix;
        const bytes = await readModuleBytes(resolved.path);
        if (!bytes) { complete = false; continue; }
        // Mirrors BundledAst.addUrlForCss: small files are inlined. A fragment
        // still selects a part of the image there; a query has no meaning.
        if (bytes.length < ASSET_COPY_THRESHOLD) {
          const mime = mimeTypeOf(resolved.path).replace(/;.*$/, '');
          mod.css.records.push({ url: `data:${mime};base64,${bytes.toString('base64')}${suffix.includes('#') ? suffix.slice(suffix.indexOf('#')) : ''}` });
          continue;
        }
        let asset = assets.find(item => item.source === resolved.path);
        if (!asset) asset = addAsset({ path: resolved.path }, bytes);
        if (!asset) return null;
        mod.css.records.push({ url: assetToken(asset) + suffix });
      }
      return complete ? mod : null;
    }

    // What a CSS module exports depends on the files it composes from, so this
    // waits until all of them are loaded.
    function exportClassNames() {
      let usable = true;
      for (const mod of modules) {
        for (const { loader, offset } of mod.css ? mod.css.unusable : []) {
          logError(`Cannot import a ".${loader}" file into a CSS file`, undefined, stylesheetPosition(mod, { offset }, true));
          usable = false;
        }
      }
      const sheets = modules.filter(mod => mod.css && mod.css.modules);
      if (sheets.length === 0) return usable;
      const { list, files } = stylesheetFiles(sheets);
      const answer = askStylesheets({ op: 'exports', target, files });
      if (reportStylesheets(list, answer)) return false;
      sheets.forEach((mod, index) => {
        mod.code = dataModuleCode(Object.fromEntries(answer.exports[index].map(item => [item.name, item.value])));
      });
      return usable;
    }

    async function readModuleBytes(file) {
      if (virtualFiles.has(file)) return virtualFiles.get(file);
      try {
        return fs.readFileSync(file);
      } catch (err) {
        return logError(err && err.code === 'ENOENT' ? `ModuleNotFound resolving "${file}"` : `Cannot read ${file}: ${err.message}`);
      }
    }

    async function loadModule(modPath, namespace, type) {
      // Polyfills are named after their module, `events` or `path/posix`.
      const inferred = namespace === 'node' ? 'js' : inferLoader(modPath, customLoaders);
      const wanted = IMPORT_TYPES.has(type) ? type : inferred;
      const key = wanted === inferred ? `${namespace}\0${modPath}` : `${namespace}\0${modPath}\0${wanted}`;
      if (modulesByKey.has(key)) return modulesByKey.get(key);
      const mod = {
        id: modules.length, path: modPath, namespace, loader: 'js', code: '', original: '', bytes: 0,
        esModule: false, topLevelAwait: false, usesMeta: false, usesRequire: false,
        metaBinding: null, moduleBinding: null, importBinding: null, dynamicImportBinding: null,
        exportNames: [], starExports: [], deps: new Map(), shebang: '', css: null, mappings: null,
      };
      modulesByKey.set(key, mod);
      modules.push(mod);

      let loaded = null;
      for (const hook of onLoadCbs) {
        if (hook.namespace !== namespace) continue;
        hook.filter.lastIndex = 0;
        if (!hook.filter.test(modPath)) continue;
        const res = await hook.cb({ path: modPath, namespace, loader: wanted, side: 'server' });
        if (res && typeof res === 'object') { loaded = res; break; }
      }

      let bytes;
      const loader = (loaded && loaded.loader) || wanted;
      mod.loader = loader;
      if (loaded) {
        if (loader === 'object') {
          mod.code = dataModuleCode(loaded.exports);
          return mod;
        }
        bytes = await toBytes(loaded.contents === undefined || loaded.contents === null ? '' : loaded.contents);
      } else if (namespace === 'node') {
        bytes = Buffer.from(rawNodeFallback(modPath) || 'module.exports = {};');
      } else {
        if (namespace !== 'file') return logError(`No onLoad plugin handled virtual module "${namespace}:${modPath}"`);
        bytes = await readModuleBytes(modPath);
        if (!bytes) return null;
      }
      mod.bytes = bytes.length;

      if (Object.prototype.hasOwnProperty.call(DATA_PARSERS, loader)) {
        try {
          mod.code = dataModuleCode(DATA_PARSERS[loader](bytes.toString('utf8').replace(/^\uFEFF/, '')));
        } catch (err) {
          return logError(`Invalid ${loader.toUpperCase()} in ${modPath}: ${err.message}`);
        }
        return mod;
      }
      switch (loader) {
        case 'text':
          mod.code = `module.exports = ${JSON.stringify(bytes.toString('utf8'))};`;
          return mod;
        case 'base64':
          mod.code = `module.exports = ${JSON.stringify(bytes.toString('base64'))};`;
          return mod;
        case 'dataurl':
          mod.code = `module.exports = ${JSON.stringify(`data:${mimeTypeOf(modPath)};base64,${bytes.toString('base64')}`)};`;
          return mod;
        case 'md':
          mod.code = `module.exports = ${JSON.stringify(globalThis.Bun.markdown.html(bytes.toString('utf8')))};`;
          return mod;
        case 'html':
          mod.html = bytes.toString('utf8');
          mod.code = `module.exports = ${JSON.stringify(mod.html)};`;
          return mod;
        case 'css':
          return loadStylesheet(mod, bytes.toString('utf8'));
        case 'file':
        case 'wasm':
        case 'napi': {
          const asset = addAsset(mod, bytes);
          if (!asset) return null;
          mod.usesRequire = loader === 'napi';
          mod.code = loader === 'napi'
            ? `module.exports = require("${assetToken(asset)}");`
            : `module.exports = "${assetToken(asset)}";`;
          return mod;
        }
        case 'js':
        case 'jsx':
        case 'ts':
        case 'tsx':
          break;
        default:
          return logError(`Loader "${String(loader)}" is not supported: ${modPath}`);
      }

      const original = bytes.toString('utf8');
      const stripped = stripShebang(original);
      mod.shebang = stripped.shebang;
      const defineEdits = wantMap ? [] : null;
      const defined = applyDefines(stripped.body, defines, defineEdits);
      const virtualPath = namespace === 'file' ? modPath : `${modPath}.${loader}`;
      const transpiled = rawTranspile(defined, virtualPath, loader !== 'ts', wantMap, jsxJson);
      if (!transpiled || transpiled.error) {
        return logError(`${(transpiled && transpiled.error) || 'TranspileFailed'}: ${modPath}`);
      }
      const minifyEdits = wantMap && doMinify ? [] : null;
      mod.code = doMinify ? minifyWhitespace(transpiled.source, minifyEdits) : transpiled.source;
      if (wantMap) {
        mod.original = original;
        mod.mappings = composeModuleMappings(transpiled.mappings || '', transpiled.source, minifyEdits, mod.code,
          defined, defineEdits, stripped.shebang.length, original);
      }
      mod.esModule = !!transpiled.esModule;
      mod.topLevelAwait = !!transpiled.topLevelAwait;
      mod.metaBinding = transpiled.metaBinding || null;
      mod.usesMeta = !!(mod.metaBinding && mod.code.includes(mod.metaBinding)) || /\b__(?:file|dir)name\b/.test(mod.code);
      mod.usesRequire = /\brequire\b/.test(mod.code);
      mod.moduleBinding = transpiled.moduleBinding || null;
      mod.importBinding = transpiled.importBinding || null;
      mod.dynamicImportBinding = transpiled.dynamicImportBinding || null;
      mod.exportNames = JSON.parse(transpiled.exportNames || '[]');
      mod.starExports = JSON.parse(transpiled.starExports || '[]');

      let complete = true;
      for (const specifier of JSON.parse(transpiled.staticImports || '[]')) {
        if (!await addDependency(mod, specifier, 'import-statement', false)) complete = false;
      }
      for (const request of JSON.parse(transpiled.requires || '[]')) {
        if (!await addDependency(mod, request.specifier, 'require-call', request.handled)) complete = false;
      }
      for (const request of JSON.parse(transpiled.dynamicImports || '[]')) {
        if (!await addDependency(mod, request.specifier, 'dynamic-import', request.handled)) complete = false;
      }
      return complete ? mod : null;
    }

    // 1. Load the module graph of every entrypoint.
    const entries = [];
    try {
      for (const raw of rawEntrypoints) {
        let entry = await runResolveHooks(raw, '', 'file', 'entry-point');
        if (entry && entry.external) {
          logError(`The entry point "${raw}" cannot be marked as external`);
          return failBuild();
        }
        if (!entry) {
          entry = { path: resolveVirtual(raw, '') || path.resolve(cwd, raw), namespace: 'file' };
          if (!virtualFiles.has(entry.path) && !fs.existsSync(entry.path)) {
            const found = nativeResolvePath(isRelativeOrAbsolute(raw) ? raw : `./${raw}`, path.join(cwd, '[entry]'), true);
            if (found) entry.path = found;
          }
        } else if (entry.namespace === 'file') {
          entry.path = path.resolve(cwd, entry.path);
        }
        const mod = await loadModule(entry.path, entry.namespace);
        if (!mod) return failBuild();
        if (!entries.some(item => item.mod === mod)) entries.push({ path: entry.path, virtual: entry.namespace !== 'file', mod, user: true });
      }
    } catch (err) {
      if (err instanceof AggregateError && err.logs === logs) throw err;
      logError(err && err.message ? err.message : String(err));
      return failBuild();
    }

    if (!exportClassNames()) return failBuild();

    const filePaths = entries.filter(entry => !entry.virtual).map(entry => entry.path);
    const rootDir = options.root ? path.resolve(cwd, String(options.root)) : commonParentDir(filePaths);

    // A module that statically depends on an async module is async itself.
    for (let changed = true; changed;) {
      changed = false;
      for (const mod of modules) {
        if (mod.topLevelAwait) continue;
        for (const dep of mod.deps.values()) {
          if (dep.external || dep.kind !== 'import-statement' || !modules[dep.id].topLevelAwait) continue;
          mod.topLevelAwait = changed = true;
          break;
        }
      }
    }
    const hasAsync = modules.some(mod => mod.topLevelAwait);
    if (hasAsync && format !== 'esm' && !standalone) {
      logError(`Top-level await is currently not supported with the "${format}" output format`);
      return failBuild();
    }

    // 2. Assign modules to chunks. With splitting, every dynamic import target
    // is an entry of its own, and modules reached by the same set of entries
    // share a chunk.
    function reach(root, followDynamic) {
      const order = [];
      const seen = new Set([root.id]);
      const stack = [{ mod: root, deps: [...root.deps.values()], next: 0 }];
      while (stack.length > 0) {
        const frame = stack[stack.length - 1];
        if (frame.next >= frame.deps.length) {
          order.push(frame.mod);
          stack.pop();
          continue;
        }
        const dep = frame.deps[frame.next++];
        if (dep.external || seen.has(dep.id) || (dep.kind === 'dynamic-import' && !followDynamic)) continue;
        seen.add(dep.id);
        const mod = modules[dep.id];
        stack.push({ mod, deps: [...mod.deps.values()], next: 0 });
      }
      return order;
    }

    const chunks = [];
    function addChunk(fields) {
      const chunk = Object.assign({ index: chunks.length, entry: null, modules: [], needs: [], refs: new Set(), relPath: '', code: '' }, fields);
      chunks.push(chunk);
      return chunk;
    }
    if (splitting) {
      const reachable = new Set();
      for (const entry of entries) for (const mod of reach(entry.mod, true)) reachable.add(mod);
      for (const mod of reachable) {
        for (const dep of mod.deps.values()) {
          if (dep.external || dep.kind !== 'dynamic-import') continue;
          const child = modules[dep.id];
          if (!entries.some(entry => entry.mod === child)) entries.push({ path: child.path, virtual: child.namespace !== 'file', mod: child, user: false });
        }
      }
    }
    for (const entry of entries) {
      entry.modules = reach(entry.mod, !splitting);
      if (entry.user && (entry.mod.css || typeof entry.mod.html === 'string')) continue;
      entry.chunk = addChunk({ entry });
    }
    let runtimeChunk = null;
    if (!splitting) {
      for (const chunk of chunks) chunk.modules = chunk.entry.modules;
    } else if (chunks.length > 0) {
      const owners = new Map();
      for (const chunk of chunks) {
        for (const mod of chunk.entry.modules) {
          if (!owners.has(mod)) owners.set(mod, []);
          owners.get(mod).push(chunk);
        }
      }
      const shared = new Map();
      const entryCount = chunks.length;
      for (const [mod, users] of owners) {
        if (users.length === 1) { users[0].modules.push(mod); continue; }
        const key = users.map(chunk => chunk.index).join(',');
        if (!shared.has(key)) {
          const chunk = addChunk({});
          shared.set(key, chunk);
          for (const user of users) user.needs.push(chunk);
        }
        shared.get(key).modules.push(mod);
      }
      if (entryCount > 1) runtimeChunk = addChunk({ runtime: true });
    }

    // 3. Name assets, then generate chunk text with placeholders for paths that
    // depend on other chunks' hashes.
    const claims = new Map();
    function claimPath(relPath, source, kind, template) {
      if (!claims.has(relPath)) claims.set(relPath, []);
      claims.get(relPath).push({ source, kind, template });
      return relPath;
    }
    function reportSharedPaths() {
      const shared = [...claims].filter(([, users]) => users.length > 1);
      if (shared.length === 0) return;
      logError(`Multiple files share the same output path\n${shared.map(([relPath, users]) => `  ./${relPath}:\n${users.map(user => `    from input ${user.source}\n`).join('')}`).join('')}`);
      for (const kind of ['entry', 'chunk', 'asset']) {
        const user = shared.flatMap(([, users]) => users.slice(1)).find(item => item.kind === kind);
        if (!user) continue;
        const advice = user.template.includes('[hash]') ? '; these inputs produce identical content' : ", consider adding '[hash]' to make filenames unique";
        logs.push(makeBuildLog('note', `${kind} naming is './${user.template.replace(/^\.\//, '')}'${advice}`));
      }
    }
    function dirFromRoot(file) {
      const relative = path.dirname(path.relative(rootDir, file)).replace(/\\/g, '/');
      return relative === '.' ? '' : relative.replace(/(^|\/)\.\.(?=\/|$)/g, '$1_.._');
    }
    for (const asset of assets) {
      const parsed = path.parse(asset.source);
      asset.relPath = claimPath(formatNaming(assetNaming, {
        dir: dirFromRoot(asset.source), name: parsed.name, ext: parsed.ext.slice(1), hash: asset.hash,
      }), path.relative(cwd, asset.source).replace(/\\/g, '/'), 'asset', assetNaming);
    }

    function depsLiteral(mod, chunk, externals) {
      const items = [];
      for (const [specifier, dep] of mod.deps) {
        const key = JSON.stringify(specifier);
        if (dep.external) {
          const alias = dep.specifier === specifier ? '' : `x:${JSON.stringify(dep.specifier)}`;
          if (dep.kind === 'dynamic-import') {
            if (alias) items.push(`${key}:{${alias}}`);
          } else if (dep.kind === 'import-statement' && format === 'esm') {
            if (!externals.has(dep.specifier)) externals.set(dep.specifier, `__ext_${externals.size}`);
            items.push(`${key}:{e:${externals.get(dep.specifier)}${alias ? `,${alias}` : ''}}`);
          } else {
            items.push(`${key}:{r:${JSON.stringify(dep.specifier)}}`);
          }
          continue;
        }
        let extra = '';
        if (dep.kind === 'dynamic-import') {
          extra = ',d:1';
          const owner = splitting && entries.find(entry => entry.mod.id === dep.id);
          if (owner && owner.chunk && owner.chunk !== chunk && !chunk.modules.includes(owner.mod)) {
            chunk.refs.add(owner.chunk);
            extra += `,c:function(){return import("${chunkToken(owner.chunk)}")}`;
          }
        }
        items.push(`${key}:{i:${dep.id}${extra}}`);
      }
      return `{${items.join(',')}}`;
    }

    function environmentLiteral(chunk) {
      const usesMeta = chunk.modules.some(mod => mod.usesMeta);
      if (format === 'esm') {
        const meta = usesMeta ? 'import.meta' : '{}';
        const names = usesMeta ? 'f:import.meta.filename||import.meta.path||"",d:import.meta.dirname||import.meta.dir||""' : 'f:"",d:""';
        return `{m:${meta},${names},i:function(s){return import(s)},r:${chunk.needsRequire ? '__require' : 'function(s){if(typeof require==="function")return require(s);throw new Error("Cannot require external module: "+s)}'}}`;
      }
      if (format === 'cjs') {
        const main = standalone ? 'true' : 'typeof require!=="undefined"&&require.main===module';
        return `{m:{url:"file://"+__filename,path:__filename,filename:__filename,file:__filename.slice(__dirname.length+1),dir:__dirname,dirname:__dirname,env:typeof process!=="undefined"?process.env:{},main:${main},require:require},f:__filename,d:__dirname,i:function(s){return Promise.resolve().then(function(){return __importStar(require(s))})},r:require}`;
      }
      return '{m:{url:typeof location!=="undefined"?location.href:""},f:"",d:"",i:function(s){return import(s)},r:function(s){if(typeof require==="function")return require(s);throw new Error("Cannot require external module: "+s)}}';
    }

    // Names and star re-exports visible to importers of an ESM entry.
    function collectExports(root) {
      const names = new Set();
      const stars = new Set();
      const visited = new Set();
      (function visit(mod, isRoot) {
        if (visited.has(mod)) return;
        visited.add(mod);
        for (const name of mod.exportNames) if (isRoot || name !== 'default') names.add(name);
        for (const specifier of mod.starExports) {
          const dep = mod.deps.get(specifier);
          if (!dep) continue;
          if (dep.external) stars.add(dep.specifier);
          else visit(modules[dep.id], false);
        }
      })(root, true);
      return { names: [...names], stars: [...stars] };
    }

    function emitExports(writer, mod) {
      const { names, stars } = collectExports(mod);
      for (const specifier of stars) writer.push(`export * from ${JSON.stringify(specifier)};`);
      const specifiers = [];
      names.forEach((name, index) => {
        if (name === 'default') return;
        writer.push(`var __exp_${index} = __entry[${JSON.stringify(name)}];`);
        specifiers.push(`__exp_${index} as ${IDENT_RE.test(name) ? name : JSON.stringify(name)}`);
      });
      if (specifiers.length > 0) writer.push(`export { ${specifiers.join(', ')} };`);
      if (names.includes('default') || !mod.esModule) writer.push(mod.esModule ? 'export default __entry.default;' : 'export default __entry;');
      return names;
    }

    const compact = text => (doMinify ? minifyWhitespace(text) : text);

    function generateChunk(chunk) {
      const writer = makeChunkWriter();
      chunk.writer = writer;
      const entry = chunk.entry;
      const isUserEntry = !!(entry && entry.user);
      if (isUserEntry && entry.mod.shebang) writer.push(entry.mod.shebang.replace(/\r?\n$/, ''));
      if (banner) writer.push(banner);
      if (chunk.runtime) {
        writer.push(compact(emitRuntime(format, hasAsync)));
        writer.push(`export { ${runtimeExportNames(hasAsync)} };`);
        if (footer) writer.push(footer);
        return;
      }
      chunk.needsRequire = format === 'esm' && target !== 'browser' && chunk.modules.some(mod => mod.usesRequire);
      const externals = new Map();
      const depsByModule = chunk.modules.map(mod => depsLiteral(mod, chunk, externals));
      if (format === 'esm') {
        if (runtimeChunk) {
          chunk.refs.add(runtimeChunk);
          writer.push(`import { ${runtimeExportNames(hasAsync)} } from "${chunkToken(runtimeChunk)}";`);
        }
        for (const needed of chunk.needs) {
          chunk.refs.add(needed);
          writer.push(`import "${chunkToken(needed)}";`);
        }
        for (const [specifier, name] of externals) writer.push(`import * as ${name} from ${JSON.stringify(specifier)};`);
        if (chunk.needsRequire) {
          writer.push('import { createRequire as __createRequire } from "node:module";');
          writer.push('var __require = __createRequire(import.meta.url);');
        }
      } else {
        if (format === 'iife') writer.push('(function() {');
        writer.push('"use strict";');
      }
      if (!runtimeChunk) writer.push(compact(emitRuntime(format, hasAsync)));
      writer.push(`var __env = ${environmentLiteral(chunk)};`);
      if (chunk.modules.length > 0) {
        writer.push('__reg({');
        chunk.modules.forEach((mod, index) => {
          const parameters = ['exports', 'require', mod.moduleBinding || 'module', '__filename', '__dirname',
            mod.metaBinding || '__home_meta', mod.importBinding || '__home_imp', mod.dynamicImportBinding || '__home_dyn'];
          writer.push(`${mod.id}:[${depsByModule[index]},${mod.esModule ? 1 : 0},${mod.topLevelAwait ? 1 : 0},${mod.topLevelAwait ? 'async ' : ''}function(${parameters.join(',')}){`);
          // The block lets a module declare names its function has as parameters.
          if (mod.esModule) writer.push('"use strict";{');
          writer.pushModule(mod);
          writer.push(mod.esModule ? '}}],' : '}],');
        });
        writer.push('}, __env);');
      }
      if (isUserEntry) {
        const id = entry.mod.id;
        writer.push(`__e[${id}] = __env.m;`);
        const load = entry.mod.topLevelAwait ? `await __loadAsync(${id})` : `__load(${id})`;
        if (format === 'esm') {
          writer.push(`var __entry = ${load};`);
          chunk.exports = emitExports(writer, entry.mod);
        } else {
          writer.push(format === 'cjs' ? `module.exports = ${load};` : `${load};`);
        }
      }
      if (format === 'iife') writer.push('})();');
      if (footer) writer.push(footer);
    }

    for (const chunk of chunks) {
      generateChunk(chunk);
      chunk.code = chunk.writer.toString();
      chunk.isolatedHash = contentHash(chunk.code);
    }
    for (const chunk of chunks) {
      // Chunks can import each other in cycles, so a chunk's hash covers the
      // isolated content of everything it can reach rather than final paths.
      const seen = new Set([chunk]);
      for (const item of seen) for (const ref of item.refs) seen.add(ref);
      const usedAssets = assets.filter(asset => [...seen].some(item => item.code.includes(assetToken(asset))));
      chunk.hash = contentHash([...seen].map(item => item.isolatedHash).concat(usedAssets.map(asset => asset.relPath)).join('\n'));
    }
    for (const chunk of chunks) {
      const entry = chunk.entry;
      if (entry && entry.user) {
        const name = path.parse(entry.path).name;
        const dir = entry.virtual ? '' : dirFromRoot(entry.path);
        chunk.relPath = claimPath(formatNaming(entryNaming, { dir, name, ext: 'js', hash: chunk.hash }), moduleLabel(entry.mod), 'entry', entryNaming);
      } else {
        chunk.relPath = claimPath(formatNaming(chunkNaming, { dir: '', name: 'chunk', ext: 'js', hash: chunk.hash }), entry ? moduleLabel(entry.mod) : `chunk ${chunk.index}`, 'chunk', chunkNaming);
      }
    }

    function linkTo(fromRelPath, toRelPath, escape) {
      let link = publicPath + toRelPath;
      if (!publicPath) {
        link = path.relative(path.dirname(`/${fromRelPath}`), `/${toRelPath}`).replace(/\\/g, '/');
        if (!link.startsWith('.')) link = `./${link}`;
      }
      return escape ? JSON.stringify(link).slice(1, -1) : link;
    }
    function resolveTokens(text, fromRelPath) {
      return text.replace(/@@HOME_(CHUNK|ASSET)_(\d+)@@/g, (_, kind, index) =>
        linkTo(fromRelPath, (kind === 'CHUNK' ? chunks : assets)[Number(index)].relPath, true));
    }
    const outputPath = relPath => (outdir ? path.resolve(outdir, relPath) : `./${relPath}`);

    // 4. Stylesheets.
    const minifyAny = doMinify || !!(minifyOpt && typeof minifyOpt === 'object' && (minifyOpt.syntax || minifyOpt.identifiers));
    function generateStylesheet(sheets) {
      const { list, files, roots } = stylesheetFiles(sheets);
      const answer = askStylesheets({ op: 'link', target, minify_whitespace: doMinify, minify: minifyAny, roots, files });
      return reportStylesheets(list, answer) ? '' : answer.code;
    }
    // Asset paths go into quoted or, when minified, bare `url()`s.
    function resolveStylesheetTokens(text, fromRelPath) {
      return text.replace(/(url\()?@@HOME_ASSET_(\d+)@@/g, (_, bare, index) => {
        const link = linkTo(fromRelPath, assets[Number(index)].relPath, true);
        return bare ? bare + link.replace(/[\s"'()\\]/g, '\\$&') : link.replace(/["\\]/g, '\\$&');
      });
    }

    // 5. Collect outputs: chunks, then source maps, then other files
    // (OutputFileListBuilder in Bun).
    const chunkOutputs = [];
    const mapOutputs = [];
    const fileOutputs = [];
    const pending = [];
    const meta = { inputs: {}, outputs: {} };
    const metaPath = file => path.relative(cwd, path.resolve(cwd, file)).replace(/\\/g, '/');
    const inputName = mod => (mod.namespace === 'file' ? metaPath(mod.path) : `${mod.namespace}:${mod.path}`);

    function emitFile(list, relPath, contents, fields) {
      const bytes = typeof contents === 'string' ? Buffer.from(contents, 'utf8') : contents;
      const file = outputPath(relPath);
      if (outdir) pending.push([file, bytes]);
      const artifact = makeBuildArtifact(Object.assign({ path: file, size: bytes.length, read: () => bytes }, fields));
      list.push(artifact);
      return artifact;
    }

    for (const chunk of chunks) {
      const file = outputPath(chunk.relPath);
      let code = resolveTokens(chunk.code, chunk.relPath);
      let map = null;
      if (wantMap && !chunk.runtime) {
        const json = makeSourcemapJson(path.resolve(cwd, file), chunk.writer.placed);
        if (sourcemapOpt === 'inline' || sourcemapOpt === 'both') {
          code += `//# sourceMappingURL=data:application/json;base64,${Buffer.from(json, 'utf8').toString('base64')}\n`;
        } else if (sourcemapOpt === 'linked') {
          code += `//# sourceMappingURL=${publicPath ? `${publicPath}${chunk.relPath}` : path.basename(file)}.map\n`;
        }
        if (sourcemapOpt !== 'inline') {
          map = emitFile(mapOutputs, claimPath(`${chunk.relPath}.map`, 'source map', '', ''), json, {
            kind: 'sourcemap', loader: 'file', hash: contentHash(json), type: 'application/json;charset=utf-8',
          });
        }
      }
      const isEntry = !!(chunk.entry && chunk.entry.user);
      emitFile(chunkOutputs, chunk.relPath, code, {
        kind: isEntry ? 'entry-point' : 'chunk', loader: isEntry ? chunk.entry.mod.loader : 'js', hash: chunk.hash, sourcemap: map,
        type: 'text/javascript;charset=utf-8',
      });
      meta.outputs[metaPath(outdir ? file : chunk.relPath)] = {
        bytes: Buffer.byteLength(code, 'utf8'),
        inputs: Object.fromEntries(chunk.modules.map(mod => [inputName(mod), { bytesInOutput: Buffer.byteLength(mod.code, 'utf8') }])),
        imports: [...chunk.refs].map(ref => ({
          path: metaPath(outdir ? outputPath(ref.relPath) : ref.relPath),
          kind: ref === runtimeChunk || chunk.needs.includes(ref) ? 'import-statement' : 'dynamic-import',
        })),
        exports: chunk.exports || [],
        ...(chunk.entry ? { entryPoint: inputName(chunk.entry.mod) } : {}),
      };
    }

    const sharedStylesheets = new Set();
    for (const entry of entries) {
      const parsed = path.parse(entry.path);
      const nameFields = { dir: entry.virtual ? '' : dirFromRoot(entry.path), name: parsed.name };
      if (entry.user && typeof entry.mod.html === 'string') {
        const hash = contentHash(entry.mod.html);
        emitFile(chunkOutputs, claimPath(formatNaming(entryNaming, { ...nameFields, ext: 'html', hash }), moduleLabel(entry.mod), 'entry', entryNaming), entry.mod.html, {
          kind: 'entry-point', loader: 'html', hash, type: 'text/html;charset=utf-8',
        });
        continue;
      }
      const sheets = entry.modules.filter(mod => mod.css);
      if (sheets.length === 0) continue;
      // Scripts that load the same stylesheets share one file.
      if (!entry.mod.css) {
        const key = sheets.map(mod => mod.id).join(',');
        if (sharedStylesheets.has(key)) continue;
        sharedStylesheets.add(key);
      }
      const text = generateStylesheet(sheets);
      const hash = contentHash(text);
      const relPath = claimPath(entry.user
        ? formatNaming(entryNaming, { ...nameFields, ext: 'css', hash })
        : formatNaming(chunkNaming, { dir: '', name: 'chunk', ext: 'css', hash }), moduleLabel(entry.mod), ...(entry.user ? ['entry', entryNaming] : ['chunk', chunkNaming]));
      emitFile(chunkOutputs, relPath, resolveStylesheetTokens(text, relPath), { kind: 'asset', loader: 'css', hash, type: 'text/css;charset=utf-8' });
    }
    for (const asset of assets) {
      emitFile(fileOutputs, asset.relPath, asset.bytes, { kind: 'asset', loader: 'file', hash: asset.hash, type: mimeTypeOf(asset.source) });
    }
    reportSharedPaths();
    if (logs.some(log => log.level === 'error')) return failBuild();

    try {
      for (const [file, bytes] of pending) {
        fs.mkdirSync(path.dirname(file), { recursive: true });
        fs.writeFileSync(file, bytes);
      }
    } catch (err) {
      logError(`Failed to write output: ${err && err.message ? err.message : String(err)}`);
      return failBuild();
    }

    const result = { success: true, outputs: [...chunkOutputs, ...mapOutputs, ...fileOutputs], logs };
    if (options.metafile) {
      for (const mod of modules) {
        meta.inputs[inputName(mod)] = {
          bytes: mod.bytes,
          imports: [...mod.deps].map(([specifier, dep]) => (dep.external
            ? { path: dep.specifier, kind: dep.kind, external: true }
            : { path: inputName(modules[dep.id]), kind: dep.kind, original: specifier })),
          ...(mod.esModule ? { format: 'esm' } : mod.loader === 'js' || mod.loader === 'jsx' || mod.loader === 'ts' || mod.loader === 'tsx' ? { format: 'cjs' } : {}),
        };
      }
      result.metafile = meta;
      const file = typeof options.metafile === 'string' ? options.metafile : options.metafile.json;
      if (options.metafile.markdown) throw unsupported('Bun.build({ metafile: { markdown } }) is not implemented');
      if (typeof file === 'string' && file) {
        const destination = path.resolve(outdir || cwd, file);
        fs.mkdirSync(path.dirname(destination), { recursive: true });
        fs.writeFileSync(destination, JSON.stringify(meta), 'utf8');
      }
    }
    try {
      for (const cb of onEndCbs) await cb(result);
      for (const cb of onDisposeCbs) await cb();
    } catch (err) {
      logError(err && err.message ? err.message : String(err));
      return failBuild();
    }
    return result;
  }

  globalThis.Bun.build = bunBuild;
})();
