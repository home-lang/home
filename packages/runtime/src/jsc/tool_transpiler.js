// Bun.Transpiler on Home's own TypeScript parser and emitter. Nothing is
// resolved, loaded or run.
// https://bun.sh/docs/runtime/transpiler
(function() {
  'use strict';
  const transform = globalThis.__home_tool_transform_ts;
  delete globalThis.__home_tool_transform_ts;
  const scanSource = globalThis.__home_tool_scan_source;
  delete globalThis.__home_tool_scan_source;

  // The bundler, installed after this, brings `define` and whitespace removal.
  let edits = null;
  globalThis.__home_tool_transpiler_edits = value => { edits = value; };

  const LOADERS = ['js', 'jsx', 'tsx', 'ts', 'css', 'json', 'jsonc', 'json5', 'toml', 'yaml', 'xml', 'text', 'wasm', 'md'];
  const SCRIPT_LOADERS = new Set(['js', 'jsx', 'ts', 'tsx']);

  function invalid(message) {
    return Object.assign(new TypeError(message), { code: 'ERR_INVALID_ARG_TYPE' });
  }
  function unsupported(what) {
    return Object.assign(new Error(`Home's Bun.Transpiler does not implement ${what}`), { code: 'ERR_HOME_UNSUPPORTED' });
  }
  function loaderOf(value, fallback) {
    if (value === undefined || value === null) return fallback;
    const name = typeof value === 'string' ? value.replace(/^\./, '') : '';
    if (!LOADERS.includes(name)) throw invalid(`invalid loader - must be ${LOADERS.slice(0, -1).join(', ')}, or ${LOADERS[LOADERS.length - 1]}`);
    return name;
  }
  function codeOf(value, method) {
    if (typeof value === 'string') return value;
    if (ArrayBuffer.isView(value)) return new TextDecoder().decode(new Uint8Array(value.buffer, value.byteOffset, value.byteLength));
    if (Object.prototype.toString.call(value) === '[object ArrayBuffer]') return new TextDecoder().decode(value);
    throw invalid(`Expected code to be a string or Uint8Array for '${method}'.`);
  }
  // The emitter reports positions in UTF-8 bytes.
  function positionAt(source, target, file) {
    let offset = 0;
    let bytes = 0;
    while (offset < source.length && bytes < target) {
      const point = source.codePointAt(offset);
      bytes += point < 0x80 ? 1 : point < 0x800 ? 2 : point < 0x10000 ? 3 : 4;
      offset += point > 0xffff ? 2 : 1;
    }
    const start = source.lastIndexOf('\n', offset - 1) + 1;
    const end = source.indexOf('\n', offset);
    return {
      lineText: source.slice(start, end === -1 ? source.length : end), file, namespace: 'file',
      line: source.slice(0, start).split('\n').length, column: offset - start + 1, length: 0, offset,
    };
  }
  function resultOf(result, source, loader) {
    if (result && typeof result.syntax === 'string') {
      const error = new SyntaxError(result.syntax);
      error.name = 'BuildMessage';
      error.level = 'error';
      const at = /\bbyte (\d+)\)$/.exec(result.syntax);
      error.position = at ? positionAt(source, Number(at[1]), `input.${loader}`) : null;
      throw error;
    }
    if (!result || typeof result.source !== 'string') {
      throw Object.assign(new Error(`Transpiling failed: ${(result && result.error) || 'no result'}`), { code: 'ERR_HOME_TRANSPILE' });
    }
    return result.source;
  }

  function jsxOf(tsconfig) {
    const production = globalThis.process !== undefined && process.env.NODE_ENV === 'production';
    if (tsconfig === undefined || tsconfig === null) return { production };
    const config = typeof tsconfig === 'string' ? globalThis.Bun.JSONC.parse(tsconfig) : tsconfig;
    if (config === null || typeof config !== 'object') throw invalid('Expected tsconfig to be a string or an object');
    const { jsx, jsxFactory, jsxFragmentFactory, jsxImportSource } = config.compilerOptions || {};
    const mode = String(jsx).toLowerCase();
    return {
      runtime: mode === 'react' ? 'classic' : 'automatic', production: production || mode === 'react-jsx',
      factory: jsxFactory, fragment: jsxFragmentFactory, importSource: jsxImportSource,
    };
  }

  class Transpiler {
    #loader;
    #defines = new Map();
    #trim;
    #minify;
    #jsx;

    constructor(options) {
      if (options === undefined || options === null) options = {};
      if (typeof options !== 'object') throw invalid('Expected an object');
      this.#loader = loaderOf(options.loader, 'jsx');
      if (options.define !== undefined && options.define !== null) {
        if (typeof options.define !== 'object') throw invalid('define must be an object');
        for (const [name, value] of Object.entries(options.define)) {
          if (typeof value !== 'string') throw invalid(`define "${name}" must be a JSON string`);
          this.#defines.set(name, value === '' ? '""' : value);
        }
      }
      const { exports: exported, macro, minify, minifyWhitespace } = options;
      if (options.replMode) throw unsupported('replMode');
      if (exported && ((exported.eliminate && exported.eliminate.length) || (exported.replace && Object.keys(exported.replace).length))) throw unsupported('exports');
      if (macro && typeof macro === 'object' && Object.keys(macro).length > 0) throw unsupported('macro');
      this.#trim = !!options.trimUnusedImports;
      this.#minify = !!minifyWhitespace || minify === true || !!(minify && minify.whitespace);
      this.#jsx = jsxOf(options.tsconfig);
    }

    #emit(source, loader) {
      if (!SCRIPT_LOADERS.has(loader)) throw invalid('only JavaScript-like loaders supported for now');
      if (/^#!/.test(source)) source = source.replace(/^.*/, '');
      const input = this.#defines.size > 0 && edits ? edits.applyDefines(source, this.#defines) : source;
      const output = resultOf(transform(input, loader !== 'ts', this.#trim, JSON.stringify(this.#jsx)), input, loader);
      if (this.#minify && edits) return edits.minifyWhitespace(output).trimEnd();
      return output === '' || output.endsWith('\n') ? output : `${output}\n`;
    }

    #scan(source, loader) {
      if (!SCRIPT_LOADERS.has(loader)) throw invalid('Only JavaScript-like files support this fast path');
      if (/^#!/.test(source)) source = source.replace(/^.*/, '');
      return JSON.parse(resultOf(scanSource(source, loader !== 'ts', this.#trim), source, loader));
    }

    transformSync(code, loader) {
      const source = codeOf(code, 'transformSync');
      // `transformSync(code, macroContext)` leaves the loader out.
      return this.#emit(source, loaderOf(loader !== null && typeof loader === 'object' ? undefined : loader, this.#loader));
    }

    async transform(code, loader) {
      return this.#emit(codeOf(code, 'transform'), loaderOf(loader, this.#loader));
    }

    // Every request, in the order they are written.
    scanImports(code, loader) {
      const source = codeOf(code, 'scanImports');
      const chosen = loaderOf(loader, this.#loader);
      const { requests, jsx } = this.#scan(source, chosen);
      const imports = requests.filter(({ kind, computed }) => kind !== 'require-resolve' && !computed).map(({ kind, path }) => ({ kind, path }));
      if (jsx && this.#jsx.runtime !== 'classic') {
        const from = this.#jsx.importSource || 'react';
        imports.push({ kind: 'require-call', path: `${from}/${this.#jsx.production ? 'jsx-runtime' : 'jsx-dev-runtime'}` }, { kind: 'require-call', path: from });
      }
      return imports;
    }

    // What is left of the module once it is transpiled: static imports come
    // first, code that cannot run is skipped, and `require()` is not listed.
    scan(code, loader) {
      const { requests, exports } = this.#scan(codeOf(code, 'scan'), loaderOf(loader, this.#loader));
      const pick = test => requests.filter(test).map(({ kind, path }) => ({ kind, path }));
      return {
        exports: exports.sort((a, b) => (a < b ? -1 : a > b ? 1 : 0)),
        imports: [
          ...pick(({ kind }) => kind === 'import-statement'),
          ...pick(({ kind, dead }) => !dead && (kind === 'dynamic-import' || kind === 'require-resolve')),
        ],
      };
    }
  }

  globalThis.Bun.Transpiler = new Proxy(Transpiler, {
    apply() {
      throw Object.assign(new TypeError("Transpiler constructor cannot be invoked without 'new'"), { code: 'ERR_ILLEGAL_CONSTRUCTOR' });
    },
  });
  Transpiler.prototype.constructor = globalThis.Bun.Transpiler;
})();
