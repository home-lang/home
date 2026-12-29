// Home's real TypeScript parser/emitter, without module loading or evaluation.
// https://bun.sh/docs/runtime/transpiler#transformsync
(function() {
  'use strict';
  const transform = globalThis.__home_tool_transform_ts;
  delete globalThis.__home_tool_transform_ts;
  const nativeScan = globalThis.__home_tool_scan_module;
  delete globalThis.__home_tool_scan_module;
  const instances = new WeakSet();
  function unsupported(message) {
    const error = new Error(message);
    error.code = 'ERR_HOME_UNSUPPORTED';
    return error;
  }
  function loader(value) {
    if (value !== 'ts') throw unsupported('Home Transpiler currently supports only the explicit ts loader');
  }
  function syntaxErrorWithPosition(source, message) {
    const err = new SyntaxError(message);
    const match = /\bbyte\s+(\d+)\)/.exec(message);
    if (match) {
      const byteOffset = Number(match[1]);
      let line = 1;
      let column = 1;
      let bytes = 0;
      for (let i = 0; i < source.length && bytes < byteOffset; i++) {
        const cp = source.codePointAt(i);
        const step = cp <= 0x7f ? 1 : (cp <= 0x7ff ? 2 : (cp <= 0xffff ? 3 : 4));
        if (cp === 10) {
          line++;
          column = 1;
        } else {
          column++;
        }
        if (cp > 0xffff) i++;
        bytes += step;
      }
      const lineStart = source.lastIndexOf('\n', Math.max(0, byteOffset - 1)) + 1;
      const lineEnd = source.indexOf('\n', lineStart);
      const lineText = lineEnd === -1 ? source.slice(lineStart) : source.slice(lineStart, lineEnd);
      err.position = { line, column, offset: byteOffset, lineText };
      err.errors = [{ message, position: err.position }];
    }
    return err;
  }
  class Transpiler {
    constructor(options) {
      if (options === null || typeof options !== 'object' || Array.isArray(options)) throw new TypeError('Transpiler requires an options object');
      for (const key of Reflect.ownKeys(options)) {
        if (key !== 'loader') throw unsupported(`Home Transpiler option ${String(key)} is not implemented`);
      }
      loader(options.loader);
      instances.add(this);
    }

    transformSync(source, override) {
      if (!instances.has(this)) throw new TypeError('Invalid Transpiler receiver');
      if (arguments.length > 2) throw unsupported('Home Transpiler macro/context arguments are not implemented');
      if (override !== undefined) loader(override);
      if (typeof source !== 'string') throw new TypeError('Home Transpiler source must be a string');
      const result = transform(source);
      if (result && typeof result.syntax === 'string') throw syntaxErrorWithPosition(source, result.syntax);
      if (!result || typeof result.source !== 'string') {
        const error = new Error(`Home TypeScript transform failed: ${result && result.error || 'native result unavailable'}`);
        error.code = 'ERR_HOME_TRANSPILE';
        throw error;
      }
      return result.source;
    }
  }
  const kTransformEx = Symbol.for('home.internal.transpileEsm');
  Object.defineProperty(Transpiler, kTransformEx, {
    value: function(source, isTsx) {
      const result = transform(source, !!isTsx);
      if (result && typeof result.syntax === 'string') throw syntaxErrorWithPosition(source, result.syntax);
      if (!result || typeof result.source !== 'string') {
        const error = new Error(`Home TypeScript transform failed: ${result && result.error || 'native result unavailable'}`);
        error.code = 'ERR_HOME_TRANSPILE';
        throw error;
      }
      return result.source;
    },
    enumerable: false,
    configurable: true,
  });
  Object.defineProperty(Transpiler, Symbol.for('home.internal.scanModule'), {
    value: function(source, isTsx) {
      const answer = JSON.parse(nativeScan(source, !!isTsx) || 'null');
      if (answer === null) throw new Error('Home could not scan the module');
      if (answer.syntax !== undefined) throw syntaxErrorWithPosition(source, `${answer.syntax} (byte ${answer.position})`);
      return answer;
    },
    enumerable: false,
    configurable: true,
  });
  globalThis.Bun.Transpiler = Transpiler;
})();
