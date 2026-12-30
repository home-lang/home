(async () => {
var __create = Object.create;
var __getProtoOf = Object.getPrototypeOf;
var __defProp = Object.defineProperty;
var __getOwnPropNames = Object.getOwnPropertyNames;
var __hasOwnProp = Object.prototype.hasOwnProperty;
function __accessProp(key) {
  return this[key];
}
var __toESMCache_node;
var __toESMCache_esm;
var __toESM = (mod, isNodeMode, target) => {
  var canCache = mod != null && typeof mod === "object";
  if (canCache) {
    var cache = isNodeMode ? __toESMCache_node ??= new WeakMap : __toESMCache_esm ??= new WeakMap;
    var cached = cache.get(mod);
    if (cached)
      return cached;
  }
  target = mod != null ? __create(__getProtoOf(mod)) : {};
  const to = isNodeMode || !mod || !mod.__esModule || !__hasOwnProp.call(mod, "default") ? __defProp(target, "default", { value: mod, enumerable: true }) : target;
  if (mod && typeof mod === "object" || typeof mod === "function") {
    for (let key of __getOwnPropNames(mod))
      if (!__hasOwnProp.call(to, key))
        __defProp(to, key, {
          get: __accessProp.bind(mod, key),
          enumerable: true
        });
  }
  if (canCache)
    cache.set(mod, to);
  return to;
};
var __commonJS = (cb, mod) => () => (mod || cb((mod = { exports: {} }).exports, mod), mod.exports);
var __esm = (fn, res, err) => () => {
  if (fn)
    try {
      res = fn(fn = 0);
    } catch (e) {
      err = [e];
    }
  if (err)
    throw err[0];
  return res;
};

// home-app-builtin:node:fs
var require_node_fs = __commonJS(function(exports, module) {
  module.exports = (globalThis.__home_require || globalThis.__zigjs_require)("node:fs");
});

// home-app-builtin:node:path
var require_node_path = __commonJS(function(exports, module) {
  module.exports = (globalThis.__home_require || globalThis.__zigjs_require)("node:path");
});

// home-app-builtin:node:process
var require_node_process = __commonJS(function(exports, module) {
  module.exports = (globalThis.__home_require || globalThis.__zigjs_require)("node:process");
});

// home-app-builtin:bun:sqlite
var require_bun_sqlite = __commonJS(function(exports, module) {
  module.exports = (globalThis.__home_require || globalThis.__zigjs_require)("bun:sqlite");
});

// ../../../../../Apps/harness/node_modules/@stacksjs/database/dist/compiled-migrations.js
function managesOwnTransaction(sql) {
  const withoutComments = sql.replace(/--[^\n]*/g, "").replace(/\/\*[\s\S]*?\*\//g, "");
  return /(?:^|;)\s*BEGIN\b/i.test(withoutComments);
}
function migrationNumber(name) {
  return Number(name.match(/^(\d+)/)?.[1] ?? 0);
}
function schemaVersion(migrations) {
  return Object.keys(migrations).reduce((highest, name) => Math.max(highest, migrationNumber(name)), 0);
}
function databaseVersion(databasePath) {
  const header = headerUserVersion(databasePath);
  if (header !== undefined)
    return header;
  const database = new import_bun_sqlite.Database(databasePath, { readonly: true });
  try {
    return Number(database.query("PRAGMA user_version").get().user_version);
  } finally {
    database.close();
  }
}
function headerUserVersion(databasePath) {
  const wal = `${databasePath}-wal`;
  if (import_node_fs.existsSync(wal) && import_node_fs.statSync(wal).size > 0)
    return;
  const header = Buffer.alloc(100);
  const fd = import_node_fs.openSync(databasePath, "r");
  try {
    if (import_node_fs.readSync(fd, header, 0, 100, 0) < 100)
      return 0;
  } finally {
    import_node_fs.closeSync(fd);
  }
  if (header.toString("latin1", 0, 16) !== "SQLite format 3\x00")
    return;
  return header.readInt32BE(60);
}
function schemaDumpMigrations(schema) {
  const fromSql = [...schema.matchAll(/^INSERT OR IGNORE INTO migrations \(migration(?:, batch)?\) VALUES \('((?:[^']|'')*)'/gm)].map((match) => match[1].replace(/''/g, "'"));
  if (fromSql.length > 0)
    return fromSql;
  return [...schema.matchAll(/\{\s*migration:\s*'((?:[^'\\]|\\.)*)'/g)].map((match) => match[1].replace(/\\'/g, "'").replace(/\\\\/g, "\\"));
}
function recordedMigrations(databasePath) {
  if (!import_node_fs.existsSync(databasePath))
    return new Set;
  const database = new import_bun_sqlite.Database(databasePath, { readonly: true });
  try {
    return new Set(database.query("SELECT migration FROM migrations").all().map((row) => row.migration));
  } catch {
    return new Set;
  } finally {
    database.close();
  }
}
function pendingMigrations(databasePath, migrations) {
  const done = recordedMigrations(databasePath);
  return Object.keys(migrations).sort().filter((name) => !done.has(name));
}
function backupDatabase(databasePath, destination) {
  import_node_fs.mkdirSync(import_node_path.dirname(destination), { recursive: true });
  import_node_fs.rmSync(destination, { force: true });
  const database = new import_bun_sqlite.Database(databasePath);
  try {
    database.exec(`VACUUM INTO '${destination.replace(/'/g, "''")}'`);
  } finally {
    database.close();
  }
  import_node_fs.chmodSync(destination, 384);
}
function restoreDatabase(backup, databasePath) {
  for (const suffix of ["", "-wal", "-shm"])
    import_node_fs.rmSync(`${databasePath}${suffix}`, { force: true });
  import_node_fs.copyFileSync(backup, databasePath);
  import_node_fs.chmodSync(databasePath, 384);
}
function stem(databasePath) {
  const name = import_node_path.basename(databasePath);
  return import_node_path.extname(name) ? name.slice(0, -import_node_path.extname(name).length) : name;
}
function pruneBackups(databasePath, backupDir, keep) {
  const prefix = `${stem(databasePath)}.before-`;
  const backups = import_node_fs.readdirSync(backupDir).filter((name) => name.startsWith(prefix) && name.endsWith(".sqlite")).sort();
  for (const name of backups.slice(0, Math.max(0, backups.length - keep)))
    import_node_fs.rmSync(import_node_path.join(backupDir, name), { force: true });
}
function applyMigrations(databasePath, migrations, pending, schema) {
  const database = new import_bun_sqlite.Database(databasePath);
  const applied = [];
  try {
    database.exec("PRAGMA journal_mode = WAL");
    if (schema !== undefined) {
      try {
        database.transaction(() => database.exec(schema))();
      } catch (error) {
        throw Object.assign(error instanceof Error ? error : new Error(String(error)), { migration: SCHEMA_DUMP });
      }
    }
    database.exec(`CREATE TABLE IF NOT EXISTS migrations (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      migration VARCHAR(255) NOT NULL UNIQUE,
      executed_at DATETIME DEFAULT CURRENT_TIMESTAMP
    )`);
    const record = database.query("INSERT INTO migrations (migration) VALUES (?)");
    for (const name of pending) {
      const sql = migrations[name];
      try {
        if (managesOwnTransaction(sql)) {
          database.exec(sql);
          record.run(name);
        } else {
          database.transaction(() => {
            database.exec(sql);
            record.run(name);
          })();
        }
      } catch (error) {
        if (database.inTransaction)
          database.exec("ROLLBACK");
        throw Object.assign(error instanceof Error ? error : new Error(String(error)), { migration: name });
      } finally {
        database.exec("PRAGMA foreign_keys = ON");
      }
      applied.push(name);
    }
  } finally {
    database.close();
  }
  return applied;
}
function stampVersion(databasePath, version) {
  const database = new import_bun_sqlite.Database(databasePath);
  try {
    const current = Number(database.query("PRAGMA user_version").get().user_version);
    if (version > current)
      database.exec(`PRAGMA user_version = ${Math.trunc(version)}`);
    return Math.max(current, version);
  } finally {
    database.close();
  }
}
function migrateCompiledDatabase(options) {
  const { databasePath, migrations } = options;
  const dumped = options.schema === undefined ? [] : schemaDumpMigrations(options.schema);
  const supported = Math.max(schemaVersion(migrations), ...dumped.map(migrationNumber));
  const created = !import_node_fs.existsSync(databasePath);
  import_node_fs.mkdirSync(import_node_path.dirname(databasePath), { recursive: true });
  if (!created) {
    const found = databaseVersion(databasePath);
    if (found > supported)
      throw new NewerSchemaError(found, supported);
  }
  const schema = options.schema !== undefined && recordedMigrations(databasePath).size === 0 ? options.schema : undefined;
  const pending = pendingMigrations(databasePath, migrations).filter((name) => schema === undefined || !dumped.includes(name));
  if (pending.length === 0 && schema === undefined)
    return { applied: [], created, version: stampVersion(databasePath, supported) };
  if (created) {
    const applied = applyMigrations(databasePath, migrations, pending, schema);
    import_node_fs.chmodSync(databasePath, 384);
    return { applied, created, version: stampVersion(databasePath, supported) };
  }
  const backupDir = options.backupDir ?? import_node_path.dirname(databasePath);
  const first = schema === undefined ? pending[0] : SCHEMA_DUMP;
  const backup = import_node_path.join(backupDir, `${stem(databasePath)}.before-${first.replace(/\.sql$/, "")}.sqlite`);
  backupDatabase(databasePath, backup);
  let applied;
  try {
    applied = applyMigrations(databasePath, migrations, pending, schema);
  } catch (error) {
    restoreDatabase(backup, databasePath);
    throw new MigrationRestoredError(error.migration ?? first, backup, error);
  }
  pruneBackups(databasePath, backupDir, Math.max(1, options.keepBackups ?? 3));
  return { applied, created, backup, version: stampVersion(databasePath, supported) };
}
var import_bun_sqlite, import_node_fs, import_node_path, NewerSchemaError, MigrationRestoredError, SCHEMA_DUMP = "sqlite-schema.sql";
var init_compiled_migrations = __esm(() => {
  import_bun_sqlite = __toESM(require_bun_sqlite(), 1);
  import_node_fs = __toESM(require_node_fs(), 1);
  import_node_path = __toESM(require_node_path(), 1);
  NewerSchemaError = class NewerSchemaError extends Error {
    found;
    supported;
    constructor(found, supported) {
      super(`This data was last used by a newer version of the app (schema ${found}; this version understands ${supported}). Nothing was changed.`);
      this.found = found;
      this.supported = supported;
      this.name = "NewerSchemaError";
    }
  };
  MigrationRestoredError = class MigrationRestoredError extends Error {
    migration;
    backup;
    cause;
    constructor(migration, backup, cause) {
      super(`Migration ${migration} failed, and the data was put back as it was: ${cause instanceof Error ? cause.message : String(cause)}. A copy is also at ${backup}.`);
      this.migration = migration;
      this.backup = backup;
      this.cause = cause;
      this.name = "MigrationRestoredError";
    }
  };
});

// home-app-builtin:node:os
var require_node_os = __commonJS(function(exports, module) {
  module.exports = (globalThis.__home_require || globalThis.__zigjs_require)("node:os");
});

// home-app-builtin:node:url
var require_node_url = __commonJS(function(exports, module) {
  module.exports = (globalThis.__home_require || globalThis.__zigjs_require)("node:url");
});

// home-app-builtin:node:util
var require_node_util = __commonJS(function(exports, module) {
  module.exports = (globalThis.__home_require || globalThis.__zigjs_require)("node:util");
});

// home-app-builtin:node:crypto
var require_node_crypto = __commonJS(function(exports, module) {
  module.exports = (globalThis.__home_require || globalThis.__zigjs_require)("node:crypto");
});

// ../../../../../Apps/harness/app/Desktop/launcher.ts
init_compiled_migrations();
var import_node_fs5 = __toESM(require_node_fs(), 1);
var import_node_path6 = __toESM(require_node_path(), 1);
var import_node_process4 = __toESM(require_node_process(), 1);

// ../../../../../Apps/harness/node_modules/@stacksjs/desktop-build/dist/agent-launcher.js
var import_node_fs3 = __toESM(require_node_fs(), 1);
var import_node_os = __toESM(require_node_os(), 1);
var import_node_path3 = __toESM(require_node_path(), 1);
var import_node_process = __toESM(require_node_process(), 1);
var import_node_url = __toESM(require_node_url(), 1);
var import_node_util = __toESM(require_node_util(), 1);

// ../../../../../Apps/harness/node_modules/@stacksjs/desktop-build/dist/agent.js
var import_node_crypto = __toESM(require_node_crypto(), 1);
var import_node_fs2 = __toESM(require_node_fs(), 1);
var import_node_path2 = __toESM(require_node_path(), 1);
function rememberedPort(portFile) {
  if (!portFile)
    return 0;
  try {
    const port = Number(import_node_fs2.readFileSync(portFile, "utf8").trim());
    return Number.isInteger(port) && port > 1024 && port < 65536 ? port : 0;
  } catch {
    return 0;
  }
}

// ../../../../../Apps/harness/node_modules/@stacksjs/desktop-build/dist/agent-launcher.js
var DETACHED_LOG_MAX_BYTES = 5 * 1024 * 1024;
function redactSessionTokens(text) {
  return text.replace(/([?&](?:session|launch)=)[^&#\s"'`]+/gi, "$1[redacted]");
}
function logToFileWhenDetached(logFile, isTTY = Boolean(import_node_process.default.stdout.isTTY), options = {}) {
  if (isTTY)
    return false;
  const maxBytes = options.maxBytes ?? DETACHED_LOG_MAX_BYTES;
  import_node_fs3.mkdirSync(import_node_path3.dirname(logFile), { recursive: true, mode: 448 });
  let size = 0;
  try {
    size = import_node_fs3.statSync(logFile).size;
    import_node_fs3.chmodSync(logFile, 384);
  } catch {}
  const rotate = () => {
    try {
      import_node_fs3.renameSync(logFile, `${logFile}.1`);
    } catch {}
    size = 0;
  };
  if (size > maxBytes)
    rotate();
  for (const level of ["log", "info", "warn", "error", "debug"]) {
    console[level] = (...args) => {
      try {
        const line = redactSessionTokens(`${new Date().toISOString()} ${level === "log" ? "" : `[${level}] `}${import_node_util.format(...args)}
`);
        const bytes = Buffer.byteLength(line);
        if (size > 0 && size + bytes > maxBytes)
          rotate();
        import_node_fs3.appendFileSync(logFile, line, { mode: 384 });
        size += bytes;
      } catch {}
    };
  }
  return true;
}

// ../../../../../Apps/harness/node_modules/@stacksjs/desktop-build/dist/webview-agent.js
var import_node_crypto2 = __toESM(require_node_crypto(), 1);
var import_node_fs4 = __toESM(require_node_fs(), 1);
var import_node_os2 = __toESM(require_node_os(), 1);
var import_node_path4 = __toESM(require_node_path(), 1);
var import_node_process2 = __toESM(require_node_process(), 1);
function portIsFree(port) {
  try {
    Bun.listen({ hostname: "127.0.0.1", port, socket: { data() {} } }).stop(true);
    return true;
  } catch {
    return false;
  }
}
function pickAgentPort(options = {}) {
  const wanted = options.port ?? rememberedPort(options.portFile);
  let port = wanted && portIsFree(wanted) ? wanted : 0;
  if (!port) {
    const probe = Bun.listen({ hostname: "127.0.0.1", port: 0, socket: { data() {} } });
    port = probe.port;
    probe.stop(true);
  }
  rememberPort(options.portFile, port);
  return port;
}
function rememberPort(portFile, port) {
  if (!portFile)
    return;
  try {
    import_node_fs4.mkdirSync(import_node_path4.dirname(portFile), { recursive: true });
    import_node_fs4.writeFileSync(portFile, String(port));
  } catch {}
}
function desktopAppPaths(appName, options = {}) {
  const platform = options.platform ?? import_node_process2.default.platform;
  const home = options.home ?? import_node_os2.homedir();
  const env = options.env ?? import_node_process2.default.env;
  const slug = appName.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "") || "app";
  let dataDir;
  let logFile;
  const path = platform === "win32" ? import_node_path4.win32 : import_node_path4.posix;
  if (platform === "darwin") {
    dataDir = path.join(home, "Library", "Application Support", appName);
    logFile = path.join(home, "Library", "Logs", `${appName}.log`);
  } else if (platform === "win32") {
    dataDir = path.join(env.APPDATA || path.join(home, "AppData", "Roaming"), appName);
    logFile = path.join(dataDir, "logs", `${appName}.log`);
  } else {
    dataDir = path.join(env.XDG_DATA_HOME || path.join(home, ".local", "share"), slug);
    logFile = path.join(env.XDG_STATE_HOME || path.join(home, ".local", "state"), slug, `${slug}.log`);
  }
  return { dataDir, portFile: path.join(dataDir, "agent.port"), lockFile: path.join(dataDir, "agent.lock"), logFile, updatesDir: path.join(dataDir, "updates") };
}
function widenedPath(options = {}) {
  const platform = options.platform ?? import_node_process2.default.platform;
  const home = options.home ?? import_node_os2.homedir();
  const env = options.env ?? import_node_process2.default.env;
  const current = env.PATH ?? env.Path ?? "";
  const path = platform === "win32" ? import_node_path4.win32 : import_node_path4.posix;
  const delimiter = platform === "win32" ? ";" : ":";
  const userAdded = platform === "win32" ? [path.join(home, ".bun", "bin"), path.join(env.LOCALAPPDATA || path.join(home, "AppData", "Local"), "Microsoft", "WinGet", "Links"), path.join(home, "scoop", "shims"), path.join(env.ProgramFiles || "C:\\Program Files", "Git", "cmd")] : [path.join(home, ".local", "bin"), path.join(home, ".bun", "bin"), path.join(home, ".npm-global", "bin"), path.join(home, ".cargo", "bin"), ...platform === "darwin" ? ["/opt/homebrew/bin"] : ["/home/linuxbrew/.linuxbrew/bin", "/snap/bin"], "/usr/local/bin"];
  const systemFallback = platform === "win32" ? [] : ["/usr/bin", "/bin", "/usr/sbin", "/sbin"];
  const systemSet = new Set(systemFallback);
  const currentEntries = current.split(delimiter).filter(Boolean);
  const customCurrent = currentEntries.filter((entry) => !systemSet.has(entry));
  const seen = new Set;
  return [...userAdded, ...customCurrent, ...currentEntries, ...systemFallback].filter((entry) => {
    if (!entry || seen.has(entry))
      return false;
    seen.add(entry);
    return true;
  }).join(delimiter);
}
function applyWidenedPath() {
  const path = widenedPath();
  import_node_process2.default.env.PATH = path;
  if (import_node_process2.default.platform === "win32" && import_node_process2.default.env.Path !== undefined)
    import_node_process2.default.env.Path = path;
}

// ../../../../../Apps/harness/app/Desktop/shell-path.ts
var import_node_path5 = __toESM(require_node_path(), 1);
var import_node_process3 = __toESM(require_node_process(), 1);
async function loginShellPath(shell = import_node_process3.default.env.SHELL, timeoutMs = 4000) {
  if (!shell)
    return "";
  const mark = "__harness_path__";
  try {
    const child = Bun.spawn([shell, "-ilc", `printf '%s' "${mark}\${PATH}${mark}"`], {
      stdin: "ignore",
      stdout: "pipe",
      stderr: "ignore",
      timeout: timeoutMs,
      killSignal: "SIGKILL"
    });
    return (await new Response(child.stdout).text()).split(mark)[1] ?? "";
  } catch {
    return "";
  }
}
function joinPaths(...paths) {
  return [...new Set(paths.flatMap((path) => (path ?? "").split(import_node_path5.delimiter)).filter(Boolean))].join(import_node_path5.delimiter);
}

// ../../../../../Apps/harness/app/Desktop/launcher.ts
var resources = import_node_path6.join(import_node_path6.dirname(import_node_process4.default.execPath), "../Resources");
var app = import_node_path6.join(resources, "app");
var main = import_node_path6.join(app, "packages/server/bundle/main.js");
var earlier = desktopAppPaths("Harness");
var current = desktopAppPaths("Buddy");
var holdsDatabase = (folder) => import_node_fs5.existsSync(import_node_path6.join(folder, "database/stacks.sqlite"));
var paths = !holdsDatabase(current.dataDir) && holdsDatabase(earlier.dataDir) ? earlier : current;
logToFileWhenDetached(paths.logFile);
async function start() {
  const dataDir = import_node_process4.default.env.HARNESS_DATA_DIR || paths.dataDir;
  import_node_fs5.mkdirSync(import_node_path6.join(dataDir, "database"), { recursive: true, mode: 448 });
  applyWidenedPath();
  import_node_process4.default.env.PATH = joinPaths(await loginShellPath(), import_node_process4.default.env.PATH);
  const databasePath = import_node_path6.join(dataDir, "database/stacks.sqlite");
  if (!import_node_fs5.existsSync(databasePath)) {
    import_node_fs5.copyFileSync(import_node_path6.join(app, "database/template.sqlite"), databasePath);
    import_node_fs5.chmodSync(databasePath, 384);
  }
  const directory = import_node_path6.join(app, "database/migrations");
  const migrations = Object.fromEntries(import_node_fs5.readdirSync(directory).filter((name) => name.endsWith(".sql")).sort().map((name) => [name, import_node_fs5.readFileSync(import_node_path6.join(directory, name), "utf8")]));
  const { applied, backup } = migrateCompiledDatabase({
    databasePath,
    migrations,
    backupDir: import_node_path6.join(dataDir, "database/backups")
  });
  if (applied.length)
    console.log(`Applied ${applied.length} database change(s).${backup ? ` The previous database is at ${backup}.` : ""}`);
  const child = Bun.spawn([import_node_path6.join(resources, "bun"), main, ...import_node_process4.default.argv.slice(2)], {
    cwd: app,
    env: {
      ...import_node_process4.default.env,
      HARNESS_DATA_DIR: dataDir,
      HARNESS_PORT: String(pickAgentPort({ port: Number(import_node_process4.default.env.HARNESS_PORT) || undefined, portFile: import_node_path6.join(dataDir, "host.port") })),
      CRAFT_BIN: import_node_path6.join(import_node_path6.dirname(import_node_process4.default.execPath), "craft-runtime")
    },
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe"
  });
  let stopping = false;
  for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) {
    import_node_process4.default.on(signal, () => {
      stopping = true;
      child.kill(signal);
    });
  }
  await Promise.all([forward(child.stdout, console.log), forward(child.stderr, console.error)]);
  const code = await child.exited;
  return stopping ? 0 : code;
}
async function forward(stream, write) {
  let rest = "";
  const decoder = new TextDecoder;
  for await (const chunk of stream) {
    const lines = (rest + decoder.decode(chunk, { stream: true })).split(`
`);
    rest = lines.pop() ?? "";
    lines.forEach((line) => write(line));
  }
  if (rest)
    write(rest);
}
function explain(reason) {
  console.error(reason);
  if (import_node_process4.default.env.HARNESS_DESKTOP_QUIET)
    return;
  Bun.spawnSync(["osascript", "-e", "on run argv", "-e", 'display alert "Buddy could not start" message (item 1 of argv) as critical', "-e", "end run", `${reason}

Log: ${paths.logFile}`]);
}
try {
  if (!import_node_fs5.existsSync(main))
    throw new Error("Part of the app is missing. Install Buddy again.");
  const code = await start();
  if (code !== 0)
    explain(`Buddy stopped unexpectedly (code ${code}).`);
  import_node_process4.default.exit(code);
} catch (error) {
  explain(error instanceof Error ? error.message : String(error));
  import_node_process4.default.exit(1);
}

})().catch(e => { console.error(e && e.stack ? e.stack : String(e)); process.exit(1); });
