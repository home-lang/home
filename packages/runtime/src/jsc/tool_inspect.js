// Builds node:util/types, util.inspect/format, Bun.inspect and `console` from
// the engine's native inspection hooks and the two formatter ports
// (tool_inspect_node.js, tool_inspect_bun.js).
globalThis.__home_tool_inspect_factory = function(createNodePort, createBunPort) {
  'use strict';
  // Only the zig-js engine has these hooks. Without them the host's bootstrap
  // console stays, and inspecting a value reports what is missing.
  let available = true;
  const take = (name) => {
    const native = globalThis[name];
    delete globalThis[name];
    if (typeof native === 'function') return native;
    available = false;
    return () => {
      const error = new Error(`Inspecting values requires the native ${name} hook`);
      error.code = 'ERR_HOME_UNSUPPORTED';
      throw error;
    };
  };
  const brandOf = take('__home_tool_value_brand');
  const hasBrands = available;
  const promiseDetails = take('__home_tool_promise_state');
  const proxyDetails = take('__home_tool_proxy_details');
  const previewIterator = take('__home_tool_iterator_preview');
  const writeOutput = take('__home_tool_console_write');
  const streamDisturbed = take('__home_tool_stream_disturbed');
  const weakSize = take('__home_tool_weak_size');

  // ZJSValueBrand in zig-js/Extensions.h.
  const PROXY = 1, PROMISE = 2, DATE = 3, REGEXP = 4, ERROR = 5, MAP = 6, SET = 7, WEAK_MAP = 8, WEAK_SET = 9,
    MAP_ITERATOR = 10, SET_ITERATOR = 11, ARRAY_BUFFER = 12, SHARED_ARRAY_BUFFER = 13, DATA_VIEW = 14,
    BOOLEAN_OBJECT = 27, NUMBER_OBJECT = 28, STRING_OBJECT = 29, SYMBOL_OBJECT = 30, BIGINT_OBJECT = 31,
    GENERATOR = 32, ARGUMENTS = 33, MODULE_NAMESPACE = 34,
    ASYNC_FUNCTION = 35, GENERATOR_FUNCTION = 36, ASYNC_GENERATOR_FUNCTION = 37;
  const typedArrays = ['Int8Array', 'Uint8Array', 'Uint8ClampedArray', 'Int16Array', 'Uint16Array', 'Int32Array', 'Uint32Array',
    'Float16Array', 'Float32Array', 'Float64Array', 'BigInt64Array', 'BigUint64Array'];
  const FIRST_TYPED_ARRAY = 15, LAST_TYPED_ARRAY = FIRST_TYPED_ARRAY + typedArrays.length - 1;
  const isPrototypeOf = Function.prototype.call.bind(Object.prototype.isPrototypeOf);
  // Home implements CryptoKey, KeyObject, EventTarget and DOMException in JavaScript, where
  // no engine brand exists: a prototype, or a key's own shape, identifies them.
  const isInstance = (value, constructor) => typeof value === 'object' && value !== null &&
    typeof constructor === 'function' && isPrototypeOf(constructor.prototype, value);

  // Other engines still tell buffers apart, through a getter that rejects anything else.
  const lengthOf = (constructor) => Function.prototype.call.bind(Object.getOwnPropertyDescriptor(constructor.prototype, 'byteLength').get);
  const bufferLength = lengthOf(ArrayBuffer);
  const sharedLength = typeof SharedArrayBuffer === 'function' ? lengthOf(SharedArrayBuffer) : null;
  const accepts = (length, value) => {
    try { length(value); return true; } catch { return false; }
  };
  const isArrayBuffer = hasBrands ? (value) => brandOf(value) === ARRAY_BUFFER : (value) => accepts(bufferLength, value);
  const isSharedArrayBuffer = hasBrands ? (value) => brandOf(value) === SHARED_ARRAY_BUFFER : (value) => sharedLength !== null && accepts(sharedLength, value);

  const types = {
    isExternal() { return false; },
    isDate(value) { return brandOf(value) === DATE; },
    isArgumentsObject(value) { return brandOf(value) === ARGUMENTS; },
    isBigIntObject(value) { return brandOf(value) === BIGINT_OBJECT; },
    isBooleanObject(value) { return brandOf(value) === BOOLEAN_OBJECT; },
    isNumberObject(value) { return brandOf(value) === NUMBER_OBJECT; },
    isStringObject(value) { return brandOf(value) === STRING_OBJECT; },
    isSymbolObject(value) { return brandOf(value) === SYMBOL_OBJECT; },
    isBoxedPrimitive(value) { const brand = brandOf(value); return brand >= BOOLEAN_OBJECT && brand <= BIGINT_OBJECT; },
    isNativeError(value) { return brandOf(value) === ERROR && !isInstance(value, globalThis.DOMException); },
    isRegExp(value) { return brandOf(value) === REGEXP; },
    isAsyncFunction(value) { const brand = brandOf(value); return brand === ASYNC_FUNCTION || brand === ASYNC_GENERATOR_FUNCTION; },
    isGeneratorFunction(value) { const brand = brandOf(value); return brand === GENERATOR_FUNCTION || brand === ASYNC_GENERATOR_FUNCTION; },
    isGeneratorObject(value) { return brandOf(value) === GENERATOR; },
    isPromise(value) { return brandOf(value) === PROMISE; },
    isMap(value) { return brandOf(value) === MAP; },
    isSet(value) { return brandOf(value) === SET; },
    isMapIterator(value) { return brandOf(value) === MAP_ITERATOR; },
    isSetIterator(value) { return brandOf(value) === SET_ITERATOR; },
    isWeakMap(value) { return brandOf(value) === WEAK_MAP; },
    isWeakSet(value) { return brandOf(value) === WEAK_SET; },
    isArrayBuffer(value) { return isArrayBuffer(value); },
    isDataView(value) { return brandOf(value) === DATA_VIEW; },
    isSharedArrayBuffer(value) { return isSharedArrayBuffer(value); },
    isProxy(value) { return brandOf(value) === PROXY; },
    isModuleNamespaceObject(value) { return brandOf(value) === MODULE_NAMESPACE; },
    isAnyArrayBuffer(value) { return isArrayBuffer(value) || isSharedArrayBuffer(value); },
    isCryptoKey(value) { return isInstance(value, globalThis.CryptoKey); },
    isEventTarget(value) { return isInstance(value, globalThis.EventTarget); },
    isKeyObject(value) { return typeof value === 'object' && value !== null && typeof value.asymmetricKeyType !== 'undefined'; },
    isArrayBufferView(value) { const brand = brandOf(value); return brand >= DATA_VIEW && brand <= LAST_TYPED_ARRAY; },
    isTypedArray(value) { const brand = brandOf(value); return brand >= FIRST_TYPED_ARRAY && brand <= LAST_TYPED_ARRAY; },
  };
  typedArrays.forEach((name, index) => {
    const method = `is${name}`;
    types[method] = { [method](value) { return brandOf(value) === FIRST_TYPED_ARRAY + index; } }[method];
  });

  // Bun's Output.Source.Stdio color decision: FORCE_COLOR, then NO_COLOR, then
  // whether the descriptor is a terminal.
  const colors = [];
  function enableColors(fd, isatty, env) {
    if (colors[fd] !== undefined) return colors[fd];
    const force = env.FORCE_COLOR;
    let enabled;
    if (force !== undefined && force !== '0' && force !== 'false') enabled = true;
    else if (env.NO_COLOR !== undefined && !['', '0', 'false'].includes(env.NO_COLOR)) enabled = false;
    else enabled = isatty(fd) === true;
    return colors[fd] = enabled;
  }

  /** Set once the parts they come from exist. */
  const hooks = { fileRef: undefined, matcher: undefined, waitForPromise: undefined, stopWaiting: undefined };
  return {
    types,
    available,
    hooks,
    /** Whether a web stream was ever read from or cancelled. */
    isDisturbed: stream => available && streamDisturbed(stream) === 1,
    create({ isatty, env, cwd, timerInfo, buffer, builtins }) {
      const shared = {
        types,
        isProxy: types.isProxy,
        proxyDetails(value) {
          const details = proxyDetails(value);
          return details === undefined || details[0] === null ? null : details;
        },
        promiseState(value) {
          const details = promiseDetails(value);
          return details === undefined ? undefined : { state: ['pending', 'fulfilled', 'rejected'][details[0]], result: details[1] };
        },
        iteratorPreview(value) {
          const preview = previewIterator(value);
          if (preview === undefined) return undefined;
          const [isKeyValue, flat] = preview;
          if (!isKeyValue) return { isKeyValue, entries: flat };
          const entries = [];
          for (let i = 0; i < flat.length; i += 2) entries.push([flat[i], flat[i + 1]]);
          return { isKeyValue, entries };
        },
        inspectMaxBytes: () => buffer.INSPECT_MAX_BYTES ?? 50,
        enableColors: (fd) => enableColors(fd, isatty, env),
        cwd,
      };
      const node = createNodePort({
        ...shared,
        builtinModules: () => Object.keys(builtins).filter((name) => !name.includes(':')),
      });
      const bun = createBunPort({
        ...shared,
        inspect: node.inspect,
        write: writeOutput,
        timerInfo,
        fileRef: value => hooks.fileRef && hooks.fileRef(value),
        matcherOf: value => hooks.matcher && hooks.matcher(value),
        // Modules run under an internal URL; name the file the user wrote.
        mapFrame(frame) {
          if (typeof frame.url !== 'string') return frame;
          let url = frame.url.replace(/\?home-emitted$/, '');
          if (url.startsWith('file://')) {
            try { url = decodeURIComponent(url.slice(7)); } catch { url = url.slice(7); }
          }
          return { ...frame, url };
        },
        sourceLines(url, line, count) {
          if (!url.startsWith('/') || line < 1) return undefined;
          let text;
          try { text = builtins.fs.readFileSync(url, 'utf8'); } catch { return undefined; }
          const lines = text.split('\n');
          return line > lines.length ? undefined : lines.slice(Math.max(line - count, 0), line);
        },
      });
      return {
        node,
        bun,
        promiseState: shared.promiseState,
        weakSize,
        enableColors: shared.enableColors,
      };
    },
  };
};
