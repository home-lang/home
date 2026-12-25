// Runs one test file and returns the new totals. Follows tool_test_report.js
// and the options, totals and file set by the runner.
(() => {
  const { options, file } = __homeTestInput;
  const totals = __homeTestInput.totals || __homeTestReport.empty();
  const quiesceTestLoop = globalThis.__home_tool_quiesce_test_loop;
  delete globalThis.__home_tool_quiesce_test_loop;
  const runTests = globalThis.__home_tool_run_bun_tests;
  delete globalThis.__home_tool_run_bun_tests;
  const report = __homeTestReport.forFile(options, totals, file);
  const path = process.argv[1];
  let settled = false;
  let check;
  let ready;
  runTests.listen(report);
  try {
    check = Home.startProgram(path, options.preloads || []);
    ready = check.promise;
  } catch (error) {
    ready = Promise.reject(error);
  }
  ready.then(() => runTests(options, report), error => {
    totals.fail++;
    report.unhandled(error);
    return null;
  }).then(stats => {
    settled = true;
    const outFile = options.outcomeFile || process.env.HOME_TEST_OUTCOME_FILE;
    if (stats && outFile) {
      const { pass, fail, skip, todo, filtered, durationMs, cases } = stats;
      require('node:fs').appendFileSync(outFile, `${JSON.stringify({ file: path, pass, fail, skip, todo, filtered, durationMs, cases })}\n`);
    }
    // A script without tests, such as one of Node's, ends when its work does.
    if ((!stats || stats.cases.length > 0) && typeof quiesceTestLoop === 'function') quiesceTestLoop();
  }, error => {
    settled = true;
    report.unhandled(error);
    if (typeof quiesceTestLoop === 'function') quiesceTestLoop();
  });
  return () => {
    if (!settled) {
      if (typeof check === 'function') check();
      throw new Error('Test runner did not settle before exit');
    }
    if (options.bail && totals.fail >= options.bail) totals.bailed = true;
    return JSON.stringify(totals);
  };
})();
