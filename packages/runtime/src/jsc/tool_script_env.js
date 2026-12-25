// Shared by the package-script, `x` and workspace drivers: the environment a
// package script or package binary runs in. Follows Bun's
// `src/cli/run_command.zig` (configureEnvForRun, configurePathForRun,
// replacePackageManagerRun, runPackageScriptForeground).
const __homeScripts = (() => {
  const fs = require('node:fs');
  const os = require('node:os');
  const path = require('node:path');
  const cp = require('node:child_process');

  const color = process.stderr.isTTY && !process.env.NO_COLOR;
  const paint = (code, text) => color ? `\x1b[${code}m${text}\x1b[0m` : text;
  const fail = (message, code = 1) => {
    console.error(`${paint('31', 'error')}: ${message}`);
    process.exit(code);
  };

  const isExecutableFile = file => {
    try {
      if (!fs.statSync(file).isFile()) return false;
      fs.accessSync(file, fs.constants.X_OK);
      return true;
    } catch {
      return false;
    }
  };

  const which = (name, searchPath, cwd) => {
    if (name.includes('/')) {
      const file = path.resolve(cwd, name);
      return isExecutableFile(file) ? file : null;
    }
    for (const directory of searchPath.split(path.delimiter)) {
      if (!directory) continue;
      const file = path.join(path.resolve(cwd, directory), name);
      if (isExecutableFile(file)) return file;
    }
    return null;
  };

  const readPackage = file => {
    let text;
    try {
      text = fs.readFileSync(file, 'utf8');
    } catch {
      return null;
    }
    try {
      const data = JSON.parse(text.replace(/^\uFEFF/, ''));
      return data && typeof data === 'object' ? data : null;
    } catch (error) {
      return fail(`failed to parse ${file}: ${error.message}`);
    }
  };

  const enclosingPackage = cwd => {
    for (let directory = cwd; ; directory = path.dirname(directory)) {
      const file = path.join(directory, 'package.json');
      const data = readPackage(file);
      if (data) return { directory, file, data };
      if (path.dirname(directory) === directory) return null;
    }
  };

  // The process may itself have been started through one of the links below.
  const self = fs.realpathSync(process.execPath);

  // `bun` and `bunx` inside a script mean the runtime executing the script.
  // `node` is only redirected on request, or when none is installed.
  const linkDirectory = (kind, names) => {
    const key = Bun.hash(self).toString(36);
    const base = path.join(os.tmpdir(), `home-run-${process.getuid()}-${key}`);
    const directory = path.join(base, kind);
    fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
    // The temporary directory is shared: only use links this user made.
    for (const owned of [base, directory]) {
      const stat = fs.lstatSync(owned);
      if (!stat.isDirectory() || stat.uid !== process.getuid()) fail(`${owned} belongs to another user`);
    }
    for (const name of names) {
      const link = path.join(directory, name);
      try {
        fs.symlinkSync(self, link);
      } catch (error) {
        if (error.code !== 'EEXIST') throw error;
        if (fs.readlinkSync(link) !== self) {
          const next = `${link}.${process.pid}`;
          fs.symlinkSync(self, next);
          fs.renameSync(next, link);
        }
      }
    }
    return directory;
  };

  const ancestorBins = cwd => {
    const result = [];
    for (let directory = cwd; ; directory = path.dirname(directory)) {
      result.push(path.join(directory, 'node_modules', '.bin'));
      if (path.dirname(directory) === directory) return result;
    }
  };

  /// `localPath` is the part of PATH that was added in front of the user's.
  const environment = ({ cwd, pkg, forceSelf }) => {
    const env = Object.assign({}, process.env);
    const original = env.PATH || '';
    const local = [linkDirectory('bun', ['bun', 'bunx'])];
    const node = forceSelf ? null : which('node', original, cwd);
    if (!node) {
      const directory = linkDirectory('node', ['node']);
      local.unshift(directory);
      env.NODE = path.join(directory, 'node');
      env.npm_node_execpath = env.NODE;
    }
    if (pkg) local.push(pkg.directory);
    local.push(...ancestorBins(cwd));
    const defaults = {
      npm_config_local_prefix: pkg ? pkg.directory : cwd,
      npm_config_user_agent: `bun/${Bun.version} npm/? node/${process.version} ${process.platform} ${process.arch}`,
      npm_execpath: self,
    };
    if (!node) env.npm_execpath = self;
    if (pkg) {
      defaults.npm_package_json = pkg.file;
      if (typeof pkg.data.name === 'string' && pkg.data.name) defaults.npm_package_name = pkg.data.name;
      if (typeof pkg.data.version === 'string' && pkg.data.version) defaults.npm_package_version = pkg.data.version;
      for (const [name, value] of Object.entries(pkg.data.config || {})) {
        if (typeof value !== 'object') env[`npm_package_config_${name}`] = String(value);
      }
    }
    for (const name of Object.keys(defaults)) {
      if (env[name] === undefined) env[name] = defaults[name];
    }
    const localPath = local.join(path.delimiter);
    env.PATH = original ? localPath + path.delimiter + original : localPath;
    return { env, localPath };
  };

  // Bun's `list-of-yarn-commands.zig`; anything else after `yarn` is a script.
  const yarnCommands = new Set(('access add audit autoclean bin cache check config create dedupe dlx exec explain '
    + 'generate-lock-entry generateLockEntry global help import info init install licenses link list '
    + 'login logout node npm outdated owner pack patch plugin policies publish rebuild remove run set '
    + 'tag team unlink unplug up upgrade upgrade-interactive upgradeInteractive version versions why '
    + 'workspace workspaces').split(' '));

  const replacePackageManagerRun = script => script
    .replace(/(^|[ "'])yarn ([^ ]+)(?= )/g, (whole, before, command) => {
      if (command === 'run') return `${before}bun run`;
      if (command.startsWith('-') || yarnCommands.has(command)) return whole;
      return `${before}bun run ${command}`;
    })
    .replace(/(^|[ "'])(?:pnpm|npm) run /g, '$1bun run ')
    .replace(/(^|[ "'])(?:npx|pnpx|pnpm dlx) /g, '$1bun x ');

  const quoteArgument = argument => /[~[\]#;\n*{,}`$=()0-9|><&'" \\]/.test(argument)
    ? `"${argument.replace(/[$`"\\]/g, '\\$&')}"`
    : argument;

  const findShell = (searchPath, cwd) => {
    for (const name of ['bash', 'sh', 'zsh']) {
      const found = which(name, searchPath, cwd);
      if (found) return found;
    }
    return ['/bin/bash', '/usr/bin/bash', '/bin/sh', '/usr/bin/sh', '/usr/bin/zsh'].find(isExecutableFile)
      || fail('could not find a shell to run the script with');
  };

  // The channel to our parent is meant for what we run. It keeps its number.
  const parentChannel = process.__homeParentChannel;
  const inherited = env => {
    if (!parentChannel || !/^\d+$/.test(parentChannel.number)) return { env, stdio: 'inherit' };
    const number = Number(parentChannel.number);
    const stdio = Array.from({ length: Math.max(3, number + 1) }, (_, index) => index < 3 ? 'inherit' : 'ignore');
    stdio[number] = number;
    return { env: Object.assign({}, env, { NODE_CHANNEL_FD: parentChannel.number, NODE_CHANNEL_SERIALIZATION_MODE: parentChannel.mode }), stdio };
  };

  // End this process the way the child ended.
  const raise = signal => {
    process.kill(process.pid, signal);
    process.exit(128 + (os.constants.signals[signal] || 0));
  };

  /// Runs one lifecycle step. Returns only when it succeeded.
  const runScript = ({ name, script, args = [], cwd, env, silent }) => {
    const command = [replacePackageManagerRun(script), ...args.map(quoteArgument)].join(' ');
    if (!silent) console.error(`${paint('2;1', '$')} ${paint('1', command)}`);
    const result = cp.spawnSync(findShell(env.PATH, cwd), ['-c', command], {
      cwd,
      ...inherited(Object.assign({}, env, { npm_lifecycle_event: name, npm_lifecycle_script: script })),
    });
    if (result.error) fail(`Failed to run script ${name} due to error ${result.error.message}`);
    if (result.signal) {
      if (!silent && result.signal !== 'SIGINT') console.error(`${paint('31', 'error')}: script "${name}" was terminated by signal ${result.signal}`);
      raise(result.signal);
    }
    if (result.status !== 0) {
      if (!silent && result.status !== 2) console.error(`${paint('31', 'error')}: script "${name}" exited with code ${result.status}`);
      process.exit(result.status);
    }
  };

  /// Replaces this process with `file`, as far as its exit is concerned.
  const runBinary = ({ file, args, cwd, env, silent, scriptName }) => {
    const result = cp.spawnSync(file, args, { cwd, ...inherited(env) });
    const label = path.basename(file);
    if (result.error) {
      fail(result.error.code === 'EACCES' || result.error.code === 'ENOENT' || result.error.code === 'ENOEXEC'
        ? `Failed to run "${label}" due to error: ${result.error.message}`
        : result.error.message);
    }
    if (result.signal) {
      if (!silent && result.signal !== 'SIGINT') console.error(`${paint('31', 'error')}: Failed to run "${label}" due to signal ${result.signal}`);
      raise(result.signal);
    }
    if (result.status !== 0 && !silent) {
      // `run test` without a test script finds /bin/test, which fails quietly.
      const systemCommand = (result.status === 1 && scriptName === 'test')
        || (result.status === 2 && args.length === 0 && ['install', 'kill', 'link'].includes(scriptName));
      console.error(`${paint('31', 'error')}: "${systemCommand ? file : label}" exited with code ${result.status}`);
      if (systemCommand) console.error(`note: a package.json script "${scriptName}" was not found`);
    }
    process.exit(result.status);
  };

  return { cp, enclosingPackage, environment, fail, fs, isExecutableFile, os, paint, path, readPackage, runBinary, runScript, self, which };
})();
