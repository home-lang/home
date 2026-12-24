// `home run <name>`, `home <name>` and `home x`, after the runner has parsed
// the flags. Follows Bun's `run_command.zig` (exec) and `bunx_command.zig`.
// argv: home, home:script-cli, mode, options JSON, target, ...args
(() => {
  const { cp, enclosingPackage, environment, fail, fs, isExecutableFile, os, paint, path, readPackage, runBinary, runScript, self, which } = __homeScripts;
  const [mode, optionsJson, target, ...args] = process.argv.slice(2);
  const options = JSON.parse(optionsJson);
  const cwd = process.cwd();
  const pkg = enclosingPackage(cwd);
  const { env, localPath } = environment({ cwd, pkg, forceSelf: options.bun });

  const listScripts = () => {
    console.log(`${paint('1', 'Usage')}: home run [flags] <file or script>\n`);
    const scripts = Object.entries((pkg && pkg.data.scripts) || {});
    if (!pkg) return console.log('No package.json found.\n');
    if (scripts.length === 0) return console.log('No "scripts" found in package.json.\n');
    console.log(`package.json scripts (${scripts.length} found):`);
    for (const [name, script] of scripts) console.log(`\n  $ home run ${name}\n    ${script}`);
  };

  /// Continue in a process of our own that has the prepared environment.
  const runSelf = selfArgs => runBinary({ file: self, args: selfArgs, cwd, env: options.bun ? env : process.env, silent: true });

  const scriptNamed = name => {
    const scripts = pkg && pkg.data.scripts;
    return scripts && Object.prototype.hasOwnProperty.call(scripts, name) && typeof scripts[name] === 'string' && scripts[name]
      ? scripts[name]
      : null;
  };

  const sourceExtensions = ['.tsx', '.jsx', '.mts', '.ts', '.mjs', '.js', '.cts', '.cjs'];
  const runnable = file => {
    try {
      if (!fs.statSync(file).isFile()) return null;
    } catch {
      return null;
    }
    return file;
  };
  const resolveEntry = name => {
    const base = path.resolve(cwd, name);
    const withExtensions = file => [file, ...sourceExtensions.map(extension => `${file}${extension}`)];
    const candidates = withExtensions(base);
    if (fs.existsSync(path.join(base, 'package.json'))) {
      const data = readPackage(path.join(base, 'package.json')) || {};
      for (const field of [data.module, data.main]) {
        if (typeof field === 'string') candidates.push(...withExtensions(path.resolve(base, field)));
      }
    }
    candidates.push(...withExtensions(path.join(base, 'index')).slice(1));
    return candidates.find(runnable) || null;
  };

  const run = () => {
    env.npm_command = 'run-script';
    if (!target) return listScripts();
    const explicitPath = target.startsWith('.') || path.isAbsolute(target);

    if (!explicitPath && scriptNamed(target)) {
      env.npm_lifecycle_event = target;
      const common = { cwd: pkg.directory, env, silent: options.silent };
      for (const [name, scriptArgs] of [[`pre${target}`, []], [target, args], [`post${target}`, []]]) {
        const script = scriptNamed(name);
        if (script) runScript(Object.assign({ name, script, args: scriptArgs }, common));
      }
      return;
    }

    const entry = resolveEntry(target);
    const extension = entry ? path.extname(entry) : '';
    const dataFile = ['.css', '.json', '.jsonc', '.json5', '.toml', '.yaml', '.yml', '.txt', '.sh', '.wasm', '.node'].includes(extension);
    if (entry && !dataFile) return runSelf([...options.forward, 'run', entry, ...args]);
    if (entry && extension === '.sh') {
      return runScript({ name: path.basename(entry), script: `. ${JSON.stringify(entry)}`, args, cwd, env, silent: true });
    }

    // `home <name>` only looks in package binaries; `home run <name>` also
    // finds system commands.
    const binary = which(target, mode === 'auto' ? localPath : env.PATH, cwd);
    if (binary) return runBinary({ file: binary, args, cwd, env, silent: options.silent, scriptName: target });

    if (options.ifPresent) return;
    if (entry) return fail(`Cannot run "${entry}"`);
    const missing = path.extname(target);
    if (explicitPath || sourceExtensions.includes(missing) || missing === '.json') return fail(`Module not found "${target}"`);
    return fail(`${missing ? 'File' : 'Script'} not found "${target}"`);
  };

  const day = 24 * 60 * 60 * 1000;

  /// `name`, `name@version`, `@scope/name@version`, or a URL-like request that
  /// names no package.
  const parseRequest = request => {
    if (/^(?:git\+|git:|https?:|ssh:|file:|github:|\.{0,2}\/)/.test(request) || (!request.startsWith('@') && /^[^@]*\//.test(request))) {
      const repository = request.replace(/[#?].*$/, '').replace(/\/+$/, '').split('/').pop().replace(/\.(?:git|tgz|tar\.gz)$/, '');
      return { name: '', version: request, guess: repository };
    }
    const at = request.indexOf('@', 1);
    const name = at === -1 ? request : request.slice(0, at);
    const version = at === -1 ? '' : request.slice(at + 1);
    if (!/^(?:@[^/@\s]+\/)?[^/@\s]+$/.test(name)) return null;
    return { name, version, guess: name };
  };

  const binNameOf = packageDirectory => {
    const data = readPackage(path.join(packageDirectory, 'package.json'));
    if (!data) return undefined;
    if (typeof data.bin === 'string' && data.name) return String(data.name).split('/').pop();
    if (data.bin && typeof data.bin === 'object') {
      const name = Object.keys(data.bin).find(Boolean);
      if (name) return name;
    }
    if (data.directories && typeof data.directories.bin === 'string') {
      try {
        const file = fs.readdirSync(path.join(packageDirectory, data.directories.bin), { withFileTypes: true }).find(item => item.isFile());
        if (file) return file.name;
      } catch {}
    }
    return null;
  };

  const execute = () => {
    if (options.package !== undefined && !target) {
      return fail('When using --package, you must specify the binary to run\n  usage: home x --package=<package-name> <binary-name> [args...]');
    }
    if (!target) {
      console.log('Usage: home x [...flags] <package>[@version] [...flags and arguments]\nExecute an npm package executable (CLI), automatically installing into a global shared cache if not installed in node_modules.');
      process.exit(1);
    }
    const request = parseRequest(options.package !== undefined ? options.package : target);
    if (!request) return fail(`unrecognised package "${options.package || target}"`);

    let binary = options.package !== undefined ? target : null;
    if (!binary) {
      if (request.name === 'tsc') request.name = 'typescript';
      else if (request.name === 'claude') request.name = '@anthropic-ai/claude-code';
    }
    // For `@scope/name` the binary is probably called `name`, but that is not
    // enough evidence to run a system command of the same name.
    let guessed = false;
    if (!binary) {
      if (request.name === 'typescript') binary = 'tsc';
      else if (request.name === '@anthropic-ai/claude-code') binary = 'claude';
      else {
        guessed = request.name.includes('/');
        binary = request.guess.split('/').pop();
      }
    }

    env.npm_command = 'exec';
    env.npm_lifecycle_event = 'bunx';
    env.npm_lifecycle_script = options.package !== undefined ? options.package : target;

    const range = request.version;
    const isTag = range !== '' && request.name !== '' && !/^(?:[~^<>=*]|v?\d|x\b|npm:|workspace:|\w+:)/.test(range);
    const display = range || 'latest';
    const key = /:/.test(request.name + display)
      ? `${binary}@${Bun.hash(`${request.name}\0${display}`).toString(36)}`
      : `${request.name || binary}@${display}`;
    const cache = path.join(os.tmpdir(), `homex-${process.getuid()}-${key}`);
    const cacheBin = path.join(cache, 'node_modules', '.bin');
    const installedName = request.name || binary;
    const userPath = env.PATH;
    env.PATH = cacheBin + path.delimiter + userPath;

    const launch = file => runBinary({ file, args, cwd, env, silent: true });
    const inCache = name => {
      const file = path.join(cacheBin, name);
      return isExecutableFile(file) ? file : null;
    };
    const cacheOwned = () => {
      try {
        const stat = fs.lstatSync(cache);
        return stat.isDirectory() && stat.uid === process.getuid();
      } catch (error) {
        if (error.code === 'ENOENT') return null;
        throw error;
      }
    };
    if (cacheOwned() === false) return fail(`${cache} belongs to another user`);

    let refresh = isTag;
    if (!isTag) {
      const local = range === '' ? which(binary, guessed ? localPath : userPath, cwd) : null;
      if (local) return launch(local);
      const cached = inCache(binary);
      if (cached) {
        // package.json is written by the installation itself; the files of a
        // package keep the times recorded in its archive.
        const installedAt = fs.statSync(path.join(cache, 'package.json'), { throwIfNoEntry: false });
        if (installedAt && Date.now() - installedAt.mtimeMs <= day) return launch(cached);
        refresh = true;
        if (options.noInstall) {
          console.error(`warn: Using a stale installation of ${request.name} because --no-install was passed. Run \`home x\` without --no-install to use a fresh binary.`);
          return launch(cached);
        }
      } else if (options.package === undefined) {
        // The binary may have another name than the package.
        for (const [directory, find] of [
          [path.join(cwd, 'node_modules', installedName), name => range === '' && which(name, localPath, cwd)],
          [path.join(cache, 'node_modules', installedName), inCache],
        ]) {
          const name = binNameOf(directory);
          if (name === null) return fail(`could not determine executable to run for package ${request.name}`);
          const file = name && name !== binary && find(name);
          if (file) return launch(file);
        }
      }
    }

    if (options.noInstall) return fail(`Could not find an existing '${binary}' binary to run. Stopping because --no-install was passed.`);

    fs.mkdirSync(cache, { recursive: true, mode: 0o700 });
    if (!cacheOwned()) return fail(`${cache} belongs to another user`);
    if (refresh) fs.rmSync(path.join(cache, 'node_modules'), { recursive: true, force: true });
    fs.writeFileSync(path.join(cache, 'package.json'), '{}\n');
    const spec = request.name ? `${request.name}@${display}` : request.version;
    const install = cp.spawnSync(self, ['add', spec, options.verbose ? '--verbose' : '--quiet'], {
      cwd: cache,
      env: Object.assign({}, env, { BUN_INTERNAL_BUNX_INSTALL: 'true' }),
      stdio: 'inherit',
    });
    if (install.error) return fail(`home x failed to install ${spec} due to error ${install.error.message}`);
    if (install.status !== 0) process.exit(install.status || 1);

    const installed = inCache(binary);
    if (installed) return launch(installed);
    if (options.package === undefined) {
      const name = binNameOf(path.join(cache, 'node_modules', installedName));
      const file = name && inCache(name);
      if (file) return launch(file);
      return fail(`could not determine executable to run for package ${request.name || spec}`);
    }
    return fail(`Package ${request.name} does not provide a binary named ${binary}\n  hint: try running without --package to install and run ${binary} directly`);
  };

  if (mode === 'x') execute();
  else if (mode === 'self') runSelf([target, ...args]);
  else if (mode === 'node') {
    const entry = resolveEntry(target);
    if (!entry) return fail(`Cannot find module '${path.resolve(cwd, target)}'`);
    runSelf([...options.forward, 'run', entry, ...args]);
  }
  else run();
})();
