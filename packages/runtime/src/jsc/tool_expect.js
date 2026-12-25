// `expect` for `home test`: its matchers, messages, asymmetric matchers and
// `expect.extend`. A port of Bun's test_runner/expect.zig, test_runner/expect/*.zig
// and of the comparisons in bindings.cpp (Bun__deepEquals, Bun__deepMatch).
//
// Bun runs the event loop until a promise settles. Matchers that need a promise
// return one here; one that nobody waits for is settled before its test ends.
globalThis.__home_tool_expect_factory = function(host) {
  'use strict';
  const { types, show } = host;
  const same = Object.is;
  const isObject = value => (typeof value === 'object' && value !== null) || typeof value === 'function';
  const hasOwn = Object.hasOwn;
  const typedArrayName = Function.prototype.call.bind(
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(Uint8Array.prototype), Symbol.toStringTag).get);
  const isText = value => typeof value === 'string' || types.isStringObject(value);
  const isRealArray = value => Array.isArray(value) && !types.isProxy(value);
  const isInteger = value => Number.isInteger(value) && !same(value, -0);
  const isInstance = (value, constructor) => typeof constructor === 'function' && value instanceof constructor;

  // ---- Messages ----
  const codes = { r: '\x1b[0m', d: '\x1b[2m', b: '\x1b[1m', red: '\x1b[31m', green: '\x1b[32m' };
  /** Bun's markup for colors. Applies to the text of a message, never to the values in it. */
  function pretty(text) {
    const colors = host.colors();
    return text.replace(/<(r|d|b|red|green)>/g, (_match, name) => colors ? codes[name] : '');
  }
  const text = (strings, ...values) => {
    let out = pretty(strings[0]);
    for (let i = 0; i < values.length; i++) out += values[i] + pretty(strings[i + 1]);
    return out;
  };
  const green = value => text`<green>${show(value)}<r>`;
  const red = value => text`<red>${show(value)}<r>`;
  const signature = (chain, name, params) => text`<d>expect(<r><red>received<r><d>).<r>${chain}${name}<d>(<r>${pretty(params)}<d>)<r>`;
  function invalidArguments(why) {
    const error = new TypeError(why);
    error.code = 'ERR_INVALID_ARG_TYPE';
    return error;
  }
  const EXPECTED = '<green>expected<r>';
  const SPREAD = '<green>...expected<r>';
  const HINT = '<green>properties<r><d>, <r>hint';

  // ---- Asymmetric matchers ----
  class Asymmetric {
    #kind;
    #value;
    #flags;
    #extra;
    constructor(kind, value, flags, extra) {
      this.#kind = kind;
      this.#value = value;
      this.#flags = flags;
      this.#extra = extra;
    }
    static is(value) { return isObject(value) && #kind in value; }
    static kind(matcher) { return matcher.#kind; }
    static value(matcher) { return matcher.#value; }

    static matches(matcher, actual) {
      const { not, promise } = matcher.#flags;
      if (promise !== '') {
        if (!types.isPromise(actual)) return not;
        const { value, isRejected } = settle(actual);
        if (isRejected !== (promise === 'rejects')) return not;
        actual = value;
      }
      const passed = matcher.#passes(actual);
      return passed === null ? false : matcher.#kind === 'custom' ? passed : passed !== not;
    }
    /** null: fails, negated or not. */
    #passes(actual) {
      const value = this.#value;
      switch (this.#kind) {
        case 'anything': return actual !== null && actual !== undefined;
        case 'any': return isAny(actual, value);
        case 'stringContaining': return typeof actual === 'string' && actual.includes(value);
        case 'stringMatching': return typeof actual === 'string' && (typeof value === 'string' ? actual.includes(value) : value.test(actual));
        case 'arrayContaining':
          return Array.isArray(actual) && !types.isProxy(actual) &&
            value.every(item => actual.some(other => equals(item, other, false)));
        case 'objectContaining': return isObject(actual) && deepMatch(actual, value, true);
        case 'closeTo': {
          if (typeof actual !== 'number') return null;
          if (Math.abs(actual) === Infinity && actual === value) return true;
          return Math.abs(value - actual) < 0.5 * 10 ** -(this.#extra | 0);
        }
        case 'custom': return runCustom(this.#extra, [actual, ...value], this.#flags, true);
      }
    }

    /** What a formatter prints: a label, and a value after it when there is one. */
    static shown(matcher) {
      const { not, promise } = matcher.#flags;
      const value = matcher.#value;
      const prefix = promise === '' ? '' : `promise ${promise === 'resolves' ? 'resolved' : 'rejected'} to `;
      switch (matcher.#kind) {
        case 'anything': return { label: `${prefix}${not ? 'NotAnything' : 'Anything'}` };
        case 'any': return { label: `${prefix}${not ? 'NotAny' : 'Any'}<${value.name}>` };
        case 'stringContaining': return { label: `${prefix}String${not ? 'Not' : ''}Containing`, value };
        case 'stringMatching': return { label: `${prefix}String${not ? 'Not' : ''}Matching`, value };
        case 'objectContaining': return { label: `${prefix}Object${not ? 'Not' : ''}Containing`, value };
        // Bun has no text of its own for this one.
        case 'arrayContaining': return { label: 'ExpectArrayContaining {}' };
        case 'closeTo': {
          const digits = matcher.#extra | 0;
          return { label: `${prefix}${not ? 'NumberNotCloseTo' : 'NumberCloseTo '}${Math.min(Math.max(value, -2147483648), 2147483647) | 0} (${digits} digit${digits === 1 ? '' : 's'})` };
        }
        case 'custom': return { label: `${prefix}${not ? 'not ' : ''}${matcher.#extra.name}`, value };
      }
    }
    asymmetricMatch(actual) { return Asymmetric.matches(this, actual); }
  }
  Object.defineProperty(Asymmetric.prototype, 'asymmetricMatch', { enumerable: false });

  function isAny(value, constructor) {
    switch (constructor) {
      case Symbol: if (typeof value === 'symbol') return true; break;
      case String: if (typeof value === 'string' || types.isStringObject(value)) return true; break;
      case BigInt: if (typeof value === 'bigint') return true; break;
      case Boolean: if (typeof value === 'boolean' || types.isBooleanObject(value)) return true; break;
      case Number: if (typeof value === 'number' || types.isNumberObject(value)) return true; break;
      case Promise: if (types.isPromise(value)) return true; break;
      case Array: if (Array.isArray(value)) return true; break;
      case Object: return typeof value === 'object';
    }
    return value instanceof constructor;
  }

  // ---- Equality ----
  /** Bun__deepEquals. `stack` holds the pairs being compared. */
  function equals(a, b, strict, stack = []) {
    if (Asymmetric.is(b)) return Asymmetric.matches(b, a);
    if (Asymmetric.is(a)) return Asymmetric.matches(a, b);
    if (same(a, b)) return true;
    if (!isObject(a) || !isObject(b)) return false;
    for (let i = 0; i < stack.length; i += 2) {
      if (stack[i] === a) return stack[i + 1] === b;
      if (stack[i + 1] === b) return false;
    }
    stack.push(a, b);
    try {
      const special = specialEquals(a, b, strict, stack) ?? specialEquals(b, a, strict, stack);
      if (special !== undefined) return special;
      const isArray = Array.isArray(a);
      if (isArray !== Array.isArray(b)) return false;
      if (isArray && !types.isProxy(a) && !types.isProxy(b)) return arrayEquals(a, b, strict, stack);
      if (strict && className(a) !== className(b)) return false;
      return propertiesEqual(a, b, strict, stack);
    } finally {
      stack.length -= 2;
    }
  }

  function className(value) {
    if (types.isProxy(value)) return 'ProxyObject';
    const own = Object.getOwnPropertyDescriptor(value, 'constructor');
    let constructor = own && own.value;
    for (let at = Object.getPrototypeOf(value); !constructor && at !== null; at = Object.getPrototypeOf(at)) {
      const found = Object.getOwnPropertyDescriptor(at, 'constructor');
      if (found) constructor = found.value;
    }
    const name = typeof constructor === 'function' ? constructor.name : '';
    if (typeof name === 'string' && name !== '') return name;
    const tag = value[Symbol.toStringTag];
    return typeof tag === 'string' ? tag : 'Object';
  }

  const enumerable = (object, key) => Object.prototype.propertyIsEnumerable.call(object, key);
  const symbolsOf = object => Object.getOwnPropertySymbols(object).filter(key => enumerable(object, key));

  /** An element with a getter counts as undefined. */
  function elementOf(array, index) {
    const value = array[index];
    if (value === undefined) return value;
    const own = Object.getOwnPropertyDescriptor(array, index);
    return own && !('value' in own) ? undefined : value;
  }
  function arrayEquals(a, b, strict, stack) {
    if (strict && a.length !== b.length) return false;
    let i = 0;
    for (; i < a.length; i++) {
      const left = a[i], right = b[i];
      if (strict && left === undefined && right === undefined && hasOwn(a, i) !== hasOwn(b, i)) return false;
      if (!same(left, right) && !equals(elementOf(a, i), elementOf(b, i), strict, stack)) return false;
    }
    for (; i < b.length; i++) if (elementOf(b, i) !== undefined) return false;
    const symbols = symbolsOf(a);
    if (strict && symbols.length !== symbolsOf(b).length) return false;
    return symbols.every(key => {
      if (!strict && a[key] === undefined && !(key in b)) return true;
      return key in b && equals(a[key], b[key], strict, stack);
    });
  }

  /** Accessors make Bun read every enumerable property, inherited ones included. */
  function propertyKeys(object) {
    const own = Object.keys(object);
    const symbols = symbolsOf(object);
    if (!types.isProxy(object) && !own.some(key => {
      const descriptor = Object.getOwnPropertyDescriptor(object, key);
      return descriptor === undefined || !('value' in descriptor);
    })) return symbols.length === 0 ? own : [...own, ...symbols];
    const keys = [];
    for (const key in object) keys.push(key);
    return [...keys, ...symbols];
  }
  function propertiesEqual(a, b, strict, stack) {
    const keysA = propertyKeys(a), keysB = propertyKeys(b);
    if (strict && keysA.length !== keysB.length) return false;
    for (const key of keysA) {
      const left = a[key];
      if (!(key in b)) {
        if (!strict && left === undefined) continue;
        return false;
      }
      if (!equals(left, b[key], strict, stack)) return false;
    }
    const seen = new Set(keysA);
    return keysB.every(key => seen.has(key) || (!strict && b[key] === undefined));
  }

  const bytesOf = value => ArrayBuffer.isView(value) ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength) : new Uint8Array(value);
  function bytesEqual(a, b) {
    if (a.byteLength !== b.byteLength) return false;
    const left = bytesOf(a), right = bytesOf(b);
    return left.byteLength === right.byteLength && host.compareBytes(left, right);
  }
  function webKind(value) {
    if (isInstance(value, globalThis.URL)) return 'URL';
    if (isInstance(value, globalThis.URLSearchParams)) return 'URLSearchParams';
    if (isInstance(value, globalThis.Headers)) return 'Headers';
    return '';
  }

  /** specialObjectsDequal: true, false, or undefined to compare as plain objects. */
  function specialEquals(a, b, strict, stack) {
    if (types.isProxy(a)) return undefined;
    if (typeof a === 'function') return types.isProxy(b) ? undefined : false;
    if (types.isSet(a)) return types.isSet(b) && !types.isProxy(b) ? setEquals(a, b, strict, stack) : false;
    if (types.isMap(a)) return types.isMap(b) && !types.isProxy(b) ? mapEquals(a, b, strict, stack) : false;
    if (types.isAnyArrayBuffer(a)) return types.isAnyArrayBuffer(b) && types.isSharedArrayBuffer(a) === types.isSharedArrayBuffer(b) && bytesEqual(a, b);
    if (types.isTypedArray(a)) {
      if (!types.isTypedArray(b) || typedArrayName(a) !== typedArrayName(b)) return false;
      if (strict || !/^Float/.test(typedArrayName(a))) return bytesEqual(a, b);
      if (a.length !== b.length) return false;
      for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
      return true;
    }
    if (types.isDate(a)) return types.isDate(b) && a.getTime() === b.getTime();
    if (types.isRegExp(a)) return types.isRegExp(b) && a.source === b.source && a.flags === b.flags;
    if (types.isNativeError(a)) return types.isNativeError(b) ? errorEquals(a, b, strict, stack) : false;
    if (types.isStringObject(a)) return types.isStringObject(b) && className(a) === className(b) && String(a) === String(b);
    if (types.isNumberObject(a)) return types.isNumberObject(b) ? same(Number(a), Number(b)) && className(a) === className(b) : false;
    if (types.isBooleanObject(a)) return types.isBooleanObject(b) ? a.valueOf() === b.valueOf() && className(a) === className(b) : false;
    const kind = webKind(a);
    if (kind === '') return undefined;
    if (webKind(b) !== kind) return strict ? false : undefined;
    if (kind === 'URL') return a.href === b.href ? propertiesEqual(a, b, strict, stack) : false;
    const left = [...a], right = [...b];
    return left.length === right.length && left.every(([name, value]) => b.get(name) === value);
  }
  function setEquals(a, b, strict, stack) {
    if (a.size !== b.size) return false;
    for (const item of a) {
      if (b.has(item)) continue;
      let found = false;
      for (const other of b) if (equals(item, other, strict, stack)) { found = true; break; }
      if (!found) return false;
    }
    return true;
  }
  function mapEquals(a, b, strict, stack) {
    if (a.size !== b.size) return false;
    for (const [key, value] of a) {
      let other = b.get(key);
      if (other === undefined) {
        let found = false;
        for (const [otherKey, otherValue] of b) {
          if (!equals(key, otherKey, strict, stack)) continue;
          found = true;
          other = otherValue;
          break;
        }
        if (!found) return false;
      }
      if (!equals(value, other, strict, stack)) return false;
    }
    return true;
  }
  const errorTypes = [EvalError, RangeError, ReferenceError, SyntaxError, TypeError, URIError, AggregateError];
  const errorType = error => errorTypes.find(type => error instanceof type);
  function errorEquals(a, b, strict, stack) {
    if (errorType(a) !== errorType(b) || String(a.name) !== String(b.name) || String(a.message) !== String(b.message)) return false;
    if (strict && ('cause' in a) !== ('cause' in b)) return false;
    if (!equals(a.cause, b.cause, strict, stack)) return false;
    const keysOf = error => propertyKeys(error).filter(key => key !== 'stack' && !(typeof key === 'string' && /^(?:line|column|sourceURL|originalLine|originalColumn)$/.test(key)));
    const keysA = keysOf(a), keysB = keysOf(b);
    if (strict && keysA.length !== keysB.length) return false;
    for (const key of keysA) {
      if (!(key in b)) {
        if (!strict && a[key] === undefined) continue;
        return false;
      }
      if (!equals(a[key], b[key], strict, stack)) return false;
    }
    return keysB.every(key => keysA.includes(key) || b[key] === undefined);
  }

  /** Bun__deepMatch. Within `objectContaining`, nested objects have to be equal. */
  function deepMatch(object, subset, nestedEqual, seen = [new Set(), new Set()]) {
    if (object === subset) return true;
    const keys = [];
    for (const key in subset) keys.push(key);
    keys.push(...symbolsOf(subset));
    if (Array.isArray(subset)) {
      if (!Array.isArray(object) || object.length !== subset.length || Object.keys(object).length + symbolsOf(object).length !== keys.length) return false;
    }
    for (const key of keys) {
      if (!(key in object)) return false;
      const actual = object[key], expected = subset[key];
      if (Asymmetric.is(expected)) {
        if (!Asymmetric.matches(expected, actual)) return false;
      } else if (Asymmetric.is(actual)) {
        if (!Asymmetric.matches(actual, expected)) return false;
      } else if (isObject(expected) && isObject(actual)) {
        if (nestedEqual) {
          if (!equals(actual, expected, false)) return false;
          continue;
        }
        const cycle = seen[0].has(actual) || seen[1].has(expected);
        seen[0].add(actual);
        seen[1].add(expected);
        if (!cycle && !deepMatch(actual, expected, false, seen)) return false;
      } else if (!same(actual, expected)) return false;
    }
    return true;
  }

  // ---- Matchers ----
  /** A formatted value has a line break on each side when it spans lines, for snapshot files. */
  const formatted = value => host.format(value).replace(/^\n/, '').replace(/\n$/, '');
  const diffText = (expected, received, not) => host.diff(formatted(expected), formatted(received), not);
  const matchers = Object.create(null);
  const instances = new WeakMap();
  const flagsOf = (not, promise) => ({ not, promise });

  /** One call of a matcher: what it received, and how it fails. */
  class Check {
    constructor(received, state, name, params) {
      this.received = received;
      this.not = state.not;
      this.promise = state.promise;
      this.label = state.label;
      this.site = state.site;
      this.name = name;
      this.params = params;
    }
    fail(body, params = this.params) {
      const head = this.label === '' ? signature(this.not ? 'not.' : '', this.name, params) : this.label;
      return new Error(`${head}\n\n${body}`);
    }
    /** Fails unless `pass`, or if `pass` when negated. */
    that(pass, body) {
      if (pass === this.not) throw this.fail(body());
    }
    received1() { return text`Received: ${red(this.received)}\n`; }
    word(verb) { return this.not ? `not ${verb}` : verb; }
  }
  const is = (name, test) => define(name, '', check => check.that(test(check.received), () => check.received1()));

  function promiseError(state, name, params, body) {
    const chain = `${state.promise}.${state.not ? 'not.' : ''}`;
    return new Error(`${state.label === '' ? signature(chain, name, params) : state.label}\n\n${body}`);
  }

  /**
   * Waits for a promise without giving up control, as Bun does: other work goes
   * on meanwhile, but the test does not get past the matcher.
   */
  function settle(promise) {
    host.waitFor(promise);
    const state = host.promiseState(promise);
    if (state.state === 'pending') throw new Error('The promise that a matcher waits for did not settle');
    return { value: state.result, isRejected: state.state === 'rejected' };
  }

  /**
   * `run(check, args)` throws when the matcher fails.
   * `validate(args)` runs first, before the received value is looked at.
   */
  function define(name, params, run, { validate, plain = false, needsSite = false } = {}) {
    matchers[name] = function(...args) {
      const state = instances.get(this);
      if (state === undefined) throw new TypeError(`Expected this to be instanceof Expect`);
      const { value } = state;
      const now = { not: state.not, promise: state.promise, label: state.label };
      if (validate) validate(args);
      host.count();
      // Where the matcher was called: nothing says so any more once a promise has settled.
      if (needsSite) now.site = host.callSite();
      const start = received => run(new Check(received, now, name, params), args);
      if (now.promise === '' || plain) {
        start(value);
        return;
      }
      if (!types.isPromise(value)) throw promiseError(now, name, params, text`Expected promise<r>\nReceived: ${red(value)}\n`);
      const { value: result, isRejected } = settle(value);
      if (isRejected && now.promise === 'resolves') {
        throw promiseError(now, name, params, text`Expected promise that resolves<r>\nReceived promise that rejected: ${red(value)}\n`);
      }
      if (!isRejected && now.promise === 'rejects') {
        throw promiseError(now, name, params, text`Expected promise that rejects<r>\nReceived promise that resolved: ${red(value)}\n`);
      }
      start(result);
    };
    Object.defineProperty(matchers[name], 'name', { value: name, configurable: true });
  }
  const alias = (name, target) => { matchers[name] = matchers[target]; };
  const needs = why => ({ validate(args) { if (args.length < 1) throw invalidArguments(why); } });

  // Values
  define('toBe', EXPECTED, (check, [expected]) => {
    const { received, not } = check;
    if (same(received, expected) !== not) return;
    if (not) throw check.fail(text`Expected: not ${green(expected)}\n`);
    if (equals(received, expected, false) || equals(received, expected, true)) {
      const advice = check.label === '' ? '' : text`<d>If this test should pass, replace "toBe" with "toEqual" or "toStrictEqual"<r>\n\n`;
      throw check.fail(text`${advice}Expected: ${green(expected)}\nReceived: serializes to the same string\n`);
    }
    if (isText(expected) && isText(received)) throw check.fail(`${diffText(expected, received)}\n`);
    throw check.fail(text`Expected: ${green(expected)}\nReceived: ${red(received)}\n`);
  }, needs('toBe() takes 1 argument'));
  for (const [name, strict] of [['toEqual', false], ['toStrictEqual', true]]) {
    define(name, EXPECTED, (check, [expected]) => {
      check.that(equals(check.received, expected, strict), () => `${diffText(expected, check.received, check.not)}\n`);
    }, needs(`${name}() requires 1 argument`));
  }
  define('toMatchObject', EXPECTED, (check, [expected]) => {
    if (!isObject(check.received)) throw check.fail(text`<b>Matcher error<r>: <red>received<r> value must be a non-null object\n`);
    if (!isObject(expected)) throw check.fail(text`<b>Matcher error<r>: <green>expected<r> value must be a non-null object\n`, '');
    check.that(deepMatch(check.received, expected, false), () => `${diffText(expected, check.received, check.not)}\n`);
  });

  is('toBeArray', isRealArray);
  is('toBeBoolean', value => typeof value === 'boolean');
  is('toBeDate', value => types.isDate(value));
  is('toBeDefined', value => value !== undefined);
  is('toBeEmptyObject', value => isObject(value) && Object.keys(value).length === 0 &&
    ![types.isMap, types.isSet, types.isWeakMap, types.isRegExp, types.isDate].some(test => test(value)));
  is('toBeEven', value => typeof value === 'number' || typeof value === 'bigint' ? value % (typeof value === 'bigint' ? 2n : 2) == 0 : false);
  is('toBeFalse', value => value === false);
  is('toBeFalsy', value => !value);
  is('toBeFinite', value => Number.isFinite(value));
  is('toBeFunction', value => typeof value === 'function');
  is('toBeInteger', isInteger);
  is('toBeNaN', value => Number.isNaN(value));
  is('toBeNegative', value => typeof value === 'number' && Math.round(value) < 0 && Number.isFinite(value));
  is('toBeNil', value => value === null || value === undefined);
  is('toBeNull', value => value === null);
  is('toBeNumber', value => typeof value === 'number');
  is('toBeOdd', value => typeof value === 'bigint' ? value % 2n !== 0n : typeof value === 'number' && Math.abs(value % 2) === 1);
  is('toBePositive', value => typeof value === 'number' && Math.round(value) > 0 && Number.isFinite(value));
  is('toBeString', isText);
  is('toBeSymbol', value => typeof value === 'symbol');
  is('toBeTrue', value => value === true);
  is('toBeTruthy', value => Boolean(value));
  is('toBeUndefined', value => value === undefined);
  is('toBeValidDate', value => types.isDate(value) && !Number.isNaN(value.getTime()));
  define('toBeObject', '', check => check.that(isObject(check.received),
    () => text`Expected value ${check.not ? pretty('<b>not<r> ') : ''}to be an object\n\n${check.received1()}`));
  define('toBeArrayOfSize', '', (check, [size]) => {
    if (!isInteger(size)) throw new Error('toBeArrayOfSize() requires the first argument to be a number');
    check.that(isRealArray(check.received) && check.received.length === size, () => check.received1());
  }, needs('toBeArrayOfSize() requires 1 argument'));

  /** The length of a value; Infinity without one. */
  function lengthOf(value) {
    if (typeof value === 'string') return value.length;
    if (!isObject(value)) return Infinity;
    if (types.isMap(value) || types.isSet(value)) return value.size;
    if (types.isWeakMap(value)) return host.weakMapSize(value);
    if (types.isAnyArrayBuffer(value)) return value.byteLength;
    if (typeof value.length === 'undefined' && !('length' in value)) {
      return isInstance(value, globalThis.Blob) || isInstance(value, globalThis.FormData) || isInstance(value, globalThis.Headers) ||
        isInstance(value, globalThis.URLSearchParams) ? sizeOf(value) : Infinity;
    }
    return Number(value.length);
  }
  // Bun does not know the size of a file that does not exist.
  const sizeOf = value => host.isMissingFile(value) ? Number.MAX_VALUE : typeof value.size === 'number' ? value.size : [...value].length;
  define('toBeEmpty', '', check => {
    const { received, not } = check;
    const why = text`Expected value ${not ? pretty('<b>not<r> ') : ''}to be a string, object, or iterable\n\n${check.received1()}`;
    if (typeof received === 'symbol' || typeof received === 'bigint') {
      check.not = false;
      throw check.fail(text`Expected value to be a string, object, or iterable\n\n${check.received1()}`);
    }
    // Bun counts a value that cannot hold anything as empty.
    let isEmpty = !isText(received) && !isObject(received);
    if (!isEmpty) {
      const length = lengthOf(received);
      if (Number.isNaN(length)) throw new Error('Received value has non-number length property: NaN');
      if (length !== Infinity) isEmpty = length === 0;
      else if (typeof received[Symbol.iterator] === 'function') isEmpty = Array.from(received).length === 0;
      else {
        isEmpty = symbolsOf(received).length === 0;
        // eslint-disable-next-line no-unused-vars
        for (const _key in received) isEmpty = false;
      }
    }
    check.that(isEmpty, () => not ? why : text`Expected value to be empty\n\n${check.received1()}`);
  });
  define('toHaveLength', EXPECTED, (check, [expected]) => {
    const { received } = check;
    if (!isObject(received) && typeof received !== 'string') throw new Error(`Received value does not have a length property: ${show(received)}`);
    if (typeof expected !== 'number' || !Number.isInteger(expected) || expected < 0) {
      throw new Error(`Expected value must be a non-negative integer: ${show(expected)}`);
    }
    const length = lengthOf(received);
    if (length === Infinity) throw new Error(`Received value does not have a length property: ${show(received)}`);
    if (Number.isNaN(length)) throw new Error('Received value has non-number length property: NaN');
    check.that(length === expected, () => check.not ? text`Expected length: not ${green(expected)}\n`
      : text`Expected length: ${green(expected)}\nReceived length: <red>${length > Number.MAX_SAFE_INTEGER ? BigInt(length) : length}<r>\n`);
  }, needs('toHaveLength() takes 1 argument'));

  // Numbers
  const comparisons = {
    toBeGreaterThan: ['>', (a, b) => a > b],
    toBeGreaterThanOrEqual: ['>=', (a, b) => a >= b],
    toBeLessThan: ['<', (a, b) => a < b],
    toBeLessThanOrEqual: ['<=', (a, b) => a <= b],
  };
  const isNumeric = value => typeof value === 'number' || typeof value === 'bigint';
  for (const [name, [symbol, compare]] of Object.entries(comparisons)) {
    define(name, EXPECTED, (check, [expected]) => {
      if (!isNumeric(check.received) || !isNumeric(expected)) throw new Error('Expected and actual values must be numbers or bigints');
      check.that(compare(check.received, expected), () => text`Expected: ${check.word(symbol)} ${green(expected)}\n${check.received1()}`);
    }, needs(`${name}() requires 1 argument`));
  }
  define('toBeCloseTo', '<green>expected<r>, precision', (check, [expected, precision = 2]) => {
    const { received } = check;
    if (typeof received !== 'number') throw invalidArguments("Expected received to be a number for 'expect'.");
    if (Math.abs(expected) === Infinity && Math.abs(received) === Infinity) return;
    const allowed = 10 ** -precision / 2;
    const difference = Math.abs(received - expected);
    const plain = value => decimal(value);
    check.that(difference < allowed, () => text`Expected: ${green(expected)}\nReceived: ${red(received)}\n\nExpected precision: ${plain(precision)}\nExpected difference: < <green>${plain(allowed)}<r>\nReceived difference: <red>${plain(difference)}<r>\n`);
  }, {
    validate(args) {
      if (args.length < 1) throw invalidArguments('toBeCloseTo() requires at least 1 argument. Expected value must be a number');
      if (typeof args[0] !== 'number') throw invalidArguments("Expected expected to be a number for 'toBeCloseTo'.");
      if (args.length > 1 && typeof args[1] !== 'number') throw invalidArguments("Expected precision to be a number for 'toBeCloseTo'.");
    },
  });
  /** A number without an exponent. */
  function decimal(value) {
    const written = String(value);
    const match = /^(-?)(\d)(?:\.(\d+))?e([+-]\d+)$/.exec(written);
    if (!match) return written === 'Infinity' ? 'inf' : written;
    const [, sign, first, rest = '', exponent] = match;
    const digits = first + rest;
    const point = 1 + Number(exponent);
    if (point <= 0) return `${sign}0.${'0'.repeat(-point)}${digits}`;
    return `${sign}${digits.padEnd(point, '0')}`;
  }
  define('toBeWithin', '<green>start<r><d>, <r><green>end<r>', (check, [start, end]) => {
    const { received } = check;
    if (typeof start !== 'number') throw new Error('toBeWithin() requires the first argument to be a number');
    if (typeof end !== 'number') throw new Error('toBeWithin() requires the second argument to be a number');
    check.that(typeof received === 'number' && received >= start && received < end,
      () => text`Expected: ${check.word('between')} ${green(start)} <d>(inclusive)<r> and ${green(end)} <d>(exclusive)<r>\n${check.received1()}`);
  }, needs('toBeWithin() requires 2 arguments'));

  // Types
  define('toBeInstanceOf', EXPECTED, (check, [expected]) => {
    check.that(check.received instanceof expected,
      () => text`Expected constructor: ${check.not ? 'not ' : ''}${green(expected)}\nReceived value: ${red(check.received)}\n`);
  }, {
    validate(args) {
      if (args.length < 1) throw invalidArguments('toBeInstanceOf() requires 1 argument');
      if (!isConstructor(args[0])) throw new Error(`Expected value must be a function: ${show(args[0])}`);
    },
  });
  function isConstructor(value) {
    if (typeof value !== 'function') return false;
    try { Reflect.construct(Object, [], value); return true; } catch { return false; }
  }
  const typeNames = ['function', 'object', 'bigint', 'boolean', 'number', 'string', 'symbol', 'undefined'];
  define('toBeTypeOf', '', (check, [expected]) => {
    if (!isText(expected)) throw invalidArguments('toBeTypeOf() requires a string argument');
    if (!typeNames.includes(String(expected))) {
      throw invalidArguments(`toBeTypeOf() requires a valid type string argument (${typeNames.map(name => `'${name}'`).join(', ')})`);
    }
    const { received } = check;
    check.that(typeof received === String(expected),
      () => text`Expected type: ${check.not ? 'not ' : ''}${green(expected)}\nReceived type: <red>"${typeof received}"<r>\nReceived value: ${red(received)}\n`);
  }, needs('toBeTypeOf() requires 1 argument'));

  // Contents
  const NOT_A_LIST = 'Received value must be an array type, or both received and expected values must be strings.';
  const isIterable = value => isObject(value) && typeof value[Symbol.iterator] === 'function';
  // eslint-disable-next-line pickier/no-unused-vars
  const contains = (what, body) => (check, expected, received = check.received) =>
    text`Expected to ${check.not ? 'not ' : ''}${what}: ${green(expected)}\n${body(check, received)}`;
  const contain = contains('contain', (_check, received) => text`Received: ${red(received)}\n`);
  const isList = value => isIterable(value) || types.isAnyArrayBuffer(value);
  // Bun reads the bytes of a buffer as missing items.
  const itemsOf = list => types.isAnyArrayBuffer(list) ? new Array(list.byteLength).fill(undefined) : Array.from(list);
  const some = (list, test) => itemsOf(list).some(item => test(item));
  define('toContain', EXPECTED, (check, [expected]) => {
    const { received } = check;
    let pass;
    if (typeof received === 'string' && typeof expected === 'string') pass = received.includes(expected);
    else if (types.isTypedArray(received)) pass = some(received, item => item === expected);
    else if (isList(received)) pass = some(received, item => same(item, expected));
    else throw new Error(NOT_A_LIST);
    check.that(pass, () => contain(check, expected));
  }, needs('toContain() takes 1 argument'));
  define('toContainEqual', EXPECTED, (check, [expected]) => {
    const { received } = check;
    let pass;
    if (isText(received) && isText(expected)) {
      pass = !(types.isStringObject(expected) && typeof received === 'string') && [...String(expected)].length === 1 && String(received).includes(String(expected));
    } else if (isList(received)) pass = some(received, item => equals(item, expected, false));
    else throw new Error(NOT_A_LIST);
    check.that(pass, () => check.not ? text`Expected to not contain: ${green(expected)}\n` : contain(check, expected));
  }, needs('toContainEqual() takes 1 argument'));
  define('toBeOneOf', EXPECTED, (check, [list]) => {
    if (!isList(list)) throw new Error(NOT_A_LIST);
    check.that(some(list, item => equals(item, check.received, false)),
      () => text`Expected to ${check.not ? 'not ' : ''}be one of: ${green(list)}\n${check.received1()}`);
  }, needs('toBeOneOf() takes 1 argument'));

  const ownKey = (object, key) => hasOwn(object, typeof key === 'symbol' ? key : String(key));
  define('toContainKey', EXPECTED, (check, [expected]) => {
    if (!isObject(check.received)) throw invalidArguments(`Expected value must be an object\nReceived: ${show(check.received)}`);
    check.that(ownKey(check.received, expected), () => contain(check, expected));
  }, needs('toContainKey() takes 1 argument'));
  const wantsArray = (name, expected) => {
    if (!isRealArray(expected)) throw invalidArguments(`Expected expected to be a array for '${name}'.`);
  };
  const defineList = (name, test, body = contain, validateFirst = false) => define(name, EXPECTED, (check, [expected]) => {
    if (!validateFirst) wantsArray(name, expected);
    // Holes count as undefined.
    check.that(test(check.received, Array.from(expected)), () => body(check, expected));
  }, {
    validate(args) {
      if (args.length < 1) throw invalidArguments(`${name}() takes 1 argument`);
      if (validateFirst) wantsArray(name, args[0]);
    },
  });
  const valuesOf = value => value === undefined || value === null ? null : Object.values(value);
  const allKeys = contains('contain all keys', (check, received) => text`Received: ${red(check.not ? received : Object.keys(received))}\n`);
  defineList('toContainKeys', (value, keys) => isObject(value) ? keys.every(key => ownKey(value, key)) : keys.length === 0);
  defineList('toContainAnyKeys', (value, keys) => isObject(value) && keys.some(key => ownKey(value, key)));
  defineList('toContainAllKeys', (value, keys) => {
    const own = Object.keys(value);
    return own.length === keys.length && own.every(key => keys.some(other => equals(key, other, false)));
  }, allKeys);
  const holds = (values, item) => values.some(value => equals(value, item, false));
  define('toContainValue', EXPECTED, (check, [expected]) => {
    const values = valuesOf(check.received);
    check.that(values !== null && holds(values, expected), () => contain(check, expected));
  }, needs('toContainValue() takes 1 argument'));
  defineList('toContainValues', (value, items) => {
    const values = valuesOf(value);
    return values === null || items.every(item => holds(values, item));
  }, contain, true);
  defineList('toContainAllValues', (value, items) => {
    const values = valuesOf(value);
    return values !== null && values.length === items.length && items.length > 0 && items.every(item => holds(values, item));
  }, contains('contain all values', (_check, received) => text`Received: ${red(received)}\n`), true);
  defineList('toContainAnyValues', (value, items) => {
    const values = valuesOf(value);
    return values !== null && items.some(item => holds(values, item));
  }, contains('contain any of the following values', (_check, received) => text`Received: ${red(received)}\n`), true);

  // Properties
  const ABSENT = Symbol('absent');
  /**
   * Like Jest, a text path is not checked: brackets only separate names, and there is an
   * empty name before a leading dot, after a trailing one, and between two in a row.
   */
  function pathNames(path) {
    if (path === '') return [''];
    const names = path[0] === '.' ? [''] : [];
    for (const part of path.split(/([.[\]]+)/)) {
      if (!/^[.[\]]/.test(part)) {
        if (part !== '') names.push(part);
      } else for (let i = 1; i < part.length; i++) if (part[i - 1] === '.' && part[i] === '.') names.push('');
    }
    if (path.endsWith('.')) names.push('');
    return names.length === 0 ? null : names;
  }
  function atPath(value, path) {
    const names = isText(path) ? pathNames(String(path)) : Array.isArray(path) ? Array.from(path) : null;
    if (names === null) return ABSENT;
    let at = value;
    for (const name of names) {
      if (at === null || at === undefined || (typeof name !== 'string' && typeof name !== 'number') || !(name in Object(at))) return ABSENT;
      at = at[name];
    }
    return at;
  }
  define('toHaveProperty', '<green>path<r><d>, <r><green>value<r>', (check, args) => {
    const [path, expected] = args;
    const hasValue = args.length > 1;
    const params = hasValue ? '<green>path<r><d>, <r><green>value<r>' : '<green>path<r>';
    if (!isText(path) && !isIterable(path)) throw new Error('Expected path must be a string or an array');
    const { received, not } = check;
    const found = received === null || received === undefined ? ABSENT : atPath(received, path);
    const pass = found !== ABSENT && (!hasValue || equals(found, expected, false));
    if (pass !== not) return;
    if (not) {
      if (hasValue) throw check.fail(text`Expected path: ${green(path)}\n\nExpected value: not ${green(expected)}\n`, params);
      throw check.fail(text`Expected path: not ${green(path)}\n\nReceived value: ${red(found)}\n`, params);
    }
    if (!hasValue) throw check.fail(text`Expected path: ${green(path)}\n\nUnable to find property\n`, params);
    if (found !== ABSENT) throw check.fail(`${diffText(expected, found)}\n`, params);
    throw check.fail(text`Expected path: ${green(path)}\n\nExpected value: ${green(expected)}\n\nUnable to find property\n`, params);
  }, needs('toHaveProperty() requires at least 1 argument'));

  // Strings
  const affixes = [
    ['toInclude', 'include', (value, part) => value.includes(part)],
    ['toStartWith', 'start with', (value, part) => value.startsWith(part)],
    ['toEndWith', 'end with', (value, part) => value.endsWith(part)],
  ];
  for (const [name, verb, test] of affixes) {
    define(name, EXPECTED, (check, [expected]) => {
      check.that(isText(check.received) && test(String(check.received), String(expected)),
        () => text`Expected to ${check.not ? 'not ' : ''}${verb}: ${green(expected)}\n${check.received1()}`);
    }, {
      validate(args) {
        if (args.length < 1) throw invalidArguments(`${name}() requires 1 argument`);
        if (!isText(args[0])) throw new Error(`${name}() requires the first argument to be a string`);
      },
    });
  }
  define('toIncludeRepeated', EXPECTED, (check, [part, count]) => {
    const { received, not } = check;
    if (typeof received !== 'string') throw new Error('toIncludeRepeated() requires the expect(value) to be a string');
    if (part === '') throw new Error('toIncludeRepeated() requires the first argument to be a non-empty string');
    check.that(received.split(part).length - 1 === count, () => {
      const times = count === 0 || count === 1 ? '' : text` ${green(count)} times`;
      const lead = count === 0 ? (not ? 'Expected to include' : 'Expected to not include') : not ? 'Expected not to include' : 'Expected to include';
      return text`${lead}: ${green(part)}${times}${not || times ? ' ' : ''}\n${check.received1()}`;
    });
  }, {
    validate(args) {
      if (args.length < 2) throw invalidArguments('toIncludeRepeated() requires 2 arguments');
      if (typeof args[0] !== 'string') throw new Error('toIncludeRepeated() requires the first argument to be a string');
      if (!isInteger(args[1])) throw new Error('toIncludeRepeated() requires the second argument to be a number');
    },
    plain: true,
  });
  define('toEqualIgnoringWhitespace', EXPECTED, (check, [expected]) => {
    if (!isText(expected)) throw new Error('toEqualIgnoringWhitespace() requires argument to be a string');
    const squeeze = value => String(value).replace(/[ \t\n\v\f\r]+/g, '');
    check.that(isText(check.received) && squeeze(check.received) === squeeze(expected),
      () => text`Expected: ${check.not ? 'not ' : ''}${green(expected)}\n${check.received1()}`);
  }, needs('toEqualIgnoringWhitespace() requires 1 argument'));
  define('toMatch', EXPECTED, (check, [expected]) => {
    const { received } = check;
    if (!isText(received)) throw new Error(`Received value must be a string: ${show(received)}`);
    check.that(types.isRegExp(expected) ? expected.test(received) : String(received).includes(String(expected)),
      () => text`Expected substring or pattern: ${check.not ? 'not ' : ''}${green(expected)}\n${check.received1()}`);
  }, {
    validate(args) {
      if (args.length < 1) throw invalidArguments('toMatch() requires 1 argument');
      if (!isText(args[0]) && !types.isRegExp(args[0])) {
        throw new Error(`Expected value must be a string or regular expression: ${show(args[0])}`);
      }
    },
  });

  // Functions
  define('toSatisfy', EXPECTED, (check, [predicate]) => {
    if (typeof predicate !== 'function') throw new Error('toSatisfy() argument must be a function');
    check.that(predicate(check.received) === true, () => check.not ? text`Expected: not ${green(predicate)}\n` : text`Expected: ${green(predicate)}\n${check.received1()}`);
  }, { ...needs('toSatisfy() requires 1 argument'), plain: true });

  /** What a function threw, or what the promise it returned was rejected with. */
  function thrownBy(check, then) {
    const { received } = check;
    if (typeof received !== 'function') {
      if (check.promise !== '') return then(true, received, undefined);
      throw new Error('Expected value must be a function');
    }
    let returned;
    try {
      returned = received();
    } catch (error) {
      // A thrown promise is a value like any other, but its rejection counts as seen.
      if (types.isPromise(error)) Promise.prototype.then.call(error, undefined, () => {});
      return then(true, error, error);
    }
    if (types.isPromise(returned)) {
      const { value, isRejected } = settle(returned);
      return isRejected ? then(true, value, returned) : then(false, undefined, returned);
    }
    return types.isNativeError(returned) ? then(true, returned, returned) : then(false, undefined, returned);
  }
  const constructorName = value => {
    if (typeof value === 'function') return value.name;
    // Bun only names the constructor of a value on the heap, and those have none.
    if (!isObject(value)) return /^(?:string|symbol|bigint)$/.test(typeof value) ? '' : '[not a class]';
    return types.isArgumentsObject(value) ? 'Arguments' : className(value);
  };
  define('toThrow', EXPECTED, (check, [given]) => {
    let expected = types.isStringObject(given) ? String(given) : given;
    const isAnyThrow = given === undefined || given === '';
    if (!isAnyThrow && !isObject(given) && typeof given !== 'string') throw new Error(`Expected value must be string or Error: ${show(given)}`);
    if (Asymmetric.is(given) && Asymmetric.kind(given) === 'any') expected = Asymmetric.value(given);
    return thrownBy(check, (didThrow, thrown, returned) => judgeThrow(check, isAnyThrow, expected, didThrow, thrown, returned));
  });
  function judgeThrow(check, isAnyThrow, expected, didThrow, thrown, returned) {
    const { not } = check;
    const messageOf = () => isObject(thrown) ? thrown.message : String(thrown);
    const hasPattern = !isAnyThrow && types.isRegExp(expected);
    if (not) {
      if (!didThrow) return;
      if (isAnyThrow) {
        if (types.isNativeError(thrown)) {
          throw check.fail(text`Error name: ${red(thrown.name || undefined)}\nError message: ${red(thrown.message || undefined)}\n`, '');
        }
        throw check.fail(text`Thrown value: ${red(thrown)}\n`, '');
      }
      const received = messageOf();
      if (typeof expected === 'string') {
        if (!String(received).includes(expected)) return;
        throw check.fail(text`Expected substring: not ${green(expected)}\nReceived message: ${red(received)}\n`);
      }
      if (hasPattern) {
        if (!expected.test(received)) return;
        throw check.fail(text`Expected pattern: not ${green(expected)}\nReceived message: ${red(received)}\n`);
      }
      if (Asymmetric.is(expected)) {
        if (!equals(thrown, expected, true)) return;
        throw check.fail(text`Expected value: not ${green(expected)}\nReceived value: ${red(thrown)}\n`);
      }
      if (expected.message !== undefined) {
        if (!same(expected.message, received)) return;
        throw check.fail(text`Expected message: not ${green(expected.message)}\n`);
      }
      if (!isInstance(thrown, expected)) return;
      throw check.fail(text`Expected constructor: not <green>${constructorName(expected)}<r>\n\n${isObject(thrown) && thrown.message !== undefined ? 'Received message' : 'Received value'}: ${red(isObject(thrown) && thrown.message !== undefined ? thrown.message : thrown)}\n`);
    }
    if (didThrow) {
      if (isAnyThrow) return;
      const received = messageOf();
      const got = received !== undefined ? text`Received message: ${red(received)}\n` : text`Received value: ${red(thrown)}`;
      if (typeof expected === 'string') {
        if (received !== undefined && String(received).includes(expected)) return;
        throw check.fail(text`Expected substring: ${green(expected)}\n${got}`);
      }
      if (hasPattern) {
        if (received !== undefined && expected.test(received)) return;
        throw check.fail(text`Expected pattern: ${green(expected)}\n${got}`);
      }
      if (Asymmetric.is(expected)) {
        if (equals(thrown, expected, true)) return;
        throw check.fail(text`Expected value: ${green(expected)}\nReceived value: ${red(thrown)}\n`);
      }
      if (expected.message !== undefined) {
        if (same(received, expected.message)) return;
        throw check.fail(text`Expected message: ${green(expected.message)}\n${received !== undefined ? got : `${got}\n`}`);
      }
      if (isInstance(thrown, expected)) return;
      throw check.fail(text`Expected constructor: <green>${constructorName(expected)}<r>\nReceived constructor: <red>${constructorName(thrown)}<r>\n\n${received !== undefined ? got : `${got}\n`}`);
    }
    const nothing = text`Received function did not throw\nReceived value: ${red(returned)}\n`;
    if (isAnyThrow) throw check.fail(nothing, '');
    if (typeof expected === 'string') throw check.fail(text`Expected substring: ${green(expected)}\n\n${nothing}`);
    if (hasPattern) throw check.fail(text`Expected pattern: ${green(expected)}\n\n${nothing}`);
    if (expected.message !== undefined) throw check.fail(text`Expected message: ${green(expected.message)}\n\n${nothing}`);
    throw check.fail(text`Expected constructor: <green>${constructorName(expected)}<r>\n\n${nothing}`);
  }
  alias('toThrowError', 'toThrow');

  // Calls of mock functions
  const mockOf = value => typeof value === 'function' && isObject(value.mock) && Array.isArray(value.mock.calls) ? value.mock : null;
  const historyOf = (value, kind) => {
    const mock = mockOf(value);
    if (mock === null) throw new Error(`Expected value must be a mock function: ${show(value)}`);
    return mock[kind];
  };
  const countText = (expected, count) => text`Expected number of calls: ${expected}<r>\nReceived number of calls: <red>${count}<r>\n`;
  const colored = value => pretty(`<green>${value}`);
  define('toHaveBeenCalled', '', check => {
    const count = historyOf(check.received, 'calls').length;
    check.that(count > 0, () => countText(check.not ? colored(0) : `>= ${colored(1)}`, count));
  }, {
    validate([argument]) {
      if (argument !== undefined) throw invalidArguments('toHaveBeenCalled() must not have an argument');
    },
  });
  define('toHaveBeenCalledOnce', EXPECTED, check => {
    const count = historyOf(check.received, 'calls').length;
    check.that(count === 1, () => countText(`${check.not ? 'not ' : ''}${colored(1)}`, count));
  });
  const isCount = value => Number.isInteger(value) && value >= 0 && value <= 4294967295;
  define('toHaveBeenCalledTimes', EXPECTED, (check, [times]) => {
    const count = historyOf(check.received, 'calls').length;
    if (!isCount(times)) throw invalidArguments('toHaveBeenCalledTimes() requires 1 non-negative integer argument');
    check.that(count === times, () => countText(`${check.not ? 'not ' : ''}${colored(times)}`, count));
  });

  const callsOf = check => {
    const mock = mockOf(check.received);
    if (mock !== null) return mock.calls;
    throw new Error(`${check.label === '' ? signature('', check.name, check.params) : check.label}\n\n${text`Matcher error: <red>received<r> value must be a mock function\nReceived: ${red(check.received)}`}`);
  };
  const calledWith = (call, expected) => call.length === expected.length && call.every((argument, i) => equals(argument, expected[i], false));
  const listed = (values, width, line) => values.map((value, i) => `           ${String(i + 1).padStart(width)}: ${line(value)}`).join('\n');
  define('toHaveBeenCalledWith', SPREAD, (check, expected) => {
    const calls = callsOf(check);
    if (calls.some(call => calledWith(call, expected)) !== check.not) return;
    if (check.not) throw check.fail(text`Expected mock function not to have been called with: ${green(expected)}\nBut it was.`);
    if (calls.length === 0) throw check.fail(text`Expected: ${green(expected)}\nBut it was not called.`);
    if (calls.length === 1) throw check.fail(`${diffText(expected, calls[0])}\n`);
    throw check.fail(text`    <green>Expected<r>: ${show(expected)}\n    <red>Received<r>:\n${listed(calls, 4, show)}\n\n    Number of calls: ${calls.length}\n`);
  });
  define('toHaveBeenLastCalledWith', SPREAD, (check, expected) => {
    const calls = callsOf(check);
    const last = calls[calls.length - 1];
    if ((calls.length > 0 && calledWith(last, expected)) !== check.not) return;
    if (check.not) throw check.fail(text`Expected last call not to be with: ${green(expected)}\nBut it was.`);
    if (calls.length === 0) throw check.fail(text`Expected: ${green(expected)}\nBut it was not called.`);
    throw check.fail(`${diffText(expected, last)}\n`);
  });
  const requested = (count, nth) => `The mock function was called ${count} time${count === 1 ? '' : 's'}, but call ${nth} was requested.`;
  define('toHaveBeenNthCalledWith', `<green>n<r>, ${SPREAD}`, (check, [nth, ...expected]) => {
    const calls = callsOf(check);
    if (!Number.isInteger(nth)) throw invalidArguments('toHaveBeenNthCalledWith() requires a positive integer as the first argument');
    if (nth <= 0) throw invalidArguments('toHaveBeenNthCalledWith() first argument must be a positive integer');
    if ((nth <= calls.length && calledWith(calls[nth - 1], expected)) !== check.not) return;
    if (check.not) throw check.fail(text`Expected call #${nth} not to be with: ${green(expected)}\nBut it was.`);
    if (calls.length < nth) throw check.fail(requested(calls.length, nth));
    throw check.fail(`Call #${nth}:\n${diffText(expected, calls[nth - 1])}\n`);
  });

  for (const [name, isTimes] of [['toHaveReturned', false], ['toHaveReturnedTimes', true]]) {
    define(name, EXPECTED, (check, [given]) => {
      const results = historyOf(check.received, 'results');
      if (isTimes ? !isCount(given) : given !== undefined) {
        throw invalidArguments(isTimes ? `${name}() requires 1 non-negative integer argument` : `${name}() must not have an argument`);
      }
      const wanted = isTimes ? given : 1;
      const count = results.filter(result => result.type === 'return').length;
      check.that(isTimes ? count === wanted : count >= wanted, () => {
        const [symbol, space] = isTimes ? [check.not ? '!= ' : '== ', '   '] : check.not ? ['< ', '  '] : ['>= ', '   '];
        return text`Expected number of succesful returns: ${symbol}<green>${wanted}<r>\nReceived number of succesful returns: ${space}<red>${count}<r>\nReceived number of calls:             ${space}<red>${results.length}<r>\n`;
      });
    });
  }
  /** Two strings are compared; other values are only listed. */
  const versus = (expected, received) => typeof expected === 'string' && typeof received === 'string' ? `${diffText(expected, received)}\n`
    : text`Expected: ${green(expected)}\nReceived: ${red(received)}`;
  const returned = (result, expected) => result.type === 'return' && equals(result.value, expected, false);
  define('toHaveReturnedWith', EXPECTED, (check, [expected]) => {
    const results = historyOf(check.received, 'results');
    if (results.some(result => returned(result, expected)) !== check.not) return;
    if (check.not) throw check.fail(text`Expected mock function not to have returned: ${green(expected)}\n`);
    const values = results.filter(result => result.type === 'return').map(result => result.value);
    if (results.length === 1 && values.length === 1) throw check.fail(versus(expected, values[0]));
    if (results.some(result => result.type === 'throw')) {
      const line = ({ type, value }) => type === 'return' ? show(value) : type === 'throw' ? `function call threw an error: ${show(value)}` : '<incomplete call>';
      throw check.fail(`Some calls errored:\n\n    Expected: ${show(expected)}\n    Received:\n${listed(results, 2, line)}\n\n    Number of returns: ${values.length}\n    Number of calls:   ${results.length}\n`);
    }
    throw check.fail(text`    <green>Expected<r>: ${show(expected)}\n    <red>Received<r>:\n${listed(values, 4, show)}\n\n    Number of returns: ${values.length}\n`);
  });
  define('toHaveLastReturnedWith', EXPECTED, (check, [expected]) => {
    check.name = 'toHaveBeenLastReturnedWith';
    const results = historyOf(check.received, 'results');
    const last = results[results.length - 1];
    if ((last !== undefined && returned(last, expected)) !== check.not) return;
    if (check.not) throw check.fail(text`Expected mock function not to have last returned: ${green(expected)}\n`);
    if (last === undefined) throw check.fail('The mock function was not called.');
    if (last.type === 'throw') throw check.fail(text`The last call threw an error: ${red(last.value)}\n`);
    throw check.fail(versus(expected, last.value));
  });
  define('toHaveNthReturnedWith', '<green>n<r>, <green>expected<r>', (check, [nth, expected]) => {
    if (!Number.isInteger(nth)) throw invalidArguments('toHaveNthReturnedWith() first argument must be an integer');
    if (nth <= 0) throw invalidArguments('toHaveNthReturnedWith() n must be greater than 0');
    const results = historyOf(check.received, 'results');
    const result = results[nth - 1];
    if ((result !== undefined && returned(result, expected)) !== check.not) return;
    if (check.not) throw check.fail(text`Expected mock function not to have returned on call ${nth}: ${green(expected)}\nBut it did.\n`);
    if (result === undefined) throw check.fail(`${requested(results.length, nth)}\n`);
    if (result.type === 'throw') throw check.fail(text`Call ${nth} threw an error: ${red(result.value)}\n`);
    throw check.fail(`Call ${nth}:\n${versus(expected, result.value)}`);
  });
  alias('toBeCalled', 'toHaveBeenCalled');
  alias('toBeCalledTimes', 'toHaveBeenCalledTimes');
  alias('toBeCalledWith', 'toHaveBeenCalledWith');
  alias('lastCalledWith', 'toHaveBeenLastCalledWith');
  alias('nthCalledWith', 'toHaveBeenNthCalledWith');
  alias('toReturn', 'toHaveReturned');
  alias('toReturnTimes', 'toHaveReturnedTimes');
  alias('toReturnWith', 'toHaveReturnedWith');
  alias('lastReturnedWith', 'toHaveLastReturnedWith');
  alias('nthReturnedWith', 'toHaveNthReturnedWith');

  // Always passing and always failing
  for (const [name, passes] of [['pass', true], ['fail', false]]) {
    define(name, '', (check, [given]) => {
      if (check.not !== passes) return;
      check.not = true;
      throw check.fail(`${given === undefined ? `${passes ? 'passes' : 'fails'} by .${name}() assertion` : given}\n`);
    }, {
      validate(args) {
        if (args.length > 0 && typeof args[0] !== 'string') throw invalidArguments(`Expected message to be a string for '${name}'.`);
      },
      plain: true,
    });
  }

  // Snapshots
  const matcherError = (check, why, params) => check.fail(`${pretty('<b>Matcher error<r>')}: ${why}\n`, params);
  const bare = why => new Error(`\n\nMatcher error: ${why}\n`);
  function snapshotValue(check, value, properties) {
    if (properties !== null) {
      if (!isObject(value)) throw matcherError(check, 'received values must be an object when the matcher has properties', HINT);
      if (!deepMatch(value, properties, false)) {
        throw check.fail(text`Expected <green>propertyMatchers<r> to match properties from received object\n\nReceived: ${show(value)}\n`, '<green>propertyMatchers<r>');
      }
      value = withMatchers(value, properties);
    }
    return host.format(value);
  }
  /** `value` with the matchers of `properties` in the places they matched. */
  function withMatchers(value, properties) {
    const copy = Array.isArray(value) ? value.slice() : Object.create(Object.getPrototypeOf(value), Object.getOwnPropertyDescriptors(value));
    for (const key of Reflect.ownKeys(properties)) {
      if (!enumerable(properties, key)) continue;
      const matcher = properties[key];
      const isMatcher = Asymmetric.is(matcher);
      if (!isMatcher && !(isObject(matcher) && isObject(copy[key]))) continue;
      Object.defineProperty(copy, key, {
        value: isMatcher ? matcher : withMatchers(copy[key], matcher), writable: true, enumerable: true, configurable: true,
      });
    }
    return copy;
  }
  function stored(check, value, properties, hint) {
    const mismatch = host.snapshots().match(host.testName(), hint, snapshotValue(check, value, properties));
    if (!mismatch) return;
    throw new Error(mismatch.expected === undefined ? mismatch.message
      : `${signature('', check.name, EXPECTED)}\n\n${host.diff(mismatch.expected, mismatch.value)}\n`);
  }
  function inline(check, value, properties, expected) {
    const mismatch = host.snapshots().matchInline(host.testName(), check.name, expected, snapshotValue(check, value, properties), properties !== null, check.site);
    if (!mismatch) return;
    throw new Error(mismatch.expected === undefined ? mismatch.message
      : `${signature('', check.name, EXPECTED)}\n\n${host.diff(mismatch.expected, mismatch.value)}\n`);
  }
  const positive = check => {
    if (check.not) throw matcherError(check, 'Snapshot matchers cannot be used with not', '');
  };
  function snapshotArguments(check, args) {
    if (args.length === 0) return [null, undefined];
    if (args.length === 1) {
      if (typeof args[0] === 'string') return [null, args[0]];
      if (isObject(args[0])) return [args[0], undefined];
      throw bare('Expected first argument to be a string or object');
    }
    if (!isObject(args[0])) throw check.fail(text`Matcher error: Expected <green>properties<r> must be an object\n`, HINT);
    if (typeof args[1] !== 'string') throw bare('Expected second argument to be a string');
    return [args[0], args[1]];
  }
  function oneHint(args) {
    if (args.length > 1) throw bare('Expected zero or one arguments');
    if (args.length === 1 && typeof args[0] !== 'string') throw bare('Expected first argument to be a string');
    return args[0];
  }
  const errorText = (check, use) => thrownBy(check, (didThrow, thrown) => {
    if (!didThrow) throw matcherError(check, 'Received function did not throw', '');
    use(types.isNativeError(thrown) ? thrown.message || undefined : undefined);
  });
  define('toMatchSnapshot', HINT, (check, args) => {
    positive(check);
    const [properties, hint] = snapshotArguments(check, args);
    stored(check, check.received, properties, hint || '');
  });
  define('toMatchInlineSnapshot', HINT, (check, args) => {
    positive(check);
    const [properties, expected] = snapshotArguments(check, args);
    inline(check, check.received, properties, expected);
  }, { needsSite: true });
  define('toThrowErrorMatchingSnapshot', HINT, (check, args) => {
    positive(check);
    const hint = oneHint(args);
    return errorText(check, value => stored(check, value, null, hint || ''));
  });
  define('toThrowErrorMatchingInlineSnapshot', HINT, (check, args) => {
    positive(check);
    const expected = oneHint(args);
    return errorText(check, value => inline(check, value, null, expected));
  }, { needsSite: true });

  // ---- The object `expect(value)` returns ----
  class Expect {
    constructor(value, label) {
      instances.set(this, { value, not: false, promise: '', label: typeof label === 'string' ? label : '' });
    }
    get not() {
      const state = instances.get(this);
      state.not = !state.not;
      return this;
    }
    get resolves() {
      const state = instances.get(this);
      if (state.promise === 'rejects') throw new Error('Cannot chain .resolves() after .rejects()');
      state.promise = 'resolves';
      return this;
    }
    get rejects() {
      const state = instances.get(this);
      if (state.promise === 'resolves') throw new Error('Cannot chain .rejects() after .resolves()');
      state.promise = 'rejects';
      return this;
    }
  }
  for (const name of Object.keys(matchers)) {
    Object.defineProperty(Expect.prototype, name, { value: matchers[name], writable: true, enumerable: true, configurable: true });
  }
  function expect(value, label) { return new Expect(value, label); }

  // ---- expect.any() and the like, and their negations ----
  const NONE = flagsOf(false, '');
  const usage = (name, params, why) => new Error(text`<d>expect.<r>${name}<d>(<r>${pretty(params)}<d>)<r>\n\n${why}`);
  const makers = flags => ({
    anything: () => new Asymmetric('anything', undefined, flags),
    any(...args) {
      if (args.length === 0) throw new Error('any() expects to be passed a constructor function. Please pass one or use anything() to match any object.');
      if (typeof args[0] !== 'function' || !(args[0] === Symbol || args[0] === BigInt || isConstructor(args[0]))) throw usage('any', 'constructor', 'Expected a constructor\n');
      return new Asymmetric('any', args[0], flags);
    },
    arrayContaining(list) {
      if (!Array.isArray(list)) throw usage('arrayContaining', 'array', 'Expected a array\n');
      return new Asymmetric('arrayContaining', list, flags);
    },
    objectContaining(object) {
      if (!isObject(object)) throw usage('objectContaining', 'object', 'Expected an object\n');
      return new Asymmetric('objectContaining', object, flags);
    },
    stringContaining(part) {
      if (!isText(part)) throw usage('stringContaining', 'string', 'Expected a string\n');
      return new Asymmetric('stringContaining', String(part), flags);
    },
    stringMatching(pattern) {
      if (typeof pattern !== 'string' && !types.isRegExp(pattern)) throw usage('stringContaining', 'string', 'Expected a string or regular expression\n');
      return new Asymmetric('stringMatching', pattern, flags);
    },
    closeTo(number, precision = 2) {
      if (typeof number !== 'number') throw usage('closeTo', 'number<d>, precision?', 'Expected a number value');
      if (typeof precision !== 'number') throw usage('closeTo', 'number, <r>precision?', 'Precision must be a number or undefined');
      return new Asymmetric('closeTo', number, flags, precision);
    },
  });
  /** `expect.not`, `expect.resolvesTo` and `expect.rejectsTo`, in any order. */
  class ExpectStatic {
    #flags;
    constructor(flags) {
      this.#flags = flags;
      for (const [name, make] of Object.entries(makers(flags))) Object.defineProperty(this, name, { value: make, configurable: true, writable: true });
    }
    get not() { return new ExpectStatic(flagsOf(!this.#flags.not, this.#flags.promise)); }
    get resolvesTo() { return this.#to('resolves'); }
    get rejectsTo() { return this.#to('rejects'); }
    #to(promise) {
      if (this.#flags.promise !== '') throw new Error(`expect.${promise}To: already called expect.${this.#flags.promise}To on this chain`);
      return new ExpectStatic(flagsOf(this.#flags.not, promise));
    }
    static flags(value) { return isObject(value) && #flags in value ? value.#flags : NONE; }
  }
  Object.assign(expect, makers(NONE));
  for (const [name, flags] of [['not', flagsOf(true, '')], ['resolvesTo', flagsOf(false, 'resolves')], ['rejectsTo', flagsOf(false, 'rejects')]]) {
    Object.defineProperty(expect, name, { get: () => new ExpectStatic(flags), enumerable: true, configurable: true });
  }

  // ---- expect.extend ----
  const utils = {
    stringify: value => show(value),
    printExpected: value => green(value),
    printReceived: value => red(value),
    EXPECTED_COLOR: green,
    RECEIVED_COLOR: red,
    matcherHint(name, received = 'received', expected = 'expected', options) {
      if (typeof name !== 'string') throw new Error('matcherHint: the first argument (matcher name) must be a string');
      if (options !== undefined && options !== null && !isObject(options)) throw new Error('matcherHint: options must be an object (or undefined)');
      const not = Boolean(options && options.isNot);
      return `${signature(not ? 'not.' : '', name, EXPECTED)}\n\n${diffText(expected, received, not)}\n`;
    },
  };
  class MatcherContext {
    #flags;
    constructor(flags) { this.#flags = flags; }
    get isNot() { return this.#flags.not; }
    get promise() { return this.#flags.promise; }
    get expand() { return false; }
    get utils() { return utils; }
    equals(...args) {
      if (args.length < 2) throw new Error('expect.extends matcher: this.util.equals expects at least 2 arguments');
      return equals(args[0], args[1], false);
    }
  }
  /** The parameters in the source of a matcher, without the received value. */
  function parametersOf(run) {
    const source = Function.prototype.toString.call(run);
    const open = source.indexOf('(');
    const close = source.indexOf(')', open);
    if (open === -1 || close === -1) return '<green>...args<r>';
    const names = source.slice(open + 1, close).split(',').slice(1).map((name, i) => name.trim() || `arg${i}`);
    return names.length === 0 ? '' : `<green>${names.join('<r><d>, <r><green>')}<r>`;
  }
  function judgeCustom({ name, run }, result, flags, isSilent) {
    const { message: why } = isObject(result) ? result : {};
    if (!isObject(result) || !('pass' in result) || (why !== undefined && typeof why !== 'string' && typeof why !== 'function')) {
      const error = new Error(`Unexpected return from matcher function \`${name}\`.\nMatcher functions should return an object in the following format:\n  {message?: string | function, pass: boolean}\n'${show(result)}' was returned`);
      error.name = 'InvalidMatcherError';
      throw error;
    }
    const pass = Boolean(result.pass) !== flags.not;
    if (pass || isSilent) return pass;
    const said = why === undefined ? 'No message was specified for this matcher.' : String(typeof why === 'function' ? why() : why);
    throw new Error(`${signature('', name, parametersOf(run))}\n\n${said}`);
  }
  function runCustom(matcher, args, flags, isSilent) {
    let result = Reflect.apply(matcher.run, new MatcherContext(flags), args);
    if (types.isPromise(result)) {
      const { value, isRejected } = settle(result);
      if (isRejected) throw new Error(`Matcher \`${matcher.name}\` returned a promise that rejected`);
      result = value;
    }
    return judgeCustom(matcher, result, flags, isSilent);
  }
  expect.extend = function extend(added) {
    if (!isObject(added)) throw new Error(text`<d>expect.<r>extend<d>(<r>matchers<d>)<r>\n\nExpected an object containing matchers\n`);
    const names = new Set();
    for (let at = added; at !== null && at !== Object.prototype && at !== Function.prototype; at = Object.getPrototypeOf(at)) {
      for (const name of Object.getOwnPropertyNames(at)) {
        if (at === added ? enumerable(at, name) : name !== 'constructor') names.add(name);
      }
    }
    for (const name of names) {
      const run = added[name];
      if (typeof run !== 'function') {
        throw invalidArguments(`expect.extend: \`${name}\` is not a valid matcher. Must be a function, is "${run === null ? 'null' : typeof run}"`);
      }
      const matcher = { name, run };
      define(name, parametersOf(run), (check, args) => {
        runCustom(matcher, [check.received, ...args], flagsOf(check.not, check.promise), false);
      });
      const wrapped = matchers[name];
      const property = value => ({ value, writable: true, enumerable: true, configurable: true });
      Object.defineProperty(Expect.prototype, name, property(wrapped));
      const asymmetric = function(...args) { return new Asymmetric('custom', args, ExpectStatic.flags(this), matcher); };
      Object.defineProperty(asymmetric, 'name', { value: name, configurable: true });
      Object.defineProperty(expect, name, property(asymmetric));
      Object.defineProperty(ExpectStatic.prototype, name, property(asymmetric));
    }
  };

  expect.assertions = function assertions(...args) {
    if (args.length < 1) throw invalidArguments('expect.assertions() takes 1 argument');
    if (!isCount(args[0])) throw new Error(`Expected value must be a non-negative integer: ${show(args[0])}`);
    host.expectAssertions(args[0]);
  };
  expect.hasAssertions = function hasAssertions() { host.expectAssertions(null); };
  expect.addSnapshotSerializer = function addSnapshotSerializer() { throw new Error('Not implemented'); };
  expect.unreachable = function unreachable(reason) {
    if (reason !== undefined && reason !== null && typeof reason !== 'string') throw reason;
    const error = new Error(reason === undefined || reason === null ? 'reached unreachable code' : reason);
    error.name = 'UnreachableError';
    throw error;
  };

  return {
    expect,
    equals,
    deepMatch,
    shown: value => Asymmetric.is(value) ? Asymmetric.shown(value) : null,
  };
};
