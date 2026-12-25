//! Bun-compatible `home run <script>`, `home <name>`, and `home x` / `bunx`
//! execution for the unified `home` CLI without requiring a system `bun` (#1140).

const std = @import("std");

const g_io = std.Io.Threaded.global_single_threaded.io();

pub fn hasJsTsExtension(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".js") or
        std.mem.endsWith(u8, path, ".jsx") or
        std.mem.endsWith(u8, path, ".mjs") or
        std.mem.endsWith(u8, path, ".cjs") or
        std.mem.endsWith(u8, path, ".ts") or
        std.mem.endsWith(u8, path, ".tsx") or
        std.mem.endsWith(u8, path, ".mts") or
        std.mem.endsWith(u8, path, ".cts");
}

pub fn isExplicitPathLike(target: []const u8) bool {
    return std.mem.startsWith(u8, target, "./") or
        std.mem.startsWith(u8, target, "../") or
        std.mem.startsWith(u8, target, "/") or
        std.mem.startsWith(u8, target, ".\\") or
        std.mem.startsWith(u8, target, "..\\");
}

pub fn regularFileExists(allocator: std.mem.Allocator, cwd: []const u8, target: []const u8) bool {
    const resolved = std.fs.path.resolve(allocator, &.{ cwd, target }) catch return false;
    defer allocator.free(resolved);
    const stat = std.Io.Dir.cwd().statFile(g_io, resolved, .{}) catch return false;
    return stat.kind == .file;
}

/// Returns true if `target` matches a `"scripts"` key in the nearest
/// `package.json` or an executable in any ancestor `node_modules/.bin/<target>`.
pub fn hasPackageScriptOrBin(allocator: std.mem.Allocator, cwd: []const u8, target: []const u8) bool {
    if (target.len == 0 or std.mem.indexOfAny(u8, target, "/\\") != null) return false;
    var dir_owned = allocator.dupe(u8, cwd) catch return false;
    defer allocator.free(dir_owned);

    while (true) {
        const pkg_path = std.fs.path.join(allocator, &.{ dir_owned, "package.json" }) catch return false;
        defer allocator.free(pkg_path);
        if (std.Io.Dir.cwd().readFileAlloc(g_io, pkg_path, allocator, std.Io.Limit.limited(4 * 1024 * 1024))) |raw| {
            defer allocator.free(raw);
            if (packageJsonHasScript(allocator, raw, target)) return true;
        } else |_| {}

        const bin_path = std.fs.path.join(allocator, &.{ dir_owned, "node_modules", ".bin", target }) catch return false;
        defer allocator.free(bin_path);
        if (std.Io.Dir.cwd().statFile(g_io, bin_path, .{})) |st| {
            if (st.kind == .file or st.kind == .sym_link) return true;
        } else |_| {}

        const parent = std.fs.path.dirname(dir_owned) orelse break;
        if (std.mem.eql(u8, parent, dir_owned)) break;
        const next_dir = allocator.dupe(u8, parent) catch break;
        allocator.free(dir_owned);
        dir_owned = next_dir;
    }
    return false;
}

fn packageJsonHasScript(allocator: std.mem.Allocator, raw: []const u8, target: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const scripts = parsed.value.object.get("scripts") orelse return false;
    if (scripts != .object) return false;
    const entry = scripts.object.get(target) orelse return false;
    return entry == .string;
}

