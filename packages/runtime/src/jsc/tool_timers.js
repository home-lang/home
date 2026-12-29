// Timers backed by the host's kernel event queue, not Promise jobs.
globalThis.__home_tool_timers_factory = function(schedule, control, scheduleImmediate, getContext, swapContext) {
  'use strict';
  const states = new WeakMap();
  let warnedNegative = false;
  let warnedNaN = false;
  function invalid(message) {
    const error = new TypeError(message);
    error.code = 'ERR_INVALID_ARG_TYPE';
    throw error;
  }
  function unsupported(message) {
    const error = new Error(message);
    error.code = 'ERR_HOME_UNSUPPORTED';
    throw error;
  }
  function duration(value) {
    if (value === undefined) value = 1;
    const number = +value;
    if (number > 2147483647) {
      process.emitWarning(`${number} does not fit into a 32-bit signed integer.\nTimeout duration was set to 1.`, { type: 'TimeoutOverflowWarning' });
    }
    else if (number < 0 && !warnedNegative) {
      warnedNegative = true;
      process.emitWarning(`${number} is a negative number.\nTimeout duration was set to 1.`, { type: 'TimeoutNegativeWarning' });
    }
    else if (Number.isNaN(number) && !warnedNaN) {
      warnedNaN = true;
      process.emitWarning(`${number} is not a number.\nTimeout duration was set to 1.`, { type: 'TimeoutNaNWarning' });
    }
    return Number.isFinite(number) && number >= 1 && number <= 2147483647 ? Math.trunc(number) : 1;
  }
  function stateFor(handle) {
    const state = states.get(handle);
    if (!state) throw new TypeError('Invalid Timeout receiver');
    return state;
  }
  class Timeout {
    ref() {
      const state = stateFor(this);
      control(true, state.id, true);
      state.refed = true;
      return this;
    }
    unref() {
      const state = stateFor(this);
      control(true, state.id, false);
      state.refed = false;
      return this;
    }
    hasRef() {
      return stateFor(this).refed;
    }
    [Symbol.toPrimitive]() {
      return stateFor(this).id;
    }
  }
  function register(callback, after, args, repeat) {
    if (typeof callback !== 'function') invalid('Timer callback must be a function');
    const milliseconds = duration(after);
    const handle = new Timeout();
    const hasContext = typeof getContext === 'function' && typeof swapContext === 'function';
    let context;
    let hasCapturedContext = false;
    if (hasContext) {
      try { context = getContext(); hasCapturedContext = true; } catch {}
    }
    const vmSyncOut = typeof globalThis.__home_vm_active_sync_out === 'function' ? globalThis.__home_vm_active_sync_out : null;
    const ah = globalThis.__home_async_hooks_internal;
    const asyncId = ah ? ah.allocId() : 0;
    const triggerId = ah ? ah.executionAsyncId() : 0;
    if (ah && asyncId > 0) ah.emitInit(asyncId, 'Timeout', triggerId, handle);
    let destroyed = false;
    const emitDestroyed = () => {
      if (!destroyed && ah && asyncId > 0) {
        destroyed = true;
        ah.emitDestroy(asyncId);
      }
    };
    // The engine hooks require active JS execution. This protected closure
    // retains the actual engine snapshot, not a parallel JS context store.
    const id = schedule(function(uncaught) {
      if (ah && asyncId > 0) {
        try {
          ah.runWithScope(asyncId, triggerId, handle, context, callback, handle, args);
        } catch (error) {
          uncaught(error);
        } finally {
          if (vmSyncOut) { try { vmSyncOut(); } catch {} }
          if (!repeat) emitDestroyed();
        }
        return;
      }
      let previous;
      let swapped = false;
      if (hasCapturedContext) {
        try { previous = swapContext(context); swapped = true; } catch {}
      }
      try {
        try {
          Reflect.apply(callback, handle, args);
        }
        catch (error) {
          uncaught(error);
        }
      }
      finally {
        if (vmSyncOut) { try { vmSyncOut(); } catch {} }
        if (swapped) { try { swapContext(previous); } catch {} }
      }
    }, milliseconds, true, repeat);
    if (!(id > 0)) throw new Error('Native timer registration failed');
    states.set(handle, { id, refed: true, emitDestroyed });
    return handle;
  }
  function setTimeout(callback, after, ...args) {
    return register(callback, after, args, false);
  }
  function setInterval(callback, after, ...args) {
    return register(callback, after, args, true);
  }
  function clearTimeout(handle) {
    const state = handle !== null && typeof handle === 'object' ? states.get(handle) : undefined;
    const id = state ? state.id : (typeof handle === 'number' ? handle : (typeof handle === 'string' && /^[1-9]\d*$/.test(handle) ? Number(handle) : NaN));
    if (Number.isSafeInteger(id) && id > 0) {
      control(false, id);
      if (state && typeof state.emitDestroyed === 'function') state.emitDestroyed();
    }
  }
  function clearInterval(handle) {
    clearTimeout(handle);
  }
  const immediateStates = new WeakMap();
  function immediateState(handle) {
    const state = immediateStates.get(handle);
    if (!state) throw new TypeError('Invalid Immediate receiver');
    return state;
  }
  let immediateQueue = [];
  let immediateBatchId = 0;
  let immediateBatchRefed = false;
  let nextImmediateId = 1;
  const immediateById = new Map();
  function syncImmediateBatch() {
    let anyActive = false;
    let anyRefed = false;
    for (let i = 0; i < immediateQueue.length; i++) {
      const s = immediateQueue[i].state;
      if (s.active) {
        anyActive = true;
        if (s.refed) anyRefed = true;
      }
    }
    if (!anyActive) {
      if (immediateBatchId > 0) {
        control(false, immediateBatchId, false, true);
        immediateBatchId = 0;
        immediateBatchRefed = false;
      }
      return;
    }
    if (immediateBatchId === 0) {
      immediateBatchId = scheduleImmediate(immediateBatchRunner(), anyRefed);
      immediateBatchRefed = anyRefed;
    } else if (immediateBatchRefed !== anyRefed) {
      control(true, immediateBatchId, anyRefed, true);
      immediateBatchRefed = anyRefed;
    }
  }
  // The loop runs promise jobs between calls, so an immediate sees those of the
  // one before it. Returns 1 when a callback threw, plus 2 when more are waiting.
  function immediateBatchRunner() {
    let batch = null;
    let index = 0;
    return function drainImmediateBatch(uncaught) {
      if (batch === null) {
        batch = immediateQueue;
        immediateQueue = [];
        immediateBatchId = 0;
        immediateBatchRefed = false;
      }
      let anyThrew = false;
      const prevDefer = globalThis.__home_defer_next_ticks;
      globalThis.__home_defer_next_ticks = true;
      try {
        while (index < batch.length) {
          const item = batch[index++];
          immediateById.delete(item.state.id);
          if (!item.state.active) continue;
          item.state.active = false;
          item.state.refed = false;
          let threw = false;
          if (item.ah && item.asyncId > 0) {
            try {
              item.ah.runWithScope(item.asyncId, item.triggerId, item.handle, item.context, item.callback, item.handle, item.args);
            } catch (error) {
              threw = true;
              anyThrew = true;
              uncaught(error);
            } finally {
              if (item.vmSyncOut) { try { item.vmSyncOut(); } catch {} }
              item.emitDestroyed();
            }
          } else {
            let previous;
            let swapped = false;
            if (item.hasContext) {
              try { previous = swapContext(item.context); swapped = true; } catch {}
            }
            try {
              try { Reflect.apply(item.callback, item.handle, item.args); }
              catch (error) {
                threw = true;
                anyThrew = true;
                uncaught(error);
              }
            } finally {
              if (item.vmSyncOut) { try { item.vmSyncOut(); } catch {} }
              if (swapped) { try { swapContext(previous); } catch {} }
            }
          }
          if (!threw && typeof globalThis.__home_flush_next_ticks === 'function') {
            globalThis.__home_flush_next_ticks(uncaught);
          }
          if (!anyThrew) break;
        }
      } finally {
        globalThis.__home_defer_next_ticks = prevDefer;
        if (!prevDefer && typeof globalThis.__home_flush_next_ticks === 'function') {
          globalThis.__home_flush_next_ticks(uncaught);
        }
      }
      return (anyThrew ? 1 : 0) + (index < batch.length ? 2 : 0);
    };
  }
  class Immediate {
    ref() {
      const state = immediateState(this);
      if (state.active) {
        state.refed = true;
        syncImmediateBatch();
      }
      return this;
    }
    unref() {
      const state = immediateState(this);
      if (state.active) {
        state.refed = false;
        syncImmediateBatch();
      }
      return this;
    }
    hasRef() { return immediateState(this).refed; }
    [Symbol.toPrimitive]() { return immediateState(this).id; }
  }
  function setImmediate(callback, ...args) {
    if (typeof callback !== 'function') invalid('Immediate callback must be a function');
    const handle = new Immediate();
    const state = { id: 0, active: true, refed: true };
    immediateStates.set(handle, state);
    const hasContext = typeof getContext === 'function' && typeof swapContext === 'function';
    let context;
    let hasCapturedContext = false;
    if (hasContext) {
      try { context = getContext(); hasCapturedContext = true; } catch {}
    }
    const vmSyncOut = typeof globalThis.__home_vm_active_sync_out === 'function' ? globalThis.__home_vm_active_sync_out : null;
    const ah = globalThis.__home_async_hooks_internal;
    const asyncId = ah ? ah.allocId() : 0;
    const triggerId = ah ? ah.executionAsyncId() : 0;
    if (ah && asyncId > 0) ah.emitInit(asyncId, 'Immediate', triggerId, handle);
    let destroyed = false;
    const emitDestroyed = () => {
      if (!destroyed && ah && asyncId > 0) {
        destroyed = true;
        ah.emitDestroy(asyncId);
      }
    };
    state.emitDestroyed = emitDestroyed;
    immediateQueue.push({ handle, state, callback, args, hasContext: hasCapturedContext, context, vmSyncOut, ah, asyncId, triggerId, emitDestroyed });
    syncImmediateBatch();
    if (!(immediateBatchId > 0)) {
      state.active = false;
      immediateStates.delete(handle);
      throw new Error('Native immediate registration failed');
    }
    state.id = nextImmediateId++;
    immediateById.set(state.id, state);
    return handle;
  }
  function clearImmediate(handle) {
    const state = typeof handle === 'number'
      ? immediateById.get(handle)
      : (handle !== null && typeof handle === 'object' ? immediateStates.get(handle) : undefined);
    if (state && state.active) {
      state.active = false;
      state.refed = false;
      immediateById.delete(state.id);
      syncImmediateBatch();
    }
  }
  const callbackImmediate = setImmediate;
  const promiseImmediate = function setImmediate(value, options = undefined) {
    return new Promise(function(resolve) {
      if (options === undefined) options = {};
      if (options === null || typeof options !== 'object' || Array.isArray(options)) invalid('Immediate options must be an object');
      const ref = options.ref;
      const signal = options.signal;
      if (ref !== undefined && typeof ref !== 'boolean') invalid('Immediate ref must be a boolean');
      if (signal !== undefined) unsupported('Home immediate AbortSignal integration is not implemented');
      for (const key of Object.keys(options)) if (key !== 'ref' && key !== 'signal') unsupported(`Unsupported immediate option: ${key}`);
      const handle = callbackImmediate(resolve, value);
      if (ref === false) handle.unref();
    });
  };
  const callbackTimeout = setTimeout;
  const promiseTimeout = function setTimeout(after, value, options = undefined) {
    return new Promise(function(resolve) {
      if (after !== undefined && typeof after !== 'number') invalid('Timer delay must be a number');
      if (options === undefined) options = {};
      if (options === null || typeof options !== 'object' || Array.isArray(options)) invalid('Timer options must be an object');
      const ref = options.ref;
      const signal = options.signal;
      if (ref !== undefined && typeof ref !== 'boolean') invalid('Timer ref must be a boolean');
      if (signal !== undefined) unsupported('Home timer AbortSignal integration is not implemented');
      for (const key of Object.keys(options)) {
        if (key !== 'ref' && key !== 'signal') unsupported(`Unsupported timer option: ${key}`);
      }
      const handle = callbackTimeout(resolve, after, value);
      if (ref === false) handle.unref();
    });
  };
  return { setTimeout, clearTimeout, setInterval, clearInterval, setImmediate, clearImmediate, promises: { setTimeout: promiseTimeout, setImmediate: promiseImmediate } };
};
