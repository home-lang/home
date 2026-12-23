// Native `bun:ffi` module backed by Home's POSIX `dlopen`/`dlsym`/`dlclose`
// and C-ABI call trampolines (`tool_ffi.zig`).
(function() {
  'use strict';
  const rawDlopen = globalThis.__home_tool_ffi_dlopen;
  const rawDlsym = globalThis.__home_tool_ffi_dlsym;
  const rawDlclose = globalThis.__home_tool_ffi_dlclose;
  const rawPtr = globalThis.__home_tool_ffi_ptr;
  const rawReadBytes = globalThis.__home_tool_ffi_read_bytes;
  const rawReadScalar = globalThis.__home_tool_ffi_read_scalar;
  const rawCall = globalThis.__home_tool_ffi_call;

  delete globalThis.__home_tool_ffi_dlopen;
  delete globalThis.__home_tool_ffi_dlsym;
  delete globalThis.__home_tool_ffi_dlclose;
  delete globalThis.__home_tool_ffi_ptr;
  delete globalThis.__home_tool_ffi_read_bytes;
  delete globalThis.__home_tool_ffi_read_scalar;
  delete globalThis.__home_tool_ffi_call;

  const builtins = globalThis.__home_tool_builtins;
  if (!builtins || typeof rawDlopen !== 'function') return;

  function unsupported(message) {
    const err = new Error(message);
    err.code = 'ERR_HOME_UNSUPPORTED';
    return err;
  }

  function invalidArg(message) {
    const err = new TypeError(message);
    err.code = 'ERR_INVALID_ARG_TYPE';
    return err;
  }

  const FFIType = {
    0: 0, 1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6, 7: 7, 8: 8, 9: 9, 10: 10,
    11: 11, 12: 12, 13: 13, 14: 14, 15: 15, 16: 16, 17: 17, 18: 18, 19: 19, 20: 20, 21: 21,
    char: 0,
    i8: 1, int8_t: 1,
    u8: 2, uint8_t: 2,
    i16: 3, int16_t: 3,
    u16: 4, uint16_t: 4,
    i32: 5, int32_t: 5, int: 5, c_int: 5,
    u32: 6, uint32_t: 6, c_uint: 6,
    i64: 7, int64_t: 7, isize: 7,
    u64: 8, uint64_t: 8, usize: 8,
    f64: 9, double: 9,
    f32: 10, float: 10,
    bool: 11,
    ptr: 12, pointer: 12, 'void*': 12, 'char*': 12,
    void: 13,
    cstring: 14,
    i64_fast: 15,
    u64_fast: 16,
    function: 17, callback: 17, fn: 17,
    napi_env: 18,
    napi_value: 19,
    buffer: 20,
    buffer_length: 21, buffer_bytelength: 21,
  };

  function resolveTypeCode(t) {
    if (typeof t === 'number' && Number.isInteger(t) && t >= 0 && t <= 21) return t;
    if (typeof t === 'string' && Object.prototype.hasOwnProperty.call(FFIType, t)) return FFIType[t];
    throw invalidArg(`Unknown FFIType: ${String(t)}`);
  }

  const platform = (typeof process !== 'undefined' && process && process.platform) || 'linux';
  const suffix = platform === 'darwin' ? 'dylib' : platform === 'win32' ? 'dll' : 'so';

  function asTypedView(data) {
    if (data instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && data instanceof SharedArrayBuffer)) {
      return new Uint8Array(data);
    }
    if (ArrayBuffer.isView(data)) {
      if (data instanceof DataView) {
        return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
      }
      return data;
    }
    return null;
  }

  function ptr(data, byteOffset = 0) {
    if (data === null || data === undefined) return 0;
    const view = asTypedView(data);
    if (!view) throw invalidArg('ptr() expects a TypedArray, Buffer, DataView, or ArrayBuffer');
    const off = byteOffset === undefined ? 0 : Number(byteOffset);
    if (!Number.isInteger(off) || off < 0 || off > view.byteLength) {
      throw new RangeError('byteOffset out of bounds');
    }
    const addr = rawPtr(view, off);
    if (typeof addr !== 'number') throw invalidArg('Unable to extract native pointer from buffer');
    return addr;
  }

  const utf8Decoder = typeof TextDecoder === 'function' ? new TextDecoder('utf-8') : null;

  function decodeBytes(u8) {
    if (!u8 || u8.byteLength === 0) return '';
    if (utf8Decoder) return utf8Decoder.decode(u8);
    return Buffer.from(u8.buffer, u8.byteOffset, u8.byteLength).toString('utf8');
  }

  function CString(address, byteOffset = 0, byteLength) {
    const addr = typeof address === 'bigint' ? Number(address) : Number(address);
    let text = '';
    if (addr) {
      const off = byteOffset ? Number(byteOffset) : 0;
      const len = byteLength === undefined ? -1 : Number(byteLength);
      const bytes = rawReadBytes(addr, off, len);
      if (bytes) text = decodeBytes(bytes);
    }
    if (!new.target) return text;
    const boxed = new String(text);
    Object.setPrototypeOf(boxed, CString.prototype);
    Object.defineProperty(boxed, 'ptr', { value: addr || 0, enumerable: false });
    return boxed;
  }
  Object.setPrototypeOf(CString.prototype, String.prototype);

  function toArrayBuffer(address, byteOffset = 0, byteLength) {
    const addr = typeof address === 'bigint' ? Number(address) : Number(address);
    if (!addr) throw invalidArg('toArrayBuffer requires a non-null pointer');
    const off = byteOffset ? Number(byteOffset) : 0;
    const len = byteLength === undefined ? -1 : Number(byteLength);
    const bytes = rawReadBytes(addr, off, len);
    if (!bytes) return new ArrayBuffer(0);
    return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
  }

  function toBuffer(address, byteOffset = 0, byteLength) {
    return Buffer.from(toArrayBuffer(address, byteOffset, byteLength));
  }

  function normalizeScalarAddr(address) {
    const addr = typeof address === 'bigint' ? Number(address) : Number(address);
    if (!addr || !Number.isFinite(addr) || addr <= 0) throw invalidArg('read requires a non-null pointer');
    return addr;
  }

  const read = {
    i8(p, off = 0) { return rawReadScalar(normalizeScalarAddr(p), Number(off), FFIType.i8); },
    u8(p, off = 0) { return rawReadScalar(normalizeScalarAddr(p), Number(off), FFIType.u8); },
    i16(p, off = 0) { return rawReadScalar(normalizeScalarAddr(p), Number(off), FFIType.i16); },
    u16(p, off = 0) { return rawReadScalar(normalizeScalarAddr(p), Number(off), FFIType.u16); },
    i32(p, off = 0) { return rawReadScalar(normalizeScalarAddr(p), Number(off), FFIType.i32); },
    u32(p, off = 0) { return rawReadScalar(normalizeScalarAddr(p), Number(off), FFIType.u32); },
    i64(p, off = 0) { return BigInt(rawReadScalar(normalizeScalarAddr(p), Number(off), FFIType.i64)); },
    u64(p, off = 0) { return BigInt(rawReadScalar(normalizeScalarAddr(p), Number(off), FFIType.u64)); },
    f32(p, off = 0) { return rawReadScalar(normalizeScalarAddr(p), Number(off), FFIType.f32); },
    f64(p, off = 0) { return rawReadScalar(normalizeScalarAddr(p), Number(off), FFIType.f64); },
    ptr(p, off = 0) { return rawReadScalar(normalizeScalarAddr(p), Number(off), FFIType.ptr); },
    intptr(p, off = 0) { return rawReadScalar(normalizeScalarAddr(p), Number(off), FFIType.ptr); },
  };

  function prepareArgValue(v, code) {
    if (typeof v === 'bigint') return v.toString(10);
    if (code === FFIType.ptr || code === FFIType.buffer || code === FFIType.cstring) {
      if (v instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && v instanceof SharedArrayBuffer)) {
        return new Uint8Array(v);
      }
      if (v instanceof DataView) {
        return new Uint8Array(v.buffer, v.byteOffset, v.byteLength);
      }
    }
    return v;
  }

  function makeCallableSymbol(fnAddr, argCodes, retCode, state) {
    const fn = function(...callArgs) {
      if (state && state.closed) {
        throw new Error('Cannot invoke FFI symbol after library was closed');
      }
      const prepared = new Array(argCodes.length);
      for (let i = 0; i < argCodes.length; i++) {
        prepared[i] = prepareArgValue(callArgs[i], argCodes[i]);
      }
      const res = rawCall(fnAddr, retCode, argCodes, prepared);
      if (!res) throw new Error('FFI invocation failed');
      if (res.unsupported) throw unsupported(res.unsupported);
      if (res.error) throw new Error(res.error);
      if (typeof res.bigint === 'string') return BigInt(res.bigint);
      return res.value;
    };
    fn.ptr = fnAddr;
    return fn;
  }

  function CFunction(definition) {
    if (!definition || typeof definition !== 'object') throw invalidArg('CFunction requires an options object');
    const fnAddr = typeof definition.ptr === 'bigint' ? Number(definition.ptr) : Number(definition.ptr);
    if (!fnAddr || !Number.isFinite(fnAddr) || fnAddr <= 0) throw invalidArg('CFunction requires a valid non-null ptr');
    const rawArgs = Array.isArray(definition.args) ? definition.args : [];
    const argCodes = rawArgs.map(resolveTypeCode);
    const retCode = definition.returns === undefined ? FFIType.void : resolveTypeCode(definition.returns);
    const callable = makeCallableSymbol(fnAddr, argCodes, retCode, null);
    callable.close = function() {};
    return callable;
  }

  function linkSymbols(symbolsDef) {
    if (!symbolsDef || typeof symbolsDef !== 'object') throw invalidArg('linkSymbols requires a symbols object');
    const state = { closed: false };
    const symbols = {};
    for (const [name, def] of Object.entries(symbolsDef)) {
      if (!def || typeof def !== 'object') throw invalidArg(`Invalid symbol definition for "${name}"`);
      const fnAddr = typeof def.ptr === 'bigint' ? Number(def.ptr) : Number(def.ptr);
      if (!fnAddr || !Number.isFinite(fnAddr) || fnAddr <= 0) {
        throw invalidArg(`Symbol "${name}" requires a valid non-null ptr`);
      }
      const argCodes = (Array.isArray(def.args) ? def.args : []).map(resolveTypeCode);
      const retCode = def.returns === undefined ? FFIType.void : resolveTypeCode(def.returns);
      symbols[name] = makeCallableSymbol(fnAddr, argCodes, retCode, state);
    }
    return {
      symbols,
      close() { state.closed = true; },
    };
  }

  function dlopen(libPath, symbolsDef) {
    if (typeof libPath !== 'string') throw invalidArg('dlopen requires a library path string');
    if (!symbolsDef || typeof symbolsDef !== 'object') throw invalidArg('dlopen requires a symbols definition object');

    const opened = rawDlopen(libPath);
    if (!opened) throw new Error(`Failed to open library "${libPath}"`);
    if (opened.unsupported) throw unsupported(opened.unsupported);
    if (opened.error) {
      const err = new Error(`Failed to open library "${libPath}": ${opened.error}`);
      err.code = 'ERR_DLOPEN_FAILED';
      throw err;
    }

    const handle = opened.handle;
    const state = { closed: false };
    const symbols = {};
    try {
      for (const [jsName, def] of Object.entries(symbolsDef)) {
        if (!def || typeof def !== 'object') {
          throw invalidArg(`Invalid symbol definition for "${jsName}"`);
        }
        const argCodes = (Array.isArray(def.args) ? def.args : []).map(resolveTypeCode);
        const retCode = def.returns === undefined ? FFIType.void : resolveTypeCode(def.returns);
        const symName = typeof def.symbol === 'string' && def.symbol.length > 0 ? def.symbol : jsName;
        const lookedUp = rawDlsym(handle, symName);
        if (!lookedUp || lookedUp.error || typeof lookedUp.ptr !== 'number') {
          throw invalidArg(`Symbol "${symName}" not found in "${libPath}"`);
        }
        if (lookedUp.unsupported) throw unsupported(lookedUp.unsupported);
        symbols[jsName] = makeCallableSymbol(lookedUp.ptr, argCodes, retCode, state);
      }
    } catch (err) {
      rawDlclose(handle);
      throw err;
    }

    return {
      symbols,
      close() {
        if (!state.closed) {
          state.closed = true;
          rawDlclose(handle);
        }
      },
    };
  }

  function JSCallback() {
    throw unsupported('Home bun:ffi JSCallback reverse C-to-JS trampolines are not implemented');
  }

  function cc() {
    throw unsupported('Home bun:ffi runtime C compilation (cc) is not implemented');
  }

  function viewSource() {
    throw unsupported('Home bun:ffi viewSource is not implemented');
  }

  const ffiModule = {
    FFIType,
    suffix,
    ptr,
    CString,
    toArrayBuffer,
    toBuffer,
    read,
    dlopen,
    linkSymbols,
    CFunction,
    JSCallback,
    cc,
    viewSource,
    native: { dlopen, linkSymbols, ptr, toArrayBuffer, toBuffer, read },
  };
  ffiModule.default = ffiModule;

  builtins['bun:ffi'] = ffiModule;
})();
