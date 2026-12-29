// Lazy-loaded node:inspector, node:inspector/promises, node:repl, and node:trace_events.
globalThis.__home_tool_init_inspector_repl = function(deps) {
  'use strict';
  const { builtins, EventEmitter, nodeErr } = deps;
  // Native zig-js node:inspector & node:inspector/promises (#428, #888)
  {
    const inspConnect = globalThis.__home_tool_inspector_connect;
    const inspDispatch = globalThis.__home_tool_inspector_dispatch;
    const inspDisconnect = globalThis.__home_tool_inspector_disconnect;
    const inspCpuStart = globalThis.__home_tool_inspector_cpu_start;
    const inspCpuStop = globalThis.__home_tool_inspector_cpu_stop;
    const nativeVmGc = globalThis.__home_tool_vm_gc;

    let openUrl = undefined;
    const consoleBuffer = [];
    const consoleSessions = new Set();
    const consoleCounters = new Map();
    const consoleTimers = new Map();

    function formatConsoleEntry(level, args) {
      const text = args.map((a) => (typeof a === 'string' ? a : String(a))).join(' ');
      return {
        method: 'Console.messageAdded',
        params: {
          message: {
            source: 'console-api',
            level,
            text,
            timestamp: Date.now() / 1000,
          },
        },
      };
    }

    function pushConsoleMessage(level, args) {
      const notif = formatConsoleEntry(level, args);
      consoleBuffer.push(notif);
      if (consoleBuffer.length > 1000) consoleBuffer.shift();
      for (const s of consoleSessions) {
        if (s._consoleEnabled) {
          s.emit('inspectorNotification', notif);
          s.emit(notif.method, notif);
        }
      }
    }

    const inspectorConsole = (globalThis.console && typeof globalThis.console === 'object')
      ? globalThis.console
      : {
          log(...args) { pushConsoleMessage('log', args); },
          info(...args) { pushConsoleMessage('info', args); },
          warn(...args) { pushConsoleMessage('warning', args); },
          error(...args) { pushConsoleMessage('error', args); },
          debug(...args) { pushConsoleMessage('debug', args); },
          count(label = 'default') {
            const k = String(label);
            const n = (consoleCounters.get(k) || 0) + 1;
            consoleCounters.set(k, n);
            pushConsoleMessage('log', [`${k}: ${n}`]);
          },
          countReset(label = 'default') {
            const k = String(label);
            consoleCounters.delete(k);
          },
          time(label = 'default') {
            const k = String(label);
            consoleTimers.set(k, Date.now());
          },
          timeLog(label = 'default', ...rest) {
            const k = String(label);
            const start = consoleTimers.get(k);
            const elapsed = start !== undefined ? (Date.now() - start) : 0;
            pushConsoleMessage('log', [`${k}: ${elapsed}ms`, ...rest]);
          },
          timeEnd(label = 'default') {
            const k = String(label);
            const start = consoleTimers.get(k);
            const elapsed = start !== undefined ? (Date.now() - start) : 0;
            consoleTimers.delete(k);
            pushConsoleMessage('log', [`${k}: ${elapsed}ms`]);
          },
          clear() {
            consoleBuffer.length = 0;
            consoleCounters.clear();
            consoleTimers.clear();
          },
        };

    class BaseSession extends EventEmitter {
      constructor() {
        super();
        this._sessionId = 0;
        this._nextMsgId = 1;
        this._connected = false;
        this._profilerEnabled = false;
        this._profilerStarted = false;
        this._profilerIntervalUs = 1000;
        this._consoleEnabled = false;
      }
      connect() {
        if (this._connected) throw nodeErr('ERR_INSPECTOR_ALREADY_CONNECTED', 'The inspector session is already connected');
        if (typeof inspConnect === 'function') {
          const sid = inspConnect();
          if (sid < 0) throw new Error('Failed to create native zig-js inspector session');
          this._sessionId = sid;
        }
        this._connected = true;
      }
      connectToMainThread() {
        this.connect();
      }
      disconnect() {
        if (!this._connected) return;
        this._connected = false;
        if (this._profilerStarted) {
          this._profilerStarted = false;
          if (typeof inspCpuStop === 'function') {
            try { inspCpuStop(); } catch {}
          }
        }
        this._profilerEnabled = false;
        this._consoleEnabled = false;
        consoleSessions.delete(this);
        if (this._sessionId > 0 && typeof inspDisconnect === 'function') {
          inspDisconnect(this._sessionId);
          this._sessionId = 0;
        }
      }
      _dispatchSync(method, params) {
        if (!this._connected) {
          throw nodeErr('ERR_INSPECTOR_NOT_CONNECTED', 'Session is not connected');
        }
        if (typeof method !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "method" argument must be of type string.', TypeError);
        }
        // Native zig-js CPU Profiler domain (ZJSContextStartCPUProfile / StopCPUProfile)
        if (method === 'Profiler.enable') {
          this._profilerEnabled = true;
          return { err: null, result: {} };
        }
        if (method === 'Profiler.disable') {
          if (this._profilerStarted) {
            this._profilerStarted = false;
            if (typeof inspCpuStop === 'function') {
              try { inspCpuStop(); } catch {}
            }
          }
          this._profilerEnabled = false;
          return { err: null, result: {} };
        }
        if (method === 'Profiler.setSamplingInterval') {
          if (this._profilerStarted) {
            return { err: new Error('Cannot change sampling interval while profiler is running'), result: undefined };
          }
          const interval = params && typeof params.interval === 'number' ? params.interval : NaN;
          if (!Number.isFinite(interval) || interval <= 0) {
            return { err: new Error('Sampling interval must be a positive number'), result: undefined };
          }
          this._profilerIntervalUs = Math.max(10, Math.floor(interval));
          return { err: null, result: {} };
        }
        if (method === 'Profiler.start') {
          if (!this._profilerEnabled) {
            return { err: new Error('Profiler is not enabled'), result: undefined };
          }
          if (this._profilerStarted) {
            return { err: null, result: {} };
          }
          this._profilerStarted = true;
          if (typeof inspCpuStart === 'function') inspCpuStart(this._profilerIntervalUs);
          return { err: null, result: {} };
        }
        if (method === 'Profiler.stop') {
          if (!this._profilerStarted) {
            return { err: new Error('Profiler is not started'), result: undefined };
          }
          this._profilerStarted = false;
          const raw = typeof inspCpuStop === 'function' ? inspCpuStop() : null;
          let profile = { nodes: [{ id: 1, callFrame: { functionName: '(root)', scriptId: '0', url: '', lineNumber: -1, columnNumber: -1 }, hitCount: 0 }], startTime: 0, endTime: 0, samples: [], timeDeltas: [] };
          if (typeof raw === 'string' && raw.length > 0) {
            try {
              const parsed = JSON.parse(raw);
              if (parsed && typeof parsed === 'object' && Array.isArray(parsed.nodes) && parsed.nodes.length > 0) {
                profile = parsed;
              }
            } catch {}
          }
          if (!Array.isArray(profile.nodes) || profile.nodes.length === 0) {
            profile.nodes = [{ id: 1, callFrame: { functionName: '(root)', scriptId: '0', url: '', lineNumber: -1, columnNumber: -1 }, hitCount: 0 }];
          } else {
            const r0 = profile.nodes[0];
            if (!r0 || r0.id !== 1 || !r0.callFrame || r0.callFrame.functionName !== '(root)') {
              profile.nodes[0] = {
                id: 1,
                callFrame: { functionName: '(root)', scriptId: '0', url: '', lineNumber: -1, columnNumber: -1 },
                hitCount: (r0 && typeof r0.hitCount === 'number') ? r0.hitCount : 0,
              };
            }
          }
          if (!Array.isArray(profile.samples)) profile.samples = [];
          if (!Array.isArray(profile.timeDeltas)) profile.timeDeltas = [];
          const validIds = new Set(profile.nodes.map((n) => n && n.id));
          const minLen = Math.min(profile.samples.length, profile.timeDeltas.length);
          profile.samples = profile.samples.slice(0, minLen).map((s) => (validIds.has(s) ? s : 1));
          profile.timeDeltas = profile.timeDeltas.slice(0, minLen);
          if (typeof profile.startTime !== 'number') profile.startTime = 0;
          if (typeof profile.endTime !== 'number') profile.endTime = profile.startTime;
          return { err: null, result: { profile } };
        }
        if (
          method === 'Profiler.getBestEffortCoverage' ||
          method === 'Profiler.startPreciseCoverage' ||
          method === 'Profiler.stopPreciseCoverage' ||
          method === 'Profiler.takePreciseCoverage' ||
          method === 'Runtime.evaluate'
        ) {
          return { err: new Error(`Method '${method}' is not supported`), result: undefined };
        }
        if (method === 'HeapProfiler.enable' || method === 'HeapProfiler.disable') {
          return { err: null, result: {} };
        }
        if (method === 'HeapProfiler.collectGarbage') {
          if (typeof nativeVmGc === 'function') nativeVmGc();
          return { err: null, result: {} };
        }
        if (method === 'Console.enable') {
          this._consoleEnabled = true;
          consoleSessions.add(this);
          for (let i = 0; i < consoleBuffer.length; i++) {
            const notif = consoleBuffer[i];
            this.emit('inspectorNotification', notif);
            this.emit(notif.method, notif);
          }
          return { err: null, result: {} };
        }
        if (method === 'Console.disable') {
          this._consoleEnabled = false;
          consoleSessions.delete(this);
          return { err: null, result: {} };
        }
        if (method === 'Console.clearMessages') {
          consoleBuffer.length = 0;
          return { err: null, result: {} };
        }

        const msgId = this._nextMsgId++;
        const payload = JSON.stringify(params !== undefined ? { id: msgId, method, params } : { id: msgId, method });
        if (this._sessionId > 0 && typeof inspDispatch === 'function') {
          const rawMessages = inspDispatch(this._sessionId, payload) || [];
          let responseErr = null;
          let responseResult = {};
          for (let i = 0; i < rawMessages.length; i++) {
            let parsed;
            try { parsed = JSON.parse(rawMessages[i]); } catch { continue; }
            if (parsed && parsed.id === msgId) {
              if (parsed.error) {
                const err = new Error(parsed.error.message || 'Inspector error');
                err.code = parsed.error.code;
                responseErr = err;
              } else {
                responseResult = parsed.result !== undefined ? parsed.result : {};
              }
            } else if (parsed && typeof parsed.method === 'string') {
              this.emit('inspectorNotification', parsed);
              this.emit(parsed.method, parsed);
            }
          }
          return { err: responseErr, result: responseResult };
        }
        return { err: null, result: {} };
      }
    }

    class Session extends BaseSession {
      post(method, params, callback) {
        if (typeof method !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "method" argument must be of type string.', TypeError);
        }
        if (typeof params === 'function') {
          callback = params;
          params = undefined;
        }
        if (params !== undefined && (params === null || typeof params !== 'object')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "params" argument must be of type object.', TypeError);
        }
        if (callback !== undefined && typeof callback !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        }
        if (typeof callback === 'function') {
          try {
            const { err, result } = this._dispatchSync(method, params);
            callback(err, err ? undefined : result);
          } catch (err) {
            callback(err, undefined);
          }
          return undefined;
        }
        const { err, result } = this._dispatchSync(method, params);
        if (err) throw err;
        return result;
      }
      [Symbol.dispose]() { this.disconnect(); }
    }

    class PromisesSession extends BaseSession {
      post(method, params) {
        if (typeof method !== 'string') {
          return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "method" argument must be of type string.', TypeError));
        }
        if (params !== undefined && (params === null || typeof params !== 'object')) {
          return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "params" argument must be of type object.', TypeError));
        }
        try {
          const { err, result } = this._dispatchSync(method, params);
          return err ? Promise.reject(err) : Promise.resolve(result);
        } catch (err) {
          return Promise.reject(err);
        }
      }
      [Symbol.dispose]() { this.disconnect(); }
    }

    function open() {
      throw new Error('inspector.open() is not yet implemented');
    }
    function close() {
      throw new Error('inspector.close() is not yet implemented');
    }
    function url() { return openUrl; }
    function waitForDebugger() {
      throw new Error('inspector.waitForDebugger() is not yet implemented');
    }
    const Network = {
      requestWillBeSent() {},
      responseReceived() {},
      loadingFinished() {},
      loadingFailed() {},
      dataReceived() {},
    };

    const inspectorMod = { Session, open, close, url, waitForDebugger, console: inspectorConsole, Network };
    const inspectorPromisesMod = { Session: PromisesSession, open, close, url, waitForDebugger, console: inspectorConsole, Network };
    builtins.inspector = builtins['node:inspector'] = inspectorMod;
    builtins['inspector/promises'] = builtins['node:inspector/promises'] = inspectorPromisesMod;
  }
  if (!builtins.repl) {
    const REPL_MODE_SLOPPY = Symbol('repl-sloppy');
    const REPL_MODE_STRICT = Symbol('repl-strict');
    const defaultWriter = function writer(val) {
      if (builtins.util && typeof builtins.util.inspect === 'function') {
        return builtins.util.inspect(val, writer.options);
      }
      return String(val);
    };
    defaultWriter.options = { showProxy: true, colors: false };

    class REPLServer extends EventEmitter {
      constructor(prompt, streamArg, evalFn, useGlobal, ignoreUndefined, replMode) {
        super();
        let opts = {};
        if (prompt && typeof prompt === 'object') {
          opts = prompt;
        } else {
          if (typeof prompt === 'string') opts.prompt = prompt;
          if (streamArg) opts.input = streamArg;
          if (typeof evalFn === 'function') opts.eval = evalFn;
          if (useGlobal !== undefined) opts.useGlobal = useGlobal;
          if (ignoreUndefined !== undefined) opts.ignoreUndefined = ignoreUndefined;
          if (replMode !== undefined) opts.replMode = replMode;
        }
        this._prompt = opts.prompt !== undefined ? String(opts.prompt) : '> ';
        this.input = opts.input || opts.stream || (globalThis.process ? globalThis.process.stdin : null);
        this.output = opts.output || opts.stream || (opts.input && typeof opts.input.write === 'function' ? opts.input : (globalThis.process ? globalThis.process.stdout : null));
        this.inputStream = this.input;
        this.outputStream = this.output;
        this.terminal = opts.terminal !== undefined ? Boolean(opts.terminal) : Boolean(this.output && this.output.isTTY);
        this.useColors = opts.useColors !== undefined ? Boolean(opts.useColors) : this.terminal;
        this.useGlobal = Boolean(opts.useGlobal);
        this.ignoreUndefined = Boolean(opts.ignoreUndefined);
        this.replMode = opts.replMode || REPL_MODE_SLOPPY;
        this.breakEvalOnSigint = Boolean(opts.breakEvalOnSigint);
        this.writer = typeof opts.writer === 'function' ? opts.writer : (val) => {
          if (builtins.util && typeof builtins.util.inspect === 'function') {
            return builtins.util.inspect(val, Object.assign({}, defaultWriter.options, { colors: this.useColors }));
          }
          return defaultWriter(val);
        };
        this.lines = [];
        this.lines.level = [];
        this.history = [];
        this.editorMode = false;
        this.closed = false;
        this._buf = '';
        this.commands = Object.create(null);
        this.eval = typeof opts.eval === 'function' ? opts.eval : (code, context, filename, cb) => {
          const baseSrc = this.replMode === REPL_MODE_STRICT ? `'use strict';\n${code}` : code;
          const runEval = (expr) => {
            const vmMod = builtins.vm;
            if (this.useGlobal) {
              return vmMod && typeof vmMod.runInThisContext === 'function' ? vmMod.runInThisContext(expr, { filename }) : (0, eval)(expr);
            }
            if (vmMod && typeof vmMod.runInContext === 'function') {
              return vmMod.runInContext(expr, context, { filename });
            }
            return (0, eval)(expr);
          };
          const trimmedCode = String(code || '').trim();
          const hasDynImport = /\bimport\s*\(/.test(trimmedCode);
          const hasTopAwait = /\bawait\b/.test(trimmedCode);
          let src = baseSrc;
          if (hasDynImport) {
            const prevReplImport = globalThis.__home_repl_import;
            globalThis.__home_repl_import = (spec) => Promise.resolve().then(() => {
              const s = String(spec);
              if (builtins && Object.prototype.hasOwnProperty.call(builtins, s)) return builtins[s];
              if (builtins && Object.prototype.hasOwnProperty.call(builtins, `node:${s}`)) return builtins[`node:${s}`];
              if (typeof globalThis.require === 'function') return globalThis.require(s);
              throw new Error(`Cannot find module '${s}'`);
            });
            src = src.replace(/\bimport\s*\(/g, 'globalThis.__home_repl_import(');
            void prevReplImport;
          }
          try {
            let result;
            if (hasTopAwait) {
              const stripped = trimmedCode.replace(/;+\s*$/, '');
              const asyncExpr = hasDynImport ? stripped.replace(/\bimport\s*\(/g, 'globalThis.__home_repl_import(') : stripped;
              const wrapped = `(async () => { return (${asyncExpr}); })()`;
              try {
                result = runEval(wrapped);
              } catch {
                result = runEval(`(async () => {\n${src}\n})()`);
              }
              if (result && typeof result.then === 'function') {
                result.then((v) => cb(null, v), (e) => cb(e));
                return;
              }
            } else if (trimmedCode.startsWith('{') && !trimmedCode.endsWith(';') && !trimmedCode.includes('};')) {
              try {
                result = runEval(`(${src})`);
              } catch (wrapErr) {
                if (wrapErr instanceof SyntaxError) result = runEval(src);
                else throw wrapErr;
              }
            } else {
              result = runEval(src);
            }
            cb(null, result);
          } catch (err) {
            cb(err);
          }
        };
        this.context = this.createContext();
        this.defineCommand('help', {
          help: 'Print this help message',
          action: () => {
            const lines = Object.keys(this.commands).sort().map((k) => `.${k}    ${this.commands[k].help || ''}`);
            if (this.output && typeof this.output.write === 'function') this.output.write(lines.join('\n') + '\n');
            this.displayPrompt();
          },
        });
        this.defineCommand('break', {
          help: 'Sometimes you get stuck, this gets you out',
          action: () => { this._buf = ''; this.displayPrompt(); },
        });
        this.defineCommand('clear', {
          help: 'Break, and also clear the local context',
          action: () => { this._buf = ''; this.resetContext(); this.displayPrompt(); },
        });
        this.defineCommand('exit', {
          help: 'Exit the REPL',
          action: () => { this.close(); },
        });
        this.defineCommand('save', {
          help: 'Save all evaluated commands in this REPL session to a file',
          action: (file) => {
            if (file && builtins.fs && typeof builtins.fs.writeFileSync === 'function') {
              try {
                builtins.fs.writeFileSync(file.trim(), this.lines.join('\n') + '\n');
                if (this.output && typeof this.output.write === 'function') this.output.write(`Session saved to: ${file.trim()}\n`);
              } catch (e) {
                if (this.output && typeof this.output.write === 'function') this.output.write(`Failed to save: ${e.message}\n`);
              }
            }
            this.displayPrompt();
          },
        });
        this.defineCommand('load', {
          help: 'Load JS from a file into the REPL session',
          action: (file) => {
            if (file && builtins.fs && typeof builtins.fs.readFileSync === 'function') {
              try {
                const content = builtins.fs.readFileSync(file.trim(), 'utf8');
                for (const l of content.split(/\r?\n/)) this._onLine(l);
              } catch (e) {
                if (this.output && typeof this.output.write === 'function') this.output.write(`Failed to load: ${e.message}\n`);
              }
            }
            this.displayPrompt();
          },
        });

        this._pendingChunk = '';
        this._onInputData = (chunk) => {
          if (this.closed) return;
          this._pendingChunk += String(chunk);
          let idx;
          while ((idx = this._pendingChunk.indexOf('\n')) !== -1) {
            const line = this._pendingChunk.slice(0, idx).replace(/\r$/, '');
            this._pendingChunk = this._pendingChunk.slice(idx + 1);
            if (this.terminal && this.output && typeof this.output.write === 'function') {
              this.output.write(`${line.replace(/\t/g, '')}\r\n`);
            }
            this._onLine(line);
          }
        };
        this._onInputEnd = () => {
          if (this._pendingChunk.length > 0) {
            const rem = this._pendingChunk;
            this._pendingChunk = '';
            this._onLine(rem);
          }
          this.close();
        };
        if (this.input && typeof this.input.on === 'function') {
          this.input.on('data', this._onInputData);
          this.input.on('end', this._onInputEnd);
        }
        this.displayPrompt();
      }
      createContext() {
        if (this.useGlobal) return globalThis;
        const vmMod = builtins.vm;
        const ctx = vmMod && typeof vmMod.createContext === 'function' ? vmMod.createContext({}) : {};
        ctx._ = undefined;
        ctx._error = undefined;
        return ctx;
      }
      resetContext() {
        this.context = this.createContext();
        this.emit('reset', this.context);
      }
      defineCommand(keyword, cmd) {
        if (typeof cmd === 'function') cmd = { action: cmd };
        else if (!cmd || typeof cmd.action !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "cmd.action" property must be of type function.', TypeError);
        }
        this.commands[String(keyword)] = cmd;
      }
      setPrompt(prompt) { this._prompt = String(prompt); }
      getPrompt() { return this._prompt; }
      displayPrompt(preserveCursor) {
        void preserveCursor;
        if (!this.closed && this.output && typeof this.output.write === 'function' && this._prompt) {
          if (this.terminal) {
            this.output.write(`\x1B[1G\x1B[0J${this._prompt}\x1B[${this._prompt.length + 1}G`);
          } else {
            this.output.write(this._prompt);
          }
        }
      }
      write(data) {
        if (!this.closed && data !== undefined && data !== null) this._onInputData(String(data));
      }
      pause() { if (this.input && typeof this.input.pause === 'function') this.input.pause(); return this; }
      resume() { if (this.input && typeof this.input.resume === 'function') this.input.resume(); return this; }
      setupHistory(historyPath, cb) {
        if (typeof historyPath === 'function') { cb = historyPath; historyPath = ''; }
        if (typeof cb === 'function') queueMicrotask(() => cb(null, this));
      }
      _onLine(line) {
        if (this.closed) return;
        this.emit('line', line);
        const trimmed = line.trim();
        if (trimmed.startsWith('.')) {
          const spaceIdx = trimmed.indexOf(' ');
          const cmdName = spaceIdx === -1 ? trimmed.slice(1) : trimmed.slice(1, spaceIdx);
          const rest = spaceIdx === -1 ? '' : trimmed.slice(spaceIdx + 1).trim();
          const cmd = this.commands[cmdName];
          if (cmd && typeof cmd.action === 'function') {
            cmd.action.call(this, rest);
            return;
          }
          if (this.output && typeof this.output.write === 'function') this.output.write('Invalid REPL keyword\n');
          this.displayPrompt();
          return;
        }
        if (trimmed) this.lines.push(line);
        const code = this._buf ? `${this._buf}\n${line}` : line;
        if (!code.trim()) { this.displayPrompt(); return; }
        this.eval(code + '\n', this.context, 'REPL', (err, value) => {
          if (err) {
            if (builtins.repl && builtins.repl.Recoverable && err instanceof builtins.repl.Recoverable) {
              this._buf = code;
              this.displayPrompt();
              return;
            }
            this._buf = '';
            try { this.context._error = err; } catch {}
            if (this.output && typeof this.output.write === 'function') {
              this.output.write(`Uncaught ${err && err.stack ? err.stack : String(err)}\n`);
            }
          } else {
            this._buf = '';
            try { this.context._ = value; } catch {}
            if (!(this.ignoreUndefined && value === undefined)) {
              if (this.output && typeof this.output.write === 'function') {
                this.output.write(String(this.writer(value)) + '\n');
              }
            }
          }
          this.displayPrompt();
        });
      }
      close() {
        if (this.closed) return;
        this.closed = true;
        if (this.input && typeof this.input.removeListener === 'function') {
          this.input.removeListener('data', this._onInputData);
          this.input.removeListener('end', this._onInputEnd);
        }
        this.emit('close');
        this.emit('exit');
      }
    }
    builtins.repl = builtins['node:repl'] = {
      REPLServer,
      REPL_MODE_SLOPPY: Symbol('repl-sloppy'),
      REPL_MODE_STRICT: Symbol('repl-strict'),
      start(prompt) { return new REPLServer(prompt); },
      writer: defaultWriter,
      REPL_MODE_SLOPPY,
      REPL_MODE_STRICT,
      builtinModules: (builtins.module && Array.isArray(builtins.module.builtinModules))
        ? builtins.module.builtinModules.filter((m) => !m.startsWith('_'))
        : [],
    };
  }
  if (!builtins.trace_events) {
    const activeTracings = new Set();
    class Tracing {
      constructor(cats) {
        this._categories = cats;
        this._enabled = false;
      }
      get enabled() { return this._enabled; }
      get categories() { return this._categories.join(','); }
      enable() {
        if (!this._enabled) {
          this._enabled = true;
          activeTracings.add(this);
        }
      }
      disable() {
        if (this._enabled) {
          this._enabled = false;
          activeTracings.delete(this);
        }
      }
    }
    builtins.trace_events = builtins['node:trace_events'] = {
      createTracing(opts) {
        if (!opts || typeof opts !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        if (!Array.isArray(opts.categories)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.categories" property must be an instance of Array.', TypeError);
        }
        if (opts.categories.length === 0) {
          throw nodeErr('ERR_TRACE_EVENTS_CATEGORY_REQUIRED', 'At least one category is required');
        }
        const cats = opts.categories.map((c) => {
          if (typeof c !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.categories" items must be of type string.', TypeError);
          return c;
        });
        return new Tracing(cats);
      },
      getEnabledCategories() {
        if (activeTracings.size === 0) return undefined;
        const cats = new Set();
        for (const t of activeTracings) {
          for (const c of t._categories) cats.add(c);
        }
        return Array.from(cats).join(',');
      },
    };
  }

  if (builtins.repl && typeof builtins.repl.Recoverable !== 'function') {
    class Recoverable extends SyntaxError {
      constructor(err) {
        super(err && err.message ? err.message : String(err));
        this.err = err;
      }
    }
    builtins.repl.Recoverable = Recoverable;
    if (builtins['node:repl']) builtins['node:repl'].Recoverable = Recoverable;
  }
  if (builtins.repl && typeof builtins.repl.isValidSyntax !== 'function') {
    builtins.repl.isValidSyntax = function isValidSyntax(code) {
      if (typeof code !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "code" argument must be of type string.', TypeError);
      }
      try {
        // eslint-disable-next-line no-new-func
        new Function(code);
        return true;
      } catch {
        return false;
      }
    };
    if (builtins['node:repl']) builtins['node:repl'].isValidSyntax = builtins.repl.isValidSyntax;
  }

  // inspector Network / NetworkResources / DOMStorage (Node 22+/24+)
  if (builtins.inspector) {
    const insp = builtins.inspector;
    if (!insp.Network) {
      insp.Network = {
        requestWillBeSent() {},
        responseReceived() {},
        loadingFinished() {},
        loadingFailed() {},
        dataSent() {},
        dataReceived() {},
        webSocketCreated() {},
        webSocketClosed() {},
        webSocketHandshakeResponseReceived() {},
      };
    }
    if (!insp.NetworkResources) {
      insp.NetworkResources = { put() {} };
    }
    if (!insp.DOMStorage) {
      insp.DOMStorage = {
        domStorageItemAdded() {},
        domStorageItemRemoved() {},
        domStorageItemUpdated() {},
        domStorageItemsCleared() {},
        registerStorage() {},
      };
    }
    const inspAliases = ['node:inspector', 'inspector/promises', 'node:inspector/promises'];
    for (let i = 0; i < inspAliases.length; i++) {
      const alias = inspAliases[i];
      if (builtins[alias] && builtins[alias] !== insp) {
        builtins[alias].Network = insp.Network;
        builtins[alias].NetworkResources = insp.NetworkResources;
        builtins[alias].DOMStorage = insp.DOMStorage;
      }
    }
  }

};
