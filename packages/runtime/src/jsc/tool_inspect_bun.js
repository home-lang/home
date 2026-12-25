// Bun's value formatter (`Bun.inspect`), table printer and `console`, ported
// from Bun's src/jsc/ConsoleObject.{zig,rs} and the error printer in
// src/jsc/VirtualMachine.{zig,rs} (MIT licensed). Output follows Bun 1.4.4.
//
// Evaluates to a factory: `(host) => ({ inspect, inspectTable, format,
// createConsole, customInspectors, installCustomInspectors })`.
//
// `host` supplies what plain JS cannot observe. `types` (node:util/types) and
// `write` are required; everything else is optional:
//   write(fd, data)           writes a string (or bytes, for console.write)
//   inspect                   util.inspect; third argument of custom inspectors
//   enableColors(fd)          boolean
//   consoleDepth              --console-depth, default 2
//   proxyDetails(p)           [target, handler], or null once revoked
//   promiseState(p)           { state: "pending" | "fulfilled" | "rejected" }
//   iteratorPreview(it)       { entries }, without advancing `it`
//   functionName(fn)          name of the executable, ignoring redefinition
//   ownKeys(obj)              own keys with symbols in insertion order
//   isErrorInstance(v)        defaults to types.isNativeError
//   isBuffer(v)               defaults to `Buffer.prototype` being on the chain
//   kindOf(v)                 web class name ("Response", "Blob", ...) or ""
//   bodyInfo(v)               { size, used, blob, stream } of a Request/Response
//   fileRef(blob)             { path } or { fd } for Bun.file(), else undefined
//   matcherOf(value)          { label, value? } for `expect.any()` and the like
//   timerInfo(v)              { kind: "Timeout" | "Immediate", id, repeat }
//   requestParams(req)        params of a Bun.serve route request
//   errorFrames(err)          [{ name, url, line, column, type, isAsync }]
//   mapFrame(frame)           remapped frame, or null to hide it
//   sourceLines(url, line, n) up to `n` source lines ending at `line`
//   streamInfo(stream)        { state, supportsBYOB, backpressure }
//   stringWidth(s), cwd(), now() in ms, inspectMaxBytes(), heapSnapshot()
(function (host) {
  "use strict";

  // Shadow the constructors so later changes to the globals are not seen.
  const { Array, BigInt, Error, Function, JSON, Map, Math, Number, Object, Proxy, Reflect, RegExp, Set, String, Symbol, TypeError } =
    globalThis;
  const globalObject = globalThis;
  const uncurryThis = Function.prototype.bind.bind(Function.prototype.call);
  const apply = Reflect.apply;
  const ownKeysOf = Reflect.ownKeys;
  const getOwn = Object.getOwnPropertyDescriptor;
  const getProto = Object.getPrototypeOf;
  const defineProperty = Object.defineProperty;
  const isArray = Array.isArray;
  const jsonStringify = JSON.stringify;
  const symbolFor = Symbol.for;
  const isInteger = Number.isInteger;
  const isFinite = Number.isFinite;
  const { abs, floor, log2, max, min, pow, round, trunc } = Math;
  const { iterator: symbolIterator, toStringTag } = Symbol;
  const ObjectPrototype = Object.prototype;
  const FunctionPrototype = Function.prototype;
  const ArrayPrototype = Array.prototype;
  const TypedArrayPrototype = getProto(globalThis.Uint8Array.prototype);
  const typedArrayTag = uncurryThis(getOwn(TypedArrayPrototype, toStringTag).get);
  const typedArrayLength = uncurryThis(getOwn(TypedArrayPrototype, "length").get);
  const Uint8Array = globalThis.Uint8Array;
  const dataViewLength = uncurryThis(getOwn(DataView.prototype, "byteLength").get);
  const dataViewOffset = uncurryThis(getOwn(DataView.prototype, "byteOffset").get);
  const dataViewBuffer = uncurryThis(getOwn(DataView.prototype, "buffer").get);
  const functionToString = uncurryThis(FunctionPrototype.toString);
  const objectToString = uncurryThis(ObjectPrototype.toString);
  const hasOwn = uncurryThis(ObjectPrototype.hasOwnProperty);
  const push = uncurryThis(ArrayPrototype.push);
  const sort = uncurryThis(ArrayPrototype.sort);
  const mapForEach = uncurryThis(Map.prototype.forEach);
  const mapGet = uncurryThis(Map.prototype.get);
  const mapSet = uncurryThis(Map.prototype.set);
  const setForEach = uncurryThis(Set.prototype.forEach);
  const setHas = uncurryThis(Set.prototype.has);
  const setAdd = uncurryThis(Set.prototype.add);
  const setDelete = uncurryThis(Set.prototype.delete);
  const regexpExec = uncurryThis(RegExp.prototype.exec);
  const regexpToString = uncurryThis(RegExp.prototype.toString);
  const test = (re, str) => regexpExec(re, str) !== null;
  const replaceSymbol = uncurryThis(RegExp.prototype[Symbol.replace]);
  const replace = (str, re, by) => replaceSymbol(re, str, by);
  const slice = uncurryThis(String.prototype.slice);
  const indexOf = uncurryThis(String.prototype.indexOf);
  const lastIndexOf = uncurryThis(String.prototype.lastIndexOf);
  const startsWith = uncurryThis(String.prototype.startsWith);
  const endsWith = uncurryThis(String.prototype.endsWith);
  const charCodeAt = uncurryThis(String.prototype.charCodeAt);
  const codePointAt = uncurryThis(String.prototype.codePointAt);
  const repeat = uncurryThis(String.prototype.repeat);
  const toUpperCase = uncurryThis(String.prototype.toUpperCase);
  const numberToFixed = uncurryThis(Number.prototype.toFixed);
  const numberToString = uncurryThis(Number.prototype.toString);
  const dateToISOString = uncurryThis(Date.prototype.toISOString);
  const dateGetTime = uncurryThis(Date.prototype.getTime);
  const bigintToString = uncurryThis(BigInt.prototype.toString);
  const symbolDescription = uncurryThis(getOwn(Symbol.prototype, "description").get);
  const stringValueOf = uncurryThis(String.prototype.valueOf);
  const isNaN = Number.isNaN;
  const types = host.types;

  const inspectCustom = symbolFor("nodejs.util.inspect.custom");

  // Accessors handed to the property printer instead of their value.
  const GETTER = 1;
  const SETTER = 2;

  const T_FORMATTED = 0;
  const T_STRING = 1;
  const T_UNDEFINED = 2;
  const T_NUMBER = 3;
  const T_NULL = 4;
  const T_BOOLEAN = 5;
  const T_SYMBOL = 6;
  const T_BIGINT = 7;
  // Tags up to here count as primitives when laying out arrays.
  const T_LAST_PRIMITIVE = 7;
  const T_ARRAY = 8;
  const T_OBJECT = 9;
  const T_FUNCTION = 10;
  const T_CLASS = 11;
  const T_ERROR = 12;
  const T_TYPED_ARRAY = 13;
  const T_MAP = 14;
  const T_MAP_ITERATOR = 15;
  const T_SET_ITERATOR = 16;
  const T_SET = 17;
  const T_JSON = 18;
  const T_TO_JSON = 19;
  const T_PROMISE = 20;
  const T_JSX = 21;
  const T_EVENT = 22;
  const T_GLOBAL = 23;
  const T_PRIVATE = 24;
  const T_CUSTOM = 25;
  const T_REVOKED_PROXY = 26;
  const T_PROXY = 27;
  const T_REGEXP = 28;
  const T_DATE = 29;
  const T_MATCHER = 30;

  const LEVEL_NORMAL = 0;
  const LEVEL_WARN = 1;
  const LEVEL_FULL = 2;

  const COLORS = {
    __proto__: null,
    r: "\x1b[0m",
    b: "\x1b[1m",
    d: "\x1b[2m",
    i: "\x1b[3m",
    red: "\x1b[31m",
    green: "\x1b[32m",
    yellow: "\x1b[33m",
    blue: "\x1b[34m",
    magenta: "\x1b[35m",
    cyan: "\x1b[36m",
  };
  const NO_COLORS = { __proto__: null, r: "", b: "", d: "", i: "", red: "", green: "", yellow: "", blue: "", magenta: "", cyan: "" };

  // ── small helpers ────────────────────────────────────────────────────────

  const isObject = v => (typeof v === "object" && v !== null) || typeof v === "function";
  const isIdentifier = key => test(/^[A-Za-z_$][\w$]*$/, key);
  const isUTF16 = str => test(/[^\x00-\xff]/, str);
  const isIndexKey = key => {
    if (typeof key !== "string" || key === "" || key.length > 10) return false;
    // Most keys start with a letter; skip the pattern for those.
    const first = charCodeAt(key, 0);
    return first >= 48 && first <= 57 && test(/^(?:0|[1-9]\d{0,9})$/, key) && +key < 4294967295;
  };

  function escapeLatin1(char) {
    switch (char) {
      case '"':
        return '\\"';
      case "\\":
        return "\\\\";
      case "\b":
        return "\\b";
      case "\t":
        return "\\t";
      case "\n":
        return "\\n";
      case "\f":
        return "\\f";
      case "\r":
        return "\\r";
    }
    const hex = toUpperCase(numberToString(charCodeAt(char, 0), 16));
    return `\\u${repeat("0", 4 - hex.length)}${hex}`;
  }

  // Bun prints 8-bit strings with its own JSON writer (upper-case hex escapes)
  // and 16-bit ones with JSON.stringify.
  function quote(str) {
    if (!test(/[\x00-\x1f"\\\ud800-\udfff]/, str)) return `"${str}"`;
    if (isUTF16(str)) return jsonStringify(str);
    return `"${replace(str, /[\x00-\x1f"\\]/g, escapeLatin1)}"`;
  }

  function utf8Length(str) {
    if (!test(/[^\x00-\x7f]/, str)) return str.length;
    let bytes = 0;
    for (let i = 0; i < str.length; i++) {
      const code = codePointAt(str, i);
      if (code > 0xffff) i++;
      bytes += code < 0x80 ? 1 : code < 0x800 ? 2 : code < 0x10000 ? 3 : 4;
    }
    return bytes;
  }

  const formatNumber = n => (n === 0 && 1 / n < 0 ? "-0" : `${n}`);
  const descriptionOf = symbol => symbolDescription(symbol) ?? "";

  function formatSize(bytes) {
    if (bytes === 0) return "0 KB";
    if (bytes < 512) return `${bytes} bytes`;
    const magnitude = min(trunc(floor(log2(bytes)) / 9), 8);
    const value = bytes / pow(1000, magnitude);
    if (magnitude === 0) return `${numberToFixed(value / 1000, 2)} KB`;
    return `${numberToFixed(value, abs(value - trunc(value)) <= 0.1 ? 1 : 2)} ${"KMGTPEZY"[magnitude - 1]}B`;
  }

  function stringWidth(str) {
    if (host.stringWidth) return host.stringWidth(str);
    str = replace(str, /\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\))/g, "");
    let width = 0;
    for (let i = 0; i < str.length; i++) {
      const code = codePointAt(str, i);
      if (code > 0xffff) i++;
      if (code < 32 || (code >= 0x7f && code < 0xa0) || (code >= 0x300 && code <= 0x36f)) continue;
      if ((code >= 0x200b && code <= 0x200f) || (code >= 0xfe00 && code <= 0xfe0f)) continue;
      const wide =
        code >= 0x1100 &&
        (code <= 0x115f ||
          (code >= 0x2e80 && code <= 0xa4cf && code !== 0x303f) ||
          (code >= 0xac00 && code <= 0xd7a3) ||
          (code >= 0xf900 && code <= 0xfaff) ||
          (code >= 0xfe30 && code <= 0xfe6f) ||
          (code >= 0xff00 && code <= 0xff60) ||
          (code >= 0xffe0 && code <= 0xffe6) ||
          (code >= 0x1f300 && code <= 0x1f64f) ||
          (code >= 0x1f900 && code <= 0x1f9ff) ||
          (code >= 0x20000 && code <= 0x3fffd));
      width += wide ? 2 : 1;
    }
    return width;
  }

  // Finds a property without running accessors or proxy traps.
  function lookup(object, key) {
    for (let o = object; o !== null && !types.isProxy(o); o = getProto(o)) {
      const desc = getOwn(o, key);
      if (desc !== undefined) return desc;
    }
    return undefined;
  }
  const lookupValue = (object, key) => lookup(object, key)?.value;

  function sourceOf(fn) {
    try {
      return functionToString(fn);
    } catch {
      return "";
    }
  }
  // What a function's source says never changes, so it is only parsed once.
  const weakGet = uncurryThis(globalThis.WeakMap.prototype.get);
  const weakSet = uncurryThis(globalThis.WeakMap.prototype.set);
  const sourceFacts = new globalThis.WeakMap();
  function factsOf(fn) {
    let facts = weakGet(sourceFacts, fn);
    if (facts === undefined) {
      const source = sourceOf(fn);
      const match = regexpExec(/^(?:async\s+)?(?:class|function)\s*\*?\s*([\w$\u0080-\uffff]+)/, source);
      facts = {
        __proto__: null,
        isNative: test(/\{\s*\[native code\]\s*\}\s*$/, source),
        declared: match === null || match[1] === "extends" ? "" : match[1],
      };
      weakSet(sourceFacts, fn, facts);
    }
    return facts;
  }
  const isNativeFunction = fn => factsOf(fn).isNative;

  // A mock function is native in Bun, and can be constructed.
  const isMock = value => lookupValue(value, "_isMockFunction") === true;
  function isClass(value) {
    if (typeof value !== "function") return false;
    if (value === Proxy || isMock(value)) return true;
    const prototype = getOwn(value, "prototype");
    // Only classes and native constructors have a read-only `prototype`.
    if (prototype === undefined || prototype.writable !== false) return false;
    const source = sourceOf(value);
    return startsWith(source, "class") || test(/\{\s*\[native code\]\s*\}\s*$/, source);
  }

  // JSC's calculatedDisplayName(): `displayName`, else the executable's name.
  function functionName(fn) {
    const displayName = getOwn(fn, "displayName")?.value;
    if (typeof displayName === "string" && displayName !== "") return displayName;
    const native = host.functionName?.(fn);
    if (typeof native === "string") return native;
    // A declared name cannot be hidden by redefining the `name` property.
    const { declared, isNative } = factsOf(fn);
    if (declared !== "" && !isNative) return declared;
    const name = getOwn(fn, "name")?.value;
    if (typeof name !== "string") return declared;
    if (startsWith(name, "bound ") && isNative) return slice(name, 6);
    // Symbol-keyed methods have no name of their own; accessors drop the prefix.
    if (name[0] === "[" && !isNative) return "";
    if (test(/^[gs]et /, name)) return slice(name, 4);
    return name;
  }

  // JSC__JSValue__getName: only functions have a display name, everything else
  // falls back to @@toStringTag.
  function nameOf(value) {
    const name = typeof value === "function" ? functionName(value) : "";
    if (name !== "") return name;
    const tag = value[toStringTag];
    return typeof tag === "string" ? tag : "";
  }

  // JSC__JSValue__getNameProperty
  function nameProperty(value) {
    const tag = value[toStringTag];
    if (typeof tag === "string" && tag !== "") return tag;
    if (typeof value !== "function") return "";
    // Only a declared name counts, not one inferred from an assignment.
    return test(/^(?:async\s*)?(?:function\s*\*?\s*\(|class\s*(?:\{|extends\b)|\(|[\w$]+\s*=>)/, sourceOf(value)) ? "" : functionName(value);
  }

  // JSObject::calculatedClassName
  function className(value) {
    let name;
    const own = getOwn(value, "constructor")?.value;
    if (typeof own === "function") name = functionName(own);
    if (name === undefined) {
      const proto = getProto(value);
      const ctor = proto === null ? undefined : lookupValue(proto, "constructor");
      if (typeof ctor === "function") name = functionName(ctor);
    }
    if (name === undefined || name === "Object") {
      const tag = lookupValue(value, toStringTag);
      return typeof tag === "string" && tag !== "" ? tag : "Object";
    }
    return name;
  }

  function objectName(value) {
    const name = className(value);
    if (name !== "Object") return name;
    return getProto(value) === null ? "[Object: null prototype]" : undefined;
  }

  // ── web classes ──────────────────────────────────────────────────────────

  const eventTargetKeys = ["addEventListener", "removeEventListener", "dispatchEvent"];
  const eventKeys = [
    "type",
    "target",
    "currentTarget",
    "eventPhase",
    "cancelBubble",
    "bubbles",
    "cancelable",
    "defaultPrevented",
    "composed",
    "timeStamp",
    "srcElement",
    "returnValue",
    "composedPath",
    "stopPropagation",
    "stopImmediatePropagation",
    "preventDefault",
    "initEvent",
    "NONE",
    "CAPTURING_PHASE",
    "AT_TARGET",
    "BUBBLING_PHASE",
  ];
  // Members Bun enumerates, in its order. A class implemented in JS would
  // otherwise expose its internals.
  const layouts = {
    __proto__: null,
    // Functions, so that nothing is built before it is needed.
    Event: () => eventKeys,
    MessageEvent: () => ["origin", "lastEventId", "source", "data", "ports", "initMessageEvent", ...eventKeys],
    CustomEvent: () => ["detail", "initCustomEvent", ...eventKeys],
    CloseEvent: () => ["wasClean", "code", "reason", ...eventKeys],
    ErrorEvent: () => ["message", "filename", "lineno", "colno", "error", ...eventKeys],
    EventTarget: () => eventTargetKeys,
    AbortSignal: () => ["aborted", "reason", "onabort", "throwIfAborted", ...eventTargetKeys],
    AbortController: () => ["signal", "abort"],
    TextEncoder: () => ["encoding", "encode", "encodeInto"],
    TextDecoder: () => ["decode", "encoding", "fatal", "ignoreBOM"],
    DOMException: () => [
      "code",
      "name",
      "message",
      "INDEX_SIZE_ERR",
      "DOMSTRING_SIZE_ERR",
      "HIERARCHY_REQUEST_ERR",
      "WRONG_DOCUMENT_ERR",
      "INVALID_CHARACTER_ERR",
      "NO_DATA_ALLOWED_ERR",
      "NO_MODIFICATION_ALLOWED_ERR",
      "NOT_FOUND_ERR",
      "NOT_SUPPORTED_ERR",
      "INUSE_ATTRIBUTE_ERR",
      "INVALID_STATE_ERR",
      "SYNTAX_ERR",
      "INVALID_MODIFICATION_ERR",
      "NAMESPACE_ERR",
      "INVALID_ACCESS_ERR",
      "VALIDATION_ERR",
      "TYPE_MISMATCH_ERR",
      "SECURITY_ERR",
      "NETWORK_ERR",
      "ABORT_ERR",
      "URL_MISMATCH_ERR",
      "QUOTA_EXCEEDED_ERR",
      "TIMEOUT_ERR",
      "INVALID_NODE_TYPE_ERR",
      "DATA_CLONE_ERR",
      "toString",
    ],
  };
  const eventKinds = new Set(["Event", "MessageEvent", "CustomEvent", "CloseEvent", "ErrorEvent"]);
  const knownKinds = new Set([
    ...eventKinds,
    "Response",
    "Request",
    "Blob",
    "File",
    "Headers",
    "FormData",
    "URL",
    "URLSearchParams",
    "ReadableStream",
    "WritableStream",
    "TransformStream",
    "EventTarget",
    "AbortSignal",
    "AbortController",
    "TextEncoder",
    "TextDecoder",
    "DOMException",
    "Cookie",
    "CookieMap",
  ]);
  const protoKinds = new Map();

  // Classifies a prototype object by the global constructor it belongs to.
  function kindOfPrototype(proto) {
    const cached = mapGet(protoKinds, proto);
    if (cached !== undefined) return cached;
    let kind = "";
    const ctor = getOwn(proto, "constructor")?.value;
    if (typeof ctor === "function") {
      const name = getOwn(ctor, "name")?.value;
      if (typeof name === "string") {
        const short = replace(name, /^(?:Home|Compat)/, "");
        if (setHas(knownKinds, short) && (globalObject[short]?.prototype === proto || globalObject.Bun?.[short]?.prototype === proto)) kind = short;
      }
    }
    mapSet(protoKinds, proto, kind);
    return kind;
  }

  function kindOf(value) {
    if (host.kindOf) return host.kindOf(value) || "";
    for (let proto = getProto(value); proto !== null && proto !== ObjectPrototype; proto = getProto(proto)) {
      if (types.isProxy(proto)) return "";
      const kind = kindOfPrototype(proto);
      if (kind !== "") return kind;
    }
    return "";
  }

  function nodeInspect(value, options) {
    return host.inspect(value, options);
  }

  // `[util.inspect.custom]` methods Bun defines on web classes.
  const customInspectors = {
    __proto__: null,
    Buffer(depth, options) {
      const length = typedArrayLength(this);
      const shown = min(host.inspectMaxBytes?.() ?? 50, length);
      const parts = [];
      let bytes = "";
      for (let i = 0; i < shown; i++) bytes += `${i === 0 ? "" : " "}${this[i] < 16 ? "0" : ""}${numberToString(this[i], 16)}`;
      if (shown < length) bytes += `${bytes === "" ? "" : " "}... ${length - shown} more byte${length - shown > 1 ? "s" : ""}`;
      if (bytes !== "") push(parts, bytes);
      const keys = ownKeysOf(this);
      for (let i = 0; i < keys.length; i++) {
        const key = keys[i];
        if (isIndexKey(key) || (!options?.showHidden && !getOwn(this, key).enumerable)) continue;
        push(parts, `${sortKey(key)}: ${inspect(this[key], { compact: true })}`);
      }
      return `<Buffer ${join(parts, ", ")}>`;
    },
    URL(depth, options) {
      if (typeof depth === "number" && depth < 0) return this;
      const { href, origin, protocol, username, password, hostname, port, pathname, search, searchParams, hash } = this;
      const fields = { href, origin, protocol, username, password, host: this.host, hostname, port, pathname, search, searchParams, hash };
      return inspectFields(className(this), fields, options);
    },
    URLSearchParams(depth, options) {
      if (typeof depth === "number" && depth < 0) return options.stylize("[Object]", "special");
      const inner = { ...options };
      if (depth !== null) inner.depth = depth - 1;
      const output = [];
      let length = -2;
      this.forEach((value, key) => {
        const item = `${nodeInspect(key, inner)} => ${nodeInspect(value, inner)}`;
        length += replace(item, /\x1b\[\d+m/g, "").length + 2;
        push(output, item);
      });
      const name = className(this);
      if (output.length === 0) return `${name} {}`;
      if (length > options.breakLength) return `${name} {\n  ${join(output, ",\n  ")} }`;
      return `${name} { ${join(output, ", ")} }`;
    },
    ReadableStream(depth, options) {
      if (typeof depth === "number" && depth < 0) return this;
      const { state, supportsBYOB } = host.streamInfo?.(this) ?? {};
      return inspectFields("ReadableStream", withoutUndefined({ locked: this.locked, state, supportsBYOB }), options);
    },
    WritableStream(depth, options) {
      if (typeof depth === "number" && depth < 0) return this;
      const { state } = host.streamInfo?.(this) ?? {};
      return inspectFields("WritableStream", withoutUndefined({ locked: this.locked, state }), options);
    },
    TransformStream(depth, options) {
      if (typeof depth === "number" && depth < 0) return this;
      const { backpressure } = host.streamInfo?.(this) ?? {};
      return inspectFields(
        "TransformStream",
        withoutUndefined({ readable: this.readable, writable: this.writable, backpressure }),
        options,
      );
    },
  };

  function withoutUndefined(object) {
    const keys = ownKeysOf(object);
    for (let i = 0; i < keys.length; i++) if (object[keys[i]] === undefined) delete object[keys[i]];
    return object;
  }
  function inspectFields(name, fields, options) {
    const depth = options.depth === null || options.depth === undefined ? null : options.depth - 1;
    return `${name} ${nodeInspect(fields, { ...options, depth })}`;
  }
  function join(array, separator) {
    let out = "";
    for (let i = 0; i < array.length; i++) out += (i === 0 ? "" : separator) + array[i];
    return out;
  }

  // Defines the inspectors above on the realm's prototypes, for util.inspect.
  // Call it before user code: it replaces what is there.
  function installCustomInspectors() {
    for (const kind in customInspectors) {
      const prototype = globalObject[kind]?.prototype;
      if (!isObject(prototype)) continue;
      defineProperty(prototype, inspectCustom, {
        __proto__: null,
        value: customInspectors[kind],
        writable: true,
        enumerable: false,
        configurable: true,
      });
    }
  }

  // The custom inspector to call, or undefined. Throws if a getter does.
  function customInspectorOf(value, kind) {
    const custom = value[inspectCustom];
    if (typeof custom !== "function") return kind === "" ? undefined : customInspectors[kind === "URLSearchParams" ? "" : kind];
    if (kind !== "" && customInspectors[kind] === undefined) {
      // Ignore an inspector that belongs to the class itself: Bun has none.
      for (let o = value; o !== null; o = getProto(o)) {
        if (hasOwn(o, inspectCustom)) return kindOfPrototype(o) === "" ? custom : undefined;
      }
    }
    if (kind === "URLSearchParams" && !hasOwn(value, inspectCustom)) return undefined;
    return custom;
  }

  const bodyFile = Symbol("file");
  function fileRef(value) {
    return value[bodyFile] || (host.fileRef ? host.fileRef(value) : undefined);
  }

  let bufferPrototype;
  function isBuffer(value) {
    if (host.isBuffer) return host.isBuffer(value);
    bufferPrototype ??= getOwn(globalObject, "Buffer")?.value?.prototype;
    for (let o = getProto(value); o !== null; o = getProto(o)) if (o === bufferPrototype) return true;
    return false;
  }

  // ── tags ─────────────────────────────────────────────────────────────────

  let pendingCustom;
  let pendingMatcher;
  let pendingKind = "";
  const isErrorInstance = value => (host.isErrorInstance ?? types.isNativeError)(value);
  const isStringLike = value => typeof value === "string" || (typeof value === "object" && value !== null && types.isStringObject(value));

  // Tag::get_advanced
  function tagOf(value, hideGlobal, disableCustom) {
    switch (typeof value) {
      case "undefined":
        return T_UNDEFINED;
      case "number":
        return T_NUMBER;
      case "boolean":
        return T_BOOLEAN;
      case "string":
        return T_STRING;
      case "symbol":
        return T_SYMBOL;
      case "bigint":
        return T_BIGINT;
    }
    if (value === null) return T_NULL;
    if (types.isProxy(value)) return host.proxyDetails?.(value) === null ? T_REVOKED_PROXY : T_PROXY;

    const isFunction = typeof value === "function";
    if (!isFunction) {
      const matcher = host.matcherOf?.(value);
      if (matcher) {
        pendingMatcher = matcher;
        return T_MATCHER;
      }
    }
    const proto = getProto(value);
    if (!isFunction && fileRef(value) !== undefined && kindOf(value) !== "Response") {
      pendingKind = "Blob";
      return T_PRIVATE;
    }
    const kind =
      isFunction || proto === null || proto === ObjectPrototype || proto === ArrayPrototype ? "" : kindOf(value);

    if (!disableCustom) {
      const custom = customInspectorOf(value, kind);
      if (custom !== undefined) {
        pendingCustom = custom;
        return T_CUSTOM;
      }
    }
    if (kind !== "") {
      pendingKind = kind;
      if (kind === "URLSearchParams" || kind === "Cookie" || kind === "CookieMap") return T_TO_JSON;
      if (setHas(eventKinds, kind)) return T_EVENT;
      if (kind === "Response" || kind === "Request" || kind === "Blob" || kind === "File" || kind === "Headers" || kind === "FormData")
        return T_PRIVATE;
      return T_OBJECT;
    }
    if (isFunction) return isClass(value) ? T_CLASS : T_FUNCTION;
    if (value === globalObject) return hideGlobal ? T_GLOBAL : T_OBJECT;

    const typeofSymbol = getOwn(value, "$$typeof")?.value;
    if (
      typeofSymbol &&
      (typeofSymbol === symbolFor("react.element") ||
        typeofSymbol === symbolFor("react.transitional.element") ||
        typeofSymbol === symbolFor("react.fragment"))
    )
      return T_JSX;

    if (isArray(value)) return T_ARRAY;
    const brand = objectToString(value);
    if (proto === ObjectPrototype && brand === "[object Object]" && lookup(value, toStringTag) === undefined) return T_OBJECT;

    if (isErrorInstance(value)) return T_ERROR;
    if (types.isMap(value) || types.isWeakMap(value)) return T_MAP;
    if (types.isSet(value) || types.isWeakSet(value)) return T_SET;
    if (types.isArrayBufferView(value) || types.isAnyArrayBuffer(value)) return T_TYPED_ARRAY;
    if (types.isDate(value)) return T_DATE;
    if (types.isRegExp(value)) return T_REGEXP;
    if (types.isPromise(value)) return T_PROMISE;
    if (types.isBoxedPrimitive(value)) {
      if (types.isStringObject(value)) return T_STRING;
      if (types.isNumberObject(value)) return T_NUMBER;
      if (types.isBooleanObject(value)) return T_BOOLEAN;
      return T_OBJECT;
    }
    if (types.isArgumentsObject(value)) return T_ARRAY;
    if (types.isMapIterator(value)) return T_MAP_ITERATOR;
    if (types.isSetIterator(value)) return T_SET_ITERATOR;
    if (types.isGeneratorObject(value)) return T_JSON;
    if (host.timerInfo?.(value)) {
      pendingKind = "Timer";
      return T_PRIVATE;
    }
    switch (brand) {
      case "[object String Iterator]":
        return T_JSON;
      case "[object AsyncGenerator]":
      case "[object DisposableStack]":
      case "[object AsyncDisposableStack]":
      case "[object WebAssembly.Module]":
      case "[object WebAssembly.Instance]":
        if (ownKeysOf(value).length === 0) return T_JSON;
    }
    return T_OBJECT;
  }

  // ── property enumeration (JSC__JSValue__forEachProperty) ─────────────────

  // zig-js keeps the state of string, array and regexp iterators in
  // properties such as `__src` and `__i`.
  const isInternalKey = key => typeof key === "string" && key[0] === "_" && test(/^__(?:src|i|kind|re|str|g|u|done)$/, key);
  const withoutInternalKeys = (key, value) => (isInternalKey(key) ? undefined : value);

  const ownKeys = value => host.ownKeys?.(value) ?? ownKeysOf(value);

  function isFastLevel(object, keys) {
    if (types.isProxy(object) || types.isModuleNamespaceObject(object)) return false;
    for (let i = 0; i < keys.length; i++) {
      const key = keys[i];
      if (isIndexKey(key) || key === "__proto__") return false;
      const desc = getOwn(object, key);
      if (desc === undefined || desc.get !== undefined || desc.set !== undefined) return false;
    }
    return true;
  }

  // Accessors that JSC implements as plain getters; the native ones on other
  // built-in prototypes are attributes, whose value Bun prints.
  let specPrototypes;
  function isAttribute(holder, getter) {
    if (kindOfPrototype(holder) !== "") return true;
    if (!isNativeFunction(getter)) return false;
    if (specPrototypes === undefined) {
      specPrototypes = new Set();
      setAdd(specPrototypes, TypedArrayPrototype);
      const names = ["ArrayBuffer", "SharedArrayBuffer", "DataView", "Iterator", "Map", "Object", "RegExp", "Set"];
      for (let i = 0; i < names.length; i++) {
        const prototype = getOwn(globalObject, names[i])?.value?.prototype;
        if (prototype) setAdd(specPrototypes, prototype);
      }
    }
    return !setHas(specPrototypes, holder);
  }

  // Calls `callback(ctx, key, value, accessor)` like JSC's getPropertySlot():
  // own and inherited, enumerable or not.
  function visitSlot(object, key, ctx, callback) {
    let holder = object;
    let desc;
    try {
      for (; holder !== null; holder = getProto(holder)) {
        desc = getOwn(holder, key);
        if (desc !== undefined) break;
      }
    } catch {
      return;
    }
    if (desc === undefined) return;
    if (!desc.enumerable && (key === "__proto__" || key === toStringTag || key === "__esModule")) return;
    const { get, set } = desc;
    if (get !== undefined || set !== undefined) {
      if (get !== undefined && isAttribute(holder, get)) {
        let value;
        try {
          value = apply(get, object, []);
        } catch {}
        callback(ctx, key, value, 0);
      } else {
        callback(ctx, key, undefined, (get === undefined ? 0 : GETTER) | (set === undefined ? 0 : SETTER));
      }
      return;
    }
    callback(ctx, key, desc.value, 0);
  }

  function forEachProperty(object, ctx, callback) {
    let count = 0;
    let level = object;
    let keys = ownKeys(level);
    let fast = isFastLevel(level, keys);
    const visited = new Set();
    if (test(/^\[object (?:Array|RegExp String) Iterator\]$/, objectToString(object))) {
      for (let i = 0; i < keys.length; i++) if (isInternalKey(keys[i])) setAdd(visited, keys[i]);
    }
    if (fast && keys.length === 0) {
      fast = false;
      const proto = getProto(object);
      // `__proto__` keeps Object.prototype off the fast path, and the slow one
      // stops there: a plain empty object has nothing to print.
      if (proto === ObjectPrototype && hasOwn(proto, "__proto__")) return;
      if (proto !== null) {
        level = proto;
        keys = ownKeys(level);
        fast = isFastLevel(level, keys);
        count = 1;
      }
    }
    while (fast) {
      let anyHits = false;
      for (let i = 0; i < keys.length; i++) {
        const key = keys[i];
        if (key === "constructor" || key === toStringTag || (level !== object && key === "__esModule") || setHas(visited, key)) continue;
        setAdd(visited, key);
        anyHits = true;
        callback(ctx, key, getOwn(level, key)?.value, 0);
      }
      if (!anyHits) break;
      if (count++ >= 5) return;
      const proto = getProto(level);
      if (proto === null || proto === ObjectPrototype || proto === FunctionPrototype) return;
      level = proto;
      keys = ownKeys(level);
      fast = isFastLevel(level, keys);
    }
    while (level !== null && level !== ObjectPrototype && level !== FunctionPrototype && count++ < 5) {
      keys = ownKeysOf(level);
      for (let i = 0; i < keys.length; i++) {
        const key = keys[i];
        if (key === "constructor" || setHas(visited, key)) continue;
        setAdd(visited, key);
        visitSlot(object, key, ctx, callback);
      }
      if (typeof level === "function" || level === globalObject) return;
      level = getProto(level);
    }
  }

  function forEachPropertyNonIndexed(object, ctx, callback) {
    const keys = ownKeysOf(object);
    for (let i = 0; i < keys.length; i++) {
      const key = keys[i];
      if (key === "constructor" || key === "length" || isIndexKey(key)) continue;
      visitSlot(object, key, ctx, callback);
    }
  }

  const sortKey = key => (typeof key === "symbol" ? descriptionOf(key) : key);
  function compareCodePoints(a, b) {
    a = sortKey(a);
    b = sortKey(b);
    const length = min(a.length, b.length);
    for (let i = 0; i < length; i++) {
      const x = codePointAt(a, i);
      const y = codePointAt(b, i);
      if (x !== y) return x - y;
    }
    return a.length - b.length;
  }

  function forEachPropertyOrdered(object, ctx, callback) {
    const keys = sort(ownKeysOf(object), compareCodePoints);
    for (let i = 0; i < keys.length; i++) if (keys[i] !== "constructor") visitSlot(object, keys[i], ctx, callback);
  }

  // Web classes print the members Bun has, plus what the user added.
  function forEachPropertyOfKind(object, kind, ctx, callback) {
    const members = layouts[kind]();
    const known = new Set();
    for (let i = 0; i < members.length; i++) setAdd(known, members[i]);
    const isEvent = setHas(eventKinds, kind);
    if (isEvent && "isTrusted" in object) callback(ctx, "isTrusted", object.isTrusted, 0);
    if (isEvent) setAdd(known, "isTrusted");
    for (let level = object; level !== null && kindOfPrototype(level) === ""; level = getProto(level)) {
      const keys = ownKeysOf(level);
      for (let i = 0; i < keys.length; i++) {
        const key = keys[i];
        if (key === "constructor" || key === "stack" || setHas(known, key) || (typeof key === "string" && key[0] === "_")) continue;
        setAdd(known, key);
        visitSlot(object, key, ctx, callback);
      }
    }
    for (let i = 0; i < members.length; i++) {
      if (!(members[i] in object)) continue;
      let value;
      try {
        value = object[members[i]];
      } catch {}
      callback(ctx, members[i], value, 0);
    }
  }

  // zig-js reports the entries of a Map or Set as own index properties.
  let hasMapIndexKeys;
  const mapsHaveIndexKeys = () => (hasMapIndexKeys ??= ownKeysOf(new Map([[1, 1]])).length > 0);
  const hasIndexArtifacts = value => (types.isMap(value) || types.isSet(value)) && mapsHaveIndexKeys();

  // Own enumerable properties (JSPropertyIterator); symbols go by description.
  function enumerableProperties(object, skipAccessors) {
    const keys = ownKeysOf(object);
    const list = [];
    const skipIndices = hasIndexArtifacts(object);
    for (let i = 0; i < keys.length; i++) {
      const key = keys[i];
      if (skipIndices && isIndexKey(key)) continue;
      const desc = getOwn(object, key);
      if (desc === undefined || !desc.enumerable) continue;
      const isAccessor = desc.get !== undefined || desc.set !== undefined;
      if (skipAccessors && isAccessor) continue;
      push(list, { name: typeof key === "symbol" ? descriptionOf(key) : key, key, value: isAccessor ? object[key] : desc.value });
    }
    return list;
  }

  // ── formatter ────────────────────────────────────────────────────────────

  class Formatter {
    out = "";
    indent = 0;
    depth = 0;
    maxDepth = 8;
    quoteStrings = false;
    quoteKeys = false;
    singleLine = false;
    ordered = false;
    disableCustom = false;
    level = LEVEL_FULL;
    bufferAsText = false;
    colors = false;
    c = NO_COLORS;
    est = 0;
    visited = new Set();
    rest = [];
    restIndex = 0;
    hadErrors = false;

    setColors(enabled) {
      this.colors = enabled;
      this.c = enabled ? COLORS : NO_COLORS;
    }

    goodTime() {
      if (this.est > 80) {
        this.est = this.indent * 2;
        return true;
      }
      return false;
    }

    resetLine() {
      this.est = this.indent * 2;
    }

    writeIndent() {
      if (this.indent > 0) this.out += repeat("  ", this.indent);
    }

    comma() {
      const { c } = this;
      this.out += `${c.r}${c.d},${c.r}`;
      this.est += 1;
    }

    space() {
      this.out += " ";
      this.est += 1;
    }

    tag(value) {
      return tagOf(value, true, this.disableCustom);
    }

    formatValue(value) {
      this.print(this.tag(value), value);
    }

    print(tag, value) {
      switch (tag) {
        case T_FUNCTION:
        case T_ARRAY:
        case T_OBJECT:
        case T_MAP:
        case T_SET:
        case T_ERROR:
        case T_CLASS:
        case T_EVENT: {
          const kind = pendingKind;
          pendingKind = "";
          if (setHas(this.visited, value)) {
            const { c } = this;
            this.out += `${c.r}${c.cyan}[Circular]${c.r}`;
            return;
          }
          setAdd(this.visited, value);
          try {
            this.printCircular(tag, value, kind);
          } finally {
            setDelete(this.visited, value);
          }
          return;
        }
        case T_FORMATTED:
          return this.printFormatted(value);
        case T_STRING:
          return this.printString(value);
        case T_UNDEFINED:
          this.est += 9;
          this.out += `${this.c.r}${this.c.d}undefined${this.c.r}`;
          return;
        case T_NULL:
          this.est += 4;
          this.out += `${this.c.r}${this.c.yellow}null${this.c.r}`;
          return;
        case T_NUMBER:
          return this.printNumber(value);
        case T_BIGINT: {
          const text = bigintToString(value);
          this.est += text.length;
          this.out += `${this.c.r}${this.c.yellow}${text}n${this.c.r}`;
          return;
        }
        case T_BOOLEAN:
          return this.printBoolean(value);
        case T_SYMBOL: {
          const description = descriptionOf(value);
          this.est += 6 + (description === "" ? 0 : description.length + 2);
          this.out += `${this.c.r}${this.c.blue}Symbol(${description})${this.c.r}`;
          return;
        }
        case T_REGEXP: {
          const text = regexpToString(value);
          this.est += text.length;
          this.out += `${this.c.r}${this.c.red}${text}${this.c.r}`;
          return;
        }
        case T_DATE: {
          const text = isNaN(dateGetTime(value)) ? "Invalid Date" : dateToISOString(value);
          this.est += text === "Invalid Date" ? 4 : text.length + 2;
          this.out += `${this.c.r}${this.c.magenta}${text}${this.c.r}`;
          return;
        }
        case T_JSON: {
          const text = jsonStringify(value, withoutInternalKeys, this.indent) ?? "";
          this.est += text.length;
          this.out += text;
          return;
        }
        case T_TO_JSON:
          return this.printToJSON(value);
        case T_TYPED_ARRAY:
          return this.printTypedArray(value);
        case T_MAP_ITERATOR:
          return this.printIterator(value, "MapIterator");
        case T_SET_ITERATOR:
          return this.printIterator(value, "SetIterator");
        case T_PROMISE:
          return this.printPromise(value);
        case T_JSX:
          return this.printJSX(value);
        case T_GLOBAL:
          this.est += 15;
          this.out += `${this.c.cyan}[Global Object]${this.c.r}`;
          return;
        case T_PRIVATE:
          return this.printPrivate(value);
        case T_CUSTOM:
          return this.printCustom(value);
        case T_MATCHER: {
          // `expect.any(String)` and the like: a label, maybe with a value after it.
          const matcher = pendingMatcher;
          this.est += matcher.label.length;
          this.out += matcher.label;
          if ("value" in matcher) {
            this.space();
            this.formatValue(matcher.value);
          }
          return;
        }
        case T_REVOKED_PROXY:
          this.est += 15;
          this.out += `${this.c.r}${this.c.cyan}<Revoked Proxy>${this.c.r}`;
          return;
        case T_PROXY: {
          const target = host.proxyDetails?.(value)?.[0];
          // Without the native the target is unknown; reading it through the
          // proxy would run user traps.
          if (target === undefined) this.out += `${this.c.r}${this.c.cyan}[Proxy]${this.c.r}`;
          else this.print(tagOf(target, false, false), target);
        }
      }
    }

    printCircular(tag, value, kind) {
      switch (tag) {
        case T_FUNCTION:
          return this.printFunction(value);
        case T_CLASS:
          return this.printClass(value);
        case T_ARRAY:
          return this.printArray(value);
        case T_MAP:
          return this.printMap(value);
        case T_SET:
          return this.printSet(value);
        case T_ERROR:
          return this.printErrorLike(value);
        case T_EVENT:
          return this.printEvent(value, kind);
        default:
          return this.printObject(value, kind);
      }
    }

    depthExceeded(name, isCounted = true) {
      const { c } = this;
      if (isCounted) this.est += name.length + 6;
      this.out += `${c.r}${c.cyan}[${name} ...]${c.r}`;
    }

    printString(value) {
      const text = typeof value === "string" ? value : stringValueOf(value);
      const { c } = this;
      this.est += isUTF16(text) ? utf8Length(text) : text.length;
      if (this.quoteStrings) {
        this.out += text === "" ? '""' : `${c.r}${c.green}${quote(text)}${c.r}`;
      } else if (typeof value === "string") {
        this.out += text;
      } else {
        this.out += `${c.r}${c.green}[String: ${quote(text)}]${c.r}`;
      }
    }

    printNumber(value) {
      const { c } = this;
      if (typeof value === "object") {
        const name = className(value);
        const text = `${value}`;
        this.est += name.length + text.length + (name === "Number" ? 4 : 11);
        this.out += `${c.r}${c.yellow}[${name === "Number" ? name : `Number (${name})`}: ${text}]${c.r}`;
        return;
      }
      const text = formatNumber(value);
      this.est += text.length;
      this.out += `${c.r}${c.yellow}${text}${c.r}`;
    }

    printBoolean(value) {
      const { c } = this;
      if (typeof value === "object") {
        const name = className(value);
        const text = `${value}`;
        this.est += text.length + (name === "Boolean" ? 11 : name.length + 13);
        this.out += `${c.r}${c.yellow}[${name === "Boolean" ? name : `Boolean (${name})`}: ${text}]${c.r}`;
        return;
      }
      this.est += value ? 4 : 5;
      this.out += `${c.r}${c.yellow}${value}${c.r}`;
    }

    printFunction(value) {
      const { c } = this;
      const name = functionName(value);
      const proto = getProto(value);
      const kind = (isObject(proto) && nameOf(proto)) || "Function";
      this.out += name === "" || name === kind ? `${c.cyan}[${kind}]${c.r}` : `${c.cyan}[${kind}: ${name}]${c.r}`;
    }

    printClass(value) {
      const { c } = this;
      const nameOfClass = fn => isMock(fn) ? nameOf(fn) || "Mock" : (isObject(fn.prototype) && kindOfPrototype(fn.prototype)) || nameOf(fn);
      const name = nameOfClass(value);
      const proto = getProto(value);
      const parent = isClass(proto) ? nameOfClass(proto) : "";
      this.est += name.length + parent.length;
      this.out += `${c.cyan}[class ${name || "(anonymous)"}${parent && ` extends ${parent}`}]${c.r}`;
    }

    printPromise(value) {
      const { c } = this;
      if (!this.singleLine && this.goodTime()) {
        this.out += "\n";
        this.writeIndent();
      }
      const state = host.promiseState?.(value)?.state;
      // Not a state Bun prints: the host cannot observe this promise.
      const text = state === "fulfilled" ? "<resolved>" : state === undefined ? "<state unknown>" : `<${state}>`;
      this.out += `Promise { ${c.r}${c.cyan}${text}${c.r} }`;
    }

    printCustom(value) {
      const custom = pendingCustom;
      const maxDepth = this.maxDepth;
      const options = { stylize: this.colors ? stylizeWithColor : stylizeNoColor, depth: maxDepth, colors: this.colors };
      const result = apply(custom, value, [max(maxDepth - this.depth, 0), options, host.inspect]);
      if (typeof result === "string") this.out += result;
      else this.print(tagOf(result, false, result === value), result);
    }

    printToJSON(value) {
      const kind = pendingKind;
      pendingKind = "";
      const toJSON = value.toJSON;
      if (typeof toJSON === "function" && (kind !== "URLSearchParams" || hasOwn(value, "toJSON"))) {
        let result;
        try {
          result = apply(toJSON, value, []);
        } catch {
          this.out += "{}";
          return;
        }
        return this.printJSONResult(result);
      }
      if (typeof value.forEach === "function") return this.printJSONResult(entriesToObject(value, kind));
      this.out += "{}";
    }

    printJSONResult(result) {
      const quoteKeys = this.quoteKeys;
      this.quoteKeys = true;
      this.print(tagOf(result, false, false), result);
      this.quoteKeys = quoteKeys;
    }

    printObjectWithQuotedKeys(object) {
      const quoteKeys = this.quoteKeys;
      this.quoteKeys = true;
      this.print(T_OBJECT, object);
      this.quoteKeys = quoteKeys;
    }

    // ── arrays ──

    emptyItems(count) {
      const { c } = this;
      const text = count === 1 ? "empty item" : `${count} x empty items`;
      this.est += text.length;
      this.out += `${c.r}${c.d}${text}${c.r}`;
    }

    separator() {
      this.comma();
      if (!this.singleLine && (this.ordered || this.goodTime())) {
        this.out += "\n";
        this.writeIndent();
        return true;
      }
      this.space();
      return false;
    }

    arrayElement(tag, element) {
      this.print(tag, element);
      if (this.colors && isStringLike(element)) this.out += COLORS.r;
    }

    printArray(value) {
      const length = value.length;
      if (!(length > 0)) {
        this.out += "[]";
        this.est += 2;
        return;
      }
      if (this.depth > this.maxDepth) return this.depthExceeded("Array");

      let wasGoodTime = length > 10;
      const quoteStrings = this.quoteStrings;
      this.indent++;
      this.depth++;
      this.est += 2;
      this.quoteStrings = true;

      let emptyStart = -1;
      const firstIsHole = value[0] === undefined && !hasOwn(value, 0);
      const first = firstIsHole ? undefined : value[0];
      const firstTag = this.tag(first);
      wasGoodTime = wasGoodTime || firstTag > T_LAST_PRIMITIVE + (firstTag === T_REGEXP ? T_REGEXP : 0) || this.goodTime();
      if (!this.singleLine && (this.ordered || wasGoodTime)) {
        this.resetLine();
        this.out += "[\n";
        this.writeIndent();
        this.est += 1;
      } else {
        this.out += "[ ";
        this.est += 2;
      }
      if (firstIsHole) emptyStart = 0;
      else this.arrayElement(firstTag, first);

      let nonEmpty = 1;
      let indices;
      let i = 1;
      while (i < length) {
        const element = value[i];
        if (element === undefined && !hasOwn(value, i)) {
          if (emptyStart < 0) emptyStart = i;
          i++;
          // Jump over long runs of holes.
          if (i - emptyStart > 64) {
            indices ??= indexKeys(value);
            i = nextIndex(indices, i, length);
          }
          continue;
        }
        if (nonEmpty >= 100) {
          this.comma();
          this.out += "\n";
          this.est = 0;
          this.writeIndent();
          const { c } = this;
          this.est += 16;
          this.out += `${c.r}${c.d}... ${length - i} more items${c.r}`;
          break;
        }
        nonEmpty++;
        if (emptyStart >= 0) {
          if (emptyStart > 0 && this.separator()) wasGoodTime = true;
          this.emptyItems(i - emptyStart);
          emptyStart = -1;
        }
        if (this.separator()) wasGoodTime = true;
        this.arrayElement(this.tag(element), element);
        i++;
      }
      if (emptyStart >= 0) {
        if (emptyStart > 0 && this.separator()) wasGoodTime = true;
        this.emptyItems(length - emptyStart);
      }
      if (isArray(value)) {
        const ctx = { formatter: this, always: !this.singleLine && this.goodTime(), parent: value, count: i };
        forEachPropertyNonIndexed(value, ctx, printProperty);
      }
      this.quoteStrings = quoteStrings;
      this.depth--;
      this.indent--;

      if (!this.singleLine && (this.ordered || wasGoodTime || this.goodTime())) {
        this.out += "\n";
        this.writeIndent();
        this.out += "]";
        this.resetLine();
        this.est += 1;
      } else {
        this.out += " ]";
        this.est += 2;
      }
    }

    printTypedArray(value) {
      const { c } = this;
      let name;
      let length;
      let elements = value;
      if (types.isTypedArray(value)) {
        name = typedArrayTag(value);
        length = typedArrayLength(value);
        if (name === "Uint8Array") {
          if (this.bufferAsText) {
            const text = decodeUTF8(value, length);
            if (text !== undefined) {
              this.out += `${c.r}${c.green}${replace(quote(text), /\\u00([0-9a-f]{2})/g, upperHexEscape)}${c.r}`;
              return;
            }
          }
          if (isBuffer(value)) name = "Buffer";
        }
      } else if (types.isDataView(value)) {
        name = "DataView";
        length = dataViewLength(value);
        elements = new Uint8Array(dataViewBuffer(value), dataViewOffset(value), length);
      } else {
        name = types.isSharedArrayBuffer(value) ? "SharedArrayBuffer" : "ArrayBuffer";
        elements = new Uint8Array(value);
        length = typedArrayLength(elements);
      }
      if (length === 0) {
        this.out += `${name}(0) []`;
        return;
      }
      let out = `${name}(${length}) [ `;
      const shown = min(length, 513);
      const suffix = startsWith(name, "Big") ? "n" : "";
      for (let i = 0; i < shown; i++) {
        if (i > 0) out += `${c.r}${c.d},${c.r} `;
        const element = elements[i];
        out += `${c.r}${c.yellow}${suffix === "" ? `${element}` : `${bigintToString(element)}n`}${c.r}`;
      }
      this.est += (shown - 1) * 2;
      if (length > shown) out += `${c.r}${c.d}${suffix}, ... ${length - shown} more${c.r}`;
      this.out += `${out} ]`;
    }

    // ── collections ──

    printMap(value) {
      const isWeak = types.isWeakMap(value);
      const name = isWeak ? "WeakMap" : "Map";
      const size = isWeak ? 0 : value.size | 0;
      if (size === 0) {
        this.out += `${name} {}`;
        return;
      }
      if (this.depth > this.maxDepth) return this.depthExceeded(name);
      this.collection(`${name}(${size}) {`, print => mapForEach(value, (v, k) => print(k, v, true)));
    }

    printSet(value) {
      const isWeak = types.isWeakSet(value);
      const name = isWeak ? "WeakSet" : "Set";
      const size = isWeak ? 0 : value.size | 0;
      if (size === 0) {
        this.out += `${name} {}`;
        return;
      }
      if (this.depth > this.maxDepth) return this.depthExceeded(name);
      this.collection(`${name}(${size}) {`, print => setForEach(value, v => print(v, undefined, false)));
    }

    collection(header, iterate) {
      const quoteStrings = this.quoteStrings;
      this.quoteStrings = true;
      this.out += header + (this.singleLine ? " " : "\n");
      this.indent++;
      this.depth++;
      let count = 0;
      iterate((key, value, isPair) => {
        if (!this.singleLine) this.writeIndent();
        else if (count > 0) {
          this.comma();
          this.out += " ";
        }
        count++;
        this.formatValue(key);
        if (isPair) {
          this.out += ": ";
          this.formatValue(value);
        }
        if (!this.singleLine) {
          this.comma();
          this.out += "\n";
        }
      });
      this.depth--;
      this.indent--;
      this.quoteStrings = quoteStrings;
      if (!this.singleLine) this.writeIndent();
      else if (count > 0) this.out += " ";
      this.out += "}";
    }

    printIterator(value, label) {
      if (this.depth > this.maxDepth) return this.depthExceeded(label);
      const quoteStrings = this.quoteStrings;
      this.quoteStrings = true;
      this.out += `${label} { `;
      this.indent++;
      this.depth++;
      const preview = host.iteratorPreview?.(value);
      const entries = preview?.entries;
      // Not something Bun prints: the host cannot look inside the iterator.
      if (!entries) this.out += "<items unknown> ";
      const count = entries ? entries.length : 0;
      for (let i = 0; i < count; i++) {
        if (!this.singleLine) {
          this.out += "\n";
          this.writeIndent();
        } else if (i > 0) {
          this.comma();
          this.out += " ";
        }
        this.formatValue(entries[i]);
        if (!this.singleLine) this.comma();
      }
      if (count > 0) {
        if (!this.singleLine) this.out += "\n";
        else if (label === "MapIterator") this.out += " ";
      }
      this.depth--;
      this.indent--;
      this.quoteStrings = quoteStrings;
      if (!this.singleLine && entries) this.writeIndent();
      this.out += "}";
    }

    // ── objects ──

    printObject(value, kind) {
      const quoteStrings = this.quoteStrings;
      this.quoteStrings = true;
      const always = !this.singleLine && this.goodTime();
      if (this.depth > this.maxDepth) {
        if (this.singleLine) this.out += " ";
        else if (this.goodTime()) {
          this.out += "\n";
          this.writeIndent();
          this.resetLine();
        }
        this.depthExceeded(kind || nameOf(value) || "Object", false);
        this.quoteStrings = quoteStrings;
        return;
      }
      const ctx = { formatter: this, always, parent: value, count: 0 };
      if (this.ordered) forEachPropertyOrdered(value, ctx, printProperty);
      else if (kind !== "" && layouts[kind] !== undefined) forEachPropertyOfKind(value, kind, ctx, printProperty);
      else forEachProperty(value, ctx, printProperty);

      if (ctx.count === 0) {
        const name = objectName(value);
        this.out += name === undefined ? "{}" : `${name} {}`;
      } else {
        this.depth--;
        if (ctx.always) {
          this.indent = max(this.indent - 1, 0);
          this.comma();
          this.out += "\n";
          this.writeIndent();
          this.out += "}";
          this.est += 1;
        } else {
          // Bun leaves `indent` raised here; it is never written on one line.
          this.est += 2;
          this.out += " }";
        }
      }
      this.quoteStrings = quoteStrings;
    }

    printEvent(value, kind) {
      let type;
      try {
        type = value.type;
      } catch {}
      if (type !== "message" && type !== "error") return this.printObject(value, kind);
      if (this.depth > this.maxDepth) return this.depthExceeded(kind || nameOf(value) || "Object");
      const { c, singleLine } = this;
      const end = singleLine ? "" : "\n";
      this.out += `${c.r}${c.cyan}${type === "message" ? "MessageEvent" : "ErrorEvent"}${c.r} {\n`;
      this.indent++;
      this.depth++;
      const quoteStrings = this.quoteStrings;
      this.quoteStrings = true;
      this.writeIndent();
      this.out += `${c.r}type: ${c.green}"${type}"${c.r}${c.d},${c.r}${singleLine ? " " : "\n"}`;
      const field = (name, data) => {
        if (!singleLine) this.writeIndent();
        this.out += `${c.r}${c.blue}${name}${c.d}:${c.r} `;
        this.formatValue(data);
        this.comma();
        this.out += end;
      };
      if (typeof value.message === "string") field("message", value.message);
      if (type === "message") field("data", value.data);
      else if ("error" in value) field("error", value.error);
      this.quoteStrings = quoteStrings;
      this.depth--;
      this.indent--;
      if (!singleLine) this.writeIndent();
      this.out += "}";
    }

    // ── web classes ──

    printPrivate(value) {
      const kind = pendingKind;
      pendingKind = "";
      switch (kind) {
        case "Response":
          return this.printResponse(value);
        case "Request":
          return this.printRequest(value);
        case "Blob":
        case "File":
          return this.printBlob(value);
        case "Headers":
          this.est += 8;
          this.out += `${this.c.r}Headers `;
          return this.printObjectWithQuotedKeys(headersToObject(value));
        case "FormData":
          return this.printFormData(value);
        case "Timer": {
          const { kind: name, id, repeat: repeats } = host.timerInfo(value);
          const { c } = this;
          this.est += name.length + 5 + `${id}`.length * (repeats ? 2 : 1) + (repeats ? 8 : 0);
          this.out += `${c.r}${c.blue}${name}${c.r} ${c.d}(#${c.yellow}${id}${c.r}${c.d}${repeats ? ", repeats" : ""})${c.r}`;
        }
      }
    }

    printFormData(value) {
      if (typeof value.toJSON !== "function") return this.printObjectWithQuotedKeys(entriesToObject(value, "FormData"));
      return this.printObjectWithQuotedKeys(value.toJSON());
    }

    field(name, print) {
      this.writeIndent();
      this.out += `${this.c.r}${name}${this.c.d}:${this.c.r} `;
      print();
    }

    printBody({ blob, size, stream }, prefix) {
      if (blob === undefined && !size && stream === undefined) return;
      const { c } = this;
      prefix();
      this.out += "\n";
      this.writeIndent();
      if (blob !== undefined) this.printBlob(blob);
      else if (stream !== undefined) this.print(T_OBJECT, stream);
      else this.out += `${c.r}Blob${c.r} (${c.yellow}${formatSize(size)}${c.r})`;
    }

    printResponse(value) {
      const { c } = this;
      const body = bodyInfo(value);
      this.out += `Response ${body.size === undefined ? "" : `(${formatSize(body.size)}) `}{\n`;
      this.indent++;
      const next = () => {
        this.comma();
        this.out += "\n";
      };
      this.field("ok", () => this.printBoolean(value.ok));
      next();
      this.field("url", () => (this.out += `"${c.r}${c.b}${value.url}${c.r}"`));
      next();
      this.field("status", () => this.printNumber(value.status));
      next();
      this.field("statusText", () => (this.out += `${c.r}"${c.b}${value.statusText}${c.r}"`));
      next();
      this.field("headers", () => this.print(tagOf(value.headers, true, false), value.headers));
      next();
      this.field("redirected", () => this.printBoolean(value.redirected));
      next();
      this.resetLine();
      this.field("bodyUsed", () => this.printBoolean(value.bodyUsed));
      this.printBody(body, () => this.comma());
      this.indent--;
      this.out += "\n";
      this.writeIndent();
      this.out += "}";
      this.resetLine();
    }

    printRequest(value) {
      const { c } = this;
      const body = bodyInfo(value);
      const params = host.requestParams?.(value);
      this.out += `${params ? "BunRequest" : "Request"} ${body.size === undefined ? "" : `(${formatSize(body.size)}) `}{\n`;
      this.indent++;
      this.field("method", () => (this.out += `"${value.method}"`));
      this.comma();
      this.out += "\n";
      this.field("url", () => (this.out += `"${c.b}${value.url}${c.r}"`));
      this.comma();
      this.out += "\n";
      if (params) {
        this.field("params", () => this.print(T_OBJECT, params));
        this.comma();
        this.out += "\n";
      }
      this.field("headers", () => this.print(tagOf(value.headers, true, false), value.headers));
      this.printBody(body, () => {});
      this.indent--;
      this.out += "\n";
      this.writeIndent();
      this.out += "}";
    }

    printBlob(blob) {
      const { c } = this;
      const ref = fileRef(blob);
      const isFile = !ref && (kindOf(blob) === "File" || (typeof globalObject.File === "function" && blob instanceof globalObject.File));
      if (ref) {
        this.out += `${c.r}FileRef${c.r}`;
        this.out +=
          ref.path === undefined
            ? ` (${c.r}fd${c.d}:${c.r} ${c.yellow}${ref.fd}${c.r})${c.r}`
            : ` (${c.green}"${ref.path}"${c.r})${c.r}`;
      } else {
        this.out += `${c.r}${isFile ? "File" : "Blob"}${c.r} (${c.yellow}${formatSize(blob.size)}${c.r})`;
      }
      const fields = [];
      if (!ref && typeof blob.name === "string") push(fields, `name${c.d}:${c.r} ${c.green}"${blob.name}"${c.r}`);
      if (blob.type) push(fields, `type${c.d}:${c.r} ${c.green}"${blob.type}"${c.r}`);
      if (ref && ref.start) push(fields, `offset${c.d}:${c.r} ${c.yellow}${ref.start}${c.r}\n`);
      if (isFile && blob.lastModified) push(fields, `lastModified${c.d}:${c.r} ${c.yellow}${blob.lastModified}${c.r}`);
      if (fields.length === 0) return;
      this.out += " {\n";
      this.indent++;
      for (let i = 0; i < fields.length; i++) {
        this.writeIndent();
        this.out += fields[i];
        if (i + 1 < fields.length) this.comma();
        this.out += "\n";
      }
      this.indent--;
      this.writeIndent();
      this.out += "}";
    }

    // ── JSX ──

    printJSX(value) {
      const { c } = this;
      let name = "unknown";
      let isPrimitive = false;
      const type = value.type;
      if (type !== undefined) {
        if (typeof type === "symbol") name = "";
        else if (isStringLike(type)) {
          name = `${type}`;
          isPrimitive = true;
        } else if (isObject(type)) name = nameProperty(type) || "NoName";
        else name = `${type}`;
      }
      this.out += `${c.r}<${isPrimitive ? c.green : c.cyan}${name}${c.r}`;

      const quoteStrings = this.quoteStrings;
      const key = value.key;
      if (key !== undefined && key !== null) {
        this.out += " key=";
        this.quoteStrings = true;
        this.formatValue(key);
        this.quoteStrings = quoteStrings;
      }
      const props = value.props;
      if (props === undefined || !isObject(props)) {
        this.out += " />";
        return;
      }
      this.quoteStrings = true;
      const list = enumerableProperties(props, false);
      const children = props.children;
      if (list.length > 0) {
        this.printJSXProps(list, list.length - (children === undefined ? 0 : 1));
        if (children !== undefined && !this.singleLine) {
          const tag = tagOf(children, false, false);
          if (tag === T_STRING || tag === T_REGEXP || tag === T_JSX || tag === T_ARRAY) {
            if (this.printJSXChildren(children, tag)) {
              this.out += `</${c.r}${isPrimitive ? c.green : c.cyan}${name}${c.r}>`;
            }
            this.quoteStrings = quoteStrings;
            return;
          }
        }
      }
      this.quoteStrings = quoteStrings;
      this.out += " />";
    }

    printJSXProps(list, countWithoutChildren) {
      const { c } = this;
      this.indent++;
      let needsSpace = true;
      for (let i = 0; i < list.length; i++) {
        const { name, value } = list[i];
        if (name === "children" || name === "") continue;
        const tag = this.tag(value);
        if (needsSpace) this.space();
        needsSpace = false;
        this.out += `${c.r}${c.blue}${slice(name, 0, 128)}${c.d}=${c.r}`;
        const stringLike = this.colors && isStringLike(value);
        if (stringLike) this.out += `${c.r}${c.green}`;
        this.print(tag, value);
        if (stringLike) this.out += c.r;
        if (i + 1 < countWithoutChildren) {
          if (!this.singleLine && i > 3) {
            this.out += "\n";
            this.writeIndent();
          } else this.space();
        }
      }
      this.indent--;
    }

    // Returns false when there was nothing to print, which leaves the tag open.
    printJSXChildren(children, tag) {
      const { c } = this;
      if (tag === T_STRING || tag === T_REGEXP) {
        const text = `${children}`;
        if (text === "") return false;
        this.out += `${c.r}>`;
        if (text.length < 128) {
          this.out += text;
          return true;
        }
        this.indent++;
        this.out += "\n";
        this.writeIndent();
        this.indent--;
        this.out += `${text}\n`;
        this.writeIndent();
        return true;
      }
      if (tag === T_JSX) {
        this.out += ">\n";
        this.indent++;
        this.writeIndent();
        this.print(tag, children);
        this.indent--;
      } else {
        const length = children.length;
        if (length === 0) return false;
        this.out += ">\n";
        this.indent++;
        this.writeIndent();
        const quoteStrings = this.quoteStrings;
        this.quoteStrings = false;
        for (let i = 0; i < length; i++) {
          this.formatValue(children[i]);
          if (i + 1 < length) {
            this.out += "\n";
            this.writeIndent();
          }
        }
        this.quoteStrings = quoteStrings;
        this.indent--;
      }
      this.out += "\n";
      this.writeIndent();
      return true;
    }

    // ── errors (VirtualMachine.printErrorlikeObject) ──

    printErrorLike(value) {
      const errors = isObject(value) && isErrorInstance(value) && !types.isProxy(value) ? aggregatedErrors(value) : undefined;
      if (errors === undefined) return this.printErrorInstance(value);
      if (this.depth + 1 > this.maxDepth) {
        this.printErrorInstance(value);
        for (let i = 0; i < errors.length; i++) {
          this.depthExceeded("Error");
          this.out += "\n";
        }
        return;
      }
      this.depth++;
      // The aggregate itself is not printed, so a cause may still refer to it.
      setDelete(this.visited, value);
      for (let i = 0; i < errors.length; i++) this.printErrorLike(errors[i]);
      this.depth--;
    }

    printErrorInstance(value) {
      const { c } = this;
      const hadErrors = this.hadErrors;
      this.hadErrors = true;
      const isError = isObject(value) && !types.isProxy(value) && isErrorInstance(value);
      const wasVisited = isError && setHas(this.visited, value);
      if (isError) setAdd(this.visited, value);

      const { name, message } = describeError(value, isError);
      const frames = isError ? errorFrames(value) : [];
      if (this.level !== LEVEL_WARN) this.printSource(frames);

      let code;
      if (isError) {
        const own = lookupValue(value, "code");
        if (typeof own === "string" && !isUTF16(own)) code = own;
      }
      this.printErrorName(name, message, code);

      const appended = [];
      if (isError) this.printErrorProperties(value, code, hadErrors, appended);
      else {
        this.print(tagOf(value, true, true), value);
        this.out += "\n";
      }
      for (let i = 0; i < frames.length; i++) this.out += formatFrame(frames[i], c, this.colors);

      for (let i = 0; i < appended.length; i++) {
        this.out += "\n";
        if (this.depth + 1 > this.maxDepth) {
          this.depthExceeded("Error");
          continue;
        }
        this.depth++;
        this.printErrorInstance(appended[i]);
        this.depth--;
      }
      if (isError && !wasVisited) setDelete(this.visited, value);
      this.hadErrors = hadErrors;
    }

    printErrorName(name, message, code) {
      const { c } = this;
      if (name === "Error" && message !== "") {
        name = "";
        if (code !== undefined && !test(/[^\x00-\x7f]/, code) && message.length > code.length + 3 && startsWith(message, `${code}: `)) {
          name = code;
          message = slice(message, code.length + 2);
        }
      }
      const color = this.level === LEVEL_NORMAL ? "" : this.level === LEVEL_WARN ? c.yellow : c.red;
      const label = `${c.r}${color}${name || (this.level === LEVEL_WARN ? "warn" : "error")}`;
      if (message !== "") this.out += `${label}${c.r}${c.d}:${c.r} ${c.b}${message}${c.r}\n`;
      else if (name !== "") this.out += `${label}${c.r}${c.d}:${c.r} \n`;
      else this.out += `${label}${c.r}\n`;
    }

    printErrorProperties(value, code, hadErrors, appended) {
      const { c } = this;
      const list = enumerableProperties(value, true);
      let longest = 0;
      for (let i = 0; i < list.length; i++) if (!isIndexKey(list[i].key) && list[i].key !== "stack") longest = max(longest, list[i].name.length);
      longest = min(longest, 10);
      let sawCause = false;
      let any = false;
      for (let i = 0; i < list.length; i++) {
        const { name, key, value: field } = list[i];
        if (name === "" || isIndexKey(key) || name === "message" || name === "name" || name === "stack") continue;
        if (name === "code" && code !== undefined) continue;
        const isError = isObject(field) && !types.isProxy(field) && isErrorInstance(field);
        const isCircular = isError && setHas(this.visited, field);
        if (isError && name === "cause" && (isCircular || !hadErrors)) sawCause = true;
        if (isError && !hadErrors && !isCircular) {
          push(appended, field);
          continue;
        }
        any = true;
        this.out += `${repeat(" ", max(longest - name.length, 0))} ${name}${c.r}${c.d}:${c.r} `;
        this.printErrorProperty(field);
        this.out += `${c.r}${c.d},${c.r}\n`;
      }
      if (code !== undefined) {
        any = true;
        this.out += `${repeat(" ", max(longest - 4, 0))} code${c.r}${c.d}:${c.r} ${c.green}${quote(code)}${c.r}\n`;
      }
      if (!sawCause) {
        // `cause` set through the constructor is not enumerable.
        const cause = getOwn(value, "cause")?.value;
        if (isObject(cause) && !types.isProxy(cause) && isErrorInstance(cause)) {
          if (setHas(this.visited, cause)) {
            any = true;
            this.out += `${repeat(" ", max(longest - 5, 0))} cause${c.r}${c.d}:${c.r} ${c.r}${c.cyan}[Circular]${c.r}${c.r}${c.d},${c.r}\n`;
          } else push(appended, cause);
        }
      }
      if (any) this.out += "\n";
    }

    printErrorProperty(field) {
      const { quoteStrings, maxDepth, bufferAsText, disableCustom } = this;
      this.depth++;
      this.bufferAsText = true;
      this.maxDepth = this.depth;
      this.quoteStrings = true;
      this.disableCustom = true;
      this.formatValue(field);
      this.depth--;
      this.maxDepth = maxDepth;
      this.quoteStrings = quoteStrings;
      this.bufferAsText = bufferAsText;
      this.disableCustom = disableCustom;
    }

    printSource(frames) {
      if (typeof host.sourceLines !== "function" || frames.length === 0) return;
      let source;
      for (let i = 0; i < frames.length && source === undefined; i++) {
        const { url } = frames[i];
        if (url !== "" && url !== "native" && url !== "unknown" && !test(/^(?:bun|node|home|native):/, url) && !startsWith(url, "[")) source = frames[i];
      }
      if (source === undefined) return;
      const lines = host.sourceLines(source.url, source.line, 6);
      if (!lines || lines.length === 0) return;
      let top = frames[0];
      for (let i = 0; i < frames.length; i++) {
        if (test(/^(?:bun|node|home):/, frames[i].url)) continue;
        top = frames[i];
        break;
      }
      const { c } = this;
      const pad = `${source.line}`.length;
      for (let i = 0; i < lines.length; i++) {
        const isLast = i === lines.length - 1;
        const number = `${source.line - (lines.length - 1 - i)}`;
        const text = trimSourceLine(lines[i]);
        if (isLast && text === "") return;
        const shown = slice(text, 0, 1024);
        const isTruncated = shown.length !== text.length;
        this.out += `${repeat(" ", max(pad - number.length, 0))}${c.r}${c.b}${number} |${c.r} ${this.colors ? highlight(shown) : shown}`;
        if (isTruncated && this.colors) this.out += `${c.r}${c.d} | ... truncated ${c.r}`;
        this.out += "\n";
        if (!isLast) continue;
        const column = top.column - 1;
        if (!isTruncated && (shown.length < 512 || column > 512)) this.out += `${repeat(" ", pad + 3 + max(column, 0))}${c.red}${c.b}^${c.r}\n`;
        else this.out += "\n";
      }
    }

    // ── console.log("%s", ...) ──

    // Port of write_with_formatting, including its index quirks after `%%`.
    printFormatted(value) {
      let text = value;
      if (typeof text !== "string") text = `${text}`;
      this.est += utf8Length(text);
      const { rest } = this;
      let i = 0;
      let hitPercent = false;
      while (i < text.length) {
        if (hitPercent) {
          i = 0;
          hitPercent = false;
        }
        if (text[i] !== "%") {
          i++;
          continue;
        }
        i++;
        if (i >= text.length || this.restIndex >= rest.length) break;
        const token = text[i];
        if (token === "%") {
          this.out += slice(text, 0, i);
          text = slice(text, i + 1);
          i = 1;
          continue;
        }
        if (indexOf("sfoOdicj", token) < 0) {
          i++;
          continue;
        }
        this.out += slice(text, 0, i - 1);
        text = slice(text, i + 1);
        i = 0;
        hitPercent = true;
        this.formatToken(token, rest[this.restIndex++]);
        if (this.restIndex >= rest.length) break;
        i++;
      }
      this.out += text;
    }

    formatToken(token, value) {
      let text;
      switch (token) {
        case "s":
          if (typeof value === "string") text = value;
          else if (typeof value === "object" && value !== null && types.isStringObject(value)) return this.printString(value);
          else if (typeof value === "symbol") throw new TypeError("Cannot convert a symbol to a string");
          else if (typeof value === "object" && value !== null && types.isRegExp(value)) return this.print(T_REGEXP, value);
          else text = `${value}`;
          break;
        case "d":
        case "i":
          text = formatInteger(value);
          break;
        case "f":
          text = typeof value === "symbol" ? "NaN" : `${+value}`;
          break;
        case "o":
        case "O":
          return this.print(tagOf(value, false, false), value);
        case "c":
          return;
        case "j":
          text = jsonStringify(value) ?? "";
      }
      this.est += text.length;
      this.out += text;
    }
  }

  function formatInteger(value) {
    if (typeof value === "symbol") return "NaN";
    let number = +value;
    if (!isFinite(number)) return "NaN";
    if (number === 0) return "0";
    const sign = number < 0 ? "-" : "";
    number = abs(number);
    // parseInt() stops at the "." or "e" of an exponent.
    if (number >= 1e21) while (number >= 10) number /= 10;
    else if (number < 1e-6) while (number < 1) number *= 10;
    const integer = floor(number);
    return integer === 0 ? "0" : sign + integer;
  }

  function indexKeys(array) {
    const keys = ownKeysOf(array);
    const indices = [];
    for (let i = 0; i < keys.length && isIndexKey(keys[i]); i++) push(indices, +keys[i]);
    return indices;
  }
  function nextIndex(indices, from, length) {
    let low = 0;
    let high = indices.length;
    while (low < high) {
      const middle = (low + high) >>> 1;
      if (indices[middle] < from) low = middle + 1;
      else high = middle;
    }
    return low < indices.length ? min(indices[low], length) : length;
  }

  const upperHexEscape = (_match, hex) => `\\u00${toUpperCase(hex)}`;

  // Returns undefined unless the bytes are valid UTF-8.
  function decodeUTF8(bytes, length) {
    let out = "";
    for (let i = 0; i < length; ) {
      const byte = bytes[i++];
      if (byte < 0x80) {
        out += String.fromCharCode(byte);
        continue;
      }
      const extra = byte >= 0xc2 && byte < 0xe0 ? 1 : byte >= 0xe0 && byte < 0xf0 ? 2 : byte >= 0xf0 && byte < 0xf5 ? 3 : 0;
      if (extra === 0 || i + extra > length) return undefined;
      let code = byte & (0x3f >> extra);
      for (let j = 0; j < extra; j++) {
        const next = bytes[i++];
        if ((next & 0xc0) !== 0x80) return undefined;
        code = (code << 6) | (next & 0x3f);
      }
      if ((extra === 2 && code < 0x800) || (extra === 3 && code < 0x10000) || code > 0x10ffff) return undefined;
      if (code >= 0xd800 && code <= 0xdfff) return undefined;
      out += String.fromCodePoint(code);
    }
    return out;
  }

  // PropertyIteratorCtx.for_each
  function printProperty(ctx, key, value, accessor) {
    if (key === "constructor") return;
    const { formatter, parent } = ctx;
    const { c, singleLine } = formatter;
    const tag = accessor === 0 ? formatter.tag(value) : 0;
    const kind = pendingKind;
    const custom = pendingCustom;

    if (ctx.count === 0) {
      if (typeof parent !== "function") {
        const name = objectName(parent);
        if (name !== undefined) formatter.out += `${name} `;
      }
      if (!singleLine) ctx.always = true;
      formatter.est = formatter.indent * 2 + 1;
      formatter.indent++;
      formatter.depth++;
      if (singleLine) formatter.out += "{ ";
      else {
        formatter.out += "{\n";
        formatter.writeIndent();
      }
    } else {
      formatter.comma();
      if (!singleLine && (ctx.always || formatter.goodTime())) {
        formatter.out += "\n";
        formatter.writeIndent();
        formatter.resetLine();
      } else formatter.space();
    }
    ctx.count++;

    if (typeof key === "symbol") {
      const description = descriptionOf(key);
      formatter.est += 12 + description.length;
      formatter.out += `${c.r}${c.d}[${c.r}${c.blue}Symbol(${description})${c.r}${c.d}]:${c.r} `;
    } else if (!formatter.quoteKeys && isIdentifier(key)) {
      formatter.est += key.length + 1;
      formatter.out += `${c.r}${key}${c.d}:${c.r} `;
    } else {
      formatter.est += key.length + 2;
      formatter.out += `${c.r}${c.green}${isUTF16(key) ? `"${key}"` : quote(key)}${c.r}${c.d}:${c.r} `;
    }

    if (accessor !== 0) {
      const text = accessor === GETTER ? "[Getter]" : accessor === SETTER ? "[Setter]" : "[Getter/Setter]";
      formatter.out += `${c.cyan}${text}${c.r}`;
      return;
    }
    const stringLike = formatter.colors && isStringLike(value);
    if (stringLike) formatter.out += `${c.r}${c.green}`;
    pendingKind = kind;
    pendingCustom = custom;
    formatter.print(tag, value);
    if (stringLike) formatter.out += c.r;
  }

  // ── web class data ───────────────────────────────────────────────────────

  // Groups the entries of a Headers/FormData/URLSearchParams like Bun's toJSON().
  function entriesToObject(value, name) {
    const object = {};
    value.forEach((item, key) => {
      const previous = hasOwn(object, key) ? object[key] : undefined;
      const next = previous === undefined ? item : isArray(previous) ? (push(previous, item), previous) : [previous, item];
      defineProperty(object, key, { __proto__: null, value: next, writable: true, enumerable: true, configurable: true });
    });
    if (name === "URLSearchParams" || ownKeysOf(object).length > 0) defineProperty(object, toStringTag, { __proto__: null, value: name });
    return object;
  }

  function headersToObject(headers) {
    if (typeof headers.toJSON === "function") return headers.toJSON();
    const object = {};
    const set = (key, value) =>
      defineProperty(object, key, { __proto__: null, value, writable: true, enumerable: true, configurable: true });
    const cookies = headers.getSetCookie?.();
    if (cookies !== undefined && cookies.length > 0) set("set-cookie", cookies);
    headers.forEach((value, key) => {
      if (key !== "set-cookie" || cookies === undefined) set(key, value);
    });
    return object;
  }

  function bodyInfo(value) {
    const info = host.bodyInfo?.(value);
    if (info) return info;
    // Shape of the Request/Response classes in tool_app_host.js.
    const path = getOwn(value, "__homeFilePath")?.value;
    if (typeof path === "string") return { blob: { [bodyFile]: { path }, type: value.headers.get("content-type") } };
    const bytes = getOwn(value, "_bodyBytes")?.value;
    const stream = getOwn(value, "_bodyStream")?.value;
    if (bytes === undefined && stream === undefined) return {};
    if (value.bodyUsed) return { size: 0 };
    if (stream) return { size: 0, stream };
    if (!bytes) return { size: 0 };
    return { size: types.isTypedArray(bytes) ? typedArrayLength(bytes) : undefined };
  }

  // ── error helpers ────────────────────────────────────────────────────────

  // `errors` of an AggregateError as a list, or undefined if there are none.
  function aggregatedErrors(error) {
    if (!types.isNativeError(error) || !hasOwn(error, "errors")) return undefined;
    let isAggregate = false;
    for (let proto = getProto(error); proto !== null; proto = getProto(proto)) {
      if (proto === aggregateErrorPrototype) {
        isAggregate = true;
        break;
      }
    }
    if (!isAggregate) return undefined;
    const errors = getOwn(error, "errors").value;
    const list = [];
    if (isArray(errors)) for (let i = 0; i < errors.length; i++) push(list, errors[i]);
    else if (isObject(errors) && typeof errors[symbolIterator] === "function") for (const item of errors) push(list, item);
    return list.length === 0 ? undefined : list;
  }
  const aggregateErrorPrototype = globalThis.AggregateError?.prototype;

  const safeString = value => {
    try {
      return typeof value === "symbol" ? "" : `${value}`;
    } catch {
      return "";
    }
  };

  function describeError(value, isError) {
    if (isError) {
      const message = value.message;
      const name = lookup(value, "name");
      return {
        name: name === undefined ? "Error" : name.value === undefined ? (name.get === undefined ? "" : "Error") : safeString(name.value),
        message: safeString(message),
      };
    }
    if (typeof value === "symbol") return { name: "", message: descriptionOf(value) };
    if (!isObject(value)) return { name: "", message: `${value}` };
    if (types.isProxy(value) || typeof value === "function") return { name: "", message: "" };
    const name = lookupValue(value, "name");
    const message = lookupValue(value, "message");
    return { name: typeof name === "string" ? name : "", message: typeof message === "string" ? message : "" };
  }

  function parseLocation(text) {
    // `url`, `url:line` or `url:line:column`. Every frame of every printed error
    // comes through here, so this scans back over the digits by hand.
    const last = numberStart(text, text.length);
    if (last < 0) return { url: text, line: 1, column: 1 };
    const number = +slice(text, last);
    const before = numberStart(text, last - 1);
    if (before < 0) return { url: slice(text, 0, last - 1), line: number, column: 1 };
    return { url: slice(text, 0, before - 1), line: +slice(text, before, last - 1), column: number };
  }

  // Without newlines at either end, then without trailing tabs and spaces.
  function trimSourceLine(line) {
    let start = 0;
    let end = line.length;
    while (start < end && charCodeAt(line, start) === 10) start++;
    while (end > start && charCodeAt(line, end - 1) === 10) end--;
    while (end > start && (charCodeAt(line, end - 1) === 9 || charCodeAt(line, end - 1) === 32)) end--;
    return slice(line, start, end);
  }

  // Where the digits of a `:digits` suffix of text[0, end) start, or -1.
  function numberStart(text, end) {
    let i = end;
    while (i > 0) {
      const code = charCodeAt(text, i - 1);
      if (code < 48 || code > 57) break;
      i--;
    }
    return i < end && i > 0 && charCodeAt(text, i - 1) === 58 ? i : -1;
  }

  // Reads `error.stack`. A string that no longer starts with the message was
  // assigned by user code: Bun's V8StackTraceIterator then drops "async" and
  // "<anonymous>" and stops at the first frame without parentheses. Otherwise
  // the string stands in for the captured frames, which Bun prints in full.
  function parseStack(stack, message) {
    const frames = [];
    const first = indexOf(stack, "\n    at ");
    const header = first < 0 ? stack : slice(stack, 0, first);
    const isCaptured = message === "" ? endsWith(header, "Error") : endsWith(header, message);
    let offset = indexOf(stack, "\n    at ");
    while (offset >= 0 && frames.length < 32) {
      const start = offset + 8;
      let end = indexOf(stack, "\n", start);
      if (end < 0) end = stack.length;
      const line = slice(stack, start, end);
      offset = indexOf(stack, "\n    at ", end);
      const open = lastIndexOf(line, "(");
      const close = lastIndexOf(line, ")");
      if (open < 0 || close < open) {
        if (line === "unknown") push(frames, { name: "", url: line, line: 1, column: 1 });
        else if (!isCaptured) break;
        else if (numberStart(line, line.length) >= 0) push(frames, { name: "", ...parseLocation(line) });
        continue;
      }
      const frame = parseLocation(slice(line, open + 1, close));
      let name = slice(line, 0, max(open - 1, 0));
      if (isCaptured) {
        frame.type = "function";
        if (frame.url === "native") frame.url = "";
      }
      if (startsWith(name, "async ")) {
        frame.isAsync = true;
        name = slice(name, 6);
      }
      if (startsWith(name, "new ")) {
        frame.type = "constructor";
        name = slice(name, 4);
      }
      if (name === "global code" || name === "<global>") {
        frame.type = "global";
        name = "";
      }
      frame.name = name === "<anonymous>" ? "" : name;
      push(frames, frame);
    }
    return frames;
  }

  function errorFrames(error) {
    let frames = host.errorFrames?.(error);
    if (!frames) {
      let stack;
      try {
        stack = error.stack;
      } catch {}
      if (typeof stack !== "string") return [];
      let message;
      try {
        message = safeString(error.message);
      } catch {
        message = "";
      }
      frames = parseStack(stack, message);
    }
    const visible = [];
    for (let i = 0; i < frames.length; i++) {
      const frame = host.mapFrame ? host.mapFrame(frames[i]) : frames[i];
      if (!frame || startsWith(frame.url, "home:") || startsWith(frame.url, "bun:wrap") || startsWith(frame.url, "[unknown]")) continue;
      push(visible, frame);
    }
    return visible;
  }

  function formatFrame(frame, c, colors) {
    let name = frame.name;
    if (frame.type === "constructor") name = `new ${name}`;
    else if (frame.type === "global") name = "";
    else if (frame.type === "function") {
      const text = `${frame.isAsync ? "async " : ""}${name || "<anonymous>"}`;
      name = name === "" ? `${c.r}${c.d}${text}${c.r}` : `${c.r}${c.b}${c.i}${text}${c.r}`;
    }
    const { url } = frame;
    let location = `${c.r}${c.cyan}`;
    const root = colors ? host.cwd?.() : undefined;
    if (typeof root === "string" && root.length > 1 && startsWith(url, `${root}/`)) {
      location += `${c.d}${root}/${c.r}${c.cyan}${slice(url, root.length + 1)}`;
    } else location += url;
    location += `${url === "" ? "" : `${c.r}${c.d}:`}${c.r}${c.yellow}${frame.line}${c.r}${c.d}:${c.yellow}${frame.column}${c.r}`;
    if (name === "") return `${c.r}      ${c.d}at ${c.r}${location}\n`;
    return `${c.r}      ${c.d}at ${c.r}${name}${c.d} (${c.r}${location}${c.d})${c.r}\n`;
  }

  // ── QuickAndDirtyJavaScriptSyntaxHighlighter (src/bun_core/fmt.zig) ──────

  let keywordColors;
  function keywordColor(word) {
    if (keywordColors === undefined) {
      keywordColors = new Map();
      const add = (color, words) => {
        for (let i = 0; i < words.length; i++) mapSet(keywordColors, words[i], color);
      };
      add(COLORS.magenta, [
        "async",
        "await",
        "case",
        "catch",
        "class",
        "const",
        "continue",
        "debugger",
        "default",
        "do",
        "else",
        "break",
        "export",
        "extends",
        "finally",
        "for",
        "function",
        "if",
        "import",
        "in",
        "instanceof",
        "let",
        "new",
        "package",
        "return",
        "static",
        "super",
        "switch",
        "throw",
        "try",
        "typeof",
        "var",
        "void",
        "while",
        "with",
        "yield",
      ]);
      add(COLORS.blue, [
        "abstract",
        "as",
        "enum",
        "implements",
        "interface",
        "private",
        "protected",
        "public",
        "type",
        "string",
        "number",
        "boolean",
        "symbol",
        "any",
        "object",
        "unknown",
        "never",
        "namespace",
        "declare",
        "readonly",
      ]);
      add(COLORS.yellow, ["undefined", "false", "null", "this", "true"]);
      add(COLORS.red, ["delete"]);
    }
    return mapGet(keywordColors, word);
  }

  function highlight(text) {
    if (text === "" || text.length > 2048 || test(/[^\x00-\x7f]/, text)) return text;
    return highlightTokens(text);
  }

  function highlightTokens(text) {
    const { r, b, d, i: italic, blue, cyan, green, magenta, yellow } = COLORS;
    let out = "";
    let previous;
    while (text !== "") {
      let match = regexpExec(/^[A-Za-z_$][\w$]*/, text);
      if (match !== null) {
        const word = match[0];
        text = slice(text, word.length);
        const color = keywordColor(word);
        if (color !== undefined) {
          if (word !== "as") previous = word;
          out += `${r}${color}${word}${r}`;
          continue;
        }
        if (previous === "new") {
          previous = undefined;
          if (text[0] === "(") {
            out += `${r}${b}${word}${r}`;
            continue;
          }
        } else if (test(/^(?:abstract|namespace|declare|type|interface)$/, previous ?? "")) {
          previous = undefined;
          out += `${r}${b}${blue}${word}${r}`;
          continue;
        } else if (previous === "import" && word === "from") {
          previous = undefined;
          out += `${r}${magenta}${word}${r}`;
          continue;
        }
        out += word;
        continue;
      }
      const char = text[0];
      if (test(/^\d/, char)) {
        previous = undefined;
        match = regexpExec(/^(?:0x[\da-fA-F]*|\d[\d.eExXbBoO]*)/, text);
        out += `${r}${yellow}${match[0]}${r}`;
        text = slice(text, match[0].length);
      } else if (char === '"' || char === "'" || char === "`") {
        previous = undefined;
        let i = 1;
        let isClosed = false;
        while (i < text.length && text[i] !== char) {
          if (char === "`" && text[i] === "$" && text[i + 1] === "{") {
            const start = i;
            i += 2;
            while (i < text.length && text[i] !== "}") i += text[i] === "\\" && i + 1 < text.length ? 2 : 1;
            out += `${r}${green}${slice(text, 0, start)}${r}\${${highlightTokens(slice(text, start + 2, i))}`;
            if (text[i] === "}") {
              out += "}";
              i++;
            }
            text = slice(text, i);
            i = 0;
            if (text[0] === char) {
              out += `${r}${green}\`${r}`;
              text = slice(text, 1);
              isClosed = true;
              break;
            }
            continue;
          }
          i += text[i] === "\\" && i + 1 < text.length ? 2 : 1;
        }
        if (isClosed) continue;
        if (i < text.length) i++;
        out += `${r}${green}${slice(text, 0, i)}${r}`;
        text = slice(text, i);
      } else if (char === "/") {
        previous = undefined;
        match = regexpExec(/^\/\/[^\n]*/, text) ?? regexpExec(/^\/\*[^]*?\*\/(?=[^])/, text);
        if (match === null) {
          out += "/";
          text = slice(text, 1);
        } else {
          out += `${r}${d}${match[0]}${r}`;
          text = slice(text, match[0].length);
          if (match[0][1] === "/" && text[0] === "\n") text = slice(text, 1);
        }
      } else if (char === "{" || char === "}") {
        if (previous !== "import") previous = undefined;
        out += char;
        text = slice(text, 1);
      } else if (char === "[" || char === "]") {
        previous = undefined;
        out += char;
        text = slice(text, 1);
      } else if (char === ";") {
        previous = undefined;
        out += `${r}${d};${r}`;
        text = slice(text, 1);
      } else if (char === ".") {
        previous = undefined;
        match = regexpExec(/^\.[#A-Za-z_$][\w$]*(?=\()/, text);
        const token = match === null ? "." : match[0];
        out += match === null ? "." : `${r}${italic}${b}${token}${r}`;
        text = slice(text, token.length);
      } else if (char === "<") {
        previous = undefined;
        match = regexpExec(/^<[\w$]+(?=[^\w$])[^<>]*>/, text);
        const token = match === null ? "<" : match[0];
        out += match === null ? `${r}<${r}` : `${r}${cyan}${token}${r}`;
        text = slice(text, token.length);
      } else {
        out += char;
        text = slice(text, 1);
      }
    }
    return out;
  }

  // ── options ──────────────────────────────────────────────────────────────

  function stylizeNoColor(text) {
    return text;
  }
  function stylizeWithColor(text, styleType) {
    const style = host.inspect?.styles?.[styleType];
    if (style === undefined) return text;
    if (typeof style === "function") return style(text);
    const color = host.inspect.colors[style];
    return color === undefined ? text : `\x1b[${color[0]}m${text}\x1b[${color[1]}m`;
  }

  function readDepth(value, options) {
    if (typeof value !== "number") return;
    if (value === Infinity || value === -Infinity) options.maxDepth = 65535;
    else if (!isInteger(value) || value !== (value | 0)) throw new TypeError(`expected depth to be an integer, got ${value}`);
    else if (value < 0) throw new TypeError(`expected depth to be greater than or equal to 0, got ${value}`);
    else options.maxDepth = min(value, 65535);
  }

  function readOptions(options, first, second) {
    if (isObject(first)) {
      const depth = first.depth;
      if (depth) readDepth(depth, options);
      else if (depth === 0) options.maxDepth = 0;
      else if (isNaN(depth)) readDepth(depth, options);
      const { colors, sorted, compact } = first;
      if (colors !== undefined) options.colors = !!colors;
      if (sorted !== undefined) options.ordered = !!sorted;
      if (compact !== undefined) options.singleLine = !!compact;
    } else {
      readDepth(first, options);
      if (second !== undefined && second !== null) options.colors = !!second;
    }
    return options;
  }

  function newFormatter(options) {
    const formatter = new Formatter();
    formatter.maxDepth = options.maxDepth;
    formatter.ordered = options.ordered;
    formatter.singleLine = options.singleLine;
    formatter.quoteStrings = options.quoteStrings;
    formatter.level = options.level;
    formatter.indent = options.indent;
    formatter.setColors(options.colors);
    return formatter;
  }

  const defaults = () => ({
    __proto__: null,
    colors: false,
    maxDepth: 8,
    quoteStrings: true,
    ordered: false,
    singleLine: false,
    indent: 0,
    level: LEVEL_FULL,
  });

  // format2(). `formatter.out` keeps what was printed if a value throws.
  function formatValues(formatter, values, redStrings) {
    formatter.writeIndent();
    const { c } = formatter;
    if (values.length === 1) {
      const tag = tagOf(values[0], false, false);
      const isRed = redStrings && (tag === T_STRING || tag === T_REGEXP);
      if (isRed) formatter.out += `${c.r}${c.red}`;
      formatter.print(tag, values[0]);
      if (isRed) formatter.out += c.r;
      return;
    }
    formatter.rest = values;
    formatter.restIndex = 0;
    if (redStrings) formatter.out += `${c.r}${c.red}`;
    while (formatter.restIndex < values.length) {
      if (formatter.restIndex > 0) formatter.out += " ";
      const value = values[formatter.restIndex++];
      const tag = tagOf(value, false, false);
      formatter.print(tag === T_STRING && formatter.restIndex < values.length ? T_FORMATTED : tag, value);
    }
    if (redStrings) formatter.out += c.r;
  }

  function inspect(value, options, colors) {
    if (arguments.length === 0) return "";
    const parsed = defaults();
    if (arguments.length > 1) readOptions(parsed, options, colors);
    const formatter = newFormatter(parsed);
    formatValues(formatter, [value], false);
    return formatter.out;
  }

  // Formats like console.log, without the trailing newline.
  function format(options, values) {
    const formatter = newFormatter({ ...defaults(), quoteStrings: false, maxDepth: 2, level: LEVEL_NORMAL, ...options });
    if (values.length > 0) formatValues(formatter, values, false);
    return formatter.out;
  }

  // ── tables ───────────────────────────────────────────────────────────────

  const hasCell = (row, name) => hasOwn(row, name) && !(isIndexKey(name) && hasIndexArtifacts(row));

  class TablePrinter {
    constructor(data, properties, options) {
      this.data = data;
      this.properties = properties;
      this.options = options;
      this.isMap = types.isMap(data);
      this.valuesWidth = undefined;
      this.valuesIndex = -1;
      this.columns = [{ name: " ", width: 1 }];
    }

    cell(value, colors) {
      const formatter = newFormatter(this.options);
      formatter.depth = this.options.depth;
      formatter.setColors(colors);
      const tag = tagOf(value, false, false);
      formatter.quoteStrings = tag !== T_STRING && tag !== T_REGEXP;
      formatter.print(tag, value);
      return formatter.out;
    }

    widthOf(value) {
      return stringWidth(this.cell(value, false));
    }

    collectRows() {
      const { data } = this;
      const rows = [];
      const callback = (key, row) => push(rows, { key, row });
      if (typeof data[symbolIterator] === "function") {
        let index = 0;
        if (this.isMap) mapForEach(data, (value, key) => callback(`${index++}`, [key, value]));
        else if (isArray(data)) for (; index < data.length; index++) callback(`${index}`, data[index]);
        else for (const row of data) callback(`${index++}`, row);
        return rows;
      }
      const fields = enumerableProperties(data, false);
      for (let i = 0; i < fields.length; i++) callback(fields[i].name, fields[i].value);
      return rows;
    }

    measure(key, row) {
      const { columns } = this;
      columns[0].width = max(columns[0].width, stringWidth(key));
      if (this.isMap) {
        columns[1].width = max(columns[1].width, this.widthOf(row[0]));
        this.valuesWidth = max(this.valuesWidth ?? 0, this.widthOf(row[1]));
      } else if (isObject(row)) {
        if (this.properties !== undefined) {
          for (let i = 1; i < columns.length; i++) {
            if (hasCell(row, columns[i].name)) columns[i].width = max(columns[i].width, this.widthOf(row[columns[i].name]));
          }
          return;
        }
        const fields = enumerableProperties(row, false);
        for (let i = 0; i < fields.length; i++) {
          const { name, key: field, value } = fields[i];
          if (typeof field === "symbol") continue;
          let column;
          for (let j = 1; j < columns.length && column === undefined; j++) if (columns[j].name === name) column = columns[j];
          if (column === undefined) push(columns, (column = { name, width: 1 }));
          column.width = max(column.width, this.widthOf(value));
        }
      } else if (this.properties === undefined) {
        this.valuesWidth = max(this.valuesWidth ?? 1, this.widthOf(row));
      }
    }

    printRow(key, row, colors) {
      const { columns } = this;
      let out = `│${repeat(" ", max(columns[0].width - stringWidth(key), 0) + 1)}${key} `;
      for (let i = 1; i < columns.length; i++) {
        const { name, width } = columns[i];
        out += "│";
        let has = false;
        let value;
        if (this.isMap) {
          has = i === 1 || i === this.valuesIndex;
          value = row[i === 1 ? 0 : 1];
        } else if (i === this.valuesIndex) {
          has = !isObject(row);
          value = row;
        } else if (isObject(row) && hasCell(row, name)) {
          has = true;
          value = row[name];
        }
        if (has) out += ` ${this.cell(value, colors)}${repeat(" ", max(width - this.widthOf(value), 0) + 1)}`;
        else out += repeat(" ", width + 2);
      }
      return `${out}│\n`;
    }

    border(left, middle, right) {
      const { columns } = this;
      let out = left;
      for (let i = 0; i < columns.length; i++) out += (i === 0 ? "" : middle) + repeat("─", columns[i].width + 2);
      return `${out}${right}\n`;
    }

    print(colors) {
      const { columns, properties } = this;
      if (this.isMap) push(columns, { name: "Key", width: 1 });
      if (properties !== undefined) for (let i = 0; i < properties.length; i++) push(columns, { name: `${properties[i]}`, width: 1 });
      const rows = this.collectRows();
      for (let i = 0; i < rows.length; i++) this.measure(rows[i].key, rows[i].row);
      if (this.valuesWidth !== undefined) {
        this.valuesIndex = columns.length;
        push(columns, { name: "Values", width: this.valuesWidth });
      }
      const c = colors ? COLORS : NO_COLORS;
      let header = "";
      for (let i = 0; i < columns.length; i++) {
        const column = columns[i];
        const width = stringWidth(column.name);
        column.width = max(column.width, width);
        header += `│ ${c.r}${c.b}${column.name}${c.r}${repeat(" ", column.width - width + 1)}`;
      }
      let out = `${this.border("┌", "┬", "┐")}${header}│\n${this.border("├", "┼", "┤")}`;
      for (let i = 0; i < rows.length; i++) out += this.printRow(rows[i].key, rows[i].row, colors);
      return out + this.border("└", "┴", "┘");
    }
  }

  function printTable(data, properties, options) {
    return new TablePrinter(data, properties, options).print(options.colors);
  }

  function inspectTable(data, properties, options) {
    if (!isObject(data)) return "";
    if (!isArray(properties)) {
      options = properties;
      properties = undefined;
    }
    const parsed = { ...defaults(), maxDepth: 5, singleLine: true };
    if (isObject(options)) readOptions(parsed, options);
    // Bun assigns the `depth` option to the starting depth, not the limit.
    return printTable(data, properties, { ...parsed, depth: parsed.maxDepth, maxDepth: 5 });
  }

  // ── console ──────────────────────────────────────────────────────────────

  // Installs the console methods on `target` (a new object by default).
  function createConsole(target) {
    const counts = new Map();
    const timers = new Map();
    const active = [];
    let indent = 0;

    const colorsFor = fd => !!host.enableColors?.(fd);
    const maxDepth = () => host.consoleDepth ?? 2;
    const now = () => (host.now ? host.now() : globalThis.performance.now());

    function print(fd, level, values, overrides) {
      const colors = colorsFor(fd);
      const formatter = newFormatter({ ...defaults(), quoteStrings: false, colors, maxDepth: maxDepth(), indent, level, ...overrides });
      let isDone = false;
      // Bun writes as it goes, so what precedes a throwing value, or one that
      // logs while it is being formatted, comes out first.
      for (let i = 0; i < active.length; i++) {
        if (active[i].fd !== fd || active[i].formatter.out === "") continue;
        host.write(fd, active[i].formatter.out);
        active[i].formatter.out = "";
      }
      push(active, { fd, formatter });
      try {
        formatValues(formatter, values, level === LEVEL_FULL && formatter.colors);
        isDone = true;
      } finally {
        active.length--;
        if (!isDone) host.write(fd, formatter.out);
      }
      host.write(fd, `${formatter.out}\n`);
    }
    const label = args => (args.length === 0 || args[0] === undefined ? "default" : `${args[0]}`);

    function elapsed(since) {
      const ms = floor((now() - since) * 1000) / 1000;
      const c = colorsFor(2) ? COLORS : NO_COLORS;
      return `${c.r}${c.d}[${c.b}${round(ms) <= 1500 ? `${numberToFixed(ms, 2)}ms` : `${numberToFixed(ms / 1000, 2)}s`}${c.r}${c.d}]${c.r}`;
    }

    const methods = {
      debug(...args) {
        if (args.length === 0) host.write(1, "\n");
        else print(1, LEVEL_NORMAL, args);
      },
      error(...args) {
        if (args.length === 0) host.write(1, "\n");
        else print(2, LEVEL_FULL, args);
      },
      log(...args) {
        if (args.length === 0) host.write(1, "\n");
        else print(1, LEVEL_NORMAL, args);
      },
      info(...args) {
        if (args.length === 0) host.write(1, "\n");
        else print(1, LEVEL_NORMAL, args);
      },
      warn(...args) {
        if (args.length === 0) host.write(1, "\n");
        else print(2, LEVEL_WARN, args);
      },
      clear() {
        const reset = "\x1b[2J\x1b[3J\x1b[H";
        if (colorsFor(2)) host.write(2, reset);
        else if (colorsFor(1)) host.write(1, reset);
      },
      dir(...args) {
        if (args.length === 0) return;
        const overrides = {};
        if (args.length > 1 && isObject(args[1])) {
          const { depth, colors } = args[1];
          if (typeof depth === "number" || typeof depth === "bigint") {
            // A saturating conversion to i32, then the low 16 bits.
            overrides.maxDepth = min(max(trunc(Number(depth)) || 0, 0), 0x7fffffff) & 0xffff;
          } else if (depth === null) overrides.maxDepth = 65535;
          if (typeof colors === "boolean") overrides.colors = colors;
        }
        print(1, LEVEL_NORMAL, [args[0]], overrides);
      },
      dirxml(...args) {
        if (args.length > 0) print(1, LEVEL_NORMAL, args);
      },
      table(...args) {
        if (args.length === 0) return;
        const properties = args[1];
        if (properties !== undefined && !isArray(properties)) {
          throw new TypeError('The "properties" argument must be an instance of Array.');
        }
        if (!isObject(args[0])) return print(1, LEVEL_NORMAL, args);
        const colors = colorsFor(1);
        host.write(1, printTable(args[0], properties, { ...defaults(), colors, singleLine: true, maxDepth: 5, depth: 0, indent }));
      },
      trace(...args) {
        if (args.length > 0) print(1, LEVEL_NORMAL, args);
        const error = new Error("trace output");
        if (typeof Error.captureStackTrace === "function") Error.captureStackTrace(error, methods.trace);
        const c = colorsFor(2) ? COLORS : NO_COLORS;
        const frames = errorFrames(error);
        let out = "";
        for (let i = 0; i < frames.length; i++) out += formatFrame(frames[i], c, c === COLORS);
        host.write(1, out);
      },
      assert(...args) {
        if (args[0]) return;
        if (args.length < 2) {
          const c = colorsFor(2) ? COLORS : NO_COLORS;
          host.write(2, `${c.r}${c.red}Assertion failed${c.r}\n`);
          return;
        }
        const values = [];
        for (let i = 1; i < args.length; i++) push(values, args[i]);
        print(2, LEVEL_FULL, values);
      },
      count(...args) {
        const name = label(args);
        const count = (mapGet(counts, name) ?? 0) + 1;
        mapSet(counts, name, count);
        const c = colorsFor(1) ? COLORS : NO_COLORS;
        host.write(1, `${c.r}${name}${c.d}: ${c.r}${c.yellow}${count}${c.r}\n`);
      },
      countReset(...args) {
        mapSet(counts, label(args), 0);
      },
      profile() {},
      profileEnd() {},
      time(...args) {
        const name = label(args);
        if (mapGet(timers, name) === undefined) mapSet(timers, name, now());
      },
      timeLog(...args) {
        const name = label(args);
        const since = mapGet(timers, name);
        if (since === undefined) return;
        let out = elapsed(since) + (name === "" ? "" : ` ${name}`);
        const formatter = newFormatter({ ...defaults(), quoteStrings: false, colors: colorsFor(2), maxDepth: maxDepth() });
        for (let i = 1; i < args.length; i++) {
          formatter.out += " ";
          formatter.print(tagOf(args[i], false, false), args[i]);
        }
        out += formatter.out;
        host.write(2, `${out}\n`);
      },
      timeEnd(...args) {
        const name = label(args);
        const since = mapGet(timers, name);
        if (since === undefined) return;
        const text = elapsed(since);
        mapSet(timers, name, undefined);
        host.write(2, `${text}${name === "" ? "" : ` ${name}`}\n`);
      },
      timeStamp() {},
      takeHeapSnapshot() {
        if (host.heapSnapshot) print(1, LEVEL_NORMAL, [host.heapSnapshot()]);
      },
      group(...args) {
        if (args.length > 0) print(1, LEVEL_NORMAL, args);
        indent = min(indent + 1, 65535);
      },
      // Bun prints a bare groupCollapsed() and does not indent after it.
      groupCollapsed(...args) {
        if (args.length > 0) print(1, LEVEL_NORMAL, args);
        else host.write(1, "undefined\n");
      },
      groupEnd() {
        indent = max(indent - 1, 0);
      },
      record() {},
      recordEnd() {},
      screenshot() {},
    };

    const result = target ?? {};
    for (const name in methods) {
      defineProperty(result, name, { __proto__: null, value: methods[name], writable: true, enumerable: true, configurable: true });
    }
    if (!hasOwn(result, "write")) {
      const write = (first, ...more) => {
        const values = [first, ...more];
        let written = 0;
        for (let i = 0; i < values.length; i++) {
          const value = values[i];
          if (types.isArrayBufferView(value) || types.isAnyArrayBuffer(value)) {
            host.write(1, value);
            written += value.byteLength;
          } else {
            const text = `${value}`;
            host.write(1, text);
            written += utf8Length(text);
          }
        }
        return written;
      };
      defineProperty(write, "name", { __proto__: null, value: "", configurable: true });
      defineProperty(result, "write", { __proto__: null, value: write, writable: true, enumerable: true, configurable: true });
    }
    if (!hasOwn(result, toStringTag)) {
      defineProperty(result, toStringTag, { __proto__: null, value: "console", configurable: true });
    }
    return result;
  }

  return { inspect, inspectTable, format, createConsole, customInspectors, installCustomInspectors };
})
