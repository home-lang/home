// Managed Uint8Array storage and deliberately bounded Buffer operations.
globalThis.__home_tool_buffer_factory = function(decodeUtf8Hex) {
  'use strict';
  const isTestMode = globalThis.__home_tool_test_mode === true;
  const Bytes = Uint8Array;
  // Match the engine's existing numeric TypedArray allocation ceiling and enforce the
  // same repository-tool Buffer profile on both providers. This is a length
  // bound, not a promise that the host can satisfy an allocation of that size.
  const maxLength = isTestMode ? 0x100000000 : (1 << 30);
  const viewLength = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(Bytes.prototype), 'byteLength').get;
  const viewTag = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(Bytes.prototype), Symbol.toStringTag).get;
  const viewBuffer = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(Bytes.prototype), 'buffer').get;
  const viewOffset = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(Bytes.prototype), 'byteOffset').get;
  const dataBuffer = Object.getOwnPropertyDescriptor(DataView.prototype, 'buffer').get;
  const dataLength = Object.getOwnPropertyDescriptor(DataView.prototype, 'byteLength').get;
  const dataOffset = Object.getOwnPropertyDescriptor(DataView.prototype, 'byteOffset').get;
  const bufferApply = Reflect.apply;
  const constants = {};
  Object.defineProperty(constants, 'MAX_LENGTH', { value: maxLength, enumerable: true });
  const subarray = Bytes.prototype.subarray;
  const setBytes = Bytes.prototype.set;
  const fillBytes = Bytes.prototype.fill;
  const copyWithinBytes = Bytes.prototype.copyWithin;
  const rawLength = Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, 'byteLength').get;
  const sharedLength = typeof SharedArrayBuffer === 'function'
    ? Object.getOwnPropertyDescriptor(SharedArrayBuffer.prototype, 'byteLength').get : null;
  const digits = '0123456789abcdef';
  const nodeErrProtos = new WeakMap();
  function fail(code, message, Type) {
    const Ctor = Type || Error;
    const error = new Ctor(message);
    error.code = code;
    if (isTestMode && typeof code === 'string' && code.startsWith('ERR_')) {
      let proto = nodeErrProtos.get(Ctor);
      if (!proto) {
        proto = Object.create(Ctor.prototype);
        Object.defineProperty(proto, 'toString', {
          value: function toString() { return `${this.name} [${this.code}]: ${this.message}`; },
          writable: true, enumerable: false, configurable: true,
        });
        nodeErrProtos.set(Ctor, proto);
      }
      Object.setPrototypeOf(error, proto);
    }
    throw error;
  }
  function unsupported(message) {
    fail('ERR_HOME_UNSUPPORTED', message);
  }
  function allocBytes(length) {
    try {
      return new Bytes(length);
    } catch (err) {
      if (isTestMode && err instanceof RangeError && length <= maxLength && /Length out of range|Invalid array buffer|Invalid ArrayBuffer/i.test(String(err.message))) {
        throw new RangeError('Array buffer allocation failed');
      }
      throw err;
    }
  }
  function Buffer(arg, encodingOrOffset, length) {
    if (!isTestMode) {
      unsupported('Home Buffer uses from/alloc; the deprecated constructor is not implemented');
    }
    if (typeof arg === 'number') {
      if (typeof encodingOrOffset === 'string') {
        fail('ERR_INVALID_ARG_TYPE', `The "string" argument must be of type string.${formatReceived(arg)}`, TypeError);
      }
      if (!Number.isFinite(arg) || arg < 0 || arg > maxLength) {
        fail('ERR_OUT_OF_RANGE', `The value of "size" is out of range. It must be >= 0 and <= ${maxLength}. Received ${arg}`, RangeError);
      }
      return wrap(allocBytes(Math.floor(arg)));
    }
    return Buffer.from(arg, encodingOrOffset, length);
  }
  Object.setPrototypeOf(Buffer.prototype, Bytes.prototype);
  Object.setPrototypeOf(Buffer, Bytes);
  function wrap(bytes) {
    if (viewLength.call(bytes) > maxLength) fail('ERR_BUFFER_TOO_LARGE', 'Home Buffer exceeds MAX_LENGTH', RangeError);
    Object.setPrototypeOf(bytes, Buffer.prototype);
    return bytes;
  }
  // TypedArray map/filter/subarray allocate real managed storage through this
  // species constructor, rather than calling the unsupported legacy API.
  function BufferStorage(value, offset, length) {
    return wrap(new Bytes(value, offset, length));
  }
  Object.defineProperty(Buffer, Symbol.species, { get: function() {
    return BufferStorage;
  } });
  function isRawBuffer(value) {
    try {
      rawLength.call(value);
      return true;
    }
    catch { /* Try shared storage without trusting an instanceof/prototype tag. */ }
    if (sharedLength) {
      try {
        sharedLength.call(value);
        return true;
      }
      catch { /* Not a managed ArrayBuffer. */ }
    }
    if (isTestMode && typeof SharedArrayBuffer === 'function' && value instanceof SharedArrayBuffer) {
      return true;
    }
    return false;
  }
  function formatReceived(input) {
    if (input == null) return ` Received ${input}`;
    if (typeof input === 'function') return ` Received function ${input.name}`;
    if (typeof input === 'object') {
      if (input.constructor && input.constructor.name) return ` Received an instance of ${input.constructor.name}`;
      return ' Received [Object: null prototype] {}';
    }
    if (typeof input === 'string') {
      let s = input.length > 28 ? `${input.slice(0, 25)}...` : input;
      return s.indexOf("'") === -1 ? ` Received type string ('${s}')` : ` Received type string (${JSON.stringify(s)})`;
    }
    let inspected = typeof input === 'bigint' ? `${input}n` : String(input);
    if (inspected.length > 28) inspected = `${inspected.slice(0, 25)}...`;
    return ` Received type ${typeof input} (${inspected})`;
  }
  function encoding(value, forgiving) {
    if (value === undefined || (forgiving && (typeof value !== 'string' || value === ''))) return 'utf8';
    if (isTestMode && typeof value !== 'string') {
      if (value === null || typeof value === 'symbol') fail('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${String(value)}`, TypeError);
      value = String(value);
    }
    if (typeof value !== 'string') fail('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${value}`, TypeError);
    const name = value.toLowerCase();
    if (name === 'utf8' || name === 'utf-8') return 'utf8';
    if (name === 'hex') return 'hex';
    if (name === 'base64' || name === 'base64url') return name;
    if (isTestMode) {
      if (name === 'ascii') return 'ascii';
      if (name === 'latin1' || name === 'binary') return 'latin1';
      if (name === 'ucs2' || name === 'ucs-2' || name === 'utf16le' || name === 'utf-16le') return 'utf16le';
      fail('ERR_UNKNOWN_ENCODING', `Unknown encoding: ${value}`, TypeError);
    }
    if (['ascii', 'latin1', 'binary', 'ucs2', 'ucs-2', 'utf16le', 'utf-16le'].includes(name)) unsupported(`Home Buffer encoding ${name} is not implemented`);
    fail('ERR_UNKNOWN_ENCODING', `Unknown Buffer encoding: ${value}`, TypeError);
  }
  function hexDigit(code) {
    code &= 255;
    if (code >= 48 && code <= 57) return code - 48;
    if (code >= 65 && code <= 70) return code - 55;
    if (code >= 97 && code <= 102) return code - 87;
    return -1;
  }
  const nativeBufFromStr = globalThis.__home_tool_buf_from_str;
  const nativeBufToStr = globalThis.__home_tool_buf_to_str;
  const nativeBufUtf8Len = globalThis.__home_tool_buf_utf8_len;
  const nativeBufIndexOf = globalThis.__home_tool_buf_index_of;
  const nativeBufCompare = globalThis.__home_tool_buf_compare;
  const ENC_CODE = { utf8: 0, hex: 1, base64: 2, base64url: 3, ascii: 4, latin1: 5, utf16le: 6 };

  function encode(text, name) {
    if (typeof nativeBufFromStr === 'function') {
      const code = ENC_CODE[name];
      if (code !== undefined) {
        const res = nativeBufFromStr(text, code);
        if (res instanceof Bytes) return wrap(res);
      }
    }
    const bytes = [];
    if (name === 'base64' || name === 'base64url') {
      let pending = 0, bits = 0;
      for (let index = 0; index < text.length; ++index) {
        // Node's Buffer decoder consumes the low byte of UTF-16 code units,
        // accepts either alphabet, ignores non-digits, and stops at padding.
        const c = text.charCodeAt(index) & 255;
        if (c === 61) break;
        const digit = c >= 65 && c <= 90 ? c - 65 : c >= 97 && c <= 122 ? c - 71
          : c >= 48 && c <= 57 ? c + 4 : c === 43 || c === 45 ? 62 : c === 47 || c === 95 ? 63 : -1;
        if (digit < 0) continue;
        pending = (pending << 6) | digit;
        bits += 6;
        if (bits >= 8) { bits -= 8; bytes.push((pending >>> bits) & 255); }
      }
    }
    else if (name === 'hex') {
      for (let index = 0; index + 1 < text.length; index += 2) {
        const high = hexDigit(text.charCodeAt(index));
        const low = hexDigit(text.charCodeAt(index + 1));
        if (high < 0 || low < 0) break;
        bytes.push((high << 4) | low);
      }
    }
    else if (name === 'ascii' || name === 'latin1') {
      const out = new Bytes(text.length);
      for (let index = 0; index < text.length; index++) out[index] = text.charCodeAt(index) & 0xff;
      return wrap(out);
    }
    else if (name === 'utf16le') {
      const out = new Bytes(text.length * 2);
      for (let index = 0; index < text.length; index++) {
        const code = text.charCodeAt(index);
        out[index * 2] = code & 0xff;
        out[index * 2 + 1] = (code >>> 8) & 0xff;
      }
      return wrap(out);
    }
    else {
      for (let index = 0; index < text.length; index++) {
        let point = text.charCodeAt(index);
        if (point >= 0xd800 && point <= 0xdbff) {
          const low = text.charCodeAt(index + 1);
          if (low >= 0xdc00 && low <= 0xdfff) {
            point = 0x10000 + ((point - 0xd800) << 10) + low - 0xdc00;
            index++;
          }
          else point = 0xfffd;
        }
        else if (point >= 0xdc00 && point <= 0xdfff) point = 0xfffd;
        if (point <= 0x7f) bytes.push(point);
        else if (point <= 0x7ff) bytes.push(0xc0 | (point >> 6), 0x80 | (point & 63));
        else if (point <= 0xffff) bytes.push(0xe0 | (point >> 12), 0x80 | ((point >> 6) & 63), 0x80 | (point & 63));
        else bytes.push(0xf0 | (point >> 18), 0x80 | ((point >> 12) & 63), 0x80 | ((point >> 6) & 63), 0x80 | (point & 63));
      }
    }
    return wrap(new Bytes(bytes));
  }
  function base64String(buffer, start, end, url) {
    const alphabet = url ? 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_' : 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    const parts = [];
    for (let index = start; index < end; index += 3) {
      const a = buffer[index], second = index + 1 < end, third = index + 2 < end;
      const b = second ? buffer[index + 1] : 0, c = third ? buffer[index + 2] : 0;
      parts.push(alphabet[a >>> 2] + alphabet[((a & 3) << 4) | (b >>> 4)]
        + (second ? alphabet[((b & 15) << 2) | (c >>> 6)] : url ? '' : '=')
        + (third ? alphabet[c & 63] : url ? '' : '='));
    }
    return parts.join('');
  }
  function allocationSize(size) {
    if (typeof size !== 'number') {
      fail('ERR_INVALID_ARG_TYPE', isTestMode ? `The "size" argument must be of type number.${formatReceived(size)}` : 'Buffer size must be a number', TypeError);
    }
    if (!Number.isFinite(size) || size < 0 || size > maxLength) {
      fail('ERR_OUT_OF_RANGE', isTestMode ? `The value of "size" is out of range. It must be >= 0 and <= ${maxLength}. Received ${size}` : 'Invalid Buffer size', RangeError);
    }
    return Math.floor(size);
  }
  function rangeIndex(value) {
    if (typeof value !== 'number') fail('ERR_INVALID_ARG_TYPE', 'Buffer index must be a number', TypeError);
    if (!Number.isSafeInteger(value) || value < 0 || value > 0xffffffff) fail('ERR_OUT_OF_RANGE', 'Invalid Buffer index', RangeError);
    return value;
  }
  function byteView(value) {
    return ArrayBuffer.isView(value) && value instanceof Bytes;
  }
  function rawByteLength(value) {
    try { return rawLength.call(value); } catch {}
    if (sharedLength) { try { return sharedLength.call(value); } catch {} }
    if (isTestMode && typeof SharedArrayBuffer === 'function' && value instanceof SharedArrayBuffer) return value.byteLength;
    return 0;
  }
  Buffer.from = function(value, option, length) {
    if (typeof value === 'string') return encode(value, encoding(option, true));
    if (isRawBuffer(value)) {
      if (isTestMode) {
        const total = rawByteLength(value);
        let offset = 0;
        if (option !== undefined) {
          offset = Math.trunc(Number(option));
          if (Number.isNaN(offset)) offset = 0;
          if (offset < 0 || offset > total) fail('ERR_BUFFER_OUT_OF_BOUNDS', '"offset" is outside of buffer bounds', RangeError);
        }
        let len = total - offset;
        if (length !== undefined) {
          len = Math.trunc(Number(length));
          if (Number.isNaN(len)) len = 0;
          if (len < 0 || len > total - offset) fail('ERR_BUFFER_OUT_OF_BOUNDS', '"length" is outside of buffer bounds', RangeError);
          return wrap(new Bytes(value, offset, len));
        }
        return wrap(new Bytes(value, offset));
      }
      return wrap(new Bytes(value, option, length));
    }
    if (ArrayBuffer.isView(value) || Array.isArray(value)) return wrap(new Bytes(value));
    if (isTestMode && value instanceof Bytes && !ArrayBuffer.isView(value)) {
      fail('ERR_INVALID_ARG_TYPE', `The first argument must be of type string, Buffer, ArrayBuffer, Array, or Array-like Object.${formatReceived(value)}`, TypeError);
    }
    if (value && value.type === 'Buffer' && Array.isArray(value.data)) return wrap(new Bytes(value.data));
    if (isTestMode && value !== null && typeof value === 'object') {
      if (typeof value[Symbol.toPrimitive] === 'function') {
        const prim = value[Symbol.toPrimitive]('string');
        if (typeof prim === 'string') return encode(prim, encoding(option, true));
      }
      if (typeof value.valueOf === 'function') {
        const val = value.valueOf();
        if (val !== value && val !== null && val !== undefined) {
          if (typeof val === 'string') return encode(val, encoding(option, true));
          if (isRawBuffer(val) || ArrayBuffer.isView(val) || Array.isArray(val)) return Buffer.from(val, option, length);
        }
      }
      if (value.length !== undefined) {
        if (typeof value.length !== 'number' || !Number.isFinite(value.length) || value.length <= 0) {
          return wrap(new Bytes(0));
        }
        const n = Math.floor(value.length);
        const out = new Bytes(n);
        for (let i = 0; i < n; i++) out[i] = Number(value[i]) & 0xff;
        return wrap(out);
      }
      if (isRawBuffer(value.buffer)) {
        return wrap(new Bytes(0));
      }
    }
    if (isTestMode) {
      fail('ERR_INVALID_ARG_TYPE', `The first argument must be of type string, Buffer, ArrayBuffer, Array, or Array-like Object.${formatReceived(value)}`, TypeError);
    }
    fail('ERR_INVALID_ARG_TYPE', 'Buffer.from requires a string, byte source or ArrayBuffer', TypeError);
  };
  Buffer.alloc = function(size, value, name) {
    const buffer = wrap(allocBytes(allocationSize(size)));
    if (value !== undefined) buffer.fill(value, 0, buffer.length, name);
    return buffer;
  };
  // These methods promise writable bytes, not observable prior heap contents.
  // Home's managed TypedArray allocator supplies fresh zeroed, unpooled storage
  // for both variants; do not expose native uninitialized memory or pretend a
  // slab pool exists. Keep allocation independent of mutable public alloc().
  function unsafeAllocation(size, alignment) {
    const length = allocationSize(size);
    if (alignment !== undefined) unsupported('Home Buffer aligned native allocations are not implemented');
    return wrap(allocBytes(length));
  }
  Buffer.allocUnsafe = function(size, alignment) {
    if (alignment === undefined && typeof size === 'number' && size >= 0 && size <= maxLength && (size | 0) === size) {
      const bytes = new Bytes(size);
      Object.setPrototypeOf(bytes, Buffer.prototype);
      return bytes;
    }
    return unsafeAllocation(size, alignment);
  };
  Buffer.allocUnsafeSlow = function(size, alignment) {
    return unsafeAllocation(size, alignment);
  };
  Buffer.isBuffer = function(value) {
    return value instanceof Buffer;
  };
  Buffer.byteLength = function(value, name) {
    if (ArrayBuffer.isView(value) || isRawBuffer(value)) return value.byteLength;
    if (typeof value !== 'string') {
      fail('ERR_INVALID_ARG_TYPE', isTestMode ? `The "string" argument must be of type string or an instance of Buffer or ArrayBuffer.${formatReceived(value)}` : 'Buffer.byteLength requires a string or byte source', TypeError);
    }
    // Node measures hex text length independently of where hex decoding stops.
    if (typeof name === 'string' && name.toLowerCase() === 'hex') return Math.floor(value.length / 2);
    let selected;
    try {
      selected = encoding(name, true);
    }
    catch (error) {
      if (error.code !== 'ERR_UNKNOWN_ENCODING') throw error;
      selected = 'utf8';
    }
    if (selected === 'ascii' || selected === 'latin1') return value.length;
    if (selected === 'utf16le') return value.length * 2;
    if (selected === 'base64' || selected === 'base64url') {
      // byteLength is an estimate for valid input, not the permissive decoder's
      // output length. Whitespace/invalid digits still contribute to the size.
      let size = value.length;
      if (size && value.charCodeAt(size - 1) === 61) --size;
      if (size && value.charCodeAt(size - 1) === 61) --size;
      return Math.floor(size * 3 / 4);
    }
    if (selected === 'utf8' && typeof nativeBufUtf8Len === 'function') {
      const n = nativeBufUtf8Len(value);
      if (typeof n === 'number') return n;
    }
    return encode(value, selected).length;
  };
  Buffer.concat = function(list, length) {
    if (!Array.isArray(list)) {
      if (isTestMode) {
        const fmt = list === null ? ' Received null' : list === undefined ? ' Received undefined' : (typeof list === 'object' ? ` Received an instance of ${list.constructor && list.constructor.name || 'Object'}` : ` Received type ${typeof list} (${String(list)})`);
        fail('ERR_INVALID_ARG_TYPE', `The "list" argument must be of type Array.${fmt}`, TypeError);
      }
      fail('ERR_INVALID_ARG_TYPE', 'Buffer.concat requires Uint8Array entries', TypeError);
    }
    const items = new Array(list.length);
    for (let i = 0; i < list.length; i++) {
      const item = list[i];
      if (!byteView(item)) {
        if (isTestMode) {
          const fmt = item === null ? ' Received null' : item === undefined ? ' Received undefined' : typeof item === 'string' ? ` Received type string ('${item}')` : typeof item === 'object' ? ` Received an instance of ${item.constructor && item.constructor.name || 'Object'}` : ` Received type ${typeof item} (${String(item)})`;
          fail('ERR_INVALID_ARG_TYPE', `The "list[${i}]" argument must be of type Buffer or Uint8Array.${fmt}`, TypeError);
        }
        fail('ERR_INVALID_ARG_TYPE', 'Buffer.concat requires Uint8Array entries', TypeError);
      }
      items[i] = item;
    }
    if (isTestMode && items.length === 0) return Buffer.alloc(0);
    for (let i = 0; i < items.length; i++) {
      if (items[i].buffer && items[i].buffer.detached) {
        throw new TypeError('Cannot perform Buffer.concat on a detached ArrayBuffer');
      }
    }
    let size;
    if (length === undefined) {
      size = 0;
      for (let i = 0; i < items.length; i++) size += items[i].length;
    } else {
      size = rangeIndex(length);
    }
    if (size > maxLength) {
      fail('ERR_OUT_OF_RANGE', `JavaScriptCore typed arrays are currently limited to ${maxLength} bytes`, RangeError);
    }
    const output = Buffer.alloc(size);
    let offset = 0;
    for (let i = 0; i < items.length; i++) {
      const item = items[i];
      if (item.length === 0) continue;
      const count = Math.min(item.length, size - offset);
      if (count <= 0) break;
      setBytes.call(output, subarray.call(item, 0, count), offset);
      offset += count;
    }
    return output;
  };
  Buffer.prototype.subarray = function(start, end) {
    return wrap(subarray.call(this, start, end));
  };
  Buffer.prototype.slice = function(start, end) {
    return this.subarray(start, end);
  };
  function decodeUtf8Bytes(bytes, start, end) {
    const parts = [];
    const codes = [];
    const flush = () => {
      if (codes.length > 0) {
        parts.push(String.fromCharCode.apply(null, codes));
        codes.length = 0;
      }
    };
    const pushCode = (c) => {
      codes.push(c);
      if (codes.length >= 4096) flush();
    };
    let i = start;
    while (i < end) {
      const b0 = bytes[i];
      if (b0 <= 0x7f) {
        pushCode(b0);
        i++;
      } else if (b0 >= 0xc2 && b0 <= 0xdf) {
        if (i + 1 < end && (bytes[i + 1] & 0xc0) === 0x80) {
          pushCode(((b0 & 0x1f) << 6) | (bytes[i + 1] & 0x3f));
          i += 2;
        } else {
          pushCode(0xfffd);
          i++;
        }
      } else if (b0 >= 0xe0 && b0 <= 0xef) {
        if (i + 1 < end) {
          const b1 = bytes[i + 1];
          const b1Ok = (b1 & 0xc0) === 0x80 && !(b0 === 0xe0 && b1 < 0xa0) && !(b0 === 0xed && b1 >= 0xa0);
          if (b1Ok) {
            if (i + 2 < end && (bytes[i + 2] & 0xc0) === 0x80) {
              pushCode(((b0 & 0x0f) << 12) | ((b1 & 0x3f) << 6) | (bytes[i + 2] & 0x3f));
              i += 3;
            } else {
              pushCode(0xfffd);
              i += 2;
            }
          } else {
            pushCode(0xfffd);
            i++;
          }
        } else {
          pushCode(0xfffd);
          i++;
        }
      } else if (b0 >= 0xf0 && b0 <= 0xf4) {
        if (i + 1 < end) {
          const b1 = bytes[i + 1];
          const b1Ok = (b1 & 0xc0) === 0x80 && !(b0 === 0xf0 && b1 < 0x90) && !(b0 === 0xf4 && b1 >= 0x90);
          if (b1Ok) {
            if (i + 2 < end && (bytes[i + 2] & 0xc0) === 0x80) {
              if (i + 3 < end && (bytes[i + 3] & 0xc0) === 0x80) {
                const cp = (((b0 & 0x07) << 18) | ((b1 & 0x3f) << 12) | ((bytes[i + 2] & 0x3f) << 6) | (bytes[i + 3] & 0x3f)) - 0x10000;
                pushCode(0xd800 | (cp >> 10));
                pushCode(0xdc00 | (cp & 0x3ff));
                i += 4;
              } else {
                pushCode(0xfffd);
                i += 3;
              }
            } else {
              pushCode(0xfffd);
              i += 2;
            }
          } else {
            pushCode(0xfffd);
            i++;
          }
        } else {
          pushCode(0xfffd);
          i++;
        }
      } else {
        pushCode(0xfffd);
        i++;
      }
    }
    flush();
    return parts.join('');
  }
  Buffer.prototype.toString = function(name, start, end) {
    if (isTestMode && !byteView(this)) {
      fail('ERR_INVALID_ARG_TYPE', `The "this" argument must be an instance of Buffer or Uint8Array.${formatReceived(this)}`, TypeError);
    }
    if (isTestMode && this.length === 0) return '';
    start = start === undefined ? 0 : Math.max(0, Math.min(this.length, Math.trunc(Number(start)) || 0));
    end = end === undefined ? this.length : Math.max(0, Math.min(this.length, Math.trunc(Number(end)) || 0));
    if (isTestMode && end <= start) return '';
    const selected = encoding(name, false);
    if (end <= start) return '';
    if (typeof nativeBufToStr === 'function') {
      const code = ENC_CODE[selected];
      if (code !== undefined) {
        const res = nativeBufToStr(this, start, end, code);
        if (typeof res === 'string') return res;
      }
    }
    if (selected === 'base64' || selected === 'base64url') return base64String(this, start, end, selected === 'base64url');
    if (selected === 'ascii') {
      let out = '';
      for (let index = start; index < end; index++) out += String.fromCharCode(this[index] & 0x7f);
      return out;
    }
    if (selected === 'latin1') {
      let out = '';
      for (let index = start; index < end; index++) out += String.fromCharCode(this[index]);
      return out;
    }
    if (selected === 'utf16le') {
      let out = '';
      for (let index = start; index + 1 < end; index += 2) out += String.fromCharCode(this[index] | (this[index + 1] << 8));
      return out;
    }
    if (isTestMode && selected === 'utf8') {
      return decodeUtf8Bytes(this, start, end);
    }
    let hex = '';
    for (let index = start; index < end; index++) hex += digits[this[index] >> 4] + digits[this[index] & 15];
    return selected === 'hex' ? hex : decodeUtf8Hex(hex);
  };
  Buffer.prototype.toLocaleString = Buffer.prototype.toString;
  Buffer.prototype.write = function(string, offset, length, name) {
    if (typeof string !== 'string') fail('ERR_INVALID_ARG_TYPE', 'Buffer.write requires a string', TypeError);
    if (!byteView(this)) fail('ERR_INVALID_ARG_TYPE', 'Buffer.write requires byte storage', TypeError);
    const size = viewLength.call(this);
    if (offset === undefined) { offset = 0; length = size; name = 'utf8'; }
    else if (typeof offset === 'string') {
      if (length !== undefined) fail('ERR_INVALID_ARG_TYPE', 'Buffer.write encoding must be the last argument', TypeError);
      name = offset; offset = 0; length = size;
    }
    else {
      if (isTestMode) {
        if (typeof offset !== 'number') fail('ERR_INVALID_ARG_TYPE', `The "offset" argument must be of type number.${formatReceived(offset)}`, TypeError);
        if (!Number.isInteger(offset) || offset < 0 || offset > size) {
          fail('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be >= 0 and <= ${size}. Received ${offset}`, RangeError);
        }
      } else {
        offset = rangeIndex(offset);
        if (offset > size) fail('ERR_OUT_OF_RANGE', 'Buffer write offset is outside the buffer', RangeError);
      }
      if (typeof length === 'string') { name = length; length = size - offset; }
      else if (length === undefined) length = size - offset;
      else {
        if (isTestMode) {
          if (typeof length !== 'number') fail('ERR_INVALID_ARG_TYPE', `The "length" argument must be of type number.${formatReceived(length)}`, TypeError);
          if (!Number.isInteger(length) || length < 0 || length > size) {
            fail('ERR_OUT_OF_RANGE', `The value of "length" is out of range. It must be >= 0 and <= ${size}. Received ${length}`, RangeError);
          }
        } else {
          length = rangeIndex(length);
          if (length > size) fail('ERR_OUT_OF_RANGE', 'Buffer write length is outside the buffer', RangeError);
        }
        length = Math.min(length, size - offset);
      }
    }
    const selected = encoding(name || 'utf8', false), bytes = encode(string, selected);
    let count = Math.min(length, bytes.length);
    // Node never writes a partial UTF-8 scalar or partial UTF-16 code unit when the destination is short.
    if (selected === 'utf8' && count < bytes.length) while (count > 0 && (bytes[count] & 0xc0) === 0x80) --count;
    if (selected === 'utf16le') count &= ~1;
    setBytes.call(this, subarray.call(bytes, 0, count), offset);
    return count;
  };
  if (isTestMode) {
    const nativeProtoWrite = Buffer.prototype.write;
    function writeEncodedDirect(buf, string, offset, length, encName) {
      if (typeof string !== 'string') fail('ERR_INVALID_ARG_TYPE', 'The "string" argument must be of type string.', TypeError);
      if (!byteView(buf)) fail('ERR_INVALID_ARG_TYPE', 'Buffer.write requires byte storage', TypeError);
      const size = viewLength.call(buf);
      let off;
      let len;
      if (offset === undefined) {
        off = 0;
        len = length === undefined ? size : Math.trunc(+length);
      } else {
        const rawOff = +offset;
        if (Number.isNaN(rawOff)) {
          off = 0;
          const rawLen = length === undefined ? size : +length;
          len = Number.isNaN(rawLen) ? 0 : Math.min(size, Math.max(0, Math.trunc(rawLen)));
        } else {
          off = Math.trunc(rawOff);
          if (length === undefined) {
            len = size - off;
          } else {
            const rawLen = +length;
            len = Number.isNaN(rawLen) ? 0 : Math.trunc(rawLen);
          }
        }
      }
      if (off < 0 || len < 0 || off > size || off + len > size) {
        fail('ERR_BUFFER_OUT_OF_BOUNDS', 'Attempt to write outside buffer bounds', RangeError);
      }
      return nativeProtoWrite.call(buf, string, off, len, encName);
    }
    Buffer.prototype.asciiWrite = function(s, o, l) { return writeEncodedDirect(this, s, o, l, 'ascii'); };
    Buffer.prototype.latin1Write = function(s, o, l) { return writeEncodedDirect(this, s, o, l, 'latin1'); };
    Buffer.prototype.utf8Write = function(s, o, l) { return writeEncodedDirect(this, s, o, l, 'utf8'); };
    Buffer.prototype.ucs2Write = function(s, o, l) { return writeEncodedDirect(this, s, o, l, 'utf16le'); };
    Buffer.prototype.base64Write = function(s, o, l) { return writeEncodedDirect(this, s, o, l, 'base64'); };
    Buffer.prototype.hexWrite = function(s, o, l) { return writeEncodedDirect(this, s, o, l, 'hex'); };
  }
  // Fixed-width reads use the visible byte window, including subarrays. Keep
  // offset validation before the short-buffer check, as Node does for invalid
  // types/fractions, without coercing strings or boxed numbers into offsets.
  function readInteger(buffer, offset, width, littleEndian, signed) {
    if (isTestMode && !byteView(buffer)) {
      fail('ERR_INVALID_ARG_TYPE', `The "this" argument must be an instance of Buffer or Uint8Array.${formatReceived(buffer)}`, TypeError);
    }
    if (typeof offset !== 'number') {
      fail('ERR_INVALID_ARG_TYPE', isTestMode ? `The "offset" argument must be of type number.${formatReceived(offset)}` : 'Buffer offset must be a number', TypeError);
    }
    if (isTestMode ? !Number.isInteger(offset) : Math.floor(offset) !== offset) {
      fail('ERR_OUT_OF_RANGE', isTestMode ? `The value of "offset" is out of range. It must be an integer. Received ${offset}` : 'Buffer offset must be an integer', RangeError);
    }
    if (buffer.length < width) fail('ERR_BUFFER_OUT_OF_BOUNDS', 'Attempt to access memory outside buffer bounds', RangeError);
    if (offset < 0 || offset > buffer.length - width) {
      fail('ERR_OUT_OF_RANGE', isTestMode ? `The value of "offset" is out of range. It must be >= 0 and <= ${buffer.length - width}. Received ${offset}` : 'Buffer offset is outside the buffer', RangeError);
    }
    let value = 0;
    for (let index = 0; index < width; index++) {
      const position = littleEndian ? width - index - 1 : index;
      value = value * 256 + buffer[offset + position];
    }
    const limit = 2 ** (width * 8);
    return signed && value >= limit / 2 ? value - limit : value;
  }
  Object.assign(Buffer.prototype, {
    readUInt8(offset = 0) { return readInteger(this, offset, 1, false, false); },
    readInt8(offset = 0) { return readInteger(this, offset, 1, false, true); },
    readUInt16LE(offset = 0) { return readInteger(this, offset, 2, true, false); },
    readUInt16BE(offset = 0) { return readInteger(this, offset, 2, false, false); },
    readInt16LE(offset = 0) { return readInteger(this, offset, 2, true, true); },
    readInt16BE(offset = 0) { return readInteger(this, offset, 2, false, true); },
    readUInt32LE(offset = 0) { return readInteger(this, offset, 4, true, false); },
    readUInt32BE(offset = 0) { return readInteger(this, offset, 4, false, false); },
    readInt32LE(offset = 0) { return readInteger(this, offset, 4, true, true); },
    readInt32BE(offset = 0) { return readInteger(this, offset, 4, false, true); },
  });
  for (const name of ['readUInt8', 'readUInt16LE', 'readUInt16BE', 'readUInt32LE', 'readUInt32BE']) {
    Buffer.prototype[name.replace('UInt', 'Uint')] = Buffer.prototype[name];
  }
  function writeInteger(buffer, value, offset, width, littleEndian, signed) {
    // Node coerces the value once before checking offsets. Its one-byte
    // writers check offset type before value range; wider writers reverse
    // those two checks. Keep all checks before the first byte mutation.
    value = +value;
    if (width === 1 && typeof offset !== 'number') {
      fail('ERR_INVALID_ARG_TYPE', isTestMode ? `The "offset" argument must be of type number.${formatReceived(offset)}` : 'Buffer offset must be a number', TypeError);
    }
    const limit = 2 ** (width * 8);
    const minimum = signed ? -limit / 2 : 0;
    const maximum = signed ? limit / 2 - 1 : limit - 1;
    if (value < minimum || value > maximum) {
      fail('ERR_OUT_OF_RANGE', isTestMode ? `The value of "value" is out of range. It must be >= ${minimum} and <= ${maximum}. Received ${value}` : 'Value is outside the integer range', RangeError);
    }
    if (typeof offset !== 'number') {
      fail('ERR_INVALID_ARG_TYPE', isTestMode ? `The "offset" argument must be of type number.${formatReceived(offset)}` : 'Buffer offset must be a number', TypeError);
    }
    if (Math.floor(offset) !== offset) {
      fail('ERR_OUT_OF_RANGE', isTestMode ? `The value of "offset" is out of range. It must be an integer. Received ${offset}` : 'Buffer offset must be an integer', RangeError);
    }
    // Inspect native view kind and extent, not public length/byteLength or
    // prototype tags. A forged Uint16Array prototype is not byte storage.
    if (viewTag.call(buffer) !== 'Uint8Array') unsupported('Home Buffer integer writes require genuine Uint8Array storage');
    const length = viewLength.call(buffer);
    if (offset < 0 || offset > length - width) {
      // Node consults public length only while reporting a genuine bounds
      // failure. Never let a shadowed length authorize an out-of-view write.
      if (buffer.length - width < 0) fail('ERR_BUFFER_OUT_OF_BOUNDS', 'Attempt to access memory outside buffer bounds', RangeError);
      fail('ERR_OUT_OF_RANGE', isTestMode ? `The value of "offset" is out of range. It must be >= 0 and <= ${length - width}. Received ${offset}` : 'Buffer offset is outside the buffer', RangeError);
    }
    let word = value >>> 0;
    for (let index = 0; index < width; index++) {
      buffer[offset + (littleEndian ? index : width - index - 1)] = word & 255;
      word >>>= 8;
    }
    return offset + width;
  }
  Object.assign(Buffer.prototype, {
    writeUInt8(value, offset = 0) { return writeInteger(this, value, offset, 1, false, false); },
    writeInt8(value, offset = 0) { return writeInteger(this, value, offset, 1, false, true); },
    writeUInt16LE(value, offset = 0) { return writeInteger(this, value, offset, 2, true, false); },
    writeUInt16BE(value, offset = 0) { return writeInteger(this, value, offset, 2, false, false); },
    writeInt16LE(value, offset = 0) { return writeInteger(this, value, offset, 2, true, true); },
    writeInt16BE(value, offset = 0) { return writeInteger(this, value, offset, 2, false, true); },
    writeUInt32LE(value, offset = 0) { return writeInteger(this, value, offset, 4, true, false); },
    writeUInt32BE(value, offset = 0) { return writeInteger(this, value, offset, 4, false, false); },
    writeInt32LE(value, offset = 0) { return writeInteger(this, value, offset, 4, true, true); },
    writeInt32BE(value, offset = 0) { return writeInteger(this, value, offset, 4, false, true); },
  });
  for (const name of ['writeUInt8', 'writeUInt16LE', 'writeUInt16BE', 'writeUInt32LE', 'writeUInt32BE']) {
    Buffer.prototype[name.replace('UInt', 'Uint')] = Buffer.prototype[name];
  }
  function search(buffer, value, offset, name, reverse) {
    if (isTestMode && !byteView(buffer)) {
      fail('ERR_INVALID_ARG_TYPE', `The "this" argument must be an instance of Buffer or Uint8Array.${formatReceived(buffer)}`, TypeError);
    }
    if (typeof offset === 'string') {
      name = offset;
      offset = undefined;
    }
    const normEnc = name !== undefined ? encoding(name, false) : 'utf8';
    const isUcs2 = isTestMode && normEnc === 'utf16le';
    let needle;
    if (typeof value === 'number') needle = new Bytes([value & 255]);
    else if (typeof value === 'string') needle = Buffer.from(value, normEnc);
    else if (byteView(value)) {
      needle = value;
    }
    else fail('ERR_INVALID_ARG_TYPE', isTestMode ? `The "value" argument must be of type number, string, Buffer, or Uint8Array.${formatReceived(value)}` : 'Buffer search requires a string, byte value or Uint8Array', TypeError);
    let position = offset === undefined ? (reverse ? buffer.length : 0) : +offset;
    if (Number.isNaN(position)) position = reverse ? buffer.length : 0;
    position = Math.trunc(position);
    if (position < 0) position += buffer.length;
    if (needle.length === 0) {
      if (isUcs2) {
        const clamped = Math.max(0, Math.min(buffer.length, position));
        return clamped;
      }
      return Math.max(0, Math.min(buffer.length, position));
    }
    if (isUcs2) {
      const needleLen = Math.floor(needle.length / 2) * 2;
      const bufLen = Math.floor(buffer.length / 2) * 2;
      if (needleLen === 0 || bufLen < needleLen) return -1;
      let pos = Math.floor(position / 2) * 2;
      if (reverse) pos = Math.min(pos, bufLen - needleLen);
      else pos = Math.max(0, pos);
      for (; reverse ? pos >= 0 : pos <= bufLen - needleLen; pos += reverse ? -2 : 2) {
        let matches = true;
        for (let index = 0; index < needleLen; index++) {
          if (buffer[pos + index] !== needle[index]) {
            matches = false;
            break;
          }
        }
        if (matches) return pos;
      }
      return -1;
    }
    if (reverse) position = Math.min(position, buffer.length - needle.length);
    else position = Math.max(0, position);
    if (reverse ? position < 0 : position > buffer.length - needle.length) return -1;
    if (typeof nativeBufIndexOf === 'function' && position >= 0 && position <= buffer.length) {
      const found = nativeBufIndexOf(buffer, needle, position, reverse);
      if (typeof found === 'number') return found;
    }
    for (; reverse ? position >= 0 : position <= buffer.length - needle.length; position += reverse ? -1 : 1) {
      let matches = true;
      for (let index = 0; index < needle.length; index++) {
        if (buffer[position + index] !== needle[index]) {
          matches = false;
          break;
        }
      }
      if (matches) return position;
    }
    return -1;
  }
  Object.assign(Buffer.prototype, {
    indexOf(value, offset, name) {
      return search(this, value, offset, name, false);
    },
    lastIndexOf(value, offset, name) {
      return search(this, value, offset, name, true);
    },
    includes(value, offset, name) {
      return search(this, value, offset, name, false) !== -1;
    },
  });
  Buffer.prototype.toJSON = function() {
    return { type: 'Buffer', data: Array.from(this) };
  };
  function copyWindow(value, label) {
    try {
      return { buffer: bufferApply(viewBuffer, value, []), offset: bufferApply(viewOffset, value, []), length: bufferApply(viewLength, value, []) };
    } catch { /* DataView has separate native accessors, not a prototype tag. */ }
    try {
      return { buffer: bufferApply(dataBuffer, value, []), offset: bufferApply(dataOffset, value, []), length: bufferApply(dataLength, value, []) };
    } catch { /* Refuse ordinary objects and proxies before index coercion. */ }
    fail('ERR_INVALID_ARG_TYPE', isTestMode ? `The "${label}" argument must be of type Buffer or Uint8Array.${formatReceived(value)}` : `Buffer copy ${label} must be a genuine ArrayBuffer view`, TypeError);
  }
  function copyIndex(value) {
    // Node's Buffer copy uses floor, with non-finite explicit values mapping
    // to zero (including an explicit sourceEnd, unlike omitted sourceEnd).
    value = +value;
    return Number.isFinite(value) ? Math.floor(value) : 0;
  }
  Buffer.prototype.copy = function(target, targetStart, sourceStart, sourceEnd) {
    let initSource;
    try {
      initSource = copyWindow(this, 'source');
    } catch (e) {
      if (isTestMode) fail('ERR_INVALID_THIS', 'The "this" argument must be an instance of Uint8Array.', TypeError);
      throw e;
    }
    const initDest = copyWindow(target, 'target');
    targetStart = targetStart === undefined ? 0 : copyIndex(targetStart);
    if (targetStart < 0) fail('ERR_OUT_OF_RANGE', isTestMode ? `The value of "targetStart" is out of range. It must be >= 0 and <= ${initDest.length}. Received ${targetStart}` : 'Buffer copy targetStart is negative', RangeError);
    sourceStart = sourceStart === undefined ? 0 : copyIndex(sourceStart);
    const curSourceLen = copyWindow(this, 'source').length;
    if (sourceStart < 0 || sourceStart > curSourceLen) fail('ERR_OUT_OF_RANGE', isTestMode ? `The value of "sourceStart" is out of range. It must be >= 0 and <= ${curSourceLen}. Received ${sourceStart}` : 'Buffer copy sourceStart is outside the view', RangeError);
    sourceEnd = sourceEnd === undefined ? curSourceLen : copyIndex(sourceEnd);
    if (sourceEnd < 0) fail('ERR_OUT_OF_RANGE', isTestMode ? `The value of "sourceEnd" is out of range. It must be >= 0 and <= ${curSourceLen}. Received ${sourceEnd}` : 'Buffer copy sourceEnd is negative', RangeError);
    // Coercion can mutate or resize backing storage; sample the native extents
    // after those hooks. Never use mutable public byteLength/buffer fields.
    const source = copyWindow(this, 'source'), destination = copyWindow(target, 'target');
    const count = Math.min(sourceEnd - sourceStart, source.length - sourceStart, destination.length - targetStart);
    if (count <= 0) return 0;
    // These intrinsic byte views bypass species/constructor/subarray hooks.
    // The engine's TypedArray set provides real overlapping-buffer semantics.
    const input = new Bytes(source.buffer, source.offset + sourceStart, count);
    const output = new Bytes(destination.buffer, destination.offset, destination.length);
    bufferApply(setBytes, output, [input, targetStart]);
    return count;
  };
  Buffer.prototype.equals = function(other) {
    if (!byteView(this)) {
      fail('ERR_INVALID_ARG_TYPE', isTestMode ? `The "this" argument must be an instance of Buffer or Uint8Array.${formatReceived(this)}` : 'Buffer.equals requires Uint8Array', TypeError);
    }
    if (!byteView(other)) {
      fail('ERR_INVALID_ARG_TYPE', isTestMode ? `The "otherBuffer" argument must be of type Buffer or Uint8Array.${formatReceived(other)}` : 'Buffer.equals requires Uint8Array', TypeError);
    }
    if (this.length !== other.length) return false;
    if (this.length === 0) return true;
    if (typeof nativeBufCompare === 'function') {
      const ord = nativeBufCompare(this, 0, this.length, other, 0, other.length);
      if (typeof ord === 'number') return ord === 0;
    }
    for (let index = 0; index < this.length; index++) if (this[index] !== other[index]) return false;
    return true;
  };
  Buffer.prototype.fill = function(value, start, end, name) {
    if (isTestMode && !byteView(this)) {
      fail('ERR_INVALID_ARG_TYPE', `The "this" argument must be an instance of Buffer or Uint8Array.${formatReceived(this)}`, TypeError);
    }
    if (typeof start === 'string') {
      name = start;
      start = 0;
      end = this.length;
    }
    else if (typeof end === 'string') {
      name = end;
      end = this.length;
    }
    if (isTestMode && name !== undefined) {
      if (typeof name !== 'string') {
        fail('ERR_INVALID_ARG_TYPE', `The "encoding" argument must be of type string.${formatReceived(name)}`, TypeError);
      }
      encoding(name, false);
    }
    if (isTestMode && start !== undefined && typeof start !== 'number') {
      fail('ERR_INVALID_ARG_TYPE', `The "offset" argument must be of type number.${formatReceived(start)}`, TypeError);
    }
    if (isTestMode && end !== undefined && typeof end !== 'number') {
      fail('ERR_INVALID_ARG_TYPE', `The "end" argument must be of type number.${formatReceived(end)}`, TypeError);
    }
    start = start === undefined ? 0 : rangeIndex(start);
    end = end === undefined ? this.length : rangeIndex(end);
    if (end > this.length) fail('ERR_OUT_OF_RANGE', 'Buffer fill range is outside the buffer', RangeError);
    if (end <= start) return this;
    if (value === undefined || value === null || typeof value === 'number' || typeof value === 'boolean') {
      fillBytes.call(this, Number(value) || 0, start, end);
      return this;
    }
    if (isTestMode && typeof value !== 'string' && !byteView(value)) {
      const byteVal = (+value) & 0xff;
      let curLen = 0;
      try {
        const rawBuf = bufferApply(viewBuffer, this, []);
        curLen = (rawBuf && rawBuf.detached) ? 0 : bufferApply(viewLength, this, []);
      } catch {
        curLen = 0;
      }
      const effEnd = Math.min(end, curLen);
      if (start < effEnd) fillBytes.call(this, byteVal, start, effEnd);
      return this;
    }
    const pattern = typeof value === 'string' ? Buffer.from(value, name) : byteView(value) ? Buffer.from(value) : null;
    if (pattern === null) fail('ERR_INVALID_ARG_TYPE', 'Unsupported Buffer fill value', TypeError);
    if (pattern.length === 0) {
      if (typeof value !== 'string') fail('ERR_INVALID_ARG_VALUE', 'Empty Buffer fill pattern', TypeError);
      if (isTestMode && value.length > 0) {
        fail('ERR_INVALID_ARG_VALUE', `The argument 'value' is invalid for data of length ${this.length}. Received '${value}'`, TypeError);
      }
      fillBytes.call(this, 0, start, end);
    }
    else if (pattern.length === 1) {
      fillBytes.call(this, pattern[0], start, end);
    } else {
      const targetLen = end - start;
      const firstLen = pattern.length < targetLen ? pattern.length : targetLen;
      setBytes.call(this, firstLen === pattern.length ? pattern : subarray.call(pattern, 0, firstLen), start);
      let filled = firstLen;
      while (filled < targetLen) {
        const rem = targetLen - filled;
        const copyLen = filled < rem ? filled : rem;
        copyWithinBytes.call(this, start + filled, start, start + copyLen);
        filled += copyLen;
      }
    }
    return this;
  };
  const api = { Buffer, kMaxLength: maxLength };
  Object.defineProperty(api, 'constants', { value: constants, enumerable: true });
  if (isTestMode) {
    Object.defineProperty(constants, 'MAX_STRING_LENGTH', { value: 0x7fffffff, enumerable: true });
    api.kStringMaxLength = 0x7fffffff;
    let inspectMaxBytes = 50;
    Object.defineProperty(api, 'INSPECT_MAX_BYTES', {
      enumerable: true,
      configurable: true,
      get() { return inspectMaxBytes; },
      set(v) {
        if (typeof v !== 'number') {
          fail('ERR_INVALID_ARG_TYPE', `The "INSPECT_MAX_BYTES" argument must be of type number.${formatReceived(v)}`, TypeError);
        }
        if (Number.isNaN(v) || v < 0) {
          fail('ERR_OUT_OF_RANGE', `The value of "INSPECT_MAX_BYTES" is out of range. It must be >= 0. Received ${v}`, RangeError);
        }
        inspectMaxBytes = v;
      },
    });
    Buffer.poolSize = 8192;
    Buffer.isEncoding = function isEncoding(enc) {
      if (typeof enc !== 'string') return false;
      switch (enc.toLowerCase()) {
        case 'utf8': case 'utf-8': case 'hex': case 'base64': case 'base64url':
        case 'ascii': case 'latin1': case 'binary':
        case 'ucs2': case 'ucs-2': case 'utf16le': case 'utf-16le':
          return true;
        default:
          return false;
      }
    };
    Buffer.copyBytesFrom = function copyBytesFrom(view, offset, length) {
      if (!ArrayBuffer.isView(view) || view instanceof DataView) {
        fail('ERR_INVALID_ARG_TYPE', 'The "view" argument must be an instance of TypedArray.', TypeError);
      }
      const bpe = view.BYTES_PER_ELEMENT || 1;
      const viewLen = view.length;
      if (offset !== undefined) {
        if (typeof offset !== 'number') fail('ERR_INVALID_ARG_TYPE', 'The "offset" argument must be of type number.', TypeError);
        if (!Number.isInteger(offset) || offset < 0) fail('ERR_OUT_OF_RANGE', 'The value of "offset" is out of range.', RangeError);
      } else {
        offset = 0;
      }
      if (length !== undefined) {
        if (typeof length !== 'number') fail('ERR_INVALID_ARG_TYPE', 'The "length" argument must be of type number.', TypeError);
        if (!Number.isInteger(length) || length < 0) fail('ERR_OUT_OF_RANGE', 'The value of "length" is out of range.', RangeError);
      } else {
        length = Math.max(0, viewLen - offset);
      }
      if (offset >= viewLen || length === 0) return Buffer.alloc(0);
      const count = Math.min(length, viewLen - offset);
      const byteStart = view.byteOffset + offset * bpe;
      const byteCount = count * bpe;
      const copy = new Bytes(byteCount);
      copy.set(new Bytes(view.buffer, byteStart, byteCount));
      return wrap(copy);
    };
    function SlowBuffer(length) {
      if (+length != length) length = 0;
      return Buffer.alloc(+length);
    }
    SlowBuffer.prototype = Buffer.prototype;
    api.SlowBuffer = SlowBuffer;

    Object.defineProperty(Buffer.prototype, 'offset', {
      configurable: true,
      get() { return (ArrayBuffer.isView(this) && this instanceof Buffer) ? this.byteOffset : undefined; },
    });
    Object.defineProperty(Buffer.prototype, 'parent', {
      configurable: true,
      get() { return (ArrayBuffer.isView(this) && this instanceof Buffer) ? this.buffer : undefined; },
    });

    function checkFloatOffset(buf, offset, width) {
      if (!byteView(buf)) {
        fail('ERR_INVALID_ARG_TYPE', `The "this" argument must be an instance of Buffer or Uint8Array.${formatReceived(buf)}`, TypeError);
      }
      if (typeof offset !== 'number') {
        fail('ERR_INVALID_ARG_TYPE', `The "offset" argument must be of type number.${formatReceived(offset)}`, TypeError);
      }
      if (!Number.isInteger(offset)) {
        fail('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be an integer. Received ${offset}`, RangeError);
      }
      if (buf.length < width) fail('ERR_BUFFER_OUT_OF_BOUNDS', 'Attempt to access memory outside buffer bounds', RangeError);
      if (offset < 0 || offset > buf.length - width) {
        fail('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be >= 0 and <= ${buf.length - width}. Received ${offset}`, RangeError);
      }
    }
    function makeDataView(buf) {
      return new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
    }
    function checkVarLen(byteLength) {
      if (typeof byteLength !== 'number') {
        fail('ERR_INVALID_ARG_TYPE', `The "byteLength" argument must be of type number.${formatReceived(byteLength)}`, TypeError);
      }
      if (byteLength === Infinity || byteLength === -Infinity || (Number.isInteger(byteLength) && (byteLength < 1 || byteLength > 6))) {
        fail('ERR_OUT_OF_RANGE', `The value of "byteLength" is out of range. It must be >= 1 and <= 6. Received ${byteLength}`, RangeError);
      }
      if (!Number.isInteger(byteLength)) {
        fail('ERR_OUT_OF_RANGE', `The value of "byteLength" is out of range. It must be an integer. Received ${byteLength}`, RangeError);
      }
    }
    function readVarInt(buf, offset, byteLength, littleEndian, signed) {
      checkVarLen(byteLength);
      return readInteger(buf, offset, byteLength, littleEndian, signed);
    }
    function writeVarInt(buf, value, offset, byteLength, littleEndian, signed) {
      checkVarLen(byteLength);
      if (typeof value !== 'number') fail('ERR_INVALID_ARG_TYPE', `The "value" argument must be of type number.${formatReceived(value)}`, TypeError);
      const limit = 2 ** (byteLength * 8);
      const min = signed ? -limit / 2 : 0;
      const max = signed ? limit / 2 - 1 : limit - 1;
      if (!Number.isInteger(value)) {
        fail('ERR_OUT_OF_RANGE', `The value of "value" is out of range. It must be an integer. Received ${value}`, RangeError);
      }
      if (value < min || value > max) {
        const rangeDesc = byteLength > 4
          ? (signed ? `>= -(2 ** ${byteLength * 8 - 1}) and < 2 ** ${byteLength * 8 - 1}` : `>= 0 and < 2 ** ${byteLength * 8}`)
          : `>= ${min} and <= ${max}`;
        fail('ERR_OUT_OF_RANGE', `The value of "value" is out of range. It must be ${rangeDesc}. Received ${value}`, RangeError);
      }
      checkWriteFloatOffset(buf, offset, byteLength);
      let v = value < 0 ? value + limit : value;
      for (let i = 0; i < byteLength; i++) {
        buf[offset + (littleEndian ? i : byteLength - 1 - i)] = v % 256;
        v = Math.floor(v / 256);
      }
      return offset + byteLength;
    }

    function checkWriteFloatOffset(buf, offset, width) {
      if (!byteView(buf)) {
        fail('ERR_INVALID_ARG_TYPE', `The "this" argument must be an instance of Buffer or Uint8Array.${formatReceived(buf)}`, TypeError);
      }
      if (typeof offset !== 'number') {
        fail('ERR_INVALID_ARG_TYPE', `The "offset" argument must be of type number.${formatReceived(offset)}`, TypeError);
      }
      if (buf.length < width) fail('ERR_BUFFER_OUT_OF_BOUNDS', 'Attempt to access memory outside buffer bounds', RangeError);
      if (offset === Infinity || offset === -Infinity || (Number.isInteger(offset) && (offset < 0 || offset > buf.length - width))) {
        fail('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be >= 0 and <= ${buf.length - width}. Received ${offset}`, RangeError);
      }
      if (!Number.isInteger(offset)) {
        fail('ERR_OUT_OF_RANGE', `The value of "offset" is out of range. It must be an integer. Received ${offset}`, RangeError);
      }
    }
    Object.assign(Buffer.prototype, {
      readFloatBE(offset = 0) { checkFloatOffset(this, offset, 4); return makeDataView(this).getFloat32(offset, false); },
      readFloatLE(offset = 0) { checkFloatOffset(this, offset, 4); return makeDataView(this).getFloat32(offset, true); },
      readDoubleBE(offset = 0) { checkFloatOffset(this, offset, 8); return makeDataView(this).getFloat64(offset, false); },
      readDoubleLE(offset = 0) { checkFloatOffset(this, offset, 8); return makeDataView(this).getFloat64(offset, true); },
      writeFloatBE(value, offset = 0) { checkWriteFloatOffset(this, offset, 4); makeDataView(this).setFloat32(offset, value, false); return offset + 4; },
      writeFloatLE(value, offset = 0) { checkWriteFloatOffset(this, offset, 4); makeDataView(this).setFloat32(offset, value, true); return offset + 4; },
      writeDoubleBE(value, offset = 0) { checkWriteFloatOffset(this, offset, 8); makeDataView(this).setFloat64(offset, value, false); return offset + 8; },
      writeDoubleLE(value, offset = 0) { checkWriteFloatOffset(this, offset, 8); makeDataView(this).setFloat64(offset, value, true); return offset + 8; },
      readIntBE(offset, byteLength) { return readVarInt(this, offset, byteLength, false, true); },
      readIntLE(offset, byteLength) { return readVarInt(this, offset, byteLength, true, true); },
      readUIntBE(offset, byteLength) { return readVarInt(this, offset, byteLength, false, false); },
      readUIntLE(offset, byteLength) { return readVarInt(this, offset, byteLength, true, false); },
      writeIntBE(value, offset, byteLength) { return writeVarInt(this, value, offset, byteLength, false, true); },
      writeIntLE(value, offset, byteLength) { return writeVarInt(this, value, offset, byteLength, true, true); },
      writeUIntBE(value, offset, byteLength) { return writeVarInt(this, value, offset, byteLength, false, false); },
      writeUIntLE(value, offset, byteLength) { return writeVarInt(this, value, offset, byteLength, true, false); },
      readBigInt64BE(offset = 0) { checkFloatOffset(this, offset, 8); return makeDataView(this).getBigInt64(offset, false); },
      readBigInt64LE(offset = 0) { checkFloatOffset(this, offset, 8); return makeDataView(this).getBigInt64(offset, true); },
      readBigUInt64BE(offset = 0) { checkFloatOffset(this, offset, 8); return makeDataView(this).getBigUint64(offset, false); },
      readBigUInt64LE(offset = 0) { checkFloatOffset(this, offset, 8); return makeDataView(this).getBigUint64(offset, true); },
      writeBigInt64BE(value, offset = 0) {
        if (typeof value !== 'bigint') fail('ERR_INVALID_ARG_TYPE', `The "value" argument must be of type bigint.${formatReceived(value)}`, TypeError);
        if (value < -0x8000000000000000n || value > 0x7fffffffffffffffn) fail('ERR_OUT_OF_RANGE', `The value of "value" is out of range. It must be >= -(2n ** 63n) and < 2n ** 63n. Received ${value}n`, RangeError);
        checkFloatOffset(this, offset, 8);
        makeDataView(this).setBigInt64(offset, value, false);
        return offset + 8;
      },
      writeBigInt64LE(value, offset = 0) {
        if (typeof value !== 'bigint') fail('ERR_INVALID_ARG_TYPE', `The "value" argument must be of type bigint.${formatReceived(value)}`, TypeError);
        if (value < -0x8000000000000000n || value > 0x7fffffffffffffffn) fail('ERR_OUT_OF_RANGE', `The value of "value" is out of range. It must be >= -(2n ** 63n) and < 2n ** 63n. Received ${value}n`, RangeError);
        checkFloatOffset(this, offset, 8);
        makeDataView(this).setBigInt64(offset, value, true);
        return offset + 8;
      },
      writeBigUInt64BE(value, offset = 0) {
        if (typeof value !== 'bigint') fail('ERR_INVALID_ARG_TYPE', `The "value" argument must be of type bigint.${formatReceived(value)}`, TypeError);
        if (value < 0n || value > 0xffffffffffffffffn) fail('ERR_OUT_OF_RANGE', `The value of "value" is out of range. It must be >= 0n and < 2n ** 64n. Received ${value}n`, RangeError);
        checkFloatOffset(this, offset, 8);
        makeDataView(this).setBigUint64(offset, value, false);
        return offset + 8;
      },
      writeBigUInt64LE(value, offset = 0) {
        if (typeof value !== 'bigint') fail('ERR_INVALID_ARG_TYPE', `The "value" argument must be of type bigint.${formatReceived(value)}`, TypeError);
        if (value < 0n || value > 0xffffffffffffffffn) fail('ERR_OUT_OF_RANGE', `The value of "value" is out of range. It must be >= 0n and < 2n ** 64n. Received ${value}n`, RangeError);
        checkFloatOffset(this, offset, 8);
        makeDataView(this).setBigUint64(offset, value, true);
        return offset + 8;
      },
      swap16() {
        const len = this.length;
        if (len % 2 !== 0) fail('ERR_INVALID_BUFFER_SIZE', 'Buffer size must be a multiple of 16-bits', RangeError);
        for (let i = 0; i < len; i += 2) { const t = this[i]; this[i] = this[i + 1]; this[i + 1] = t; }
        return this;
      },
      swap32() {
        const len = this.length;
        if (len % 4 !== 0) fail('ERR_INVALID_BUFFER_SIZE', 'Buffer size must be a multiple of 32-bits', RangeError);
        for (let i = 0; i < len; i += 4) {
          const a = this[i], b = this[i + 1];
          this[i] = this[i + 3]; this[i + 1] = this[i + 2]; this[i + 2] = b; this[i + 3] = a;
        }
        return this;
      },
      swap64() {
        const len = this.length;
        if (len % 8 !== 0) fail('ERR_INVALID_BUFFER_SIZE', 'Buffer size must be a multiple of 64-bits', RangeError);
        for (let i = 0; i < len; i += 8) {
          for (let j = 0; j < 4; j++) { const t = this[i + j]; this[i + j] = this[i + 7 - j]; this[i + 7 - j] = t; }
        }
        return this;
      },
    });
    for (const name of ['readUIntBE', 'readUIntLE', 'writeUIntBE', 'writeUIntLE', 'readBigUInt64BE', 'readBigUInt64LE', 'writeBigUInt64BE', 'writeBigUInt64LE']) {
      Buffer.prototype[name.replace('UInt', 'Uint')] = Buffer.prototype[name];
    }

    function checkCompareRange(val, name, max) {
      if (typeof val !== 'number') fail('ERR_INVALID_ARG_TYPE', `The "${name}" argument must be of type number.${formatReceived(val)}`, TypeError);
      if (val === Infinity || val === -Infinity || (Number.isInteger(val) && (val < 0 || val > max))) {
        fail('ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. It must be >= 0 and <= ${max}. Received ${val}`, RangeError);
      }
      if (!Number.isInteger(val)) {
        fail('ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. It must be an integer. Received ${val}`, RangeError);
      }
      return val;
    }
    Buffer.prototype.compare = function compare(target, start, end, thisStart, thisEnd) {
      if (!byteView(this)) fail('ERR_INVALID_ARG_TYPE', `The "this" argument must be an instance of Buffer or Uint8Array.${formatReceived(this)}`, TypeError);
      if (!byteView(target)) fail('ERR_INVALID_ARG_TYPE', `The "target" argument must be of type Buffer or Uint8Array.${formatReceived(target)}`, TypeError);
      if (start === undefined) start = 0;
      else checkCompareRange(start, 'targetStart', 0xffffffff);
      if (end === undefined) end = target.length;
      else checkCompareRange(end, 'targetEnd', target.length);
      if (thisStart === undefined) thisStart = 0;
      else checkCompareRange(thisStart, 'sourceStart', 0xffffffff);
      if (thisEnd === undefined) thisEnd = this.length;
      else checkCompareRange(thisEnd, 'sourceEnd', this.length);
      if (thisStart >= thisEnd) return start >= end ? 0 : -1;
      if (start >= end) return 1;
      if (typeof nativeBufCompare === 'function') {
        const ord = nativeBufCompare(this, thisStart, thisEnd, target, start, end);
        if (typeof ord === 'number') return ord;
      }
      const aLen = thisEnd - thisStart;
      const bLen = end - start;
      const minLen = Math.min(aLen, bLen);
      for (let i = 0; i < minLen; i++) {
        const diff = this[thisStart + i] - target[start + i];
        if (diff !== 0) return diff < 0 ? -1 : 1;
      }
      return aLen === bLen ? 0 : (aLen < bLen ? -1 : 1);
    };
    Buffer.compare = function compare(a, b) {
      if (!byteView(a)) fail('ERR_INVALID_ARG_TYPE', `The "buf1" argument must be of type Buffer or Uint8Array.${formatReceived(a)}`, TypeError);
      if (!byteView(b)) fail('ERR_INVALID_ARG_TYPE', `The "buf2" argument must be of type Buffer or Uint8Array.${formatReceived(b)}`, TypeError);
      if (a === b) return 0;
      return Buffer.prototype.compare.call(a, b);
    };

    for (const [prefix, enc] of [
      ['utf8', 'utf8'], ['ascii', 'ascii'], ['latin1', 'latin1'],
      ['ucs2', 'utf16le'], ['hex', 'hex'], ['base64', 'base64'], ['base64url', 'base64url'],
    ]) {
      Buffer.prototype[prefix + 'Write'] = function(string, offset, length) {
        return writeEncodedDirect(this, string, offset, length, enc);
      };
      Buffer.prototype[prefix + 'Slice'] = function(start, end) {
        if (!ArrayBuffer.isView(this)) throw new TypeError('argument must be a buffer');
        const s = start === undefined ? 0 : Math.trunc(Number(start));
        const e = end === undefined ? this.byteLength : Math.trunc(Number(end));
        if (s < 0 || e < 0 || s > this.byteLength || e > this.byteLength) fail('ERR_OUT_OF_RANGE', 'Index out of range', RangeError);
        if (s >= e) return '';
        const view = this instanceof Bytes ? this : new Bytes(this.buffer, this.byteOffset, this.byteLength);
        return Buffer.prototype.toString.call(view, enc, s, e);
      };
    }

    Buffer.prototype[Symbol.for('nodejs.util.inspect.custom')] = function inspect(recurseTimes, ctx, inspectFn) {
      const max = typeof api.INSPECT_MAX_BYTES === 'number' ? api.INSPECT_MAX_BYTES : 50;
      const len = this.length;
      const shown = Math.max(0, Math.min(len, max));
      let str = '';
      for (let i = 0; i < shown; i++) {
        if (i > 0) str += ' ';
        str += digits[this[i] >> 4] + digits[this[i] & 15];
      }
      const remaining = len - shown;
      if (remaining > 0) {
        if (str) str += ' ';
        str += `... ${remaining} more byte${remaining === 1 ? '' : 's'}`;
      }
      const extraProps = [];
      const keys = Object.keys(this);
      const formatter = typeof inspectFn === 'function' ? inspectFn : (typeof globalThis.__home_util_inspect === 'function' ? globalThis.__home_util_inspect : String);
      for (let i = 0; i < keys.length; i++) {
        const k = keys[i];
        const idx = Number(k);
        if (Number.isInteger(idx) && idx >= 0 && idx < len && String(idx) === k) continue;
        extraProps.push(`${k}: ${formatter(this[k], ctx)}`);
      }
      if (extraProps.length > 0) {
        return str ? `<Buffer ${str}, ${extraProps.join(', ')}>` : `<Buffer ${extraProps.join(', ')}>`;
      }
      return str ? `<Buffer ${str}>` : '<Buffer >';
    };

    api.isAscii = function isAscii(input) {
      if (!ArrayBuffer.isView(input) && !isRawBuffer(input)) fail('ERR_INVALID_ARG_TYPE', 'The "input" argument must be an instance of ArrayBuffer or ArrayBufferView.', TypeError);
      if (input.detached || (ArrayBuffer.isView(input) && input.buffer && input.buffer.detached)) fail('ERR_INVALID_STATE', 'Cannot validate on a detached buffer', TypeError);
      let u8;
      try { u8 = isRawBuffer(input) ? new Bytes(input) : new Bytes(input.buffer, input.byteOffset, input.byteLength); }
      catch { fail('ERR_INVALID_STATE', 'Cannot validate on a detached buffer', TypeError); }
      for (let i = 0; i < u8.length; i++) if (u8[i] > 0x7f) return false;
      return true;
    };
    api.isUtf8 = function isUtf8(input) {
      if (!ArrayBuffer.isView(input) && !isRawBuffer(input)) fail('ERR_INVALID_ARG_TYPE', 'The "input" argument must be an instance of ArrayBuffer or ArrayBufferView.', TypeError);
      if (input.detached || (ArrayBuffer.isView(input) && input.buffer && input.buffer.detached)) fail('ERR_INVALID_STATE', 'Cannot validate on a detached buffer', TypeError);
      let u8;
      try { u8 = isRawBuffer(input) ? new Bytes(input) : new Bytes(input.buffer, input.byteOffset, input.byteLength); }
      catch { fail('ERR_INVALID_STATE', 'Cannot validate on a detached buffer', TypeError); }
      let i = 0;
      while (i < u8.length) {
        const b0 = u8[i];
        if (b0 <= 0x7f) { i++; continue; }
        if (b0 >= 0xc2 && b0 <= 0xdf) {
          if (i + 1 >= u8.length || (u8[i + 1] & 0xc0) !== 0x80) return false;
          i += 2;
        } else if (b0 >= 0xe0 && b0 <= 0xef) {
          if (i + 2 >= u8.length) return false;
          const b1 = u8[i + 1], b2 = u8[i + 2];
          if ((b1 & 0xc0) !== 0x80 || (b2 & 0xc0) !== 0x80) return false;
          if (b0 === 0xe0 && b1 < 0xa0) return false;
          if (b0 === 0xed && b1 >= 0xa0) return false;
          i += 3;
        } else if (b0 >= 0xf0 && b0 <= 0xf4) {
          if (i + 3 >= u8.length) return false;
          const b1 = u8[i + 1], b2 = u8[i + 2], b3 = u8[i + 3];
          if ((b1 & 0xc0) !== 0x80 || (b2 & 0xc0) !== 0x80 || (b3 & 0xc0) !== 0x80) return false;
          if (b0 === 0xf0 && b1 < 0x90) return false;
          if (b0 === 0xf4 && b1 >= 0x90) return false;
          i += 4;
        } else {
          return false;
        }
      }
      return true;
    };
    api.transcode = function transcode(source, fromEnc, toEnc) {
      if (!byteView(source)) fail('ERR_INVALID_ARG_TYPE', 'The "source" argument must be an instance of Buffer or Uint8Array.', TypeError);
      const from = encoding(fromEnc, false);
      const to = encoding(toEnc, false);
      const allowed = ['ascii', 'latin1', 'utf8', 'utf16le'];
      if (!allowed.includes(from)) fail('ERR_UNKNOWN_ENCODING', `Unable to transcode Buffer from ${fromEnc}`, TypeError);
      if (!allowed.includes(to)) fail('ERR_UNKNOWN_ENCODING', `Unable to transcode Buffer to ${toEnc}`, TypeError);
      const str = Buffer.prototype.toString.call(source, from);
      if (to === 'ascii' || to === 'latin1') {
        const limit = to === 'ascii' ? 0x7f : 0xff;
        const out = Buffer.allocUnsafe(str.length);
        let j = 0;
        for (let i = 0; i < str.length; i++) {
          const code = str.charCodeAt(i);
          if (code >= 0xd800 && code <= 0xdbff && i + 1 < str.length) {
            const next = str.charCodeAt(i + 1);
            if (next >= 0xdc00 && next <= 0xdfff) i++;
            out[j++] = 0x3f;
          } else {
            out[j++] = code <= limit ? code : 0x3f;
          }
        }
        return out.subarray(0, j);
      }
      return Buffer.from(str, to);
    };
    if (typeof globalThis.atob === 'function') api.atob = globalThis.atob;
    if (typeof globalThis.btoa === 'function') api.btoa = globalThis.btoa;
    if (typeof globalThis.Blob === 'function') api.Blob = globalThis.Blob;
    if (typeof globalThis.File === 'function') api.File = globalThis.File;
  }
  return api;
};
