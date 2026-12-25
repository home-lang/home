// Snapshot storage for `home test`, after Bun's test_runner/snapshot.zig:
// `__snapshots__/<file>.snap`, and values written into the test file itself.
globalThis.__home_tool_snapshots_factory = function(host) {
  'use strict';
  const header = '// Bun Snapshot v1, https://bun.sh/docs/test/snapshots\n';
  const counts = new Map();
  const inlineWrites = [];
  const totals = { added: 0, passed: 0, failed: 0 };
  let store = null;

  // ---- Values as text ----
  // Follows the output of Bun's pretty_format.zig, irregularities included:
  // committed snapshot files hold exactly this text.
  const indentation = depth => '  '.repeat(depth);
  function functionText(value) {
    if (value.mock && typeof value.mock === 'object' && Array.isArray(value.mock.calls)) return '[class Function]';
    const kind = Object.getPrototypeOf(value);
    const constructorName = kind && kind.constructor && kind.constructor.name;
    if (/^(?:Async|Generator|AsyncGenerator)Function$/.test(constructorName)) return `[Function: ${constructorName}]`;
    const name = typeof value.name === 'string' ? value.name.replace(/^(?:bound )+/, '') : '';
    if (host.types.isProxy(value)) return '[Function]';
    const source = Function.prototype.toString.call(value);
    if (/^class\b/.test(source)) {
      const written = /^class\s+(?!extends\b)([^\s{]+)/.exec(source);
      return written ? `[class ${written[1]}]` : '[class]';
    }
    // A name the engine inferred from an assignment is not shown.
    const named = name !== '' && (source.includes('[native code]') || value.name !== name ||
      source.startsWith(`${name}(`) || /^function\s*([^\s(]*)/.exec(source)?.[1] === name);
    return named ? `[Function: ${name}]` : '[Function]';
  }
  const wrap = (text, depth) => depth === 0 ? `\n${text}\n` : text;
  function objectText(value, depth, seen) {
    const prototype = Object.getPrototypeOf(value);
    const own = prototype && Object.getOwnPropertyDescriptor(prototype, 'constructor');
    let name = own && typeof own.value === 'function' && !Object.hasOwn(value, 'constructor') ? own.value.name : '';
    if (name === 'Object') name = '';
    const label = key => typeof key === 'symbol' ? key.description || '' : key;
    const keys = Reflect.ownKeys(value).filter(key => key !== 'constructor' && key !== Symbol.toStringTag)
      .sort((a, b) => label(a) < label(b) ? -1 : label(a) > label(b) ? 1 : 0);
    const tag = value[Symbol.toStringTag];
    if (typeof tag === 'string' && tag !== '' && name === '' && prototype === Object.prototype) name = tag;
    if (keys.length === 0) return name ? `${name} {}` : '{}';
    let out = name ? `${name} {\n` : '{\n';
    for (const key of keys) {
      const descriptor = Object.getOwnPropertyDescriptor(value, key);
      const text = descriptor && (descriptor.get || descriptor.set) ? '[native code]' : valueText(value[key], depth + 1, seen);
      out += `${indentation(depth + 1)}${typeof key === 'symbol' ? `[${symbolText(key)}]` : JSON.stringify(key)}: ${text},\n`;
    }
    out = wrap(`${out}${indentation(depth)}}`, depth);
    return typeof tag === 'string' && tag !== '' ? `${tag} ${out}` : out;
  }
  const symbolText = value => value.description ? `Symbol(${value.description})` : 'Symbol';
  const listText = (prefix, items, depth) => items.length === 0
    ? `${prefix}[]`
    : wrap(`${prefix}[\n${items.map(item => `${indentation(depth + 1)}${item},\n`).join('')}${indentation(depth)}]`, depth);

  function valueText(value, depth, seen) {
    switch (typeof value) {
      case 'undefined': return 'undefined';
      case 'boolean': return String(value);
      case 'number': return Object.is(value, -0) ? '-0' : String(value);
      case 'bigint': return `${value}n`;
      case 'symbol': return symbolText(value);
      case 'function': return functionText(value);
      case 'string': {
        const text = value.replace(/\r\n?/g, '\n');
        return text.includes('\n') ? `\n"${text}"\n` : `"${text}"`;
      }
    }
    if (value === null) return 'null';
    if (seen.has(value)) return '[Circular]';
    seen.add(value);
    try {
      return referenceText(value, depth, seen);
    } finally {
      seen.delete(value);
    }
  }
  function referenceText(value, depth, seen) {
    const { types } = host;
    const matcher = host.asymmetric(value);
    if (matcher) return matcher.label + (Object.hasOwn(matcher, 'value') ? ` ${valueText(matcher.value, depth, seen)}` : '');
    if (types.isProxy(value) || types.isArgumentsObject(value) || value instanceof URLSearchParams) {
      const plain = value instanceof URLSearchParams ? value.toJSON() : value;
      return depth === 0 ? JSON.stringify(plain) : JSON.stringify(plain, null, 1);
    }
    if (Array.isArray(value)) return listText('', Array.from(value, item => valueText(item, depth + 1, seen)), depth);
    if (types.isRegExp(value)) return String(value);
    if (types.isDate(value)) return Number.isNaN(value.getTime()) ? 'ul' : value.toISOString();
    const constructorName = value.constructor && typeof value.constructor === 'function' ? value.constructor.name : '';
    if (value instanceof Error && constructorName !== 'DOMException') {
      return value.message ? `[${constructorName || 'Error'}: ${value.message}]` : `[${constructorName || 'Error'}]`;
    }
    if (globalThis.Buffer.isBuffer(value)) return valueText({ data: Array.from(value), type: 'Buffer' }, depth, new Set());
    if (ArrayBuffer.isView(value) || types.isAnyArrayBuffer(value)) {
      const view = types.isAnyArrayBuffer(value) ? new Uint8Array(value)
        : types.isDataView(value) ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength) : value;
      const name = types.isAnyArrayBuffer(value) ? 'ArrayBuffer' : types.isDataView(value) ? 'DataView'
        : Reflect.getOwnPropertyDescriptor(Object.getPrototypeOf(Uint8Array.prototype), Symbol.toStringTag).get.call(value);
      return listText(`${name} `, Array.from(view, item => Object.is(item, -0) ? '-0' : String(item)), depth);
    }
    if (types.isSet(value)) {
      const lead = indentation(depth);
      if (value.size === 0) return `${lead}Set {}`;
      let out = `${lead}\nSet {\n`;
      for (const item of value) out += `${indentation(depth + 1)}${valueText(item, depth + 1, seen)},\n`;
      return `${out}${lead}}\n`;
    }
    if (types.isMap(value)) {
      if (value.size === 0) return 'Map {}';
      let out = '\nMap {\n';
      for (const [key, item] of value) out += `${indentation(depth + 1)}${valueText(key, depth + 1, seen)} => ${valueText(item, depth + 1, seen)},\n`;
      return `${out}${indentation(depth)}}\n`;
    }
    if (value instanceof Blob) return globalThis.Bun.inspect(value);
    if (value instanceof FormData) return 'FormData (entries) {}';
    if (value instanceof Response || value instanceof Request) {
      const text = globalThis.Bun.inspect(value).replace(/\n/g, `\n${indentation(depth)}`);
      return value instanceof Response ? `${text}Response {}` : text;
    }
    if (types.isStringObject(value)) {
      const units = String(value).split('');
      return units.length === 0 ? 'String {}' : wrap(`String {\n${units.map((unit, i) => `${indentation(depth + 1)}"${i}": ${valueText(unit, depth + 1, seen)},\n`).join('')}${indentation(depth)}}`, depth);
    }
    return objectText(value, depth, seen);
  }
  const format = value => valueText(value, 0, new Set());

  const escapes = { '\\': '\\\\', '`': '\\`', '\r': '\\r', '\b': '\\b', '\f': '\\f', '\v': '\\v' };
  const escapeTemplate = text => text
    .replace(/[\\`\r\b\f\v]/g, ch => escapes[ch])
    .replace(/\$\{/g, '\\${')
    .replace(/[\u2028\u2029\ufeff]/g, ch => `\\u${ch.charCodeAt(0).toString(16).toUpperCase()}`)
    // eslint-disable-next-line no-control-regex
    .replace(/[\u0000-\u0007\u000e-\u001f\u007f]/g, ch => `\\x${ch.charCodeAt(0).toString(16).toUpperCase().padStart(2, '0')}`);

  const nextName = (name, hint) => {
    const base = hint ? `${name}: ${hint}` : name;
    const count = (counts.get(base) || 0) + 1;
    counts.set(base, count);
    return `${base} ${count}`;
  };

  function open() {
    if (store) return store;
    const { fs, path } = host.modules();
    const file = path.join(path.dirname(host.testFile()), '__snapshots__', `${path.basename(host.testFile())}.snap`);
    store = { file, text: header, values: new Map(), dirty: host.update() && fs.existsSync(file) };
    if (!host.update() && fs.existsSync(file)) {
      store.text = fs.readFileSync(file, 'utf8');
      const values = Object.create(null);
      try {
        new Function('exports', store.text)(values);
      } catch (error) {
        throw new Error(`Failed to parse snapshot file ${file}: ${error.message}`);
      }
      for (const name of Object.keys(values)) store.values.set(name, String(values[name]).replace(/\r\n/g, '\n'));
    }
    return store;
  }

  /** Compares with the stored value, or stores a new one. Returns the mismatch, if any. */
  function match(name, hint, value) {
    const snapshots = open();
    const key = nextName(name, hint);
    const expected = snapshots.values.get(key);
    if (expected !== undefined) {
      if (expected === value) {
        totals.passed++;
        return null;
      }
      totals.failed++;
      return { expected, value };
    }
    if (host.isCI() && !host.update()) {
      return { message: `Snapshot creation is disabled in CI environments unless --update-snapshots is used\nTo override, set the environment variable CI=false.\n\nSnapshot name: "${key}"\nReceived: ${value}` };
    }
    snapshots.values.set(key, value);
    snapshots.text += `\nexports[\`${escapeTemplate(key)}\`] = \`${escapeTemplate(value)}\`;\n`;
    snapshots.dirty = true;
    totals.added++;
    return null;
  }

  /** Bun's trimLeadingWhitespaceForInlineSnapshot. */
  function trimInline(text) {
    const untouched = { text, start: null, end: null };
    const newline = text.indexOf('\n');
    if (newline === -1 || /[^ \t]/.test(text.slice(0, newline))) return untouched;
    const lines = text.slice(newline + 1).split('\n');
    const indent = /^[ \t]*/.exec(lines[0])[0];
    const giveUp = { text, start: indent, end: indent };
    if (indent === '' || lines.length < 2) return giveUp;
    const last = lines.pop();
    if (/[^ \t]/.test(last)) return giveUp;
    const trimmed = [];
    for (const line of lines) {
      const own = /^[ \t]*/.exec(line)[0].length;
      if (own < indent.length && own < line.length) return giveUp;
      trimmed.push(line.slice(Math.min(own, indent.length)));
    }
    return { text: `\n${trimmed.join('\n')}\n`, start: indent, end: last };
  }

  function matchInline(name, matcher, expected, value, hasMatchers, at) {
    nextName(name, '');
    const trimmed = expected === undefined ? null : trimInline(expected.replace(/\r\n/g, '\n'));
    if (trimmed && trimmed.text === value) {
      totals.passed++;
      return null;
    }
    if (trimmed && !host.update()) {
      totals.failed++;
      return { expected: trimmed.text, value };
    }
    if (host.isCI() && !host.update()) {
      return { message: `expect(received).${matcher}()\n\nMatcher error: Inline snapshot creation is disabled in CI environments unless --update-snapshots is used.\nTo override, set the environment variable CI=false.\n\nReceived: ${value}` };
    }
    if (at === null || at.file !== host.testFile()) {
      return { message: `expect(received).${matcher}()\n\nMatcher error: Inline snapshot matchers must be called from the test file:\n  Expected to be called from file: "${host.testFile()}"\n  ${matcher} called from file: "${at === null ? '' : at.file}"\n` };
    }
    if (trimmed) totals.passed++;
    inlineWrites.push({ ...at, matcher, value, hasMatchers, added: !trimmed, start: trimmed && trimmed.start, end: trimmed && trimmed.end });
    return null;
  }

  // ---- Writing values into the test file ----
  /** The end of the string, template, comment or bracketed group at `at`. */
  function skipToken(source, at) {
    const ch = source[at];
    if (ch === '"' || ch === "'") {
      let end = at + 1;
      while (end < source.length && source[end] !== ch) end += source[end] === '\\' ? 2 : 1;
      return end + 1;
    }
    if (ch === '`') {
      let end = at + 1;
      while (end < source.length && source[end] !== '`') {
        if (source[end] === '\\') end += 2;
        else if (source.startsWith('${', end)) end = skipToken(source, end + 1);
        else end++;
      }
      return end + 1;
    }
    if (source.startsWith('//', at)) {
      const end = source.indexOf('\n', at);
      return end === -1 ? source.length : end;
    }
    if (source.startsWith('/*', at)) {
      const end = source.indexOf('*/', at + 2);
      return end === -1 ? source.length : end + 2;
    }
    if (ch === '(' || ch === '[' || ch === '{') {
      let end = at + 1;
      while (end < source.length && !')]}'.includes(source[end])) end = skipToken(source, end);
      return end + 1;
    }
    return at + 1;
  }
  const skipSpace = (source, at) => {
    for (;;) {
      while (at < source.length && /\s/.test(source[at])) at++;
      if (!source.startsWith('//', at) && !source.startsWith('/*', at)) return at;
      at = skipToken(source, at);
    }
  };
  const isStringLiteral = text => /^(?:'[^]*'|"[^]*"|`[^]*`)$/.test(text) && skipToken(text, 0) === text.length && !(text[0] === '`' && /(?:^|[^\\])\$\{/.test(text));

  /** The arguments of the call whose `(` is at `open`. */
  function parseCall(source, open) {
    const args = [];
    let at = skipSpace(source, open + 1);
    while (at < source.length && source[at] !== ')') {
      const start = at;
      let end = at;
      while (at < source.length && source[at] !== ',' && source[at] !== ')') {
        const space = skipSpace(source, at);
        if (space !== at) { at = space; continue; }
        at = end = skipToken(source, at);
      }
      args.push({ start, end });
      if (source[at] === ',') at = skipSpace(source, at + 1);
    }
    return { args, close: at };
  }

  function locate(source, lineStarts, write) {
    const pattern = new RegExp(`\\b${write.matcher}\\s*\\(`, 'g');
    const lineStart = lineStarts[write.line - 1];
    if (lineStart === undefined) return null;
    const target = lineStart + write.column - 1;
    let best = null;
    for (const found of source.matchAll(pattern)) {
      // The position is the call's: the matcher's name, or somewhere before it in the same expression.
      const end = found.index + found[0].length - 1;
      if (end < target) continue;
      best = { name: found.index, open: end };
      break;
    }
    return best;
  }

  function writeInline() {
    if (inlineWrites.length === 0) return;
    const { fs } = host.modules();
    const file = host.testFile();
    const source = fs.readFileSync(file, 'utf8');
    const lineStarts = [0];
    for (let i = 0; i < source.length; i++) if (source[i] === '\n') lineStarts.push(i + 1);
    const failure = message => new Error(`Failed to update inline snapshot: ${message}\n    at ${file}`);
    const edits = new Map();
    for (const write of inlineWrites) {
      const call = locate(source, lineStarts, write);
      if (!call) throw failure(`Could not find '${write.matcher}' at Ln ${write.line}, Col ${write.column}`);
      const known = edits.get(call.open);
      if (known) {
        if (known.value !== write.value) throw failure(`Multiple inline snapshots on the same line must all have the same value:\n${host.diff(known.value, write.value)}`);
        continue;
      }
      const { args, close } = parseCall(source, call.open);
      if (args.some(arg => source.startsWith('...', arg.start))) throw failure('Spread is not allowed');
      const position = write.hasMatchers ? 1 : 0;
      if (write.hasMatchers && args.length === 0) throw failure('Snapshot has matchers and yet has no arguments');
      if (args.length > position + 1) throw failure(write.hasMatchers ? 'Snapshot expects at most two arguments' : 'Snapshot does not have matchers and yet has two arguments');
      const existing = args[position];
      if (existing && !isStringLiteral(source.slice(existing.start, existing.end))) throw failure('Argument must be a string literal');
      const start = existing ? existing.start : write.hasMatchers ? args[0].end : call.open + 1;
      const end = existing ? existing.end : close;
      let { value } = write;
      if (value.startsWith('\n')) {
        const lineStart = source.lastIndexOf('\n', start - 1) + 1;
        const outer = write.start === null ? /^[ \t]*/.exec(source.slice(lineStart, start))[0] : write.start;
        const indent = write.start === null ? `${outer}  ` : outer;
        value = value.replace(/\n(?=[^\n])/g, `\n${indent}`) + (write.end === null ? outer : write.end);
      }
      edits.set(call.open, { start, end, value: write.value, text: `${!existing && write.hasMatchers ? ', ' : ''}\`${escapeTemplate(value)}\``, added: write.added });
    }
    let output = '';
    let at = 0;
    for (const edit of [...edits.values()].sort((a, b) => a.start - b.start)) {
      output += source.slice(at, edit.start) + edit.text;
      at = edit.end;
      if (edit.added) totals.added++;
    }
    fs.writeFileSync(file, output + source.slice(at));
    inlineWrites.length = 0;
  }

  /** Writes what the tests of this file added or changed. */
  function finish() {
    if (store && store.dirty) {
      const { fs, path } = host.modules();
      fs.mkdirSync(path.dirname(store.file), { recursive: true });
      fs.writeFileSync(store.file, store.text);
    }
    writeInline();
    return totals;
  }

  return { format, match, matchInline, finish };
};
