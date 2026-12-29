// Actual V8 wire version 15 binary value codec interoperable with Node.js.
globalThis.__home_tool_v8_factory = function(Buffer, isProxy, isPromise) {
  'use strict';
  const apply = Reflect.apply;
  const get = Object.getOwnPropertyDescriptor;
  const prototype = Object.getPrototypeOf;
  const define = Object.defineProperty;
  const keys = Object.keys;
  const own = Object.hasOwn;
  const objToString = Object.prototype.toString;
  const NativeObject = Object;
  const NativeMap = Map, NativeSet = Set, NativeDate = Date, NativeArray = Array;
  const NativeRegExp = RegExp, NativeArrayBuffer = ArrayBuffer;
  const NativeBoolean = Boolean, NativeNumber = Number, NativeString = String;
  const NativeError = Error, NativeEvalError = EvalError, NativeRangeError = RangeError;
  const NativeReferenceError = ReferenceError, NativeSyntaxError = SyntaxError;
  const NativeTypeError = TypeError, NativeURIError = URIError;
  const mapHas = Map.prototype.has, mapGet = Map.prototype.get, mapSet = Map.prototype.set;
  const setAdd = Set.prototype.add;
  const arrayFrom = Array.from, isArray = Array.isArray;
  const bufferFrom = Buffer.from, bufferAllocUnsafe = Buffer.allocUnsafe, isBuffer = Buffer.isBuffer;
  const Bytes = Uint8Array;
  const View = DataView;
  const writeDouble = View.prototype.setFloat64, readDouble = View.prototype.getFloat64;
  const typed = prototype(Bytes.prototype);
  const tagOf = get(typed, Symbol.toStringTag).get;
  const bufferOf = get(typed, 'buffer').get;
  const offsetOf = get(typed, 'byteOffset').get;
  const lengthOf = get(typed, 'byteLength').get;
  const rawLength = get(ArrayBuffer.prototype, 'byteLength').get;
  const resizable = get(ArrayBuffer.prototype, 'resizable');
  const maxByteLength = get(ArrayBuffer.prototype, 'maxByteLength');
  const dataLength = get(View.prototype, 'byteLength').get;
  const dataBuffer = get(View.prototype, 'buffer').get;
  const dataOffset = get(View.prototype, 'byteOffset').get;
  const mapSize = get(Map.prototype, 'size').get;
  const setSize = get(Set.prototype, 'size').get;
  const mapEntries = Map.prototype.entries;
  const setValues = Set.prototype.values;
  const dateTime = Date.prototype.getTime;
  const regExpSource = get(RegExp.prototype, 'source').get;
  const regExpFlags = get(RegExp.prototype, 'flags').get;
  const boolValue = Boolean.prototype.valueOf;
  const numValue = Number.prototype.valueOf;
  const strValue = String.prototype.valueOf;
  const bigValue = BigInt.prototype.valueOf;
  const maxWireSize = 0x7fffffff;
  const viewNames = ['Int8Array', 'Uint8Array', 'Uint8ClampedArray', 'Int16Array', 'Uint16Array', 'Int32Array', 'Uint32Array', 'Float32Array', 'Float64Array', 'DataView', 'Buffer', 'BigInt64Array', 'BigUint64Array'];
  const viewTypes = [Int8Array, Uint8Array, Uint8ClampedArray, Int16Array, Uint16Array, Int32Array, Uint32Array, Float32Array, Float64Array, DataView, Buffer, BigInt64Array, BigUint64Array];
  if (typeof Float16Array === 'function') {
    viewNames.push('Float16Array');
    viewTypes.push(Float16Array);
  }
  const errorSubtypes = [
    [NativeEvalError, 69],
    [NativeRangeError, 82],
    [NativeReferenceError, 70],
    [NativeSyntaxError, 83],
    [NativeTypeError, 84],
    [NativeURIError, 85],
  ];
  const errorSubtypeCtors = {
    69: NativeEvalError,
    82: NativeRangeError,
    70: NativeReferenceError,
    83: NativeSyntaxError,
    84: NativeTypeError,
    85: NativeURIError,
  };
  function unsupported(message) {
    const error = new NativeError(`Home v8 serialization: ${message}`);
    error.code = 'ERR_HOME_UNSUPPORTED';
    throw error;
  }
  function malformed() { throw new NativeError('Unable to deserialize cloned data'); }
  function bound(size) {
    if (!Number.isSafeInteger(size) || size < 0 || size > maxWireSize) malformed();
    return size;
  }
  function intrinsic(fn, value) {
    try { return { value: apply(fn, value, []) }; }
    catch { return null; }
  }
  function viewBytes(value) {
    if (!ArrayBuffer.isView(value)) return null;
    const data = intrinsic(dataLength, value);
    const buffer = apply(data ? dataBuffer : bufferOf, value, []);
    const offset = apply(data ? dataOffset : offsetOf, value, []);
    const length = data ? data.value : apply(lengthOf, value, []);
    return { bytes: new Bytes(buffer, offset, length), name: data ? 'DataView' : apply(tagOf, value, []) };
  }
  function encodeRegExpFlags(flags) {
    let bits = 0;
    for (let i = 0; i < flags.length; ++i) {
      const ch = flags.charCodeAt(i);
      if (ch === 103) bits |= 1;        // g
      else if (ch === 105) bits |= 2;   // i
      else if (ch === 109) bits |= 4;   // m
      else if (ch === 121) bits |= 8;   // y
      else if (ch === 117) bits |= 16;  // u
      else if (ch === 115) bits |= 32;  // s
      else if (ch === 100) bits |= 128; // d
      else if (ch === 118) bits |= 256; // v
    }
    return bits;
  }
  function decodeRegExpFlags(bits) {
    let flags = '';
    if (bits & 128) flags += 'd';
    if (bits & 1) flags += 'g';
    if (bits & 2) flags += 'i';
    if (bits & 4) flags += 'm';
    if (bits & 32) flags += 's';
    if (bits & 16) flags += 'u';
    if (bits & 256) flags += 'v';
    if (bits & 8) flags += 'y';
    return flags;
  }
  function isErrorValue(v) {
    if (v instanceof NativeError) return true;
    if (typeof NativeError.isError === 'function') {
      try { if (NativeError.isError(v)) return true; } catch {}
    }
    return apply(objToString, v, []) === '[object Error]';
  }
  const nativeV8Prim = typeof globalThis.__home_tool_v8_serialize_prim === 'function' ? globalThis.__home_tool_v8_serialize_prim : null;
  const bufProto = Buffer.prototype;
  function serialize(value) {
    if (value === undefined) {
      if (nativeV8Prim) return nativeV8Prim(bufProto, 0);
      const b = bufferAllocUnsafe(3);
      b[0] = 255; b[1] = 15; b[2] = 95;
      return b;
    }
    if (value === null) {
      if (nativeV8Prim) return nativeV8Prim(bufProto, 1);
      const b = bufferAllocUnsafe(3);
      b[0] = 255; b[1] = 15; b[2] = 48;
      return b;
    }
    if (typeof value === 'boolean') {
      if (nativeV8Prim) return nativeV8Prim(bufProto, value ? 2 : 3);
      const b = bufferAllocUnsafe(3);
      b[0] = 255; b[1] = 15; b[2] = value ? 84 : 70;
      return b;
    }
    if (typeof value === 'string') {
      const len = value.length;
      if (len === 0) {
        if (nativeV8Prim) return nativeV8Prim(bufProto, 4);
        const b = bufferAllocUnsafe(4);
        b[0] = 255; b[1] = 15; b[2] = 34; b[3] = 0;
        return b;
      }
      if (len <= 127) {
        let wide = false;
        for (let i = 0; i < len; ++i) {
          if (value.charCodeAt(i) > 255) { wide = true; break; }
        }
        if (!wide) {
          const b = bufferAllocUnsafe(4 + len);
          b[0] = 255; b[1] = 15; b[2] = 34; b[3] = len;
          for (let i = 0; i < len; ++i) b[4 + i] = value.charCodeAt(i);
          return b;
        }
      }
    }
    return serializeComplex(value);
  }
  function serializeComplex(value) {
    let bytes = new Bytes(128), used = 0;
    const refs = new NativeMap();
    function reserve(count) {
      const size = bound(used + count);
      if (size <= bytes.length) return;
      const nextLen = Math.min(maxWireSize, Math.max(size, bytes.length * 2));
      const next = new Bytes(nextLen);
      next.set(bytes.subarray(0, used));
      bytes = next;
    }
    function byte(n) { reserve(1); bytes[used++] = n; }
    function uint(n) {
      do { const rest = Math.floor(n / 128); byte(n % 128 + (rest ? 128 : 0)); n = rest; } while (n);
    }
    function double(n) { reserve(8); apply(writeDouble, new View(bytes.buffer), [used, n, true]); used += 8; }
    function raw(data) { reserve(data.length); bytes.set(data, used); used += data.length; }
    function string(s) {
      let wide = false;
      for (let i = 0; i < s.length; ++i) if (s.charCodeAt(i) > 255) { wide = true; break; }
      const size = bound(s.length * (wide ? 2 : 1));
      // V8 requires the raw UTF-16 payload to start at an even offset.
      let width = 1, n = size;
      while (n >= 128) { ++width; n = Math.floor(n / 128); }
      if (wide && (used + 1 + width) % 2) byte(0);
      byte(wide ? 99 : 34); uint(size); reserve(size);
      for (let i = 0; i < s.length; ++i) { const c = s.charCodeAt(i); bytes[used++] = c & 255; if (wide) bytes[used++] = c >>> 8; }
    }
    function bigint(n) {
      const negative = n < 0n; if (negative) n = -n;
      const parts = [];
      while (n) { parts.push(Number(n & 255n)); n >>= 8n; }
      while (parts.length % 8) parts.push(0);
      uint(parts.length * 2 + (negative ? 1 : 0)); raw(new Bytes(parts));
    }
    function properties(object) {
      let written = 0;
      for (const key of keys(object)) {
        // Snapshot the keys, but a prior getter may delete a later own key.
        if (!own(object, key)) continue;
        const v = object[key]; string(key); write(v); ++written;
      }
      return written;
    }
    function write(v) {
      if (v === undefined) { byte(95); return; }
      if (v === null) { byte(48); return; }
      if (typeof v === 'boolean') { byte(v ? 84 : 70); return; }
      if (typeof v === 'string') { string(v); return; }
      if (typeof v === 'bigint') { byte(90); bigint(v); return; }
      if (typeof v === 'number') {
        if (Number.isInteger(v) && v >= -2147483648 && v <= 2147483647 && !Object.is(v, -0)) { byte(73); uint(v < 0 ? -v * 2 - 1 : v * 2); }
        else { byte(78); double(v); }
        return;
      }
      if (typeof v !== 'object') unsupported('functions and symbols cannot be cloned');
      if (typeof isProxy === 'function' && isProxy(v)) unsupported('proxies cannot be cloned');
      if (typeof isPromise === 'function' && isPromise(v)) unsupported('promises cannot be cloned');
      if (apply(mapHas, refs, [v])) { byte(94); uint(apply(mapGet, refs, [v])); return; }
      apply(mapSet, refs, [v, apply(mapSize, refs, [])]);
      const view = viewBytes(v);
      if (view) {
        const type = isBuffer(v) ? 10 : viewNames.indexOf(view.name);
        if (type < 0) unsupported('unsupported binary view');
        byte(92); uint(type); uint(bound(view.bytes.length)); raw(view.bytes); return;
      }
      const buffer = intrinsic(rawLength, v);
      if (buffer) {
        if (resizable && apply(resizable.get, v, [])) {
          const maxLen = maxByteLength ? apply(maxByteLength.get, v, []) : buffer.value;
          byte(126); uint(bound(buffer.value)); uint(bound(maxLen)); raw(new Bytes(v)); return;
        }
        byte(66); uint(bound(buffer.value)); raw(new Bytes(v)); return;
      }
      const date = intrinsic(dateTime, v);
      if (date) { byte(68); double(date.value); return; }
      if (v !== NativeRegExp.prototype) {
        const re = intrinsic(regExpSource, v);
        if (re) {
          byte(82); string(re.value); uint(encodeRegExpFlags(apply(regExpFlags, v, []))); return;
        }
      }
      const boxedBool = intrinsic(boolValue, v);
      if (boxedBool) { byte(boxedBool.value ? 121 : 120); return; }
      const boxedNum = intrinsic(numValue, v);
      if (boxedNum) { byte(110); double(boxedNum.value); return; }
      const boxedStr = intrinsic(strValue, v);
      if (boxedStr) { byte(115); string(boxedStr.value); return; }
      const boxedBig = intrinsic(bigValue, v);
      if (boxedBig) { byte(122); bigint(boxedBig.value); return; }
      if (isErrorValue(v)) {
        byte(114);
        for (let i = 0; i < errorSubtypes.length; ++i) {
          if (v instanceof errorSubtypes[i][0]) { byte(errorSubtypes[i][1]); break; }
        }
        if (own(v, 'message') && typeof v.message === 'string') { byte(109); string(v.message); }
        const stk = v.stack;
        if (typeof stk === 'string') { byte(115); string(stk); }
        if (own(v, 'cause')) { byte(99); write(v.cause); }
        byte(46);
        return;
      }
      const map = intrinsic(mapSize, v);
      if (map) {
        // V8 snapshots entries before serializing getters in their values.
        const snapshot = arrayFrom(apply(mapEntries, v, []));
        byte(59); for (const pair of snapshot) { write(pair[0]); write(pair[1]); }
        byte(58); uint(snapshot.length * 2); return;
      }
      const set = intrinsic(setSize, v);
      if (set) {
        const snapshot = arrayFrom(apply(setValues, v, []));
        byte(39); for (const item of snapshot) { write(item); }
        byte(44); uint(snapshot.length); return;
      }
      // Basic system JSC has no trap-free proxy inspection. Refuse ordinary
      // containers there rather than running proxy traps or claiming a clone.
      if (typeof isProxy !== 'function') unsupported('ordinary containers require native proxy brand inspection');
      if (intrinsic(WeakMap.prototype.has, v) || intrinsic(WeakSet.prototype.has, v)) unsupported('weak collections cannot be cloned');
      if (isArray(v)) {
        const length = v.length;
        if (length > 64 && own(v, '0') && own(v, String(length - 1))) {
          byte(65); uint(length);
          for (let i = 0; i < length; ++i) {
            if (own(v, i)) write(v[i]);
            else byte(45);
          }
          let extra = 0;
          for (const key of keys(v)) {
            if (!own(v, key)) continue;
            const idx = Number(key);
            if (Number.isInteger(idx) && idx >= 0 && idx < length && String(idx) === key) continue;
            string(key); write(v[key]); ++extra;
          }
          byte(36); uint(extra); uint(length);
        } else {
          byte(97); uint(length); const written = properties(v); byte(64); uint(written); uint(length);
        }
      }
      else { byte(111); const written = properties(v); byte(123); uint(written); }
    }
    byte(255); uint(15); write(value);
    return apply(bufferFrom, Buffer, [bytes.subarray(0, used)]);
  }
  function deserialize(input) {
    const view = viewBytes(input);
    if (!view) { const error = new NativeTypeError('deserialize requires a Buffer, TypedArray or DataView'); error.code = 'ERR_INVALID_ARG_TYPE'; throw error; }
    const bytes = view.bytes; bound(bytes.length);
    let at = 0;
    const refs = [];
    function need(size) { if (!Number.isSafeInteger(size) || size < 0 || size > bytes.length - at) malformed(); }
    function byte() { need(1); return bytes[at++]; }
    function uint() {
      let n = 0, factor = 1;
      for (let i = 0; i < 5; ++i) { const b = byte(); if (i === 4 && b > 15) malformed(); n += (b & 127) * factor; if (!(b & 128)) return n; factor *= 128; }
      malformed();
    }
    function double() { need(8); const n = apply(readDouble, new View(bytes.buffer, bytes.byteOffset + at, 8), [0, true]); at += 8; return n; }
    function raw(size) { need(size); const data = bytes.slice(at, at + size); at += size; return data; }
    function tag() { let n = byte(); while (n === 0) n = byte(); return n; }
    function peek() { const saved = at, n = tag(); at = saved; return n; }
    function ref(value) { refs.push(value); return value; }
    function string(size, wide) {
      need(size); if (wide && size % 2) malformed();
      const pieces = [];
      for (let end = at + size; at < end;) {
        const chunk = [];
        while (chunk.length < 4096 && at < end) { let c = bytes[at++]; if (wide) c |= bytes[at++] << 8; chunk.push(c); }
        pieces.push(String.fromCharCode(...chunk));
      }
      return pieces.join('');
    }
    function bigint() {
      const flags = uint(), size = flags >>> 1; need(size);
      let n = 0n;
      for (let i = size - 1; i >= 0; --i) n = (n << 8n) | BigInt(bytes[at + i]);
      at += size; return flags & 1 ? -n : n;
    }
    function property(object) {
      const key = read();
      if (typeof key !== 'string' && typeof key !== 'number') malformed();
      if (isArray(object) && key === 'length') malformed();
      const index = Number(key);
      if (isArray(object) && Number.isInteger(index) && index >= 0 && index < 0xffffffff && String(index) === String(key) && index >= object.length) malformed();
      const value = read();
      define(object, key, { value, writable: true, enumerable: true, configurable: true });
    }
    function read() {
      const t = tag();
      if (t === 95) return undefined;
      if (t === 48) return null;
      if (t === 84 || t === 70) return t === 84;
      if (t === 73) { const n = uint(); return n % 2 ? -(n + 1) / 2 : n / 2; }
      if (t === 85) return uint();
      if (t === 78) return double();
      if (t === 90) return bigint();
      if (t === 34 || t === 99) return string(uint(), t === 99);
      if (t === 94) { const id = uint(); if (id >= refs.length) malformed(); return refs[id]; }
      if (t === 68) return ref(new NativeDate(double()));
      if (t === 66) return ref(raw(uint()).buffer);
      if (t === 126) {
        const byteLen = uint(), maxLen = uint();
        if (maxLen < byteLen) malformed();
        const data = raw(byteLen);
        let ab;
        try { ab = new NativeArrayBuffer(byteLen, { maxByteLength: maxLen }); }
        catch { ab = new NativeArrayBuffer(byteLen); }
        new Bytes(ab).set(data);
        return ref(ab);
      }
      if (t === 82) {
        const source = read();
        if (typeof source !== 'string') malformed();
        const flags = decodeRegExpFlags(uint());
        return ref(new NativeRegExp(source, flags));
      }
      if (t === 121 || t === 120) return ref(new NativeBoolean(t === 121));
      if (t === 110) return ref(new NativeNumber(double()));
      if (t === 115) {
        const s = read();
        if (typeof s !== 'string') malformed();
        return ref(new NativeString(s));
      }
      if (t === 122) return ref(NativeObject(bigint()));
      if (t === 114) {
        let Ctor = NativeError;
        const first = peek();
        if (own(errorSubtypeCtors, first)) { tag(); Ctor = errorSubtypeCtors[first]; }
        const err = ref(new Ctor());
        while (true) {
          const sub = tag();
          if (sub === 46) break;
          if (sub === 109) {
            const msg = read();
            if (typeof msg !== 'string') malformed();
            define(err, 'message', { value: msg, writable: true, enumerable: false, configurable: true });
          } else if (sub === 115) {
            const stk = read();
            if (typeof stk !== 'string') malformed();
            define(err, 'stack', { value: stk, writable: true, enumerable: false, configurable: true });
          } else if (sub === 99) {
            const cause = read();
            define(err, 'cause', { value: cause, writable: true, enumerable: false, configurable: true });
          } else {
            malformed();
          }
        }
        return err;
      }
      if (t === 92) {
        const type = uint(), size = uint(), ctor = viewTypes[type];
        if (!ctor) unsupported('unsupported host view tag');
        const width = ctor.BYTES_PER_ELEMENT || 1; if (size % width) malformed();
        const data = raw(size);
        return ref(type === 10 ? apply(bufferFrom, Buffer, [data]) : type === 9 ? new View(data.buffer) : new ctor(data.buffer));
      }
      if (t === 111 || t === 97 || t === 65) {
        const length = t === 111 ? 0 : uint();
        const object = ref(t === 111 ? {} : new NativeArray(length));
        if (t === 65) for (let i = 0; i < length; ++i) { if (peek() === 45) { tag(); continue; } object[i] = read(); }
        let properties = 0; const end = t === 111 ? 123 : t === 97 ? 64 : 36;
        while (peek() !== end) { property(object); ++properties; }
        tag(); if (uint() !== properties) malformed();
        if (t !== 111 && (uint() !== length || object.length !== length)) malformed();
        return object;
      }
      if (t === 59 || t === 39) {
        const map = t === 59, object = ref(map ? new NativeMap() : new NativeSet()); let size = 0;
        while (peek() !== (map ? 58 : 44)) { const key = read(); if (map) apply(mapSet, object, [key, read()]); else apply(setAdd, object, [key]); size += map ? 2 : 1; }
        tag(); if (uint() !== size) malformed(); return object;
      }
      unsupported(`wire tag ${t} is not implemented`);
    }
    if (byte() !== 255) malformed();
    if (uint() !== 15) unsupported('only V8 wire version 15 is implemented');
    return read();
  }
  return { serialize, deserialize };
};
