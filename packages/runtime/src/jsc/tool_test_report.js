// What `home test` prints, after Bun's CommandLineReporter and its summary in
// test_command.zig. Every file runs in a context of its own, so the totals are
// plain data that the runner carries from one to the next.
// eslint-disable-next-line no-unused-vars
const __homeTestReport = (() => {
  const { stdout, stderr } = process;
  const env = process.env;
  const forced = env.FORCE_COLOR;
  const colors = forced !== undefined && forced !== '0' && forced !== 'false'
    || !(env.NO_COLOR !== undefined && !['', '0', 'false'].includes(env.NO_COLOR)) && Boolean(stderr.isTTY);
  // Tests may replace these.
  const writeError = stderr.write.bind(stderr);
  const { inspect } = globalThis.Bun;
  const now = Date.now.bind(Date);
  const isError = Error.isError || (value => value instanceof Error);

  const codes = { reset: 0, bold: 1, dim: 2, red: 31, green: 32, yellow: 33, blue: 34, magenta: 35 };
  const paint = (names, text) => colors ? `\x1b[0m${names.split(' ').map(name => `\x1b[${codes[name]}m`).join('')}${text}\x1b[0m` : text;
  const plural = (count, word) => `${count} ${word}${count === 1 ? '' : 's'}`;

  const empty = () => ({
    pass: 0, fail: 0, skip: 0, todo: 0, filtered: 0, errors: 0, expects: 0, files: 0, bailed: false,
    snapshots: { passed: 0, added: 0, failed: 0 }, repeated: { skip: '', todo: '', fail: '' }, suites: [],
  });

  // An AI agent gets the failures only.
  const forAgent = () => env.AGENT !== undefined ? env.AGENT === '1' : env.CLAUDECODE === '1' || env.CLAUDECODE === 'true' || Boolean(env.REPL_ID);

  const time = milliseconds => `[${milliseconds.toFixed(2)}ms]`;
  const total = milliseconds => milliseconds <= 1500 ? time(milliseconds) : `[${(milliseconds / 1000).toFixed(2)}s]`;

  /** A thrown value the way Bun shows an uncaught one. */
  function thrownText(error) {
    if (isError(error)) return `${inspect(error, { colors }).trimEnd()}\n`;
    if (error !== null && (typeof error === 'object' || typeof error === 'function')) return `${paint('red', 'error')}\n${inspect(error, { colors })}\n`;
    return `${paint('red', 'error')}: ${paint('bold', String(error))}\n`;
  }

  /** The report on one file. `totals` grows as its tests end. */
  function forFile(options, totals, file) {
    const { title, run, runs } = file;
    const dots = options.reporter === 'dots';
    const quiet = Boolean(options.onlyFailures) || forAgent();
    let titled = false;
    let dotted = false;
    const suite = { file: title, cases: [] };
    if (!run || run === 1) totals.files++;
    if (options.reporter === 'junit') totals.suites.push(suite);

    function announce() {
      if (titled) return;
      titled = true;
      writeError(`\n${title}:${runs > 1 ? ` ${paint('dim', `(run #${run})`)}` : ''}\n`);
    }
    function beforePrint() {
      if (dotted) writeError('\n');
      dotted = false;
      announce();
    }
    if (!dots && !quiet) announce();

    const labels = {
      pass: ['green', '✓', '(pass)'], fail: ['red', '✗', '(fail)'],
      skip: ['yellow', '»', '(skip)'], todo: ['magenta', '✎', '(todo)'],
    };
    return {
      totals,
      wantsLines: options.reporter === 'junit',
      error(error) {
        beforePrint();
        writeError(thrownText(error));
      },
      /** An error of no test in particular. */
      unhandled(error) {
        beforePrint();
        totals.errors++;
        writeError(`\n${paint('red', '# Unhandled error')} ${paint('dim', 'between tests')}\n${paint('dim', '-------------------------------')}\n${thrownText(error)}${paint('dim', '-------------------------------')}\n\n`);
      },
      test({ status, names, attempt, repeat, elapsed, note, assertions, error, line, groupLines = [] }) {
        totals[status]++;
        totals.expects += assertions;
        suite.cases.push({ status, names, elapsed, assertions, error, line, groupLines });
        const [color, symbol, word] = labels[status];
        if (dots && status !== 'fail') {
          writeError(paint(color, '.'));
          dotted = true;
          return;
        }
        if (quiet && status !== 'fail') return;
        beforePrint();
        const name = names[names.length - 1];
        const scopes = names.slice(0, -1).filter(scope => scope !== '');
        const faint = status === 'skip' || (status === 'todo' && !options.todo);
        let text = paint(color, colors ? symbol : word);
        for (const scope of scopes) text += ` ${paint(faint ? 'dim' : 'reset', scope)}${paint('dim', ' >')}`;
        text += ` ${paint(faint ? 'dim' : 'bold', name)}`;
        if (attempt > 1) text += ` ${paint('dim', `(attempt ${attempt})`)}`;
        if (repeat > 1) text += ` ${paint('dim', `(run ${repeat})`)}`;
        if (elapsed > 0.01) text += ` ${paint(elapsed > 8000 ? 'yellow' : 'dim', time(elapsed))}`;
        text += '\n';
        if (note) text += `  ${paint('dim', '^')} ${paint('red', note[0])}${note[1] ? ` ${paint('dim', note[1])}` : ''}\n`;
        writeError(text);
        if (!dots && !quiet && status !== 'pass') totals.repeated[status] += text;
      },
    };
  }

  // ---- JUnit ----
  const escapeXml = text => String(text).replace(/[<>&"'\n\r\t]/g, ch => ({ '<': '&lt;', '>': '&gt;', '&': '&amp;', '"': '&quot;', "'": '&apos;', '\n': '&#10;', '\r': '&#13;', '\t': '&#9;' })[ch])
    // eslint-disable-next-line no-control-regex
    .replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f]/g, '');
  const seconds = milliseconds => String(Number((milliseconds / 1000).toFixed(6)));
  function measure(cases) {
    const sum = pick => cases.reduce((all, each) => all + pick(each), 0);
    return `tests="${cases.length}" assertions="${sum(each => each.assertions)}" failures="${sum(each => each.status === 'fail' ? 1 : 0)}" skipped="${sum(each => each.status === 'skip' || each.status === 'todo' ? 1 : 0)}" time="${seconds(sum(each => each.elapsed))}"`;
  }
  function junit(suites, elapsed) {
    const host = escapeXml(require('node:os').hostname());
    const all = suites.flatMap(suite => suite.cases);
    let xml = `<?xml version="1.0" encoding="UTF-8"?>\n<testsuites name="bun test" ${measure(all).replace(/time="[^"]*"/, `time="${seconds(elapsed)}"`)}>\n`;
    const place = (file, line) => ` file="${escapeXml(file)}"${line ? ` line="${line}"` : ''}`;
    const write = (cases, depth, file) => {
      const pad = '  '.repeat(depth + 2);
      for (let i = 0; i < cases.length;) {
        const each = cases[i];
        if (each.names.length - 1 > depth) {
          const scope = each.names[depth];
          let end = i + 1;
          while (end < cases.length && cases[end].names.length - 1 > depth && cases[end].names[depth] === scope) end++;
          const inner = cases.slice(i, end);
          xml += `${pad}<testsuite name="${escapeXml(scope)}"${place(file, each.groupLines[depth])} ${measure(inner)} hostname="${host}">\n`;
          write(inner, depth + 1, file);
          xml += `${pad}</testsuite>\n`;
          i = end;
          continue;
        }
        xml += `${pad}<testcase name="${escapeXml(each.names[depth])}" classname="${escapeXml(each.names.slice(0, -1).reverse().join(' > '))}" time="${seconds(each.elapsed)}"${place(file, each.line)} assertions="${each.assertions}"`;
        if (each.status === 'pass') xml += ' />\n';
        else {
          let inside = '<skipped />';
          if (each.status === 'fail') {
            const { type, message, text } = each.error;
            inside = `<failure type="${escapeXml(type)}"${message ? ` message="${escapeXml(message)}"` : ''}${text === undefined ? ' />' : `>${escapeXml(text)}</failure>`}`;
          }
          xml += `>\n${pad}  ${inside}\n${pad}</testcase>\n`;
        }
        i++;
      }
    };
    for (const { file, cases } of suites) {
      xml += `  <testsuite name="${escapeXml(file)}"${place(file)} ${measure(cases)} hostname="${host}">\n`;
      write(cases, 0, file);
      xml += '  </testsuite>\n';
    }
    return `${xml}</testsuites>\n`;
  }

  /** Prints the end of the report and returns the exit code. */
  function finish(options, totals) {
    const elapsed = now() - options.startedAt;
    const { pass, fail, skip, todo, filtered, errors, expects, files, snapshots } = totals;
    const count = pass + fail + skip + todo;
    const ran = `Ran ${plural(count, 'test')} across ${plural(files, 'file')}. ${paint('dim', total(elapsed))}`;
    const dots = options.reporter === 'dots';
    if (options.reporter === 'junit') {
      const xml = junit(totals.suites, elapsed);
      if (options.reporterOutfile) require('node:fs').writeFileSync(options.reporterOutfile, xml);
      else stdout.write(xml);
    }
    if (totals.bailed) {
      writeError(`${ran}\nBailed out after ${plural(options.bail, 'failure')}\n`);
      return 1;
    }
    if (pass > 20 && !dots && !options.onlyFailures && !forAgent()) {
      if (skip > 0) writeError(`\n${paint('dim', `${skip} tests skipped:`)}\n${totals.repeated.skip}`);
      if (todo > 0) writeError(`${skip > 0 ? '\n' : ''}\n${paint('dim', `${todo} tests todo:`)}\n${totals.repeated.todo}`);
      if (fail > 0) writeError(`${skip > 0 || todo > 0 ? '\n' : ''}\n${paint('dim', `${fail} tests failed:`)}\n${totals.repeated.fail}`);
    }
    if (filtered > 0 && count === 0 && errors === 0) {
      writeError(`\n${paint('red', 'error')}: regex ${paint('bold', JSON.stringify(options.testNamePattern))} matched 0 tests. Searched ${plural(files, 'file')} (skipping ${plural(filtered, 'test')}) ${paint('dim', total(elapsed))}\n`);
      return options.passWithNoTests ? 0 : 1;
    }
    const pad = dots ? '' : ' ';
    let text = dots ? '\n\n' : '\n';
    if (options.randomize) text += `${pad}--seed=${options.seed}\n`;
    text += `${paint(pass > 0 ? 'green' : 'reset', `${pad}${pass} pass`)}\n`;
    if (skip > 0) text += `${pad}${paint('yellow', `${skip} skip`)}\n`;
    else if (filtered > 0) text += `${pad}${paint('dim', `${filtered} filtered out`)}\n`;
    if (todo > 0) text += `${pad}${paint('magenta', `${todo} todo`)}\n`;
    text += `${paint(fail > 0 ? 'red' : 'dim', `${pad}${fail} fail`)}\n`;
    if (errors > 0) text += `${pad}${paint('red', plural(errors, 'error'))}\n`;
    let showExpects = expects > 0;
    const compared = snapshots.passed + snapshots.added + snapshots.failed;
    if (compared > 0) {
      if (showExpects && snapshots.added === 0 && snapshots.failed === 0) {
        showExpects = false;
        text += `${pad}${compared} snapshots, ${expects} expect() calls\n`;
      } else {
        const parts = [];
        if (snapshots.passed > 0) parts.push(paint('dim', `${snapshots.passed} passed`));
        if (snapshots.added > 0) parts.push(paint('bold', parts.length === 0 ? `+${snapshots.added} added` : `${snapshots.added} added`));
        if (snapshots.failed > 0) parts.push(paint('red', `${snapshots.failed} failed`));
        text += `${paint('dim', 'snapshots:')} ${parts.join(', ')}\n`;
      }
    }
    if (showExpects) text += `${pad}${expects} expect() calls\n`;
    writeError(`${text}${ran}\n`);
    return fail > 0 || errors > 0 ? 1 : 0;
  }

  return { empty, finish, forFile, isError };
})();
