// Home-owned module linkage and evaluation for either public-C engine backend.
(function() {
  'use strict';
  const rawResolve = globalThis.__home_tool_resolve_module;
  const rawEvaluate = globalThis.__home_tool_evaluate_module;
  const rawTranspileVirtual = globalThis.__home_tool_transpile_virtual_module;
  delete globalThis.__home_tool_evaluate_module;
  const setImportHandler = globalThis.__home_tool_set_import_handler;
  delete globalThis.__home_tool_set_import_handler;
  delete globalThis.__home_tool_transpile_virtual_module;
  const conditions = globalThis.__home_tool_conditions;
  delete globalThis.__home_tool_conditions;
  const tsconfigOverride = globalThis.__home_tool_tsconfig_override || '';
  delete globalThis.__home_tool_tsconfig_override;
  const builtins = globalThis.__home_tool_builtins || Object.create(null);
  delete globalThis.__home_tool_builtins;
  const registerSourceMap = globalThis.__home_register_source_map;
  delete globalThis.__home_register_source_map;
  function isCompatMode() {
    return Boolean(builtins && Object.prototype.hasOwnProperty.call(builtins, 'node:http'));
  }
  function hasNoAddonsFlag() {
    if (globalThis.process && Array.isArray(globalThis.process.execArgv) && globalThis.process.execArgv.includes('--no-addons')) return true;
    const nodeOpts = globalThis.process && globalThis.process.env && typeof globalThis.process.env.NODE_OPTIONS === 'string'
      ? globalThis.process.env.NODE_OPTIONS
      : '';
    return /(?:^|\s)--no-addons(?:\s|$)/.test(nodeOpts);
  }
  function effectiveConditions() {
    if (!isCompatMode() || hasNoAddonsFlag()) return conditions;
    try {
      const arr = typeof conditions === 'string' && conditions ? JSON.parse(conditions) : [];
      if (Array.isArray(arr) && !arr.includes('node-addons')) {
        arr.push('node-addons');
        return JSON.stringify(arr);
      }
    } catch {}
    return conditions;
  }
  function resolveNative(specifier, parent, lookupOnly, importMode) {
    const result = rawResolve(specifier, parent, lookupOnly, !!importMode, effectiveConditions(), isCompatMode(), tsconfigOverride);
    if (result && result.error) {
      if (result.code === 'ERR_MODULE_NOT_FOUND' || result.code === 'MODULE_NOT_FOUND') {
        throw moduleError(result.code, `Cannot find module '${specifier}' from '${parent}': ${result.error}`);
      }
      throw moduleError(result.code, `Cannot resolve ${specifier} from ${parent}: ${result.error}`);
    }
    return result;
  }
  let _evalAncestry = null;
  function getEvalAncestry() {
    if (_evalAncestry === null) {
      const AsyncLocalStorageCtor = builtins['node:async_hooks'] && builtins['node:async_hooks'].AsyncLocalStorage;
      _evalAncestry = typeof AsyncLocalStorageCtor === 'function' ? new AsyncLocalStorageCtor() : false;
    }
    return _evalAncestry || null;
  }
  function isBuiltin(request) {
    return Object.prototype.hasOwnProperty.call(builtins, request);
  }
  const moduleParents = new WeakMap();
  const moduleApi = builtins['node:module'];
  const isWindows = process.platform === 'win32';
  const pathApi = builtins[isWindows ? 'path/win32' : 'path/posix'];
  function lastSeparator(path) {
    return isWindows ? Math.max(path.lastIndexOf('/'), path.lastIndexOf('\\')) : path.lastIndexOf('/');
  }
  function isPathRequest(request) {
    return request.startsWith('/') || request.startsWith('./') || request.startsWith('../') || (isWindows && pathApi.isAbsolute(request));
  }
  // Node's Module instances and prototype hook own the same real loader and
  // cache used by module-scope require() and createRequire(), not a facade.
  // https://nodejs.org/api/module.html#class-module
  function Module(id = '', parent) {
    this.id = id;
    this.path = pathApi.dirname(id);
    Object.defineProperty(this, 'exports', { value: {}, writable: true, enumerable: true, configurable: true });
    moduleParents.set(this, parent || null);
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
  function formatInvalidRequestType(value) {
    if (value === null) return ' Received null';
    if (value === undefined) return ' Received undefined';
    if (typeof value === 'function') return ` Received function ${value.name}`;
    if (typeof value === 'object') {
      if (value.constructor && value.constructor.name) {
        return ` Received an instance of ${value.constructor.name}`;
      }
      return ' Received [Object: null prototype] {}';
    }
    return ` Received type ${typeof value} (${String(value)})`;
  }
  function moduleId(request, argName = 'id') {
    if (typeof request !== 'string') {
      const msg = isCompatMode()
        ? `The "${argName}" argument must be of type string.${formatInvalidRequestType(request)}`
        : 'Module id must be a string';
      const error = new TypeError(msg);
      error.code = 'ERR_INVALID_ARG_TYPE';
      throw error;
    }
    if (request === '') {
      const msg = isCompatMode()
        ? `The argument '${argName}' must be a non-empty string. Received ''`
        : 'Module id must be a non-empty string';
      const error = new TypeError(msg);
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
  Module.prototype._compile = function(content, filename) {
    if (new.target) throw new TypeError('_compile is not a constructor');
    const src = String(content);
    const fname = typeof filename === 'string' && filename.length > 0 ? filename : (this.filename || '');
    const dirname = fname ? pathApi.dirname(fname) : '.';
    const localRequire = makeRequire(this);
    const modApi = builtins.module || builtins['node:module'] || Module;
    const wrapped = typeof modApi.wrap === 'function'
      ? modApi.wrap(src)
      : `(function (exports, require, module, __filename, __dirname) { ${src}\n});`;
    const fn = rawEvaluate ? rawEvaluate(wrapped, `${fileURL(fname)}?home-compile`) : (0, eval)(wrapped);
    return fn.call(this.exports, this.exports, localRequire, this, fname, dirname);
  };
  if (moduleApi && (typeof moduleApi === 'object' || typeof moduleApi === 'function')) {
    for (const k of Object.keys(moduleApi)) {
      const desc = Object.getOwnPropertyDescriptor(moduleApi, k);
      if (desc) Object.defineProperty(Module, k, desc);
    }
  }
  // Inventory the namespaces this host actually owns, rather than advertising
  // Node's unavailable modules. Prefer bare aliases; retain prefix-only names.
  // https://nodejs.org/api/module.html#modulebuiltinmodules
  const SCHEME_ONLY_BUILTINS = new Set(['test', 'test/reporters', 'sea', 'sqlite', 'quic']);
  Module.builtinModules = Object.freeze(Object.keys(builtins).filter(function(name) {
    return name.startsWith('node:');
  }).map(function(name) {
    const bare = name.slice(5);
    if (SCHEME_ONLY_BUILTINS.has(bare) || !isBuiltin(bare)) return name;
    const dBare = Object.getOwnPropertyDescriptor(builtins, bare);
    const dName = Object.getOwnPropertyDescriptor(builtins, name);
    if ((dBare && dBare.get) || (dName && dName.get)) return bare;
    return builtins[bare] === builtins[name] ? bare : name;
  }).sort());
  // Report the Node namespaces actually registered in this host. Missing
  // modules stay absent; Bun-only namespaces are not Node builtins.
  Module.isBuiltin = function(request) {
    if (typeof request !== 'string' || request.startsWith('internal/')) return false;
    if (SCHEME_ONLY_BUILTINS.has(request)) return false;
    return isBuiltin(request)
      && (request.startsWith('node:') || isBuiltin(`node:${request}`));
  };
  Module.Module = Module;
  Module._cache = Object.create(null);
  const NM_CHARS_REV = [115, 101, 108, 117, 100, 111, 109, 95, 101, 100, 111, 110];
  Module._nodeModulePaths = function(from) {
    if (typeof from !== 'string') {
      const err = new TypeError(`The "from" argument must be of type string. Received ${from === null ? 'null' : typeof from}`);
      err.code = 'ERR_INVALID_ARG_TYPE';
      throw err;
    }
    let resolved;
    if (!isWindows && from.length > 0 && from.charCodeAt(0) === 47 && from.indexOf('/.') === -1 && from.indexOf('//') === -1) {
      resolved = (from.length > 1 && from.charCodeAt(from.length - 1) === 47) ? from.slice(0, -1) : from;
    } else {
      resolved = pathApi.resolve(from);
    }
    if (!isWindows) {
      if (resolved === '/') return ['/node_modules'];
      const paths = [];
      let p = 0;
      let last = resolved.length;
      const nmChars = NM_CHARS_REV;
      for (let i = resolved.length - 1; i >= 0; --i) {
        const code = resolved.charCodeAt(i);
        if (code === 47) {
          if (p !== 12) paths.push(resolved.slice(0, last) + '/node_modules');
          last = i;
          p = 0;
        } else if (p !== -1) {
          if (nmChars[p] === code) ++p;
          else p = -1;
        }
      }
      paths.push('/node_modules');
      return paths;
    }
    const paths = [];
    let current = resolved;
    while (true) {
      if (pathApi.basename(current) !== 'node_modules') {
        paths.push(pathApi.join(current, 'node_modules'));
      }
      const parent = pathApi.dirname(current);
      if (parent === current) break;
      current = parent;
    }
    return paths;
  };
  Module._resolveLookupPaths = function(request, parent) {
    moduleId(request, 'request');
    if (isBuiltin(request)) return null;
    const isRelative = request === '.' || request === '..' ||
      request.startsWith('./') || request.startsWith('../') ||
      (isWindows && (request.startsWith('.\\') || request.startsWith('..\\')));
    if (isRelative && (!parent || (!parent.filename && !parent.path))) return ['.'];
    if (isRelative) {
      const baseDir = parent && typeof parent.filename === 'string' && parent.filename.length > 0
        ? pathApi.dirname(parent.filename)
        : pathApi.resolve(parent.path);
      return [baseDir];
    }
    const paths = [];
    if (parent && Array.isArray(parent.paths)) {
      for (let i = 0; i < parent.paths.length; i++) {
        if (paths.indexOf(parent.paths[i]) === -1) paths.push(parent.paths[i]);
      }
    } else if (parent && ((typeof parent.filename === 'string' && parent.filename.length > 0) || (typeof parent.path === 'string' && parent.path.length > 0))) {
      const baseDir = typeof parent.filename === 'string' && parent.filename.length > 0
        ? pathApi.dirname(parent.filename)
        : pathApi.resolve(parent.path);
      const fromParent = Module._nodeModulePaths(baseDir);
      for (let i = 0; i < fromParent.length; i++) {
        if (paths.indexOf(fromParent[i]) === -1) paths.push(fromParent[i]);
      }
    }
    const nodePathEnv = typeof process !== 'undefined' && process.env && process.env.NODE_PATH;
    if (typeof nodePathEnv === 'string' && nodePathEnv.length > 0) {
      nodePathEnv.split(isWindows ? ';' : ':').forEach(function(entry) {
        if (entry && paths.indexOf(entry) === -1) paths.push(entry);
      });
    }
    const homeDir = typeof process !== 'undefined' && process.env && (process.env.HOME || (isWindows && process.env.USERPROFILE));
    if (typeof homeDir === 'string' && homeDir.length > 0) {
      const userMods = pathApi.join(homeDir, '.node_modules');
      const userLibs = pathApi.join(homeDir, '.node_libraries');
      if (paths.indexOf(userMods) === -1) paths.push(userMods);
      if (paths.indexOf(userLibs) === -1) paths.push(userLibs);
    }
    return paths;
  };
  function findLongestRegisteredExtension(filename) {
    const exts = Module._extensions;
    if (!exts) return '.js';
    const sep = lastSeparator(filename);
    const base = sep >= 0 ? filename.slice(sep + 1) : filename;
    let start = base.indexOf('.');
    if (start === 0) start = base.indexOf('.', 1);
    while (start > 0) {
      const ext = base.slice(start);
      if (Object.prototype.hasOwnProperty.call(exts, ext) && typeof exts[ext] === 'function') {
        return ext;
      }
      start = base.indexOf('.', start + 1);
    }
    return '.js';
  }
  function statIsFile(p) {
    if (typeof builtins._fastStatIsFile === 'function') return builtins._fastStatIsFile(p);
    const fsApi = builtins.fs;
    if (!fsApi || typeof fsApi.statSync !== 'function') return false;
    try {
      const st = fsApi.statSync(p);
      return Boolean(st && typeof st.isFile === 'function' && st.isFile());
    } catch { return false; }
  }
  function resolveCompatFileOrExt(basePath) {
    if (statIsFile(basePath)) return basePath;
    const exts = Module._extensions ? Object.keys(Module._extensions) : ['.js', '.json', '.node'];
    for (let i = 0; i < exts.length; i++) {
      const candidate = basePath + exts[i];
      if (statIsFile(candidate)) return candidate;
    }
    return null;
  }
  function resolveCompatDirectory(dirPath) {
    const pkgPath = pathApi.join(dirPath, 'package.json');
    const fastRead = typeof builtins._fastReadFileUtf8 === 'function' ? builtins._fastReadFileUtf8 : null;
    const fsApi = fastRead ? null : builtins.fs;
    if ((fastRead || (fsApi && typeof fsApi.readFileSync === 'function')) && statIsFile(pkgPath)) {
      try {
        const pkg = JSON.parse(fastRead ? fastRead(pkgPath) : fsApi.readFileSync(pkgPath, 'utf8'));
        if (pkg && typeof pkg.main === 'string' && pkg.main.length > 0) {
          const mainBase = pathApi.resolve(dirPath, pkg.main);
          const directMain = resolveCompatFileOrExt(mainBase);
          if (directMain !== null) return directMain;
          const exts = Module._extensions ? Object.keys(Module._extensions) : ['.js', '.json', '.node'];
          for (let i = 0; i < exts.length; i++) {
            const idxCandidate = pathApi.join(mainBase, 'index' + exts[i]);
            if (statIsFile(idxCandidate)) return idxCandidate;
          }
        }
      } catch {}
    }
    const exts = Module._extensions ? Object.keys(Module._extensions) : ['.js', '.json', '.node'];
    for (let i = 0; i < exts.length; i++) {
      const candidate = pathApi.join(dirPath, 'index' + exts[i]);
      if (statIsFile(candidate)) return candidate;
    }
    return null;
  }
  function resolveCompatExtensionPath(request, parent) {
    if (!isCompatMode() || typeof request !== 'string' || request.length === 0) return null;
    const isAbs = pathApi.isAbsolute(request);
    const isRel = request.startsWith('./') || request.startsWith('../') || request === '.' || request === '..' ||
      (isWindows && (request.startsWith('.\\') || request.startsWith('..\\')));
    if (!isAbs && !isRel) return null;
    const endsWithSep = request.endsWith('/') || (isWindows && request.endsWith('\\'));
    const endsWithDotSeg = /(?:^|[\\/])\.\.?$/.test(request);
    const baseDir = parentPath(parent) ? pathApi.dirname(parentPath(parent)) : (globalThis.process && typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '.');
    const resolvedBase = isAbs ? pathApi.resolve(request) : pathApi.resolve(baseDir, request);
    if (!endsWithSep && !endsWithDotSeg) {
      const fileHit = resolveCompatFileOrExt(resolvedBase);
      if (fileHit !== null) return fileHit;
      return resolveCompatDirectory(resolvedBase);
    }
    return resolveCompatDirectory(resolvedBase);
  }
  function resolveCompatBareFromDirs(request, dirs) {
    if (!isCompatMode() || !Array.isArray(dirs) || dirs.length === 0) return null;
    const endsWithSep = request.endsWith('/') || (isWindows && request.endsWith('\\'));
    const trimmed = endsWithSep ? request.slice(0, -1) : request;
    for (let i = 0; i < dirs.length; i++) {
      const base = pathApi.join(dirs[i], trimmed);
      if (!endsWithSep) {
        const fileHit = resolveCompatFileOrExt(base);
        if (fileHit !== null) return fileHit;
      }
      const dirHit = resolveCompatDirectory(base);
      if (dirHit !== null) return dirHit;
    }
    return null;
  }
  function isPreserveSymlinks() {
    return Boolean(
      globalThis.process && (
        (Array.isArray(globalThis.process.execArgv) && globalThis.process.execArgv.includes('--preserve-symlinks'))
        || (globalThis.process.env && globalThis.process.env.NODE_PRESERVE_SYMLINKS === '1')
      )
    );
  }
  function isPreserveSymlinksMain() {
    return Boolean(
      globalThis.process && (
        (Array.isArray(globalThis.process.execArgv) && globalThis.process.execArgv.includes('--preserve-symlinks-main'))
        || (globalThis.process.env && globalThis.process.env.NODE_PRESERVE_SYMLINKS_MAIN === '1')
      )
    );
  }
  Module._pathCache = Object.create(null);
  // Keep Node's hook signature; this host has no main-only symlink policy.
  // eslint-disable-next-line pickier/no-unused-vars
  Module._resolveFilename = function(request, parent, isMain, options) {
    if (new.target) throw new TypeError('_resolveFilename is not a constructor');
    moduleId(request, 'request');
    if (isCompatMode() && options !== undefined && options !== null) {
      if (typeof options !== 'object') {
        const err = new TypeError(`The "options" argument must be of type object.${formatInvalidRequestType(options)}`);
        err.code = 'ERR_INVALID_ARG_TYPE';
        throw err;
      }
      if (options.paths !== undefined && !Array.isArray(options.paths)) {
        const err = new TypeError(`The argument 'options.paths' must be an array.${formatInvalidRequestType(options.paths)}`);
        err.code = 'ERR_INVALID_ARG_VALUE';
        throw err;
      }
    }
    const hasCustomPaths = Boolean(isCompatMode() && options && typeof options === 'object' && Array.isArray(options.paths));
    if (options !== undefined && options !== null && !hasCustomPaths && (typeof options !== 'object' || options.paths !== undefined || Object.keys(options).length)) {
      throw moduleError('ERR_HOME_UNSUPPORTED', 'Custom CommonJS resolution options are not implemented');
    }
    if (request.startsWith('node:')) {
      if (isBuiltin(request) && !request.startsWith('node:internal/')) return request;
      throw moduleError('ERR_UNKNOWN_BUILTIN_MODULE', `No such built-in module: ${request}`);
    }
    if (isBuiltin(request)) return request;
    const extSig = (isCompatMode() && Module._extensions) ? Object.keys(Module._extensions).join('\x01') : '';
    const pCacheKey = (!hasCustomPaths && !isPreserveSymlinks()) ? `${request}\x00${parentPath(parent) || ''}\x00${extSig}` : null;
    if (pCacheKey !== null && Object.prototype.hasOwnProperty.call(Module._pathCache, pCacheKey)) {
      const cachedPath = Module._pathCache[pCacheKey];
      if (Object.prototype.hasOwnProperty.call(Module._cache, cachedPath)) return cachedPath;
    }
    const cachePathResult = (res) => {
      if (pCacheKey !== null && typeof res === 'string') Module._pathCache[pCacheKey] = res;
      return res;
    };
    const isRelOrAbs = pathApi.isAbsolute(request) || request === '.' || request === '..' ||
      request.startsWith('./') || request.startsWith('../') ||
      (isWindows && (request.startsWith('.\\') || request.startsWith('..\\')));
    if (hasCustomPaths) {
      for (let i = 0; i < options.paths.length; i++) {
        const searchDir = pathApi.resolve(String(options.paths[i]));
        if (isRelOrAbs) {
          const syntheticParent = { filename: pathApi.join(searchDir, '__home_resolve_base__.js') };
          const compatHit = resolveCompatExtensionPath(request, syntheticParent);
          if (compatHit !== null) return compatHit;
          const nativeHit = resolveNative(request, syntheticParent.filename, true);
          if (nativeHit !== null) return nativeHit.path;
        } else {
          const modDirs = Module._nodeModulePaths(searchDir);
          const bareHit = resolveCompatBareFromDirs(request, modDirs);
          if (bareHit !== null) return bareHit;
        }
      }
      throw moduleError('MODULE_NOT_FOUND', `Cannot find module '${request}'`);
    }
    if (isCompatMode()) {
      const compatFile = resolveCompatExtensionPath(request, parent);
      if (compatFile !== null) return cachePathResult(compatFile);
      if (isPreserveSymlinks() && !isRelOrAbs) {
        const bareDirs = Module._resolveLookupPaths(request, parent);
        const bareHit = resolveCompatBareFromDirs(request, bareDirs);
        if (bareHit !== null) return cachePathResult(bareHit);
      }
    }
    const resolved = resolveNative(request, parentPath(parent), true);
    if (resolved === null) {
      if (isCompatMode()) {
        if (!isRelOrAbs) {
          const bareDirs = Module._resolveLookupPaths(request, parent);
          const bareHit = resolveCompatBareFromDirs(request, bareDirs);
          if (bareHit !== null) return cachePathResult(bareHit);
          if (request === 'stream/iter') {
            throw moduleError('MODULE_NOT_FOUND', `Cannot find module '${request}'`);
          }
          throw moduleError('MODULE_NOT_FOUND', `Cannot find ${missingKind(request)} '${request}' from '${parentPath(parent)}'`);
        }
        throw moduleError('MODULE_NOT_FOUND', `Cannot find module '${request}'`);
      }
      throw moduleError('MODULE_NOT_FOUND', `Cannot find module '${request}' from '${parentPath(parent)}'`);
    }
    return cachePathResult(resolved.path);
  };
  builtins.module = builtins['node:module'] = Module;
  let mainModule = null;
  const records = Object.create(null);
  // Set when a record is linked, until `graph` has spread `asynchronous` over
  // its edges. An import of modules linked before has nothing to spread.
  let linkedRecords = false;
  const builtinRecords = Object.create(null);
  const builtinEsmSnapshots = [];
  function builtinEsmNamespaceFor(record) {
    if (record.esmNamespace) return record.esmNamespace;
    const exports = record.exports;
    const ns = Object.create(null);
    const snap = Object.create(null);
    const sync = function() {
      if (exports !== null && (typeof exports === 'object' || typeof exports === 'function')) {
        const isFn = typeof exports === 'function';
        const prevNames = Object.keys(snap);
        for (let i = 0; i < prevNames.length; i++) {
          const pk = prevNames[i];
          if (!(pk in exports)) delete snap[pk];
        }
        const names = Object.getOwnPropertyNames(exports);
        for (let i = 0; i < names.length; i++) {
          const k = names[i];
          if (k === 'default' || k === '__esModule') continue;
          const desc = Object.getOwnPropertyDescriptor(exports, k);
          if (isFn && (!desc || !desc.enumerable) && (k === 'length' || k === 'name' || k === 'prototype' || k === 'arguments' || k === 'caller')) {
            continue;
          }
          try { snap[k] = namespaceMember(exports, k); } catch {}
          if (!(k in ns)) {
            Object.defineProperty(ns, k, {
              enumerable: Boolean(desc && desc.enumerable),
              configurable: true,
              get: function() { return snap[k]; },
            });
          }
        }
        const syms = Object.getOwnPropertySymbols(exports);
        for (let i = 0; i < syms.length; i++) {
          const s = syms[i];
          if (s === Symbol.toStringTag) continue;
          const desc = Object.getOwnPropertyDescriptor(exports, s);
          try { snap[s] = exports[s]; } catch {}
          if (!Object.prototype.hasOwnProperty.call(ns, s)) {
            Object.defineProperty(ns, s, {
              enumerable: Boolean(desc && desc.enumerable),
              configurable: true,
              get: function() { return snap[s]; },
            });
          }
        }
      }
    };
    sync();
    Object.defineProperty(ns, 'default', { enumerable: true, value: exports });
    Object.defineProperty(ns, '__esModule', { enumerable: false, value: true });
    Object.defineProperty(ns, Symbol.toStringTag, { value: 'Module' });
    builtinEsmSnapshots.push(sync);
    record.esmNamespace = ns;
    return ns;
  }
  globalThis.__home_sync_builtin_esm_exports = function() {
    for (let i = 0; i < builtinEsmSnapshots.length; i++) {
      try { builtinEsmSnapshots[i](); } catch {}
    }
  };
  // Preserve emitted ESM identity while adapting genuine CommonJS values.
  globalThis.__importDefault = function(value) {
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
  globalThis.__importStar = function(value) {
    if (value && value.__esModule) return value;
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
    Object.defineProperty(namespace, 'default', { enumerable: true, value: value });
    return namespace;
  };
  function encodeFileURLSegment(part) {
    let out = '';
    for (let i = 0; i < part.length; i++) {
      const ch = part[i];
      const code = part.charCodeAt(i);
      if (code > 0x7e) {
        // Preserve surrogate pairs cleanly through encodeURIComponent.
        if (code >= 0xd800 && code <= 0xdbff && i + 1 < part.length) {
          out += encodeURIComponent(part.slice(i, i + 2));
          i += 1;
        } else {
          out += encodeURIComponent(ch);
        }
      } else if (code <= 0x20 || '"#%<>?[\\]^`{|}~'.indexOf(ch) !== -1) {
        out += '%' + code.toString(16).toUpperCase().padStart(2, '0');
      } else {
        out += ch;
      }
    }
    return out;
  }
  // Every character encodeFileURLSegment leaves alone, and the slash between segments.
  const plainFilePath = /^[!$&-;=@-Z_a-z]*$/;
  function fileURL(path) {
    if (!isWindows && plainFilePath.test(path)) return `file://${path}`;
    if (isWindows) {
      // `C:\dir\a.ts` is `file:///C:/dir/a.ts`; `\\host\share` is `file://host/share`.
      const parts = path.replace(/\\/g, '/').split('/');
      const encoded = parts.map(function(part, index) {
        return index === 0 && /^[A-Za-z]:$/.test(part) ? part : encodeFileURLSegment(part);
      }).join('/');
      return encoded.startsWith('//') ? `file:${encoded}` : `file:///${encoded}`;
    }
    return `file://${path.split('/').map(encodeFileURLSegment).join('/')}`;
  }
  // Bun calls a missing bare name a package only without a scope or subpath.
  function missingKind(request) {
    return request.includes('/') ? 'module' : 'package';
  }
  function makeRequire(module) {
    function localRequire(request) {
      return module.require(request);
    }
    localRequire.resolve = function(request, options) {
      try {
        return Module._resolveFilename(moduleId(request, 'request'), module, false, options);
      } catch (err) {
        if (isCompatMode() && err && err.code === 'ERR_UNKNOWN_BUILTIN_MODULE') {
          throw moduleError('MODULE_NOT_FOUND', `Cannot find ${missingKind(request)} '${request}' from '${parentPath(module)}'`);
        }
        if (isCompatMode() && err && err.code === 'MODULE_NOT_FOUND' && typeof request === 'string') {
          const isRelOrAbs = pathApi.isAbsolute(request) || request === '.' || request === '..' ||
            request.startsWith('./') || request.startsWith('../') ||
            (isWindows && (request.startsWith('.\\') || request.startsWith('..\\')));
          if (!isRelOrAbs && !request.startsWith('node:')) {
            throw moduleError('MODULE_NOT_FOUND', `Cannot find ${missingKind(request)} '${request}' from '${parentPath(module)}'`);
          }
        }
        throw err;
      }
    };
    localRequire.resolve.paths = function(request) {
      return Module._resolveLookupPaths(moduleId(request, 'request'), module);
    };
    localRequire.cache = Module._cache;
    if (!Module._extensions) {
      const stripBom = (s) => (s.charCodeAt(0) === 0xFEFF ? s.slice(1) : s);
      const defaultJsExt = function defaultJsExtension(mod, filename) {
        const content = builtins['node:fs'].readFileSync(filename, 'utf8');
        mod._compile(stripBom(content), filename);
      };
      const defaultJsonExt = function defaultJsonExtension(mod, filename) {
        const content = builtins['node:fs'].readFileSync(filename, 'utf8');
        mod.exports = JSON.parse(stripBom(content));
      };
      const defaultNodeExt = function defaultNodeExtension(mod, filename) {
        if (globalThis.process && typeof globalThis.process.dlopen === 'function') {
          return globalThis.process.dlopen(mod, filename);
        }
        throw new Error(`dlopen(${filename}): native addons are not supported in this runtime`);
      };
      const defaultTsExt = function defaultTsExtension(mod, filename) {
        const content = stripBom(builtins['node:fs'].readFileSync(filename, 'utf8'));
        let compiled = content;
        if (typeof rawTranspileVirtual === 'function') {
          const virtPath = /\.(?:[cm]?ts|tsx)$/i.test(filename) ? filename : `${filename}.ts`;
          const tr = rawTranspileVirtual(content, virtPath);
          if (tr && !tr.error && typeof tr.source === 'string') {
            if (tr.esModule) {
              const rec = evaluateSync(graph(filename, parentPath(mod.parent)), false, mod.parent);
              mod.exports = rec.builtin ? rec.exports : unwrapCjsModuleExports(rec, rec.module.exports);
              return;
            }
            compiled = tr.source;
          }
        }
        mod._compile(compiled, filename);
      };
      defaultJsExt.__homeDefaultExt = '.js';
      defaultJsonExt.__homeDefaultExt = '.json';
      defaultNodeExt.__homeDefaultExt = '.node';
      defaultTsExt.__homeDefaultExt = '.ts';
      Module._extensions = Object.assign(Object.create(null), {
        '.js': defaultJsExt,
        '.json': defaultJsonExt,
        '.node': defaultNodeExt,
      });
      if (isCompatMode()) {
        Module._extensions['.ts'] = defaultTsExt;
        Module._extensions['.cts'] = defaultTsExt;
        Module._extensions['.mjs'] = defaultTsExt;
        Module._extensions['.mts'] = defaultTsExt;
      }
    }
    localRequire.extensions = Module._extensions;
    Object.defineProperty(localRequire, 'main', { get: function() {
      return mainModule;
    } });
    return localRequire;
  }
  function moduleError(code, message) {
    const error = new Error(message);
    error.code = code;
    return error;
  }
  const mockedRecords = Object.create(null);
  function getBunPluginHooks() {
    const reg = globalThis.__home_bun_plugins;
    if (!reg || typeof reg !== 'object') return null;
    const onLoad = Array.isArray(reg.onLoad) ? reg.onLoad : [];
    const onResolve = Array.isArray(reg.onResolve) ? reg.onResolve : [];
    if (onLoad.length === 0 && onResolve.length === 0) return null;
    return { onLoad, onResolve };
  }
  function hasBunPluginHooks() {
    return getBunPluginHooks() !== null;
  }
  function isThenable(value) {
    return value !== null && (typeof value === 'object' || typeof value === 'function') && typeof value.then === 'function';
  }
  function pluginFilterMatches(hook, target, namespace) {
    const hookNs = hook.namespace || 'file';
    if (hookNs !== namespace) return false;
    if (!(hook.filter instanceof RegExp)) return false;
    hook.filter.lastIndex = 0;
    return hook.filter.test(target);
  }
  function decodePluginContents(contents) {
    if (typeof contents === 'string') return contents;
    if (ArrayBuffer.isView(contents)) {
      const BufCtor = globalThis.Buffer || (builtins.buffer && builtins.buffer.Buffer);
      if (BufCtor) return BufCtor.from(contents.buffer, contents.byteOffset, contents.byteLength).toString('utf8');
      if (typeof globalThis.TextDecoder === 'function') return new globalThis.TextDecoder().decode(contents);
    }
    if (contents instanceof ArrayBuffer) {
      const BufCtor = globalThis.Buffer || (builtins.buffer && builtins.buffer.Buffer);
      if (BufCtor) return BufCtor.from(contents).toString('utf8');
      if (typeof globalThis.TextDecoder === 'function') return new globalThis.TextDecoder().decode(new Uint8Array(contents));
    }
    return String(contents);
  }
  function buildPayloadFromPluginResult(loaded, resolvedPath) {
    if (!loaded || typeof loaded !== 'object') return null;
    const loader = String(loaded.loader || (loaded.exports !== undefined && loaded.contents === undefined ? 'object' : 'js')).toLowerCase();
    if (loader === 'object' || (loaded.exports !== undefined && loaded.contents === undefined)) {
      return { __pluginObjectExports: loaded.exports !== undefined ? loaded.exports : {} };
    }
    if (loaded.contents === undefined || loaded.contents === null) return null;
    const codeStr = decodePluginContents(loaded.contents);
    if (loader === 'json') {
      return { path: resolvedPath, esModule: false, topLevelAwait: false, format: 'json', source: codeStr, staticImports: '[]' };
    }
    if (typeof rawTranspileVirtual !== 'function') throw new Error('Virtual module transpiler unavailable');
    if (loader === 'text') {
      const textPayload = rawTranspileVirtual(`export default ${JSON.stringify(codeStr)};\n`, `${resolvedPath}.__bun_plugin__.mjs`, tsconfigOverride);
      if (textPayload === null) throw new Error(`cannot emit plugin text module ${resolvedPath}`);
      textPayload.path = resolvedPath;
      return textPayload;
    }
    const extMap = { js: '.js', jsx: '.jsx', ts: '.ts', tsx: '.tsx', mjs: '.mjs', cjs: '.cjs' };
    const wantExt = extMap[loader] || '.js';
    const syntheticPath = resolvedPath.endsWith(wantExt) ? resolvedPath : `${resolvedPath}.__bun_plugin__${wantExt}`;
    const payload = rawTranspileVirtual(codeStr, syntheticPath, tsconfigOverride);
    if (payload === null) throw new Error(`cannot emit plugin module ${resolvedPath}`);
    payload.path = resolvedPath;
    return payload;
  }
  function makePluginObjectRecord(exportsVal, logicalPath, cacheKey, suffix) {
    const mod = new Module(logicalPath, null);
    mod.filename = logicalPath;
    mod.loaded = true;
    applyMockExportsInPlace(mod.exports, exportsVal, true);
    Module._cache[cacheKey] = mod;
    return {
      payload: { path: logicalPath, esModule: true, topLevelAwait: false, format: 'commonjs', staticImports: '[]' },
      logicalPath: logicalPath,
      cacheKey: cacheKey,
      urlSuffix: suffix,
      dependencies: [],
      asynchronous: false,
      state: 'evaluated',
      module: mod,
    };
  }
  function runPluginOnResolveSync(specifier, parentPath, namespace) {
    const hooks = getBunPluginHooks();
    if (!hooks || hooks.onResolve.length === 0) return null;
    for (let i = 0; i < hooks.onResolve.length; i++) {
      const hook = hooks.onResolve[i];
      if (!pluginFilterMatches(hook, specifier, namespace)) continue;
      const res = hook.callback({ path: specifier, importer: parentPath || '', namespace });
      if (isThenable(res)) {
        throw moduleError('ERR_HOME_ASYNC_PLUGIN', `Async Bun.plugin onResolve hook cannot run in synchronous require() for '${specifier}'`);
      }
      if (res && typeof res === 'object' && typeof res.path === 'string') {
        return { path: res.path, namespace: res.namespace || namespace };
      }
    }
    return null;
  }
  async function runPluginOnResolveAsync(specifier, parentPath, namespace) {
    const hooks = getBunPluginHooks();
    if (!hooks || hooks.onResolve.length === 0) return null;
    for (let i = 0; i < hooks.onResolve.length; i++) {
      const hook = hooks.onResolve[i];
      if (!pluginFilterMatches(hook, specifier, namespace)) continue;
      const res = await hook.callback({ path: specifier, importer: parentPath || '', namespace });
      if (res && typeof res === 'object' && typeof res.path === 'string') {
        return { path: res.path, namespace: res.namespace || namespace };
      }
    }
    return null;
  }
  function runPluginOnLoadSync(resolvedPath, namespace) {
    const hooks = getBunPluginHooks();
    if (!hooks || hooks.onLoad.length === 0) return null;
    for (let i = 0; i < hooks.onLoad.length; i++) {
      const hook = hooks.onLoad[i];
      if (!pluginFilterMatches(hook, resolvedPath, namespace)) continue;
      const res = hook.callback({ path: resolvedPath, namespace });
      if (isThenable(res)) {
        throw moduleError('ERR_HOME_ASYNC_PLUGIN', `Async Bun.plugin onLoad hook cannot run in synchronous require() for '${resolvedPath}'`);
      }
      if (res && typeof res === 'object') return res;
    }
    return null;
  }
  async function runPluginOnLoadAsync(resolvedPath, namespace) {
    const hooks = getBunPluginHooks();
    if (!hooks || hooks.onLoad.length === 0) return null;
    for (let i = 0; i < hooks.onLoad.length; i++) {
      const hook = hooks.onLoad[i];
      if (!pluginFilterMatches(hook, resolvedPath, namespace)) continue;
      const res = await hook.callback({ path: resolvedPath, namespace });
      if (res && typeof res === 'object') return res;
    }
    return null;
  }
  function link(specifier, parentPath, importMode, urlSuffix, isMainEntry) {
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
    if (isCompatMode() && importMode && typeof specifier === 'string' && specifier.slice(0, 5).toLowerCase() === 'data:') {
      if (Object.prototype.hasOwnProperty.call(records, specifier)) return records[specifier];
      if (typeof rawTranspileVirtual !== 'function') throw new Error('Virtual module transpiler unavailable');
      const comma = specifier.indexOf(',');
      if (comma === -1) throw moduleError('ERR_INVALID_URL', `Invalid data URL: ${specifier}`);
      const meta = specifier.slice(5, comma);
      const rawBody = specifier.slice(comma + 1);
      const isBase64 = /;\s*base64\b/i.test(meta);
      let codeStr;
      if (isBase64) {
        const cleaned = rawBody.replace(/[\r\n\t ]/g, '');
        if (cleaned.length % 4 !== 0 || !/^[A-Za-z0-9+/]*={0,2}$/.test(cleaned)) {
          const b64Err = new Error('Base64DecodeError: Invalid base64 data URL');
          b64Err.name = 'Base64DecodeError';
          throw b64Err;
        }
        const BufCtor = globalThis.Buffer || (builtins.buffer && builtins.buffer.Buffer);
        try {
          codeStr = BufCtor ? BufCtor.from(cleaned, 'base64').toString('utf8') : globalThis.atob(cleaned);
        } catch {
          const b64Err = new Error('Base64DecodeError: Invalid base64 data URL');
          b64Err.name = 'Base64DecodeError';
          throw b64Err;
        }
      } else {
        try { codeStr = decodeURIComponent(rawBody); } catch { codeStr = rawBody; }
      }
      const isJsonData = /^application\/json\b/i.test(meta.trim());
      const vpath = `/__home_data_module_${Object.keys(records).length}.${isJsonData ? 'json' : 'mjs'}`;
      const payload = isJsonData
        ? { path: vpath, esModule: false, topLevelAwait: false, format: 'json', source: codeStr, staticImports: '[]' }
        : rawTranspileVirtual(codeStr, vpath);
      if (payload === null) throw new Error(`cannot emit data module ${specifier}`);
      const record = { payload: payload, logicalPath: vpath, cacheKey: specifier, urlSuffix: '', dependencies: [], asynchronous: !!(payload.esModule && payload.topLevelAwait), state: 'linked' };
      records[specifier] = record;
      linkedRecords = true;
      try {
        JSON.parse(payload.staticImports || '[]').forEach(function(request) {
          record.dependencies.push({ request: request, record: link(request, payload.path, true) });
        });
      } catch (error) {
        record.state = 'failed';
        record.error = error;
        throw error;
      }
      return record;
    }
    if (isBuiltin(specifier)) {
      const key = specifier.startsWith('node:') ? specifier.slice(5) : specifier;
      if (!builtinRecords[key]) builtinRecords[key] = { builtin: true, exports: builtins[specifier] };
      return builtinRecords[key];
    }
    if (isCompatMode() && typeof specifier === 'string' && specifier.startsWith('node:')) {
      throw moduleError('ERR_UNKNOWN_BUILTIN_MODULE', `No such built-in module: ${specifier}`);
    }
    let resolvedNamespace = 'file';
    let resolved = null;
    if (hasBunPluginHooks()) {
      const pluginResolved = runPluginOnResolveSync(specifier, parentPath || '', 'file');
      if (pluginResolved) {
        resolvedNamespace = pluginResolved.namespace || 'file';
        resolved = { path: pluginResolved.path };
      }
    }
    if (resolved === null) {
      resolved = resolveNative(specifier, parentPath || '', true, importMode);
    }
    if (resolved === null) {
      const kind = isCompatMode() && !isPathRequest(specifier) && specifier !== '.' && specifier !== '..' ? missingKind(specifier) : 'module';
      throw moduleError(importMode ? 'ERR_MODULE_NOT_FOUND' : 'MODULE_NOT_FOUND',
        `Cannot find ${kind} '${specifier}' from '${parentPath || ''}'`);
    }
    const suffix = urlSuffix || '';
    const preserveThis = isMainEntry ? isPreserveSymlinksMain() : isPreserveSymlinks();
    const logicalPath = (resolvedNamespace === 'file' && isCompatMode() && preserveThis && typeof specifier === 'string' && pathApi.isAbsolute(specifier) && statIsFile(specifier))
      ? specifier
      : resolved.path;
    const baseKey = resolvedNamespace === 'file' ? logicalPath : `${resolvedNamespace}:${logicalPath}`;
    const cacheKey = suffix ? `${baseKey}${suffix}` : baseKey;
    if (Object.prototype.hasOwnProperty.call(records, cacheKey)) {
      if (isCompatMode()) {
        const existing = records[cacheKey];
        if ((existing.state === 'evaluated' && !existing.mocked && !Object.prototype.hasOwnProperty.call(Module._cache, cacheKey)) || existing.state === 'failed') {
          delete records[cacheKey];
        }
      }
      if (Object.prototype.hasOwnProperty.call(records, cacheKey)) return records[cacheKey];
    }
    let payload = null;
    if (hasBunPluginHooks()) {
      const pluginLoaded = runPluginOnLoadSync(resolved.path, resolvedNamespace);
      if (pluginLoaded) {
        const built = buildPayloadFromPluginResult(pluginLoaded, resolved.path);
        if (built && built.__pluginObjectExports !== undefined) {
          const objRec = makePluginObjectRecord(built.__pluginObjectExports, logicalPath, cacheKey, suffix);
          records[cacheKey] = objRec;
          linkedRecords = true;
          return objRec;
        }
        payload = built;
      }
    }
    if (payload === null && resolvedNamespace === 'file') {
      payload = resolveNative(resolved.path, '');
    }
    if (payload === null) {
      if (isCompatMode() && /\.(?:js|cjs)$/i.test(resolved.path) && builtins['node:fs'] && typeof builtins['node:fs'].readFileSync === 'function') {
        const rawSrc = builtins['node:fs'].readFileSync(resolved.path, 'utf8');
        const cleaned = rawSrc.charCodeAt(0) === 0xFEFF ? rawSrc.slice(1) : rawSrc;
        payload = {
          path: resolved.path,
          format: 'cjs',
          esModule: false,
          topLevelAwait: false,
          source: cleaned.replace(/^#![^\n]*/, ''),
          originalSource: cleaned,
          sourceMap: '',
          staticImports: '[]',
          metaBinding: '__home_meta',
          moduleBinding: 'module',
          importBinding: '__home_unused_import',
          dynamicImportBinding: '__home_unused_dynamic_import',
          evalDepsBinding: '__home_unused_eval_deps',
        };
      } else {
        throw new Error(`cannot emit module ${resolved.path}`);
      }
    }
    const record = { payload: payload, logicalPath: logicalPath, cacheKey: cacheKey, urlSuffix: suffix, dependencies: [], asynchronous: !!(payload.esModule && payload.topLevelAwait), state: 'linked' };
    records[cacheKey] = record;
    linkedRecords = true;
    try {
      JSON.parse(payload.staticImports || '[]').forEach(function(request) {
        record.dependencies.push({ request: request, record: link(request, payload.path, true) });
      });
    }
    catch (error) {
      // Failed linkage must stay failed; a later import cannot evaluate an
      // incomplete graph and accidentally report success.
      record.state = 'failed';
      record.error = error;
      throw error;
    }
    return record;
  }
  function graph(specifier, parentPath, importMode, urlSuffix, isMainEntry) {
    const root = link(specifier, parentPath, importMode, urlSuffix, isMainEntry);
    let changed = linkedRecords;
    linkedRecords = false;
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
  const pendingAsyncLoads = new Map();
  async function linkAsync(specifier, parentPath, importMode, urlSuffix, isMainEntry) {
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
    if (isCompatMode() && importMode && typeof specifier === 'string' && specifier.slice(0, 5).toLowerCase() === 'data:') {
      return link(specifier, parentPath, importMode, urlSuffix, isMainEntry);
    }
    if (isBuiltin(specifier)) {
      const key = specifier.startsWith('node:') ? specifier.slice(5) : specifier;
      if (!builtinRecords[key]) builtinRecords[key] = { builtin: true, exports: builtins[specifier] };
      return builtinRecords[key];
    }
    if (isCompatMode() && typeof specifier === 'string' && specifier.startsWith('node:')) {
      throw moduleError('ERR_UNKNOWN_BUILTIN_MODULE', `No such built-in module: ${specifier}`);
    }
    let resolvedNamespace = 'file';
    let resolved = null;
    if (hasBunPluginHooks()) {
      const pluginResolved = await runPluginOnResolveAsync(specifier, parentPath || '', 'file');
      if (pluginResolved) {
        resolvedNamespace = pluginResolved.namespace || 'file';
        resolved = { path: pluginResolved.path };
      }
    }
    if (resolved === null) {
      resolved = resolveNative(specifier, parentPath || '', true, importMode);
    }
    if (resolved === null) {
      const kind = isCompatMode() && !isPathRequest(specifier) && specifier !== '.' && specifier !== '..' ? missingKind(specifier) : 'module';
      throw moduleError(importMode ? 'ERR_MODULE_NOT_FOUND' : 'MODULE_NOT_FOUND',
        `Cannot find ${kind} '${specifier}' from '${parentPath || ''}'`);
    }
    const suffix = urlSuffix || '';
    const preserveThis = isMainEntry ? isPreserveSymlinksMain() : isPreserveSymlinks();
    const logicalPath = (resolvedNamespace === 'file' && isCompatMode() && preserveThis && typeof specifier === 'string' && pathApi.isAbsolute(specifier) && statIsFile(specifier))
      ? specifier
      : resolved.path;
    const baseKey = resolvedNamespace === 'file' ? logicalPath : `${resolvedNamespace}:${logicalPath}`;
    const cacheKey = suffix ? `${baseKey}${suffix}` : baseKey;
    if (Object.prototype.hasOwnProperty.call(records, cacheKey)) {
      if (isCompatMode()) {
        const existing = records[cacheKey];
        if ((existing.state === 'evaluated' && !existing.mocked && !Object.prototype.hasOwnProperty.call(Module._cache, cacheKey)) || existing.state === 'failed') {
          delete records[cacheKey];
        }
      }
      if (Object.prototype.hasOwnProperty.call(records, cacheKey)) return records[cacheKey];
    }
    if (pendingAsyncLoads.has(cacheKey)) {
      return await pendingAsyncLoads.get(cacheKey);
    }
    const loadPromise = (async () => {
      let payload = null;
      if (hasBunPluginHooks()) {
        const pluginLoaded = await runPluginOnLoadAsync(resolved.path, resolvedNamespace);
        if (pluginLoaded) {
          const built = buildPayloadFromPluginResult(pluginLoaded, resolved.path);
          if (built && built.__pluginObjectExports !== undefined) {
            const objRec = makePluginObjectRecord(built.__pluginObjectExports, logicalPath, cacheKey, suffix);
            records[cacheKey] = objRec;
            linkedRecords = true;
            return objRec;
          }
          payload = built;
        }
      }
      if (payload === null && resolvedNamespace === 'file') {
        payload = resolveNative(resolved.path, '');
      }
      if (payload === null) {
        if (resolvedNamespace === 'file' && isCompatMode() && /\.(?:js|cjs)$/i.test(resolved.path) && builtins['node:fs'] && typeof builtins['node:fs'].readFileSync === 'function') {
          const rawSrc = builtins['node:fs'].readFileSync(resolved.path, 'utf8');
          const cleaned = rawSrc.charCodeAt(0) === 0xFEFF ? rawSrc.slice(1) : rawSrc;
          payload = {
            path: resolved.path,
            format: 'cjs',
            esModule: false,
            topLevelAwait: false,
            source: cleaned.replace(/^#![^\n]*/, ''),
            originalSource: cleaned,
            sourceMap: '',
            staticImports: '[]',
            metaBinding: '__home_meta',
            moduleBinding: 'module',
            importBinding: '__home_unused_import',
            dynamicImportBinding: '__home_unused_dynamic_import',
            evalDepsBinding: '__home_unused_eval_deps',
          };
        } else {
          throw new Error(`cannot emit module ${resolved.path}`);
        }
      }
      const record = { payload: payload, logicalPath: logicalPath, cacheKey: cacheKey, urlSuffix: suffix, dependencies: [], asynchronous: !!(payload.esModule && payload.topLevelAwait), state: 'linked' };
      records[cacheKey] = record;
      linkedRecords = true;
      return record;
    })();
    pendingAsyncLoads.set(cacheKey, loadPromise);
    let record;
    try {
      record = await loadPromise;
    } finally {
      pendingAsyncLoads.delete(cacheKey);
    }
    if (record.state === 'evaluated') return record;
    try {
      const staticRequests = JSON.parse(record.payload.staticImports || '[]');
      for (let i = 0; i < staticRequests.length; i++) {
        const request = staticRequests[i];
        record.dependencies.push({ request: request, record: await linkAsync(request, record.payload.path, true) });
      }
    } catch (error) {
      record.state = 'failed';
      record.error = error;
      throw error;
    }
    return record;
  }
  async function graphAsync(specifier, parentPath, importMode, urlSuffix, isMainEntry) {
    const root = await linkAsync(specifier, parentPath, importMode, urlSuffix, isMainEntry);
    let changed = linkedRecords;
    linkedRecords = false;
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
  let instantiatingGraph = false;
  function prepare(record, asMain, parent) {
    const payload = record.payload;
    const modPath = record.logicalPath || payload.path;
    const module = new Module(modPath, parent);
    module.filename = modPath;
    if (asMain) module.id = '.';
    if (payload.esModule) Object.defineProperty(module.exports, '__esModule', { value: true });
    record.module = module;
    Module._cache[record.cacheKey || modPath] = module;
    if (asMain) mainModule = module;
    const slash = lastSeparator(modPath);
    const directory = slash < 0 ? '.' : modPath.slice(0, slash);
    const localRequire = makeRequire(module);
    const metadata = Object.create(null);
    metadata.url = fileURL(modPath) + (record.urlSuffix || '');
    metadata.path = modPath;
    metadata.dir = directory;
    metadata.file = modPath.slice(slash + 1);
    metadata.dirname = directory;
    metadata.filename = modPath;
    metadata.env = process.env;
    metadata.main = !!asMain;
    metadata.require = localRequire;
    metadata.resolve = function resolve(specifier, parent) {
      let request = moduleId(specifier);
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
      } else if (isPathRequest(request) && (request.includes('?') || request.includes('#'))) {
        const qIdx = request.indexOf('?');
        const hIdx = request.indexOf('#');
        const cut = qIdx === -1 ? hIdx : (hIdx === -1 ? qIdx : Math.min(qIdx, hIdx));
        urlSuffix = request.slice(cut);
        request = request.slice(0, cut);
      }
      const resolved = resolveNative(request, basePath, true, true);
      if (resolved === null) {
        throw moduleError('ERR_MODULE_NOT_FOUND', `Cannot find module '${specifier}' from '${basePath}'`);
      }
      return fileURL(resolved.path) + urlSuffix;
    };
    metadata.resolveSync = function resolveSync(specifier, parent) {
      let request = moduleId(specifier);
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
      if (request.slice(0, 5).toLowerCase() === 'file:') {
        const urlApi = builtins['node:url'];
        if (urlApi && typeof urlApi.URL === 'function' && typeof urlApi.fileURLToPath === 'function') {
          const parsed = new urlApi.URL(request);
          parsed.search = '';
          parsed.hash = '';
          request = urlApi.fileURLToPath(parsed.href);
        } else {
          request = decodeURIComponent(request.slice(7));
        }
      } else if (isPathRequest(request) && (request.includes('?') || request.includes('#'))) {
        const qIdx = request.indexOf('?');
        const hIdx = request.indexOf('#');
        const cut = qIdx === -1 ? hIdx : (hIdx === -1 ? qIdx : Math.min(qIdx, hIdx));
        request = request.slice(0, cut);
      }
      const resolved = resolveNative(request, basePath, true, true);
      if (resolved === null) {
        throw moduleError('ERR_MODULE_NOT_FOUND', `cannot resolve module ${specifier} from ${basePath}`);
      }
      return resolved.path;
    };
    function staticImport(request) {
      const edge = record.dependencies.find(function(candidate) {
        return candidate.request === request;
      });
      if (!edge) throw moduleError('ERR_HOME_MODULE_LINK', `Unlinked static import ${request}`);
      const dependency = edge.record;
      if (dependency.builtin) {
        return isCompatMode() ? builtinEsmNamespaceFor(dependency) : dependency.exports;
      }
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
    function dynamicImport(specifier, options) {
      let request;
      let urlSuffix = '';
      const callerAncestry = _evalAncestry ? _evalAncestry.getStore() : null;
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
            const keys = Object.keys(attr);
            for (let i = 0; i < keys.length; i++) {
              if (keys[i] !== 'type' || attr.type !== 'json') {
                throw moduleError('ERR_HOME_UNSUPPORTED_IMPORT', 'Dynamic import attributes are not implemented');
              }
            }
          } else if (Object.keys(options).length > 0) {
            throw moduleError('ERR_HOME_UNSUPPORTED_IMPORT', 'Dynamic import attributes are not implemented');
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
        else if (isPathRequest(request) && (request.includes('?') || request.includes('#'))) {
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
        return hasBunPluginHooks()
          ? graphAsync(request, payload.path, true, urlSuffix)
          : graph(request, payload.path, true, urlSuffix);
      }).then(function(root) {
        if (!compatMode && !root.builtin && root.payload.format === 'json') throw moduleError('ERR_HOME_UNSUPPORTED_IMPORT', 'Dynamic JSON imports require attribute support');
        return evaluateAsync(root, false, [], callerAncestry);
      }).then(namespaceFor);
    }
    record.execute = function(evalDepsFn) {
      if (payload.format === 'json') {
        module.exports = JSON.parse(payload.source);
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
      const modApi = builtins.module || builtins['node:module'];
      const hasCustomWrap = !payload.esModule && !record.asynchronous && modApi && modApi.wrapper && (
        modApi.wrapper[0] !== modApi._defaultWrapper0 ||
        modApi.wrapper[1] !== modApi._defaultWrapper1 ||
        (typeof modApi.wrap === 'function' && modApi.wrap !== modApi._defaultWrap)
      );
      const factorySource = hasCustomWrap
        ? `(function(${payload.metaBinding}, module, ${payload.importBinding || '__home_unused_import'}, ${payload.dynamicImportBinding || '__home_unused_dynamic_import'}, ${payload.evalDepsBinding || '__home_unused_eval_deps'}) { var __home_mod_fn = ${typeof modApi.wrap === 'function' ? modApi.wrap('\n' + source) : (String(modApi.wrapper[0]) + '\n' + source + String(modApi.wrapper[1]))}\nreturn __home_mod_fn; })\n//# sourceURL=${metadata.url}?home-emitted`
        : `(function(${payload.metaBinding}, module, ${payload.importBinding || '__home_unused_import'}, ${payload.dynamicImportBinding || '__home_unused_dynamic_import'}, ${payload.evalDepsBinding || '__home_unused_eval_deps'}) { return ${!payload.esModule && record.asynchronous ? 'async ' : ''}function(exports, require, ${payload.moduleBinding || 'module'}, __filename, __dirname) {\n${strict}${source}\n}; })\n//# sourceURL=${metadata.url}?home-emitted`;
      if (typeof registerSourceMap === 'function') {
        const lineOffset = payload.esModule ? 3 : 1;
        registerSourceMap(
          `${metadata.url}?home-emitted`,
          payload.path,
          metadata.url,
          lineOffset,
          payload.sourceMap || '',
          payload.originalSource || '',
        );
      }
      // Zig-js retains the directive without a new evaluation boundary, so
      // its enclosing evaluation budget remains shared across module loads.
      const factory = rawEvaluate ? rawEvaluate(factorySource, `${metadata.url}?home-emitted`) : (0, eval)(factorySource);
      const wrapper = factory(metadata, module, staticImport, dynamicImport, evalDepsFn || function() {});
      const result = wrapper.call(payload.esModule ? undefined : module.exports, module.exports, localRequire, module, modPath, directory);
      // A module that ran to its end never runs again, so its cached record need
      // not keep the text. One that threw, or still awaits, may be retried.
      if (!payload.topLevelAwait && !record.asynchronous) {
        record.hoistHook = hasHoistHook(record);
        payload.source = '';
        payload.sourceMap = '';
      }
      return result;
    };
  }
  function hasHoistHook(record) {
    if (record && record.hoistHook !== undefined) return record.hoistHook;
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
  function executeAsyncModule(module) {
    try {
      module.executingBody = true;
      let result;
      const evalAncestry = getEvalAncestry();
      if (evalAncestry) {
        const prev = evalAncestry.getStore();
        const next = new Set(prev ? Array.from(prev) : []);
        next.add(module);
        result = evalAncestry.run(next, function() {
          return module.execute();
        });
      } else {
        result = module.execute();
      }
      Promise.resolve(result).then(function() {
        module.executingBody = false;
        asyncModuleExecutionFulfilled(module);
      }, function(error) {
        module.executingBody = false;
        asyncModuleExecutionRejected(module, error);
      });
    } catch (error) {
      module.executingBody = false;
      asyncModuleExecutionRejected(module, error);
    }
  }
  function innerModuleEvaluation(module, stack, index, asMain, causalAncestry) {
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
      index = innerModuleEvaluation(dep, stack, index, false, causalAncestry);
      if (dep.state === 'evaluating') {
        module.dfsAncestorIndex = Math.min(module.dfsAncestorIndex, dep.dfsAncestorIndex);
        if (dep.asyncEvaluation > 0 && dep.asyncParentModules.indexOf(module) === -1) {
          dep.asyncParentModules.push(module);
          module.pendingAsyncDependencies += 1;
        }
      } else {
        const depRoot = dep.cycleRoot || dep;
        if (depRoot.state === 'failed') throw depRoot.error;
        const isCausalAncestor = Boolean(
          causalAncestry && (
            (dep.executingBody && causalAncestry.has(dep)) ||
            (depRoot.executingBody && causalAncestry.has(depRoot))
          )
        );
        if (!isCausalAncestor && depRoot.state === 'evaluating-async' && depRoot.asyncParentModules.indexOf(module) === -1) {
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
  function evaluateAsyncGraph(root, asMain, causalAncestry) {
    if (root.builtin || !root.asynchronous) return Promise.resolve(evaluateSync(root, asMain));
    if (root.state === 'failed') return Promise.reject(root.error);
    if (root.state === 'evaluated') return Promise.resolve(root);
    if (root.state === 'evaluating-async') {
      if (root.executingBody && causalAncestry && causalAncestry.has(root)) return Promise.resolve(root);
      const target = root.cycleRoot || root;
      if (target.executingBody && causalAncestry && causalAncestry.has(target)) return Promise.resolve(root);
      if (target.topLevelCapability) return target.topLevelCapability.promise;
      target.topLevelCapability = createCapability();
      return target.topLevelCapability.promise;
    }
    const capability = createCapability();
    root.topLevelCapability = capability;
    const stack = [];
    try {
      innerModuleEvaluation(root, stack, 0, asMain, causalAncestry);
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
        const evalAncestry = getEvalAncestry();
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
    const exports = record.builtin ? record.exports : record.module.exports;
    const esm = !record.builtin && record.payload.esModule;
    const namespace = Object.create(null);
    const names = (exports !== null && (typeof exports === 'object' || typeof exports === 'function') ? Object.keys(exports) : []).filter(function(name) {
      return esm ? name !== '__esModule' : name !== 'default';
    });
    if (!esm) names.push('default');
    names.sort().forEach(function(name) {
      if (!esm && name === 'default') Object.defineProperty(namespace, name, { enumerable: true, value: exports });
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
  function unwrapCjsModuleExports(record, exports) {
    if (record && !record.builtin && record.payload && record.payload.esModule &&
        exports !== null && (typeof exports === 'object' || typeof exports === 'function') &&
        Object.prototype.hasOwnProperty.call(exports, 'module.exports')) {
      return exports['module.exports'];
    }
    return exports;
  }
  function load(specifier, parent, asMain) {
    if (Object.prototype.hasOwnProperty.call(mockedRecords, specifier)) {
      return mockedRecords[specifier].module.exports;
    }
    // Resolve through the live hook before inspecting the actual shared cache.
    // A cached module's exports may be replaced without executing its source.
    const filename = Module._resolveFilename(specifier, parent, asMain);
    if (typeof filename !== 'string') throw new TypeError('Module resolution must return a filename string');
    if (isBuiltin(filename)) {
      if ((filename === '_stream_wrap' || filename === 'node:_stream_wrap') && !globalThis.__home_warned_stream_wrap) {
        globalThis.__home_warned_stream_wrap = true;
        if (globalThis.process && typeof globalThis.process.emitWarning === 'function') {
          globalThis.process.emitWarning('The _stream_wrap module is deprecated.', 'DeprecationWarning', 'DEP0125');
        }
      }
      if ((filename === 'zlib' || filename === 'node:zlib') && builtins.zlib && builtins.zlib._capturedMaxLength === undefined && builtins.buffer && typeof builtins.buffer.kMaxLength === 'number') {
        builtins.zlib._capturedMaxLength = builtins.buffer.kMaxLength;
      }
      if (!filename.startsWith('node:')) {
        const cachedBuiltin = Module._cache[filename];
        if (cachedBuiltin && Object.prototype.hasOwnProperty.call(cachedBuiltin, 'exports')) {
          return cachedBuiltin.exports;
        }
      }
      return builtins[filename];
    }
    const known = records[filename];
    if (known && known.asynchronous) throw moduleError('ERR_REQUIRE_ASYNC_MODULE', `require() cannot evaluate an async module graph: ${filename}`);
    if (known && known.state === 'failed' && known.payload.esModule) throw known.error;
    const cached = Module._cache[filename];
    if (cached) {
      attachChild(parent, cached);
      return unwrapCjsModuleExports(known, cached.exports);
    }
    // CommonJS cache eviction means the next load reads and compiles the
    // current file, including a retry after a throwing or rewritten module.
    // ESM linkage/error identity remains owned by its separate module record.
    if (known && !known.payload.esModule) delete records[filename];
    if (isCompatMode() && Module._extensions) {
      const regExt = findLongestRegisteredExtension(filename);
      const handler = Module._extensions[regExt];
      const isMatchingDefault = Boolean(handler && regExt !== '.node' && (
        handler.__homeDefaultExt === regExt ||
        (handler.__homeDefaultExt === '.ts' && (regExt === '.ts' || regExt === '.cts' || regExt === '.mjs' || regExt === '.mts'))
      ));
      if (typeof handler === 'function' && !isMatchingDefault) {
        const mod = new Module(filename, parent);
        mod.filename = filename;
        mod.paths = Module._nodeModulePaths(pathApi.dirname(filename));
        Module._cache[filename] = mod;
        attachChild(parent, mod);
        let threw = true;
        try {
          handler(mod, filename);
          mod.loaded = true;
          threw = false;
        } finally {
          if (threw) delete Module._cache[filename];
        }
        return mod.exports;
      }
    }
    const record = evaluateSync(graph(filename, parentPath(parent), false, '', asMain), asMain, parent);
    return record.builtin ? record.exports : unwrapCjsModuleExports(record, record.module.exports);
  }
  Home.startModule = function(specifier) {
    let state = 'pending';
    let failure;
    let settledPromise = null;
    if (hasBunPluginHooks()) {
      settledPromise = graphAsync(String(specifier), '', true, '', true).then(function(root) {
        if (!root.asynchronous) {
          evaluateSync(root, true);
          return;
        }
        return evaluateAsync(root, true, [], null);
      }).then(function() {
        state = 'fulfilled';
      }, function(error) {
        state = 'rejected';
        failure = error;
      });
    } else {
      const root = graph(String(specifier), '', true, '', true);
      if (!root.asynchronous) {
        try {
          evaluateSync(root, true);
          state = 'fulfilled';
        } catch (error) {
          state = 'rejected';
          failure = error;
        }
        settledPromise = Promise.resolve();
      }
      else {
        settledPromise = evaluateAsync(root, true, [], null).then(function() {
          state = 'fulfilled';
        }, function(error) {
          state = 'rejected';
          failure = error;
        });
      }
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
  Home.resolveModule = function(specifier, parentPath) {
    specifier = String(specifier);
    if (isBuiltin(specifier)) return specifier;
    let resolved = null;
    try {
      resolved = resolveNative(String(specifier), String(parentPath || ''), true, true);
    } catch {}
    if (resolved === null) {
      resolved = resolveNative(String(specifier), String(parentPath || ''), true, false);
    }
    if (resolved === null) throw moduleError('ERR_MODULE_NOT_FOUND', `Cannot find module '${specifier}'`);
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
      parent = isDir || lastSeparator(r) === r.length - 1 ? pathApi.join(r, '__home_resolve__.js') : r;
    } else if (typeof process !== 'undefined' && typeof process.cwd === 'function') {
      parent = pathApi.join(process.cwd(), '__home_resolve__.js');
    }
    let resolved = null;
    try { resolved = resolveNative(specifier, parent, true, true); } catch (e) {
      try { resolved = resolveNative(specifier, parent, true, false); } catch { throw e; }
    }
    if (resolved === null) {
      resolved = resolveNative(specifier, parent, true, false);
    }
    if (resolved === null) {
      throw moduleError('ERR_MODULE_NOT_FOUND', `Cannot find module '${specifier}' from '${root || ''}'`);
    }
    return resolved.path;
  };
  Home.evalModule = function(source, virtualPath) {
    if (typeof rawTranspileVirtual !== 'function') throw new Error('Virtual module transpiler unavailable');
    const vpath = String(virtualPath || pathApi.join(process.cwd(), '[eval].ts'));
    const payload = rawTranspileVirtual(String(source), vpath);
    if (payload === null) throw new Error(`cannot emit eval module ${vpath}`);
    const record = { payload: payload, dependencies: [], asynchronous: !!(payload.esModule && payload.topLevelAwait), state: 'linked' };
    records[vpath] = record;
    linkedRecords = true;
    try {
      JSON.parse(payload.staticImports || '[]').forEach(function(request) {
        record.dependencies.push({ request: request, record: link(request, payload.path, true) });
      });
    } catch (error) {
      record.state = 'failed';
      record.error = error;
      throw error;
    }
    let changed = true;
    while (changed) {
      changed = false;
      Object.keys(records).forEach(function(path) {
        const rec = records[path];
        if (!rec.asynchronous && rec.dependencies.some(function(edge) { return edge.record.asynchronous; })) {
          rec.asynchronous = true;
          changed = true;
        }
      });
    }
    let state = 'pending';
    let failure;
    if (!record.asynchronous) {
      evaluateSync(record, true);
      state = 'fulfilled';
    } else {
      evaluateAsync(record, true, []).then(function() {
        state = 'fulfilled';
      }, function(error) {
        state = 'rejected';
        failure = error;
      });
    }
    return function() {
      if (state === 'rejected') throw failure;
      if (state !== 'fulfilled') throw moduleError('ERR_HOME_UNSETTLED_MODULE', `Module evaluation is still pending: ${vpath}`);
    };
  };
  Home.createRequire = function(parentPath) {
    if (typeof parentPath !== 'string' || !pathApi.isAbsolute(parentPath) || parentPath.indexOf('\0') !== -1) throw new TypeError('Home require referrer must be an absolute filename');
    if (lastSeparator(parentPath) === parentPath.length - 1) parentPath += '__home_require__.js';
    const module = new Module(parentPath);
    module.filename = parentPath;
    return makeRequire(module);
  };
  function applyMockExportsInPlace(target, replacement, isEsmTarget) {
    const src = (replacement !== null && (typeof replacement === 'object' || typeof replacement === 'function'))
      ? replacement
      : { default: replacement };
    if (isEsmTarget) {
      const tKeys = Object.keys(target);
      for (let i = 0; i < tKeys.length; i++) {
        const k = tKeys[i];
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
    const tKeys = Object.keys(target);
    for (let i = 0; i < tKeys.length; i++) {
      const k = tKeys[i];
      if (!Object.prototype.hasOwnProperty.call(origDescs, k)) {
        try { delete target[k]; } catch {}
      }
    }
    const oKeys = Object.keys(origDescs);
    for (let i = 0; i < oKeys.length; i++) {
      const k = oKeys[i];
      try { Object.defineProperty(target, k, origDescs[k]); } catch {}
    }
  }

  Home.mockModule = function(specifier, parentPath, factory) {
    specifier = String(specifier);
    if (typeof factory !== 'function') throw new TypeError('mock.module() requires a factory function');
    const disposeSym = typeof Symbol === 'function' && Symbol.dispose ? Symbol.dispose : Symbol.for('nodejs.dispose');
    if (specifier.startsWith('file://')) {
      try {
        const urlApi = builtins['node:url'];
        if (urlApi && typeof urlApi.fileURLToPath === 'function') {
          specifier = urlApi.fileURLToPath(specifier);
        } else {
          specifier = decodeURIComponent(specifier.slice('file://'.length));
        }
      } catch {}
    }

    if (isBuiltin(specifier)) {
      const bare = specifier.startsWith('node:') ? specifier.slice(5) : specifier;
      const prefixed = specifier.startsWith('node:') ? specifier : ('node:' + specifier);
      const target = builtins[specifier];
      const altTarget = builtins[bare] !== target ? builtins[bare] : (builtins[prefixed] !== target ? builtins[prefixed] : null);
      const origDescs = Object.getOwnPropertyDescriptors(target);
      const altOrigDescs = altTarget ? Object.getOwnPropertyDescriptors(altTarget) : null;
      const syncLiveBuiltin = () => {
        if (typeof globalThis.__home_sync_builtin_esm_exports === 'function') {
          globalThis.__home_sync_builtin_esm_exports();
        }
        if (builtinRecords[bare]) delete builtinRecords[bare].namespace;
        if (builtinRecords[prefixed]) delete builtinRecords[prefixed].namespace;
      };
      const applyVal = (val) => {
        applyMockExportsInPlace(target, val, false);
        if (altTarget) applyMockExportsInPlace(altTarget, val, false);
        syncLiveBuiltin();
      };
      const clear = () => {
        restoreMockDescriptors(target, origDescs);
        if (altTarget && altOrigDescs) restoreMockDescriptors(altTarget, altOrigDescs);
        syncLiveBuiltin();
      };
      const handle = { clear, [disposeSym]: clear };
      const out = factory();
      if (out !== null && (typeof out === 'object' || typeof out === 'function') && typeof out.then === 'function') {
        return Promise.resolve(out).then((resolvedVal) => { applyVal(resolvedVal); return handle; });
      }
      applyVal(out);
      return handle;
    }

    let resolved = null;
    try {
      resolved = resolveNative(specifier, String(parentPath || ''), true, true);
    } catch {}
    if (!resolved) {
      try {
        resolved = resolveNative(specifier, String(parentPath || ''), true, false);
      } catch {}
    }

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
  Home._loadMain = function(specifier) {
    return load(specifier, null, true);
  };
  Home.runModule = function(specifier) {
    const modApi = builtins.module || builtins['node:module'];
    if (modApi) {
      const rmDesc = Object.getOwnPropertyDescriptor(modApi, 'runMain');
      if (rmDesc && typeof rmDesc.value === 'function') {
        const defDesc = Object.getOwnPropertyDescriptor(modApi, '_defaultRunMain');
        const isDefault = defDesc && !defDesc.get && rmDesc.value === defDesc.value;
        if (!isDefault) return rmDesc.value.call(modApi, specifier);
      }
    }
    return load(specifier, null, true);
  };
  globalThis.__home_dynamic_import = function homeDynamicImport(specifier, referrerPath, options) {
    let request;
    let urlSuffix = '';
    const compatMode = isCompatMode();
    try {
      request = `${specifier}`;
      if (options !== undefined && options !== null && typeof options === 'object') {
        const attr = options.with !== undefined ? options.with : options.assert;
        if (attr !== undefined && (attr === null || typeof attr !== 'object')) {
          throw moduleError('ERR_HOME_UNSUPPORTED_IMPORT', 'Dynamic import attributes are not implemented');
        }
      }
      if (request.slice(0, 5).toLowerCase() === 'file:') {
        if (request.includes('?') || request.includes('#')) {
          const parsedUrl = new builtins['node:url'].URL(request);
          urlSuffix = `${parsedUrl.search || ''}${parsedUrl.hash || ''}`;
          parsedUrl.search = '';
          parsedUrl.hash = '';
          request = builtins['node:url'].fileURLToPath(parsedUrl.href);
        } else {
          request = builtins['node:url'].fileURLToPath(request);
        }
      } else if (isPathRequest(request) && (request.includes('?') || request.includes('#'))) {
        const qIdx = request.indexOf('?');
        const hIdx = request.indexOf('#');
        const cut = qIdx === -1 ? hIdx : (hIdx === -1 ? qIdx : Math.min(qIdx, hIdx));
        urlSuffix = request.slice(cut);
        request = request.slice(0, cut);
      }
    } catch (error) {
      return Promise.reject(error);
    }
    const basePath = (typeof referrerPath === 'string' && referrerPath.startsWith('/'))
      ? referrerPath
      : ((globalThis.process && typeof globalThis.process.cwd === 'function' ? globalThis.process.cwd() : '') + '/__home_vm_eval__.mjs');
    return Promise.resolve().then(function() {
      return hasBunPluginHooks()
        ? graphAsync(request, basePath, true, urlSuffix)
        : graph(request, basePath, true, urlSuffix);
    }).then(function(root) {
      if (!compatMode && !root.builtin && root.payload.format === 'json') throw moduleError('ERR_HOME_UNSUPPORTED_IMPORT', 'Dynamic JSON imports require attribute support');
      return evaluateAsync(root, false, [], null);
    }).then(namespaceFor);
  };
  if (typeof setImportHandler === 'function') {
    const importModule = globalThis.__home_dynamic_import;
    setImportHandler(function(specifier, referrer, type) {
      return importModule(specifier, referrer, type === undefined ? undefined : { with: { type } });
    });
  }
  globalThis.require = Home.require;
})();
