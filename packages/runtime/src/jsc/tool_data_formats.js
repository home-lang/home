// Bun.JSON5, Bun.JSONC and Bun.TOML.
globalThis.__home_tool_data_formats_factory = function() {
  'use strict';
  const isDigit = (c) => c >= '0' && c <= '9';
  const isHex = (c) => isDigit(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
  const startsIdentifier = (c) => (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c === '_' || c === '$' || (c > '\x7f' && /^\p{ID_Start}/u.test(c));
  const continuesIdentifier = (c) => startsIdentifier(c) || isDigit(c) || (c > '\x7f' && /^[\p{ID_Continue}\u200c\u200d]/u.test(c));
  const charAt = (text, at) => { const c = text.codePointAt(at); return c === undefined ? '' : String.fromCodePoint(c); };

  // Input keys become own properties, "__proto__" included.
  function setKey(object, key, value) {
    if (key === '__proto__') Object.defineProperty(object, key, { value, writable: true, enumerable: true, configurable: true });
    else object[key] = value;
  }

  // ---- JSON5, after src/parsers/json5.zig ----
  const SPACES5 = new Set('\t\n\r \v\f\u00a0\ufeff\u2028\u2029\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u202f\u205f\u3000');
  const ESCAPES5 = { b: '\b', f: '\f', n: '\n', r: '\r', t: '\t', v: '\v' };

  function parseJSON5(text) {
    let at = 0;
    let type; // 'eof', 'value', 'name', or the punctuation itself
    let value;
    const fail = (message) => { throw new SyntaxError('JSON5 Parse error: ' + message); };

    function hex4() {
      const digits = /^[0-9a-fA-F]{4}/.exec(text.slice(at, at + 4));
      if (!digits) fail('Invalid unicode escape: expected 4 hex digits');
      at += 4;
      return parseInt(digits[0], 16);
    }
    function readString(quote) {
      let out = '';
      for (let from = ++at; at < text.length;) {
        const c = text[at];
        if (c === quote) {
          out += text.slice(from, at++);
          return out;
        }
        if (c === '\n' || c === '\r') break;
        if (c !== '\\') { at++; continue; }
        out += text.slice(from, at);
        if (++at >= text.length) fail('Unexpected end of input in escape sequence');
        const e = text[at++];
        if (e === '0') {
          if (isDigit(text[at])) fail('Octal escape sequences are not allowed in JSON5');
          out += '\0';
        } else if (e === 'x') {
          if (!isHex(text[at] || '') || !isHex(text[at + 1] || '')) fail('Invalid hex escape');
          out += String.fromCharCode(parseInt(text.slice(at, at += 2), 16));
        } else if (e === 'u') out += String.fromCharCode(hex4());
        else if (isDigit(e)) fail('Octal escape sequences are not allowed in JSON5');
        else if (e === '\r') { if (text[at] === '\n') at++; }
        else if (e !== '\n' && e !== '\u2028' && e !== '\u2029') out += ESCAPES5[e] || e;
        from = at;
      }
      fail('Unterminated string');
    }
    function readNumber() {
      if (text[at] === '0' && (text[at + 1] === 'x' || text[at + 1] === 'X')) {
        const start = at += 2;
        while (isHex(text[at] || '')) at++;
        const digits = text.slice(start, at);
        if (!digits || digits.replace(/^0+/, '').length > 16) fail('Invalid hex number');
        return Number('0x' + digits);
      }
      if (text[at] === '0' && isDigit(text[at + 1] || '')) fail('Leading zeros are not allowed in JSON5');
      const pattern = /(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?/y;
      pattern.lastIndex = at;
      const match = pattern.exec(text);
      if (!match) fail('Invalid number');
      at += match[0].length;
      if (text[at] === 'e' || text[at] === 'E') { if (!/[eE]/.test(match[0])) fail('Invalid number'); }
      return Number(match[0]);
    }
    function word(name) {
      if (!text.startsWith(name, at)) return false;
      const next = text[at + name.length] || '';
      if (next === '\\' || next > '\x7f' || (next && continuesIdentifier(next))) return false;
      at += name.length;
      return true;
    }
    function readName() {
      let out = '';
      for (;;) {
        let c = charAt(text, at);
        const escaped = c === '\\';
        let next = at + c.length;
        if (escaped) {
          if (text[++at] !== 'u') fail('Invalid unicode escape: expected 4 hex digits');
          at++;
          c = String.fromCharCode(hex4());
          next = at;
        }
        if (!(out ? continuesIdentifier(c) : startsIdentifier(c)) || !c) {
          if (!out) fail('Invalid identifier start character');
          return out;
        }
        at = next;
        out += c;
      }
    }
    function scan() {
      for (;;) {
        const c = text[at];
        if (c === undefined || c === '\0') { type = 'eof'; return; }
        if (SPACES5.has(c)) { at++; continue; }
        if (c === '/' && text[at + 1] === '/') {
          at += 2;
          while (at < text.length && !'\n\r\u2028\u2029'.includes(text[at])) at++;
          continue;
        }
        if (c === '/' && text[at + 1] === '*') {
          at = text.indexOf('*/', at + 2) + 2;
          if (at === 1) fail('Unterminated multi-line comment');
          continue;
        }
        if ('{}[]:,'.includes(c)) { at++; type = c; return; }
        if (c === '"' || c === "'") { value = readString(c); type = 'string'; return; }
        if (isDigit(c) || c === '.') { value = readNumber(); type = 'number'; return; }
        if (c === '+' || c === '-') {
          const next = text[++at];
          if (next === undefined || next === '\0') fail('Unexpected end of input');
          if (isDigit(next) || next === '.') value = readNumber();
          else if (word('Infinity')) value = Infinity;
          else if (word('NaN')) value = NaN;
          else fail('Unexpected character');
          if (c === '-') value = -value;
          type = 'number';
          return;
        }
        type = 'literal';
        if (word('true')) { value = true; return; }
        if (word('false')) { value = false; return; }
        if (word('null')) { value = null; return; }
        if (c !== '\\' && !startsIdentifier(charAt(text, at))) fail('Unexpected character');
        value = readName();
        type = 'name';
        return;
      }
    }
    const startsValue = () => type === '{' || type === '[' || type === 'string' || type === 'number' || type === 'literal' || type === 'name';
    function parseValue() {
      let result = value;
      if (type === '{') return parseObject();
      if (type === '[') return parseArray();
      if (type === 'eof') fail('Unexpected end of input');
      if (type === 'name') {
        if (value === 'NaN') result = NaN;
        else if (value === 'Infinity') result = Infinity;
        else fail('Unexpected token');
      } else if (type !== 'string' && type !== 'number' && type !== 'literal') fail('Unexpected token');
      scan();
      return result;
    }
    function separator(close, what) {
      if (type === ',') scan();
      else if (type === 'eof') fail('Unterminated ' + what);
      else if (type !== close) fail(startsValue() ? "Expected ','" : `Expected '${close}'`);
    }
    function parseObject() {
      const object = {};
      scan();
      while (type !== '}') {
        if (type === 'eof') fail('Unexpected end of input');
        if (type !== 'string' && type !== 'name' && type !== 'literal') fail('Invalid identifier start character');
        const key = String(value);
        scan();
        if (type !== ':') fail("Expected ':' after object key");
        scan();
        setKey(object, key, parseValue());
        separator('}', 'object');
      }
      scan();
      return object;
    }
    function parseArray() {
      const array = [];
      scan();
      while (type !== ']') {
        array.push(parseValue());
        separator(']', 'array');
      }
      scan();
      return array;
    }

    scan();
    const result = parseValue();
    if (type !== 'eof') fail('Unexpected token after JSON5 value');
    return result;
  }

  const QUOTED5 = { '\0': '\\0', '\b': '\\b', '\t': '\\t', '\n': '\\n', '\v': '\\v', '\f': '\\f', '\r': '\\r', "'": "\\'", '\\': '\\\\', '\u2028': '\\u2028', '\u2029': '\\u2029' };
  const quote5 = (text) => "'" + text.replace(/[\0-\x1f\x7f'\\\u2028\u2029]/g, (c) => QUOTED5[c] || '\\x' + c.charCodeAt(0).toString(16).padStart(2, '0')) + "'";
  const omitted = (value) => value === undefined || typeof value === 'symbol' || typeof value === 'function';

  function unbox(value) {
    if (value instanceof Number) return Number(value);
    if (value instanceof String) return String(value);
    if (value instanceof Boolean || value instanceof BigInt) return value.valueOf();
    return value;
  }

  function stringifyJSON5(value, replacer, space) {
    if (omitted(value)) return undefined;
    if (replacer !== undefined && replacer !== null) throw new Error('JSON5.stringify does not support the replacer argument');
    space = unbox(space);
    const gap = typeof space === 'number' ? ' '.repeat(space >= 1 ? Math.min(10, Math.trunc(space)) : 0) : typeof space === 'string' ? space.slice(0, 10) : '';
    const visiting = new Set();

    function write(item, indent) {
      item = unbox(item);
      if (item === null) return 'null';
      if (typeof item === 'number') return Object.is(item, -0) ? '0' : String(item);
      if (typeof item === 'bigint') throw new Error('JSON5.stringify cannot serialize BigInt');
      if (typeof item === 'boolean') return String(item);
      if (typeof item === 'string') return quote5(item);
      if (visiting.has(item)) throw new Error('Converting circular structure to JSON5');
      visiting.add(item);
      const inner = indent + gap;
      const parts = [];
      const list = Array.isArray(item);
      if (list) for (let i = 0; i < item.length; i++) parts.push(omitted(item[i]) ? 'null' : write(item[i], inner));
      else {
        for (const key of Object.keys(item)) {
          const member = item[key];
          if (omitted(member)) continue;
          const plain = key !== '' && [...key].every((c, i) => c.length === 1 && (i ? continuesIdentifier(c) : startsIdentifier(c)));
          parts.push((plain ? key : quote5(key)) + (gap ? ': ' : ':') + write(member, inner));
        }
      }
      visiting.delete(item);
      const [open, close] = list ? '[]' : '{}';
      if (parts.length === 0) return open + close;
      if (!gap) return open + parts.join(',') + close;
      return `${open}\n${inner}${parts.join(`,\n${inner}`)},\n${indent}${close}`;
    }
    return write(value, '');
  }

  // ---- JSONC: Bun reads it with its JavaScript lexer ----
  const SPACE = /[\s\ufeff]/;
  const ESCAPES = { b: '\b', f: '\f', n: '\n', r: '\r', t: '\t', v: '\v', '"': '"', '\\': '\\', '/': '/' };
  const UNSUPPORTED = { ';': 'Semicolons are', '@': 'Decorators are', '#': 'Private identifiers are', '~': '~ is' };

  // A numeric literal at `at` with separators, bases and legacy octal, or null.
  function readNumeral(text, at) {
    const based = /0(?:[xX]([0-9a-fA-F]+(?:_[0-9a-fA-F]+)*)|[oO]([0-7]+(?:_[0-7]+)*)|[bB]([01]+(?:_[01]+)*))/y;
    based.lastIndex = at;
    let match = based.exec(text);
    if (match) return { end: based.lastIndex, value: Number(match[0].replace(/_/g, '')) };
    // Digits after a leading zero: octal unless one is 8 or 9, and always whole.
    const zeros = /0\d+/y;
    zeros.lastIndex = at;
    match = zeros.exec(text);
    if (match) return { end: zeros.lastIndex, value: /[89]/.test(match[0]) ? Number(match[0]) : parseInt(match[0], 8) };
    const decimal = /(?:(?:0|[1-9]\d*(?:_\d+)*)(?:\.(?:\d+(?:_\d+)*)?)?|\.\d+(?:_\d+)*)(?:[eE][+-]?\d+(?:_\d+)*)?/y;
    decimal.lastIndex = at;
    match = decimal.exec(text);
    return match ? { end: decimal.lastIndex, value: Number(match[0].replace(/_/g, '')) } : null;
  }

  function parseJSONC(text) {
    let at = 0;
    const fail = (message) => { throw new SyntaxError('JSONC Parse error: ' + message); };

    function skip() {
      for (;;) {
        const c = text[at];
        if (c !== undefined && SPACE.test(c)) at++;
        else if (c === '/' && text[at + 1] === '/') {
          while (at < text.length && !'\n\r\u2028\u2029'.includes(text[at])) at++;
        } else if (c === '/' && text[at + 1] === '*') {
          at = text.indexOf('*/', at + 2) + 2;
          if (at === 1) fail('Expected "*/" to terminate multi-line comment');
        } else return c;
      }
    }
    function refuse(c) {
      if (UNSUPPORTED[c]) fail(`Unsupported syntax: ${UNSUPPORTED[c]} not allowed in JSON`);
      if ('+*/%&|^!<>=`'.includes(c)) fail('Unsupported syntax: Operators are not allowed in JSON');
    }
    // The text up to the next space, quote or bracket, for error messages.
    function run() {
      let end = at;
      if ('{}[]:,'.includes(text[at])) end++;
      else while (end < text.length && !SPACE.test(text[end]) && !'{}[]:,"\''.includes(text[end])) end++;
      return text.slice(at, end);
    }
    function need(what) {
      const c = text[at];
      if (c === '"' || c === "'") {
        const start = at;
        readString();
        fail(`Expected ${what} but found "${text.slice(start, at)}"`);
      }
      fail(`Expected ${what} but found ${c === undefined ? 'end of file' : `"${run()}"`}`);
    }
    function readString() {
      const quote = text[at];
      let out = '';
      let from = ++at;
      for (;;) {
        const c = text[at];
        if (c === undefined || c === '\n' || c === '\r') fail('Unterminated string literal');
        if (c === quote) break;
        if (c < ' ') fail('Syntax Error');
        if (c !== '\\') { at++; continue; }
        out += text.slice(from, at);
        const e = text[++at];
        if (e === undefined) fail('Unterminated string literal');
        at++;
        if (e === 'x' || e === 'u') {
          const digits = text.slice(at, at + (e === 'x' ? 2 : 4));
          if (digits.length !== (e === 'x' ? 2 : 4) || ![...digits].every(isHex)) fail('Syntax Error');
          out += String.fromCharCode(parseInt(digits, 16));
          at += digits.length;
        } else if (ESCAPES[e]) out += ESCAPES[e];
        else fail('Syntax Error');
        from = at;
      }
      return out + text.slice(from, at++);
    }
    function readNumber() {
      const number = readNumeral(text, at);
      const rest = number && text[number.end];
      if (!number || /[A-Za-z_$\\]/.test(rest || '')) fail('Syntax Error');
      if (rest !== undefined && !SPACE.test(rest) && !'{}[]:,"\''.includes(rest) && !(rest === '/' && '/*'.includes(text[number.end + 1] || ' '))) {
        refuse(rest);
        fail('Unexpected ' + run());
      }
      at = number.end;
      return number.value;
    }
    function parseValue() {
      const c = skip();
      if (c === '{') return parseObject();
      if (c === '[') return parseArray();
      if (c === '"' || c === "'") return readString();
      if (c === undefined) fail('Unexpected end of file');
      if (isDigit(c) || c === '.') return readNumber();
      if (c === '-') {
        const start = at++;
        const next = skip();
        if (next === undefined || !(isDigit(next) || next === '.')) {
          if (at === start + 1 && next !== undefined && !'{}[]:,"\''.includes(next)) at = start;
          need('number');
        }
        return -readNumber();
      }
      const word = /^(?:true|false|null)(?=\/[/*])/.exec(run())?.[0] ?? run();
      if (word === 'true' || word === 'false' || word === 'null') {
        at += word.length;
        return word === 'null' ? null : word === 'true';
      }
      refuse(c);
      fail('Unexpected ' + word.replace(/[\0-\x1f]/g, (control) => '\\x' + control.charCodeAt(0).toString(16).padStart(2, '0')));
    }
    // After a member: true when another may follow.
    function more(close) {
      const c = skip();
      if (c === close) return false;
      if (c !== ',') need(c === undefined ? `"${close}"` : '","');
      at++;
      return true;
    }
    function parseObject() {
      const object = {};
      at++;
      for (let again = true; again; again = more('}')) {
        const c = skip();
        if (c === '}') break;
        if (c !== '"' && c !== "'") need(c === undefined ? '"}"' : 'string');
        const key = readString();
        if (skip() !== ':') need('":"');
        at++;
        setKey(object, key, parseValue());
      }
      at++;
      return object;
    }
    function parseArray() {
      const array = [];
      at++;
      for (let again = true; again; again = more(']')) {
        const c = skip();
        if (c === ']') break;
        if (c === undefined && array.length === 0) need('"]"');
        array.push(parseValue());
      }
      at++;
      return array;
    }
    if (text === '') fail('Unexpected end of input');
    return parseValue();
  }

  // ---- TOML 1.1 ----
  const TOML_ESCAPES = { b: '\b', t: '\t', n: '\n', f: '\f', r: '\r', e: '\x1b', '"': '"', '\\': '\\' };
  const DATE_TIME = /(?:\d{4}-\d{2}-\d{2}(?:[Tt ]\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:[Zz]|[+-]\d{2}:\d{2})?)?|\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?)/y;

  function parseTOML(text) {
    let at = text[0] === '\ufeff' ? 1 : 0;
    const fail = (message) => { throw new SyntaxError('TOML Parse error: ' + message); };
    function describe() {
      const c = text.codePointAt(at);
      if (c === undefined) return 'end of file';
      if (c > 32 && c < 127) return `'${String.fromCodePoint(c)}'`;
      const byte = c < 0x80 ? c : c < 0x800 ? 0xc0 | c >> 6 : c < 0x10000 ? 0xe0 | c >> 12 : 0xf0 | c >> 18;
      return `(0x${byte.toString(16).toUpperCase().padStart(2, '0')})`;
    }
    // What defined each table: '' only implied by a longer header, 'header',
    // 'dotted' by a dotted key, 'inline', or 'array' for arrays of tables.
    const kinds = new Map();
    const isTable = (value) => kinds.has(value);

    const blanks = () => { while (text[at] === ' ' || text[at] === '\t') at++; };
    const newline = () => {
      if (text[at] === '\n') at++;
      else if (text[at] === '\r' && text[at + 1] === '\n') at += 2;
      else return false;
      return true;
    };
    function comment() {
      if (text[at] !== '#') return;
      while (at < text.length && text[at] !== '\n' && !(text[at] === '\r' && text[at + 1] === '\n')) {
        if ((text[at] < ' ' && text[at] !== '\t') || text[at] === '\x7f') fail('Control characters are not allowed in comments');
        at++;
      }
    }
    function gaps() {
      do { blanks(); comment(); } while (newline());
    }
    function endLine(what) {
      blanks();
      comment();
      if (at < text.length && !newline()) fail(what);
    }

    function readString() {
      const quote = text[at];
      const multi = text.startsWith(quote.repeat(3), at);
      at += multi ? 3 : 1;
      if (multi) newline();
      let out = '';
      for (;;) {
        const c = text[at];
        if (c === undefined) fail('Unterminated string');
        if (c === quote) {
          if (!multi) { at++; return out; }
          let run = 1;
          while (text[at + run] === quote) run++;
          if (run >= 3) {
            if (run > 5) run = 5;
            at += run;
            return out + quote.repeat(run - 3);
          }
          out += quote.repeat(run);
          at += run;
        } else if (c === '\n' || (c === '\r' && text[at + 1] === '\n')) {
          if (!multi) fail('Unterminated string');
          newline();
          out += '\n';
        } else if (c === '\\' && quote === '"') {
          at++;
          const e = text[at];
          if (multi && /^[ \t]*\r?\n/.test(text.slice(at, text.indexOf('\n', at) + 1))) {
            while (at < text.length && ' \t\r\n'.includes(text[at])) at++;
            continue;
          }
          if (e === undefined) fail('Unterminated string');
          const size = { x: 2, u: 4, U: 8 }[e];
          if (size) {
            const digits = text.slice(at + 1, at + 1 + size);
            const code = parseInt(digits, 16);
            if (digits.length !== size || ![...digits].every(isHex)) fail(`Invalid \\${e} escape: expected ${size} hexadecimal digits`);
            if (code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff)) fail('Unicode escape is not a valid scalar value');
            out += String.fromCodePoint(code);
            at += 1 + size;
          } else {
            if (!TOML_ESCAPES[e]) fail(`Invalid escape sequence: ${describe()}`);
            out += TOML_ESCAPES[e];
            at++;
          }
        } else {
          if ((c < ' ' && c !== '\t') || c === '\x7f') fail('Control characters must be escaped in strings');
          out += c;
          at++;
        }
      }
    }
    function readKey() {
      const parts = [];
      for (;;) {
        blanks();
        const c = text[at];
        if (c === '"' || c === "'") {
          if (text.startsWith(c.repeat(3), at)) fail('Multi-line strings are not allowed as keys');
          parts.push(readString());
        } else {
          const bare = /[A-Za-z0-9_-]+/y;
          bare.lastIndex = at;
          const match = bare.exec(text);
          if (!match) fail(`Expected a key but found ${describe()}`);
          at = bare.lastIndex;
          parts.push(match[0]);
        }
        blanks();
        if (text[at] !== '.') return parts;
        at++;
      }
    }
    function readNumber() {
      const start = at;
      const signed = text[at] === '+' || text[at] === '-';
      const sign = text[at] === '-' ? -1 : 1;
      if (signed) at++;
      const special = /(?:inf|nan)(?![A-Za-z0-9_-])/y;
      special.lastIndex = at;
      const match = special.exec(text);
      if (match) {
        at = special.lastIndex;
        return match[0] === 'inf' ? sign * Infinity : NaN;
      }
      if (!isDigit(text[at] || '')) fail(`Expected a number but found ${describe()}`);
      const prefix = !signed && text[at] === '0' && { x: 16, o: 8, b: 2 }[text[at + 1]];
      if (prefix) at += 2;
      const digits = prefix === 16 ? /[0-9a-fA-F]/ : prefix === 8 ? /[0-7]/ : prefix === 2 ? /[01]/ : /[0-9]/;
      function run(what) {
        const from = at;
        while (text[at] === '_' || digits.test(text[at] || '')) at++;
        const part = text.slice(from, at);
        if (part === '' ) fail(what);
        if (part.startsWith('_') || part.endsWith('_') || part.includes('__')) fail('Underscores in numbers must be surrounded by digits');
        return part;
      }
      const whole = run('Expected a digit in a number');
      if (!prefix) {
        if (whole.length > 1 && whole[0] === '0') fail('Leading zeros are not allowed in numbers');
        if (text[at] === '.') { at++; run('A decimal point must be followed by at least one digit'); }
        if (text[at] === 'e' || text[at] === 'E') {
          at++;
          if (text[at] === '+' || text[at] === '-') at++;
          run('An exponent must contain at least one digit');
        }
      }
      return Number(text.slice(start, at).replace(/_/g, ''));
    }
    function checkDate(match) {
      const date = /^(\d{4})-(\d{2})-(\d{2})/.exec(match);
      const time = /(\d{2}):(\d{2})(?::(\d{2}))?/.exec(date ? match.slice(10) : match);
      const zone = /[+-](\d{2}):(\d{2})$/.exec(date ? match.slice(10) : '');
      const [, year, month, day] = (date || [0, 2000, 1, 1]).map(Number);
      const days = [31, year % 4 === 0 && (year % 100 !== 0 || year % 400 === 0) ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
      if (month < 1 || month > 12 || day < 1 || day > days[month - 1]) return false;
      if (time && (time[1] > 23 || time[2] > 59 || (time[3] || 0) > 60)) return false;
      return !zone || (zone[1] <= 23 && zone[2] <= 59);
    }
    // A value ends at a space, a comma or a closing bracket.
    function readValue() {
      const value = readAnyValue();
      const c = text[at];
      if (typeof value !== 'boolean' && c !== undefined && !' \t\r\n#,]}'.includes(c)) fail(`Unexpected character after a value: ${describe()}`);
      return value;
    }
    function readAnyValue() {
      const c = text[at];
      if (c === '"' || c === "'") return readString();
      if (c === '[') {
        const array = [];
        at++;
        for (;;) {
          gaps();
          if (text[at] === ']') break;
          if (at >= text.length) fail("Unterminated array; expected ']'");
          array.push(readValue());
          gaps();
          if (text[at] === ',') at++;
          else if (text[at] !== ']') fail(`Expected ',' or ']' in an array but found ${describe()}`);
        }
        at++;
        return array;
      }
      if (c === '{') {
        const table = {};
        kinds.set(table, 'open');
        at++;
        for (;;) {
          gaps();
          if (text[at] === '}') break;
          if (at >= text.length) fail("Unterminated inline table; expected '}'");
          assign(table);
          gaps();
          if (text[at] === ',') at++;
          else if (text[at] !== '}') fail(`Expected ',' or '}' in an inline table but found ${describe()}`);
        }
        at++;
        seal(table);
        return table;
      }
      if (isDigit(c || '')) {
        DATE_TIME.lastIndex = at;
        const match = DATE_TIME.exec(text);
        if (match) {
          if (!checkDate(match[0])) fail('Invalid date or time');
          at = DATE_TIME.lastIndex;
          return match[0];
        }
      }
      if (isDigit(c || '') || c === '+' || c === '-') return readNumber();
      const word = /[A-Za-z_][A-Za-z0-9_-]*/y;
      word.lastIndex = at;
      const match = word.exec(text);
      if (match) {
        if (match[0] === 'inf' || match[0] === 'nan') return readNumber();
        if (match[0] !== 'true' && match[0] !== 'false') fail(`Strings must be quoted: "${match[0]}"`);
        at = word.lastIndex;
        return match[0] === 'true';
      }
      if (c === undefined || c === '\n' || c === '\r' || c === '#') fail("Missing value after '='" + (c === undefined ? '' : '; values must be on the same line'));
      fail(`Expected a value but found ${describe()}`);
    }
    // An inline table is complete where it closes, with everything in it.
    function seal(table) {
      kinds.set(table, 'inline');
      for (const key of Object.keys(table)) if (kinds.get(table[key]) === 'dotted') seal(table[key]);
    }
    function assign(table) {
      const path = readKey();
      if (text[at] !== '=') fail(`Expected '=' after a key but found ${describe()}`);
      at++;
      blanks();
      const last = path.pop();
      const full = [];
      for (const part of path) {
        full.push(part);
        if (!Object.hasOwn(table, part)) {
          const child = {};
          kinds.set(child, 'dotted');
          setKey(table, part, child);
          table = child;
          continue;
        }
        table = table[part];
        const kind = kinds.get(table);
        if (kind === 'inline') fail(`Cannot extend inline table '${full.join('.')}'`);
        if (kind !== 'dotted' && kind !== '') fail(`Cannot redefine key '${full.join('.')}'`);
      }
      full.push(last);
      if (Object.hasOwn(table, last)) fail(`Cannot redefine key '${full.join('.')}'`);
      setKey(table, last, readValue());
    }

    const root = {};
    kinds.set(root, 'header');
    let current = root;
    for (;;) {
      gaps();
      if (at >= text.length) return root;
      if (text[at] !== '[') {
        assign(current);
        endLine('Expected a newline or end of file after a key/value pair');
        continue;
      }
      const list = text[at + 1] === '[';
      at += list ? 2 : 1;
      const path = readKey();
      if (!text.startsWith(list ? ']]' : ']', at)) fail(`Expected '${list ? ']]' : ']'}' to close ${list ? 'an array-of-tables' : 'a table'} header but found ${describe()}`);
      at += list ? 2 : 1;
      endLine('Expected a newline or end of file after a table header');
      const last = path.pop();
      const full = [];
      current = root;
      const step = (value, name, target) => {
        const kind = kinds.get(value);
        if (kind === 'array') return value[value.length - 1];
        if (kind === 'inline') fail(`Cannot extend inline table '${name}'`);
        if (Array.isArray(value)) fail(`Cannot extend array '${name}'`);
        if (!isTable(value)) fail(`Cannot redefine key '${name}'${target && list ? ' as an array of tables' : ''}`);
        return value;
      };
      for (const part of path) {
        full.push(part);
        if (!Object.hasOwn(current, part)) {
          const child = {};
          kinds.set(child, '');
          setKey(current, part, child);
        }
        current = step(current[part], full.join('.'));
      }
      full.push(last);
      const name = full.join('.');
      const existing = Object.hasOwn(current, last) ? current[last] : undefined;
      const table = {};
      kinds.set(table, 'header');
      if (existing === undefined) {
        if (list) {
          const array = [table];
          kinds.set(array, 'array');
          setKey(current, last, array);
        } else setKey(current, last, table);
        current = table;
      } else if (list) {
        if (kinds.get(existing) === 'array') existing.push(table);
        else {
          step(existing, name, true);
          fail(`Cannot redefine table '${name}' as an array of tables`);
        }
        current = table;
      } else {
        if (kinds.get(existing) === 'array') fail(`Cannot redefine array of tables '${name}' as a table`);
        step(existing, name, true);
        if (kinds.get(existing) !== '') fail(`Cannot redefine table '${name}'`);
        kinds.set(existing, 'header');
        current = existing;
      }
    }
  }

  const bareKey = (key) => /^[A-Za-z0-9_-]+$/.test(key) ? key : quoteTOML(key);
  const quoteTOML = (value) => '"' + value.replace(/["\\\0-\x1f\x7f]/g, (c) => ({ '"': '\\"', '\\': '\\\\', '\b': '\\b', '\t': '\\t', '\n': '\\n', '\f': '\\f', '\r': '\\r' })[c]
    || '\\u' + c.charCodeAt(0).toString(16).padStart(4, '0')) + '"';

  function stringifyTOML(value, replacer) {
    if (value === undefined || typeof value === 'function' || typeof value === 'symbol') return undefined;
    if (replacer !== undefined && replacer !== null) throw new Error('TOML.stringify does not support the replacer argument');
    const table = (item) => typeof item === 'object' && item !== null && !Array.isArray(item) && !(item instanceof Date);
    value = unbox(value);
    if (!table(value)) throw new Error('TOML.stringify expects an object at the top level (a TOML document is a table)');
    const visiting = new Set();
    function enter(item) {
      if (visiting.has(item)) throw new Error('Converting circular structure to TOML');
      visiting.add(item);
    }
    function* members(object) {
      for (const key of Object.keys(object)) {
        const member = unbox(object[key]);
        if (member === null) throw new Error(`TOML cannot represent null (key '${key}'); remove the key or use a sentinel value`);
        if (!omitted(member)) yield [key, member];
      }
    }
    function inline(item) {
      if (typeof item === 'string') return quoteTOML(item);
      if (typeof item === 'boolean') return String(item);
      if (typeof item === 'bigint') throw new Error('TOML.stringify cannot serialize BigInt');
      if (typeof item === 'number') {
        if (Number.isNaN(item)) return 'nan';
        if (!Number.isFinite(item)) return item > 0 ? 'inf' : '-inf';
        if (Object.is(item, -0)) return '-0.0';
        const text = String(item);
        return Number.isInteger(item) && !Number.isSafeInteger(item) && !text.includes('e') ? text + '.0' : text;
      }
      if (item instanceof Date) {
        if (Number.isNaN(item.getTime())) throw new Error('TOML.stringify cannot serialize an invalid Date');
        return item.toISOString().replace(/\.?0*Z$/, 'Z');
      }
      enter(item);
      const parts = Array.isArray(item)
        ? Array.from(item, (element) => {
          element = unbox(element);
          if (element === null || omitted(element)) throw new Error(`TOML cannot represent ${element === null ? 'null' : typeof element} in an array`);
          return inline(element);
        })
        : Array.from(members(item), ([key, member]) => `${bareKey(key)} = ${inline(member)}`);
      visiting.delete(item);
      if (Array.isArray(item)) return `[${parts.join(', ')}]`;
      return parts.length ? `{ ${parts.join(', ')} }` : '{}';
    }
    const blocks = [];
    function write(object, path, header) {
      enter(object);
      const lines = [];
      const nested = [];
      for (const [key, member] of members(object)) {
        if (table(member) || (Array.isArray(member) && member.length && Array.from(member, unbox).every(table))) nested.push([key, member]);
        else lines.push(`${bareKey(key)} = ${inline(member)}\n`);
      }
      if (header && (header[1] === '[' || lines.length || !nested.length)) lines.unshift(header + '\n');
      if (lines.length) blocks.push(lines.join(''));
      for (const [key, member] of nested) {
        const name = path + bareKey(key);
        if (!Array.isArray(member)) write(member, name + '.', `[${name}]`);
        else {
          enter(member);
          for (const element of member) write(element, name + '.', `[[${name}]]`);
          visiting.delete(member);
        }
      }
      visiting.delete(object);
    }
    write(value, '', '');
    return blocks.join('\n');
  }

  return { parseJSON5, stringifyJSON5, parseJSONC, parseTOML, stringifyTOML };
};
