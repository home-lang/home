// `home test`: reads the flags and bunfig.toml, finds the test files, and
// returns the plan as JSON for the runner, which gives each file a fresh
// global. Follows Bun's test_command.zig and cli/test/Scanner.zig.
(() => {
  const fs = require('node:fs');
  const path = require('node:path');
  const fail = message => {
    console.error(`error: ${message}`);
    process.exit(1);
  };

  const input = JSON.parse(process.argv[2]);
  process.stdout.write(`bun test v${Bun.version} (Home)\n`);
  const flags = { preloads: [], conditions: [], envFiles: [], noEnvFile: false };
  const options = { startedAt: Date.now() };
  const filters = [];
  let configPath = input.configPath;
  let noConfig = input.noConfig;

  const unsigned = (value, name) => {
    if (!/^\d+$/.test(value)) fail(`Invalid ${name}: ${JSON.stringify(value)}`);
    return Number(value);
  };
  // Flags whose value is a separate argument unless it is joined with `=`.
  const valued = {
    '--timeout': value => { options.timeout = unsigned(value, 'timeout'); },
    '--rerun-each': value => { options.rerunEach = unsigned(value, 'rerun-each'); },
    '--retry': value => { options.retry = unsigned(value, 'retry'); },
    '--seed': value => { options.seed = unsigned(value, 'seed'); options.randomize = true; },
    '--max-concurrency': value => { unsigned(value, 'max-concurrency'); },
    '--parallel-delay': value => { unsigned(value, 'parallel-delay'); },
    '--test-name-pattern': value => {
      try {
        new RegExp(value);
      } catch {
        fail(`--test-name-pattern expects a valid regular expression but received ${JSON.stringify(value)}`);
      }
      options.testNamePattern = value;
    },
    '--reporter': value => {
      if (value !== 'junit' && value !== 'dots' && value !== 'dot') fail(`unsupported reporter format '${value}'. Available options: 'junit' (for XML test results), 'dots'`);
      options.reporter = value === 'dot' ? 'dots' : value;
    },
    '--reporter-outfile': value => { options.reporterOutfile = value; },
    '--outcome-file': value => { options.outcomeFile = value; },
    '--path-ignore-patterns': value => { (options.pathIgnorePatterns = options.pathIgnorePatterns || []).push(value); },
    '--coverage-reporter': () => {},
    '--coverage-dir': () => {},
    '--shard': value => {
      const match = /^(\d+)\/(\d+)$/.exec(value);
      if (!match) fail(`--shard expects <index>/<count>, e.g. --shard=1/3, got ${JSON.stringify(value)}`);
      const [index, count] = [Number(match[1]), Number(match[2])];
      if (count === 0) fail('--shard count must be greater than 0');
      if (index < 1 || index > count) fail(`--shard index must be between 1 and ${count}, got ${index}`);
      options.shard = { index, count };
    },
    '--preload': value => { flags.preloads.push(value); },
    '--conditions': value => { flags.conditions.push(value); },
    '--env-file': value => { flags.envFiles.push(value); },
    '--tsconfig-override': value => { flags.tsconfig = value; },
    '--cwd': value => {
      try {
        process.chdir(value);
      } catch (error) {
        fail(`${error.code}: Could not change directory to ${JSON.stringify(value)}`);
      }
    },
    '--config': value => { configPath = value; },
  };
  for (const name of ['--define', '--loader', '--drop', '--port', '--title', '--main-fields', '--extension-order', '--external',
    '--jsx-factory', '--jsx-fragment', '--jsx-import-source', '--jsx-runtime', '--unhandled-rejections', '--install', '--inspect-port']) {
    valued[name] = () => {};
  }
  const short = {
    '-t': '--test-name-pattern', '--grep': '--test-name-pattern', '-r': '--preload', '--require': '--preload', '--import': '--preload',
    '-c': '--config', '-d': '--define', '-l': '--loader', '-b': '--bail', '-u': '--update-snapshots', '-e': '--external',
  };
  const switches = {
    '--only-failures': () => { options.onlyFailures = true; },
    '--todo': () => { options.todo = true; },
    '--only': () => { options.only = true; },
    '--pass-with-no-tests': () => { options.passWithNoTests = true; },
    '--update-snapshots': () => { options.updateSnapshots = true; },
    '--randomize': () => { options.randomize = true; },
    '--dots': () => { options.reporter = 'dots'; },
    '--coverage': () => { options.coverage = true; },
    '--no-config': () => { noConfig = true; },
    '--no-env-file': () => { flags.noEnvFile = true; },
    '--bail': value => {
      options.bail = value === undefined ? 1 : unsigned(value, 'bail');
      if (options.bail === 0) fail('--bail expects a number greater than 0');
    },
    '--changed': () => fail('--changed is not implemented yet (home-lang/home#1154)'),
    '--watch': () => { console.error('note: --watch is not implemented yet; running the tests once'); },
    '--hot': () => { console.error('note: --hot is not implemented yet; running the tests once'); },
  };

  const args = input.args;
  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (arg === '--') {
      filters.push(...args.slice(i + 1));
      break;
    }
    if (arg.length < 2 || arg[0] !== '-') {
      filters.push(arg);
      continue;
    }
    const equals = arg.indexOf('=');
    const written = equals === -1 ? arg : arg.slice(0, equals);
    const name = short[written] || written;
    const joined = equals === -1 ? undefined : arg.slice(equals + 1);
    if (valued[name]) {
      const value = joined === undefined ? args[++i] : joined;
      if (value === undefined) fail(`The argument '${written}' requires a value but none was supplied.`);
      valued[name](value);
    } else if (switches[name]) {
      switches[name](joined);
    }
    // Anything else is a runtime flag without a value; Bun accepts it too.
  }

  const cwd = process.cwd();
  const config = __homeBunfig.load({ configPath, noConfig, forTests: true });
  const { preloads: configured, root, ...settings } = config;
  for (const name of Object.keys(settings)) if (options[name] === undefined) options[name] = settings[name];
  if (options.reporter === 'junit' && !options.reporterOutfile) fail('--reporter=junit requires --reporter-outfile [file] to specify where to save the XML report');
  if (options.coverage) {
    console.error('note: coverage reports are not implemented yet (home-lang/home#1154); running the tests without one');
    delete options.coverage;
  }

  // ---- Finding test files ----
  const ignored = (options.pathIgnorePatterns || []).map(pattern => ({ glob: new Bun.Glob(pattern), deep: pattern.includes('**') }));
  delete options.pathIgnorePatterns;
  const isIgnored = file => {
    if (ignored.length === 0) return false;
    const relative = path.relative(cwd, file);
    return ignored.some(({ glob, deep }) => glob.match(relative) || (deep && relative !== '' && glob.match(`${relative}/`)));
  };
  const isScript = name => /\.(?:[cm]?[jt]s|[jt]sx)$/.test(name);
  const isTest = name => isScript(name) && /[._](?:test|spec)$/.test(name.slice(0, -path.extname(name).length));
  const found = new Set();
  let searched = 0;
  const scan = (target, names) => {
    const start = path.resolve(cwd, target);
    let stat;
    try {
      stat = fs.statSync(start);
    } catch (error) {
      if (error.code === 'ENOENT') return false;
      return true;
    }
    if (!stat.isDirectory()) {
      if (isScript(start) && !isIgnored(start)) found.add(start);
      return true;
    }
    const queue = [start];
    for (const directory of queue) {
      let entries;
      try {
        entries = fs.readdirSync(directory, { withFileTypes: true });
      } catch {
        continue;
      }
      for (const entry of entries) {
        const file = path.join(directory, entry.name);
        let isDirectory = entry.isDirectory();
        let isFile = entry.isFile();
        if (entry.isSymbolicLink()) {
          try {
            const linked = fs.statSync(file);
            // Linked directories are not followed: they may lead back here.
            isDirectory = false;
            isFile = linked.isFile();
          } catch {
            continue;
          }
        }
        const lowercase = entry.name.toLowerCase();
        if (isDirectory) {
          if (lowercase.startsWith('.') || lowercase === 'node_modules' || isIgnored(file)) continue;
          searched++;
          queue.push(file);
        } else if (isFile) {
          searched++;
          if (!isTest(lowercase)) continue;
          if (names.length > 0) {
            const relative = path.relative(cwd, file);
            if (!names.some(name => file.startsWith(name) || relative.includes(name))) continue;
          }
          if (!isIgnored(file)) found.add(file);
        }
      }
    }
    return true;
  };

  if (filters.some(filter => path.isAbsolute(filter) || filter.startsWith('./') || filter.startsWith('../'))) {
    for (const filter of filters) {
      if (!scan(filter, []) && filters.length === 1) {
        console.error(`Test filter ${JSON.stringify(filter)} had no matches`);
        process.exit(1);
      }
    }
  } else {
    const directory = root ? path.resolve(cwd, root) : cwd;
    if (!scan(directory, filters)) {
      console.error(`Failed to scan non-existent root directory for tests: ${JSON.stringify(directory)}`);
      process.exit(1);
    }
  }

  let files = [...found].sort();
  if (files.length === 0 && !options.passWithNoTests) {
    const suffixes = 'Tests need ".test", "_test_", ".spec" or "_spec_" in the filename (ex: "MyApp.test.ts")';
    if (filters.length === 0) {
      console.error(`No tests found!\n\n${suffixes}`);
    } else {
      console.error(`The following filters did not match any test files:\n ${filters.join(' ')}\n${searched} files were searched\n\nnote: ${suffixes}`);
      const fileLike = filters.find(filter => /\.[jt]sx?$/.test(filter));
      if (fileLike) console.error(`note: To treat the "${fileLike}" filter as a path, run "home test ./${fileLike}"`);
    }
    process.exit(1);
  }
  if (options.shard && files.length > 0) {
    const { index, count } = options.shard;
    const total = files.length;
    files = files.filter((_, position) => position % count === index - 1);
    console.error(`--shard=${index}/${count}: running ${files.length}/${total} test file${total === 1 ? '' : 's'}`);
  }
  delete options.shard;
  if (options.rerunEach && options.retry) fail('--retry cannot be used with --rerun-each');
  // Every run of a file starts with a fresh global, as every file does.
  const runs = options.rerunEach > 1 ? options.rerunEach : 1;
  const plan = files.flatMap(file => Array.from({ length: runs }, (_, index) => ({ path: file, title: path.relative(cwd, file), run: index + 1, runs })));
  delete options.rerunEach;
  if (options.randomize && options.seed === undefined) options.seed = Math.floor(Math.random() * 0x100000000);
  options.preloads = files.length === 0 ? [] : __homeBunfig.resolvePreloads([...configured, ...flags.preloads]);

  return JSON.stringify({
    files: plan.map(({ path: file, ...rest }) => ({ path: file, about: JSON.stringify(rest) })),
    options: JSON.stringify(options),
    conditions: flags.conditions,
    envFiles: flags.envFiles,
    noEnvFile: flags.noEnvFile,
    tsconfig: flags.tsconfig === undefined ? null : flags.tsconfig,
  });
})();
