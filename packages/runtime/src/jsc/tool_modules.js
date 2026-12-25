// Home-owned module linkage and evaluation for either public-C engine backend.
(function() {
  'use strict';
  const rawResolve = globalThis.__home_tool_resolve_module;
  const rawEvaluate = globalThis.__home_tool_evaluate_module;
  const rawTranspileVirtual = globalThis.__home_tool_transpile_virtual_module;
  delete globalThis.__home_tool_evaluate_module;
  delete globalThis.__home_tool_transpile_virtual_module;
  const conditions = globalThis.__home_tool_conditions;
  delete globalThis.__home_tool_conditions;
  const tsconfigOverride = globalThis.__home_tool_tsconfig_override || '';
  delete globalThis.__home_tool_tsconfig_override;
  const builtins = globalThis.__home_tool_builtins || Object.create(null);
  delete globalThis.__home_tool_builtins;
  function isCompatMode() {
    return Boolean(builtins && Object.prototype.hasOwnProperty.call(builtins, 'node:http'));
  }
  function resolveNative(specifier, parent, lookupOnly, importMode) {
    // What a plugin module imports resolves from the working directory.
    if (parent && pluginModules.has(parent)) parent = pathApi.join(process.cwd(), '[plugin].ts');
    const result = rawResolve(specifier, parent, lookupOnly, !!importMode, conditions, isCompatMode(), tsconfigOverride);
    if (result && result.error) throw moduleError(result.code, `Cannot resolve ${specifier} from ${parent}: ${result.error}`);
    return result;
  }
  const AsyncLocalStorageCtor = builtins['node:async_hooks'] && builtins['node:async_hooks'].AsyncLocalStorage;
  const evalAncestry = typeof AsyncLocalStorageCtor === 'function' ? new AsyncLocalStorageCtor() : null;
  function isBuiltin(request) {
    return Object.prototype.hasOwnProperty.call(builtins, request);
  }
  const moduleParents = new WeakMap();
  const moduleApi = builtins['node:module'];
  const pathApi = builtins['path/posix'];
  // Node's Module instances and prototype hook own the same real loader and
  // cache used by module-scope require() and createRequire(), not a facade.
  // https://nodejs.org/api/module.html#class-module
  function Module(id = '', parent) {
    this.id = id;
    this.path = pathApi.dirname(id);
    Object.defineProperty(this, 'exports', { value: {}, writable: true, enumerable: true, configurable: true });
    moduleParents.set(this, parent);
    attachChild(parent, this);
    this.filename = null;
    this.loaded = false;
    this.children = [];
  }
  function attachChild(parent, child) {
    if (parent && parent.children && parent.children.indexOf(child) === -1) parent.children.push(child);
  }
  function parentPath(parent) {
    if (!parent) return '';
    if (typeof parent.filename === 'string') return parent.filename;
    if (typeof parent.path === 'string') return pathApi.join(pathApi.resolve(parent.path), '__home_require__.js');
    return '';
  }
  function moduleId(request) {
    if (typeof request !== 'string') {
      const error = new TypeError('Module id must be a string');
      error.code = 'ERR_INVALID_ARG_TYPE';
      throw error;
    }
    if (request === '') {
      const error = new TypeError('Module id must be a non-empty string');
      error.code = 'ERR_INVALID_ARG_VALUE';
      throw error;
    }
    return request;
  }
  Object.defineProperty(Module.prototype, 'parent', {
    get: function() { return moduleParents.get(this); },
    set: function(parent) { moduleParents.set(this, parent); },
  });
  Module.prototype.require = function(request) {
    'use strict';
    return load(moduleId(request), this, false);
  };
  Object.assign(Module, moduleApi);
  // Inventory the namespaces this host actually owns, rather than advertising
  // Node's unavailable modules. Prefer bare aliases; retain prefix-only names.
  // https://nodejs.org/api/module.html#modulebuiltinmodules
  Module.builtinModules = Object.freeze(Object.keys(builtins).filter(function(name) {
    return name.startsWith('node:');
  }).map(function(name) {
    const bare = name.slice(5);
    return isBuiltin(bare) && builtins[bare] === builtins[name] ? bare : name;
  }).sort());
  // Report the Node namespaces actually registered in this host. Missing
  // modules stay absent; Bun-only namespaces are not Node builtins.
  Module.isBuiltin = function(request) {
    return typeof request === 'string' && isBuiltin(request)
      && (request.startsWith('node:') || isBuiltin(`node:${request}`));
  };
  Module.Module = Module;
  Module._cache = Object.create(null);
  Module._nodeModulePaths = function(from) {
    const resolved = pathApi.resolve(from || '.');
    if (resolved === '/') return ['/node_modules'];
    const paths = [];
    let current = resolved;
    while (true) {
      if (pathApi.basename(current) !== 'node_modules') {
        paths.push(current === '/' ? '/node_modules' : `${current}/node_modules`);
      }
      const parent = pathApi.dirname(current);
      if (parent === current) break;
      current = parent;
    }
    return paths;
  };
  Module._resolveLookupPaths = function(request, parent) {
    moduleId(request);
    if (isBuiltin(request)) return null;
    const isRelative = request === '.' || request === '..' ||
      request.startsWith('./') || request.startsWith('../');
    const baseDir = parent && typeof parent.filename === 'string' && parent.filename.length > 0
      ? pathApi.dirname(parent.filename)
      : (parent && typeof parent.path === 'string' && parent.path.length > 0
        ? pathApi.resolve(parent.path)
        : (typeof process !== 'undefined' && typeof process.cwd === 'function' ? process.cwd() : '.'));
    if (isRelative) return [baseDir];
    const paths = Module._nodeModulePaths(baseDir);
    const nodePathEnv = typeof process !== 'undefined' && process.env && process.env.NODE_PATH;
    if (typeof nodePathEnv === 'string' && nodePathEnv.length > 0) {
      nodePathEnv.split(':').forEach(function(entry) {
        if (entry && paths.indexOf(entry) === -1) paths.push(entry);
      });
    }
    const homeDir = typeof process !== 'undefined' && process.env && process.env.HOME;
    if (typeof homeDir === 'string' && homeDir.length > 0) {
      const userMods = `${homeDir}/.node_modules`;
      const userLibs = `${homeDir}/.node_libraries`;
      if (paths.indexOf(userMods) === -1) paths.push(userMods);
      if (paths.indexOf(userLibs) === -1) paths.push(userLibs);
    }
    return paths;
  };
  // Keep Node's hook signature; this host has no main-only symlink policy.
  // eslint-disable-next-line pickier/no-unused-vars
  Module._resolveFilename = function(request, parent, isMain, options) {
    moduleId(request);
    if (options !== undefined && options !== null && (typeof options !== 'object' || options.paths !== undefined || Object.keys(options).length)) {
      throw moduleError('ERR_HOME_UNSUPPORTED', 'Custom CommonJS resolution options are not implemented');
    }
    if (isBuiltin(request)) return request;
    const plugged = resolveWithPlugins(request, parentPath(parent));
    if (plugged !== undefined) return plugged;
    const resolved = resolveNative(request, parentPath(parent), true);
    if (resolved === null) throw notFound(request, parentPath(parent), 'require');
    return resolved.path;
  };
  builtins.module = builtins['node:module'] = Module;
  let mainModule = null;
  const records = Object.create(null);
  const builtinRecords = Object.create(null);
  // Builtin bindings back to the exports object they were taken from.
  const bindingSources = new WeakMap();
  function sourceOf(value) {
    return value !== null && typeof value === 'object' && bindingSources.get(value) || value;
  }
  // Preserve emitted ESM identity while adapting genuine CommonJS values.
  const importDefault = globalThis.__importDefault = function(value) {
    value = sourceOf(value);
    return value && value.__esModule ? value : { default: value };
  };
  const processEventMethods = new Set([
    'addListener', 'on', 'once', 'prependListener', 'prependOnceListener',
    'removeListener', 'off', 'removeAllListeners', 'emit', 'listeners',
    'rawListeners', 'listenerCount', 'eventNames', 'setMaxListeners', 'getMaxListeners',
  ]);
  const boundProcessMethods = Object.create(null);
  function namespaceMember(value, key) {
    const member = value[key];
    if (value === globalThis.process && typeof member === 'function' && processEventMethods.has(key)) {
      const cached = boundProcessMethods[key];
      if (cached && cached.orig === member) return cached.bound;
      const bound = member.bind(value);
      boundProcessMethods[key] = { orig: member, bound: bound };
      return bound;
    }
    return member;
  }
  const importStar = globalThis.__importStar = function(value) {
    if (value && value.__esModule && !bindingSources.has(value)) return value;
    const namespace = {};
    if (value !== null && value !== undefined) Object.keys(Object(value)).forEach(function(key) {
      if (key === 'default') return;
      let descriptor = Object.getOwnPropertyDescriptor(Object(value), key);
      if (!descriptor || 'get' in descriptor || descriptor.writable || descriptor.configurable) {
        descriptor = { enumerable: true, get: function() {
          return namespaceMember(value, key);
        } };
      }
      Object.defineProperty(namespace, key, descriptor);
    });
    Object.defineProperty(namespace, 'default', { enumerable: true, value: sourceOf(value) });
    return namespace;
  };
  // ES modules see a builtin's exports as they were when it was first imported,
  // until module.syncBuiltinESMExports() refreshes them: assigning to a property
  // of the CommonJS object does not rebind an import. Accessors are read once,
  // on first use, so importing a module does not initialize what goes unused.
  const builtinBindings = new Map();
  function syncBindings(bindings, exports) {
    for (const key of Reflect.ownKeys(bindings)) {
      if (!Object.prototype.hasOwnProperty.call(exports, key)) delete bindings[key];
    }
    for (const key of Reflect.ownKeys(exports)) {
      const descriptor = Object.getOwnPropertyDescriptor(exports, key);
      if (!descriptor) continue;
      if (!descriptor.get) {
        Object.defineProperty(bindings, key, { value: descriptor.value, enumerable: descriptor.enumerable, configurable: true });
        continue;
      }
      Object.defineProperty(bindings, key, {
        enumerable: descriptor.enumerable,
        configurable: true,
        get: function() {
          const value = exports[key];
          Object.defineProperty(bindings, key, { value, enumerable: descriptor.enumerable, configurable: true });
          return value;
        },
      });
    }
    // Emitted code tests `__esModule` to find the default export, which for a
    // builtin is the exports object itself.
    Object.defineProperty(bindings, '__esModule', { value: true, configurable: true });
    Object.defineProperty(bindings, 'default', { value: exports, configurable: true });
  }
  function bindingsFor(exports) {
    if (exports === null || (typeof exports !== 'object' && typeof exports !== 'function')) return exports;
    // process methods are bound per read and its state is live by design.
    if (exports.__esModule || exports === globalThis.process) return exports;
    let bindings = builtinBindings.get(exports);
    if (!bindings) {
      bindings = Object.create(exports);
      builtinBindings.set(exports, bindings);
      bindingSources.set(bindings, exports);
      syncBindings(bindings, exports);
    }
    return bindings;
  }
  function refreshBindings(exports) {
    const bindings = builtinBindings.get(exports);
    if (bindings) syncBindings(bindings, exports);
  }
  Module.syncBuiltinESMExports = function syncBuiltinESMExports() {
    builtinBindings.forEach(function(bindings, exports) { syncBindings(bindings, exports); });
  };
  function fileURL(path) {
    return `file://${path.split('/').map(encodeURIComponent).join('/')}`;
  }
  function makeRequire(module) {
    function localRequire(request) {
      return module.require(request);
    }
    localRequire.resolve = function(request, options) {
      return Module._resolveFilename(moduleId(request), module, false, options);
    };
    localRequire.resolve.paths = function(request) {
      return Module._resolveLookupPaths(moduleId(request), module);
    };
    localRequire.cache = Module._cache;
    Object.defineProperty(localRequire, 'main', { get: function() {
      return mainModule;
    } });
    return localRequire;
  }
  function moduleError(code, message) {
    const error = new Error(message);
    Object.defineProperty(error, 'code', { value: code, writable: true, configurable: true });
    return error;
  }
  /** The error for a module that is not there, in the words of whoever asked for it. */
  function notFound(specifier, from, asked) {
    if (asked === 'require') return moduleError('MODULE_NOT_FOUND', `Cannot find module '${specifier}'${from ? `\nRequire stack:\n- ${from}` : ''}`);
    const name = /^(?:@[^/]+\/)?[^/]+/.exec(specifier);
    const what = /^\.{0,2}(?:\/|$)/.test(specifier) || name === null ? `module '${specifier}'` : `package '${name[0]}'`;
    return moduleError('ERR_MODULE_NOT_FOUND', `Cannot find ${what}${!from ? '' : asked === 'static' ? ` from '${from}'` : ` imported from ${from}`}`);
  }
  /** What a file that does not parse throws. It names the place, as a frame would. */
  function syntaxError(payload) {
    const { message, line, column } = JSON.parse(payload.syntaxError);
    const error = new SyntaxError(message);
    Object.defineProperty(error, 'stack', { value: `SyntaxError: ${message}\n    at ${payload.path}:${line}:${column}`, writable: true, configurable: true });
    return error;
  }
  function isDataURL(specifier) {
    return typeof specifier === 'string' && specifier.slice(0, 5).toLowerCase() === 'data:';
  }
  // https://fetch.spec.whatwg.org/#data-url-processor
  function dataURLText(url) {
    const comma = url.indexOf(',');
    if (comma === -1) throw moduleError('ERR_INVALID_URL', `Invalid data: URL: ${url.slice(0, 80)}`);
    const parameters = url.slice(5, comma).split(';').map(function(part) { return part.trim().toLowerCase(); });
    const encoded = Buffer.from(url.slice(comma + 1));
    const bytes = Buffer.alloc(encoded.length);
    let length = 0;
    for (let i = 0; i < encoded.length; i++) {
      const digits = encoded[i] === 0x25 ? encoded.toString('latin1', i + 1, i + 3) : '';
      if (/^[0-9a-f]{2}$/i.test(digits)) {
        bytes[length++] = parseInt(digits, 16);
        i += 2;
      } else bytes[length++] = encoded[i];
    }
    const body = bytes.subarray(0, length);
    const base64 = parameters.length > 1 && parameters[parameters.length - 1] === 'base64';
    return { type: parameters[0], text: base64 ? Buffer.from(body.toString('latin1'), 'base64').toString() : body.toString() };
  }
  function dataModule(url) {
    const { type, text } = dataURLText(url);
    if (type === 'application/json') return { path: url, format: 'json', source: text, esModule: false };
    const payload = rawTranspileVirtual(text, pathApi.join(process.cwd(), '[data].ts'));
    if (payload === null) throw new SyntaxError(`Cannot parse the module ${url.slice(0, 80)}`);
    if (payload.syntaxError) throw syntaxError({ syntaxError: payload.syntaxError, path: url.slice(0, 80) });
    payload.path = url;
    return payload;
  }
  // ---- Files that are not JavaScript ----
  // `with { type }` reaches the loader joined to the specifier, because one
  // file may import the same path both as text and as a module.
  const TYPE_MARKER = '#home:type=';
  const SCRIPT_EXTENSIONS = new Set(['', '.js', '.jsx', '.ts', '.tsx', '.mjs', '.cjs', '.mts', '.cts']);
  const DATA_LOADERS = {
    '.json': 'json', '.jsonc': 'jsonc', '.json5': 'json5', '.toml': 'toml', '.yaml': 'yaml', '.yml': 'yaml',
    '.txt': 'text', '.md': 'md', '.css': 'css', '.html': 'html', '.node': 'napi',
  };
  const DATA_PARSERS = {
    jsonc: function(text) { return globalThis.Bun.JSONC.parse(text); },
    json5: function(text) { return globalThis.Bun.JSON5.parse(text); },
    toml: function(text) { return globalThis.Bun.TOML.parse(text); },
    yaml: function(text) { return globalThis.Bun.YAML.parse(text); },
  };
  function inferLoader(path) {
    const extension = pathApi.extname(path).toLowerCase();
    if (SCRIPT_EXTENSIONS.has(extension)) return 'script';
    if (extension === '.json' && /^(?:tsconfig|jsconfig)(?:\..*)?\.json$/.test(pathApi.basename(path))) return 'jsonc';
    return DATA_LOADERS[extension] || 'file';
  }
  /** The loader a `type` attribute asks for, or undefined for the usual one. */
  function requestedLoader(path, type) {
    if (type === undefined) return undefined;
    const loader = type === 'js' || type === 'jsx' || type === 'ts' || type === 'tsx' ? 'script' : type;
    const known = loader === 'script' || loader === 'text' || loader === 'file' || Object.values(DATA_LOADERS).includes(loader);
    return known && loader !== inferLoader(path) ? loader : undefined;
  }
  class HTMLBundle {
    #index;
    constructor(index) { this.#index = index; }
    get index() { return this.#index; }
  }
  Object.defineProperty(HTMLBundle.prototype, Symbol.toStringTag, { value: 'HTMLBundle', configurable: true });
  Object.defineProperty(HTMLBundle.prototype, Symbol.for('nodejs.util.inspect.custom'), {
    // eslint-disable-next-line pickier/no-unused-vars
    value(depth, options, inspect) { return `HTMLBundle ${inspect({ index: this.index }, options)}`; },
    configurable: true,
  });
  function exportsPayload(path, exports) {
    return { path: path, format: 'object', exports: exports, esModule: true, source: '', staticImports: '[]' };
  }
  function dataPayload(path, loader, text) {
    if (loader === 'text') return exportsPayload(path, { default: text });
    if (loader === 'md') return exportsPayload(path, { default: globalThis.Bun.markdown.html(text) });
    if (loader === 'json') return { path: path, format: 'json', source: text, esModule: false };
    return { path: path, format: 'value', value: DATA_PARSERS[loader](text.replace(/^\uFEFF/, '')), esModule: false };
  }
  function filePayload(path, loader, importMode) {
    // An unknown extension is an asset to import, and a script to require().
    if (loader === 'json' && pathApi.extname(path).toLowerCase() !== '.json') return dataPayload(path, loader, builtins['node:fs'].readFileSync(path, 'utf8'));
    if (loader === 'script' || loader === 'json' || loader === 'napi' || (loader === 'file' && !importMode)) return resolveNative(path, '');
    if (loader === 'file') return exportsPayload(path, { default: path });
    if (loader === 'css') return { path: path, format: 'value', value: {}, esModule: false };
    if (loader === 'html') return { path: path, format: 'value', value: new HTMLBundle(path), esModule: false };
    return dataPayload(path, loader, builtins['node:fs'].readFileSync(path, 'utf8'));
  }

  // ---- Bun.plugin ----
  // After Bun's src/jsc/bindings/BunPlugin.cpp and bundler_jsc/PluginRunner.zig.
  const PLUGIN_LOADERS = new Set(['js', 'jsx', 'object', 'ts', 'tsx', 'toml', 'yaml', 'json', 'md']);
  const resolvers = new Map();
  const loaders = new Map();
  const virtualModules = new Map();
  const pluginModules = new Set();
  // Loads whose plugin has not answered yet, or answered after its importer gave up waiting.
  const pendingLoads = new Map();
  class PendingLoad extends Error {
    constructor(path, settled) {
      super(`Module is still loading: ${path}`);
      this.path = path;
      this.settled = settled;
    }
  }
  function splitNamespace(specifier) {
    const colon = specifier.indexOf(':');
    if (colon === -1 || (colon === 1 && process.platform === 'win32' && /^[a-z]:[\\/]/i.test(specifier))) return ['', specifier];
    const namespace = specifier.slice(0, colon);
    return [namespace === 'file' ? '' : namespace, specifier.slice(colon + 1)];
  }
  function couldBePlugin(specifier) {
    const extension = specifier.slice(specifier.lastIndexOf('.') + 1);
    if (extension.length < specifier.length && /^[a-z\u0080-\uffff]/i.test(extension)) return true;
    return !pathApi.isAbsolute(specifier) && specifier.includes(':');
  }
  function matching(registry, namespace, path) {
    return (registry.get(namespace) || []).filter(function(entry) {
      entry.filter.lastIndex = 0;
      return entry.filter.test(path);
    });
  }
  /** A path or `namespace:path` chosen by a plugin, or undefined to resolve as usual. */
  function resolveWithPlugins(specifier, importer) {
    if (virtualModules.has(specifier)) return specifier;
    if ((resolvers.size === 0 && loaders.size === 0) || !couldBePlugin(specifier)) return undefined;
    const [namespace, path] = splitNamespace(specifier);
    for (const entry of matching(resolvers, namespace, path)) {
      let result = entry.callback({ path: path, importer: importer || '' });
      if (result instanceof Promise) {
        const status = globalThis.Bun.peek.status(result);
        if (status === 'pending') throw new TypeError("onResolve() doesn't support pending promises yet");
        result = globalThis.Bun.peek(result);
        if (status === 'rejected') throw result;
      }
      if (result === undefined || result === null) continue;
      if (typeof result !== 'object' && typeof result !== 'function') throw new TypeError('onResolve() expects an object returned');
      const target = result.path;
      if (target === undefined || target === null) break;
      if (typeof target !== 'string') throw new Error('Expected "path" to be a string in onResolve plugin');
      if (target === '') throw new Error('Expected "path" to be a non-empty string in onResolve plugin');
      if (target === '.' || target === '..' || target === '...' || target === ' ') throw new Error('"path" is invalid in onResolve plugin');
      const into = result.namespace;
      if (into !== undefined && typeof into !== 'string') throw new Error('Expected "namespace" to be a string');
      return into === undefined || into === '' || into === 'file' ? target : `${into}:${target}`;
    }
    return namespace !== '' && loaders.has(namespace) ? specifier : undefined;
  }
  function pluginPayload(path, result) {
    let loader = result.loader;
    if (loader === undefined || loader === null) loader = inferLoader(path) === 'script' ? (/\.tsx?$|\.[mc]ts$/.exec(path) || ['.js'])[0].replace(/^\.[mc]?/, '') : inferLoader(path);
    loader = `${loader}`;
    if (loader === 'object') {
      const exports = result.exports;
      if (exports === null || (typeof exports !== 'object' && typeof exports !== 'function')) throw new TypeError('"object" loader must return an "exports" object');
      return exportsPayload(path, exports);
    }
    if (loader === 'file' || (result.loader === undefined && !PLUGIN_LOADERS.has(loader))) loader = 'js';
    if (!PLUGIN_LOADERS.has(loader)) throw new Error('Expected loader to be one of "js", "jsx", "object", "ts", "tsx", "toml", "yaml", "json", or "md"');
    const contents = result.contents;
    if (typeof contents !== 'string' && !ArrayBuffer.isView(contents)) throw new Error('Expected "contents" to be a string or an ArrayBufferView');
    const text = typeof contents === 'string' ? contents : Buffer.from(contents.buffer, contents.byteOffset, contents.byteLength).toString();
    if (loader === 'json' || loader === 'toml' || loader === 'yaml' || loader === 'md') return dataPayload(path, loader, text);
    const payload = rawTranspileVirtual(text, pathApi.isAbsolute(path) ? `${path}.${loader}` : pathApi.join(process.cwd(), `[plugin].${loader}`));
    if (payload === null) throw new SyntaxError(`Cannot parse the module ${path}`);
    if (payload.syntaxError) throw syntaxError({ syntaxError: payload.syntaxError, path: path });
    payload.path = path;
    return payload;
  }
  /** What a plugin loads for this path, or undefined when none claims it. */
  function loadWithPlugins(path) {
    const pending = pendingLoads.get(path);
    if (pending) {
      if (!pending.done) throw new PendingLoad(path, pending.settled);
      pendingLoads.delete(path);
      if (pending.failed) throw pending.error;
      return pending.payload;
    }
    let result;
    let complaint = 'onLoad() expects an object returned';
    if (virtualModules.has(path)) {
      complaint = 'virtual module expects an object returned';
      result = virtualModules.get(path)();
    }
    else {
      if (loaders.size === 0 || !couldBePlugin(path)) return undefined;
      const [namespace, name] = splitNamespace(path);
      const entry = matching(loaders, namespace, name)[0];
      if (!entry) return undefined;
      result = entry.callback({ path: name });
    }
    const accept = function(value) {
      if (value === null || (typeof value !== 'object' && typeof value !== 'function')) throw new TypeError(complaint);
      return pluginPayload(path, value);
    };
    if (result instanceof Promise) {
      const status = globalThis.Bun.peek.status(result);
      if (status !== 'fulfilled') {
        const load = { done: false, failed: false };
        load.settled = result.then(accept).then(function(payload) {
          load.done = true;
          load.payload = payload;
        }, function(error) {
          load.done = load.failed = true;
          load.error = error;
        });
        pendingLoads.set(path, load);
        throw new PendingLoad(path, load.settled);
      }
      result = globalThis.Bun.peek(result);
    }
    return accept(result);
  }
  function plugin(definition) {
    if (arguments.length < 1) throw new TypeError('plugin needs at least one argument (an object)');
    if (definition === null || (typeof definition !== 'object' && typeof definition !== 'function')) throw new TypeError('plugin needs an object as first argument');
    const setup = definition.setup;
    if (typeof setup !== 'function') throw new TypeError('plugin needs a setup() function');
    if (definition.target) {
      const target = `${definition.target}`;
      if (target !== 'node' && target !== 'bun' && target !== 'browser') throw new TypeError("plugin target must be one of 'node', 'bun' or 'browser'");
    }
    const append = function(registry, method, options, callback, count) {
      if (count < 2) throw new Error(`${method}() requires at least 2 arguments`);
      const filter = options !== null && typeof options === 'object' ? options.filter : undefined;
      if (!(filter instanceof RegExp)) throw new Error(`${method}() expects first argument to be an object with a filter RegExp`);
      const namespace = typeof options.namespace === 'string' ? options.namespace : '';
      if (namespace !== '' && !/^[/@a-zA-Z0-9_-]+$/.test(namespace)) throw new Error('namespace can only contain letters, numbers, dashes, or underscores');
      if (typeof callback !== 'function') throw new Error(`${method}() expects second argument to be a function`);
      const key = namespace === 'file' ? '' : namespace;
      if (!registry.has(key)) registry.set(key, []);
      registry.get(key).push({ filter: new RegExp(filter.source, filter.flags), callback: callback });
    };
    const builder = {
      target: 'bun',
      onLoad: function onLoad(options) {
        append(loaders, 'onLoad', options, arguments[1], arguments.length);
        return this;
      },
      onResolve: function onResolve(options) {
        append(resolvers, 'onResolve', options, arguments[1], arguments.length);
        return this;
      },
      module: function module(id) {
        const callback = arguments[1];
        if (arguments.length < 2) throw new Error('module() needs 2 arguments: a module ID and a function to call');
        if (typeof id !== 'string') throw new Error('module() expects first argument to be a string for the module ID');
        if (typeof callback !== 'function') throw new Error('module() expects second argument to be a function');
        if (id === '') throw new Error('virtual module cannot be blank');
        if (isBuiltin(id)) throw new Error(`module() cannot be used to override builtin module "${id}"`);
        if (id.startsWith('.')) throw new Error('virtual module cannot start with "."');
        virtualModules.set(id, callback);
        // A replaced module is loaded again by its next importer.
        delete records[id];
        delete Module._cache[id];
        return this;
      },
    };
    const result = setup.call(undefined, builder);
    return result instanceof Promise ? result : undefined;
  }
  plugin.clearAll = function clearAll() {
    resolvers.clear();
    loaders.clear();
    virtualModules.clear();
  };
  if (isCompatMode() && globalThis.Bun) globalThis.Bun.plugin = plugin;

  const mockedRecords = Object.create(null);
  let suspendedRecords = 0;
  /** Links what is left of a record's static imports. A plugin that has not answered suspends it. */
  function linkDependencies(record) {
    if (record.linking) return;
    record.linking = true;
    if (record.suspended) {
      record.suspended = false;
      suspendedRecords--;
    }
    try {
      const requests = JSON.parse(record.payload.staticImports || '[]');
      while (record.dependencies.length < requests.length) {
        const request = requests[record.dependencies.length];
        const dependency = link(request, record.payload.path, true);
        record.dependencies.push({ request: request, record: dependency });
      }
    }
    catch (error) {
      if (error instanceof PendingLoad) {
        record.suspended = true;
        suspendedRecords++;
      }
      else {
        // Failed linkage must stay failed; a later import cannot evaluate an
        // incomplete graph and accidentally report success.
        record.state = 'failed';
        record.error = error;
      }
      throw error;
    }
    finally {
      record.linking = false;
    }
  }
  /** Completes suspended records anywhere below the root, which cycles can hide from link(). */
  function completeLinks(root) {
    if (suspendedRecords === 0) return;
    const reachable = new Set([root]);
    for (const record of reachable) {
      if (record.builtin || !record.dependencies) continue;
      if (record.suspended) linkDependencies(record);
      record.dependencies.forEach(function(edge) { reachable.add(edge.record); });
    }
  }
  function link(specifier, parentPath, importMode, urlSuffix, resolvedAlready, asked) {
    let type;
    const marker = typeof specifier === 'string' ? specifier.lastIndexOf(TYPE_MARKER) : -1;
    if (marker !== -1) {
      type = specifier.slice(marker + TYPE_MARKER.length);
      specifier = specifier.slice(0, marker);
    }
    if (Object.prototype.hasOwnProperty.call(mockedRecords, specifier)) {
      return mockedRecords[specifier];
    }
    if (isCompatMode() && typeof specifier === 'string' && specifier.slice(0, 5).toLowerCase() === 'file:') {
      try {
        const parsed = new builtins['node:url'].URL(specifier);
        parsed.search = '';
        parsed.hash = '';
        specifier = builtins['node:url'].fileURLToPath(parsed.href);
      } catch {
        specifier = builtins['node:url'].fileURLToPath(specifier);
      }
    }
    if (isBuiltin(specifier)) {
      const key = specifier.startsWith('node:') ? specifier.slice(5) : specifier;
      if (!builtinRecords[key]) builtinRecords[key] = { builtin: true, exports: builtins[specifier] };
      return builtinRecords[key];
    }
    const inline = isDataURL(specifier);
    const plugged = inline ? undefined : resolvedAlready ? specifier : resolveWithPlugins(specifier, parentPath);
    const resolved = inline ? { path: specifier } : plugged !== undefined ? { path: plugged } : resolveNative(specifier, parentPath || '', true, importMode);
    if (resolved === null) throw notFound(specifier, parentPath, asked || (importMode ? 'static' : 'require'));
    if (plugged !== undefined && isBuiltin(plugged)) return link(plugged, parentPath, importMode, undefined, undefined, asked);
    const suffix = urlSuffix || '';
    const loader = inline ? undefined : requestedLoader(resolved.path, type);
    const cacheKey = `${resolved.path}${suffix}${loader === undefined ? '' : `\0${loader}`}`;
    if (Object.prototype.hasOwnProperty.call(records, cacheKey)) {
      if (isCompatMode()) {
        const existing = records[cacheKey];
        if ((existing.state === 'evaluated' && !existing.mocked && !Object.prototype.hasOwnProperty.call(Module._cache, cacheKey)) || existing.state === 'failed') {
          delete records[cacheKey];
        }
      }
      if (Object.prototype.hasOwnProperty.call(records, cacheKey)) {
        if (records[cacheKey].suspended) linkDependencies(records[cacheKey]);
        return records[cacheKey];
      }
    }
    let payload = inline ? dataModule(specifier) : loadWithPlugins(resolved.path);
    if (payload === undefined && !pathApi.isAbsolute(resolved.path)) throw notFound(specifier, parentPath, asked || (importMode ? 'static' : 'require'));
    if (payload !== undefined && !pathApi.isAbsolute(resolved.path)) pluginModules.add(resolved.path);
    if (payload === undefined) payload = filePayload(resolved.path, loader || (entryPath === resolved.path ? 'script' : inferLoader(resolved.path)), importMode);
    if (payload === null) throw new Error(`Cannot load ${resolved.path}`);
    if (payload.syntaxError) throw syntaxError(payload);
    const record = { payload: payload, cacheKey: cacheKey, urlSuffix: suffix, dependencies: [], asynchronous: !!(payload.esModule && payload.topLevelAwait), state: 'linked' };
    records[cacheKey] = record;
    linkDependencies(record);
    return record;
  }
  function graph(specifier, parentPath, importMode, urlSuffix, resolvedAlready) {
    const root = link(specifier, parentPath, importMode, urlSuffix, resolvedAlready, importMode ? 'import' : 'require');
    completeLinks(root);
    let changed = true;
    // Async evaluation propagates through static ESM edges, including cycles.
    // This fixed point never executes module bodies.
    while (changed) {
      changed = false;
      Object.keys(records).forEach(function(path) {
        const record = records[path];
        if (!record.asynchronous && record.dependencies.some(function(edge) {
          return edge.record.asynchronous;
        })) {
          record.asynchronous = true;
          changed = true;
        }
      });
    }
    return root;
  }
  /** The linked graph, or a promise for it while plugins are still loading parts. */
  function graphWhenLoaded(specifier, parentPath, importMode, urlSuffix) {
    try {
      return graph(specifier, parentPath, importMode, urlSuffix);
    }
    catch (error) {
      if (!(error instanceof PendingLoad)) throw error;
      return error.settled.then(function() {
        return graphWhenLoaded(specifier, parentPath, importMode, urlSuffix);
      });
    }
  }
  /** The value require() returns: a plugin's `__esModule` object stands for its default. */
  function requiredExports(module, record) {
    const payload = record && record.payload;
    if (payload && payload.format === 'object' && payload.exports.__esModule && payload.exports.default !== undefined) return payload.exports.default;
    const exports = module.exports;
    if (payload && payload.esModule && Object.prototype.hasOwnProperty.call(exports, 'module.exports')) return exports['module.exports'];
    return exports;
  }
  let instantiatingGraph = false;
  function prepare(record, asMain, parent) {
    const payload = record.payload;
    const module = new Module(payload.path, parent);
    module.filename = payload.path;
    if (asMain) module.id = '.';
    if (payload.esModule) Object.defineProperty(module.exports, '__esModule', { value: true });
    record.module = module;
    Module._cache[record.cacheKey || payload.path] = module;
    if (asMain) mainModule = module;
    const virtual = pluginModules.has(payload.path);
    const location = virtual ? `/${payload.path}` : payload.path;
    const slash = location.lastIndexOf('/');
    const directory = slash < 0 ? '.' : location.slice(0, slash);
    const localRequire = makeRequire(module);
    const metadata = Object.create(null);
    metadata.url = isDataURL(payload.path) ? payload.path : virtual ? `file://${location}` : fileURL(payload.path) + (record.urlSuffix || '');
    metadata.path = location;
    metadata.dir = directory;
    metadata.file = location.slice(slash + 1);
    metadata.dirname = directory;
    metadata.filename = location;
    metadata.env = process.env;
    metadata.main = !!asMain;
    metadata.require = localRequire;
    metadata.resolve = function resolve(specifier, parent) {
      let request = moduleId(specifier);
      if (isDataURL(request)) return request;
      if (isBuiltin(request)) {
        if (request.startsWith('node:') || request.startsWith('bun:')) return request;
        return isBuiltin(`node:${request}`) ? `node:${request}` : request;
      }
      let basePath = payload.path;
      if (parent !== undefined) {
        const parentStr = `${parent}`;
        if (parentStr.slice(0, 5).toLowerCase() === 'file:') {
          const urlApi = builtins['node:url'];
          if (urlApi && typeof urlApi.fileURLToPath === 'function') {
            basePath = urlApi.fileURLToPath(parentStr);
          } else {
            basePath = decodeURIComponent(parentStr.slice(7));
          }
        } else if (parentStr.length > 0) {
          basePath = parentStr;
        }
      }
      let urlSuffix = '';
      if (request.slice(0, 5).toLowerCase() === 'file:') {
        const urlApi = builtins['node:url'];
        if (urlApi && typeof urlApi.URL === 'function' && typeof urlApi.fileURLToPath === 'function') {
          const parsed = new urlApi.URL(request);
          urlSuffix = `${parsed.search || ''}${parsed.hash || ''}`;
          parsed.search = '';
          parsed.hash = '';
          request = urlApi.fileURLToPath(parsed.href);
        } else {
          request = decodeURIComponent(request.slice(7));
        }
      } else if ((request.startsWith('/') || request.startsWith('./') || request.startsWith('../')) && (request.includes('?') || request.includes('#'))) {
        const qIdx = request.indexOf('?');
        const hIdx = request.indexOf('#');
        const cut = qIdx === -1 ? hIdx : (hIdx === -1 ? qIdx : Math.min(qIdx, hIdx));
        urlSuffix = request.slice(cut);
        request = request.slice(0, cut);
      }
      const plugged = resolveWithPlugins(request, basePath);
      if (plugged !== undefined && !pathApi.isAbsolute(plugged)) return plugged;
      const resolved = plugged !== undefined ? { path: plugged } : resolveNative(request, basePath, true, true);
      if (resolved === null) {
        throw notFound(specifier, basePath, 'resolve');
      }
      return fileURL(resolved.path) + urlSuffix;
    };
    function staticImport(request) {
      const edge = record.dependencies.find(function(candidate) {
        return candidate.request === request;
      });
      if (!edge) throw moduleError('ERR_HOME_MODULE_LINK', `Unlinked static import ${request}`);
      const dependency = edge.record;
      if (dependency.builtin) return bindingsFor(dependency.exports);
      if (dependency.state === 'failed') throw dependency.error;
      if (dependency.asynchronous && dependency.state !== 'evaluated' && !dependency.executingBody) {
        if (!isCompatMode() || (dependency.state !== 'evaluating' && dependency.state !== 'evaluating-async')) {
          throw moduleError('ERR_HOME_MODULE_LINK', `Async dependency not evaluated: ${request}`);
        }
      }
      const mod = dependency.module || Module._cache[dependency.payload.path];
      if (!mod) {
        if (instantiatingGraph) return {};
        throw moduleError('ERR_HOME_MODULE_LINK', `Dependency module not initialized: ${request}`);
      }
      return mod.exports;
    }
    staticImport.toDefault = importDefault;
    staticImport.toStar = importStar;
    function dynamicImport(specifier, options) {
      let request;
      let urlSuffix = '';
      let attributeType;
      const callerAncestry = evalAncestry ? evalAncestry.getStore() : null;
      const compatMode = isCompatMode();
      try {
        // EvaluateImportCall performs ToString now (string hint, rejecting
        // Symbols), but reports conversion/loading failures through a promise.
        request = `${specifier}`;
        if (options !== undefined) {
          if (!compatMode || options === null || typeof options !== 'object') {
            throw moduleError('ERR_HOME_UNSUPPORTED_IMPORT', 'Dynamic import attributes are not implemented');
          }
          const attr = options.with !== undefined ? options.with : options.assert;
          if (attr !== undefined) {
            if (attr === null || typeof attr !== 'object') {
              throw moduleError('ERR_HOME_UNSUPPORTED_IMPORT', 'Dynamic import attributes are not implemented');
            }
            if (attr.type !== undefined) attributeType = `${attr.type}`;
          }
        }
        if (request.slice(0, 5).toLowerCase() === 'file:') {
          if (request.includes('?') || request.includes('#')) {
            if (!compatMode) throw moduleError('ERR_HOME_UNSUPPORTED_IMPORT', 'Dynamic import URL queries and fragments are not implemented');
            const parsedUrl = new builtins['node:url'].URL(request);
            urlSuffix = `${parsedUrl.search || ''}${parsedUrl.hash || ''}`;
            parsedUrl.search = '';
            parsedUrl.hash = '';
            request = builtins['node:url'].fileURLToPath(parsedUrl.href);
          } else {
            request = builtins['node:url'].fileURLToPath(request);
          }
        }
        else if ((request.startsWith('/') || request.startsWith('./') || request.startsWith('../')) && (request.includes('?') || request.includes('#'))) {
          if (!compatMode) throw moduleError('ERR_HOME_UNSUPPORTED_IMPORT', 'Dynamic import URL queries and fragments are not implemented');
          const qIdx = request.indexOf('?');
          const hIdx = request.indexOf('#');
          const cut = qIdx === -1 ? hIdx : (hIdx === -1 ? qIdx : Math.min(qIdx, hIdx));
          urlSuffix = request.slice(cut);
          request = request.slice(0, cut);
        }
      }
      catch (error) {
        return Promise.reject(error);
      }
      // Defer linkage and evaluation until after the current execution turn.
      // The static graph and explicit source require() remain independent.
      return Promise.resolve().then(function() {
        if (attributeType !== undefined) request += TYPE_MARKER + attributeType;
        const evaluate = function(root) {
          if (!compatMode && !root.builtin && root.payload.format === 'json') throw moduleError('ERR_HOME_UNSUPPORTED_IMPORT', 'Dynamic JSON imports require attribute support');
          return evaluateAsync(root, false, [], callerAncestry);
        };
        const root = graphWhenLoaded(request, payload.path, true, urlSuffix);
        return root instanceof Promise ? root.then(evaluate) : evaluate(root);
      }).then(namespaceFor);
    }
    record.execute = function(evalDepsFn) {
      if (payload.format === 'json') {
        module.exports = JSON.parse(payload.source);
        return;
      }
      if (payload.format === 'value') {
        module.exports = payload.value;
        return;
      }
      if (payload.format === 'object') {
        // A copy, as Bun makes: later changes to the plugin's object stay its own.
        Object.keys(payload.exports).forEach(function(name) {
          if (name !== '__esModule') module.exports[name] = payload.exports[name];
        });
        return;
      }
      // The import accessor is separate from explicit source require(): only
      // linked static edges may read an already evaluated async dependency.
      // ESM declarations own their scope: a local require/exports must shadow
      // host conveniences, including var's undefined value before assignment.
      // The arrow retains the wrapper's receiver/arguments and returns an async
      // module's promise directly, without an extra async adoption boundary.
      const source = payload.esModule
        ? `return (${(isCompatMode() ? !!payload.topLevelAwait : record.asynchronous) ? 'async ' : ''}() => {\n${payload.source}\n})();`
        : payload.source;
      // ECMA-262 Strict Mode Code: modules and their enclosed functions are
      // strict. Apply this to the receiver-owning wrapper as well as the arrow.
      const strict = payload.esModule ? '"use strict";\n' : '';
      // Attribute retained function/async frames to this emitted module. The
      // encoded file URL keeps path line breaks out of the directive; the
      // suffix distinguishes generated positions from original TS locations.
      const factorySource = `(function(${payload.metaBinding}, module, ${payload.importBinding || '__home_unused_import'}, ${payload.dynamicImportBinding || '__home_unused_dynamic_import'}, ${payload.evalDepsBinding || '__home_unused_eval_deps'}) { return ${!payload.esModule && record.asynchronous ? 'async ' : ''}function(exports, require, ${payload.moduleBinding || 'module'}, __filename, __dirname) {\n${strict}${source}\n}; })\n//# sourceURL=${metadata.url}?home-emitted`;
      // Zig-js retains the directive without a new evaluation boundary, so
      // its enclosing evaluation budget remains shared across module loads.
      const factory = rawEvaluate ? rawEvaluate(factorySource, `${metadata.url}?home-emitted`) : (0, eval)(factorySource);
      const wrapper = factory(metadata, module, staticImport, dynamicImport, evalDepsFn || function() {});
      return wrapper.call(payload.esModule ? undefined : module.exports, module.exports, localRequire, module, payload.path, directory);
    };
  }
  function hasHoistHook(record) {
    return !!(
      record &&
      !record.builtin &&
      record.payload &&
      record.payload.esModule &&
      record.payload.evalDepsBinding &&
      record.payload.source.indexOf(record.payload.evalDepsBinding) !== -1
    );
  }
  function graphHasCycle(root) {
    const visiting = new Set();
    const visited = new Set();
    function dfs(rec) {
      if (!rec || rec.builtin || rec.asynchronous || rec.state === 'evaluated' || rec.state === 'evaluating') return false;
      if (visiting.has(rec)) return true;
      if (visited.has(rec)) return false;
      visiting.add(rec);
      for (let i = 0; i < rec.dependencies.length; i++) {
        if (dfs(rec.dependencies[i].record)) return true;
      }
      visiting.delete(rec);
      visited.add(rec);
      return false;
    }
    return dfs(root);
  }
  function recordDependsOn(start, target) {
    if (start === target) return true;
    const seen = new Set();
    const stack = [start];
    while (stack.length > 0) {
      const cur = stack.pop();
      if (!cur || seen.has(cur)) continue;
      seen.add(cur);
      if (cur === target) return true;
      if (cur.dependencies) {
        for (let i = 0; i < cur.dependencies.length; i++) {
          stack.push(cur.dependencies[i].record);
        }
      }
    }
    return false;
  }
  function evaluateSyncCyclicGraph(root, asMain, parent) {
    const postOrder = [];
    const seen = new Set();
    function collect(rec) {
      if (!rec || rec.builtin || seen.has(rec)) return;
      if (rec.asynchronous) throw moduleError('ERR_REQUIRE_ASYNC_MODULE', `require() cannot evaluate an async module graph: ${rec.payload.path}`);
      if (rec.state === 'failed') {
        if (rec.payload.esModule || !rec.module) throw rec.error;
        rec.state = 'linked';
      }
      const cachedModule = Module._cache[rec.payload.path];
      if (cachedModule) {
        if (!rec.module) rec.module = cachedModule;
        return;
      }
      seen.add(rec);
      for (let i = 0; i < rec.dependencies.length; i++) {
        collect(rec.dependencies[i].record);
      }
      postOrder.push(rec);
    }
    collect(root);
    if (postOrder.length === 0) return root;

    // Pre-instantiate every ESM record in the cyclic graph before any body runs
    // so non-hoisting ESM members (e.g. `export const md5 = ...`) already have
    // a live `module.exports` container when cyclic barrels run `export * from`.
    for (let i = 0; i < postOrder.length; i++) {
      const rec = postOrder[i];
      if (rec.payload.esModule && !rec.module) {
        prepare(rec, rec === root ? asMain : false, rec === root ? parent : undefined);
        rec.state = 'instantiating';
      }
    }

    const reExportWirers = [];
    const enteredRecords = [];
    let failedRecord = null;

    function evaluateSingleDirect(rec, isMainRec, parentRec) {
      if (rec.state === 'evaluated' || rec.state === 'evaluating') return rec;
      if (rec.state !== 'instantiating') {
        const cachedModule = Module._cache[rec.payload.path];
        if (cachedModule) {
          if (!rec.module) rec.module = cachedModule;
          return rec;
        }
        prepare(rec, isMainRec, parentRec);
      }
      rec.state = 'evaluating';
      try {
        rec.execute();
        rec.module.loaded = true;
        rec.state = 'evaluated';
        return rec;
      } catch (error) {
        if (!failedRecord) failedRecord = rec;
        rec.error = error;
        rec.state = 'failed';
        if (!rec.payload.esModule) {
          delete Module._cache[rec.payload.path];
          if (parentRec && parentRec.children) {
            const index = parentRec.children.indexOf(rec.module);
            if (index !== -1) parentRec.children.splice(index, 1);
          }
        }
        throw error;
      }
    }

    function runStep(idx) {
      let cur = idx;
      while (cur >= 0 && !hasHoistHook(postOrder[cur])) {
        cur -= 1;
      }
      if (cur < 0) {
        instantiatingGraph = true;
        try {
          for (let pass = 0; pass < 8 && reExportWirers.length > 0; pass++) {
            let before = 0;
            for (let i = 0; i < enteredRecords.length; i++) {
              before += Object.keys(enteredRecords[i].module.exports).length;
            }
            for (let i = 0; i < reExportWirers.length; i++) {
              reExportWirers[i]();
            }
            let after = 0;
            for (let i = 0; i < enteredRecords.length; i++) {
              after += Object.keys(enteredRecords[i].module.exports).length;
            }
            if (after === before) break;
          }
        } finally {
          instantiatingGraph = false;
        }
        for (let j = 0; j <= idx; j++) {
          evaluateSingleDirect(postOrder[j], postOrder[j] === root ? asMain : false, postOrder[j] === root ? parent : undefined);
        }
        return;
      }

      const rec = postOrder[cur];
      const isRoot = rec === root;
      if (rec.state !== 'instantiating') {
        prepare(rec, isRoot ? asMain : false, isRoot ? parent : undefined);
      }
      rec.state = 'evaluating';
      enteredRecords.push(rec);
      let bodyStarted = false;
      try {
        rec.execute(function(wireReExports) {
          if (typeof wireReExports === 'function') reExportWirers.push(wireReExports);
          runStep(cur - 1);
          bodyStarted = true;
        });
        rec.module.loaded = true;
        rec.state = 'evaluated';
      } catch (error) {
        if (!failedRecord) failedRecord = rec;
        if (!bodyStarted && failedRecord !== rec && !recordDependsOn(rec, failedRecord)) {
          rec.state = 'linked';
          delete rec.module;
          delete Module._cache[rec.payload.path];
        } else {
          rec.error = error;
          rec.state = 'failed';
        }
        throw error;
      }
      for (let j = cur + 1; j <= idx; j++) {
        evaluateSingleDirect(postOrder[j], postOrder[j] === root ? asMain : false, postOrder[j] === root ? parent : undefined);
      }
    }

    try {
      runStep(postOrder.length - 1);
    } catch (error) {
      for (let i = 0; i < postOrder.length; i++) {
        const rec = postOrder[i];
        if (rec.state !== 'instantiating') continue;
        if (failedRecord && !recordDependsOn(rec, failedRecord)) {
          rec.state = 'linked';
          delete rec.module;
          delete Module._cache[rec.payload.path];
        } else {
          rec.error = error;
          rec.state = 'failed';
        }
      }
      throw error;
    }
    return root;
  }
  function evaluateSync(record, asMain, parent) {
    if (record.builtin || (record.mocked && record.state === 'evaluated' && record.module)) return record;
    if (record.asynchronous) throw moduleError('ERR_REQUIRE_ASYNC_MODULE', `require() cannot evaluate an async module graph: ${record.payload.path}`);
    if (record.state === 'failed') {
      if (record.payload.esModule || !record.module) throw record.error;
      record.state = 'linked';
    }
    const cacheKey = record.cacheKey || record.payload.path;
    const cachedModule = Module._cache[cacheKey];
    if (cachedModule) {
      if (!record.module) record.module = cachedModule;
      return record;
    }
    if (record.payload.esModule && graphHasCycle(record)) {
      return evaluateSyncCyclicGraph(record, asMain, parent);
    }
    record.state = 'evaluating';
    prepare(record, asMain, parent);
    try {
      if (hasHoistHook(record)) {
        record.execute(function() {
          record.dependencies.forEach(function(edge) {
            evaluateSync(edge.record, false);
          });
        });
      } else {
        record.dependencies.forEach(function(edge) {
          evaluateSync(edge.record, false);
        });
        record.execute();
      }
      record.module.loaded = true;
      record.state = 'evaluated';
      return record;
    }
    catch (error) {
      record.error = error;
      record.state = 'failed';
      if (!record.payload.esModule) {
        delete Module._cache[cacheKey];
        if (parent && parent.children) {
          const index = parent.children.indexOf(record.module);
          if (index !== -1) parent.children.splice(index, 1);
        }
      }
      throw error;
    }
  }
  let asyncEvalOrder = 0;
  function createCapability() {
    let resolveFn;
    let rejectFn;
    const promise = new Promise(function(resolve, reject) {
      resolveFn = resolve;
      rejectFn = reject;
    });
    return { promise: promise, resolve: resolveFn, reject: rejectFn, settled: false };
  }
  function resolveCapability(cap, value) {
    if (!cap || cap.settled) return;
    cap.settled = true;
    cap.resolve(value);
  }
  function rejectCapability(cap, error) {
    if (!cap || cap.settled) return;
    cap.settled = true;
    cap.reject(error);
  }
  function gatherAvailableAncestors(module, execList) {
    const parents = module.asyncParentModules || [];
    for (let i = 0; i < parents.length; i++) {
      const m = parents[i];
      if (execList.indexOf(m) !== -1) continue;
      if (m.cycleRoot && m.cycleRoot.state === 'failed') continue;
      if (m.state === 'failed' || m.state === 'evaluated') continue;
      m.pendingAsyncDependencies -= 1;
      if (m.pendingAsyncDependencies === 0) {
        execList.push(m);
        if (!m.payload.topLevelAwait) {
          gatherAvailableAncestors(m, execList);
        }
      }
    }
  }
  function asyncModuleExecutionRejected(module, error) {
    if (module.state === 'failed') return;
    module.state = 'failed';
    module.error = error;
    module.asyncEvaluation = 0;
    if (module.topLevelCapability) rejectCapability(module.topLevelCapability, error);
    const parents = module.asyncParentModules || [];
    for (let i = 0; i < parents.length; i++) {
      asyncModuleExecutionRejected(parents[i], error);
    }
    if (module.cycleRoot && module.cycleRoot !== module && module.cycleRoot.state !== 'failed') {
      asyncModuleExecutionRejected(module.cycleRoot, error);
    }
  }
  function asyncModuleExecutionFulfilled(module) {
    if (module.state === 'failed' || module.state === 'evaluated') return;
    module.asyncEvaluation = 0;
    module.module.loaded = true;
    module.state = 'evaluated';
    if (module.topLevelCapability) resolveCapability(module.topLevelCapability, module);
    const execList = [];
    gatherAvailableAncestors(module, execList);
    execList.sort(function(a, b) {
      return (a.asyncEvaluation || 0) - (b.asyncEvaluation || 0);
    });
    for (let i = 0; i < execList.length; i++) {
      const m = execList[i];
      if (m.state === 'failed' || m.state === 'evaluated') continue;
      if (m.payload.topLevelAwait) {
        executeAsyncModule(m);
      } else {
        try {
          m.execute();
        } catch (error) {
          asyncModuleExecutionRejected(m, error);
          continue;
        }
        m.asyncEvaluation = 0;
        m.module.loaded = true;
        m.state = 'evaluated';
        if (m.topLevelCapability) resolveCapability(m.topLevelCapability, m);
      }
    }
  }
  // Run a module body so that dynamic imports it starts, directly or through
  // functions it calls, know which bodies are suspended waiting for them.
  function executeWithAncestry(module) {
    if (!evalAncestry) return module.execute();
    const ancestry = new Set(evalAncestry.getStore() || []);
    ancestry.add(module);
    return evalAncestry.run(ancestry, function() { return module.execute(); });
  }
  // Whether waiting for `module` would wait for a body in `ancestry`, which is
  // itself waiting for this import. Bun links to such a module as it stands.
  function awaitsAncestor(module, ancestry) {
    if (!ancestry || ancestry.size === 0) return false;
    const seen = new Set();
    const pending = [module];
    while (pending.length > 0) {
      const current = pending.pop();
      if (current.builtin || seen.has(current)) continue;
      seen.add(current);
      if (current.state === 'evaluated' || current.state === 'failed') continue;
      if (ancestry.has(current)) return true;
      for (let i = 0; i < current.dependencies.length; i++) pending.push(current.dependencies[i].record);
    }
    return false;
  }
  function executeAsyncModule(module) {
    try {
      const result = executeWithAncestry(module);
      Promise.resolve(result).then(function() {
        asyncModuleExecutionFulfilled(module);
      }, function(error) {
        asyncModuleExecutionRejected(module, error);
      });
    } catch (error) {
      asyncModuleExecutionRejected(module, error);
    }
  }
  function innerModuleEvaluation(module, stack, index, asMain, ancestry) {
    if (module.builtin) return index;
    if (module.state === 'evaluated') return index;
    if (module.state === 'failed') throw module.error;
    if (module.state === 'evaluating' || module.state === 'evaluating-async') return index;
    if (!module.asynchronous) {
      evaluateSync(module, asMain);
      return index;
    }
    module.state = 'evaluating';
    module.dfsIndex = index;
    module.dfsAncestorIndex = index;
    module.pendingAsyncDependencies = 0;
    module.asyncParentModules = [];
    module.asyncEvaluation = 0;
    prepare(module, asMain);
    index += 1;
    stack.push(module);
    for (let i = 0; i < module.dependencies.length; i++) {
      const dep = module.dependencies[i].record;
      if (dep.builtin) continue;
      index = innerModuleEvaluation(dep, stack, index, false, ancestry);
      if (dep.state === 'evaluating') {
        module.dfsAncestorIndex = Math.min(module.dfsAncestorIndex, dep.dfsAncestorIndex);
        if (dep.asyncEvaluation > 0 && dep.asyncParentModules.indexOf(module) === -1) {
          dep.asyncParentModules.push(module);
          module.pendingAsyncDependencies += 1;
        }
      } else {
        const depRoot = dep.cycleRoot || dep;
        if (depRoot.state === 'failed') throw depRoot.error;
        if (depRoot.state === 'evaluating-async' && depRoot.asyncParentModules.indexOf(module) === -1 && !awaitsAncestor(dep, ancestry)) {
          depRoot.asyncParentModules.push(module);
          module.pendingAsyncDependencies += 1;
        }
      }
    }
    if (module.pendingAsyncDependencies > 0 || module.payload.topLevelAwait) {
      module.asyncEvaluation = ++asyncEvalOrder;
      if (module.pendingAsyncDependencies === 0) {
        executeAsyncModule(module);
      }
    } else {
      module.execute();
    }
    if (module.dfsAncestorIndex === module.dfsIndex) {
      let done = false;
      while (!done) {
        const required = stack.pop();
        required.cycleRoot = module;
        if (required.state !== 'failed') {
          if (required.asyncEvaluation > 0) {
            required.state = 'evaluating-async';
          } else {
            required.module.loaded = true;
            required.state = 'evaluated';
          }
        }
        if (required === module) done = true;
      }
    }
    return index;
  }
  function evaluateAsyncGraph(root, asMain, ancestry) {
    if (root.builtin || !root.asynchronous) return Promise.resolve(evaluateSync(root, asMain));
    if (root.state === 'failed') return Promise.reject(root.error);
    if (root.state === 'evaluated') return Promise.resolve(root);
    if (root.state === 'evaluating-async') {
      const target = root.cycleRoot || root;
      if (target.topLevelCapability) return target.topLevelCapability.promise;
      target.topLevelCapability = createCapability();
      return target.topLevelCapability.promise;
    }
    const capability = createCapability();
    root.topLevelCapability = capability;
    const stack = [];
    try {
      innerModuleEvaluation(root, stack, 0, asMain, ancestry);
      if (root.state === 'evaluated') {
        resolveCapability(capability, root);
      } else if (root.state === 'failed') {
        rejectCapability(capability, root.error);
      }
    } catch (error) {
      for (let i = 0; i < stack.length; i++) {
        stack[i].state = 'failed';
        stack[i].error = error;
        stack[i].asyncEvaluation = 0;
      }
      root.state = 'failed';
      root.error = error;
      root.asyncEvaluation = 0;
      rejectCapability(capability, error);
    }
    return capability.promise;
  }
  function evaluateAsync(record, asMain, ancestors, causalAncestry) {
    if (record.builtin || !record.asynchronous) return Promise.resolve(evaluateSync(record, asMain));
    if (isCompatMode()) return evaluateAsyncGraph(record, asMain, causalAncestry);
    if (record.state === 'failed') return Promise.reject(record.error);
    if (record.state === 'evaluated') return Promise.resolve(record);
    if (ancestors.indexOf(record) !== -1) return Promise.reject(moduleError('ERR_HOME_ASYNC_MODULE_CYCLE', `Async module cycles are not implemented: ${record.payload.path}`));
    if (record.executingBody && causalAncestry && causalAncestry.has(record)) return Promise.resolve(record);
    if (record.promise) return record.promise;
    record.state = 'evaluating';
    prepare(record, asMain);
    const chain = ancestors.concat([record]);
    function runBody() {
      if (record.payload.topLevelAwait) {
        record.executingBody = true;
        if (evalAncestry) {
          const prev = evalAncestry.getStore();
          const next = new Set(prev ? Array.from(prev) : []);
          next.add(record);
          return evalAncestry.run(next, function() {
            return record.execute();
          });
        }
      }
      return record.execute();
    }
    try {
      // ECMA-262 InnerModuleEvaluation starts later independent siblings even
      // while an earlier dependency is suspended. Serial awaiting can deadlock
      // a valid graph where a later sibling resolves the earlier one's await.
      const dependencies = record.dependencies.map(function(edge) {
        return evaluateAsync(edge.record, false, chain, causalAncestry);
      });
      const hasAsyncDependency = record.dependencies.some(function(edge) {
        return edge.record.asynchronous;
      });
      // Without async dependencies, start the body immediately, up to its first
      // await. An extra checkpoint here would reorder sibling side effects.
      const execution = hasAsyncDependency
        ? Promise.all(dependencies).then(function() {
          return runBody();
        })
        : runBody();
      record.promise = Promise.resolve(execution).then(function() {
        record.executingBody = false;
        record.module.loaded = true;
        record.state = 'evaluated';
        // Return the record, never raw exports: CJS may export a thenable.
        return record;
      }, function(error) {
        record.executingBody = false;
        record.error = error;
        record.state = 'failed';
        throw error;
      });
    }
    catch (error) {
      record.executingBody = false;
      record.error = error;
      record.state = 'failed';
      record.promise = Promise.reject(error);
    }
    return record.promise;
  }
  function namespaceFor(record) {
    if (record.namespace) return record.namespace;
    const exports = record.builtin ? bindingsFor(record.exports) : record.module.exports;
    const esm = !record.builtin && record.payload.esModule;
    const namespace = Object.create(null);
    // Data that is not an object has no names of its own to import.
    const data = !record.builtin && (record.payload.format === 'json' || record.payload.format === 'value');
    const named = exports !== null && (typeof exports === 'object' || typeof exports === 'function') && !(data && Array.isArray(exports));
    const names = (named ? Object.keys(exports) : []).filter(function(name) {
      return esm ? name !== '__esModule' : name !== 'default';
    });
    if (!esm) names.push('default');
    names.sort().forEach(function(name) {
      if (!esm && name === 'default') Object.defineProperty(namespace, name, { enumerable: true, value: sourceOf(exports) });
      else Object.defineProperty(namespace, name, { enumerable: true, get: function() {
        return namespaceMember(exports, name);
      } });
    });
    Object.defineProperty(namespace, Symbol.toStringTag, { value: 'Module' });
    Object.preventExtensions(namespace);
    record.namespace = namespace;
    // A genuine `then` export is deliberately visible: the actual promise
    // resolution procedure may call it, as native dynamic import does.
    return namespace;
  }
  function load(specifier, parent, asMain) {
    if (Object.prototype.hasOwnProperty.call(mockedRecords, specifier)) {
      return mockedRecords[specifier].module.exports;
    }
    // Resolve through the live hook before inspecting the actual shared cache.
    // A cached module's exports may be replaced without executing its source.
    const filename = Module._resolveFilename(specifier, parent, asMain);
    if (typeof filename !== 'string') throw new TypeError('Module resolution must return a filename string');
    if (isBuiltin(filename)) return builtins[filename];
    const known = records[filename];
    if (known && known.asynchronous) throw moduleError('ERR_REQUIRE_ASYNC_MODULE', `require() cannot evaluate an async module graph: ${filename}`);
    if (known && known.state === 'failed' && known.payload.esModule) throw known.error;
    const cached = Module._cache[filename];
    if (cached) {
      attachChild(parent, cached);
      return requiredExports(cached, known);
    }
    // CommonJS cache eviction means the next load reads and compiles the
    // current file, including a retry after a throwing or rewritten module.
    // ESM linkage/error identity remains owned by its separate module record.
    if (known && !known.payload.esModule) delete records[filename];
    let root;
    try {
      root = graph(filename, parentPath(parent), false, '', !pathApi.isAbsolute(filename));
    }
    catch (error) {
      if (!(error instanceof PendingLoad)) throw error;
      throw new TypeError(`require() async module "${error.path}" is unsupported. use "await import()" instead.`);
    }
    const record = evaluateSync(root, asMain, parent);
    return record.builtin ? record.exports : requiredExports(record.module, record);
  }
  // The entry runs as a script whatever its extension.
  let entryPath;
  Home.startModule = function(specifier, preload) {
    let state = 'pending';
    let failure;
    let settledPromise = null;
    const asMain = !preload;
    if (asMain) entryPath = String(specifier);
    const root = graphWhenLoaded(String(specifier), '', true);
    if (!(root instanceof Promise) && !root.asynchronous) {
      evaluateSync(root, asMain);
      state = 'fulfilled';
      settledPromise = Promise.resolve();
    }
    else {
      const evaluated = root instanceof Promise
        ? root.then(function(linked) { return evaluateAsync(linked, asMain, [], null); })
        : evaluateAsync(root, asMain, [], null);
      settledPromise = evaluated.then(function() {
        state = 'fulfilled';
      }, function(error) {
        state = 'rejected';
        failure = error;
      });
    }
    // The native runner protects this closure across the engine's microtask
    // checkpoint, then invokes it. A pending or rejected entry cannot exit 0.
    const check = function() {
      if (state === 'rejected') throw failure;
      if (state !== 'fulfilled') throw moduleError('ERR_HOME_UNSETTLED_MODULE', `Module evaluation is still pending: ${specifier}`);
    };
    check.promise = settledPromise;
    return check;
  };
  /** Starts a program. What it throws is uncaught, so it goes where those errors go. */
  Home.runProgram = function(start) {
    let done = false;
    let check;
    const failed = function(error) {
      done = true;
      const { raise } = globalThis.process.__homeUncaught;
      // Bun loads a module through a promise, and says so to the listeners.
      raise(error, 'uncaughtException', undefined, records[entryPath] && records[entryPath].payload.esModule ? 'unhandledRejection' : 'uncaughtException');
    };
    try { check = start(); }
    catch (error) {
      failed(error);
      return function() {};
    }
    check.promise.then(function() { check(); }).catch(failed);
    return function() { if (!done) check(); };
  };
  /** Runs each preload to completion, in order, and then the program. */
  Home.startProgram = function(entry, preloads) {
    let index = 0;
    let current;
    let failure;
    const next = function() {
      while (index < preloads.length) {
        const check = Home.startModule(preloads[index++], true);
        current = check;
        let settled = true;
        try { check(); }
        catch { settled = false; }
        if (!settled) return check.promise.then(function() { check(); return next(); });
      }
      current = Home.startModule(entry);
      return current.promise;
    };
    const promise = Promise.resolve(next()).catch(function(error) {
      failure = { error: error };
    });
    const check = function() {
      if (failure) throw failure.error;
      current();
    };
    check.promise = promise.then(check);
    check.promise.catch(function() {});
    return check;
  };
  Home.resolveModule = function(specifier, parentPath) {
    specifier = String(specifier);
    if (isBuiltin(specifier)) return specifier;
    const resolved = resolveNative(String(specifier), String(parentPath || ''), true);
    if (resolved === null) throw notFound(specifier, parentPath, 'resolve');
    return resolved.path;
  };
  Home.resolveSync = function(specifier, root) {
    specifier = String(specifier);
    if (isBuiltin(specifier)) return specifier;
    let parent = '';
    if (root !== undefined && root !== null && String(root).length > 0) {
      let r = String(root);
      if (r.slice(0, 5).toLowerCase() === 'file:') {
        r = builtins['node:url'].fileURLToPath(r);
      }
      const fsMod = builtins['node:fs'];
      let isDir = false;
      if (fsMod && typeof fsMod.statSync === 'function') {
        try { isDir = fsMod.statSync(r).isDirectory(); } catch {}
      }
      parent = isDir || r.endsWith('/') ? pathApi.join(r, '__home_resolve__.js') : r;
    } else if (typeof process !== 'undefined' && typeof process.cwd === 'function') {
      parent = pathApi.join(process.cwd(), '__home_resolve__.js');
    }
    const plugged = resolveWithPlugins(specifier, parent);
    if (plugged !== undefined) return plugged;
    let resolved = null;
    try { resolved = resolveNative(specifier, parent, true, true); } catch (e) {
      try { resolved = resolveNative(specifier, parent, true, false); } catch { throw e; }
    }
    if (resolved === null) {
      resolved = resolveNative(specifier, parent, true, false);
    }
    if (resolved === null) {
      throw notFound(specifier, root === undefined || root === null ? '' : String(root), 'resolve');
    }
    return resolved.path;
  };
  Home.evalModule = function(source, virtualPath) {
    if (typeof rawTranspileVirtual !== 'function') throw new Error('Virtual module transpiler unavailable');
    const vpath = String(virtualPath || pathApi.join(process.cwd(), '[eval].ts'));
    const payload = rawTranspileVirtual(String(source), vpath);
    if (payload === null) throw new Error(`Cannot load ${vpath}`);
    if (payload.syntaxError) throw syntaxError(payload);
    const record = { payload: payload, dependencies: [], asynchronous: !!(payload.esModule && payload.topLevelAwait), state: 'linked' };
    records[vpath] = record;
    entryPath = vpath;
    linkDependencies(record);
    let changed = true;
    while (changed) {
      changed = false;
      Object.keys(records).forEach(function(path) {
        const rec = records[path];
        if (!rec.asynchronous && rec.dependencies.some(edge => edge.record.asynchronous)) {
          rec.asynchronous = true;
          changed = true;
        }
      });
    }
    let state = 'pending';
    let failure;
    let promise = Promise.resolve();
    if (!record.asynchronous) {
      evaluateSync(record, true);
      state = 'fulfilled';
    } else {
      promise = evaluateAsync(record, true, []).then(function() {
        state = 'fulfilled';
      }, function(error) {
        state = 'rejected';
        failure = error;
      });
    }
    const check = function() {
      if (state === 'rejected') throw failure;
      if (state !== 'fulfilled') throw moduleError('ERR_HOME_UNSETTLED_MODULE', `Module evaluation is still pending: ${vpath}`);
    };
    check.promise = promise;
    return check;
  };
  Home.createRequire = function(parentPath) {
    if (typeof parentPath !== 'string' || parentPath.charAt(0) !== '/' || parentPath.indexOf('\0') !== -1) throw new TypeError('Home require referrer must be an absolute POSIX filename');
    if (parentPath.charAt(parentPath.length - 1) === '/') parentPath += '__home_require__.js';
    const module = new Module(parentPath);
    module.filename = parentPath;
    return makeRequire(module);
  };
  function applyMockExportsInPlace(target, replacement, isEsmTarget) {
    const src = (replacement !== null && (typeof replacement === 'object' || typeof replacement === 'function'))
      ? replacement
      : { default: replacement };
    if (isEsmTarget) {
      for (const k of Object.keys(target)) {
        if (k === '__esModule') continue;
        if (!(k in src)) {
          try { delete target[k]; } catch {}
        }
      }
    }
    const keys = Object.keys(src);
    for (let i = 0; i < keys.length; i++) {
      const k = keys[i];
      const rawVal = src[k];
      try {
        Object.defineProperty(target, k, {
          value: rawVal,
          writable: true,
          enumerable: k !== '__esModule',
          configurable: true,
        });
      } catch {
        try { target[k] = rawVal; } catch {}
      }
    }
    if ('default' in src && !Object.prototype.hasOwnProperty.call(target, 'default')) {
      try {
        Object.defineProperty(target, 'default', {
          value: src.default,
          writable: true,
          enumerable: true,
          configurable: true,
        });
      } catch {}
    }
    if (isEsmTarget && !Object.prototype.hasOwnProperty.call(target, '__esModule')) {
      try {
        Object.defineProperty(target, '__esModule', { value: true, configurable: true });
      } catch {}
    }
  }

  function restoreMockDescriptors(target, origDescs) {
    for (const k of Object.keys(target)) {
      if (!Object.prototype.hasOwnProperty.call(origDescs, k)) {
        try { delete target[k]; } catch {}
      }
    }
    for (const k of Object.keys(origDescs)) {
      try { Object.defineProperty(target, k, origDescs[k]); } catch {}
    }
  }

  Home.mockModule = function(specifier, parentPath, factory) {
    specifier = String(specifier);
    if (typeof factory !== 'function') throw new TypeError('mock.module() requires a factory function');
    const disposeSym = typeof Symbol === 'function' && Symbol.dispose ? Symbol.dispose : Symbol.for('nodejs.dispose');

    if (isBuiltin(specifier)) {
      const bare = specifier.startsWith('node:') ? specifier.slice(5) : specifier;
      const target = builtins[specifier];
      const origDescs = Object.getOwnPropertyDescriptors(target);
      const applyVal = (val) => {
        applyMockExportsInPlace(target, val, false);
        refreshBindings(target);
        if (builtinRecords[bare]) delete builtinRecords[bare].namespace;
      };
      const clear = () => {
        restoreMockDescriptors(target, origDescs);
        refreshBindings(target);
        if (builtinRecords[bare]) delete builtinRecords[bare].namespace;
      };
      const handle = { clear, [disposeSym]: clear };
      const out = factory();
      if (out !== null && (typeof out === 'object' || typeof out === 'function') && typeof out.then === 'function') {
        return Promise.resolve(out).then((resolvedVal) => { applyVal(resolvedVal); return handle; });
      }
      applyVal(out);
      return handle;
    }

    const resolved = resolveNative(specifier, String(parentPath || ''), true, true) ||
      resolveNative(specifier, String(parentPath || ''), true, false);

    if (resolved && resolved.path) {
      const modPath = resolved.path;
      const hadCache = Object.prototype.hasOwnProperty.call(Module._cache, modPath);
      const hadRecord = Object.prototype.hasOwnProperty.call(records, modPath);
      const prevRecord = hadRecord ? records[modPath] : null;
      const existingMod = hadCache ? Module._cache[modPath] : (prevRecord && prevRecord.module ? prevRecord.module : null);
      const origDescs = existingMod ? Object.getOwnPropertyDescriptors(existingMod.exports) : null;

      const applyVal = (val) => {
        if (existingMod) {
          applyMockExportsInPlace(existingMod.exports, val, true);
          Module._cache[modPath] = existingMod;
          if (records[modPath]) {
            records[modPath].mocked = true;
            delete records[modPath].namespace;
          }
        } else {
          const mod = new Module(modPath, null);
          mod.filename = modPath;
          mod.loaded = true;
          applyMockExportsInPlace(mod.exports, val, true);
          Module._cache[modPath] = mod;
          records[modPath] = {
            payload: { path: modPath, esModule: true, topLevelAwait: false, format: 'commonjs' },
            dependencies: [],
            asynchronous: false,
            state: 'evaluated',
            mocked: true,
            module: mod,
          };
        }
      };
      const clear = () => {
        if (existingMod && origDescs) {
          restoreMockDescriptors(existingMod.exports, origDescs);
          if (records[modPath]) {
            delete records[modPath].mocked;
            delete records[modPath].namespace;
          }
        } else {
          delete Module._cache[modPath];
          if (hadRecord && prevRecord) records[modPath] = prevRecord;
          else delete records[modPath];
        }
      };
      const handle = { clear, [disposeSym]: clear };
      const out = factory();
      if (out !== null && (typeof out === 'object' || typeof out === 'function') && typeof out.then === 'function') {
        return Promise.resolve(out).then((resolvedVal) => { applyVal(resolvedVal); return handle; });
      }
      applyVal(out);
      return handle;
    }

    // Virtual / unresolved bare module mock
    const applyVirtual = (val) => {
      const mod = mockedRecords[specifier] ? mockedRecords[specifier].module : new Module(specifier, null);
      mod.filename = specifier;
      mod.loaded = true;
      applyMockExportsInPlace(mod.exports, val, true);
      mockedRecords[specifier] = {
        payload: { path: specifier, esModule: true, topLevelAwait: false, format: 'commonjs' },
        dependencies: [],
        asynchronous: false,
        state: 'evaluated',
        mocked: true,
        module: mod,
      };
    };
    const clearVirtual = () => { delete mockedRecords[specifier]; };
    const vHandle = { clear: clearVirtual, [disposeSym]: clearVirtual };
    const vOut = factory();
    if (vOut !== null && (typeof vOut === 'object' || typeof vOut === 'function') && typeof vOut.then === 'function') {
      return Promise.resolve(vOut).then((resolvedVal) => { applyVirtual(resolvedVal); return vHandle; });
    }
    applyVirtual(vOut);
    return vHandle;
  };

  const globalModule = new Module('');
  globalModule.filename = '';
  Home.require = makeRequire(globalModule);
  Home.runModule = function(specifier) {
    return load(specifier, null, true);
  };
  globalThis.require = Home.require;
})();
