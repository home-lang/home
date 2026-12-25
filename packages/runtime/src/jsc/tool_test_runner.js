// Registration and execution of tests, after Bun's src/runtime/test_runner
// (ScopeFunctions, Collection, Order, Execution). `describe` bodies run once
// the test file has finished loading; entries run in the order they were added.
globalThis.__home_tool_test_runner_factory = function(host) {
  'use strict';
  const { setTimeout, clearTimeout, setImmediate } = host.timers;

  function createScope(name, parent, config) {
    return {
      isScope: true, name, parent, config, entries: [], bodies: [], selected: false,
      beforeAll: [], afterAll: [], beforeEach: [], afterEach: [],
    };
  }
  const root = createScope(undefined, null, {});
  let active = root;
  let phase = 'collection';
  let running = null;
  let defaultTimeout = 5000;
  let defaultRetry = 0;
  let nameFilter = null;
  let report = null;

  const isMissing = value => value === undefined || value === null;
  const toCount = value => Number.isNaN(value) || value <= 0 ? 0 : Math.min(Math.trunc(value), 0xffffffff);

  function describeName(value, signature) {
    if (typeof value === 'function' && value.name) return value.name;
    if (typeof value === 'string' || typeof value === 'number') return String(value);
    throw new Error(`${signature}() expects first argument to be a named class, named function, number, or string`);
  }

  // Name, callback and options come in either order.
  function parseArguments(args, signature, isHook, mayOmitCallback) {
    const [first, second, third] = args;
    let name;
    let callback;
    let options;
    if (!isMissing(third)) {
      name = first;
      [callback, options] = typeof second === 'function' ? [second, third] : [third, second];
    } else if (!isMissing(second)) {
      if (typeof first === 'function' && typeof second !== 'function') [callback, options] = [first, second];
      else [name, callback] = [first, second];
    } else if (typeof first === 'function') callback = first;
    else name = first;

    if (typeof callback !== 'function') {
      if (!(mayOmitCallback && isMissing(callback))) throw new Error(`${signature} expects a function as the ${isHook ? 'first' : 'second'} argument`);
      callback = null;
    }
    const parsed = { name: undefined, callback, timeout: undefined, retry: undefined, repeats: 0 };
    if (typeof options === 'number') parsed.timeout = toCount(options);
    else if (typeof options === 'function') throw new Error(`${signature}() expects options to be a number or object, not a function`);
    else if (!isMissing(options)) {
      if (typeof options !== 'object') throw new Error(`${signature}() expects a number, object, or undefined as the third argument`);
      for (const key of ['timeout', 'retry', 'repeats']) {
        const value = options[key];
        if (value === undefined) continue;
        if (typeof value !== 'number') throw new Error(`${signature}() expects ${key} to be a number`);
        parsed[key] = toCount(value);
      }
    }
    if (parsed.retry && parsed.repeats) throw new Error(`${signature}(): Cannot set both retry and repeats`);
    if (!isMissing(name)) parsed.name = describeName(name, signature);
    return parsed;
  }

  const identifierStart = /[\p{ID_Start}$_]/u;
  const identifierPart = /[\p{ID_Continue}$\u200c\u200d]/u;
  function formatLabel(label, args, index) {
    const inspect = value => globalThis.Bun.inspect(value);
    let out = '';
    let used = 0;
    for (let i = 0; i < label.length; i++) {
      const ch = label[i];
      const next = label[i + 1];
      if (ch === '$' && next !== undefined && args.length > 0 && args[0] !== null && (typeof args[0] === 'object' || typeof args[0] === 'function')) {
        let end = i + 1;
        if (identifierStart.test(next)) {
          end++;
          while (end < label.length) {
            if (label[end] === '.' && end + 1 < label.length && identifierPart.test(label[end + 1])) end++;
            else if (!identifierPart.test(label[end])) break;
            end++;
          }
          let value = args[0];
          for (const key of label.slice(i + 1, end).split('.')) value = isMissing(value) ? undefined : value[key];
          if (!isMissing(value)) {
            out += typeof value === 'string' ? value : inspect(value);
            i = end - 1;
            continue;
          }
        } else {
          while (end < label.length && identifierPart.test(label[end]) && label[end] !== '$') end++;
        }
        out += label.slice(i, end);
        i = end - 1;
        continue;
      }
      if (ch !== '%' || next === undefined || used >= args.length) {
        out += ch;
        continue;
      }
      const value = args[used];
      const kinds = { s: () => typeof value === 'string', i: () => Number.isInteger(value), d: () => typeof value === 'number', f: () => typeof value === 'number' };
      if (kinds[next]) out += kinds[next]() ? String(value) : `%${next}`;
      else if (next === 'j' || next === 'o') out += String(JSON.stringify(value));
      else if (next === 'p') out += inspect(value);
      else if (next === '#') { out += index; i++; continue; }
      else if (next === '%') { out += '%'; i++; continue; }
      else continue;
      i++;
      used++;
    }
    return out;
  }

  function register(kind, config, parsed, callback, hasDone) {
    if (phase !== 'collection') {
      throw new Error(phase === 'execution'
        ? `Cannot call ${kind}() inside a test. Call it inside describe() instead.`
        : `Cannot call ${kind}() after the test run has completed`);
    }
    if (kind === 'describe') {
      const scope = createScope(parsed.name, active, config);
      scope.line = report && report.wantsLines ? host.line() : 0;
      active.entries.push(scope);
      if (callback) active.bodies.push({ scope, callback });
      return;
    }
    active.entries.push({
      isScope: false, name: parsed.name === undefined ? '' : parsed.name, parent: active, config, callback, hasDone,
      timeout: parsed.timeout, retry: parsed.retry, repeats: parsed.repeats, selected: false,
      line: report && report.wantsLines ? host.line() : 0,
    });
  }

  // `test`, `describe` and everything chained from them.
  function createFunction(kind, config, table, label) {
    const signature = `${kind}${label}`;
    const callable = function(...args) {
      const parsed = parseArguments(args, signature, false, config.mode === 'skip' || config.mode === 'todo');
      const { callback } = parsed;
      if (!table) {
        register(kind, config, parsed, callback, callback !== null && callback.length >= 1);
        return;
      }
      table.forEach((item, index) => {
        const values = Array.isArray(item) ? item : [item];
        const name = parsed.name === undefined ? undefined : formatLabel(parsed.name, values, index);
        register(kind, config, { ...parsed, name }, callback && callback.bind(item, ...values), callback !== null && callback.length > values.length);
      });
    };
    const extend = (change, name) => {
      for (const key of Object.keys(change)) {
        if (config[key] !== undefined) throw new Error(`Cannot get .${name} on ${signature}`);
      }
      return createFunction(kind, { ...config, ...change }, table, `${label}.${name}`);
    };
    const changes = {
      skip: { mode: 'skip' }, todo: { mode: 'todo' }, failing: { mode: 'failing' }, only: { only: true },
      concurrent: { concurrent: true }, serial: { concurrent: false },
    };
    const properties = {};
    for (const name of Object.keys(changes)) {
      properties[name] = {
        configurable: true,
        get() {
          if (name === 'failing' && kind === 'describe') throw new Error(`Cannot get .failing on ${signature}`);
          if (name === 'only' && host.isCI()) {
            throw new Error('.only is disabled in CI environments to prevent accidentally skipping tests. To override, set the environment variable CI=false.');
          }
          return extend(changes[name], name);
        },
      };
    }
    const conditions = { if: [false, 'skip'], skipIf: [true, 'skip'], todoIf: [true, 'todo'], failingIf: [true, 'failing'], concurrentIf: [true, 'concurrent'], serialIf: [true, 'serial'] };
    for (const name of Object.keys(conditions)) {
      const [applies, change] = conditions[name];
      properties[name] = {
        configurable: true,
        writable: true,
        value(...args) {
          if (args.length === 0) throw new Error('Expected condition to be a boolean');
          return Boolean(args[0]) === applies ? extend(changes[change], change) : createFunction(kind, config, table, label);
        },
      };
    }
    properties.each = {
      configurable: true,
      writable: true,
      value(rows) {
        if (!Array.isArray(rows)) throw new Error(`Expected array, got ${globalThis.Bun.inspect(rows)}`);
        if (table) throw new Error(`Cannot each on ${signature}`);
        return createFunction(kind, config, rows, `${label}.each`);
      },
    };
    Object.defineProperty(callable, 'name', { value: kind, configurable: true });
    return Object.defineProperties(callable, properties);
  }

  function hook(name) {
    return function(...args) {
      const parsed = parseArguments(args, `${name}()`, true, false);
      const entry = { name, callback: parsed.callback, timeout: parsed.timeout, hasDone: parsed.callback.length >= 1 };
      if (phase === 'collection') active[name].push(entry);
      else if (phase === 'execution' && running && name !== 'beforeAll' && name !== 'beforeEach') running.finished.push(entry);
      else throw new Error(`Cannot call ${name}() ${phase === 'execution' ? 'inside a test. Call it inside describe() instead.' : 'after the test run has completed'}`);
    };
  }
  function onTestFinished(...args) {
    const parsed = parseArguments(args, 'onTestFinished()', true, false);
    if (phase !== 'execution' || !running) throw new Error('Cannot call onTestFinished() outside of a test. It cannot be called inside describe() or in the test file itself.');
    running.finished.push({ name: 'onTestFinished', callback: parsed.callback, timeout: parsed.timeout, hasDone: parsed.callback.length >= 1 });
  }
  function setDefaultTimeout(milliseconds) {
    if (typeof milliseconds !== 'number') throw new Error('setTimeout() expects a number (milliseconds)');
    defaultTimeout = toCount(milliseconds);
  }

  // ---- Execution ----
  async function call(callback, hasDone) {
    if (!hasDone) {
      await callback();
      return;
    }
    let returned;
    const finished = new Promise((resolve, reject) => {
      returned = callback(error => { if (isMissing(error)) resolve(); else reject(error); });
    });
    await Promise.all([finished, returned]);
  }
  /** Runs a test or hook. Settles early at its time limit, or when an error that nobody caught ends the test. */
  async function invoke(entry, isHook) {
    const limit = entry.timeout === undefined ? defaultTimeout : entry.timeout;
    const contenders = [call(entry.callback, entry.hasDone)];
    if (running) contenders.push(running.interrupted);
    if (limit === 0) return Promise.race(contenders);
    let timer;
    contenders.push(new Promise((_, reject) => {
      timer = setTimeout(() => {
        reject(new TimeLimit(entry, isHook, limit));
        host.stopWaiting();
      }, limit);
    }));
    try {
      return await Promise.race(contenders);
    } finally {
      clearTimeout(timer);
    }
  }
  const advice = who => `If a done callback was not intended, remove the last parameter from the ${who} callback function`;
  /** Not an error of the test's own: only its line in the report mentions it. */
  class TimeLimit extends Error {
    constructor(entry, isHook, limit) {
      const text = isHook ? 'a beforeEach/afterEach hook timed out' : `this test timed out after ${limit}ms`;
      super(text);
      this.note = entry.hasDone
        ? [`${text}${isHook ? '' : ','} before its done callback was called.`, advice(isHook ? 'hook' : 'test')]
        : [`${text}${isHook ? ' for this test' : ''}.`];
    }
  }

  const fullName = entry => {
    const names = [];
    for (let at = entry; at; at = at.parent) if (at.name !== undefined) names.unshift(at.name);
    return names;
  };
  /** Where the groups around a test start, outermost first. */
  function groupLines(entry) {
    const lines = [];
    for (let at = entry.parent; at; at = at.parent) if (at.name !== undefined) lines.unshift(at.line);
    return lines;
  }
  const containsOnly = scope => scope.entries.some(entry => entry.config.only || (entry.isScope && containsOnly(entry)));

  /** Marks what will run; hooks of a scope with nothing to run stay quiet. */
  function select(scope, included, inherited, stats) {
    // `describe.only` with `.only` inside narrows down to the inner ones.
    const insideOnly = !containsOnly(scope) && (included || Boolean(scope.config.only));
    scope.mode = inherited === 'skip' || inherited === 'todo' ? inherited : scope.config.mode;
    for (const entry of scope.entries) {
      if (entry.isScope) select(entry, insideOnly, scope.mode, stats);
      else if (insideOnly || entry.config.only) {
        entry.mode = scope.mode === 'skip' || scope.mode === 'todo' ? scope.mode : entry.config.mode;
        entry.selected = !nameFilter || nameFilter.test(fullName(entry).join(' '));
        if (!entry.selected) stats.filtered++;
      }
      if (entry.selected) scope.selected = true;
    }
  }

  /** Takes an error that reached the event loop. False leaves it to the program's own listeners. */
  function capture(error) {
    if (!report || (phase === 'collection' && root.entries.length === 0)) return false;
    if (running) running.interrupt(error);
    else report.unhandled(error);
    return true;
  }

  async function attempt(test, hooks) {
    const errors = [];
    const fail = error => {
      errors.push(error);
      if (!(error instanceof TimeLimit) && test.mode !== 'failing' && test.mode !== 'todo') report.error(error);
    };
    const guard = async (entry, isHook) => {
      try {
        await invoke(entry, isHook);
        return true;
      } catch (error) {
        // An interruption ends whatever runs now, and what follows starts afresh.
        running.arm();
        fail(error);
        return false;
      }
    };
    running = {
      finished: [],
      arm() {
        this.interrupted = new Promise((_, reject) => { this.interrupt = reject; });
        this.interrupted.catch(() => {});
      },
    };
    running.arm();
    host.begin(fullName(test).join(' '));
    try {
      let ready = true;
      for (const entry of hooks.before) if (!(ready = await guard(entry, true))) break;
      if (ready) await guard(test, false);
      for (const entry of hooks.after) await guard(entry, true);
      for (const entry of running.finished) await guard(entry, true);
      if (errors.length === 0) {
        try {
          host.verify();
        } catch (error) {
          fail(error);
        }
      }
    } finally {
      host.end();
      running = null;
    }
    return errors;
  }

  const describeError = error => {
    if (error && typeof error === 'object' && error.stack) return String(error.stack);
    return typeof error === 'string' ? error : globalThis.Bun.inspect(error);
  };
  const forJunit = error => {
    if (error instanceof TimeLimit) return { type: 'TimeoutError', message: 'test timed out' };
    const isError = error !== null && typeof error === 'object' && 'message' in error;
    return { type: isError ? String(error.name || 'Error') : 'Error', message: isError ? String(error.message) : typeof error === 'object' ? '' : String(error), text: `${describeError(error)}\n` };
  };
  const passedAnyway = kind => [`this test is marked as ${kind === 'todo' ? 'todo but passes' : 'failing but it passed'}.`, `Remove \`.${kind}\` if tested behavior now works`];

  async function run(options, reporter) {
    report = reporter;
    const started = Date.now();
    const clock = () => host.now();
    const stats = { pass: 0, fail: 0, skip: 0, todo: 0, filtered: 0, bailed: false, durationMs: 0, cases: [] };
    if (typeof options.timeout === 'number') defaultTimeout = options.timeout;
    if (options.retry) defaultRetry = options.retry;
    if (options.testNamePattern) nameFilter = new RegExp(options.testNamePattern);
    const bail = Number(options.bail) || 0;

    /** `result` is what the report wants to know beyond the outcome. */
    const record = (names, status, elapsed, result = {}) => {
      stats[status]++;
      const { errors = [], note } = result;
      const item = { classname: names.slice(0, -1).join(' > ') || 'root', name: names[names.length - 1], status, durationMs: elapsed };
      if (status === 'fail') item.error = [...(note ? [note.join(' ')] : []), ...errors.filter(error => !(error instanceof TimeLimit)).map(describeError)].join('\n');
      stats.cases.push(item);
      const error = status !== 'fail' ? undefined : errors.length > 0 ? forJunit(errors[0]) : { type: 'AssertionError', message: note[0] };
      report.test({ status, names, elapsed, assertions: 0, ...result, error });
      if (status === 'fail' && bail > 0 && report.totals.fail >= bail) stats.bailed = true;
    };
    const noteOf = errors => {
      const limit = errors.find(error => error instanceof TimeLimit);
      return limit && limit.note;
    };

    const collect = async scope => {
      const bodies = scope.bodies.splice(0);
      for (const { scope: child, callback } of bodies) {
        active = child;
        try {
          await callback();
        } catch (error) {
          // Bun runs nothing of a group that did not load.
          child.entries.length = child.bodies.length = 0;
          for (const name of ['beforeAll', 'afterAll', 'beforeEach', 'afterEach']) child[name].length = 0;
          report.unhandled(error);
        }
        await collect(child);
      }
      active = root;
    };
    await collect(root);
    phase = 'execution';

    if (options.randomize) {
      let state = (options.seed >>> 0) || 1;
      const random = () => {
        state ^= state << 13; state ^= state >>> 17; state ^= state << 5;
        return state >>> 0;
      };
      const shuffle = scope => {
        for (let i = scope.entries.length - 1; i > 0; i--) {
          const other = random() % (i + 1);
          [scope.entries[i], scope.entries[other]] = [scope.entries[other], scope.entries[i]];
        }
        scope.entries.forEach(entry => { if (entry.isScope) shuffle(entry); });
      };
      shuffle(root);
    }
    select(root, !containsOnly(root), undefined, stats);
    report.totals.filtered += stats.filtered;

    const runTest = async (test, hooks) => {
      const names = fullName(test);
      const isTodo = test.mode === 'todo';
      if (test.mode === 'skip' || (isTodo && (!options.todo || !test.callback))) {
        record(names, test.mode, 0, { line: test.line, groupLines: groupLines(test) });
        return;
      }
      const begin = clock();
      const retries = test.retry === undefined ? defaultRetry : test.retry;
      const rounds = 1 + (test.repeats || retries);
      let errors = [];
      let assertions = 0;
      let round = 0;
      for (; round < rounds; round++) {
        errors = await attempt(test, hooks);
        assertions += host.assertions();
        const succeeded = test.mode === 'failing' ? errors.length > 0 : errors.length === 0;
        if (test.repeats ? !succeeded : succeeded) break;
      }
      const shown = Math.min(round + 1, rounds);
      const result = { attempt: test.repeats ? 1 : shown, repeat: test.repeats ? shown : 1, assertions, line: test.line, groupLines: groupLines(test), errors };
      const elapsed = clock() - begin;
      if (test.mode === 'failing') {
        if (errors.length > 0) record(names, 'pass', elapsed, result);
        else record(names, 'fail', elapsed, { ...result, note: passedAnyway('failing') });
      } else if (isTodo) {
        if (errors.length > 0) record(names, 'todo', elapsed, result);
        else record(names, 'fail', elapsed, { ...result, note: passedAnyway('todo') });
      } else record(names, errors.length > 0 ? 'fail' : 'pass', elapsed, { ...result, note: noteOf(errors) });
      // Let timers and I/O of finished tests run between batches.
      if (typeof setImmediate === 'function' && ((stats.pass + stats.fail) & 7) === 7) await new Promise(resolve => setImmediate(resolve));
    };

    const runScope = async (scope, hooks) => {
      if (!scope.selected || stats.bailed) return;
      const own = { before: [...hooks.before, ...scope.beforeEach], after: [...scope.afterEach, ...hooks.after] };
      const runHook = async entry => {
        const begin = clock();
        try {
          await invoke(entry, true);
          return true;
        } catch (error) {
          if (!(error instanceof TimeLimit)) report.error(error);
          record([...fullName(scope), '(unnamed)'], 'fail', clock() - begin, { errors: [error], note: noteOf([error]) });
          return false;
        }
      };
      let ready = true;
      for (const entry of scope.beforeAll) if (!(ready = await runHook(entry))) break;
      if (ready) {
        for (const entry of scope.entries) {
          if (stats.bailed) break;
          if (entry.isScope) await runScope(entry, own);
          else if (entry.selected) await runTest(entry, own);
        }
      }
      for (const entry of scope.afterAll) await runHook(entry);
    };
    await runScope(root, { before: [], after: [] });
    phase = 'done';
    stats.durationMs = Date.now() - started;
    return stats;
  }

  return {
    test: createFunction('test', {}, null, ''),
    describe: createFunction('describe', {}, null, ''),
    // For node:test, which has no CI rule about `only`.
    testWith: config => createFunction('test', config, null, ''),
    beforeAll: hook('beforeAll'), afterAll: hook('afterAll'), beforeEach: hook('beforeEach'), afterEach: hook('afterEach'),
    onTestFinished, setDefaultTimeout, run, capture,
    /** Comes before the test file loads, so that the errors of its loading are ours. */
    listen(reporter) { report = reporter; },
    isRunning: () => phase === 'execution',
  };
};
