// Lazy-loaded native zig-js node:vm compatibility module.
globalThis.__home_tool_init_vm = function(deps) {
  'use strict';
  const { builtins, Buffer, nodeErr } = deps;
  // 23d. Native zig-js node:vm: real isolated realms (#454), strict option separation & watchdog timeouts (#891),
  // context retirement (#885), and real per-context memory accounting (#870).
  if (builtins.vm) {
    const vmMod = builtins.vm;
    const nativeRunScript = vmMod._nativeRunScript;
    const origRunInThis = vmMod.runInThisContext;
    const nativeCreateRealm = globalThis.__home_tool_vm_create_realm;
    const nativeEvalRealm = globalThis.__home_tool_vm_eval_realm;
    const nativeReleaseRealm = globalThis.__home_tool_vm_release_realm;
    const nativeMeasureMemory = globalThis.__home_tool_vm_measure_memory;

    const USE_MAIN_CONTEXT_DEFAULT_LOADER = Symbol('vm_dynamic_import_main_context_default');
    const DONT_CONTEXTIFY = Symbol('vm_context_no_contextify');
    vmMod.constants = Object.freeze(Object.assign(Object.create(null), {
      USE_MAIN_CONTEXT_DEFAULT_LOADER,
      DONT_CONTEXTIFY,
    }));

    const INT32_MIN = -2147483648;
    const INT32_MAX = 2147483647;
    const UINT32_MAX = 0xFFFFFFFF;
    function validateInt32(val, name) {
      if (typeof val !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${name}" property must be of type number.${vmReceived(val)}`, TypeError);
      }
      if (!Number.isInteger(val) || val < INT32_MIN || val > INT32_MAX) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. It must be >= ${INT32_MIN} and <= ${INT32_MAX}. Received ${val}`, RangeError);
      }
      return val;
    }
    function extractSourceMapURL(code) {
      if (typeof code !== 'string' || !code.includes('sourceMappingURL')) return undefined;
      let match;
      let last = undefined;
      const re = /\/\/[#@][ \t]+sourceMappingURL=([^\s'"]+)/g;
      while ((match = re.exec(code)) !== null) {
        last = match[1];
      }
      return last;
    }
    const contextMap = new WeakMap();
    const realmFinalizer = typeof FinalizationRegistry === 'function'
      ? new FinalizationRegistry((realmId) => {
        if (typeof nativeReleaseRealm === 'function') nativeReleaseRealm(realmId);
      })
      : null;

    function validateTimeout(timeout) {
      if (timeout === undefined) return 0;
      if (typeof timeout !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.timeout" property must be of type number.', TypeError);
      }
      if (!Number.isInteger(timeout) || timeout < 1 || timeout > UINT32_MAX) {
        throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.timeout" is out of range. It must be >= 1 and <= 4294967295.', RangeError);
      }
      return timeout;
    }

    function vmReceived(val) {
      if (val === null) return ' Received null';
      if (val === undefined) return ' Received undefined';
      const t = typeof val;
      if (t === 'string') return ` Received type string ('${val}')`;
      if (t === 'number') return ` Received type number (${val})`;
      if (t === 'boolean') return ` Received type boolean (${val})`;
      if (t === 'bigint') return ` Received type bigint (${val}n)`;
      if (t === 'symbol') return ` Received type symbol (${String(val)})`;
      if (t === 'function') return ` Received function ${val.name || ''}`;
      const ctor = val.constructor && val.constructor.name ? val.constructor.name : 'Object';
      return ` Received an instance of ${ctor}`;
    }

    function validateCodeGeneration(cg, propPath) {
      if (cg === undefined) return undefined;
      if (typeof cg !== 'object' || cg === null) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${propPath}" property must be of type object.${vmReceived(cg)}`, TypeError);
      }
      if (cg.strings !== undefined && typeof cg.strings !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${propPath}.strings" property must be of type boolean.${vmReceived(cg.strings)}`, TypeError);
      }
      if (cg.wasm !== undefined && typeof cg.wasm !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${propPath}.wasm" property must be of type boolean.${vmReceived(cg.wasm)}`, TypeError);
      }
      return { strings: cg.strings, wasm: cg.wasm };
    }

    function applyCodeGenerationPolicy(realmGlobal, codeGen) {
      if (!codeGen || !realmGlobal || typeof realmGlobal !== 'object') return;
      if (codeGen.strings === false) {
        const RealmEvalError = realmGlobal.EvalError || EvalError;
        const rejectStrings = function() {
          throw new RealmEvalError('Code generation from strings disallowed for this context');
        };
        try { Object.defineProperty(realmGlobal, 'eval', { value: rejectStrings, writable: true, configurable: true, enumerable: false }); } catch {}
        try { Object.defineProperty(realmGlobal, 'Function', { value: rejectStrings, writable: true, configurable: true, enumerable: false }); } catch {}
      }
      if (codeGen.wasm === false && realmGlobal.WebAssembly) {
        const RealmCompileError = realmGlobal.WebAssembly.CompileError || (globalThis.WebAssembly && globalThis.WebAssembly.CompileError) || Error;
        const rejectWasm = function() {
          throw new RealmCompileError('Wasm code generation disallowed by embedder');
        };
        const rejectWasmAsync = function() {
          return Promise.reject(new RealmCompileError('Wasm code generation disallowed by embedder'));
        };
        const origWasm = realmGlobal.WebAssembly;
        const wrappedWasm = Object.create(Object.getPrototypeOf(origWasm) || Object.prototype);
        for (const k of Reflect.ownKeys(origWasm)) {
          try { Object.defineProperty(wrappedWasm, k, Object.getOwnPropertyDescriptor(origWasm, k)); } catch {}
        }
        wrappedWasm.Module = rejectWasm;
        wrappedWasm.compile = rejectWasmAsync;
        wrappedWasm.compileStreaming = rejectWasmAsync;
        wrappedWasm.instantiate = rejectWasmAsync;
        wrappedWasm.instantiateStreaming = rejectWasmAsync;
        try { Object.defineProperty(realmGlobal, 'WebAssembly', { value: wrappedWasm, writable: true, configurable: true, enumerable: false }); } catch {}
      }
    }

    // #891: Construction options ONLY — read all properties before validating, never trigger Proxy `has` traps.
    function parseScriptConstructOpts(options, allowString = true) {
      if (options === undefined) return { filename: 'evalmachine.<anonymous>', lineOffset: 0, columnOffset: 0 };
      if (allowString && typeof options === 'string') return { filename: options, lineOffset: 0, columnOffset: 0 };
      if (options === null || typeof options !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${vmReceived(options)}`, TypeError);
      }
      const filename = options.filename;
      const lineOffset = options.lineOffset;
      const columnOffset = options.columnOffset;
      const cachedData = options.cachedData;
      const produceCachedData = options.produceCachedData;
      const importModuleDynamically = options.importModuleDynamically;

      if (filename !== undefined && typeof filename !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.filename" property must be of type string.${vmReceived(filename)}`, TypeError);
      }
      if (lineOffset !== undefined) validateInt32(lineOffset, 'options.lineOffset');
      if (columnOffset !== undefined) validateInt32(columnOffset, 'options.columnOffset');
      if (produceCachedData !== undefined && typeof produceCachedData !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.produceCachedData" property must be of type boolean.${vmReceived(produceCachedData)}`, TypeError);
      }
      if (cachedData !== undefined && !ArrayBuffer.isView(cachedData)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.cachedData" property must be an instance of Buffer, TypedArray, or DataView.${vmReceived(cachedData)}`, TypeError);
      }
      if (
        importModuleDynamically !== undefined &&
        typeof importModuleDynamically !== 'function' &&
        importModuleDynamically !== USE_MAIN_CONTEXT_DEFAULT_LOADER
      ) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.importModuleDynamically" property must be of type function.${vmReceived(importModuleDynamically)}`, TypeError);
      }
      return {
        filename: filename !== undefined ? filename : 'evalmachine.<anonymous>',
        lineOffset: lineOffset !== undefined ? lineOffset : 0,
        columnOffset: columnOffset !== undefined ? columnOffset : 0,
        cachedData,
        produceCachedData: Boolean(produceCachedData),
        importModuleDynamically,
      };
    }

    // #891: Execution options ONLY — never re-reads filename/lineOffset/columnOffset.
    function parseScriptExecOpts(options, allowContextOpts) {
      if (options === undefined) return { timeout: 0, displayErrors: true };
      if (options === null || typeof options !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${vmReceived(options)}`, TypeError);
      }
      const displayErrors = options.displayErrors;
      const timeout = options.timeout;
      const breakOnSigint = options.breakOnSigint;
      const microtaskMode = options.microtaskMode;
      const contextName = allowContextOpts ? options.contextName : undefined;
      const contextOrigin = allowContextOpts ? options.contextOrigin : undefined;
      const contextCodeGeneration = allowContextOpts ? options.contextCodeGeneration : undefined;

      if (displayErrors !== undefined && typeof displayErrors !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.displayErrors" property must be of type boolean.${vmReceived(displayErrors)}`, TypeError);
      }
      const validTimeout = validateTimeout(timeout);
      if (breakOnSigint !== undefined && typeof breakOnSigint !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.breakOnSigint" property must be of type boolean.${vmReceived(breakOnSigint)}`, TypeError);
      }
      if (microtaskMode !== undefined && microtaskMode !== 'afterEvaluate') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', 'The property "options.microtaskMode" must be "afterEvaluate".', TypeError);
      }
      if (contextName !== undefined && typeof contextName !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.contextName" property must be of type string.${vmReceived(contextName)}`, TypeError);
      }
      if (contextOrigin !== undefined && typeof contextOrigin !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.contextOrigin" property must be of type string.${vmReceived(contextOrigin)}`, TypeError);
      }
      const validCodeGen = validateCodeGeneration(contextCodeGeneration, 'options.contextCodeGeneration');
      return {
        displayErrors: displayErrors !== undefined ? displayErrors : true,
        timeout: validTimeout,
        breakOnSigint: Boolean(breakOnSigint),
        microtaskMode,
        contextName,
        contextOrigin,
        contextCodeGeneration: validCodeGen,
      };
    }

    // Bridge host WeakSet/WeakMap constructors when passed into a separate VM
    // realm so instances constructed inside the child realm keep their native
    // weak-collection brand (`is_weak`) while sharing the host prototype.
    const HostWeakSet = typeof globalThis.WeakSet === 'function' ? globalThis.WeakSet : null;
    const HostWeakMap = typeof globalThis.WeakMap === 'function' ? globalThis.WeakMap : null;
    let bridgedWeakSet = null;
    if (HostWeakSet) {
      bridgedWeakSet = function WeakSet(...args) {
        if (!new.target) throw new TypeError("Constructor WeakSet requires 'new'");
        const inst = new HostWeakSet(...args);
        if (new.target !== bridgedWeakSet && new.target.prototype) {
          Object.setPrototypeOf(inst, new.target.prototype);
        }
        return inst;
      };
      bridgedWeakSet.prototype = HostWeakSet.prototype;
    }
    let bridgedWeakMap = null;
    if (HostWeakMap) {
      bridgedWeakMap = function WeakMap(...args) {
        if (!new.target) throw new TypeError("Constructor WeakMap requires 'new'");
        const inst = new HostWeakMap(...args);
        if (new.target !== bridgedWeakMap && new.target.prototype) {
          Object.setPrototypeOf(inst, new.target.prototype);
        }
        return inst;
      };
      bridgedWeakMap.prototype = HostWeakMap.prototype;
    }

    const realmBaseProtoMap = new WeakMap();
    function syncInToRealm(sandbox, realmGlobal) {
      if (!sandbox || typeof sandbox !== 'object') return null;
      const protoSnapshots = new Map();
      // Copy custom prototype chain properties (excluding Object.prototype) first so own properties take precedence
      const chain = [];
      let p = Object.getPrototypeOf(sandbox);
      while (p && p !== Object.prototype) {
        chain.push(p);
        p = Object.getPrototypeOf(p);
      }
      if (chain.length > 0) {
        let baseProto = realmBaseProtoMap.get(realmGlobal);
        if (baseProto === undefined) {
          baseProto = Object.getPrototypeOf(realmGlobal);
          realmBaseProtoMap.set(realmGlobal, baseProto);
        }
        const protoTarget = (baseProto && typeof baseProto === 'object') ? baseProto : Object.prototype;
        const protoProxy = new Proxy(protoTarget, {
          has(target, prop) {
            return Reflect.has(target, prop);
          },
          get(target, prop, receiver) {
            if (prop !== 'constructor' && prop !== '__home_vm_codegen') {
              for (let c = 0; c < chain.length; c++) {
                if (Object.prototype.hasOwnProperty.call(chain[c], prop)) {
                  return Reflect.get(chain[c], prop, receiver);
                }
              }
            }
            return Reflect.get(target, prop, receiver);
          },
        });
        const protoWrapper = Object.create(protoProxy);
        if (typeof protoTarget.toString === 'function') {
          Object.defineProperty(protoWrapper, 'toString', {
            value: protoTarget.toString,
            writable: true,
            configurable: true,
            enumerable: false,
          });
        }
        if (typeof protoTarget.valueOf === 'function') {
          Object.defineProperty(protoWrapper, 'valueOf', {
            value: protoTarget.valueOf,
            writable: true,
            configurable: true,
            enumerable: false,
          });
        }
        try { Object.setPrototypeOf(realmGlobal, protoWrapper); } catch {}
      }
      const keys = Reflect.ownKeys(sandbox);
      for (let i = 0; i < keys.length; i++) {
        const k = keys[i];
        if (k === '__home_vm_codegen') continue;
        try {
          const desc = Object.getOwnPropertyDescriptor(sandbox, k);
          if (!desc) continue;
          const existing = Object.getOwnPropertyDescriptor(realmGlobal, k);
          if (existing && !existing.configurable && !existing.writable) continue;
          if (Object.prototype.hasOwnProperty.call(desc, 'value')) {
            if (desc.value === sandbox) {
              Object.defineProperty(realmGlobal, k, { ...desc, value: realmGlobal });
              continue;
            }
            if (HostWeakSet && desc.value === HostWeakSet) {
              Object.defineProperty(realmGlobal, k, { ...desc, value: bridgedWeakSet });
              continue;
            }
            if (HostWeakMap && desc.value === HostWeakMap) {
              Object.defineProperty(realmGlobal, k, { ...desc, value: bridgedWeakMap });
              continue;
            }
          }
          Object.defineProperty(realmGlobal, k, desc);
        } catch {}
      }
      return protoSnapshots;
    }

    function syncOutFromRealm(sandbox, realmGlobal, baselineKeys, initialValues, beforeKeys, protoSnapshots, explicitAssigned) {
      if (!sandbox || typeof sandbox !== 'object' || sandbox === realmGlobal) return;
      const realmKeys = new Set(Reflect.ownKeys(realmGlobal));
      if (beforeKeys) {
        for (const k of beforeKeys) {
          if (!realmKeys.has(k) && Object.prototype.hasOwnProperty.call(sandbox, k)) {
            try { delete sandbox[k]; } catch {}
          }
        }
      }
      for (const k of realmKeys) {
        if (k === '__home_vm_dyn_import' || k === '__home_vm_base_proto') continue;
        if (baselineKeys.has(k) && !Object.prototype.hasOwnProperty.call(sandbox, k)) {
          // Only sync baseline intrinsic if the script explicitly overwrote or assigned it.
          const wasExplicit = explicitAssigned && explicitAssigned.has(k);
          if (!wasExplicit && initialValues && Object.is(realmGlobal[k], initialValues.get(k))) continue;
        }
        if (protoSnapshots && protoSnapshots.has(k) && !Object.prototype.hasOwnProperty.call(sandbox, k)) {
          const curDesc = Object.getOwnPropertyDescriptor(realmGlobal, k);
          const curVal = curDesc && (Object.prototype.hasOwnProperty.call(curDesc, 'value') ? curDesc.value : curDesc.get);
          if (curVal === protoSnapshots.get(k)) continue;
        }
        try {
          const desc = Object.getOwnPropertyDescriptor(realmGlobal, k);
          if (!desc) continue;
          if (Object.prototype.hasOwnProperty.call(desc, 'value')) {
            if (desc.value === realmGlobal) {
              Object.defineProperty(sandbox, k, { ...desc, value: sandbox });
              continue;
            }
            if (bridgedWeakSet && desc.value === bridgedWeakSet) {
              Object.defineProperty(sandbox, k, { ...desc, value: HostWeakSet });
              continue;
            }
            if (bridgedWeakMap && desc.value === bridgedWeakMap) {
              Object.defineProperty(sandbox, k, { ...desc, value: HostWeakMap });
              continue;
            }
          }
          Object.defineProperty(sandbox, k, desc);
        } catch {}
      }
    }

    function rewriteVmDynamicImport(code, replacement) {
      if (typeof code !== 'string' || !code.includes('import')) return { code, changed: false };
      let out = '';
      let i = 0;
      const len = code.length;
      let changed = false;
      const isIdChar = (c) => (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c === 95 || c === 36;
      while (i < len) {
        const ch = code.charCodeAt(i);
        // Single or double quoted string
        if (ch === 39 || ch === 34) {
          const start = i;
          const q = ch;
          i++;
          while (i < len) {
            const c2 = code.charCodeAt(i);
            if (c2 === 92) { i += 2; continue; }
            if (c2 === q) { i++; break; }
            i++;
          }
          out += code.slice(start, i);
          continue;
        }
        // Template literal (simple scan)
        if (ch === 96) {
          const start = i;
          i++;
          while (i < len) {
            const c2 = code.charCodeAt(i);
            if (c2 === 92) { i += 2; continue; }
            if (c2 === 96) { i++; break; }
            i++;
          }
          out += code.slice(start, i);
          continue;
        }
        // Line comment
        if (ch === 47 && i + 1 < len && code.charCodeAt(i + 1) === 47) {
          const start = i;
          i += 2;
          while (i < len && code.charCodeAt(i) !== 10) i++;
          out += code.slice(start, i);
          continue;
        }
        // Block comment
        if (ch === 47 && i + 1 < len && code.charCodeAt(i + 1) === 42) {
          const start = i;
          i += 2;
          while (i + 1 < len && !(code.charCodeAt(i) === 42 && code.charCodeAt(i + 1) === 47)) i++;
          i = Math.min(len, i + 2);
          out += code.slice(start, i);
          continue;
        }
        // Check for standalone `import(`
        if (ch === 105 && code.startsWith('import', i)) {
          const prevCh = i > 0 ? code.charCodeAt(i - 1) : 0;
          if (!isIdChar(prevCh) && prevCh !== 46) {
            let j = i + 6;
            while (j < len && (code.charCodeAt(j) === 32 || code.charCodeAt(j) === 9 || code.charCodeAt(j) === 10 || code.charCodeAt(j) === 13)) j++;
            if (j < len && code.charCodeAt(j) === 40) {
              out += replacement + '(';
              i = j + 1;
              changed = true;
              continue;
            }
          }
        }
        out += code[i++];
      }
      return { code: changed ? out : code, changed };
    }

    function installAfterEvaluatePromise(realmGlobal, entry) {
      const queue = [];
      entry._microtaskQueue = queue;
      entry._drainMicrotasks = function drainAfterEvalMicrotasks() {
        while (queue.length > 0) {
          const job = queue.shift();
          job();
        }
      };
      const enqueue = (fn) => { queue.push(fn); };
      class AfterEvalPromise {
        constructor(executor) {
          if (typeof executor !== 'function') {
            throw new TypeError('Promise resolver is not a function');
          }
          this._state = 0; // 0=pending, 1=fulfilled, 2=rejected
          this._value = undefined;
          this._reactions = [];
          let settled = false;
          const settle = (state, val) => {
            if (settled) return;
            if (state === 1 && val === this) {
              settle(2, new TypeError('Chaining cycle detected for promise'));
              return;
            }
            if (state === 1 && val !== null && (typeof val === 'object' || typeof val === 'function')) {
              let thenFn;
              try { thenFn = val.then; }
              catch (err) { settle(2, err); return; }
              if (typeof thenFn === 'function') {
                let called = false;
                try {
                  thenFn.call(
                    val,
                    (v) => { if (!called) { called = true; settle(1, v); } },
                    (r) => { if (!called) { called = true; settle(2, r); } }
                  );
                } catch (err) {
                  if (!called) settle(2, err);
                }
                return;
              }
            }
            settled = true;
            this._state = state;
            this._value = val;
            const list = this._reactions.splice(0);
            for (let i = 0; i < list.length; i++) enqueue(list[i]);
          };
          try {
            executor((v) => settle(1, v), (r) => settle(2, r));
          } catch (err) {
            if (err && err.code === 'ERR_SCRIPT_EXECUTION_TIMEOUT') throw err;
            settle(2, err);
          }
        }
        then(onFulfilled, onRejected) {
          return new AfterEvalPromise((resolve, reject) => {
            const run = () => {
              const handler = this._state === 1 ? onFulfilled : onRejected;
              if (typeof handler !== 'function') {
                if (this._state === 1) resolve(this._value);
                else reject(this._value);
                return;
              }
              try {
                resolve(handler(this._value));
              } catch (err) {
                if (err && err.code === 'ERR_SCRIPT_EXECUTION_TIMEOUT') throw err;
                reject(err);
              }
            };
            if (this._state === 0) this._reactions.push(run);
            else enqueue(run);
          });
        }
        catch(onRejected) { return this.then(undefined, onRejected); }
        finally(onFinally) {
          if (typeof onFinally !== 'function') return this.then(onFinally, onFinally);
          return this.then(
            (v) => AfterEvalPromise.resolve(onFinally()).then(() => v),
            (r) => AfterEvalPromise.resolve(onFinally()).then(() => { throw r; })
          );
        }
        static resolve(v) {
          if (v instanceof AfterEvalPromise) return v;
          return new AfterEvalPromise((res) => res(v));
        }
        static reject(r) {
          return new AfterEvalPromise((_, rej) => rej(r));
        }
        static all(iter) {
          return new AfterEvalPromise((resolve, reject) => {
            const arr = Array.from(iter);
            if (arr.length === 0) { resolve([]); return; }
            const out = new Array(arr.length);
            let rem = arr.length;
            arr.forEach((item, idx) => {
              AfterEvalPromise.resolve(item).then((v) => {
                out[idx] = v;
                if (--rem === 0) resolve(out);
              }, reject);
            });
          });
        }
        static race(iter) {
          return new AfterEvalPromise((resolve, reject) => {
            for (const item of iter) AfterEvalPromise.resolve(item).then(resolve, reject);
          });
        }
        static withResolvers() {
          let resolve, reject;
          const promise = new AfterEvalPromise((res, rej) => { resolve = res; reject = rej; });
          return { promise, resolve, reject };
        }
      }
      Object.defineProperty(AfterEvalPromise.prototype, Symbol.toStringTag, { value: 'Promise', configurable: true });
      try {
        Object.defineProperty(realmGlobal, 'Promise', {
          value: AfterEvalPromise,
          writable: true,
          configurable: true,
          enumerable: false,
        });
      } catch {}
    }

    function createNativeRealmEntry(name, origin, codeGen, contextImportModuleDynamically, microtaskMode) {
      if (typeof nativeCreateRealm !== 'function') return null;
      const created = nativeCreateRealm(name || 'VM Context', origin || '');
      if (!created || !created.id || !created.global) return null;
      for (const leaked of [
        'process', 'setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'URL',
        'drainMicrotasks', 'numberOfDFGCompiles', '$drainRunLoop', '$262', 'queueMicrotask',
        'Headers', 'File', '$vm', 'AbortSignal', 'ReadableStreamDefaultReader', 'TextEncoder',
        'Event', 'ReadableStream', 'btoa', '$drainFinalizationCleanup', 'DOMException',
        'URLSearchParams', 'EventTarget', 'quit', 'noInline', 'atob', 'CustomEvent', 'FormData',
        'AsyncIterator', 'print', 'OutOfMemoryError', 'Request', 'AbortController', 'crypto',
        'structuredClone', 'Response', 'TextDecoder', 'Blob', 'ReadableStreamDefaultController',
      ]) {
        try { delete created.global[leaked]; } catch {}
      }
      for (const lazyKey of ['Object', 'Array', 'Function', 'String', 'Number', 'Boolean', 'Symbol', 'Error', 'TypeError', 'RangeError', 'SyntaxError', 'ReferenceError', 'URIError', 'EvalError', 'Promise', 'Proxy', 'Reflect', 'Map', 'Set', 'WeakMap', 'WeakSet', 'Date', 'RegExp', 'JSON', 'Math', 'ArrayBuffer', 'Uint8Array', 'DataView', 'Intl', 'BigInt']) {
        try { void created.global[lazyKey]; } catch {}
      }
      if (codeGen) applyCodeGenerationPolicy(created.global, codeGen);
      if (typeof created.global.console === 'undefined' && typeof globalThis.console === 'object' && globalThis.console) {
        try {
          Object.defineProperty(created.global, 'console', {
            value: globalThis.console,
            writable: true,
            configurable: true,
            enumerable: false,
          });
        } catch {}
      }
      const baselineKeys = new Set(Reflect.ownKeys(created.global));
      const initialValues = new Map();
      for (const k of baselineKeys) {
        try { initialValues.set(k, created.global[k]); } catch {}
      }
      const entry = {
        id: created.id,
        global: created.global,
        sandbox: null,
        contextTarget: null,
        contextImportModuleDynamically: contextImportModuleDynamically || null,
        microtaskMode: microtaskMode || undefined,
        _microtaskQueue: null,
        _drainMicrotasks: null,
        name: name || 'VM Context',
        origin: origin || '',
        codeGeneration: codeGen,
        baselineKeys,
        initialValues,
      };
      if (microtaskMode === 'afterEvaluate') {
        installAfterEvaluatePromise(created.global, entry);
        initialValues.set('Promise', created.global.Promise);
      }
      if (created.global.Object && typeof created.global.Object.defineProperty === 'function') {
        const origDefProp = created.global.Object.defineProperty;
        created.global.Object.defineProperty = function defineProperty(target, prop, desc) {
          if (target === created.global && entry.sandbox && desc && typeof desc === 'object' && typeof desc.get === 'function') {
            const origGet = desc.get;
            const wrappedDesc = Object.assign({}, desc, {
              get: function() {
                const v = origGet.call(this);
                return v === entry.sandbox ? created.global : v;
              },
            });
            return origDefProp.call(this, target, prop, wrappedDesc);
          }
          return origDefProp.call(this, target, prop, desc);
        };
      }
      if (typeof created.global.eval === 'function') {
        const origRealmEval = created.global.eval;
        const wrappedRealmEval = function vmRealmEval(code) {
          if (typeof code === 'string') {
            const rw = rewriteVmDynamicImport(code, '__home_vm_eval_import');
            if (rw.changed) {
              const RealmPromise = created.global.Promise;
              const ctxCb = entry.contextImportModuleDynamically;
              const ctxRef = entry.contextTarget || entry.sandbox || created.global;
              const dynFn = (spec, importOpts) => {
                const p = ctxCb
                  ? runVmDynamicImport(ctxCb, spec, ctxRef, importOpts, entry.name)
                  : Promise.reject(nodeErr('ERR_VM_DYNAMIC_IMPORT_CALLBACK_MISSING', 'A dynamic import callback was not specified.', Error));
                return RealmPromise ? new RealmPromise((res, rej) => p.then(res, rej)) : p;
              };
              const hadPrev = Object.prototype.hasOwnProperty.call(created.global, '__home_vm_eval_import');
              const prevVal = hadPrev ? created.global.__home_vm_eval_import : undefined;
              try {
                Object.defineProperty(created.global, '__home_vm_eval_import', {
                  value: dynFn,
                  writable: true,
                  configurable: true,
                  enumerable: false,
                });
                return origRealmEval(rw.code);
              } finally {
                if (hadPrev) { try { created.global.__home_vm_eval_import = prevVal; } catch {} }
                else { try { delete created.global.__home_vm_eval_import; } catch {} }
              }
            }
          }
          return origRealmEval(code);
        };
        try { Object.defineProperty(wrappedRealmEval, 'name', { value: 'eval', configurable: true }); } catch {}
        created.global.eval = wrappedRealmEval;
        initialValues.set('eval', wrappedRealmEval);
      }
      return entry;
    }

    async function runVmDynamicImport(cb, specifier, referrer, importOpts, referrerPath) {
      if (cb === USE_MAIN_CONTEXT_DEFAULT_LOADER) {
        if (typeof globalThis.__home_dynamic_import === 'function') {
          return await globalThis.__home_dynamic_import(specifier, referrerPath, importOpts);
        }
        throw new TypeError('dynamic import is not available in this context');
      }
      if (typeof cb !== 'function') {
        throw nodeErr('ERR_VM_DYNAMIC_IMPORT_CALLBACK_MISSING', 'A dynamic import callback was not specified.');
      }
      const attrs = Object.assign(Object.create(null), (importOpts && typeof importOpts === 'object' ? (importOpts.with || importOpts.assert) : null) || {});
      const res = await cb(String(specifier), referrer, attrs, 'evaluation');
      if (res && typeof res === 'object' && res[Symbol.toStringTag] === 'Module') {
        return res;
      }
      const resSt = (res && typeof res === 'object' && typeof vmModuleState !== 'undefined') ? vmModuleState.get(res) : null;
      if (!resSt) {
        throw nodeErr('ERR_VM_MODULE_NOT_MODULE', 'Provided module is not an instance of Module');
      }
      if (resSt.status === 'linked') await res.evaluate();
      return res.namespace;
    }

    function formatVmThrownStack(err, codeStr, filename, lineOffset, columnOffset, displayErrors) {
      if (!err || typeof err !== 'object') return err;
      if (err.name === 'ReferenceError' && typeof err.message === 'string') {
        const refM = /^Can't find variable: (.+)$/.exec(err.message);
        if (refM) {
          const v8Msg = `${refM[1]} is not defined`;
          try { err.message = v8Msg; } catch {}
          if (typeof err.stack === 'string') {
            try { err.stack = err.stack.replace(`Can't find variable: ${refM[1]}`, v8Msg); } catch {}
          }
        }
      }
      if (displayErrors === false || typeof err.stack !== 'string') return err;
      const fname = filename || 'evalmachine.<anonymous>';
      if (err.stack.startsWith(`${fname}:`)) return err;
      const lOff = Number(lineOffset) || 0;
      const cOff = Number(columnOffset) || 0;
      let stackStr = err.stack;
      const escapedFname = fname.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
      const locColRe = new RegExp(`(${escapedFname}):(\\d+):(\\d+)`);
      const evalNoColRe = new RegExp(`at <eval> \\((${escapedFname}):(\\d+)\\)`);
      const mCol = locColRe.exec(stackStr);
      const mEval = !mCol ? evalNoColRe.exec(stackStr) : null;
      const errLineNum = mCol ? Number(mCol[2]) : (mEval ? Number(mEval[2]) : (1 + lOff));
      const srcLines = String(codeStr).split('\n');
      const srcIdx = Math.max(0, Math.min(srcLines.length - 1, errLineNum - 1 - lOff));
      const srcLine = srcLines[srcIdx] || '';
      let errColNum = mCol ? Number(mCol[3]) : 1;
      if (!mCol) {
        const errCallMatch = /\bnew\s+(?:[A-Za-z_$][\w$]*)?Error\s*\(/.exec(srcLine);
        if (errCallMatch) {
          errColNum = errCallMatch.index + errCallMatch[0].length;
        } else {
          const throwIdx = srcLine.indexOf('throw ');
          errColNum = throwIdx >= 0 ? (throwIdx + 7) : 1;
        }
      }
      const adjustedCol = (errLineNum === 1 + lOff && cOff > 0) ? (errColNum + cOff) : errColNum;
      if (mCol && errLineNum === 1 + lOff && cOff > 0) {
        stackStr = stackStr.replace(locColRe, `$1:$2:${adjustedCol}`);
      } else if (mEval) {
        stackStr = stackStr.replace(evalNoColRe, `at $1:$2:${adjustedCol}`);
      }
      const caretPad = errColNum > 1 ? ' '.repeat(Math.min(errColNum - 1, srcLine.length)) : '';
      try {
        err.stack = `${fname}:${errLineNum}\n${srcLine}\n${caretPad}^\n\n${stackStr}`;
      } catch {}
      return err;
    }

    const vmDeadlineStack = [];
    function runWithVmDeadline(timeoutMs, fn) {
      const ownMs = (typeof timeoutMs === 'number' && timeoutMs > 0) ? timeoutMs : 0;
      const now = Date.now();
      let best = ownMs > 0 ? { deadline: now + ownMs, timeoutMs: ownMs } : null;
      for (let i = 0; i < vmDeadlineStack.length; i++) {
        const outer = vmDeadlineStack[i];
        if (!best || outer.deadline < best.deadline) best = outer;
      }
      const effectiveMs = best ? Math.max(1, best.deadline - now) : 0;
      if (ownMs > 0) vmDeadlineStack.push({ deadline: now + ownMs, timeoutMs: ownMs });
      try {
        return fn(effectiveMs);
      } catch (err) {
        if (err && typeof err === 'object' && err.code === 'ERR_SCRIPT_EXECUTION_TIMEOUT' && best && !err.__homeVmTimeoutStamped) {
          try {
            err.message = `Script execution timed out after ${best.timeoutMs}ms`;
            Object.defineProperty(err, '__homeVmTimeoutStamped', { value: true, enumerable: false, configurable: true });
          } catch {}
        }
        throw err;
      } finally {
        if (ownMs > 0) vmDeadlineStack.pop();
      }
    }

    function evalInNativeRealm(entry, sandbox, code, filename, lineOffset, timeoutMs, importModuleDynamically, referrer, columnOffset, displayErrors, breakOnSigint) {
      const codeStr = String(code);
      let runCode = codeStr;
      let installedDynImport = false;
      if (importModuleDynamically) {
        const rw = rewriteVmDynamicImport(codeStr, '__home_vm_dyn_import');
        if (rw.changed) {
          const RealmPromise = entry.global && typeof entry.global.Promise === 'function' ? entry.global.Promise : null;
          const dynFn = (spec, importOpts) => {
            const p = runVmDynamicImport(importModuleDynamically, spec, referrer, importOpts, filename);
            return RealmPromise ? new RealmPromise((res, rej) => p.then(res, rej)) : p;
          };
          try {
            if (Object.isExtensible(entry.global)) {
              Object.defineProperty(entry.global, '__home_vm_dyn_import', {
                value: dynFn,
                writable: true,
                configurable: true,
                enumerable: false,
              });
              installedDynImport = true;
              runCode = rw.code;
            }
          } catch {}
        }
      }
      let explicitAssigned = null;
      const assignRe = /\b(?:this|globalThis)\.([A-Za-z_$][\w$]*)\s*=(?!=)/g;
      let am;
      while ((am = assignRe.exec(codeStr)) !== null) {
        if (!explicitAssigned) explicitAssigned = new Set();
        explicitAssigned.add(am[1]);
      }
      const shouldSync = Boolean(sandbox && sandbox !== entry.global && codeStr.trim().length > 0);
      const prevSandbox = entry.sandbox;
      if (sandbox && sandbox !== entry.global) entry.sandbox = sandbox;
      const beforeKeys = shouldSync ? new Set(Reflect.ownKeys(sandbox)) : null;
      const protoSnapshots = shouldSync ? syncInToRealm(sandbox, entry.global) : null;
      const prevVmSyncOut = globalThis.__home_vm_active_sync_out;
      if (shouldSync) {
        globalThis.__home_vm_active_sync_out = () => {
          syncOutFromRealm(sandbox, entry.global, entry.baselineKeys, entry.initialValues, beforeKeys, protoSnapshots, explicitAssigned);
        };
      }
      try {
        return runWithVmDeadline(timeoutMs || 0, (effTimeout) => {
          const res = nativeEvalRealm(entry.id, runCode, filename || 'evalmachine.<anonymous>', lineOffset || 0, effTimeout, Boolean(breakOnSigint));
          if (entry && typeof entry._drainMicrotasks === 'function' && entry._microtaskQueue && entry._microtaskQueue.length > 0) {
            if (effTimeout > 0 || breakOnSigint) {
              try {
                Object.defineProperty(entry.global, '__home_vm_drain', { value: entry._drainMicrotasks, configurable: true, writable: true, enumerable: false });
                nativeEvalRealm(entry.id, 'globalThis.__home_vm_drain()', filename || 'evalmachine.<anonymous>', lineOffset || 0, effTimeout, Boolean(breakOnSigint));
              } finally {
                try { delete entry.global.__home_vm_drain; } catch {}
              }
            } else {
              entry._drainMicrotasks();
            }
          }
          return res;
        });
      } catch (err) {
        throw formatVmThrownStack(err, codeStr, filename, lineOffset, columnOffset, displayErrors);
      } finally {
        globalThis.__home_vm_active_sync_out = prevVmSyncOut;
        entry.sandbox = prevSandbox;
        if (installedDynImport) {
          try { delete entry.global.__home_vm_dyn_import; } catch {}
        }
        if (shouldSync) syncOutFromRealm(sandbox, entry.global, entry.baselineKeys, entry.initialValues, beforeKeys, protoSnapshots, explicitAssigned);
      }
    }

    vmMod.isContext = function isContext(obj) {
      if (obj === null || typeof obj !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "object" argument must be of type object.${vmReceived(obj)}`, TypeError);
      }
      return contextMap.has(obj);
    };

    vmMod.createContext = function createContext(contextObject, options) {
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${vmReceived(options)}`, TypeError);
      }
      const isDontContextify = contextObject === DONT_CONTEXTIFY;
      if (!isDontContextify && contextObject !== undefined && (typeof contextObject !== 'object' || contextObject === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "contextObject" argument must be of type object.${vmReceived(contextObject)}`, TypeError);
      }
      if (!isDontContextify && contextObject !== undefined && contextMap.has(contextObject)) {
        return contextObject;
      }

      let codeGen = undefined;
      let ctxName = 'VM Context';
      let ctxOrigin = '';
      let ctxImportDyn = undefined;
      let ctxMicrotaskMode = undefined;
      if (options && typeof options === 'object') {
        if (options.name !== undefined) {
          if (typeof options.name !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.name" property must be of type string.${vmReceived(options.name)}`, TypeError);
          ctxName = options.name;
        }
        if (options.origin !== undefined) {
          if (typeof options.origin !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.origin" property must be of type string.${vmReceived(options.origin)}`, TypeError);
          ctxOrigin = options.origin;
        }
        if (options.microtaskMode !== undefined && options.microtaskMode !== 'afterEvaluate') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', 'The property "options.microtaskMode" must be "afterEvaluate".', TypeError);
        }
        if (options.microtaskMode === 'afterEvaluate') ctxMicrotaskMode = 'afterEvaluate';
        if (options.importModuleDynamically !== undefined) {
          if (typeof options.importModuleDynamically !== 'function' && options.importModuleDynamically !== USE_MAIN_CONTEXT_DEFAULT_LOADER) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.importModuleDynamically" property must be of type function.${vmReceived(options.importModuleDynamically)}`, TypeError);
          }
          ctxImportDyn = options.importModuleDynamically;
        }
        codeGen = validateCodeGeneration(options.codeGeneration, 'options.codeGeneration');
      }
      const entry = createNativeRealmEntry(ctxName, ctxOrigin, codeGen, ctxImportDyn, ctxMicrotaskMode);
      if (isDontContextify) {
        const target = entry ? entry.global : {};
        if (entry) {
          entry.dontContextify = true;
          entry.contextTarget = target;
          contextMap.set(target, entry);
          if (realmFinalizer) realmFinalizer.register(target, entry.id);
        } else {
          contextMap.set(target, { id: 0, global: target, name: ctxName, origin: ctxOrigin, codeGeneration: codeGen, dontContextify: true, contextImportModuleDynamically: ctxImportDyn, contextTarget: target });
        }
        return target;
      }
      const target = contextObject === undefined ? {} : contextObject;
      if (entry) {
        entry.contextTarget = target;
        contextMap.set(target, entry);
        if (realmFinalizer) realmFinalizer.register(target, entry.id);
      } else {
        contextMap.set(target, { id: 0, global: target, name: ctxName, origin: ctxOrigin, codeGeneration: codeGen, contextImportModuleDynamically: ctxImportDyn, contextTarget: target });
      }
      return target;
    };

    vmMod.runInThisContext = function runInThisContext(code, options) {
      const cOpts = parseScriptConstructOpts(options, true);
      const eOpts = (options && typeof options === 'object') ? parseScriptExecOpts(options, false) : { timeout: 0, breakOnSigint: false };
      const dispErr = (options && typeof options === 'object') ? options.displayErrors : undefined;
      try {
        if (typeof nativeRunScript === 'function') {
          return runWithVmDeadline(eOpts.timeout || 0, (effTimeout) =>
            nativeRunScript(String(code), cOpts.filename, cOpts.lineOffset, effTimeout, Boolean(eOpts.breakOnSigint))
          );
        }
        return origRunInThis(String(code), { filename: cOpts.filename });
      } catch (err) {
        throw formatVmThrownStack(err, String(code), cOpts.filename, cOpts.lineOffset, cOpts.columnOffset, dispErr);
      }
    };

    vmMod.runInContext = function runInContext(code, contextifiedObject, options) {
      if (contextifiedObject === null || typeof contextifiedObject !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "contextifiedObject" argument must be of type object.${vmReceived(contextifiedObject)}`, TypeError);
      }
      if (!contextMap.has(contextifiedObject)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "contextifiedObject" argument must be an vm.Context.${vmReceived(contextifiedObject)}`, TypeError);
      }
      const cOpts = parseScriptConstructOpts(options, true);
      const eOpts = (options && typeof options === 'object') ? parseScriptExecOpts(options, false) : { timeout: 0, breakOnSigint: false };
      const dispErr = (options && typeof options === 'object') ? options.displayErrors : undefined;
      const entry = contextMap.get(contextifiedObject);
      if (entry && entry.id > 0 && typeof nativeEvalRealm === 'function') {
        return evalInNativeRealm(entry, contextifiedObject, code, cOpts.filename, cOpts.lineOffset, eOpts.timeout, undefined, undefined, cOpts.columnOffset, dispErr, eOpts.breakOnSigint);
      }
      const fn = new Function('ctx', `with (ctx) { return eval(${JSON.stringify(String(code))}); }`);
      return fn(contextifiedObject);
    };

    vmMod.runInNewContext = function runInNewContext(code, contextObject, options) {
      const cOpts = parseScriptConstructOpts(options, true);
      const eOpts = (options && typeof options === 'object') ? parseScriptExecOpts(options, true) : { timeout: 0, breakOnSigint: false };
      const dispErr = (options && typeof options === 'object') ? options.displayErrors : undefined;
      if (contextObject !== undefined && contextObject !== DONT_CONTEXTIFY && contextObject !== null && typeof contextObject === 'object' && contextMap.has(contextObject)) {
        const entry = contextMap.get(contextObject);
        if (entry && entry.id > 0 && typeof nativeEvalRealm === 'function') {
          return evalInNativeRealm(entry, contextObject, code, cOpts.filename, cOpts.lineOffset, eOpts.timeout, undefined, undefined, cOpts.columnOffset, dispErr, eOpts.breakOnSigint);
        }
      }
      if (contextObject !== undefined && contextObject !== DONT_CONTEXTIFY && (typeof contextObject !== 'object' || contextObject === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "contextObject" argument must be of type object.${vmReceived(contextObject)}`, TypeError);
      }
      // #885: Create an ephemeral native realm and retire it deterministically immediately after evaluation!
      const entry = createNativeRealmEntry(eOpts.contextName || 'VM Context', eOpts.contextOrigin || '', eOpts.contextCodeGeneration, undefined, eOpts.microtaskMode);
      if (entry && typeof nativeEvalRealm === 'function') {
        const sandbox = (contextObject === undefined || contextObject === DONT_CONTEXTIFY) ? null : contextObject;
        try {
          return evalInNativeRealm(entry, sandbox, code, cOpts.filename, cOpts.lineOffset, eOpts.timeout, undefined, undefined, cOpts.columnOffset, dispErr, eOpts.breakOnSigint);
        } finally {
          if (typeof nativeReleaseRealm === 'function') nativeReleaseRealm(entry.id);
        }
      }
      const ctx = vmMod.createContext(contextObject === DONT_CONTEXTIFY ? {} : contextObject, eOpts.contextCodeGeneration ? { codeGeneration: eOpts.contextCodeGeneration } : undefined);
      return vmMod.runInContext(code, ctx, options);
    };

    function isCachedDataRejected(cachedData, codeStr) {
      if (cachedData === undefined) return undefined;
      try {
        const view = Buffer.from(cachedData.buffer, cachedData.byteOffset, cachedData.byteLength);
        const expected = Buffer.from(codeStr, 'utf8');
        return !view.equals(expected);
      } catch {
        return true;
      }
    }

    globalThis.__home_vm_missing_import = function __home_vm_missing_import() {
      return Promise.reject(nodeErr('ERR_VM_DYNAMIC_IMPORT_CALLBACK_MISSING', 'A dynamic import callback was not specified.', Error));
    };
    const kVmScriptBrand = Symbol('kVmScriptBrand');
    const isVmScript = (self) => Boolean(self && typeof self === 'object' && Object.prototype.hasOwnProperty.call(self, kVmScriptBrand));
    class Script {
      constructor(code, options) {
        const o = parseScriptConstructOpts(options, true);
        this._code = String(code);
        this._importModuleDynamically = o.importModuleDynamically;
        this._execCode = !this._importModuleDynamically
          ? rewriteVmDynamicImport(this._code, 'globalThis.__home_vm_missing_import').code
          : this._code;
        this._filename = o.filename;
        this._lineOffset = o.lineOffset;
        this._columnOffset = o.columnOffset;
        this.cachedDataProduced = Boolean(o.produceCachedData);
        this.cachedDataRejected = isCachedDataRejected(o.cachedData, this._code);
        this.sourceMapURL = extractSourceMapURL(this._code);
        if (this.cachedDataProduced) {
          this.cachedData = Buffer.from(this._code, 'utf8');
        }
        // Validate syntax at construction time (matching V8/Node Script)
        try {
          // eslint-disable-next-line no-new-func
          new Function(this._execCode);
        } catch (err) {
          if (err instanceof SyntaxError) throw err;
        }
        Object.defineProperty(this, kVmScriptBrand, { value: true });
      }
      runInThisContext(options) {
        if (!isVmScript(this)) {
          throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Script', TypeError);
        }
        const e = parseScriptExecOpts(options, false);
        let runCode = this._execCode;
        let installedHostDyn = false;
        let prevHostDyn;
        if (this._importModuleDynamically) {
          const rwHost = rewriteVmDynamicImport(runCode, 'globalThis.__home_vm_dyn_import');
          if (rwHost.changed) {
            prevHostDyn = globalThis.__home_vm_dyn_import;
            try {
              Object.defineProperty(globalThis, '__home_vm_dyn_import', {
                value: (spec, importOpts) => runVmDynamicImport(this._importModuleDynamically, spec, this, importOpts, this._filename),
                writable: true,
                configurable: true,
                enumerable: false,
              });
              installedHostDyn = true;
              runCode = rwHost.code;
            } catch {}
          }
        }
        try {
          if (typeof nativeRunScript === 'function') {
            return nativeRunScript(runCode, this._filename, this._lineOffset, e.timeout, Boolean(e.breakOnSigint));
          }
          return origRunInThis(runCode, { filename: this._filename });
        } catch (err) {
          throw formatVmThrownStack(err, this._code, this._filename, this._lineOffset, this._columnOffset, options && typeof options === 'object' ? options.displayErrors : undefined);
        } finally {
          if (installedHostDyn) {
            if (prevHostDyn === undefined) { try { delete globalThis.__home_vm_dyn_import; } catch {} }
            else { try { globalThis.__home_vm_dyn_import = prevHostDyn; } catch {} }
          }
        }
      }
      runInContext(contextifiedObject, options) {
        if (!isVmScript(this)) {
          throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Script', TypeError);
        }
        if (contextifiedObject === null || typeof contextifiedObject !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "contextifiedObject" argument must be of type object.${vmReceived(contextifiedObject)}`, TypeError);
        }
        if (!contextMap.has(contextifiedObject)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "contextifiedObject" argument must be an vm.Context.${vmReceived(contextifiedObject)}`, TypeError);
        }
        const e = parseScriptExecOpts(options, false);
        const entry = contextMap.get(contextifiedObject);
        if (entry && entry.id > 0 && typeof nativeEvalRealm === 'function') {
          return evalInNativeRealm(entry, contextifiedObject, this._execCode, this._filename, this._lineOffset, e.timeout, this._importModuleDynamically, this, undefined, undefined, e.breakOnSigint);
        }
        return vmMod.runInContext(this._execCode, contextifiedObject, { filename: this._filename });
      }
      runInNewContext(contextObject, options) {
        if (!this || typeof this.runInContext !== 'function') {
          throw new TypeError('this.runInContext is not a function');
        }
        if (!isVmScript(this)) {
          throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Script', TypeError);
        }
        const e = parseScriptExecOpts(options, true);
        if (contextObject !== undefined && contextObject !== DONT_CONTEXTIFY && contextObject !== null && typeof contextObject === 'object' && contextMap.has(contextObject)) {
          const entry = contextMap.get(contextObject);
          if (entry && entry.id > 0 && typeof nativeEvalRealm === 'function') {
            return evalInNativeRealm(entry, contextObject, this._execCode, this._filename, this._lineOffset, e.timeout, this._importModuleDynamically, this, undefined, undefined, e.breakOnSigint);
          }
        }
        if (contextObject !== undefined && contextObject !== DONT_CONTEXTIFY && (typeof contextObject !== 'object' || contextObject === null)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "contextObject" argument must be of type object.${vmReceived(contextObject)}`, TypeError);
        }
        const entry = createNativeRealmEntry(e.contextName || 'VM Context', e.contextOrigin || '', e.contextCodeGeneration, undefined, e.microtaskMode);
        if (entry && typeof nativeEvalRealm === 'function') {
          const sandbox = (contextObject === undefined || contextObject === DONT_CONTEXTIFY) ? null : contextObject;
          try {
            return evalInNativeRealm(entry, sandbox, this._execCode, this._filename, this._lineOffset, e.timeout, this._importModuleDynamically, this, undefined, undefined, e.breakOnSigint);
          } finally {
            if (typeof nativeReleaseRealm === 'function') nativeReleaseRealm(entry.id);
          }
        }
        const ctx = vmMod.createContext(contextObject === DONT_CONTEXTIFY ? {} : contextObject, e.contextCodeGeneration ? { codeGeneration: e.contextCodeGeneration } : undefined);
        return this.runInContext(ctx, options);
      }
      createCachedData() {
        if (!isVmScript(this)) {
          throw nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Script', TypeError);
        }
        return Buffer.from(this._code, 'utf8');
      }
    }

    const ScriptProxy = typeof Proxy === 'function'
      ? new Proxy(Script, {
          apply() {
            throw new TypeError("Class constructor Script cannot be invoked without 'new'");
          },
        })
      : Script;
    try {
      Object.defineProperty(Script.prototype, 'constructor', {
        value: ScriptProxy,
        writable: true,
        configurable: true,
        enumerable: false,
      });
    } catch {}
    vmMod.Script = ScriptProxy;
    vmMod.createScript = function createScript(code, options) { return new ScriptProxy(code, options); };

    vmMod.compileFunction = function compileFunction(code, params = [], options = {}) {
      if (typeof code !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "code" argument must be of type string.${vmReceived(code)}`, TypeError);
      }
      const _vmUtil = builtins['node:util'] || builtins.util;
      const _vmIsProxy = _vmUtil && _vmUtil.types && typeof _vmUtil.types.isProxy === 'function' ? _vmUtil.types.isProxy : null;
      if (!Array.isArray(params) || (_vmIsProxy && _vmIsProxy(params))) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "params" argument must be an instance of Array.${vmReceived(params)}`, TypeError);
      }
      for (let i = 0; i < params.length; i++) {
        if (typeof params[i] !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "params[${i}]" argument must be of type string.${vmReceived(params[i])}`, TypeError);
        }
      }
      const o = parseScriptConstructOpts(options, false);
      const parsingContext = options && typeof options === 'object' ? options.parsingContext : undefined;
      if (parsingContext !== undefined) {
        if (parsingContext === null || typeof parsingContext !== 'object' || !contextMap.has(parsingContext)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.parsingContext" property must be an instance of Context.${vmReceived(parsingContext)}`, TypeError);
        }
      }
      const contextExtensions = options && typeof options === 'object' ? options.contextExtensions : undefined;
      if (contextExtensions !== undefined) {
        if (!Array.isArray(contextExtensions) || (_vmIsProxy && _vmIsProxy(contextExtensions))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.contextExtensions" property must be an instance of Array.${vmReceived(contextExtensions)}`, TypeError);
        }
        for (let i = 0; i < contextExtensions.length; i++) {
          if (typeof contextExtensions[i] !== 'object' || contextExtensions[i] === null) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.contextExtensions[${i}]" property must be of type object.${vmReceived(contextExtensions[i])}`, TypeError);
          }
        }
      }
      const paramList = params.join(', ');
      const cfRw = o.importModuleDynamically
        ? rewriteVmDynamicImport(code, '__home_vm_cf_import')
        : rewriteVmDynamicImport(code, 'globalThis.__home_vm_missing_import');
      const hasCustomDyn = Boolean(o.importModuleDynamically && cfRw.changed);
      const execCode = cfRw.code;
      const fnBodySrc = `(function(${paramList}) {\n${execCode}\n})`;
      let fn;
      const cfEntry = parsingContext ? contextMap.get(parsingContext) : null;
      const cfRealmPromise = cfEntry && cfEntry.global && typeof cfEntry.global.Promise === 'function' ? cfEntry.global.Promise : null;
      const cfDynImporter = hasCustomDyn
        ? (spec, importOpts) => {
            const p = runVmDynamicImport(o.importModuleDynamically, spec, fn, importOpts, o.filename);
            return cfRealmPromise ? new cfRealmPromise((res, rej) => p.then(res, rej)) : p;
          }
        : null;
      if (contextExtensions && contextExtensions.length > 0) {
        // Validate syntax first so SyntaxError matches plain body
        // eslint-disable-next-line no-new-func
        new Function(...params, execCode);
        let wrapped = `return (${fnBodySrc});`;
        for (let i = contextExtensions.length - 1; i >= 0; i--) {
          wrapped = `with (__exts[${i}]) { ${wrapped} }`;
        }
        if (parsingContext) {
          const factorySrc = `(function(__exts, __home_vm_cf_import) { ${wrapped} })`;
          const entry = contextMap.get(parsingContext);
          const factory = (entry && entry.id > 0 && typeof nativeEvalRealm === 'function')
            ? evalInNativeRealm(entry, parsingContext, factorySrc, o.filename, o.lineOffset, 0)
            : vmMod.runInContext(factorySrc, parsingContext, o);
          fn = factory(contextExtensions, cfDynImporter);
        } else {
          // eslint-disable-next-line no-new-func
          fn = (new Function('__exts', '__home_vm_cf_import', wrapped))(contextExtensions, cfDynImporter);
        }
      } else if (parsingContext) {
        const entry = contextMap.get(parsingContext);
        if (hasCustomDyn) {
          const factorySrc = `(function(__home_vm_cf_import) { return ${fnBodySrc}; })`;
          const factory = (entry && entry.id > 0 && typeof nativeEvalRealm === 'function')
            ? evalInNativeRealm(entry, parsingContext, factorySrc, o.filename, o.lineOffset, 0)
            : vmMod.runInContext(factorySrc, parsingContext, o);
          fn = factory(cfDynImporter);
        } else if (entry && entry.id > 0 && typeof nativeEvalRealm === 'function') {
          fn = evalInNativeRealm(entry, parsingContext, fnBodySrc, o.filename, o.lineOffset, 0);
        } else {
          fn = vmMod.runInContext(fnBodySrc, parsingContext, o);
        }
      } else if (hasCustomDyn) {
        // eslint-disable-next-line no-new-func
        fn = (new Function('__home_vm_cf_import', `return ${fnBodySrc};`))(cfDynImporter);
      } else {
        try {
          // eslint-disable-next-line no-new-func
          fn = new Function(...params, execCode);
        } catch (compileErr) {
          if (compileErr instanceof SyntaxError && /^\s*\}/.test(execCode)) {
            throw new SyntaxError("Unexpected token '}'");
          }
          throw compileErr;
        }
      }
      const toStrVal = `function (${paramList}) {\n${code}\n}`;
      try {
        Object.defineProperty(fn, 'toString', {
          value: function toString() { return toStrVal; },
          writable: true,
          configurable: true,
          enumerable: false,
        });
      } catch {}
      if (o.produceCachedData) fn.cachedData = Buffer.from(code, 'utf8');
      fn.cachedDataProduced = Boolean(o.produceCachedData);
      fn.cachedDataRejected = isCachedDataRejected(o.cachedData, code);
      return fn;
    };

    let measureMemoryWarned = false;
    vmMod.measureMemory = function measureMemory(options = {}) {
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${vmReceived(options)}`, TypeError);
      }
      const mode = options && options.mode !== undefined ? options.mode : 'summary';
      const execution = options && options.execution !== undefined ? options.execution : 'default';
      if (mode !== 'summary' && mode !== 'detailed') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The property "options.mode" must be "summary" or "detailed". Received ${String(mode)}`, TypeError);
      }
      if (execution !== 'default' && execution !== 'eager') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The property "options.execution" must be "default" or "eager". Received ${String(execution)}`, TypeError);
      }
      if (!measureMemoryWarned) {
        measureMemoryWarned = true;
        if (typeof process !== 'undefined' && typeof process.emitWarning === 'function') {
          process.emitWarning(
            'vm.measureMemory is an experimental feature and might change at any time',
            'ExperimentalWarning'
          );
        }
      }
      const stats = typeof nativeMeasureMemory === 'function'
        ? nativeMeasureMemory(execution === 'eager')
        : null;
      const heapBytes = stats && Number.isFinite(stats.heapBytes) ? stats.heapBytes : 0;
      const externalBytes = stats && Number.isFinite(stats.externalBytes) ? stats.externalBytes : 0;
      const totalEstimate = Math.max(4096, heapBytes + externalBytes);
      const totalLow = Math.max(4096, heapBytes);
      const totalHigh = totalEstimate + Math.max(4096, Math.floor(totalEstimate * 0.1));
      const result = {
        total: {
          jsMemoryEstimate: totalEstimate,
          jsMemoryRange: [totalLow, totalHigh],
        },
      };
      if (mode === 'detailed') {
        const realms = (stats && Array.isArray(stats.realms)) ? stats.realms : [];
        let otherSum = 0;
        const other = realms.map((r) => {
          const est = Math.max(4096, Number(r.estimate) || 4096);
          otherSum += est;
          return {
            jsMemoryEstimate: est,
            jsMemoryRange: [Math.floor(est * 0.8), Math.ceil(est * 1.2)],
            urls: r.origin ? [r.origin] : [],
          };
        });
        const currentEst = Math.max(4096, totalEstimate - otherSum);
        result.current = {
          jsMemoryEstimate: currentEst,
          jsMemoryRange: [Math.floor(currentEst * 0.8), Math.ceil(currentEst * 1.2)],
        };
        result.other = other;
        result.unattributed = {
          jsMemoryEstimate: externalBytes,
          jsMemoryRange: [0, externalBytes],
        };
      }
      return Promise.resolve(result);
    };

    // Experimental vm.Module, vm.SyntheticModule, vm.SourceTextModule
    const vmModuleState = new WeakMap();
    const vmCtxModCounter = new WeakMap();
    let vmGlobalModCounter = 0;
    const inspectCustomSym = Symbol.for('nodejs.util.inspect.custom');

    function nextVmModuleIdentifier(ctx) {
      if (ctx && typeof ctx === 'object') {
        const n = vmCtxModCounter.get(ctx) || 0;
        vmCtxModCounter.set(ctx, n + 1);
        return `vm:module(${n})`;
      }
      return `vm:module(${vmGlobalModCounter++})`;
    }

    function requireVmModuleState(self, expectedKind) {
      const st = (self && typeof self === 'object') ? vmModuleState.get(self) : null;
      if (!st || (expectedKind && st.kind !== expectedKind)) {
        const label = expectedKind || 'Module';
        throw nodeErr('ERR_INVALID_THIS', `Value of "this" must be of type ${label}`, TypeError);
      }
      return st;
    }

    function validateVmEvalOptions(options) {
      if (options === undefined) return { timeout: 0, breakOnSigint: false };
      if (options === null || typeof options !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${vmReceived(options)}`, TypeError);
      }
      const timeout = validateTimeout(options.timeout);
      if (options.breakOnSigint !== undefined && typeof options.breakOnSigint !== 'boolean') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.breakOnSigint" property must be of type boolean.${vmReceived(options.breakOnSigint)}`, TypeError);
      }
      return { timeout, breakOnSigint: Boolean(options.breakOnSigint) };
    }

    function parseEsmSource(code) {
      const imports = []; // { specifier, bindings: [{ imported, local, isNamespace }], attributes }
      const exportNames = new Set();
      const reExports = []; // { specifier, all, alias, names: [{ imported, exported }] }
      const depList = [];
      const depSeen = new Set();
      const moduleRequests = [];
      const addDep = (spec, attrs) => {
        if (!depSeen.has(spec)) {
          depSeen.add(spec);
          depList.push(spec);
        }
        moduleRequests.push({ specifier: spec, attributes: Object.assign(Object.create(null), attrs || {}) });
      };

      const lines = [];
      let transformed = String(code);
      // Strip block comments for top-level await detection (lightweight)
      // Transform static import statements
      transformed = transformed.replace(
        /(^|[;\n])[ \t]*import[ \t]+([\s\S]*?)[ \t]+from[ \t]+(['"])((?:\\.|(?!\3)[^\\\n])+)\3(?:[ \t]+(?:with|assert)[ \t]+(\{[^}]*\}))?[ \t]*;?/g,
        (full, lead, clause, q, spec, attrRaw) => {
          let attrs = {};
          if (attrRaw) {
            try { attrs = new Function(`return (${attrRaw});`)(); } catch {}
          }
          addDep(spec, attrs);
          const bindings = [];
          const trimmed = clause.trim();
          const starMatch = /^\*\s+as\s+([A-Za-z_$][\w$]*)$/.exec(trimmed);
          if (starMatch) {
            bindings.push({ imported: '*', local: starMatch[1], isNamespace: true });
          } else {
            const braceIdx = trimmed.indexOf('{');
            if (braceIdx === -1) {
              if (/^[A-Za-z_$][\w$]*$/.test(trimmed)) {
                bindings.push({ imported: 'default', local: trimmed, isNamespace: false });
              }
            } else {
              const before = trimmed.slice(0, braceIdx).replace(/,\s*$/, '').trim();
              if (before && /^[A-Za-z_$][\w$]*$/.test(before)) {
                bindings.push({ imported: 'default', local: before, isNamespace: false });
              }
              const inside = trimmed.slice(braceIdx + 1, trimmed.lastIndexOf('}')).trim();
              if (inside) {
                for (const part of inside.split(',')) {
                  const p = part.trim();
                  if (!p) continue;
                  const asM = /^([A-Za-z_$][\w$]*)\s+as\s+([A-Za-z_$][\w$]*)$/.exec(p);
                  if (asM) bindings.push({ imported: asM[1], local: asM[2], isNamespace: false });
                  else if (/^[A-Za-z_$][\w$]*$/.test(p)) bindings.push({ imported: p, local: p, isNamespace: false });
                }
              }
            }
          }
          imports.push({ specifier: spec, bindings, attributes: attrs });
          return `${lead}/* import ${spec} */;`;
        }
      );

      // Bare side-effect import: import 'foo';
      transformed = transformed.replace(
        /(^|[;\n])[ \t]*import[ \t]+(['"])((?:\\.|(?!\2)[^\\\n])+)\2(?:[ \t]+(?:with|assert)[ \t]+(\{[^}]*\}))?[ \t]*;?/g,
        (full, lead, q, spec, attrRaw) => {
          let attrs = {};
          if (attrRaw) {
            try { attrs = new Function(`return (${attrRaw});`)(); } catch {}
          }
          addDep(spec, attrs);
          imports.push({ specifier: spec, bindings: [], attributes: attrs });
          return `${lead}/* import ${spec} */;`;
        }
      );

      // Re-exports: export * [as ns] from 'foo';
      transformed = transformed.replace(
        /(^|[;\n])[ \t]*export[ \t]+\*(?:[ \t]+as[ \t]+([A-Za-z_$][\w$]*))?[ \t]+from[ \t]+(['"])((?:\\.|(?!\3)[^\\\n])+)\3[ \t]*;?/g,
        (full, lead, alias, q, spec) => {
          addDep(spec, {});
          if (alias) exportNames.add(alias);
          reExports.push({ specifier: spec, all: !alias, alias: alias || null, names: [] });
          return `${lead}/* export * from ${spec} */;`;
        }
      );

      // Re-exports: export { a, b as c } from 'foo';
      transformed = transformed.replace(
        /(^|[;\n])[ \t]*export[ \t]*\{([^}]*)\}[ \t]+from[ \t]+(['"])((?:\\.|(?!\3)[^\\\n])+)\3[ \t]*;?/g,
        (full, lead, inside, q, spec) => {
          addDep(spec, {});
          const names = [];
          for (const part of inside.split(',')) {
            const p = part.trim();
            if (!p) continue;
            const asM = /^([A-Za-z_$][\w$]*)\s+as\s+([A-Za-z_$][\w$]*)$/.exec(p);
            if (asM) { names.push({ imported: asM[1], exported: asM[2] }); exportNames.add(asM[2]); }
            else { names.push({ imported: p, exported: p }); exportNames.add(p); }
          }
          reExports.push({ specifier: spec, all: false, alias: null, names });
          return `${lead}/* export {} from ${spec} */;`;
        }
      );

      // export default ...
      transformed = transformed.replace(
        /(^|[;\n])[ \t]*export[ \t]+default[ \t]+/g,
        (full, lead) => {
          exportNames.add('default');
          return `${lead}__vmExports.default = `;
        }
      );

      // export async function name / export function name / export class name
      const hoistedLines = [];
      transformed = transformed.replace(
        /(^|[;\n])[ \t]*export[ \t]+(async[ \t]+function\*?|function\*?|class)[ \t]+([A-Za-z_$][\w$]*)/g,
        (full, lead, kw, name) => {
          exportNames.add(name);
          if (kw.includes('function')) {
            hoistedLines.push(`__vmExportGetters[${JSON.stringify(name)}] = () => ${name};`);
          } else {
            lines.push(`__vmExportGetters[${JSON.stringify(name)}] = () => ${name};`);
          }
          return `${lead}${kw} ${name}`;
        }
      );

      // export const/let/var a = 1, b = 2 ...
      transformed = transformed.replace(
        /(^|[;\n])[ \t]*export[ \t]+(const|let|var)[ \t]+([^\n;]+)/g,
        (full, lead, kw, rest) => {
          // Extract top-level comma-separated binding names (depth 0)
          let depth = 0;
          let inStr = null;
          let segStart = 0;
          const parts = [];
          for (let i = 0; i <= rest.length; i++) {
            const ch = i < rest.length ? rest[i] : ',';
            if (inStr) {
              if (ch === '\\') { i++; continue; }
              if (ch === inStr) inStr = null;
              continue;
            }
            if (ch === '"' || ch === "'" || ch === '`') { inStr = ch; continue; }
            if (ch === '(' || ch === '[' || ch === '{') { depth++; continue; }
            if (ch === ')' || ch === ']' || ch === '}') { depth--; continue; }
            if (i === rest.length || (ch === ',' && depth === 0)) {
              parts.push(rest.slice(segStart, i).trim());
              segStart = i + 1;
            }
          }
          for (let i = 0; i < parts.length; i++) {
            const m = /^([A-Za-z_$][\w$]*)/.exec(parts[i]);
            if (m) {
              exportNames.add(m[1]);
              hoistedLines.push(`__vmExportGetters[${JSON.stringify(m[1])}] = () => ${m[1]};`);
            }
          }
          return `${lead}${kw} ${rest}`;
        }
      );

      // export { a, b as c };
      transformed = transformed.replace(
        /(^|[;\n])[ \t]*export[ \t]*\{([^}]*)\}[ \t]*;?/g,
        (full, lead, inside) => {
          const out = [];
          for (const part of inside.split(',')) {
            const p = part.trim();
            if (!p) continue;
            const asM = /^([A-Za-z_$][\w$]*)\s+as\s+([A-Za-z_$][\w$]*)$/.exec(p);
            const loc = asM ? asM[1] : p;
            const exp = asM ? asM[2] : p;
            exportNames.add(exp);
            out.push(`__vmExportGetters[${JSON.stringify(exp)}] = () => ${loc};`);
          }
          return `${lead}${out.join(' ')}`;
        }
      );

      // import.meta -> __vmImportMeta
      transformed = transformed.replace(/\bimport\.meta\b/g, '__vmImportMeta');
      // dynamic import(...) -> __vmDynamicImport(...) (skipping strings and comments)
      transformed = rewriteVmDynamicImport(transformed, '__vmDynamicImport').code;

      // Detect top-level await by testing whether non-async Function parses it cleanly vs async Function
      let hasTLA = false;
      const bodyWithExports = `${hoistedLines.join('\n')}\n${transformed}\n${lines.join('\n')}`;
      try {
        // eslint-disable-next-line no-new-func
        new Function('__vmImportMeta', '__vmDynamicImport', '__vmExports', '__vmExportGetters', bodyWithExports);
      } catch (syncErr) {
        if (syncErr instanceof SyntaxError && /\bawait\b/.test(transformed)) {
          // Validate as async function
          // eslint-disable-next-line no-new-func
          new Function('__vmImportMeta', '__vmDynamicImport', '__vmExports', '__vmExportGetters', `return (async () => {\n${bodyWithExports}\n})();`);
          hasTLA = true;
        } else {
          throw syncErr;
        }
      }

      return {
        imports,
        reExports,
        exportNames: Array.from(exportNames),
        dependencySpecifiers: Object.freeze(depList),
        moduleRequests: Object.freeze(moduleRequests),
        hasTopLevelAwait: hasTLA,
        transformedBody: bodyWithExports,
      };
    }

    function buildModuleNamespace(state) {
      if (state.namespaceObj) return state.namespaceObj;
      const ns = Object.create(null);
      Object.defineProperty(ns, Symbol.toStringTag, { value: 'Module', configurable: false, enumerable: false, writable: false });
      const keys = Array.from(state.exports.keys()).sort();
      for (let i = 0; i < keys.length; i++) {
        const k = keys[i];
        Object.defineProperty(ns, k, {
          enumerable: true,
          configurable: false,
          get() {
            const entry = state.exports.get(k);
            if (state.kind === 'SourceTextModule' && entry && entry.initialized === false) {
              throw new ReferenceError(`Cannot access '${k}' before initialization`);
            }
            if (entry && typeof entry.get === 'function') return entry.get();
            return entry ? entry.value : undefined;
          },
        });
      }
      state.namespaceObj = ns;
      return ns;
    }

    class Module {
      constructor() {
        if (new.target === Module) {
          throw new TypeError('Module is not a constructor');
        }
      }
      get identifier() { return requireVmModuleState(this).identifier; }
      get context() { return requireVmModuleState(this).context; }
      get status() { return requireVmModuleState(this).status; }
      get error() {
        const st = requireVmModuleState(this);
        if (st.status !== 'errored') {
          throw nodeErr('ERR_VM_MODULE_STATUS', 'Module status must be errored');
        }
        return st.error;
      }
      get namespace() {
        const st = requireVmModuleState(this);
        if (st.status === 'unlinked' || st.status === 'linking') {
          throw nodeErr('ERR_VM_MODULE_STATUS', 'Module status must not be unlinked or linking');
        }
        return buildModuleNamespace(st);
      }
      [inspectCustomSym](depth, options, inspectFn) {
        const st = requireVmModuleState(this);
        const ctorName = (this.constructor && this.constructor.name) || st.kind || 'Module';
        if (typeof depth === 'number' && depth < 0) return `[${ctorName}]`;
        const fmt = typeof inspectFn === 'function'
          ? inspectFn
          : (builtins.util && typeof builtins.util.inspect === 'function' ? builtins.util.inspect : (v) => String(v));
        const nextOpts = Object.assign({}, options, { depth: typeof depth === 'number' ? depth - 1 : options && options.depth });
        const ctxStr = fmt(st.context, nextOpts);
        return `${ctorName} {\n  status: '${st.status}',\n  identifier: '${st.identifier}',\n  context: ${ctxStr}\n}`;
      }
      async link(linker) {
        const st = requireVmModuleState(this);
        if (typeof linker !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "linker" argument must be of type function.${vmReceived(linker)}`, TypeError);
        }
        if (st.kind === 'SyntheticModule') {
          if (st.explicitlyLinked) {
            throw nodeErr('ERR_VM_MODULE_ALREADY_LINKED', 'Module has already been linked');
          }
          st.explicitlyLinked = true;
          st.status = 'linked';
          return;
        }
        if (st.status === 'linked' || st.status === 'evaluated' || st.status === 'errored') {
          throw nodeErr('ERR_VM_MODULE_ALREADY_LINKED', 'Module has already been linked');
        }
        if (st.status === 'linking') {
          throw nodeErr('ERR_VM_MODULE_STATUS', 'Module is currently linking');
        }
        return this._linkInternal(linker, new Set());
      }
      evaluate(options) {
        const kPromiseState = Symbol.for('home.promiseInspectState');
        const tagResolved = (val) => {
          const p = Promise.resolve(val);
          try { Object.defineProperty(p, kPromiseState, { value: { status: 'fulfilled', value: val }, configurable: true }); } catch {}
          return p;
        };
        const tagRejected = (err) => {
          const p = Promise.reject(err);
          try { Object.defineProperty(p, kPromiseState, { value: { status: 'rejected', reason: err }, configurable: true }); } catch {}
          return p;
        };
        const st = (this && typeof this === 'object') ? vmModuleState.get(this) : null;
        if (!st) {
          return tagRejected(nodeErr('ERR_INVALID_THIS', 'Value of "this" must be of type Module', TypeError));
        }
        let evalOpts;
        try {
          evalOpts = validateVmEvalOptions(options);
        } catch (err) {
          return tagRejected(err);
        }
        if (st.kind === 'SyntheticModule') {
          if (st.status === 'evaluating') {
            return tagRejected(nodeErr('ERR_VM_MODULE_STATUS', 'Module status must be one of linked, evaluated, or errored'));
          }
          if (st.status === 'evaluated') return tagResolved(undefined);
          if (st.status === 'errored') return tagRejected(st.error);
          st.status = 'evaluating';
          try {
            st.evaluateCallback.call(this);
            st.status = 'evaluated';
            return tagResolved(undefined);
          } catch (err) {
            st.status = 'errored';
            st.error = err;
            return tagRejected(err);
          }
        }
        if (st.status !== 'linked' && st.status !== 'evaluated' && st.status !== 'errored') {
          return tagRejected(nodeErr('ERR_VM_MODULE_STATUS', 'Module status must be one of linked, evaluated, or errored'));
        }
        if (st.status === 'errored') return tagRejected(st.error);
        return this._evaluateInternal(evalOpts, new Set());
      }
    }

    class SyntheticModule extends Module {
      constructor(exportNames, evaluateCallback, options = {}) {
        super();
        if (!Array.isArray(exportNames)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "exportNames" argument must be an Array of unique strings.${vmReceived(exportNames)}`, TypeError);
        }
        const seen = new Set();
        for (let i = 0; i < exportNames.length; i++) {
          const name = exportNames[i];
          if (typeof name !== 'string') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "exportNames" argument must be an Array of unique strings.${vmReceived(name)}`, TypeError);
          }
          if (seen.has(name)) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'exportNames.${name}' is duplicated. Received '${name}'`, TypeError);
          }
          seen.add(name);
        }
        if (typeof evaluateCallback !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "evaluateCallback" argument must be of type function.${vmReceived(evaluateCallback)}`, TypeError);
        }
        if (options !== undefined && (typeof options !== 'object' || options === null)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${vmReceived(options)}`, TypeError);
        }
        const opts = options || {};
        if (opts.identifier !== undefined && typeof opts.identifier !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.identifier" property must be of type string.${vmReceived(opts.identifier)}`, TypeError);
        }
        let ctx = undefined;
        if (opts.context !== undefined) {
          if (opts.context === null || typeof opts.context !== 'object' || !contextMap.has(opts.context)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.context" property must be an instance of Context.${vmReceived(opts.context)}`, TypeError);
          }
          ctx = opts.context;
        }
        const exportsMap = new Map();
        for (const name of exportNames) {
          exportsMap.set(name, { value: undefined, get: null });
        }
        const st = {
          kind: 'SyntheticModule',
          identifier: opts.identifier !== undefined ? opts.identifier : nextVmModuleIdentifier(ctx),
          context: ctx,
          status: 'linked',
          explicitlyLinked: false,
          error: undefined,
          exports: exportsMap,
          namespaceObj: null,
          evaluateCallback,
          linkedDeps: new Map(),
          hasTopLevelAwait: false,
        };
        vmModuleState.set(this, st);
      }
      setExport(name, value) {
        const st = requireVmModuleState(this, 'SyntheticModule');
        if (typeof name !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "name" argument must be of type string.${vmReceived(name)}`, TypeError);
        }
        if (!st.exports.has(name)) {
          throw new ReferenceError(`Export '${name}' is not defined in module`);
        }
        st.exports.get(name).value = value;
      }
    }

    class SourceTextModule extends Module {
      constructor(code, options = {}) {
        super();
        if (typeof code !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "code" argument must be of type string.${vmReceived(code)}`, TypeError);
        }
        if (options !== undefined && (typeof options !== 'object' || options === null)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.${vmReceived(options)}`, TypeError);
        }
        const opts = options || {};
        if (opts.identifier !== undefined && typeof opts.identifier !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.identifier" property must be of type string.${vmReceived(opts.identifier)}`, TypeError);
        }
        let ctx = undefined;
        if (opts.context !== undefined) {
          if (opts.context === null || typeof opts.context !== 'object' || !contextMap.has(opts.context)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.context" property must be an instance of Context.${vmReceived(opts.context)}`, TypeError);
          }
          ctx = opts.context;
        }
        if (opts.lineOffset !== undefined && (typeof opts.lineOffset !== 'number' || !Number.isInteger(opts.lineOffset))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.lineOffset" property must be of type number.${vmReceived(opts.lineOffset)}`, TypeError);
        }
        if (opts.columnOffset !== undefined && (typeof opts.columnOffset !== 'number' || !Number.isInteger(opts.columnOffset))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.columnOffset" property must be of type number.${vmReceived(opts.columnOffset)}`, TypeError);
        }
        if (opts.cachedData !== undefined && !ArrayBuffer.isView(opts.cachedData)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.cachedData" property must be an instance of Buffer, TypedArray, or DataView.${vmReceived(opts.cachedData)}`, TypeError);
        }
        if (opts.initializeImportMeta !== undefined && typeof opts.initializeImportMeta !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.initializeImportMeta" property must be of type function.${vmReceived(opts.initializeImportMeta)}`, TypeError);
        }
        if (opts.importModuleDynamically !== undefined && opts.importModuleDynamically !== USE_MAIN_CONTEXT_DEFAULT_LOADER && typeof opts.importModuleDynamically !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.importModuleDynamically" property must be of type function.${vmReceived(opts.importModuleDynamically)}`, TypeError);
        }
        if (opts.cachedData !== undefined && isCachedDataRejected(opts.cachedData, code)) {
          throw nodeErr('ERR_VM_MODULE_CACHED_DATA_REJECTED', 'The cached data was rejected');
        }
        const parsed = parseEsmSource(code);
        const exportsMap = new Map();
        for (const name of parsed.exportNames) {
          exportsMap.set(name, { value: undefined, get: null, initialized: false });
        }
        const st = {
          kind: 'SourceTextModule',
          code,
          identifier: opts.identifier !== undefined ? opts.identifier : nextVmModuleIdentifier(ctx),
          context: ctx,
          lineOffset: opts.lineOffset || 0,
          columnOffset: opts.columnOffset || 0,
          initializeImportMeta: opts.initializeImportMeta || null,
          importModuleDynamically: opts.importModuleDynamically || null,
          status: 'unlinked',
          requestsLinked: false,
          error: undefined,
          parsed,
          exports: exportsMap,
          namespaceObj: null,
          linkedDeps: new Map(),
          evalPromise: null,
          hasTopLevelAwait: parsed.hasTopLevelAwait,
        };
        vmModuleState.set(this, st);
        this.cachedDataRejected = isCachedDataRejected(opts.cachedData, code);
      }
      get dependencySpecifiers() {
        return requireVmModuleState(this, 'SourceTextModule').parsed.dependencySpecifiers;
      }
      get moduleRequests() {
        return requireVmModuleState(this, 'SourceTextModule').parsed.moduleRequests;
      }
      hasTopLevelAwait() {
        return requireVmModuleState(this, 'SourceTextModule').hasTopLevelAwait;
      }
      hasAsyncGraph() {
        const st = requireVmModuleState(this, 'SourceTextModule');
        if (st.status === 'unlinked' || st.status === 'linking') {
          throw nodeErr('ERR_VM_MODULE_STATUS', 'Module status must not be unlinked or linking');
        }
        const visited = new Set();
        const walk = (mod) => {
          if (visited.has(mod)) return false;
          visited.add(mod);
          const mst = vmModuleState.get(mod);
          if (!mst) return false;
          if (mst.hasTopLevelAwait) return true;
          for (const dep of mst.linkedDeps.values()) {
            if (walk(dep)) return true;
          }
          return false;
        };
        return walk(this);
      }
      createCachedData() {
        const st = requireVmModuleState(this, 'SourceTextModule');
        if (st.status === 'evaluating' || st.status === 'evaluated' || st.status === 'errored') {
          throw nodeErr('ERR_VM_MODULE_CANNOT_CREATE_CACHED_DATA', 'Cached data cannot be created for a module which has been evaluated');
        }
        return Buffer.from(st.code, 'utf8');
      }
      linkRequests(modules) {
        const st = requireVmModuleState(this, 'SourceTextModule');
        if (!Array.isArray(modules)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "modules" argument must be an instance of Array.${vmReceived(modules)}`, TypeError);
        }
        if (st.status !== 'unlinked' && st.status !== 'linking') {
          throw nodeErr('ERR_VM_MODULE_STATUS', 'Module must be unlinked');
        }
        if (modules.length !== st.parsed.moduleRequests.length) {
          throw nodeErr('ERR_VM_MODULE_LINK_FAILURE', `Expected ${st.parsed.moduleRequests.length} modules, received ${modules.length}`);
        }
        for (let i = 0; i < modules.length; i++) {
          const dep = modules[i];
          const depSt = (dep && typeof dep === 'object') ? vmModuleState.get(dep) : null;
          if (!depSt) {
            throw nodeErr('ERR_VM_MODULE_NOT_MODULE', 'Provided module is not an instance of Module');
          }
          if (depSt.context !== st.context) {
            throw nodeErr('ERR_VM_MODULE_DIFFERENT_CONTEXT', 'Linked modules must use the same context');
          }
          if (depSt.status === 'errored') {
            const linkErr = nodeErr('ERR_VM_MODULE_LINK_FAILURE', `request for '${st.parsed.moduleRequests[i].specifier}' resolved to an errored module`);
            linkErr.cause = depSt.error;
            throw linkErr;
          }
          st.linkedDeps.set(st.parsed.moduleRequests[i].specifier, dep);
        }
        st.requestsLinked = true;
      }
      instantiate() {
        requireVmModuleState(this, 'SourceTextModule');
        const graph = new Set();
        this._instantiateCollect(graph);
        // Fixed-point propagate export * across circular re-export graphs
        let changed = true;
        while (changed) {
          changed = false;
          for (const mod of graph) {
            const st = vmModuleState.get(mod);
            if (!st || st.kind !== 'SourceTextModule') continue;
            for (const rx of st.parsed.reExports) {
              const dep = st.linkedDeps.get(rx.specifier);
              const depSt = vmModuleState.get(dep);
              if (!depSt) continue;
              if (rx.all) {
                for (const k of depSt.exports.keys()) {
                  if (k !== 'default' && !st.exports.has(k)) {
                    st.exports.set(k, { value: undefined, get: () => buildModuleNamespace(depSt)[k], initialized: true });
                    changed = true;
                  }
                }
              } else if (rx.alias) {
                if (!st.exports.has(rx.alias) || st.exports.get(rx.alias).initialized === false) {
                  st.exports.set(rx.alias, { value: undefined, get: () => buildModuleNamespace(depSt), initialized: true });
                  changed = true;
                }
              } else {
                for (const n of rx.names) {
                  if (!depSt.exports.has(n.imported)) {
                    throw new SyntaxError(`The requested module '${rx.specifier}' does not provide an export named '${n.imported}'`);
                  }
                  if (!st.exports.has(n.exported) || st.exports.get(n.exported).initialized === false) {
                    st.exports.set(n.exported, { value: undefined, get: () => buildModuleNamespace(depSt)[n.imported], initialized: true });
                    changed = true;
                  }
                }
              }
            }
          }
        }
        for (const mod of graph) {
          const st = vmModuleState.get(mod);
          if (!st || st.kind !== 'SourceTextModule') continue;
          for (const imp of st.parsed.imports) {
            const dep = st.linkedDeps.get(imp.specifier);
            const depSt = vmModuleState.get(dep);
            if (!depSt) continue;
            for (const b of imp.bindings) {
              if (!b.isNamespace && !depSt.exports.has(b.imported)) {
                throw new SyntaxError(`The requested module '${imp.specifier}' does not provide an export named '${b.imported}'`);
              }
            }
          }
          if (st.status === 'unlinked' || st.status === 'linking') st.status = 'linked';
        }
      }
      _instantiateCollect(visited) {
        const st = requireVmModuleState(this, 'SourceTextModule');
        if (visited.has(this)) return;
        if (st.status === 'unlinked' && !st.requestsLinked) {
          throw nodeErr('ERR_VM_MODULE_LINK_FAILURE', 'Module requests have not been linked');
        }
        visited.add(this);
        for (let i = 0; i < st.parsed.moduleRequests.length; i++) {
          const spec = st.parsed.moduleRequests[i].specifier;
          if (!st.linkedDeps.has(spec)) {
            throw nodeErr('ERR_VM_MODULE_LINK_FAILURE', `request for '${spec}' is not in cache`);
          }
        }
        for (const dep of st.linkedDeps.values()) {
          const depSt = vmModuleState.get(dep);
          if (depSt && depSt.kind === 'SourceTextModule') {
            if (depSt.status === 'unlinked' && !depSt.requestsLinked && depSt.parsed.moduleRequests.length === 0) {
              depSt.requestsLinked = true;
            }
            dep._instantiateCollect(visited);
          }
        }
      }
      async _linkInternal(linker, activeSet) {
        const st = requireVmModuleState(this, 'SourceTextModule');
        if (st.status === 'linked' || st.status === 'evaluated') return;
        if (activeSet.has(this)) return;
        activeSet.add(this);
        st.status = 'linking';
        try {
          if (st.parsed.moduleRequests.length === 0) {
            await Promise.resolve();
          } else {
            const resolvedDeps = await Promise.all(
              st.parsed.moduleRequests.map(async (req) => {
                const spec = req.specifier;
                const dep = await linker(spec, this, { attributes: req.attributes, assert: req.attributes });
                const depSt = (dep && typeof dep === 'object') ? vmModuleState.get(dep) : null;
                if (!depSt) {
                  throw nodeErr('ERR_VM_MODULE_NOT_MODULE', 'Provided module is not an instance of Module');
                }
                if (depSt.context !== st.context) {
                  throw nodeErr('ERR_VM_MODULE_DIFFERENT_CONTEXT', 'Linked modules must use the same context');
                }
                if (depSt.status === 'errored') {
                  const linkErr = nodeErr('ERR_VM_MODULE_LINK_FAILURE', `request for '${spec}' resolved to an errored module`);
                  linkErr.cause = depSt.error;
                  throw linkErr;
                }
                st.linkedDeps.set(spec, dep);
                return { dep, depSt };
              })
            );
            await Promise.all(
              resolvedDeps.map(async ({ dep, depSt }) => {
                if (depSt.kind === 'SourceTextModule' && depSt.status === 'unlinked') {
                  await dep._linkInternal(linker, activeSet);
                }
              })
            );
          }
          st.requestsLinked = true;
          this.instantiate();
        } catch (err) {
          st.status = 'errored';
          st.error = err;
          throw err;
        }
      }
      _buildRunnerAndScopes(st, evalOpts) {
        const importMeta = Object.create(null);
        if (typeof st.initializeImportMeta === 'function') {
          st.initializeImportMeta(importMeta, this);
        }
        const modCtxEntry = st.context !== undefined ? contextMap.get(st.context) : null;
        const modRealmPromise = modCtxEntry && modCtxEntry.global && typeof modCtxEntry.global.Promise === 'function' ? modCtxEntry.global.Promise : null;
        const dynamicImport = (specifier, importOpts) => {
          const p = runVmDynamicImport(st.importModuleDynamically, specifier, this, importOpts, st.identifier);
          return modRealmPromise ? new modRealmPromise((res, rej) => p.then(res, rej)) : p;
        };
        const importScope = Object.create(null);
        let hasImports = false;
        for (const imp of st.parsed.imports) {
          const dep = st.linkedDeps.get(imp.specifier);
          const depSt = vmModuleState.get(dep);
          if (!depSt) continue;
          const depNs = buildModuleNamespace(depSt);
          for (const b of imp.bindings) {
            hasImports = true;
            if (b.isNamespace) {
              Object.defineProperty(importScope, b.local, {
                enumerable: true,
                configurable: true,
                get() { return depNs; },
              });
            } else {
              const importedKey = b.imported;
              Object.defineProperty(importScope, b.local, {
                enumerable: true,
                configurable: true,
                get() { return depNs[importedKey]; },
              });
            }
          }
        }
        const exportVals = new Proxy(Object.create(null), {
          set(target, prop, value) {
            target[prop] = value;
            st.exports.set(prop, { value, get: null, initialized: true });
            return true;
          },
        });
        const exportGetters = new Proxy(Object.create(null), {
          set(target, prop, fn) {
            target[prop] = fn;
            st.exports.set(prop, { value: undefined, get: fn, initialized: true });
            return true;
          },
        });
        const body = st.parsed.hasTopLevelAwait
          ? `return (async () => {\n${st.parsed.transformedBody}\n})();`
          : st.parsed.transformedBody;
        const execSrc = hasImports
          ? `(function(__vmImports, __vmImportMeta, __vmDynamicImport, __vmExports, __vmExportGetters) { with (__vmImports) { ${body} } })`
          : `(function(__vmImports, __vmImportMeta, __vmDynamicImport, __vmExports, __vmExportGetters) { ${body} })`;

        let runner;
        if (st.context !== undefined) {
          const ctxEntry = contextMap.get(st.context);
          if (ctxEntry && ctxEntry.id > 0 && typeof nativeEvalRealm === 'function') {
            runner = evalInNativeRealm(ctxEntry, st.context, execSrc, st.identifier, st.lineOffset, evalOpts.timeout);
          } else {
            runner = vmMod.runInContext(execSrc, st.context, { filename: st.identifier, timeout: evalOpts.timeout || undefined });
          }
        } else {
          runner = evalOpts.timeout > 0
            ? vmMod.runInThisContext(execSrc, { filename: st.identifier, timeout: evalOpts.timeout })
            // eslint-disable-next-line no-new-func
            : (new Function(`return ${execSrc};`))();
        }
        return { runner, importScope, importMeta, dynamicImport, exportVals, exportGetters };
      }
      _evaluateSyncInternal(evalOpts, evalSet) {
        const st = requireVmModuleState(this, 'SourceTextModule');
        if (st.status === 'evaluated') return;
        if (st.status === 'errored') throw st.error;
        if (evalSet.has(this)) return;
        evalSet.add(this);
        st.status = 'evaluating';
        try {
          for (const dep of st.linkedDeps.values()) {
            const depSt = vmModuleState.get(dep);
            if (!depSt) continue;
            if (depSt.status === 'errored') throw depSt.error;
            if (depSt.status === 'linked') {
              if (depSt.kind === 'SourceTextModule') {
                dep._evaluateSyncInternal(evalOpts, evalSet);
              } else {
                const subOpts = evalOpts.timeout > 0 ? { timeout: evalOpts.timeout, breakOnSigint: evalOpts.breakOnSigint } : undefined;
                dep.evaluate(subOpts);
                if (depSt.status === 'errored') throw depSt.error;
              }
            }
          }
          const { runner, importScope, importMeta, dynamicImport, exportVals, exportGetters } = this._buildRunnerAndScopes(st, evalOpts);
          const ctxEntry = st.context !== undefined ? contextMap.get(st.context) : null;
          const shouldSyncMod = Boolean(ctxEntry && ctxEntry.id > 0 && st.context && st.context !== ctxEntry.global);
          const beforeKeys = shouldSyncMod ? new Set(Reflect.ownKeys(st.context)) : null;
          const protoSnaps = shouldSyncMod ? syncInToRealm(st.context, ctxEntry.global) : null;
          try {
            const runBody = () => {
              runner.call(undefined, importScope, importMeta, dynamicImport, exportVals, exportGetters);
              if (ctxEntry && typeof ctxEntry._drainMicrotasks === 'function') {
                ctxEntry._drainMicrotasks();
              }
            };
            if (evalOpts.timeout > 0 && ctxEntry && ctxEntry.id > 0 && typeof nativeEvalRealm === 'function') {
              try {
                Object.defineProperty(ctxEntry.global, '__home_vm_mod_exec', { value: runBody, configurable: true, writable: true, enumerable: false });
                runWithVmDeadline(evalOpts.timeout, (effTimeout) =>
                  nativeEvalRealm(ctxEntry.id, 'globalThis.__home_vm_mod_exec()', st.identifier, st.lineOffset, effTimeout)
                );
              } finally {
                try { delete ctxEntry.global.__home_vm_mod_exec; } catch {}
              }
            } else if (evalOpts.timeout > 0 && typeof nativeRunScript === 'function') {
              try {
                Object.defineProperty(globalThis, '__home_vm_mod_exec', { value: runBody, configurable: true, writable: true, enumerable: false });
                runWithVmDeadline(evalOpts.timeout, (effTimeout) =>
                  nativeRunScript('globalThis.__home_vm_mod_exec()', st.identifier, st.lineOffset, effTimeout)
                );
              } finally {
                try { delete globalThis.__home_vm_mod_exec; } catch {}
              }
            } else {
              runBody();
            }
          } finally {
            if (shouldSyncMod) syncOutFromRealm(st.context, ctxEntry.global, ctxEntry.baselineKeys, ctxEntry.initialValues, beforeKeys, protoSnaps, null);
          }
          st.status = 'evaluated';
        } catch (err) {
          st.status = 'errored';
          st.error = err;
          throw err;
        }
      }
      _evaluateInternal(evalOpts, evalSet) {
        const kPromiseState = Symbol.for('home.promiseInspectState');
        const tagResolved = (val) => {
          const p = Promise.resolve(val);
          try { Object.defineProperty(p, kPromiseState, { value: { status: 'fulfilled', value: val }, configurable: true }); } catch {}
          return p;
        };
        const tagRejected = (err) => {
          const p = Promise.reject(err);
          try { Object.defineProperty(p, kPromiseState, { value: { status: 'rejected', reason: err }, configurable: true }); } catch {}
          return p;
        };
        const st = requireVmModuleState(this, 'SourceTextModule');
        if (st.status === 'evaluated') {
          const ctxEntry = st.context !== undefined ? contextMap.get(st.context) : null;
          if (ctxEntry && typeof ctxEntry._drainMicrotasks === 'function') {
            try {
              if (evalOpts.timeout > 0 && ctxEntry.id > 0 && typeof nativeEvalRealm === 'function') {
                try {
                  Object.defineProperty(ctxEntry.global, '__home_vm_drain', { value: ctxEntry._drainMicrotasks, configurable: true, writable: true, enumerable: false });
                  runWithVmDeadline(evalOpts.timeout, (effTimeout) =>
                    nativeEvalRealm(ctxEntry.id, 'globalThis.__home_vm_drain()', st.identifier, st.lineOffset, effTimeout)
                  );
                } finally {
                  try { delete ctxEntry.global.__home_vm_drain; } catch {}
                }
              } else {
                ctxEntry._drainMicrotasks();
              }
            } catch (err) {
              return tagRejected(err);
            }
          }
          return tagResolved(undefined);
        }
        if (st.status === 'errored') return tagRejected(st.error);
        if (st.status === 'evaluating' && st.evalPromise) return st.evalPromise;
        if (evalSet.has(this)) return tagResolved(undefined);

        if (!this.hasAsyncGraph()) {
          try {
            this._evaluateSyncInternal(evalOpts, evalSet);
            const p = tagResolved(undefined);
            st.evalPromise = p;
            return p;
          } catch (err) {
            const p = tagRejected(err);
            st.evalPromise = p;
            return p;
          }
        }

        evalSet.add(this);
        st.status = 'evaluating';
        const subOpts = evalOpts.timeout > 0 ? { timeout: evalOpts.timeout, breakOnSigint: evalOpts.breakOnSigint } : undefined;

        const run = async () => {
          try {
            for (const dep of st.linkedDeps.values()) {
              const depSt = vmModuleState.get(dep);
              if (depSt && (depSt.status === 'linked' || depSt.status === 'evaluating')) {
                if (depSt.kind === 'SourceTextModule') {
                  await dep._evaluateInternal(evalOpts, evalSet);
                } else {
                  await dep.evaluate(subOpts);
                }
              }
            }
            const { runner, importScope, importMeta, dynamicImport, exportVals, exportGetters } = this._buildRunnerAndScopes(st, evalOpts);
            const ctxEntry = st.context !== undefined ? contextMap.get(st.context) : null;
            const shouldSyncMod = Boolean(ctxEntry && ctxEntry.id > 0 && st.context && st.context !== ctxEntry.global);
            const beforeKeys = shouldSyncMod ? new Set(Reflect.ownKeys(st.context)) : null;
            const protoSnaps = shouldSyncMod ? syncInToRealm(st.context, ctxEntry.global) : null;
            try {
              const execRet = runner.call(undefined, importScope, importMeta, dynamicImport, exportVals, exportGetters);
              if (st.parsed.hasTopLevelAwait) {
                await execRet;
              }
            } finally {
              if (shouldSyncMod) syncOutFromRealm(st.context, ctxEntry.global, ctxEntry.baselineKeys, ctxEntry.initialValues, beforeKeys, protoSnaps, null);
            }
            st.status = 'evaluated';
          } catch (err) {
            st.status = 'errored';
            st.error = err;
            throw err;
          }
        };

        const evalP = run();
        evalP.then(
          (val) => { try { Object.defineProperty(evalP, kPromiseState, { value: { status: 'fulfilled', value: val }, configurable: true }); } catch {} },
          (err) => { try { Object.defineProperty(evalP, kPromiseState, { value: { status: 'rejected', reason: err }, configurable: true }); } catch {} }
        );
        st.evalPromise = evalP;
        return st.evalPromise;
      }
    }

    vmMod.Module = Module;
    vmMod.SyntheticModule = SyntheticModule;
    vmMod.SourceTextModule = SourceTextModule;
    vmMod._parseEsmSource = parseEsmSource;
  }
  return builtins.vm;
};