/// Embedded JS driver executing `home run <script>`, `home <name>`, and
/// `home x` / `bunx` with Bun's lookup order, lifecycle hooks, environment,
/// `bun`/`bunx`/`node` self-shims, and exit code / signal propagation.
pub const package_script_driver_js =
    \\(function() {
    \\  const fs = require('node:fs');
    \\  const os = require('node:os');
    \\  const path = require('node:path');
    \\  const cp = require('node:child_process');
    \\  const crypto = require('node:crypto');
    \\
    \\  const args = process.argv.slice(2);
    \\  const mode = args[0] || 'run'; // 'run' or 'bunx'
    \\  const rest = args.slice(1);
    \\
    \\  let useBun = false;
    \\  let silent = false;
    \\  let ifPresent = false;
    \\  let noInstall = false;
    \\  let explicitPkg = null;
    \\  let workDir = process.cwd();
    \\  let target = null;
    \\  const extraArgs = [];
    \\
    \\  for (let i = 0; i < rest.length; i++) {
    \\    const a = rest[i];
    \\    if (target !== null) { extraArgs.push(a); continue; }
    \\    if (a === '--') {
    \\      if (i + 1 < rest.length) {
    \\        target = rest[++i];
    \\        for (let j = i + 1; j < rest.length; j++) extraArgs.push(rest[j]);
    \\      }
    \\      break;
    \\    }
    \\    if (a === '--bun' || a === '-b') { useBun = true; continue; }
    \\    if (a === '--silent' || a === '-s') { silent = true; continue; }
    \\    if (a === '--if-present') { ifPresent = true; continue; }
    \\    if (a === '--yes' || a === '-y') { continue; }
    \\    if (a === '--no-install') { noInstall = true; continue; }
    \\    if ((a === '-p' || a === '--package') && i + 1 < rest.length) { explicitPkg = rest[++i]; continue; }
    \\    if (a.startsWith('--package=')) { explicitPkg = a.slice('--package='.length); continue; }
    \\    if (a === '--cwd' && i + 1 < rest.length) { workDir = path.resolve(workDir, rest[++i]); continue; }
    \\    if (a.startsWith('--cwd=')) { workDir = path.resolve(workDir, a.slice('--cwd='.length)); continue; }
    \\    if (a === '--env-file' && i + 1 < rest.length) { i++; continue; }
    \\    if (a.startsWith('--env-file=') || a === '--no-env-file' || a === '--no-config') { continue; }
    \\    if ((a === '-c' || a === '--config') && i + 1 < rest.length) { i++; continue; }
    \\    if (a.startsWith('--config=')) { continue; }
    \\    if (a.startsWith('-')) continue;
    \\    target = a;
    \\  }
    \\
    \\  if (!target) {
    \\    console.error(mode === 'bunx' ? 'error: Missing package or binary name for x' : 'error: Missing script or file name');
    \\    process.exitCode = 1;
    \\    return;
    \\  }
    \\
    \\  const isWin = process.platform === 'win32';
    \\  const pathSep = isWin ? ';' : ':';
    \\  const execPath = process.execPath;
    \\
    \\  function ensureShimDirs() {
    \\    const hash = crypto.createHash('sha256').update(execPath).digest('hex').slice(0, 12);
    \\    const baseDir = path.join(os.tmpdir(), `home-cli-shims-${hash}`);
    \\    const bunShimDir = path.join(baseDir, 'bun');
    \\    const nodeShimDir = path.join(baseDir, 'node');
    \\    try { fs.mkdirSync(bunShimDir, { recursive: true }); } catch {}
    \\    try { fs.mkdirSync(nodeShimDir, { recursive: true }); } catch {}
    \\    const ensureLink = (dir, name) => {
    \\      const linkPath = path.join(dir, isWin ? `${name}.exe` : name);
    \\      try {
    \\        const cur = fs.readlinkSync(linkPath);
    \\        if (cur === execPath) return;
    \\        fs.unlinkSync(linkPath);
    \\      } catch {
    \\        try { if (fs.existsSync(linkPath)) fs.unlinkSync(linkPath); } catch {}
    \\      }
    \\      try { fs.symlinkSync(execPath, linkPath); } catch {}
    \\    };
    \\    ensureLink(bunShimDir, 'bun');
    \\    ensureLink(bunShimDir, 'bunx');
    \\    ensureLink(nodeShimDir, 'node');
    \\    return { bunShimDir, nodeShimDir };
    \\  }
    \\
    \\  function collectAncestorBins(startDir) {
    \\    const dirs = [];
    \\    let cur = path.resolve(startDir);
    \\    while (true) {
    \\      const binDir = path.join(cur, 'node_modules', '.bin');
    \\      try {
    \\        if (fs.statSync(binDir).isDirectory()) dirs.push(binDir);
    \\      } catch {}
    \\      const parent = path.dirname(cur);
    \\      if (parent === cur) break;
    \\      cur = parent;
    \\    }
    \\    return dirs;
    \\  }
    \\
    \\  function buildChildEnv(runCwd, extraEnv) {
    \\    const { bunShimDir, nodeShimDir } = ensureShimDirs();
    \\    const env = Object.assign({}, process.env, extraEnv || {});
    \\    const existingPath = env.PATH || '';
    \\    const existingParts = existingPath ? existingPath.split(pathSep).filter(Boolean) : [];
    \\    const filteredExisting = existingParts.filter(p => p !== bunShimDir && p !== nodeShimDir);
    \\    const binDirs = collectAncestorBins(runCwd);
    \\    const parts = [];
    \\    for (const d of binDirs) parts.push(d);
    \\    parts.push(bunShimDir);
    \\    if (useBun) parts.push(nodeShimDir);
    \\    for (const p of filteredExisting) parts.push(p);
    \\    if (!useBun) parts.push(nodeShimDir);
    \\    env.PATH = parts.join(pathSep);
    \\    env.npm_execpath = execPath;
    \\    if (!env.INIT_CWD) env.INIT_CWD = workDir;
    \\    if (!env.npm_config_user_agent) env.npm_config_user_agent = 'bun/1.4.4';
    \\    return { env, bunShimDir, nodeShimDir };
    \\  }
    \\
    \\  const SIGNAL_NUMBERS = {
    \\    SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5, SIGABRT: 6,
    \\    SIGBUS: 7, SIGFPE: 8, SIGKILL: 9, SIGUSR1: 10, SIGSEGV: 11, SIGUSR2: 12,
    \\    SIGPIPE: 13, SIGALRM: 14, SIGTERM: 15,
    \\  };
    \\
    \\  function propagateResult(r) {
    \\    if (r.signal) {
    \\      try {
    \\        process.kill(process.pid, r.signal);
    \\      } catch {}
    \\      process.exitCode = 128 + (SIGNAL_NUMBERS[r.signal] || 1);
    \\      return false;
    \\    }
    \\    if (r.status !== 0) {
    \\      process.exitCode = r.status === null ? 1 : r.status;
    \\      return false;
    \\    }
    \\    return true;
    \\  }
    \\
    \\  function shQuote(s) {
    \\    if (s.length === 0) return "''";
    \\    if (/^[A-Za-z0-9_.,/:=@+-]+$/.test(s)) return s;
    \\    return "'" + String(s).replace(/'/g, "'\\''") + "'";
    \\  }
    \\
    \\  function isJsShebangOrExt(filePath) {
    \\    if (/\.(?:[cm]?js|jsx|[cm]?ts|tsx)$/i.test(filePath)) return true;
    \\    try {
    \\      const fd = fs.openSync(filePath, 'r');
    \\      const buf = Buffer.alloc(160);
    \\      const n = fs.readSync(fd, buf, 0, 160, 0);
    \\      fs.closeSync(fd);
    \\      const firstLine = buf.subarray(0, n).toString('utf8').split(/\r?\n/)[0] || '';
    \\      if (firstLine.startsWith('#!')) {
    \\        return /\b(?:node|bun|deno|tsx|ts-node)\b/.test(firstLine);
    \\      }
    \\    } catch {}
    \\    return false;
    \\  }
    \\
    \\  function runExecutable(binPath, binArgs, runCwd) {
    \\    const { env } = buildChildEnv(runCwd, {});
    \\    if (useBun && isJsShebangOrExt(binPath)) {
    \\      const r = cp.spawnSync(execPath, [binPath, ...binArgs], { cwd: runCwd, env, stdio: 'inherit' });
    \\      return propagateResult(r);
    \\    }
    \\    const r = cp.spawnSync(binPath, binArgs, { cwd: runCwd, env, stdio: 'inherit' });
    \\    if (r.error && r.error.code === 'EACCES' && isJsShebangOrExt(binPath)) {
    \\      const r2 = cp.spawnSync(execPath, [binPath, ...binArgs], { cwd: runCwd, env, stdio: 'inherit' });
    \\      return propagateResult(r2);
    \\    }
    \\    if (r.error) {
    \\      console.error(`error: failed to execute "${binPath}": ${r.error.message}`);
    \\      process.exitCode = 1;
    \\      return false;
    \\    }
    \\    return propagateResult(r);
    \\  }
    \\
    \\  function findLocalBin(binName, startDir) {
    \\    let cur = path.resolve(startDir);
    \\    while (true) {
    \\      const cand = path.join(cur, 'node_modules', '.bin', binName);
    \\      try {
    \\        const st = fs.statSync(cand);
    \\        if (st.isFile()) return cand;
    \\      } catch {}
    \\      const parent = path.dirname(cur);
    \\      if (parent === cur) break;
    \\      cur = parent;
    \\    }
    \\    return null;
    \\  }
    \\
    \\  function findPackageBin(pkgName, binName, startDir) {
    \\    let cur = path.resolve(startDir);
    \\    while (true) {
    \\      const pkgDir = path.join(cur, 'node_modules', pkgName);
    \\      const pkgJsonPath = path.join(pkgDir, 'package.json');
    \\      if (fs.existsSync(pkgJsonPath)) {
    \\        try {
    \\          const data = JSON.parse(fs.readFileSync(pkgJsonPath, 'utf8'));
    \\          if (typeof data.bin === 'string') {
    \\            const resolved = path.resolve(pkgDir, data.bin);
    \\            if (fs.existsSync(resolved)) return resolved;
    \\          } else if (data.bin && typeof data.bin === 'object') {
    \\            const rel = data.bin[binName] || data.bin[pkgName] || Object.values(data.bin)[0];
    \\            if (typeof rel === 'string') {
    \\              const resolved = path.resolve(pkgDir, rel);
    \\              if (fs.existsSync(resolved)) return resolved;
    \\            }
    \\          }
    \\        } catch {}
    \\      }
    \\      const parent = path.dirname(cur);
    \\      if (parent === cur) break;
    \\      cur = parent;
    \\    }
    \\    return null;
    \\  }
    \\
    \\  function findInSystemPath(binName, excludeDirs) {
    \\    const rawPath = process.env.PATH || '';
    \\    for (const dir of rawPath.split(pathSep)) {
    \\      if (!dir || excludeDirs.includes(dir)) continue;
    \\      const cand = path.join(dir, binName);
    \\      try {
    \\        fs.accessSync(cand, fs.constants.X_OK);
    \\        if (fs.statSync(cand).isFile()) return cand;
    \\      } catch {}
    \\    }
    \\    return null;
    \\  }
    \\
    \\  if (mode === 'bunx') {
    \\    const spec = explicitPkg || target;
    \\    let pkgName = spec;
    \\    if (spec.startsWith('@')) {
    \\      const secondAt = spec.indexOf('@', 1);
    \\      if (secondAt > 0) pkgName = spec.slice(0, secondAt);
    \\    } else {
    \\      const at = spec.indexOf('@');
    \\      if (at > 0) pkgName = spec.slice(0, at);
    \\    }
    \\    const defaultBin = pkgName.startsWith('@') && pkgName.includes('/') ? pkgName.split('/')[1] : pkgName;
    \\    const binName = explicitPkg ? target : defaultBin;
    \\
    \\    let resolvedBin = findLocalBin(binName, workDir);
    \\    if (!resolvedBin) resolvedBin = findPackageBin(pkgName, binName, workDir);
    \\    if (!resolvedBin) {
    \\      const { bunShimDir, nodeShimDir } = ensureShimDirs();
    \\      resolvedBin = findInSystemPath(binName, [bunShimDir, nodeShimDir]);
    \\    }
    \\    if (!resolvedBin) {
    \\      console.error(`error: Executable "${binName}" not found in node_modules/.bin or PATH${noInstall ? ' (--no-install)' : ''}`);
    \\      process.exitCode = 1;
    \\      return;
    \\    }
    \\    runExecutable(resolvedBin, extraArgs, workDir);
    \\    return;
    \\  }
    \\
    \\  // mode === 'run': 1. Walk up for nearest package.json containing scripts[target]
    \\  let pkgDir = null;
    \\  let pkgData = null;
    \\  let pkgPath = null;
    \\  {
    \\    let cur = path.resolve(workDir);
    \\    while (true) {
    \\      const cand = path.join(cur, 'package.json');
    \\      if (fs.existsSync(cand)) {
    \\        try {
    \\          const parsed = JSON.parse(fs.readFileSync(cand, 'utf8'));
    \\          if (parsed && parsed.scripts && Object.prototype.hasOwnProperty.call(parsed.scripts, target) && typeof parsed.scripts[target] === 'string') {
    \\            pkgDir = cur;
    \\            pkgData = parsed;
    \\            pkgPath = cand;
    \\            break;
    \\          }
    \\        } catch {}
    \\      }
    \\      const parent = path.dirname(cur);
    \\      if (parent === cur) break;
    \\      cur = parent;
    \\    }
    \\  }
    \\
    \\  if (pkgData) {
    \\    const scripts = pkgData.scripts;
    \\    const argSuffix = extraArgs.length > 0 ? ' ' + extraArgs.map(shQuote).join(' ') : '';
    \\    const phases = [`pre${target}`, target, `post${target}`];
    \\    for (const ph of phases) {
    \\      if (!Object.prototype.hasOwnProperty.call(scripts, ph) || typeof scripts[ph] !== 'string') continue;
    \\      const cmd = scripts[ph] + (ph === target ? argSuffix : '');
    \\      if (!silent) console.error(`$ ${cmd}`);
    \\      const { env } = buildChildEnv(pkgDir, {
    \\        npm_lifecycle_event: ph,
    \\        npm_lifecycle_script: scripts[ph],
    \\        npm_package_name: typeof pkgData.name === 'string' ? pkgData.name : '',
    \\        npm_package_version: typeof pkgData.version === 'string' ? pkgData.version : '',
    \\        npm_package_json: pkgPath,
    \\      });
    \\      const r = cp.spawnSync(isWin ? (env.COMSPEC || 'cmd.exe') : '/bin/sh', isWin ? ['/d', '/s', '/c', cmd] : ['-c', cmd], {
    \\        cwd: pkgDir,
    \\        env,
    \\        stdio: 'inherit',
    \\      });
    \\      if (!propagateResult(r)) return;
    \\    }
    \\    return;
    \\  }
    \\
    \\  // 2. Fallback to node_modules/.bin/<target>
    \\  const localBin = findLocalBin(target, workDir);
    \\  if (localBin) {
    \\    runExecutable(localBin, extraArgs, workDir);
    \\    return;
    \\  }
    \\
    \\  if (ifPresent) {
    \\    process.exitCode = 0;
    \\    return;
    \\  }
    \\  console.error(`error: Script not found "${target}"`);
    \\  process.exitCode = 1;
    \\})();
;
