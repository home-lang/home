// Faithful ports of Bun's ConsoleObject formatter (`Bun.inspect` + `console.*`)
// and Node/Bun's `util.inspect` (`src/js/internal/util/inspect.js`) (#1142).
globalThis.__home_tool_inspect_factory = function(deps) {
  const BufferCtor = deps.Buffer;
  const nativeIsPromise = deps.nativeIsPromise;
  const nativeIsProxy = deps.nativeIsProxy;
  const nativeDecodeSourceMap = deps.nativeDecodeSourceMap;
  const readFileSync = typeof deps.readFileSync === 'function' ? deps.readFileSync : null;

  const _p = (deps && deps.primordials) || {};
  const ObjectPrototype = _p.ObjectPrototype || Object.prototype;
  const ArrayPrototype = _p.ArrayPrototype || Array.prototype;
  const FunctionPrototypeToString = _p.FunctionPrototypeToString || Function.prototype.toString;
  const ObjectPrototypeToString = _p.ObjectPrototypeToString || ObjectPrototype.toString;
  const ObjectGetPrototypeOf = _p.ObjectGetPrototypeOf || Object.getPrototypeOf;
  const ObjectKeys = _p.ObjectKeys || Object.keys;
  const ObjectGetOwnPropertyNames = _p.ObjectGetOwnPropertyNames || Object.getOwnPropertyNames;
  const ObjectGetOwnPropertySymbols = _p.ObjectGetOwnPropertySymbols || Object.getOwnPropertySymbols;
  const ObjectGetOwnPropertyDescriptor = _p.ObjectGetOwnPropertyDescriptor || Object.getOwnPropertyDescriptor;
  const ObjectIs = _p.ObjectIs || Object.is;
  const ArrayIsArray = _p.ArrayIsArray || Array.isArray;
  const ArrayBufferIsView = _p.ArrayBufferIsView || ArrayBuffer.isView;
  const TypedArrayProto = ObjectGetPrototypeOf(Uint8Array.prototype);
  const typedArrayLengthGet = TypedArrayProto && ObjectGetOwnPropertyDescriptor(TypedArrayProto, 'length')?.get;
  const typedArrayByteLengthGet = TypedArrayProto && ObjectGetOwnPropertyDescriptor(TypedArrayProto, 'byteLength')?.get;
  const typedArrayByteOffsetGet = TypedArrayProto && ObjectGetOwnPropertyDescriptor(TypedArrayProto, 'byteOffset')?.get;
  const typedArrayBufferGet = TypedArrayProto && ObjectGetOwnPropertyDescriptor(TypedArrayProto, 'buffer')?.get;
  const NumberIsNaN = _p.NumberIsNaN || Number.isNaN;
  const NumberIsFinite = _p.NumberIsFinite || Number.isFinite;
  const NumberPrototypeValueOf = _p.NumberPrototypeValueOf || Number.prototype.valueOf;
  const BooleanPrototypeValueOf = _p.BooleanPrototypeValueOf || Boolean.prototype.valueOf;
  const StringPrototypeValueOf = _p.StringPrototypeValueOf || String.prototype.valueOf;
  const BigIntPrototypeValueOf = _p.BigIntPrototypeValueOf !== undefined ? _p.BigIntPrototypeValueOf : (typeof BigInt === 'function' ? BigInt.prototype.valueOf : null);
  const SymbolPrototypeValueOf = _p.SymbolPrototypeValueOf || Symbol.prototype.valueOf;
  const SymbolPrototypeToString = _p.SymbolPrototypeToString || Symbol.prototype.toString;
  const DatePrototypeGetTime = _p.DatePrototypeGetTime || Date.prototype.getTime;
  const DatePrototypeToISOString = _p.DatePrototypeToISOString || Date.prototype.toISOString;
  const RegExpPrototypeToString = _p.RegExpPrototypeToString || RegExp.prototype.toString;
  const MapPrototypeEntries = _p.MapPrototypeEntries || Map.prototype.entries;
  const SetPrototypeValues = _p.SetPrototypeValues || Set.prototype.values;
  const ReflectApply = _p.ReflectApply || Reflect.apply;
  const JsonStringify = _p.JsonStringify || JSON.stringify;
  const StringCtor = _p.StringCtor || String;
  const NumberCtor = _p.NumberCtor || Number;
  const ParseInt = _p.ParseInt || parseInt;
  const ParseFloat = _p.ParseFloat || parseFloat;
  const ArraySlice = _p.ArraySlice || ArrayPrototype.slice;
  const ArrayUnshift = _p.ArrayUnshift || ArrayPrototype.unshift;

  const CUSTOM_INSPECT = Symbol.for('nodejs.util.inspect.custom');
  const getPublicUtilInspect = () => (deps && typeof deps.publicUtilInspect === 'function' ? deps.publicUtilInspect : utilInspect);
  const BUN_CUSTOM_INSPECT = Symbol.for('Bun.inspect.custom');

  // =========================================================================
  // 0. V3 VLQ Source-Map Registry, Error.stack & Error.prepareStackTrace (#1147)
  // =========================================================================
  // See tool_source_map.zig for how the table is laid out.
  function findSegment(table, line, column) {
    const first = 2 + table[0];
    let low = table[1 + line];
    let high = table[2 + line];
    const start = low;
    while (low < high) {
      const middle = (low + high) >> 1;
      if (table[first + middle * 3] <= column) low = middle + 1;
      else high = middle;
    }
    // A position before the first segment belongs to that one, and a line with
    // none belongs to the last segment above it.
    const found = low > start || table[2 + line] === start ? low - 1 : start;
    return found < 0 ? null : { line: table[first + found * 3 + 1], column: table[first + found * 3 + 2] };
  }

  const sourceMapByEmittedUrl = new Map();
  const sourceByOriginalPath = new Map();

  function registerSourceMap(emittedUrl, originalPath, originalUrl, lineOffset, vlqMappings, originalSource) {
    const entry = {
      emittedUrl: StringCtor(emittedUrl || ''),
      originalPath: StringCtor(originalPath || ''),
      originalUrl: StringCtor(originalUrl || ''),
      lineOffset: typeof lineOffset === 'number' ? lineOffset : 0,
      mappings: typeof vlqMappings === 'string' ? vlqMappings : '',
      decoded: null,
      source: typeof originalSource === 'string' ? originalSource : '',
      lines: null,
    };
    if (entry.emittedUrl) sourceMapByEmittedUrl.set(entry.emittedUrl, entry);
    if (entry.originalPath) sourceByOriginalPath.set(entry.originalPath, entry);
    if (entry.originalUrl) sourceByOriginalPath.set(entry.originalUrl, entry);
    mappedFrameLineCache.clear();
  }

  const mappedFrameLineCache = new Map();

  globalThis.__home_register_source_map = registerSourceMap;
  if (deps && ArrayIsArray(deps.pendingSourceMaps) && deps.pendingSourceMaps.length > 0) {
    for (let i = 0; i < deps.pendingSourceMaps.length; i++) {
      const item = deps.pendingSourceMaps[i];
      if (item) registerSourceMap(...item);
    }
    deps.pendingSourceMaps.length = 0;
  }

  function lookupMappedPosition(rawFile, genLine1, genCol1) {
    const entry = sourceMapByEmittedUrl.get(rawFile);
    if (!entry) {
      const stripped = rawFile.replace(/\?home-emitted$/, '');
      if (stripped !== rawFile) {
        const byOrig = sourceByOriginalPath.get(stripped);
        return {
          file: byOrig ? byOrig.originalPath : stripped,
          line: genLine1,
          column: genCol1,
        };
      }
      return null;
    }
    if (!entry.decoded) {
      entry.decoded = nativeDecodeSourceMap(entry.mappings) || new Int32Array([1, 0, 0]);
      entry.mappings = '';
    }
    const line = Math.min(Math.max(0, genLine1 - 1 - entry.lineOffset), entry.decoded[0] - 1);
    const best = findSegment(entry.decoded, line, Math.max(0, genCol1 - 1));
    if (best) {
      return {
        file: entry.originalPath || entry.originalUrl || rawFile.replace(/\?home-emitted$/, ''),
        line: best.line + 1,
        column: best.column + 1,
      };
    }
    return {
      file: entry.originalPath || entry.originalUrl || rawFile.replace(/\?home-emitted$/, ''),
      line: Math.max(1, genLine1 - entry.lineOffset),
      column: genCol1,
    };
  }

  function parseRawStackFrame(line) {
    // Fast O(n) parser for V8/zig-js stack frames:
    // "    at fnName (file:line:col)" or "    at file:line:col"
    let i = 0;
    const len = line.length;
    while (i < len && (line.charCodeAt(i) === 32 || line.charCodeAt(i) === 9)) i++;
    if (i + 3 > len || line.charCodeAt(i) !== 97 || line.charCodeAt(i + 1) !== 116) return null; // "at"
    let j = i + 2;
    if (j >= len || (line.charCodeAt(j) !== 32 && line.charCodeAt(j) !== 9)) return null;
    while (j < len && (line.charCodeAt(j) === 32 || line.charCodeAt(j) === 9)) j++;
    let end = len;
    while (end > j && (line.charCodeAt(end - 1) === 32 || line.charCodeAt(end - 1) === 9 || line.charCodeAt(end - 1) === 13)) end--;
    if (end <= j) return null;

    const prefix = line.slice(0, j);
    const hasParens = line.charCodeAt(end - 1) === 41; // ')'
    let fnName = null;
    let locStart = j;
    let locEnd = end;
    if (hasParens) {
      const openIdx = line.lastIndexOf(' (', end - 1);
      if (openIdx >= j) {
        fnName = line.slice(j, openIdx).trimEnd();
        locStart = openIdx + 2;
        locEnd = end - 1;
      } else {
        return null;
      }
    }
    const colColon = line.lastIndexOf(':', locEnd - 1);
    if (colColon <= locStart) return null;
    const lineColon = line.lastIndexOf(':', colColon - 1);
    if (lineColon <= locStart) return null;
    let colNum = 0;
    for (let k = colColon + 1; k < locEnd; k++) {
      const c = line.charCodeAt(k) - 48;
      if (c < 0 || c > 9) return null;
      colNum = colNum * 10 + c;
    }
    if (colColon + 1 === locEnd) return null;
    let lineNum = 0;
    for (let k = lineColon + 1; k < colColon; k++) {
      const c = line.charCodeAt(k) - 48;
      if (c < 0 || c > 9) return null;
      lineNum = lineNum * 10 + c;
    }
    if (lineColon + 1 === colColon) return null;
    const file = line.slice(locStart, lineColon);
    if (!file) return null;
    return {
      prefix,
      fnName,
      file,
      line: lineNum,
      column: colNum,
      hasParens,
    };
  }

  function mapParsedFrame(parsed) {
    const mapped = lookupMappedPosition(parsed.file, parsed.line, parsed.column);
    if (!mapped) return parsed;
    return {
      prefix: parsed.prefix,
      fnName: parsed.fnName,
      file: mapped.file,
      line: mapped.line,
      column: mapped.column,
      hasParens: parsed.hasParens,
    };
  }

  function formatMappedFrame(frame) {
    const loc = `${frame.file}:${frame.line}:${frame.column}`;
    if (frame.fnName && frame.fnName !== '<anonymous>' && frame.fnName !== '<global>') {
      return `${frame.prefix}${frame.fnName} (${loc})`;
    }
    if (frame.hasParens && frame.fnName) {
      return `${frame.prefix}${frame.fnName} (${loc})`;
    }
    return `${frame.prefix}${loc}`;
  }

  function mapStackFrameLine(line) {
    const str = StringCtor(line);
    if (sourceMapByEmittedUrl.size === 0 && !str.includes('?home-emitted')) {
      return str;
    }
    const cached = mappedFrameLineCache.get(str);
    if (cached !== undefined) return cached;
    const parsed = parseRawStackFrame(str);
    let out;
    if (!parsed) {
      out = str.includes('?home-emitted') ? str.replace(/\?home-emitted(?=:\d+:\d+|\)|\s|$)/g, '') : str;
    } else {
      const mapped = mapParsedFrame(parsed);
      out = mapped === parsed ? str : formatMappedFrame(mapped);
    }
    if (mappedFrameLineCache.size >= 1024) mappedFrameLineCache.clear();
    mappedFrameLineCache.set(str, out);
    return out;
  }

  function getSourceExcerptLines(fileOrUrl, lineNum, colNum) {
    const entry = sourceByOriginalPath.get(fileOrUrl) || sourceMapByEmittedUrl.get(fileOrUrl);
    if (!entry) return null;
    if (!entry.source && entry.originalPath && readFileSync) {
      try {
        const text = readFileSync(entry.originalPath, 'utf8');
        if (typeof text === 'string' && text.length > 0) entry.source = text;
      } catch {}
    }
    if (!entry.source) return null;
    if (!entry.lines) entry.lines = entry.source.split(/\r?\n/);
    if (lineNum < 1 || lineNum > entry.lines.length) return null;
    const startLine = Math.max(1, lineNum - 3);
    const out = [];
    const width = StringCtor(lineNum).length;
    for (let l = startLine; l <= lineNum; l++) {
      out.push(`${StringCtor(l).padStart(width, ' ')} | ${entry.lines[l - 1]}`);
    }
    const caretCol = Math.max(1, colNum || 1);
    out.push(`${' '.repeat(width)}   ${' '.repeat(caretCol - 1)}^`);
    return out;
  }

  // Hooks for source-map frame mapping and source excerpts (#1147).
  const errorFormatterHooks = {
    mapFrame: mapStackFrameLine,
    sourceLines: getSourceExcerptLines,
  };

  function makeCallSite(frame) {
    const fnName = frame.fnName && frame.fnName !== '<anonymous>' && frame.fnName !== '<global>' ? frame.fnName : null;
    const isTop = frame.fnName === '<global>' || frame.fnName === '<anonymous>' || !frame.fnName;
    const loc = `${frame.file}:${frame.line}:${frame.column}`;
    return {
      getThis() { return undefined; },
      getTypeName() { return null; },
      getFunction() { return undefined; },
      getFunctionName() { return fnName; },
      getMethodName() { return null; },
      getFileName() { return frame.file; },
      getLineNumber() { return frame.line; },
      getColumnNumber() { return frame.column; },
      getEvalOrigin() { return undefined; },
      isToplevel() { return isTop; },
      isEval() { return false; },
      isNative() { return frame.file === '[native code]'; },
      isConstructor() { return false; },
      isAsync() { return false; },
      isPromiseAll() { return false; },
      getPromiseIndex() { return null; },
      toString() { return fnName ? `${fnName} (${loc})` : loc; },
    };
  }

  // Wrap Error.prototype.stack so error.stack, Error.prepareStackTrace,
  // console.trace, and uncaught error formatting all report original source
  // positions instead of emitted positions (#1147).
  (function installErrorStackSourceMaps() {
    const desc = ObjectGetOwnPropertyDescriptor(Error.prototype, 'stack');
    if (!desc || typeof desc.get !== 'function' || !desc.configurable) return;
    const origGet = (deps && typeof deps.origErrStackGet === 'function') ? deps.origErrStackGet : desc.get;
    const origSet = (deps && typeof deps.origErrStackSet === 'function') ? deps.origErrStackSet : desc.set;
    const customStacks = (deps && deps.customStacks) || new WeakMap();
    let inPrepare = false;

    if (typeof Error.prepareStackTrace !== 'function') {
      Error.prepareStackTrace = function prepareStackTrace(err, trace) {
        const header = `${err && err.name ? err.name : 'Error'}${err && err.message ? `: ${err.message}` : ''}`;
        if (!Array.isArray(trace) || trace.length === 0) return header;
        return `${header}\n${trace.map((cs) => `    at ${cs}`).join('\n')}`;
      };
    }
    const defaultPrepareStackTrace = (deps && typeof deps.defaultPrepareStackTrace === 'function')
      ? deps.defaultPrepareStackTrace
      : Error.prepareStackTrace;

    Object.defineProperty(Error.prototype, 'stack', {
      configurable: true,
      enumerable: false,
      get() {
        if (this && typeof this === 'object' && customStacks.has(this)) {
          return customStacks.get(this);
        }
        const raw = origGet.call(this);
        if (typeof raw !== 'string') return raw;
        const hasCustomPrepare = !inPrepare && typeof Error.prepareStackTrace === 'function' && Error.prepareStackTrace !== defaultPrepareStackTrace;
        if (!hasCustomPrepare && sourceMapByEmittedUrl.size === 0 && !raw.includes('?home-emitted')) {
          return raw;
        }
        const rawLines = raw.split('\n');
        const mappedLines = [rawLines[0]];
        const callSites = hasCustomPrepare ? [] : null;
        for (let i = 1; i < rawLines.length; i++) {
          const parsed = parseRawStackFrame(rawLines[i]);
          if (parsed) {
            const mapped = mapParsedFrame(parsed);
            mappedLines.push(formatMappedFrame(mapped));
            if (callSites) callSites.push(makeCallSite(mapped));
          } else {
            mappedLines.push(rawLines[i].replace(/\?home-emitted(?=:\d+:\d+|\)|\s|$)/g, ''));
          }
        }
        if (hasCustomPrepare) {
          inPrepare = true;
          try {
            return Error.prepareStackTrace(this, callSites);
          } finally {
            inPrepare = false;
          }
        }
        return mappedLines.join('\n');
      },
      set(val) {
        if (this && typeof this === 'object') {
          customStacks.set(this, val);
        }
        if (typeof origSet === 'function') {
          try { origSet.call(this, val); } catch {}
        }
      },
    });
  })();

  const utilInspectStyles = (deps && deps.utilInspectStyles) || {
    special: 'cyan',
    number: 'yellow',
    bigint: 'yellow',
    boolean: 'yellow',
    undefined: 'grey',
    null: 'bold',
    string: 'green',
    symbol: 'green',
    date: 'magenta',
    regexp: 'red',
    module: 'underline',
  };

  const utilInspectColors = (deps && deps.utilInspectColors) || {
    reset: [0, 0],
    bold: [1, 22],
    dim: [2, 22],
    italic: [3, 23],
    underline: [4, 24],
    blink: [5, 25],
    inverse: [7, 27],
    hidden: [8, 28],
    strikethrough: [9, 29],
    black: [30, 39],
    red: [31, 39],
    green: [32, 39],
    yellow: [33, 39],
    blue: [34, 39],
    magenta: [35, 39],
    cyan: [36, 39],
    white: [37, 39],
    gray: [90, 39],
    grey: [90, 39],
  };

  const utilDefaultOptions = (deps && deps.utilDefaultOptions) || {
    showHidden: false,
    depth: 2,
    colors: false,
    customInspect: true,
    showProxy: false,
    maxArrayLength: 100,
    maxStringLength: 10000,
    breakLength: 80,
    compact: 3,
    sorted: false,
    getters: false,
    numericSeparator: false,
  };

  const ANSI_REGEX = /\x1b\[[0-9;]*m/g;
  function stripAnsi(str) {
    return str.indexOf('\x1b') === -1 ? str : str.replace(ANSI_REGEX, '');
  }

  function isValidIdentifierKey(key) {
    return /^[A-Za-z_$][A-Za-z0-9_$]*$/.test(key);
  }

  function isArrayIndex(key) {
    if (key.length === 0) return false;
    const n = NumberCtor(key);
    return Number.isInteger(n) && n >= 0 && n < 4294967295 && StringCtor(n) === key;
  }

  function safeToStringTag(val) {
    try {
      return ObjectPrototypeToString.call(val);
    } catch {
      return '[object Object]';
    }
  }

  function isPromiseValue(val) {
    if (!val || typeof val !== 'object') return false;
    if (typeof nativeIsPromise === 'function') {
      try {
        if (nativeIsPromise(val)) return true;
      } catch {}
    }
    return safeToStringTag(val) === '[object Promise]';
  }

  function isProxyValue(val) {
    if (!val || (typeof val !== 'object' && typeof val !== 'function')) return false;
    if (typeof nativeIsProxy === 'function') {
      try {
        return Boolean(nativeIsProxy(val));
      } catch {}
    }
    return false;
  }

  function hasCustomToStringTag(val) {
    try { return val[Symbol.toStringTag] !== undefined; } catch { return true; }
  }

  function isDateValue(val) {
    if (!val || typeof val !== 'object') return false;
    if (val instanceof Date) {
      try { DatePrototypeGetTime.call(val); return true; } catch { return false; }
    }
    const tag = safeToStringTag(val);
    if (tag !== '[object Date]' && !hasCustomToStringTag(val)) return false;
    try {
      DatePrototypeGetTime.call(val);
      return true;
    } catch {
      return false;
    }
  }

  function isRegExpValue(val) {
    if (!val || typeof val !== 'object') return false;
    return val instanceof RegExp || safeToStringTag(val) === '[object RegExp]';
  }

  function isMapValue(val) {
    if (!val || typeof val !== 'object') return false;
    if (val instanceof Map) {
      try { MapPrototypeEntries.call(val); return true; } catch { return false; }
    }
    const tag = safeToStringTag(val);
    if (tag !== '[object Map]' && !hasCustomToStringTag(val)) return false;
    try {
      MapPrototypeEntries.call(val);
      return true;
    } catch {
      return false;
    }
  }

  function isSetValue(val) {
    if (!val || typeof val !== 'object') return false;
    if (val instanceof Set) {
      try { SetPrototypeValues.call(val); return true; } catch { return false; }
    }
    const tag = safeToStringTag(val);
    if (tag !== '[object Set]' && !hasCustomToStringTag(val)) return false;
    try {
      SetPrototypeValues.call(val);
      return true;
    } catch {
      return false;
    }
  }

  function isWeakMapValue(val) {
    return Boolean(val && typeof val === 'object' && (val instanceof WeakMap || safeToStringTag(val) === '[object WeakMap]'));
  }

  function isWeakSetValue(val) {
    return Boolean(val && typeof val === 'object' && (val instanceof WeakSet || safeToStringTag(val) === '[object WeakSet]'));
  }

  function isArrayBufferValue(val) {
    if (!val || typeof val !== 'object') return false;
    const tag = safeToStringTag(val);
    return tag === '[object ArrayBuffer]' || tag === '[object SharedArrayBuffer]';
  }

  function isDataViewValue(val) {
    return Boolean(val && typeof val === 'object' && safeToStringTag(val) === '[object DataView]');
  }

  function isTypedArrayValue(val) {
    return Boolean(val && typeof val === 'object' && ArrayBufferIsView(val) && !isDataViewValue(val) && !(BufferCtor && BufferCtor.isBuffer && BufferCtor.isBuffer(val)));
  }

  function isErrorValue(val) {
    if (!val || typeof val !== 'object') return false;
    return val instanceof Error || safeToStringTag(val) === '[object Error]';
  }

  function isURLValue(val) {
    return Boolean(val && typeof val === 'object' && ((typeof globalThis.URL === 'function' && val instanceof globalThis.URL) || safeToStringTag(val) === '[object URL]'));
  }

  function isURLSearchParamsValue(val) {
    return Boolean(val && typeof val === 'object' && ((typeof globalThis.URLSearchParams === 'function' && val instanceof globalThis.URLSearchParams) || safeToStringTag(val) === '[object URLSearchParams]'));
  }

  function isHeadersValue(val) {
    return Boolean(val && typeof val === 'object' && ((typeof globalThis.Headers === 'function' && val instanceof globalThis.Headers) || safeToStringTag(val) === '[object Headers]'));
  }

  function getBoxedPrimitive(val) {
    if (!val || typeof val !== 'object') return null;
    if (val instanceof Number) {
      try { return { kind: 'Number', value: NumberPrototypeValueOf.call(val) }; } catch {}
    }
    if (val instanceof Boolean) {
      try { return { kind: 'Boolean', value: BooleanPrototypeValueOf.call(val) }; } catch {}
    }
    if (val instanceof String) {
      try { return { kind: 'String', value: StringPrototypeValueOf.call(val) }; } catch {}
    }
    const tag = safeToStringTag(val);
    const customTag = tag !== '[object Number]' && tag !== '[object Boolean]' && tag !== '[object String]' && tag !== '[object BigInt]' && tag !== '[object Symbol]'
      ? hasCustomToStringTag(val)
      : true;
    if (!customTag) return null;
    if (tag === '[object Number]' || hasCustomToStringTag(val)) {
      try { return { kind: 'Number', value: NumberPrototypeValueOf.call(val) }; } catch {}
    }
    if (tag === '[object Boolean]' || hasCustomToStringTag(val)) {
      try { return { kind: 'Boolean', value: BooleanPrototypeValueOf.call(val) }; } catch {}
    }
    if (tag === '[object String]' || hasCustomToStringTag(val)) {
      try { return { kind: 'String', value: StringPrototypeValueOf.call(val) }; } catch {}
    }
    if (BigIntPrototypeValueOf && (tag === '[object BigInt]' || hasCustomToStringTag(val))) {
      try { return { kind: 'BigInt', value: BigIntPrototypeValueOf.call(val) }; } catch {}
    }
    if (tag === '[object Symbol]' || hasCustomToStringTag(val)) {
      try { return { kind: 'Symbol', value: SymbolPrototypeValueOf.call(val) }; } catch {}
    }
    return null;
  }

  function getConstructorName(val) {
    try {
      const proto = ObjectGetPrototypeOf(val);
      if (proto === null) return null;
      const ctor = proto.constructor;
      if (typeof ctor === 'function' && typeof ctor.name === 'string' && ctor.name.length > 0) {
        return ctor.name;
      }
      const tag = val[Symbol.toStringTag];
      if (typeof tag === 'string' && tag.length > 0) return tag;
    } catch {}
    return 'Object';
  }

  function formatFunctionTag(fn, isBun) {
    let src = '';
    try {
      src = FunctionPrototypeToString.call(fn);
    } catch {}
    const trimmed = src.trimStart();
    if (/^class(?:\s|\{)/.test(trimmed)) {
      const name = fn.name || '(anonymous)';
      let superName = '';
      try {
        const superCtor = ObjectGetPrototypeOf(fn);
        if (typeof superCtor === 'function' && superCtor.name) {
          superName = ` extends ${superCtor.name}`;
        }
      } catch {}
      return `[class ${name}${superName}]`;
    }
    let kind = 'Function';
    if (/^async\s+function\s*\*/.test(trimmed)) kind = 'AsyncGeneratorFunction';
    else if (/^async\s+function\b/.test(trimmed) || (/^async(?:\s*\(|\s+[A-Za-z_$])/.test(trimmed) && trimmed.includes('=>'))) kind = 'AsyncFunction';
    else if (/^function\s*\*/.test(trimmed)) kind = 'GeneratorFunction';
    else {
      const tag = safeToStringTag(fn);
      if (tag === '[object AsyncGeneratorFunction]') kind = 'AsyncGeneratorFunction';
      else if (tag === '[object AsyncFunction]') kind = 'AsyncFunction';
      else if (tag === '[object GeneratorFunction]') kind = 'GeneratorFunction';
    }
    const name = fn.name;
    let proto = null;
    try { proto = ObjectGetPrototypeOf(fn); } catch {}
    const hasName = name !== '' && name !== undefined;
    let head;
    if (proto === null) {
      head = hasName ? `[${kind} (null prototype): ${name}]` : `[${kind} (null prototype)]`;
    } else if (hasName) {
      head = `[${kind}: ${name}]`;
    } else {
      head = isBun ? `[${kind}]` : `[${kind} (anonymous)]`;
    }
    if (proto !== null && !isBun) {
      let protoCtorName = '';
      try {
        if (proto.constructor && typeof proto.constructor.name === 'string') {
          protoCtorName = proto.constructor.name;
        }
      } catch {}
      if (protoCtorName && protoCtorName !== kind && protoCtorName !== 'Function') {
        head += ` ${protoCtorName}`;
      }
    }
    if (!isBun) {
      try {
        if (ObjectPrototype.hasOwnProperty.call(fn, Symbol.toStringTag) && typeof fn[Symbol.toStringTag] === 'string') {
          const ownTag = fn[Symbol.toStringTag];
          if (ownTag && ownTag !== kind) head += ` [${ownTag}]`;
        }
      } catch {}
    }
    return head;
  }

  function formatNumberWithSeparator(numStr) {
    const neg = numStr.startsWith('-');
    const body = neg ? numStr.slice(1) : numStr;
    if (body.includes('e') || body.includes('E') || body === 'NaN' || body === 'Infinity') {
      return numStr;
    }
    const dot = body.indexOf('.');
    const intPart = dot === -1 ? body : body.slice(0, dot);
    const fracPart = dot === -1 ? '' : body.slice(dot + 1);
    const sepInt = intPart.length > 3 ? intPart.replace(/\B(?=(\d{3})+(?!\d))/g, '_') : intPart;
    let sepFrac = fracPart;
    if (fracPart.length > 3) {
      let out = '';
      for (let i = 0; i < fracPart.length; i++) {
        if (i > 0 && i % 3 === 0) out += '_';
        out += fracPart[i];
      }
      sepFrac = out;
    }
    return (neg ? '-' : '') + sepInt + (dot === -1 ? '' : '.' + sepFrac);
  }

  function formatNumberPlain(n, numericSeparator) {
    let s = ObjectIs(n, -0) ? '-0' : StringCtor(n);
    if (numericSeparator && NumberIsFinite(n)) {
      s = formatNumberWithSeparator(s);
    }
    return s;
  }

  function formatBigIntPlain(bi, numericSeparator) {
    let s = bi.toString();
    if (numericSeparator) s = formatNumberWithSeparator(s);
    return s + 'n';
  }

  function escapeStringForUtil(str, quote) {
    let out = '';
    for (let i = 0; i < str.length; i++) {
      const code = str.charCodeAt(i);
      if (code === 0x5c) out += '\\\\';
      else if (quote === "'" && code === 0x27) out += "\\'";
      else if (quote === '"' && code === 0x22) out += '\\"';
      else if (quote === '`' && code === 0x60) out += '\\`';
      else if (code === 0x0a) out += '\\n';
      else if (code === 0x0d) out += '\\r';
      else if (code === 0x09) out += '\\t';
      else if (code === 0x08) out += '\\b';
      else if (code === 0x0c) out += '\\f';
      else if (code === 0x0b) out += '\\v';
      else if (code < 0x20 || (code >= 0x7f && code <= 0x9f)) {
        out += '\\x' + code.toString(16).toUpperCase().padStart(2, '0');
      } else {
        out += str[i];
      }
    }
    return quote + out + quote;
  }

  function formatUtilString(str, maxStringLength) {
    let suffix = '';
    let body = str;
    if (typeof maxStringLength === 'number' && maxStringLength >= 0 && body.length > maxStringLength) {
      const rem = body.length - maxStringLength;
      body = body.slice(0, maxStringLength);
      suffix = `... ${rem} more character${rem === 1 ? '' : 's'}`;
    }
    let quoted;
    if (!body.includes("'")) {
      quoted = escapeStringForUtil(body, "'");
    } else if (!body.includes('"')) {
      quoted = escapeStringForUtil(body, '"');
    } else if (!body.includes('`') && !body.includes('${')) {
      quoted = escapeStringForUtil(body, '`');
    } else {
      quoted = escapeStringForUtil(body, "'");
    }
    return quoted + suffix;
  }

  function formatBunString(str, maxStringLength) {
    let suffix = '';
    let body = str;
    if (typeof maxStringLength === 'number' && maxStringLength >= 0 && body.length > maxStringLength) {
      const rem = body.length - maxStringLength;
      body = body.slice(0, maxStringLength);
      suffix = `... ${rem} more character${rem === 1 ? '' : 's'}`;
    }
    let out = '"';
    for (let i = 0; i < body.length; i++) {
      const code = body.charCodeAt(i);
      if (code === 0x5c) out += '\\\\';
      else if (code === 0x22) out += '\\"';
      else if (code === 0x0a) out += '\\n';
      else if (code === 0x0d) out += '\\r';
      else if (code === 0x09) out += '\\t';
      else if (code === 0x08) out += '\\b';
      else if (code === 0x0c) out += '\\f';
      else if (code < 0x20 || code === 0x7f) {
        out += '\\u' + code.toString(16).padStart(4, '0');
      } else {
        out += body[i];
      }
    }
    out += '"';
    return out + suffix;
  }

  function sortKeys(keys, sorted) {
    if (!sorted) return keys;
    if (typeof sorted === 'function') return keys.slice().sort(sorted);
    return keys.slice().sort();
  }

  function formatErrorFrames(stack, indent) {
    if (!stack || typeof stack !== 'string') return '';
    if (errorFormatterHooks.mapFrame === mapStackFrameLine && sourceMapByEmittedUrl.size === 0 && !stack.includes('?home-emitted')) {
      return indent ? stack.replace(/\n/g, '\n' + indent) : stack;
    }
    const lines = stack.split('\n');
    const out = [];
    for (let i = 0; i < lines.length; i++) {
      const mapped = errorFormatterHooks.mapFrame ? errorFormatterHooks.mapFrame(lines[i]) : lines[i];
      out.push(i === 0 ? mapped : indent + mapped);
    }
    return out.join('\n');
  }

  // =========================================================================
  // 1. Bun ConsoleObject Formatter (`Bun.inspect` + `console.*`)
  // =========================================================================
  function bunStylize(text, kind, colors) {
    if (!colors) return text;
    switch (kind) {
      case 'number':
      case 'bigint':
      case 'boolean':
      case 'null':
        return `\x1b[33m${text}\x1b[0m`;
      case 'undefined':
      case 'dim':
        return `\x1b[2m${text}\x1b[0m`;
      case 'string':
        return `\x1b[32m${text}\x1b[0m`;
      case 'symbol':
        return `\x1b[34m${text}\x1b[0m`;
      case 'regexp':
        return `\x1b[31m${text}\x1b[0m`;
      case 'date':
        return `\x1b[35m${text}\x1b[0m`;
      case 'special':
        return `\x1b[36m${text}\x1b[0m`;
      default:
        return text;
    }
  }

  function collectBunPrototypeAccessors(val, ownSet) {
    const out = [];
    try {
      let proto = ObjectGetPrototypeOf(val);
      while (proto && proto !== ObjectPrototype && proto !== ArrayPrototype && proto !== Function.prototype) {
        const names = ObjectGetOwnPropertyNames(proto);
        for (let i = 0; i < names.length; i++) {
          const k = names[i];
          if (k === 'constructor' || ownSet.has(k)) continue;
          const desc = ObjectGetOwnPropertyDescriptor(proto, k);
          if (desc && (desc.get || desc.set)) {
            ownSet.add(k);
            out.push([k, desc]);
          }
        }
        proto = ObjectGetPrototypeOf(proto);
      }
    } catch {}
    return out;
  }

  function bunInspectInternal(val, opts, depth, seen) {
    const maxDepth = opts.depth === null ? Infinity : (typeof opts.depth === 'number' ? opts.depth : 2);
    const colors = Boolean(opts.colors);
    const sorted = opts.sorted || false;
    const maxArrayLength = opts.maxArrayLength === null ? Infinity : (typeof opts.maxArrayLength === 'number' ? opts.maxArrayLength : 100);
    const maxStringLength = opts.maxStringLength === null ? Infinity : (typeof opts.maxStringLength === 'number' ? opts.maxStringLength : 10000);
    const customInspect = opts.customInspect !== false;
    const showHidden = Boolean(opts.showHidden);
    const indentStr = '  '.repeat(depth);
    const nextIndent = '  '.repeat(depth + 1);

    if (val === undefined) return bunStylize('undefined', 'undefined', colors);
    if (val === null) return bunStylize('null', 'null', colors);
    const t = typeof val;
    if (t === 'boolean') return bunStylize(val ? 'true' : 'false', 'boolean', colors);
    if (t === 'number') return bunStylize(formatNumberPlain(val, Boolean(opts.numericSeparator)), 'number', colors);
    if (t === 'bigint') return bunStylize(formatBigIntPlain(val, Boolean(opts.numericSeparator)), 'bigint', colors);
    if (t === 'symbol') return bunStylize(SymbolPrototypeToString.call(val), 'symbol', colors);
    if (t === 'string') return bunStylize(formatBunString(val, maxStringLength), 'string', colors);
    if (t === 'function') return bunStylize(formatFunctionTag(val, true), 'special', colors);
    try { ObjectGetPrototypeOf(val); } catch { return '<Revoked Proxy>'; }

    // Custom inspect symbols
    if (customInspect) {
      let fn = null;
      try {
        if (typeof val[BUN_CUSTOM_INSPECT] === 'function') fn = val[BUN_CUSTOM_INSPECT];
        else if (typeof val[CUSTOM_INSPECT] === 'function') fn = val[CUSTOM_INSPECT];
      } catch {}
      if (fn) {
        const customOpts = Object.assign({}, opts, {
          depth: maxDepth === Infinity ? null : maxDepth,
          stylize(text, styleType) { return utilStylize(StringCtor(text), styleType, { colors }); },
        });
        const res = fn.call(val, maxDepth - depth, customOpts, getPublicUtilInspect());
        if (typeof res === 'string') return res;
        if (res !== val) return bunInspectInternal(res, opts, depth, seen);
      }
    }

    if (isDateValue(val)) {
      const ms = DatePrototypeGetTime.call(val);
      return bunStylize(NumberIsNaN(ms) ? 'Invalid Date' : DatePrototypeToISOString.call(val), 'date', colors);
    }
    if (isRegExpValue(val)) {
      return bunStylize(RegExpPrototypeToString.call(val), 'regexp', colors);
    }

    // Boxed primitives (matching Bun 1.4.x)
    const boxed = getBoxedPrimitive(val);
    if (boxed) {
      if (boxed.kind === 'Number') return bunStylize(`[Number: ${formatNumberPlain(boxed.value, false)}]`, 'number', colors);
      if (boxed.kind === 'Boolean') return bunStylize(`[Boolean: ${boxed.value ? 'true' : 'false'}]`, 'boolean', colors);
      if (boxed.kind === 'String') return bunStylize(formatBunString(boxed.value, maxStringLength), 'string', colors);
      if (boxed.kind === 'BigInt') return bunStylize(`[BigInt: ${boxed.value}n]`, 'bigint', colors);
      if (boxed.kind === 'Symbol') return bunStylize(`[Symbol: ${SymbolPrototypeToString.call(boxed.value)}]`, 'symbol', colors);
    }

    if (isPromiseValue(val)) {
      const pState = val[Symbol.for('home.promiseInspectState')];
      if (pState && pState.status === 'fulfilled') {
        const inner = formatBunValue(pState.value, depth - 1, indent, maxArrayLength, maxStringLength, colors, seen, custom);
        return `Promise { ${inner} }`;
      }
      if (pState && pState.status === 'rejected') {
        const inner = formatBunValue(pState.reason, depth - 1, indent, maxArrayLength, maxStringLength, colors, seen, custom);
        return `Promise { <rejected> ${inner} }`;
      }
      return 'Promise { <pending> }';
    }
    if (isWeakMapValue(val)) return 'WeakMap {}';
    if (isWeakSetValue(val)) return 'WeakSet {}';

    if (BufferCtor && BufferCtor.isBuffer && BufferCtor.isBuffer(val)) {
      const hex = [];
      const limit = Math.min(val.length, 50);
      for (let i = 0; i < limit; i++) hex.push(val[i].toString(16).padStart(2, '0'));
      const more = val.length > 50 ? ` ... ${val.length - 50} more bytes` : '';
      return hex.length === 0 ? '<Buffer >' : `<Buffer ${hex.join(' ')}${more}>`;
    }

    if (isArrayBufferValue(val)) {
      const ctorName = safeToStringTag(val) === '[object SharedArrayBuffer]' ? 'SharedArrayBuffer' : 'ArrayBuffer';
      const u8 = new Uint8Array(val);
      return formatBunTypedValues(ctorName, u8, maxArrayLength, indentStr, nextIndent, colors, false);
    }
    if (isDataViewValue(val)) {
      const u8 = new Uint8Array(val.buffer, val.byteOffset, val.byteLength);
      return formatBunTypedValues('DataView', u8, maxArrayLength, indentStr, nextIndent, colors, false);
    }
    if (isTypedArrayValue(val)) {
      const ctorName = getConstructorName(val) || 'TypedArray';
      const isBig = ctorName.startsWith('Big');
      return formatBunTypedValues(ctorName, val, maxArrayLength, indentStr, nextIndent, colors, isBig);
    }

    if (isErrorValue(val)) {
      return formatBunError(val, opts, depth, seen, indentStr, nextIndent);
    }

    if (isURLValue(val)) {
      return formatURLObject(val, indentStr, nextIndent, colors, opts, depth, maxDepth);
    }

    if (isURLSearchParamsValue(val)) {
      const grouped = new Map();
      try {
        for (const [k, v] of val.entries()) {
          if (grouped.has(k)) {
            const prev = grouped.get(k);
            if (Array.isArray(prev)) prev.push(v);
            else grouped.set(k, [prev, v]);
          } else {
            grouped.set(k, v);
          }
        }
      } catch {}
      if (grouped.size === 0) return 'URLSearchParams {}';
      const pairs = [];
      for (const [k, v] of grouped.entries()) {
        const keyStr = bunStylize(formatBunString(k, maxStringLength), 'string', colors);
        const valStr = Array.isArray(v)
          ? `[ ${v.map(item => bunStylize(formatBunString(item, maxStringLength), 'string', colors)).join(', ')} ]`
          : bunStylize(formatBunString(v, maxStringLength), 'string', colors);
        pairs.push(`${nextIndent}${keyStr}: ${valStr},`);
      }
      return `URLSearchParams {\n${pairs.join('\n')}\n${indentStr}}`;
    }

    if (isHeadersValue(val)) {
      const pairs = [];
      try {
        const entries = [];
        val.forEach((v, k) => entries.push([k, v]));
        entries.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0));
        for (let i = 0; i < entries.length; i++) {
          pairs.push(`${nextIndent}${bunStylize(formatBunString(entries[i][0], maxStringLength), 'string', colors)}: ${bunStylize(formatBunString(entries[i][1], maxStringLength), 'string', colors)},`);
        }
      } catch {}
      if (pairs.length === 0) return 'Headers {}';
      return `Headers {\n${pairs.join('\n')}\n${indentStr}}`;
    }

    if (!seen) seen = new Set();
    if (seen.has(val)) return bunStylize('[Circular]', 'special', colors);

    if (depth > maxDepth) {
      if (ArrayIsArray(val)) return bunStylize('[Array ...]', 'special', colors);
      if (isMapValue(val)) return bunStylize('[Map ...]', 'special', colors);
      if (isSetValue(val)) return bunStylize('[Set ...]', 'special', colors);
      return bunStylize('[Object ...]', 'special', colors);
    }

    seen.add(val);
    try {
      if (ArrayIsArray(val)) {
        return formatBunArray(val, opts, depth, seen, indentStr, nextIndent, maxArrayLength, colors);
      }
      if (isMapValue(val)) {
        if (val.size === 0) return 'Map {}';
        const lines = [];
        let count = 0;
        for (const [k, v] of MapPrototypeEntries.call(val)) {
          if (count >= maxArrayLength) {
            lines.push(`${nextIndent}... ${val.size - count} more items`);
            break;
          }
          lines.push(`${nextIndent}${bunInspectInternal(k, opts, depth + 1, seen)}: ${bunInspectInternal(v, opts, depth + 1, seen)},`);
          count++;
        }
        return `Map(${val.size}) {\n${lines.join('\n')}\n${indentStr}}`;
      }
      if (isSetValue(val)) {
        if (val.size === 0) return 'Set {}';
        const lines = [];
        let count = 0;
        for (const item of SetPrototypeValues.call(val)) {
          if (count >= maxArrayLength) {
            lines.push(`${nextIndent}... ${val.size - count} more items`);
            break;
          }
          lines.push(`${nextIndent}${bunInspectInternal(item, opts, depth + 1, seen)},`);
          count++;
        }
        return `Set(${val.size}) {\n${lines.join('\n')}\n${indentStr}}`;
      }

      // Plain or class object
      const proto = ObjectGetPrototypeOf(val);
      const ctorName = proto === null ? '[Object: null prototype]' : getConstructorName(val);
      const prefix = ctorName === 'Object' ? '' : `${ctorName} `;

      let ownNames = showHidden ? ObjectGetOwnPropertyNames(val) : ObjectKeys(val);
      ownNames = sortKeys(ownNames, sorted);
      const ownSyms = ObjectGetOwnPropertySymbols(val).filter(sym => {
        if (showHidden) return true;
        const d = ObjectGetOwnPropertyDescriptor(val, sym);
        return Boolean(d && d.enumerable);
      });

      const seenNames = new Set(ownNames);
      const protoAccessors = proto !== null && proto !== ObjectPrototype ? collectBunPrototypeAccessors(val, seenNames) : [];

      const lines = [];
      for (let i = 0; i < ownNames.length; i++) {
        const k = ownNames[i];
        const desc = ObjectGetOwnPropertyDescriptor(val, k);
        const keyStr = isValidIdentifierKey(k) ? k : formatBunString(k, maxStringLength);
        lines.push(`${nextIndent}${keyStr}: ${formatBunDescriptorValue(val, desc, opts, depth + 1, seen, colors)},`);
      }
      for (let i = 0; i < protoAccessors.length; i++) {
        const [k, desc] = protoAccessors[i];
        const keyStr = isValidIdentifierKey(k) ? k : formatBunString(k, maxStringLength);
        lines.push(`${nextIndent}${keyStr}: ${formatBunDescriptorValue(val, desc, opts, depth + 1, seen, colors)},`);
      }
      for (let i = 0; i < ownSyms.length; i++) {
        const sym = ownSyms[i];
        const desc = ObjectGetOwnPropertyDescriptor(val, sym);
        const keyStr = `[${SymbolPrototypeToString.call(sym)}]`;
        lines.push(`${nextIndent}${keyStr}: ${formatBunDescriptorValue(val, desc, opts, depth + 1, seen, colors)},`);
      }

      if (lines.length === 0) return `${prefix}{}`;
      if (opts.compact === true) {
        const inline = lines.map(l => l.trim().replace(/,$/, '')).join(', ');
        return `${prefix}{ ${inline} }`;
      }
      return `${prefix}{\n${lines.join('\n')}\n${indentStr}}`;
    } finally {
      seen.delete(val);
    }
  }

  function formatBunDescriptorValue(obj, desc, opts, depth, seen, colors) {
    if (!desc) return bunStylize('undefined', 'undefined', colors);
    if (desc.get || desc.set) {
      if (opts.getters && desc.get) {
        try {
          const v = desc.get.call(obj);
          const tag = desc.set ? 'Getter/Setter' : 'Getter';
          return `[${tag}: ${bunInspectInternal(v, opts, depth, seen)}]`;
        } catch {}
      }
      if (desc.get && desc.set) return bunStylize('[Getter/Setter]', 'special', colors);
      return bunStylize(desc.get ? '[Getter]' : '[Setter]', 'special', colors);
    }
    return bunInspectInternal(desc.value, opts, depth, seen);
  }

  function formatBunTypedValues(ctorName, arr, maxArrayLength, indentStr, nextIndent, colors, isBig) {
    const len = arr.length;
    if (len === 0) return `${ctorName}(0) []`;
    const limit = Math.min(len, maxArrayLength);
    const items = [];
    for (let i = 0; i < limit; i++) {
      items.push(isBig
        ? bunStylize(formatBigIntPlain(arr[i], false), 'bigint', colors)
        : bunStylize(formatNumberPlain(arr[i], false), 'number', colors));
    }
    if (len > limit) items.push(`... ${len - limit} more items`);
    const single = `${ctorName}(${len}) [ ${items.join(', ')} ]`;
    if (stripAnsi(single).length <= 80) return single;
    return `${ctorName}(${len}) [\n${nextIndent}${items.join(', ')}\n${indentStr}]`;
  }

  function formatBunArray(arr, opts, depth, seen, indentStr, nextIndent, maxArrayLength, colors) {
    const len = arr.length;
    const extraKeys = ObjectKeys(arr).filter(k => !isArrayIndex(k));
    if (len === 0 && extraKeys.length === 0) return '[]';

    const items = [];
    let hasNestedMultiline = false;
    let hasNestedCollection = false;
    let i = 0;
    let shown = 0;
    while (i < len && shown < maxArrayLength) {
      if (!(i in arr)) {
        let holeCount = 0;
        while (i < len && !(i in arr)) {
          holeCount++;
          i++;
        }
        items.push(holeCount === 1 ? 'empty item' : `${holeCount} x empty items`);
        shown++;
      } else {
        const item = arr[i];
        if (item && typeof item === 'object' && !seen.has(item)) hasNestedCollection = true;
        const formatted = bunInspectInternal(item, opts, depth + 1, seen);
        if (formatted.includes('\n')) hasNestedMultiline = true;
        items.push(formatted);
        i++;
        shown++;
      }
    }
    if (i < len) {
      const rem = len - i;
      items.push(`... ${rem} more item${rem === 1 ? '' : 's'}`);
    }
    for (let j = 0; j < extraKeys.length; j++) {
      const k = extraKeys[j];
      const keyStr = isValidIdentifierKey(k) ? k : formatBunString(k, 10000);
      items.push(`${keyStr}: ${bunInspectInternal(arr[k], opts, depth + 1, seen)}`);
    }

    const single = `[ ${items.join(', ')} ]`;
    const singleWidth = stripAnsi(single).length;
    if (!hasNestedMultiline && !hasNestedCollection && (singleWidth <= 60 || (items.length <= 2 && singleWidth <= 160))) {
      return single;
    }
    if (!hasNestedMultiline && singleWidth <= 76) {
      return `[\n${nextIndent}${items.join(', ')}\n${indentStr}]`;
    }
    const lines = items.map(it => nextIndent + it.replace(/\n/g, '\n' + nextIndent));
    return `[\n${lines.join(',\n')}\n${indentStr}]`;
  }

  function formatBunError(err, opts, depth, seen, indentStr, nextIndent) {
    const rawStack = err.stack;
    const header = rawStack
      ? formatErrorFrames(rawStack, indentStr)
      : `${err.name || 'Error'}${err.message ? ': ' + err.message : ''}`;
    let excerpt = '';
    if (typeof rawStack === 'string' && typeof errorFormatterHooks.sourceLines === 'function') {
      const stackLines = rawStack.split('\n');
      for (let i = 1; i < stackLines.length; i++) {
        const parsed = parseRawStackFrame(stackLines[i]);
        if (!parsed) continue;
        const mapped = mapParsedFrame(parsed);
        const lines = errorFormatterHooks.sourceLines(mapped.file, mapped.line, mapped.column);
        if (lines && lines.length > 0) {
          excerpt = lines.map(l => indentStr + l).join('\n') + '\n';
          break;
        }
      }
    }
    const extraKeys = ObjectKeys(err).filter(k => k !== 'name' && k !== 'message' && k !== 'stack' && k !== 'cause');
    const extras = [];
    for (let i = 0; i < extraKeys.length; i++) {
      const k = extraKeys[i];
      const keyStr = isValidIdentifierKey(k) ? k : formatBunString(k, 10000);
      extras.push(`${nextIndent}${keyStr}: ${bunInspectInternal(err[k], opts, depth + 1, seen)},`);
    }
    let out = excerpt + header;
    if (extras.length > 0) {
      out += '\n' + extras.join('\n');
    }
    if (ObjectPrototype.hasOwnProperty.call(err, 'cause') && err.cause !== undefined) {
      out += '\n' + indentStr + 'cause: ' + bunInspectInternal(err.cause, opts, depth + 1, seen);
    }
    return out;
  }

  function formatURLObject(url, indentStr, nextIndent, colors, opts, depth, maxDepth) {
    const ctorName = getConstructorName(url) || 'URL';
    if (typeof depth === 'number' && typeof maxDepth === 'number' && depth > maxDepth) {
      return `${ctorName} {}`;
    }
    const spEntries = [];
    try {
      for (const [k, v] of url.searchParams.entries()) {
        spEntries.push(`${escapeStringForUtil(k, "'")} => ${escapeStringForUtil(v, "'")}`);
      }
    } catch {}
    const spStr = spEntries.length === 0 ? 'URLSearchParams {}' : `URLSearchParams { ${spEntries.join(', ')} }`;
    const s = v => colors ? `\x1b[32m${escapeStringForUtil(StringCtor(v), "'")}\x1b[39m` : escapeStringForUtil(StringCtor(v), "'");
    const fields = [
      `href: ${s(url.href)}`,
      `origin: ${s(url.origin)}`,
      `protocol: ${s(url.protocol)}`,
      `username: ${s(url.username)}`,
      `password: ${s(url.password)}`,
      `host: ${s(url.host)}`,
      `hostname: ${s(url.hostname)}`,
      `port: ${s(url.port)}`,
      `pathname: ${s(url.pathname)}`,
      `search: ${s(url.search)}`,
      `searchParams: ${spStr}`,
      `hash: ${s(url.hash)}`,
    ];
    if (opts && opts.showHidden) {
      const href = StringCtor(url.href || '');
      const proto = StringCtor(url.protocol || '');
      const user = StringCtor(url.username || '');
      const pass = StringCtor(url.password || '');
      const hostname = StringCtor(url.hostname || '');
      const portStr = StringCtor(url.port || '');
      const pathname = StringCtor(url.pathname || '');
      const search = StringCtor(url.search || '');
      const hash = StringCtor(url.hash || '');
      const protocolEnd = proto.length;
      const hasAuthority = href.slice(protocolEnd, protocolEnd + 2) === '//';
      const authStart = hasAuthority ? protocolEnd + 2 : protocolEnd;
      const usernameEnd = authStart + user.length;
      const hasCreds = user.length > 0 || pass.length > 0;
      const hostStart = hasCreds ? (usernameEnd + (pass.length > 0 ? 1 + pass.length : 0)) : authStart;
      const hostActualStart = hasCreds ? hostStart + 1 : hostStart;
      const hostEnd = hostActualStart + hostname.length;
      const pathnameStart = hostEnd + (portStr.length > 0 ? 1 + portStr.length : 0);
      const searchStart = pathnameStart + pathname.length;
      const hashStart = searchStart + search.length;
      const schemeTypes = { 'http:': 0, 'https:': 2, 'ws:': 3, 'ftp:': 4, 'wss:': 5, 'file:': 6 };
      const schemeType = ObjectPrototype.hasOwnProperty.call(schemeTypes, proto) ? schemeTypes[proto] : 1;
      const portVal = portStr.length > 0 ? Number(portStr) : null;
      const ctxIndent = nextIndent + '  ';
      const ctxFields = [
        `href: ${s(href)}`,
        `protocol_end: ${protocolEnd}`,
        `username_end: ${usernameEnd}`,
        `host_start: ${hostStart}`,
        `host_end: ${hostEnd}`,
        `pathname_start: ${pathnameStart}`,
        `search_start: ${searchStart}`,
        `hash_start: ${hashStart}`,
        `port: ${portVal}`,
        `scheme_type: ${schemeType}`,
        `[hasPort]: [Getter]`,
        `[hasSearch]: [Getter]`,
        `[hasHash]: [Getter]`,
      ];
      fields.push(`Symbol(context): URLContext {\n${ctxFields.map(f => ctxIndent + f).join(',\n')}\n${nextIndent}}`);
    }
    return `${ctorName} {\n${fields.map(f => nextIndent + f).join(',\n')}\n${indentStr}}`;
  }

  function bunInspect(value, options) {
    const opts = options && typeof options === 'object' ? options : {};
    return bunInspectInternal(value, opts, 0, null);
  }
  bunInspect.custom = CUSTOM_INSPECT;

  // =========================================================================
  // 2. Node / Bun `util.inspect` Formatter (`src/js/internal/util/inspect.js`)
  // =========================================================================
  function utilStylize(text, styleType, opts) {
    if (!opts.colors) return text;
    const style = utilInspectStyles[styleType];
    const codes = style && utilInspectColors[style];
    if (!codes) return text;
    return `\x1b[${codes[0]}m${text}\x1b[${codes[1]}m`;
  }

  function utilStylizeRegExp(text, opts) {
    if (!opts.colors) return text;
    const lastSlash = text.lastIndexOf('/');
    if (lastSlash <= 0) return utilStylize(text, 'regexp', opts);
    const body = text.slice(1, lastSlash);
    const flags = text.slice(lastSlash + 1);
    return `\x1b[32m/\x1b[39m\x1b[33m${body}\x1b[39m\x1b[32m/${flags}\x1b[39m`;
  }

  let activeInspectBudget = null;

  function findCircularTargets(root, maxDepth, showHidden) {
    const visiting = new Set();
    const circular = new Set();
    const effMaxDepth = Math.min(maxDepth, 64);
    const maxSteps = 2000;
    let steps = 0;
    function walk(val, depth) {
      if (!val || (typeof val !== 'object' && typeof val !== 'function')) return;
      if (visiting.has(val)) {
        circular.add(val);
        return;
      }
      if (depth > effMaxDepth || ++steps > maxSteps) return;
      try { ObjectGetPrototypeOf(val); } catch { return; }
      if (typeof val === 'object' && (isDateValue(val) || isRegExpValue(val) || isWeakMapValue(val) || isWeakSetValue(val) || isPromiseValue(val) || isTypedArrayValue(val) || isArrayBufferValue(val) || (BufferCtor && BufferCtor.isBuffer && BufferCtor.isBuffer(val)))) {
        return;
      }
      visiting.add(val);
      try {
        if (typeof val === 'function') {
          const keys = showHidden ? ObjectGetOwnPropertyNames(val) : ObjectKeys(val);
          for (let i = 0; i < keys.length; i++) {
            if (++steps > maxSteps) break;
            const d = ObjectGetOwnPropertyDescriptor(val, keys[i]);
            if (d && !d.get && !d.set) walk(d.value, depth + 1);
          }
        } else if (ArrayIsArray(val)) {
          const limit = Math.min(val.length, 200);
          for (let i = 0; i < limit; i++) {
            if (++steps > maxSteps) break;
            if (i in val) walk(val[i], depth + 1);
          }
        } else if (isMapValue(val)) {
          let c = 0;
          for (const [k, v] of MapPrototypeEntries.call(val)) {
            if (c++ >= 200 || ++steps > maxSteps) break;
            walk(k, depth + 1);
            walk(v, depth + 1);
          }
        } else if (isSetValue(val)) {
          let c = 0;
          for (const item of SetPrototypeValues.call(val)) {
            if (c++ >= 200 || ++steps > maxSteps) break;
            walk(item, depth + 1);
          }
        } else {
          const keys = ObjectGetOwnPropertyNames(val);
          for (let i = 0; i < keys.length; i++) {
            if (++steps > maxSteps) break;
            const d = ObjectGetOwnPropertyDescriptor(val, keys[i]);
            if (d && !d.get && !d.set) walk(d.value, depth + 1);
          }
        }
      } catch {}
      visiting.delete(val);
    }
    walk(root, 0);
    return circular;
  }

  let lastCompactHeight = 0;

  function utilInspectInternal(val, opts, depth, seen, circSet, circIds) {
    lastCompactHeight = 0;
    if (depth > 600) {
      return utilStylize('[Object: Inspection interrupted prematurely. Maximum call stack size exceeded.]', 'special', opts);
    }
    const maxDepth = opts.depth === null ? Infinity : (typeof opts.depth === 'number' ? opts.depth : utilDefaultOptions.depth);
    const breakLength = typeof opts.breakLength === 'number' ? opts.breakLength : utilDefaultOptions.breakLength;
    const compact = opts.compact !== undefined ? opts.compact : utilDefaultOptions.compact;
    const maxArrayLength = opts.maxArrayLength === null ? Infinity : (typeof opts.maxArrayLength === 'number' ? opts.maxArrayLength : utilDefaultOptions.maxArrayLength);
    const maxStringLength = opts.maxStringLength === null ? Infinity : (typeof opts.maxStringLength === 'number' ? opts.maxStringLength : utilDefaultOptions.maxStringLength);
    const showHidden = Boolean(opts.showHidden);
    const sorted = opts.sorted || false;
    const customInspect = opts.customInspect !== false;
    const numericSeparator = Boolean(opts.numericSeparator);
    const indentStr = '  '.repeat(depth);
    const nextIndent = '  '.repeat(depth + 1);

    if (val === undefined) return utilStylize('undefined', 'undefined', opts);
    if (val === null) return utilStylize('null', 'null', opts);
    const t = typeof val;
    if (t === 'boolean') return utilStylize(val ? 'true' : 'false', 'boolean', opts);
    if (t === 'number') return utilStylize(formatNumberPlain(val, numericSeparator), 'number', opts);
    if (t === 'bigint') return utilStylize(formatBigIntPlain(val, numericSeparator), 'bigint', opts);
    if (t === 'symbol') return utilStylize(SymbolPrototypeToString.call(val), 'symbol', opts);
    if (t === 'string') {
      const formatted = formatUtilString(val, maxStringLength);
      if (opts.compact !== true && val.indexOf('\n') !== -1 && formatted.length > breakLength && (typeof maxStringLength !== 'number' || val.length <= maxStringLength)) {
        const parts = val.split('\n');
        const lines = [];
        for (let i = 0; i < parts.length; i++) {
          const seg = i < parts.length - 1 ? parts[i] + '\n' : parts[i];
          if (i === parts.length - 1 && seg === '') continue;
          lines.push(utilStylize(formatUtilString(seg, Infinity), 'string', opts));
        }
        if (lines.length > 1) return lines.join(` +\n${nextIndent}`);
      }
      return utilStylize(formatted, 'string', opts);
    }
    const proxyMap = globalThis.__home_proxy_details;
    const pInfo = proxyMap && (t === 'object' || t === 'function') ? proxyMap.get(val) : null;
    if (pInfo) {
      if (pInfo.revoked) return '<Revoked Proxy>';
      if (opts.showProxy) {
        if (depth > maxDepth) return utilStylize('Proxy [Array]', 'special', opts);
        const tStr = utilInspectInternal(pInfo.target, opts, depth + 1, seen, circSet, circIds);
        const hStr = utilInspectInternal(pInfo.handler, opts, depth + 1, seen, circSet, circIds);
        const single = `Proxy [ ${tStr}, ${hStr} ]`;
        if (tStr.indexOf('\n') === -1 && hStr.indexOf('\n') === -1 && stripAnsi(single).length <= breakLength) {
          return single;
        }
        return `Proxy [\n${nextIndent}${tStr},\n${nextIndent}${hStr}\n${indentStr}]`;
      }
      let inner = pInfo.target;
      while (inner && (typeof inner === 'object' || typeof inner === 'function')) {
        const nextInfo = proxyMap.get(inner);
        if (!nextInfo) break;
        if (nextInfo.revoked) return '<Revoked Proxy>';
        inner = nextInfo.target;
      }
      if (customInspect && inner && (typeof inner === 'object' || typeof inner === 'function')) {
        let fn = null;
        try {
          if (typeof inner[CUSTOM_INSPECT] === 'function') fn = inner[CUSTOM_INSPECT];
        } catch {}
        if (fn) {
          const customOpts = Object.assign({}, utilDefaultOptions, opts, {
            depth: maxDepth === Infinity ? null : maxDepth,
            stylize(text, styleType) { return utilStylize(StringCtor(text), styleType, opts); },
          });
          const res = fn.call(val, maxDepth - depth, customOpts, getPublicUtilInspect());
          if (typeof res === 'string') return res;
          if (res !== val) return utilInspectInternal(res, opts, depth, seen, circSet, circIds);
        }
      }
      return utilInspectInternal(inner, opts, depth, seen, circSet, circIds);
    }
    if (t === 'function') {
      const fnOwnNames = showHidden ? ObjectGetOwnPropertyNames(val) : ObjectKeys(val);
      const fnOwnSyms = ObjectGetOwnPropertySymbols(val).filter(sym => {
        if (showHidden) return true;
        const d = ObjectGetOwnPropertyDescriptor(val, sym);
        return Boolean(d && d.enumerable);
      });
      if (fnOwnNames.length === 0 && fnOwnSyms.length === 0) {
        return utilStylize(formatFunctionTag(val, false), 'special', opts);
      }
      if (seen.has(val)) {
        const id = circIds.get(val);
        return utilStylize(id !== undefined ? `[Circular *${id}]` : '[Circular]', 'special', opts);
      }
      if (depth > maxDepth) {
        return utilStylize(formatFunctionTag(val, false), 'special', opts);
      }
      let fnRefPrefix = '';
      if (circSet.has(val) && !circIds.has(val)) {
        const id = circIds.size + 1;
        circIds.set(val, id);
        fnRefPrefix = utilStylize(`<ref *${id}>`, 'special', opts) + ' ';
      }
      const fnTag = utilStylize(formatFunctionTag(val, false), 'special', opts);
      seen.add(val);
      try {
        const sortedNames = sortKeys(fnOwnNames, sorted);
        const fnPairs = [];
        for (let i = 0; i < sortedNames.length; i++) {
          const k = sortedNames[i];
          const desc = ObjectGetOwnPropertyDescriptor(val, k);
          const keyBase = isValidIdentifierKey(k) ? k : formatUtilString(k, maxStringLength);
          const keyStr = desc && !desc.enumerable ? `[${keyBase}]` : keyBase;
          fnPairs.push(`${keyStr}: ${formatUtilDescriptorValue(val, desc, opts, depth + 1, seen, circSet, circIds)}`);
        }
        for (let i = 0; i < fnOwnSyms.length; i++) {
          const sym = fnOwnSyms[i];
          const desc = ObjectGetOwnPropertyDescriptor(val, sym);
          const symStr = utilStylize(SymbolPrototypeToString.call(sym), 'symbol', opts);
          const keyStr = desc && !desc.enumerable ? `[${symStr}]` : symStr;
          fnPairs.push(`${keyStr}: ${formatUtilDescriptorValue(val, desc, opts, depth + 1, seen, circSet, circIds)}`);
        }
        const hasMulti = fnPairs.some(p => p.includes('\n'));
        const single = `${fnRefPrefix}${fnTag} { ${fnPairs.join(', ')} }`;
        const compactLimit = typeof compact === 'number' ? compact : (compact === true ? Infinity : 0);
        if (!hasMulti && compact !== false && fnPairs.length <= compactLimit && stripAnsi(single).length <= breakLength) {
          return single;
        }
        const lines = fnPairs.map(p => nextIndent + p);
        return `${fnRefPrefix}${fnTag} {\n${lines.join(',\n')}\n${indentStr}}`;
      } finally {
        seen.delete(val);
      }
    }
    try { ObjectGetPrototypeOf(val); } catch (e) {
      if (e instanceof TypeError && /revoked/i.test(String(e.message || ''))) return '<Revoked Proxy>';
    }

    if (customInspect) {
      let fn = null;
      try {
        if (typeof val[CUSTOM_INSPECT] === 'function') fn = val[CUSTOM_INSPECT];
      } catch {}
      if (fn) {
        const customOpts = Object.assign({}, utilDefaultOptions, opts, {
          depth: maxDepth === Infinity ? null : maxDepth,
          stylize(text, styleType) { return utilStylize(StringCtor(text), styleType, opts); },
        });
        const res = fn.call(val, maxDepth - depth, customOpts, getPublicUtilInspect());
        if (typeof res === 'string') return depth > 0 && res.includes('\n') ? res.replace(/\n/g, '\n' + indentStr) : res;
        if (res !== val) return utilInspectInternal(res, opts, depth, seen, circSet, circIds);
      }
    }

    if (isDateValue(val)) {
      const ms = DatePrototypeGetTime.call(val);
      return utilStylize(NumberIsNaN(ms) ? 'Invalid Date' : DatePrototypeToISOString.call(val), 'date', opts);
    }
    if (isRegExpValue(val)) {
      return utilStylizeRegExp(RegExpPrototypeToString.call(val), opts);
    }

    const boxed = getBoxedPrimitive(val);
    if (boxed) {
      let baseTag;
      if (boxed.kind === 'Number') baseTag = utilStylize(`[Number: ${formatNumberPlain(boxed.value, numericSeparator)}]`, 'number', opts);
      else if (boxed.kind === 'Boolean') baseTag = utilStylize(`[Boolean: ${boxed.value ? 'true' : 'false'}]`, 'boolean', opts);
      else if (boxed.kind === 'String') baseTag = utilStylize(`[String: ${formatUtilString(boxed.value, maxStringLength)}]`, 'string', opts);
      else if (boxed.kind === 'BigInt') baseTag = utilStylize(`[BigInt: ${formatBigIntPlain(boxed.value, numericSeparator)}]`, 'bigint', opts);
      else baseTag = utilStylize(`[Symbol: ${SymbolPrototypeToString.call(boxed.value)}]`, 'symbol', opts);
      const rawBoxNames = showHidden ? ObjectGetOwnPropertyNames(val) : ObjectKeys(val);
      const strLen = boxed.kind === 'String' ? boxed.value.length : 0;
      const boxNames = boxed.kind === 'String'
        ? rawBoxNames.filter(k => {
            if (k === 'length') return showHidden;
            const n = NumberCtor(k);
            return !(NumberCtor.isInteger(n) && n >= 0 && n < strLen && String(n) === k);
          })
        : rawBoxNames;
      const boxSyms = ObjectGetOwnPropertySymbols(val).filter(sym => {
        if (showHidden) return true;
        const d = ObjectGetOwnPropertyDescriptor(val, sym);
        return Boolean(d && d.enumerable);
      });
      if (boxNames.length === 0 && boxSyms.length === 0) return baseTag;
      const bPairs = [];
      const sortedBoxNames = sortKeys(boxNames, sorted);
      for (let i = 0; i < sortedBoxNames.length; i++) {
        const k = sortedBoxNames[i];
        const desc = ObjectGetOwnPropertyDescriptor(val, k);
        const keyBase = isValidIdentifierKey(k) ? k : formatUtilString(k, maxStringLength);
        const keyStr = desc && !desc.enumerable ? `[${keyBase}]` : keyBase;
        bPairs.push(`${keyStr}: ${formatUtilDescriptorValue(val, desc, opts, depth + 1, seen, circSet, circIds)}`);
      }
      for (let i = 0; i < boxSyms.length; i++) {
        const sym = boxSyms[i];
        const desc = ObjectGetOwnPropertyDescriptor(val, sym);
        const symStr = utilStylize(SymbolPrototypeToString.call(sym), 'symbol', opts);
        const keyStr = desc && !desc.enumerable ? `[${symStr}]` : symStr;
        bPairs.push(`${keyStr}: ${formatUtilDescriptorValue(val, desc, opts, depth + 1, seen, circSet, circIds)}`);
      }
      const bSingle = `${baseTag} { ${bPairs.join(', ')} }`;
      if (!bSingle.includes('\n') && compact !== false && stripAnsi(bSingle).length <= breakLength) return bSingle;
      return `${baseTag} {\n${bPairs.map(bp => nextIndent + bp).join(',\n')}\n${indentStr}}`;
    }

    if (isPromiseValue(val)) {
      const pState = val[Symbol.for('home.promiseInspectState')];
      if (pState && pState.status === 'fulfilled') {
        const inner = utilInspectInternal(pState.value, opts, depth + 1, seen, circSet, circIds);
        return `Promise { ${inner} }`;
      }
      if (pState && pState.status === 'rejected') {
        const inner = utilInspectInternal(pState.reason, opts, depth + 1, seen, circSet, circIds);
        return `Promise { <rejected> ${inner} }`;
      }
      return 'Promise { <pending> }';
    }
    if (isWeakMapValue(val)) return 'WeakMap { <items unknown> }';
    if (isWeakSetValue(val)) return 'WeakSet { <items unknown> }';

    if (BufferCtor && BufferCtor.isBuffer && BufferCtor.isBuffer(val)) {
      const hex = [];
      const limit = Math.min(val.length, 50);
      for (let i = 0; i < limit; i++) hex.push(val[i].toString(16).padStart(2, '0'));
      const more = val.length > 50 ? ` ... ${val.length - 50} more bytes` : '';
      return hex.length === 0 ? '<Buffer >' : `<Buffer ${hex.join(' ')}${more}>`;
    }

    if (isArrayBufferValue(val)) {
      const isShared = safeToStringTag(val) === '[object SharedArrayBuffer]';
      const ctorName = isShared ? 'SharedArrayBuffer' : 'ArrayBuffer';
      const u8 = new Uint8Array(val);
      const limit = Math.min(u8.length, 50);
      const hex = [];
      for (let i = 0; i < limit; i++) hex.push(u8[i].toString(16).padStart(2, '0'));
      const more = u8.length > 50 ? ` ... ${u8.length - 50} more bytes` : '';
      const bytesStr = hex.length === 0 ? '' : `${hex.join(' ')}${more}`;
      const extraKeys = ObjectKeys(val);
      if (extraKeys.length === 0) {
        return `${ctorName} { [Uint8Contents]: <${bytesStr}>, byteLength: ${u8.byteLength} }`;
      }
      const parts = [`[Uint8Contents]: <${bytesStr}>`, `byteLength: ${u8.byteLength}`];
      for (let i = 0; i < extraKeys.length; i++) {
        const k = extraKeys[i];
        const kStr = isValidIdentifierKey(k) ? k : formatUtilString(k, maxStringLength);
        parts.push(`${kStr}: ${utilInspectInternal(val[k], opts, depth + 1, seen, circSet, circIds)}`);
      }
      const single = `${ctorName} { ${parts.join(', ')} }`;
      if (stripAnsi(single).length <= breakLength) return single;
      return `${ctorName} {\n${nextIndent}${parts.join(',\n' + nextIndent)}\n${indentStr}}`;
    }

    if (isDataViewValue(val)) {
      const bufStr = utilInspectInternal(val.buffer, opts, depth + 1, seen, circSet, circIds);
      const parts = [
        `byteLength: ${val.byteLength}`,
        `byteOffset: ${val.byteOffset}`,
        `buffer: ${bufStr}`,
      ];
      const extraKeys = ObjectKeys(val);
      for (let i = 0; i < extraKeys.length; i++) {
        const k = extraKeys[i];
        const kStr = isValidIdentifierKey(k) ? k : formatUtilString(k, maxStringLength);
        parts.push(`${kStr}: ${utilInspectInternal(val[k], opts, depth + 1, seen, circSet, circIds)}`);
      }
      return `DataView {\n${nextIndent}${parts.join(',\n' + nextIndent)}\n${indentStr}}`;
    }

    if (isTypedArrayValue(val)) {
      const ctorName = getConstructorName(val) || 'TypedArray';
      const isBig = ctorName.startsWith('Big');
      let len;
      try { len = typedArrayLengthGet ? typedArrayLengthGet.call(val) : val.length; } catch { len = val.length; }
      const extraKeys = [];
      const ownKeys = ObjectKeys(val);
      for (let i = 0; i < ownKeys.length; i++) {
        const k = ownKeys[i];
        const n = NumberCtor(k);
        if (!(NumberCtor.isInteger(n) && n >= 0 && n < len && StringCtor(n) === k)) extraKeys.push(k);
      }
      if (len === 0 && extraKeys.length === 0 && !opts.showHidden) return `${ctorName}(0) []`;
      const limit = Math.min(len, maxArrayLength);
      const items = [];
      for (let i = 0; i < limit; i++) {
        items.push(isBig
          ? utilStylize(formatBigIntPlain(val[i], numericSeparator), 'bigint', opts)
          : utilStylize(formatNumberPlain(val[i], numericSeparator), 'number', opts));
      }
      if (len > limit) items.push(`... ${len - limit} more items`);
      for (let i = 0; i < extraKeys.length; i++) {
        const k = extraKeys[i];
        const kStr = isValidIdentifierKey(k) ? k : formatUtilString(k, maxStringLength);
        items.push(`${kStr}: ${utilInspectInternal(val[k], opts, depth + 1, seen, circSet, circIds)}`);
      }
      if (opts.showHidden) {
        let bl = val.byteLength, bo = val.byteOffset, buf = val.buffer;
        try { if (typedArrayByteLengthGet) bl = typedArrayByteLengthGet.call(val); } catch {}
        try { if (typedArrayByteOffsetGet) bo = typedArrayByteOffsetGet.call(val); } catch {}
        try { if (typedArrayBufferGet) buf = typedArrayBufferGet.call(val); } catch {}
        items.push(`[BYTES_PER_ELEMENT]: ${utilStylize(StringCtor(val.BYTES_PER_ELEMENT), 'number', opts)}`);
        items.push(`[length]: ${utilStylize(StringCtor(len), 'number', opts)}`);
        items.push(`[byteLength]: ${utilStylize(StringCtor(bl), 'number', opts)}`);
        items.push(`[byteOffset]: ${utilStylize(StringCtor(bo), 'number', opts)}`);
        items.push(`[buffer]: ArrayBuffer { byteLength: ${utilStylize(StringCtor(buf.byteLength), 'number', opts)} }`);
        return `${ctorName}(${len}) [\n${nextIndent}${items.join(',\n' + nextIndent)}\n${indentStr}]`;
      }
      const single = `${ctorName}(${len}) [ ${items.join(', ')} ]`;
      if (stripAnsi(single).length <= breakLength) return single;
      return `${ctorName}(${len}) [\n${nextIndent}${items.join(', ')}\n${indentStr}]`;
    }

    if (isErrorValue(val)) {
      return formatUtilError(val, opts, depth, seen, circSet, circIds, indentStr, nextIndent);
    }

    if (isURLValue(val)) {
      return formatURLObject(val, indentStr, nextIndent, Boolean(opts.colors), opts, depth, maxDepth);
    }

    if (isURLSearchParamsValue(val)) {
      const items = [];
      try {
        for (const [k, v] of val.entries()) {
          items.push(`${utilStylize(formatUtilString(k, maxStringLength), 'string', opts)} => ${utilStylize(formatUtilString(v, maxStringLength), 'string', opts)}`);
        }
      } catch {}
      if (items.length === 0) return 'URLSearchParams {}';
      const single = `URLSearchParams { ${items.join(', ')} }`;
      if (stripAnsi(single).length <= breakLength) return single;
      return `URLSearchParams {\n${nextIndent}${items.join(',\n' + nextIndent)}\n${indentStr}}`;
    }

    if (isHeadersValue(val)) {
      return 'Headers {}';
    }

    if (seen.has(val)) {
      const id = circIds.get(val);
      return utilStylize(id !== undefined ? `[Circular *${id}]` : '[Circular]', 'special', opts);
    }

    if (activeInspectBudget !== null) {
      activeInspectBudget.nodes++;
    }
    const budgetExceeded = activeInspectBudget !== null &&
      (activeInspectBudget.nodes > activeInspectBudget.maxNodes || activeInspectBudget.chars > activeInspectBudget.maxChars);

    if (depth > maxDepth || budgetExceeded) {
      if (ArrayIsArray(val)) return utilStylize('[Array]', 'special', opts);
      if (isMapValue(val)) return utilStylize('[Map]', 'special', opts);
      if (isSetValue(val)) return utilStylize('[Set]', 'special', opts);
      const proto = ObjectGetPrototypeOf(val);
      const isEmpty = ObjectKeys(val).length === 0 && ObjectGetOwnPropertySymbols(val).length === 0;
      if (proto === null) {
        return isEmpty ? '[Object: null prototype] {}' : '[Object: null prototype]';
      }
      const cn = getConstructorName(val) || 'Object';
      if (cn === 'Object' && isEmpty) {
        return '{}';
      }
      return utilStylize(`[${cn}]`, 'special', opts);
    }

    let refPrefix = '';
    if (circSet.has(val) && !circIds.has(val)) {
      const id = circIds.size + 1;
      circIds.set(val, id);
      refPrefix = utilStylize(`<ref *${id}>`, 'special', opts) + ' ';
    }

    seen.add(val);
    try {
      if (ArrayIsArray(val)) {
        return refPrefix + formatUtilArray(val, opts, depth, seen, circSet, circIds, indentStr, nextIndent, breakLength, compact, maxArrayLength);
      }
      if (isMapValue(val)) {
        if (val.size === 0) return `${refPrefix}Map(0) {}`;
        const items = [];
        let count = 0;
        for (const [k, v] of MapPrototypeEntries.call(val)) {
          if (count >= maxArrayLength) {
            items.push(`... ${val.size - count} more items`);
            break;
          }
          items.push(`${utilInspectInternal(k, opts, depth + 1, seen, circSet, circIds)} => ${utilInspectInternal(v, opts, depth + 1, seen, circSet, circIds)}`);
          count++;
        }
        const single = `${refPrefix}Map(${val.size}) { ${items.join(', ')} }`;
        if (!single.includes('\n') && stripAnsi(single).length <= breakLength) return single;
        return `${refPrefix}Map(${val.size}) {\n${items.map(it => nextIndent + it).join(',\n')}\n${indentStr}}`;
      }
      if (isSetValue(val)) {
        if (val.size === 0) return `${refPrefix}Set(0) {}`;
        const items = [];
        let count = 0;
        for (const item of SetPrototypeValues.call(val)) {
          if (count >= maxArrayLength) {
            items.push(`... ${val.size - count} more items`);
            break;
          }
          items.push(utilInspectInternal(item, opts, depth + 1, seen, circSet, circIds));
          count++;
        }
        const single = `${refPrefix}Set(${val.size}) { ${items.join(', ')} }`;
        if (!single.includes('\n') && stripAnsi(single).length <= breakLength) return single;
        return `${refPrefix}Set(${val.size}) {\n${items.map(it => nextIndent + it).join(',\n')}\n${indentStr}}`;
      }

      // Plain or class object
      const proto = ObjectGetPrototypeOf(val);
      const ctorName = proto === null ? '[Object: null prototype]' : getConstructorName(val);
      const prefix = ctorName === 'Object' ? '' : `${ctorName} `;

      let ownNames = showHidden ? ObjectGetOwnPropertyNames(val) : ObjectKeys(val);
      ownNames = sortKeys(ownNames, sorted);
      const ownSyms = ObjectGetOwnPropertySymbols(val).filter(sym => {
        if (showHidden) return true;
        const d = ObjectGetOwnPropertyDescriptor(val, sym);
        return Boolean(d && d.enumerable);
      });

      const pairs = [];
      let maxChildHeight = 0;
      const seenKeyNames = new Set(ownNames);
      for (let i = 0; i < ownNames.length; i++) {
        if (activeInspectBudget !== null &&
            (activeInspectBudget.nodes > activeInspectBudget.maxNodes || activeInspectBudget.chars > activeInspectBudget.maxChars)) {
          pairs.push(`... ${ownNames.length - i} more properties`);
          break;
        }
        const k = ownNames[i];
        const desc = ObjectGetOwnPropertyDescriptor(val, k);
        const keyBase = isValidIdentifierKey(k) ? k : formatUtilString(k, maxStringLength);
        const keyStr = desc && !desc.enumerable ? `[${keyBase}]` : keyBase;
        const formattedVal = formatUtilDescriptorValue(val, desc, opts, depth + 1, seen, circSet, circIds);
        if (lastCompactHeight > maxChildHeight) maxChildHeight = lastCompactHeight;
        const entryStr = `${keyStr}: ${formattedVal}`;
        if (activeInspectBudget !== null) activeInspectBudget.chars += entryStr.length + nextIndent.length + 2;
        pairs.push(entryStr);
      }
      if (showHidden && proto && proto !== ObjectPrototype) {
        let curProto = proto;
        const protoAccessors = [];
        while (curProto && curProto !== ObjectPrototype) {
          const pNames = ObjectGetOwnPropertyNames(curProto);
          for (let i = 0; i < pNames.length; i++) {
            const pk = pNames[i];
            if (pk === 'constructor' || pk === '__proto__' || seenKeyNames.has(pk)) continue;
            const pdesc = ObjectGetOwnPropertyDescriptor(curProto, pk);
            if (pdesc && (pdesc.get || pdesc.set)) {
              seenKeyNames.add(pk);
              protoAccessors.push([pk, pdesc]);
            }
          }
          curProto = ObjectGetPrototypeOf(curProto);
        }
        if (sorted) {
          protoAccessors.sort((a, b) => (typeof sorted === 'function' ? sorted(a[0], b[0]) : (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0)));
        }
        for (let i = 0; i < protoAccessors.length; i++) {
          const [pk, pdesc] = protoAccessors[i];
          const keyBase = isValidIdentifierKey(pk) ? pk : formatUtilString(pk, maxStringLength);
          const keyStr = pdesc.enumerable ? keyBase : `[${keyBase}]`;
          const formattedVal = formatUtilDescriptorValue(val, pdesc, opts, depth + 1, seen, circSet, circIds);
          if (lastCompactHeight > maxChildHeight) maxChildHeight = lastCompactHeight;
          pairs.push(`${keyStr}: ${formattedVal}`);
        }
      }
      for (let i = 0; i < ownSyms.length; i++) {
        const sym = ownSyms[i];
        const desc = ObjectGetOwnPropertyDescriptor(val, sym);
        const symStr = utilStylize(SymbolPrototypeToString.call(sym), 'symbol', opts);
        const keyStr = desc && !desc.enumerable ? `[${symStr}]` : symStr;
        const formattedVal = formatUtilDescriptorValue(val, desc, opts, depth + 1, seen, circSet, circIds);
        if (lastCompactHeight > maxChildHeight) maxChildHeight = lastCompactHeight;
        pairs.push(`${keyStr}: ${formattedVal}`);
      }

      if (pairs.length === 0) { lastCompactHeight = 0; return `${refPrefix}${prefix}{}`; }
      const objHeight = maxChildHeight + 1;
      lastCompactHeight = objHeight;
      const hasMulti = pairs.some(p => p.includes('\n'));
      const compactLimit = typeof compact === 'number' ? compact : (compact === true ? Infinity : 0);
      if (!hasMulti && compact !== false && objHeight <= compactLimit) {
        const single = `${refPrefix}${prefix}{ ${pairs.join(', ')} }`;
        if (stripAnsi(single).length <= breakLength) {
          return single;
        }
      }
      const lines = pairs.map(p => nextIndent + p);
      return `${refPrefix}${prefix}{\n${lines.join(',\n')}\n${indentStr}}`;
    } finally {
      seen.delete(val);
    }
  }

  function formatUtilDescriptorValue(obj, desc, opts, depth, seen, circSet, circIds) {
    lastCompactHeight = 0;
    if (!desc) return utilStylize('undefined', 'undefined', opts);
    if (desc.get || desc.set) {
      const wantGet = opts.getters === true || (opts.getters === 'get' && !desc.set) || (opts.getters === 'set' && Boolean(desc.set));
      if (wantGet && desc.get) {
        try {
          const v = desc.get.call(obj);
          const tag = desc.set ? 'Getter/Setter' : 'Getter';
          const formatted = utilInspectInternal(v, opts, depth, seen, circSet, circIds);
          if (v !== null && (typeof v === 'object' || typeof v === 'function')) {
            return `${utilStylize(`[${tag}]`, 'special', opts)} ${formatted}`;
          }
          return `[${tag}: ${formatted}]`;
        } catch {}
      }
      lastCompactHeight = 0;
      if (desc.get && desc.set) return utilStylize('[Getter/Setter]', 'special', opts);
      return utilStylize(desc.get ? '[Getter]' : '[Setter]', 'special', opts);
    }
    return utilInspectInternal(desc.value, opts, depth, seen, circSet, circIds);
  }

  function formatUtilArray(arr, opts, depth, seen, circSet, circIds, indentStr, nextIndent, breakLength, compact, maxArrayLength) {
    const len = arr.length;
    const extraKeys = ObjectKeys(arr).filter(k => !isArrayIndex(k));
    if (len === 0 && extraKeys.length === 0) { lastCompactHeight = 0; return '[]'; }

    const items = [];
    let maxChildHeight = 0;
    let allSimplePrimitives = extraKeys.length === 0;
    let hasMultiline = false;
    let i = 0;
    let shown = 0;
    while (i < len && shown < maxArrayLength) {
      if (!(i in arr)) {
        allSimplePrimitives = false;
        let holeCount = 0;
        while (i < len && !(i in arr)) {
          holeCount++;
          i++;
        }
        items.push(utilStylize(holeCount === 1 ? '<1 empty item>' : `<${holeCount} empty items>`, 'undefined', opts));
        shown++;
      } else {
        const el = arr[i];
        if (el !== null && (typeof el === 'object' || typeof el === 'function')) allSimplePrimitives = false;
        const formatted = utilInspectInternal(el, opts, depth + 1, seen, circSet, circIds);
        if (lastCompactHeight > maxChildHeight) maxChildHeight = lastCompactHeight;
        if (formatted.includes('\n')) hasMultiline = true;
        items.push(formatted);
        i++;
        shown++;
      }
    }
    if (i < len) {
      allSimplePrimitives = false;
      const rem = len - i;
      items.push(`... ${rem} more item${rem === 1 ? '' : 's'}`);
    }
    for (let j = 0; j < extraKeys.length; j++) {
      const k = extraKeys[j];
      const keyStr = isValidIdentifierKey(k) ? k : formatUtilString(k, 10000);
      const formattedVal = utilInspectInternal(arr[k], opts, depth + 1, seen, circSet, circIds);
      if (lastCompactHeight > maxChildHeight) maxChildHeight = lastCompactHeight;
      items.push(`${keyStr}: ${formattedVal}`);
    }
    if (opts.showHidden) {
      allSimplePrimitives = false;
      items.push(`[length]: ${utilStylize(formatNumberPlain(len, Boolean(opts.numericSeparator)), 'number', opts)}`);
    }

    const arrHeight = maxChildHeight + 1;
    lastCompactHeight = arrHeight;
    const compactLimit = typeof compact === 'number' ? compact : (compact === true ? Infinity : 0);
    const single = `[ ${items.join(', ')} ]`;
    const singleLen = stripAnsi(single).length;
    const shouldGroup = allSimplePrimitives && compact !== false && items.length > 6 && (singleLen > breakLength || singleLen > 60);
    if (!hasMultiline && compact !== false && arrHeight <= compactLimit && !shouldGroup && singleLen <= breakLength) {
      return single;
    }

    // Grouped compact array formatting for primitive arrays (matches Node/Bun util.inspect)
    if (shouldGroup) {
      const maxItemWidth = Math.max(...items.map(x => stripAnsi(x).length));
      const padWidth = Math.max(maxItemWidth, 2);
      const colWidth = padWidth + 2;
      const avail = Math.max(10, breakLength - nextIndent.length);
      const perLine = Math.max(1, Math.min(7, Math.floor((avail + 1) / colWidth)));
      if (perLine > 1) {
        const rows = [];
        for (let r = 0; r < items.length; r += perLine) {
          const chunk = items.slice(r, r + perLine);
          const padded = chunk.map(item => {
            const w = stripAnsi(item).length;
            return ' '.repeat(Math.max(0, padWidth - w)) + item;
          });
          const isLastRow = r + perLine >= items.length;
          rows.push(nextIndent + padded.join(', ') + (isLastRow ? '' : ','));
        }
        return `[\n${rows.join('\n')}\n${indentStr}]`;
      }
    }

    const lines = items.map(it => nextIndent + it);
    return `[\n${lines.join(',\n')}\n${indentStr}]`;
  }

  function formatUtilError(err, opts, depth, seen, circSet, circIds, indentStr, nextIndent) {
    let header;
    if (typeof err.stack === 'string' && err.stack.length > 0) {
      header = err.stack.includes('\n')
        ? formatErrorFrames(err.stack, indentStr)
        : `[${err.stack}]`;
    } else {
      header = `[${err.name || 'Error'}${err.message ? ': ' + err.message : ''}]`;
    }
    const props = [];
    const ownKeys = ObjectKeys(err);
    for (let i = 0; i < ownKeys.length; i++) {
      const k = ownKeys[i];
      if (k === 'name' || k === 'message' || k === 'stack' || k === 'cause') continue;
      const keyStr = isValidIdentifierKey(k) ? k : formatUtilString(k, 10000);
      props.push(`${nextIndent}${keyStr}: ${utilInspectInternal(err[k], opts, depth + 1, seen, circSet, circIds)}`);
    }
    if (ObjectPrototype.hasOwnProperty.call(err, 'cause') && err.cause !== undefined) {
      const causeStr = utilInspectInternal(err.cause, opts, depth + 1, seen, circSet, circIds);
      props.push(`${nextIndent}[cause]: ${causeStr.replace(/\n/g, '\n' + nextIndent)}`);
    }
    if (props.length === 0) return header;
    return `${header} {\n${props.join(',\n')}\n${indentStr}}`;
  }

  function utilInspect(value, options) {
    if (options === undefined && typeof value === 'object' && value !== null && !utilDefaultOptions.showHidden && !utilDefaultOptions.colors && !isProxyValue(value)) {
      if (value instanceof Error && typeof value[CUSTOM_INSPECT] !== 'function' && ObjectKeys(value).length === 0 && !ObjectPrototype.hasOwnProperty.call(value, 'cause')) {
        const st = value.stack;
        if (typeof st === 'string' && st.length > 0) {
          return st.includes('\n') ? formatErrorFrames(st, '') : `[${st}]`;
        }
        return `[${value.name || 'Error'}${value.message ? ': ' + value.message : ''}]`;
      }
    }
    let opts = utilDefaultOptions;
    if (options && typeof options === 'object') {
      opts = Object.assign({}, utilDefaultOptions, options);
    } else if (typeof options === 'boolean') {
      // Legacy util.inspect(obj, showHidden, depth, colors)
      opts = Object.assign({}, utilDefaultOptions, {
        showHidden: options,
        depth: arguments.length > 2 && arguments[2] !== undefined ? arguments[2] : utilDefaultOptions.depth,
        colors: arguments.length > 3 ? Boolean(arguments[3]) : utilDefaultOptions.colors,
      });
    }
    const maxDepth = opts.depth === null ? Infinity : (typeof opts.depth === 'number' ? opts.depth : utilDefaultOptions.depth);
    const ownBudget = activeInspectBudget === null;
    if (ownBudget) activeInspectBudget = { nodes: 0, chars: 0, maxNodes: 2500, maxChars: 256 * 1024 };
    try {
      const circSet = findCircularTargets(value, maxDepth, Boolean(opts.showHidden));
      return utilInspectInternal(value, opts, 0, new Set(), circSet, new Map());
    } finally {
      if (ownBudget) activeInspectBudget = null;
    }
  }
  utilInspect.custom = CUSTOM_INSPECT;
  utilInspect.defaultOptions = utilDefaultOptions;
  utilInspect.styles = utilInspectStyles;
  utilInspect.colors = utilInspectColors;

  // =========================================================================
  // 3. Console & util.format formatting (Bun ConsoleObject + Node util.format)
  // =========================================================================
  function formatSpecifierNumeric(code, v) {
    if (typeof v === 'symbol') return 'NaN';
    if (typeof v === 'bigint') {
      if (code === 'f') return StringCtor(NumberCtor(v));
      return v.toString() + 'n';
    }
    const n = code === 'd' ? NumberCtor(v) : code === 'i' ? ParseInt(v, 10) : ParseFloat(v);
    return ObjectIs(n, -0) ? '-0' : StringCtor(n);
  }

  function formatSpecifierString(v, inspectorFn, opts) {
    if (v === null) return 'null';
    if (v === undefined) return 'undefined';
    const t = typeof v;
    if (t === 'string') return v;
    if (t === 'bigint') return v.toString() + 'n';
    if (t === 'number') return ObjectIs(v, -0) ? '-0' : StringCtor(v);
    if (t === 'boolean') return v ? 'true' : 'false';
    if (t === 'symbol') return SymbolPrototypeToString.call(v);
    return inspectorFn(v, opts);
  }

  function formatJsonArg(v) {
    try {
      const s = JsonStringify(v);
      return s === undefined ? 'undefined' : s;
    } catch (err) {
      if (err instanceof TypeError && /circular|cyclic/i.test(StringCtor(err.message))) {
        return '[Circular]';
      }
      throw err;
    }
  }

  function formatWithInspector(inspectorFn, opts, args, handleCssSpecifier) {
    if (args.length === 0) return '';
    const first = args[0];
    if (typeof first !== 'string') {
      const parts = [];
      for (let i = 0; i < args.length; i++) {
        const v = args[i];
        parts.push(typeof v === 'string' ? v : inspectorFn(v, opts));
      }
      return parts.join(' ');
    }
    if (args.length === 1) return first;
    let out = '';
    let next = 1;
    for (let i = 0; i < first.length; i++) {
      if (first[i] !== '%' || i + 1 === first.length) {
        out += first[i];
        continue;
      }
      const code = first[i + 1];
      if (code === '%') {
        out += '%';
        i++;
        continue;
      }
      if (next >= args.length) {
        out += '%';
        continue;
      }
      if (code === 's') {
        out += formatSpecifierString(args[next++], inspectorFn, opts);
        i++;
        continue;
      }
      if (code === 'd' || code === 'i' || code === 'f') {
        out += formatSpecifierNumeric(code, args[next++]);
        i++;
        continue;
      }
      if (code === 'j') {
        out += formatJsonArg(args[next++]);
        i++;
        continue;
      }
      if (code === 'o' || code === 'O') {
        const oOpts = code === 'o'
          ? Object.assign({ depth: 4 }, opts, { showHidden: true, showProxy: true })
          : opts;
        out += inspectorFn(args[next++], oOpts);
        i++;
        continue;
      }
      if (handleCssSpecifier && code === 'c') {
        next++;
        i++;
        continue;
      }
      out += '%';
    }
    while (next < args.length) {
      const v = args[next++];
      out += ' ' + (typeof v === 'string' ? v : inspectorFn(v, opts));
    }
    return out;
  }

  function formatConsoleArgs(args, opts) {
    return formatWithInspector(bunInspect, opts || {}, args, true);
  }

  function formatUtilWithOptions(inspectOptions, ...args) {
    if (typeof inspectOptions !== 'object' || inspectOptions === null) {
      const err = new TypeError('The "inspectOptions" argument must be of type object.');
      err.code = 'ERR_INVALID_ARG_TYPE';
      throw err;
    }
    return formatWithInspector(utilInspect, inspectOptions, args, true);
  }

  function formatUtil(...args) {
    return formatWithInspector(utilInspect, {}, args, true);
  }

  // =========================================================================
  // 4. Global `console` Installation (Bun ConsoleObject parity)
  // =========================================================================
  function installGlobalConsole(consoleObj, rawStdoutWrite, rawStderrWrite) {
    if (!consoleObj || typeof rawStdoutWrite !== 'function' || typeof rawStderrWrite !== 'function') {
      return;
    }
    const timersMap = new Map();
    const countsMap = new Map();
    let groupIndent = 0;

    function prefixLine(text) {
      if (groupIndent <= 0) return text;
      const pad = '  '.repeat(groupIndent);
      return pad + text.replace(/\n/g, '\n' + pad);
    }

    function writeStdout(...args) {
      rawStdoutWrite(prefixLine(formatConsoleArgs(args)));
    }
    function writeStderr(...args) {
      rawStderrWrite(prefixLine(formatConsoleArgs(args)));
    }

    const methods = {
      log(...args) { writeStdout(...args); },
      info(...args) { writeStdout(...args); },
      debug(...args) { writeStdout(...args); },
      warn(...args) { writeStderr(...args); },
      error(...args) { writeStderr(...args); },
      dir(obj, opts) { rawStdoutWrite(prefixLine(bunInspect(obj, opts || {}))); },
      dirxml(...args) { writeStdout(...args); },
      trace(...args) {
        const msg = args.length ? formatConsoleArgs(args) : '';
        const err = new Error(msg);
        const header = `Trace${msg ? ': ' + msg : ''}`;
        if (typeof err.stack === 'string') {
          const lines = err.stack.split('\n');
          const frames = [];
          for (let i = 1; i < lines.length; i++) {
            if (i === 1 && /^\s*at\s+trace\b/.test(lines[i])) continue;
            frames.push(errorFormatterHooks.mapFrame ? errorFormatterHooks.mapFrame(lines[i]) : lines[i]);
          }
          rawStderrWrite(prefixLine(frames.length > 0 ? `${header}\n${frames.join('\n')}` : header));
        } else {
          rawStderrWrite(prefixLine(header));
        }
      },
      group(...args) {
        if (args.length > 0) writeStdout(...args);
        groupIndent++;
      },
      groupCollapsed(...args) {
        if (args.length > 0) writeStdout(...args);
        groupIndent++;
      },
      groupEnd() {
        if (groupIndent > 0) groupIndent--;
      },
      count(label = 'default') {
        const key = StringCtor(label);
        const next = (countsMap.get(key) || 0) + 1;
        countsMap.set(key, next);
        rawStdoutWrite(prefixLine(`${key}: ${next}`));
      },
      countReset(label = 'default') {
        countsMap.delete(StringCtor(label));
      },
      time(label = 'default') {
        timersMap.set(StringCtor(label), Date.now());
      },
      timeLog(label = 'default', ...args) {
        const key = StringCtor(label);
        const start = timersMap.get(key);
        if (start !== undefined) {
          const suffix = args.length ? ' ' + formatConsoleArgs(args) : '';
          rawStdoutWrite(prefixLine(`${key}: ${Date.now() - start}ms${suffix}`));
        }
      },
      timeEnd(label = 'default') {
        const key = StringCtor(label);
        const start = timersMap.get(key);
        if (start !== undefined) {
          timersMap.delete(key);
          rawStdoutWrite(prefixLine(`${key}: ${Date.now() - start}ms`));
        }
      },
      table(data, properties) {
        if (typeof globalThis.Bun === 'object' && globalThis.Bun && globalThis.Bun.inspect && typeof globalThis.Bun.inspect.table === 'function') {
          const rendered = globalThis.Bun.inspect.table(data, properties);
          if (rendered) {
            rawStdoutWrite(rendered.endsWith('\n') ? rendered.slice(0, -1) : rendered);
            return;
          }
        }
        writeStdout(data);
      },
      clear() {},
    };

    // Preserve Node/Bun console.assert semantics:
    // - non-constructible zero-arity function named `assert`
    // - bound to original `consoleObj`, honoring replaced `consoleObj.warn`
    // - does not access `consoleObj.warn` or format arguments when condition is truthy
    // - uses captured intrinsics so poisoned globals do not break assertions
    const defaultWarn = methods.warn;
    methods.assert = {
      assert(...values) {
        if (values[0]) return;
        const messages = ReflectApply(ArraySlice, values, [1]);
        if (typeof messages[0] === 'string') messages[0] = 'Assertion failed: ' + messages[0];
        else ReflectApply(ArrayUnshift, messages, ['Assertion failed']);
        const warn = consoleObj.warn;
        if (warn !== defaultWarn) {
          ReflectApply(warn, consoleObj, messages);
          return;
        }
        rawStderrWrite(prefixLine(formatConsoleArgs(messages)));
      },
    }.assert;

    for (const [k, fn] of Object.entries(methods)) {
      Object.defineProperty(consoleObj, k, {
        value: fn,
        writable: true,
        enumerable: true,
        configurable: true,
      });
    }
  }

  return {
    bunInspect,
    utilInspect,
    formatConsoleArgs,
    formatUtil,
    formatUtilWithOptions,
    installGlobalConsole,
    errorFormatterHooks,
  };
};
