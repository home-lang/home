// Synchronous EventEmitter semantics for Home's repository-tool realm.
(function() {
  'use strict';
  const own = Object.prototype.hasOwnProperty;
  const isTestMode = globalThis.__home_tool_test_mode === true;
  const errorMonitor = Symbol('events.errorMonitor');
  const captureRejectionSymbol = Symbol.for('nodejs.rejection');
  let defaultMaxListeners = 10;
  let captureRejections = false;
  function formatReceived(val) {
    if (val === null) return 'null';
    if (val === undefined) return 'undefined';
    if (typeof val === 'string') return `type string ('${val}')`;
    if (typeof val === 'number' || typeof val === 'boolean' || typeof val === 'bigint') return `type ${typeof val} (${String(val)})`;
    if (typeof val === 'symbol') return `type symbol (${val.toString()})`;
    if (typeof val === 'function') return `function ${val.name || ''}`;
    return `an instance of ${val && val.constructor && val.constructor.name || 'Object'}`;
  }
  function argumentError(message) {
    const error = new TypeError(message);
    error.code = 'ERR_INVALID_ARG_TYPE';
    throw error;
  }
  function unsupported(message) {
    const error = new Error(message);
    error.code = 'ERR_HOME_UNSUPPORTED';
    throw error;
  }
  function checkListener(listener) {
    if (typeof listener !== 'function') {
      argumentError(isTestMode ? `The "listener" argument must be of type function. Received ${formatReceived(listener)}` : 'The listener must be a function');
    }
  }
  function checkMaximum(value) {
    if (typeof value !== 'number') argumentError('The maximum must be a number');
    if (Number.isNaN(value) || value < 0) {
      const error = new RangeError('The maximum must be non-negative');
      error.code = 'ERR_OUT_OF_RANGE';
      throw error;
    }
  }
  function keyFor(type) {
    return typeof type === 'symbol' ? type : String(type);
  }
  function eventsFor(emitter) {
    if (!own.call(emitter, '_events') || !emitter._events) {
      emitter._events = Object.create(null);
      emitter._eventsCount = 0;
    }
    return emitter._events;
  }
  function maximumFor(emitter) {
    return emitter._maxListeners === undefined ? defaultMaxListeners : emitter._maxListeners;
  }
  function EventEmitter(options) {
    if (options && options.captureRejections !== undefined) {
      if (typeof options.captureRejections !== 'boolean') {
        argumentError(isTestMode ? `The "options.captureRejections" property must be of type boolean. Received ${formatReceived(options.captureRejections)}` : 'captureRejections must be boolean');
      }
      if (options.captureRejections) {
        if (!isTestMode) unsupported('Home EventEmitter captureRejections is not implemented');
        this._captureRejections = true;
      } else {
        this._captureRejections = false;
      }
    }
    eventsFor(this);
  }
  if (isTestMode) {
    EventEmitter.captureRejectionSymbol = captureRejectionSymbol;
  }
  function add(emitter, type, listener, prepend) {
    checkListener(listener);
    let events = eventsFor(emitter);
    const key = keyFor(type);
    if (events.newListener && events.newListener.length) {
      emitter.emit('newListener', type, listener.listener || listener);
      // A newListener callback can replace the event table.
      events = eventsFor(emitter);
    }
    let listeners = events[key];
    if (!listeners) {
      listeners = events[key] = [];
      emitter._eventsCount++;
    }
    if (prepend) listeners.unshift(listener);
    else listeners.push(listener);
    const maximum = maximumFor(emitter);
    if (maximum > 0 && listeners.length > 1 && listeners.length > maximum && !listeners.warned) {
      listeners.warned = true;
      const typeName = typeof type === 'symbol' ? type.toString() : String(type);
      const emitterName = (emitter && emitter.constructor && emitter.constructor.name) ? emitter.constructor.name : 'EventEmitter';
      const warning = new Error(
        isTestMode
          ? `Possible EventEmitter memory leak detected. ${listeners.length} ${typeName} listeners added to [${emitterName}]. MaxListeners is ${maximum}. Use emitter.setMaxListeners() to increase limit`
          : `Possible EventEmitter memory leak detected: ${listeners.length} ${String(type)} listeners`
      );
      warning.name = 'MaxListenersExceededWarning';
      warning.emitter = emitter;
      warning.type = type;
      warning.count = listeners.length;
      process.emitWarning(warning);
    }
    return emitter;
  }
  function addOnce(emitter, type, listener, prepend) {
    checkListener(listener);
    let fired = false;
    function onceWrapper(...args) {
      // Remove before invocation, and guard snapshots/manual wrapper calls
      // against firing this registration twice under reentrant emit().
      if (fired) return;
      fired = true;
      emitter.removeListener(type, onceWrapper);
      return listener.apply(emitter, args);
    }
    onceWrapper.listener = listener;
    if (prepend) emitter.prependListener(type, onceWrapper);
    else emitter.on(type, onceWrapper);
    return emitter;
  }
  EventEmitter.prototype.addListener = function addListener(type, listener) {
    return add(this, type, listener, false);
  };
  EventEmitter.prototype.on = EventEmitter.prototype.addListener;
  EventEmitter.prototype.prependListener = function prependListener(type, listener) {
    return add(this, type, listener, true);
  };
  EventEmitter.prototype.once = function once(type, listener) {
    return addOnce(this, type, listener, false);
  };
  EventEmitter.prototype.prependOnceListener = function prependOnceListener(type, listener) {
    return addOnce(this, type, listener, true);
  };
  function addCaptureCatch(emitter, ret, type, args) {
    if (!ret || (typeof ret !== 'object' && typeof ret !== 'function')) return;
    let then;
    try {
      then = ret.then;
    } catch (err) {
      if (emitter._capturingRejection) return;
      process.nextTick(() => emitCaptureError(emitter, err, type, args));
      return;
    }
    if (typeof then !== 'function') return;
    then.call(ret, undefined, (err) => {
      if (emitter._capturingRejection) return;
      process.nextTick(() => emitCaptureError(emitter, err, type, args));
    });
  }
  function emitCaptureError(emitter, err, type, args) {
    if (emitter._capturingRejection) return;
    emitter._capturingRejection = true;
    try {
      const handler = emitter[captureRejectionSymbol];
      if (typeof handler === 'function') {
        handler.call(emitter, err, type, ...args);
      } else {
        emitter.emit('error', err);
      }
    } finally {
      emitter._capturingRejection = false;
    }
  }
  EventEmitter.prototype.emit = function emit(type, a1, a2) {
    const argc = arguments.length;
    const events = this._events;
    const key = keyFor(type);
    if (key === 'error' && events && events[errorMonitor]) {
      if (argc === 1) this.emit(errorMonitor);
      else if (argc === 2) this.emit(errorMonitor, a1);
      else if (argc === 3) this.emit(errorMonitor, a1, a2);
      else {
        const emArgs = new Array(argc);
        emArgs[0] = errorMonitor;
        for (let i = 1; i < argc; i++) emArgs[i] = arguments[i];
        this.emit.apply(this, emArgs);
      }
    }
    const curEvents = this._events;
    const listeners = curEvents ? curEvents[key] : undefined;
    if (!listeners || listeners.length === 0) {
      if (key === 'error') {
        if (isTestMode && this.domain && this !== this.domain && typeof this.domain.emit === 'function') {
          let er = a1;
          if (!er) {
            er = new Error('Uncaught, unspecified "error" event.');
            er.context = a1;
          }
          if (typeof er === 'object' && er !== null) {
            try {
              er.domainEmitter = this;
              er.domain = this.domain;
              er.domainThrown = false;
            } catch {}
          }
          this.domain.emit('error', er);
          return false;
        }
        if (a1 instanceof Error || (typeof Error.isError === 'function' && Error.isError(a1))) throw a1;
        let msg = 'Unhandled error event';
        if (isTestMode) {
          if (argc < 2 || a1 === undefined) {
            msg = 'Unhandled error.';
          } else {
            let formatted;
            try {
              const ctx = a1;
              if (typeof ctx === 'string') {
                formatted = `'${ctx.replace(/\\/g, '\\\\').replace(/'/g, "\\'")}'`;
              } else if (ctx && typeof ctx === 'object' && typeof ctx[Symbol.for('nodejs.util.inspect.custom')] === 'function') {
                formatted = String(ctx[Symbol.for('nodejs.util.inspect.custom')]());
              } else {
                const inspectFn = globalThis.__home_util_inspect;
                formatted = typeof inspectFn === 'function' ? inspectFn(ctx).replace(/"([^"\\]*)"/g, "'$1'") : String(ctx);
              }
            } catch (_) {
              formatted = Object.prototype.toString.call(a1);
            }
            msg = `Unhandled error. (${formatted})`;
          }
        }
        const error = new Error(msg);
        error.code = 'ERR_UNHANDLED_ERROR';
        error.context = a1;
        throw error;
      }
      return false;
    }
    // Event dispatch sees the registration snapshot even when callbacks add
    // or remove listeners. Exceptions and arbitrary thrown values propagate.
    const shouldCapture = isTestMode && key !== 'error' && (this._captureRejections === true || (this._captureRejections === undefined && captureRejections === true));
    // Hot path: single listener (no snapshot slice() allocation, no rest-args array).
    if (listeners.length === 1) {
      const listener = listeners[0];
      let ret;
      if (argc === 1) ret = listener.call(this);
      else if (argc === 2) ret = listener.call(this, a1);
      else if (argc === 3) ret = listener.call(this, a1, a2);
      else {
        const rest = new Array(argc - 1);
        for (let i = 1; i < argc; i++) rest[i - 1] = arguments[i];
        ret = listener.apply(this, rest);
      }
      if (shouldCapture && ret != null) {
        const capArgs = new Array(argc - 1);
        for (let i = 1; i < argc; i++) capArgs[i - 1] = arguments[i];
        addCaptureCatch(this, ret, type, capArgs);
      }
      return true;
    }
    const snap = listeners.slice();
    const rest = new Array(argc - 1);
    for (let i = 1; i < argc; i++) rest[i - 1] = arguments[i];
    for (let i = 0; i < snap.length; i++) {
      const ret = snap[i].apply(this, rest);
      if (shouldCapture && ret != null) {
        addCaptureCatch(this, ret, type, rest);
      }
    }
    return true;
  };
  EventEmitter.prototype.removeListener = function removeListener(type, listener) {
    checkListener(listener);
    const events = eventsFor(this);
    const key = keyFor(type);
    const listeners = events[key];
    if (!listeners) return this;
    for (let index = listeners.length - 1; index >= 0; index--) {
      const removed = listeners[index];
      if (removed !== listener && removed.listener !== listener) continue;
      listeners.splice(index, 1);
      if (!listeners.length) {
        delete events[key];
        this._eventsCount--;
      }
      if (events.removeListener && events.removeListener.length) this.emit('removeListener', type, removed.listener || removed);
      break;
    }
    return this;
  };
  EventEmitter.prototype.off = EventEmitter.prototype.removeListener;
  EventEmitter.prototype.removeAllListeners = function removeAllListeners(type) {
    const events = eventsFor(this);
    if (arguments.length === 0) {
      for (const key of Reflect.ownKeys(events)) {
        if (key !== 'removeListener') this.removeAllListeners(key);
      }
      this.removeAllListeners('removeListener');
      this._events = Object.create(null);
      this._eventsCount = 0;
    }
    else {
      const listeners = events[keyFor(type)];
      if (listeners) {
        for (const listener of listeners.slice().reverse()) this.removeListener(type, listener);
      }
    }
    return this;
  };
  EventEmitter.prototype.rawListeners = function rawListeners(type) {
    const listeners = eventsFor(this)[keyFor(type)];
    return listeners ? listeners.slice() : [];
  };
  EventEmitter.prototype.listeners = function listeners(type) {
    const listeners = eventsFor(this)[keyFor(type)] || [];
    return listeners.map(function(listener) {
      return listener.listener || listener;
    });
  };
  EventEmitter.prototype.listenerCount = function listenerCount(type, listener) {
    const listeners = eventsFor(this)[keyFor(type)] || [];
    if (listener === undefined || listener === null) return listeners.length;
    return listeners.filter(function(candidate) {
      return candidate === listener || candidate.listener === listener;
    }).length;
  };
  EventEmitter.prototype.eventNames = function eventNames() {
    return Reflect.ownKeys(eventsFor(this));
  };
  EventEmitter.prototype.setMaxListeners = function setMaxListeners(value) {
    checkMaximum(value);
    this._maxListeners = value;
    return this;
  };
  EventEmitter.prototype.getMaxListeners = function getMaxListeners() {
    return maximumFor(this);
  };
  Object.defineProperty(EventEmitter, 'defaultMaxListeners', {
    enumerable: true,
    get: function() {
      return defaultMaxListeners;
    },
    set: function(value) {
      checkMaximum(value);
      defaultMaxListeners = value;
    },
  });
  Object.defineProperty(EventEmitter, 'captureRejections', {
    enumerable: true,
    get: function() {
      return isTestMode ? captureRejections : false;
    },
    set: function(value) {
      if (typeof value !== 'boolean') {
        argumentError(
          isTestMode
            ? `The "EventEmitter.captureRejections" property must be of type boolean. Received ${formatReceived(value)}`
            : 'captureRejections must be boolean'
        );
      }
      if (!isTestMode) {
        if (value) unsupported('Home EventEmitter captureRejections is not implemented');
        return;
      }
      captureRejections = value;
    },
  });
  EventEmitter.EventEmitter = EventEmitter;
  EventEmitter.errorMonitor = errorMonitor;
  // The native bootstrap already owns the default warning reporter. Preserve
  // those listeners when replacing its minimal emitter, before any user code.
  const target = globalThis.process;
  const warningListeners = target.listeners('warning');
  EventEmitter.call(target);
  Object.setPrototypeOf(target, EventEmitter.prototype);
  for (const method of ['on', 'addListener', 'prependListener', 'once', 'prependOnceListener', 'off', 'removeListener', 'removeAllListeners', 'emit', 'listeners', 'rawListeners', 'listenerCount', 'eventNames', 'setMaxListeners', 'getMaxListeners']) {
    target[method] = EventEmitter.prototype[method];
  }
  for (const listener of warningListeners) target.on('warning', listener);
  globalThis.__home_tool_events = EventEmitter;
})();
