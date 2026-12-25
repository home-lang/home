// `bun:test`: tests, mocks and fake timers around the matchers of tool_expect.js.
// Only activates when globalThis.__home_tool_test_mode === true so `home-tool run` preserves
// the strict `{ mock, spyOn }` function-mocks profile contract verbatim.
globalThis.__home_tool_bun_test_factory = function(baseMocks, inspection) {
  'use strict';
  const { types } = inspection;

  const runnerTimers = { setTimeout: globalThis.setTimeout, clearTimeout: globalThis.clearTimeout, setImmediate: globalThis.setImmediate };
  const runnerFactory = globalThis.__home_tool_test_runner_factory;
  delete globalThis.__home_tool_test_runner_factory;
  const snapshotsFactory = globalThis.__home_tool_snapshots_factory;
  delete globalThis.__home_tool_snapshots_factory;
  const diffFactory = globalThis.__home_tool_text_diff_factory;
  delete globalThis.__home_tool_text_diff_factory;
  const expectFactory = globalThis.__home_tool_expect_factory;
  delete globalThis.__home_tool_expect_factory;
  const environment = name => (globalThis.process && globalThis.process.env && globalThis.process.env[name]) || '';
  const isCI = () => {
    const value = environment('CI');
    if (value !== '') return !/^(?:false|0)$/i.test(value);
    return ['BUILD_ID', 'BUILD_NUMBER', 'CI_APP_ID', 'CI_BUILD_ID', 'CI_BUILD_NUMBER', 'CI_NAME', 'CONTINUOUS_INTEGRATION', 'GITHUB_ACTIONS', 'RUN_ID']
      .some(name => environment(name) !== '');
  };

  // ---- Bun .snap v1 snapshot engine ----
  let currentTestSnapBase = '';
  let currentTestFilePath = '';

  function getFsAndPath() {
    const builtins = globalThis.__home_tool_builtins;
    if (builtins && (builtins['node:fs'] || builtins.fs) && (builtins['node:path'] || builtins.path)) {
      return { fs: builtins['node:fs'] || builtins.fs, path: builtins['node:path'] || builtins.path };
    }
    const req = (globalThis.Home && typeof globalThis.Home.require === 'function')
      ? globalThis.Home.require
      : (typeof globalThis.require === 'function' ? globalThis.require : null);
    if (req) {
      try {
        return { fs: req('node:fs'), path: req('node:path') };
      } catch {}
    }
    return { fs: null, path: null };
  }

  /** The first caller outside the runtime, whose own frames never show. */
  function callSite() {
    for (const line of String(new Error().stack || '').split('\n').slice(1)) {
      const found = /^at (?:.* \()?(\/.*?):(\d+):(\d+)\)?$/.exec(line.trim());
      if (found) return { file: found[1], line: Number(found[2]), column: Number(found[3]) };
    }
    return null;
  }
  let updateSnapshots = false;
  const snapshots = snapshotsFactory({
    types,
    asymmetric: value => matching.shown(value),
    isCI,
    modules: getFsAndPath,
    update: () => updateSnapshots,
    testFile: () => currentTestFilePath,
    diff: (expected, received) => texts.diff(expected, received),
  });

  // Taken now, because tests may fake the clock.
  const clock = globalThis.performance;
  const monotonic = clock.now.bind(clock);

  const { Buffer } = globalThis;
  const colors = () => inspection.enableColors(2);
  const isAgent = () => {
    const agent = environment('AGENT');
    if (agent !== '') return agent === '1';
    return /^(?:1|true)$/.test(environment('CLAUDECODE')) || environment('REPL_ID') !== '';
  };
  const texts = diffFactory({
    now: monotonic,
    colors,
    isAgent,
    byteLength: text => Buffer.byteLength(text),
    truncate(text, context) {
      const bytes = Buffer.from(text);
      return [bytes.subarray(0, context).toString(), bytes.length - 2 * context, bytes.subarray(bytes.length - context).toString()];
    },
  });

  let assertionCount = 0;
  let countedAssertions = 0;
  let expectedAssertionCount = null;
  let requireAtLeastOneAssertion = false;
  const matching = expectFactory({
    types,
    colors,
    callSite,
    diff: texts.diff,
    show: value => inspection.inspect(value),
    format: value => snapshots.format(value),
    compareBytes: (a, b) => Buffer.compare(a, b) === 0,
    promiseState: inspection.promiseState,
    weakMapSize: value => inspection.weakSize(value),
    snapshots: () => snapshots,
    testName: () => currentTestSnapBase,
    count() { assertionCount++; },
    // Marks the rejection as handled, however long it takes.
    waitFor(promise) { Promise.prototype.then.call(promise, () => {}, () => {}); inspection.hooks.waitForPromise?.(promise); },
    isMissingFile(value) {
      const { path } = inspection.hooks.fileRef?.(value) || {};
      return typeof path === 'string' && !getFsAndPath().fs.existsSync(path);
    },
    expectAssertions(count) {
      if (count === null) requireAtLeastOneAssertion = true;
      else expectedAssertionCount = count;
    },
  });
  const { expect } = matching;
  inspection.hooks.matcher = value => matching.shown(value);

  // No line of the test is to blame for these.
  function assertionError(message) {
    const error = new Error(message);
    error.name = 'AssertionError';
    error.stack = `AssertionError: ${message}`;
    return error;
  }
  const runner = runnerFactory({
    timers: runnerTimers,
    isCI,
    line() {
      const at = callSite();
      return at === null ? 0 : at.line;
    },
    now: monotonic,
    /** How often `expect` ran since the last time this was asked. */
    assertions() {
      const count = countedAssertions + assertionCount;
      countedAssertions = assertionCount = 0;
      return count;
    },
    begin(name) {
      countedAssertions += assertionCount;
      assertionCount = 0;
      expectedAssertionCount = null;
      requireAtLeastOneAssertion = false;
      currentTestSnapBase = name;
    },
    // Lets go of a matcher that blocks the test while waiting for a promise.
    stopWaiting() { inspection.hooks.stopWaiting?.(); },
    verify() {
      if (expectedAssertionCount !== null && assertionCount !== expectedAssertionCount) {
        const plural = count => `${count} assertion${count === 1 ? '' : 's'}`;
        throw assertionError(`expected ${plural(expectedAssertionCount)}, but test ended with ${plural(assertionCount)}`);
      }
      if (requireAtLeastOneAssertion && assertionCount === 0) {
        throw assertionError('received 0 assertions, but expected at least one assertion to be called');
      }
    },
    end() { currentTestSnapBase = ''; },
  });
  const { test, describe, beforeAll, afterAll, beforeEach, afterEach, onTestFinished, setDefaultTimeout } = runner;
  const it = test;
  const xtest = test.skip;
  const xit = test.skip;
  const xdescribe = describe.skip;

  async function runAllTests(options, report) {
    currentTestFilePath = process.argv[1] || '';
    updateSnapshots = Boolean(options.updateSnapshots);
    const stats = await runner.run(options, report);
    const written = snapshots.finish();
    for (const kind of Object.keys(written)) report.totals.snapshots[kind] += written[kind];
    return stats;
  }
  runAllTests.listen = report => {
    runner.listen(report);
    process.__homeUncaught.capture = runner.capture;
  };

  const wrappedMock = baseMocks.mock;
  function resolveMockCallerPath() {
    const at = callSite();
    return at === null ? process.argv[1] || '' : at.file;
  }

  wrappedMock.module = function mockModule(specifier, factory) {
    if (typeof Home === 'undefined' || typeof Home.mockModule !== 'function') {
      throw new Error('Home.mockModule is unavailable in this runtime');
    }
    return Home.mockModule(specifier, resolveMockCallerPath(), factory);
  };
  // ---- Fake Timers (jest.useFakeTimers / vi.useFakeTimers) ----
  let fakeTimersActive = false;
  let fakeNow = Date.now();
  let nextFakeId = 1;
  const fakeQueue = new Map();
  const realTimers = {
    setTimeout: globalThis.setTimeout,
    clearTimeout: globalThis.clearTimeout,
    setInterval: globalThis.setInterval,
    clearInterval: globalThis.clearInterval,
    setImmediate: globalThis.setImmediate,
    clearImmediate: globalThis.clearImmediate,
    Date: globalThis.Date,
    performanceNow: globalThis.performance && globalThis.performance.now ? globalThis.performance.now.bind(globalThis.performance) : null,
  };
  let fakePerfStart = 0;

  function FakeDate(...args) {
    if (!(this instanceof FakeDate)) return new realTimers.Date(fakeNow).toString();
    if (args.length === 0) return new realTimers.Date(fakeNow);
    return new realTimers.Date(...args);
  }
  FakeDate.prototype = realTimers.Date.prototype;
  FakeDate.now = () => fakeNow;
  FakeDate.parse = realTimers.Date.parse;
  FakeDate.UTC = realTimers.Date.UTC;
  Object.setPrototypeOf(FakeDate, realTimers.Date);

  function scheduleFake(fn, delay, interval, args) {
    const id = nextFakeId++;
    const ms = Math.max(0, Number(delay) || 0);
    const entry = { id, fn, delay: ms, runAt: fakeNow + ms, interval: interval ? Math.max(1, ms) : 0, args, refed: true };
    fakeQueue.set(id, entry);
    const handle = {
      _id: id,
      ref() { entry.refed = true; return handle; },
      unref() { entry.refed = false; return handle; },
      hasRef() { return entry.refed; },
      refresh() { entry.runAt = fakeNow + entry.delay; fakeQueue.set(id, entry); return handle; },
      [Symbol.toPrimitive]() { return id; },
    };
    return handle;
  }
  function clearFake(idOrHandle) {
    if (idOrHandle && typeof idOrHandle === 'object' && typeof idOrHandle._id === 'number') {
      fakeQueue.delete(idOrHandle._id);
    } else {
      fakeQueue.delete(idOrHandle);
    }
  }
  function nextDueTimer(limitTime) {
    let best = null;
    for (const t of fakeQueue.values()) {
      if (t.runAt <= limitTime && (!best || t.runAt < best.runAt || (t.runAt === best.runAt && t.id < best.id))) {
        best = t;
      }
    }
    return best;
  }
  function runFakeTimer(t) {
    fakeNow = t.runAt;
    if (t.interval > 0) {
      t.runAt = fakeNow + t.interval;
    } else {
      fakeQueue.delete(t.id);
    }
    if (typeof t.fn === 'function') t.fn(...t.args);
  }

  const jestApi = {
    fn: wrappedMock,
    mock: wrappedMock.module,
    spyOn: baseMocks.spyOn,
    clearAllMocks: wrappedMock.clearAllMocks,
    resetAllMocks: wrappedMock.resetAllMocks,
    restoreAllMocks: wrappedMock.restore,
    setTimeout: setDefaultTimeout,
    useFakeTimers(opts) {
      if (fakeTimersActive) jestApi.useRealTimers();
      fakeTimersActive = true;
      fakeQueue.clear();
      const nowOpt = opts && opts.now !== undefined ? opts.now : realTimers.Date.now();
      fakeNow = nowOpt instanceof realTimers.Date ? nowOpt.getTime() : Number(nowOpt);
      fakePerfStart = fakeNow;
      globalThis.Date = FakeDate;
      globalThis.setTimeout = (fn, delay = 0, ...args) => scheduleFake(fn, delay, false, args);
      globalThis.clearTimeout = clearFake;
      globalThis.setInterval = (fn, delay = 0, ...args) => scheduleFake(fn, delay, true, args);
      globalThis.clearInterval = clearFake;
      globalThis.setImmediate = (fn, ...args) => scheduleFake(fn, 0, false, args);
      globalThis.clearImmediate = clearFake;
      if (globalThis.performance) globalThis.performance.now = () => fakeNow - fakePerfStart;
      return jestApi;
    },
    useRealTimers() {
      if (!fakeTimersActive) return jestApi;
      fakeTimersActive = false;
      fakeQueue.clear();
      globalThis.Date = realTimers.Date;
      globalThis.setTimeout = realTimers.setTimeout;
      globalThis.clearTimeout = realTimers.clearTimeout;
      globalThis.setInterval = realTimers.setInterval;
      globalThis.clearInterval = realTimers.clearInterval;
      globalThis.setImmediate = realTimers.setImmediate;
      globalThis.clearImmediate = realTimers.clearImmediate;
      if (globalThis.performance && realTimers.performanceNow) globalThis.performance.now = realTimers.performanceNow;
      return jestApi;
    },
    isFakeTimers() { return fakeTimersActive; },
    setSystemTime(now) {
      const val = now === undefined ? realTimers.Date.now() : (now instanceof realTimers.Date ? now.getTime() : Number(now));
      fakeNow = val;
      if (!fakeTimersActive) {
        globalThis.Date = FakeDate;
      }
      return jestApi;
    },
    getRealSystemTime() { return realTimers.Date.now(); },
    now() { return fakeTimersActive ? fakeNow : realTimers.Date.now(); },
    getTimerCount() { return fakeQueue.size; },
    clearAllTimers() { fakeQueue.clear(); return jestApi; },
    advanceTimersByTime(ms) {
      const target = fakeNow + Number(ms || 0);
      let steps = 0;
      while (steps++ < 100000) {
        const next = nextDueTimer(target);
        if (!next) break;
        runFakeTimer(next);
      }
      fakeNow = target;
      return jestApi;
    },
    async advanceTimersByTimeAsync(ms) {
      const target = fakeNow + Number(ms || 0);
      let steps = 0;
      while (steps++ < 100000) {
        await Promise.resolve();
        const next = nextDueTimer(target);
        if (!next) break;
        runFakeTimer(next);
        await Promise.resolve();
      }
      fakeNow = target;
      return jestApi;
    },
    advanceTimersToNextTimer(steps = 1) {
      for (let i = 0; i < steps; i++) {
        const next = nextDueTimer(Infinity);
        if (!next) break;
        runFakeTimer(next);
      }
      return jestApi;
    },
    runAllTimers() {
      let steps = 0;
      while (fakeQueue.size > 0 && steps++ < 100000) {
        const next = nextDueTimer(Infinity);
        if (!next) break;
        runFakeTimer(next);
      }
      return jestApi;
    },
    runOnlyPendingTimers() {
      const snapIds = new Set(fakeQueue.keys());
      let steps = 0;
      while (steps++ < 100000) {
        let best = null;
        for (const t of fakeQueue.values()) {
          if (snapIds.has(t.id) && (!best || t.runAt < best.runAt || (t.runAt === best.runAt && t.id < best.id))) best = t;
        }
        if (!best) break;
        snapIds.delete(best.id);
        runFakeTimer(best);
      }
      return jestApi;
    },
  };

  // node:test compatibility adapter (active in test mode).
  const onlyNodeTest = runner.testWith({ only: true });
  function nodeTest(name, optsOrFn, maybeFn) {
    let fn = typeof optsOrFn === 'function' ? optsOrFn : maybeFn;
    const opts = typeof optsOrFn === 'object' && optsOrFn !== null ? optsOrFn : {};
    if (typeof name === 'function') { fn = name; name = fn.name || 'anonymous'; }
    const chosen = opts.skip || typeof fn !== 'function' ? 'skip' : opts.todo ? 'todo' : null;
    if (chosen !== null && !runner.isRunning()) {
      test[chosen](String(name), () => {});
      return Promise.resolve();
    }
    if (chosen !== null) return Promise.resolve();
    const body = async () => {
      const ctx = {
        name: String(name),
        skip() {},
        todo() {},
        diagnostic() {},
        mock: { fn: wrappedMock, method: baseMocks.spyOn },
        async test(subName, subOptsOrFn, subMaybeFn) {
          const subFn = typeof subOptsOrFn === 'function' ? subOptsOrFn : subMaybeFn;
          const subOpts = typeof subOptsOrFn === 'object' && subOptsOrFn !== null ? subOptsOrFn : {};
          if (subOpts.skip || subOpts.todo || typeof subFn !== 'function') return;
          await subFn(ctx);
        },
      };
      if (fn.length >= 2) {
        await new Promise((resolve, reject) => {
          const done = err => err ? reject(err) : resolve();
          try {
            const r = fn(ctx, done);
            if (r && typeof r.then === 'function') r.then(() => done(), done);
          } catch (e) { done(e); }
        });
      } else {
        await fn(ctx);
      }
    };
    // A test started by a running test belongs to it.
    if (runner.isRunning()) return body();
    // node:test has no default time limit.
    const timeout = typeof opts.timeout === 'number' && Number.isFinite(opts.timeout) ? opts.timeout : 0;
    (opts.only ? onlyNodeTest : test)(String(name), body, timeout);
    return Promise.resolve();
  }
  nodeTest.skip = test.skip;
  nodeTest.only = (name, options, fn) => nodeTest(name, { ...(typeof options === 'object' ? options : {}), only: true }, typeof options === 'function' ? options : fn);
  nodeTest.todo = test.todo;
  nodeTest.describe = describe;
  nodeTest.suite = describe;
  nodeTest.it = nodeTest;
  nodeTest.before = beforeAll;
  nodeTest.after = afterAll;
  nodeTest.beforeEach = beforeEach;
  nodeTest.afterEach = afterEach;
  nodeTest.mock = { fn: wrappedMock, method: baseMocks.spyOn, restoreAll: wrappedMock.restore };
  nodeTest.test = nodeTest;
  nodeTest.default = nodeTest;

  // Compile-time type assertion helper (runtime no-op chainable proxy)
  const expectTypeOfProxy = new Proxy(function expectTypeOf() { return expectTypeOfProxy; }, {
    get(_target, prop) {
      if (prop === 'then') return undefined;
      return expectTypeOfProxy;
    },
    apply() { return expectTypeOfProxy; },
  });
  function expectTypeOf() { return expectTypeOfProxy; }
  if (typeof globalThis.expectTypeOf !== 'function') globalThis.expectTypeOf = expectTypeOf;

  return {
    mock: wrappedMock,
    spyOn: baseMocks.spyOn,
    jest: jestApi,
    vi: jestApi,
    describe,
    xdescribe,
    test,
    xtest,
    it,
    xit,
    expect,
    expectTypeOf,
    beforeAll,
    afterAll,
    beforeEach,
    afterEach,
    onTestFinished,
    setDefaultTimeout,
    setSystemTime: jestApi.setSystemTime,
    __nodeTest: nodeTest,
    __runAllTests: runAllTests,
  };
};
