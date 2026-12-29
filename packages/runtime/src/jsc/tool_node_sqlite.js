// Lazy-loaded node:sqlite (Node 22+ DatabaseSync & StatementSync backed by bun:sqlite).
globalThis.__home_tool_init_node_sqlite = function(deps) {
  'use strict';
  const { builtins, Buffer } = deps;
    if (!builtins['node:sqlite'] && builtins['bun:sqlite'] && builtins['bun:sqlite'].Database) {
      const BunDb = builtins['bun:sqlite'].Database;
      const kSqliteDb = Symbol('kSqliteDb');
      const kSqliteStmt = Symbol('kSqliteStmt');
      const kSqliteOpts = Symbol('kSqliteOpts');
      const kSqliteSql = Symbol('kSqliteSql');
      const kSqliteOpen = Symbol('kSqliteOpen');
      const kSqliteLoc = Symbol('kSqliteLoc');
      const kSqliteSecret = Symbol('kSqliteSecret');

      function sqliteTypeErr(code, message) {
        const err = new TypeError(message);
        err.code = code;
        return err;
      }

      function normalizeSqliteLocation(location) {
        if (typeof location === 'string') return location;
        if (Buffer.isBuffer(location) || location instanceof Uint8Array) return Buffer.from(location).toString('utf8');
        if (location && typeof location === 'object' && location.protocol === 'file:' && builtins.url && typeof builtins.url.fileURLToPath === 'function') {
          return builtins.url.fileURLToPath(location);
        }
        throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "location" argument must be of type string or an instance of Buffer or URL.');
      }

      function toNullProtoRow(row) {
        if (row === null || row === undefined) return undefined;
        const out = Object.create(null);
        const keys = Object.keys(row);
        for (let i = 0; i < keys.length; i++) out[keys[i]] = row[keys[i]];
        return out;
      }

      function prepareSqliteArgs(params, allowBare, allowUnknown) {
        if (!params.length) return params;
        const first = params[0];
        if (first !== null && typeof first === 'object' && !Array.isArray(first) && !ArrayBuffer.isView(first) && !(first instanceof ArrayBuffer)) {
          if (params.length === 1) {
            if (!allowBare) return [first];
            return [first];
          }
          // Node allows (namedParams, ...positionalParams)
          return params;
        }
        return params;
      }

      class StatementSync {
        constructor(secret, db, rawStmt, sql, opts) {
          if (secret !== kSqliteSecret) {
            throw sqliteTypeErr('ERR_ILLEGAL_CONSTRUCTOR', 'Illegal constructor');
          }
          this[kSqliteDb] = db;
          this[kSqliteStmt] = rawStmt;
          this[kSqliteSql] = sql;
          this[kSqliteOpts] = {
            readBigInts: Boolean(opts.readBigInts),
            returnArrays: Boolean(opts.returnArrays),
            allowBareNamedParameters: opts.allowBareNamedParameters !== false,
            allowUnknownNamedParameters: Boolean(opts.allowUnknownNamedParameters),
          };
          if (this[kSqliteOpts].readBigInts && typeof rawStmt.safeIntegers === 'function') {
            rawStmt.safeIntegers(true);
          }
        }
        get sourceSQL() { return this[kSqliteSql]; }
        get expandedSQL() {
          try { return String(this[kSqliteStmt].toString()); }
          catch { return this[kSqliteSql]; }
        }
        run(...params) {
          if (!this[kSqliteDb] || !this[kSqliteDb].isOpen) throw new Error('database is not open');
          const args = prepareSqliteArgs(params, this[kSqliteOpts].allowBareNamedParameters, this[kSqliteOpts].allowUnknownNamedParameters);
          const res = this[kSqliteStmt].run(...args);
          const big = this[kSqliteOpts].readBigInts;
          return {
            changes: big ? BigInt(res.changes) : Number(res.changes),
            lastInsertRowid: big ? BigInt(res.lastInsertRowid) : Number(res.lastInsertRowid),
          };
        }
        get(...params) {
          if (!this[kSqliteDb] || !this[kSqliteDb].isOpen) throw new Error('database is not open');
          const args = prepareSqliteArgs(params, this[kSqliteOpts].allowBareNamedParameters, this[kSqliteOpts].allowUnknownNamedParameters);
          if (this[kSqliteOpts].returnArrays) {
            const rows = this[kSqliteStmt].values(...args);
            return rows.length > 0 ? rows[0] : undefined;
          }
          const row = this[kSqliteStmt].get(...args);
          return row === null || row === undefined ? undefined : toNullProtoRow(row);
        }
        all(...params) {
          if (!this[kSqliteDb] || !this[kSqliteDb].isOpen) throw new Error('database is not open');
          const args = prepareSqliteArgs(params, this[kSqliteOpts].allowBareNamedParameters, this[kSqliteOpts].allowUnknownNamedParameters);
          if (this[kSqliteOpts].returnArrays) {
            return this[kSqliteStmt].values(...args);
          }
          const rows = this[kSqliteStmt].all(...args);
          return rows.map(toNullProtoRow);
        }
        *iterate(...params) {
          if (!this[kSqliteDb] || !this[kSqliteDb].isOpen) throw new Error('database is not open');
          const args = prepareSqliteArgs(params, this[kSqliteOpts].allowBareNamedParameters, this[kSqliteOpts].allowUnknownNamedParameters);
          if (this[kSqliteOpts].returnArrays) {
            const rows = this[kSqliteStmt].values(...args);
            for (let i = 0; i < rows.length; i++) yield rows[i];
            return;
          }
          for (const row of this[kSqliteStmt].iterate(...args)) {
            yield toNullProtoRow(row);
          }
        }
        columns() {
          const names = this[kSqliteStmt].columnNames || [];
          return names.map((name) => ({ name, column: name, database: null, table: null, type: null }));
        }
        setReadBigInts(enabled) {
          if (typeof enabled !== 'boolean') throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "enabled" argument must be of type boolean.');
          this[kSqliteOpts].readBigInts = enabled;
          if (typeof this[kSqliteStmt].safeIntegers === 'function') this[kSqliteStmt].safeIntegers(enabled);
        }
        setReturnArrays(enabled) {
          if (typeof enabled !== 'boolean') throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "enabled" argument must be of type boolean.');
          this[kSqliteOpts].returnArrays = enabled;
        }
        setAllowBareNamedParameters(enabled) {
          if (typeof enabled !== 'boolean') throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "enabled" argument must be of type boolean.');
          this[kSqliteOpts].allowBareNamedParameters = enabled;
        }
        setAllowUnknownNamedParameters(enabled) {
          if (typeof enabled !== 'boolean') throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "enabled" argument must be of type boolean.');
          this[kSqliteOpts].allowUnknownNamedParameters = enabled;
        }
      }

      class DatabaseSync {
        constructor(location, options = {}) {
          const loc = normalizeSqliteLocation(location);
          if (options !== undefined && (typeof options !== 'object' || options === null)) {
            throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
          }
          const opts = options || {};
          for (const boolKey of [
            'open', 'readOnly', 'enableForeignKeyConstraints', 'readBigInts',
            'returnArrays', 'allowBareNamedParameters', 'allowUnknownNamedParameters',
            'enableDoubleQuotedStringLiterals', 'defensive', 'allowExtension',
          ]) {
            if (opts[boolKey] !== undefined && typeof opts[boolKey] !== 'boolean') {
              throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', `The "options.${boolKey}" property must be of type boolean.`);
            }
          }
          if (opts.timeout !== undefined) {
            if (typeof opts.timeout !== 'number') {
              throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "options.timeout" property must be of type number.');
            }
            if (!Number.isInteger(opts.timeout) || opts.timeout < 0) {
              throw Object.assign(new RangeError('The value of "options.timeout" is out of range.'), { code: 'ERR_OUT_OF_RANGE' });
            }
          }
          this[kSqliteLoc] = loc;
          this[kSqliteOpts] = {
            open: opts.open !== false,
            readOnly: Boolean(opts.readOnly),
            enableForeignKeyConstraints: opts.enableForeignKeyConstraints !== false,
            readBigInts: Boolean(opts.readBigInts),
            returnArrays: Boolean(opts.returnArrays),
            allowBareNamedParameters: opts.allowBareNamedParameters !== false,
            allowUnknownNamedParameters: Boolean(opts.allowUnknownNamedParameters),
            allowExtension: Boolean(opts.allowExtension),
            timeout: typeof opts.timeout === 'number' ? opts.timeout : 0,
          };
          this[kSqliteDb] = null;
          this[kSqliteOpen] = false;
          if (this[kSqliteOpts].open) this.open();
        }
        get isOpen() { return this[kSqliteOpen]; }
        get isTransaction() {
          return this[kSqliteOpen] && this[kSqliteDb] ? Boolean(this[kSqliteDb].inTransaction) : false;
        }
        location(dbName = 'main') {
          if (!this[kSqliteOpen]) throw new Error('database is not open');
          if (typeof dbName !== 'string') throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "dbName" argument must be of type string.');
          if (dbName !== 'main') return null;
          const loc = this[kSqliteLoc];
          return (!loc || loc === ':memory:') ? null : loc;
        }
        open() {
          if (this[kSqliteOpen]) throw new Error('database is already open');
          const o = this[kSqliteOpts];
          const bunOpts = {
            readonly: o.readOnly,
            safeIntegers: o.readBigInts,
            strict: !o.allowBareNamedParameters,
          };
          if (!o.readOnly) { bunOpts.readwrite = true; bunOpts.create = true; }
          this[kSqliteDb] = new BunDb(this[kSqliteLoc], bunOpts);
          this[kSqliteOpen] = true;
          if (!o.readOnly) {
            try { this[kSqliteDb].exec(o.enableForeignKeyConstraints ? 'PRAGMA foreign_keys = ON' : 'PRAGMA foreign_keys = OFF'); } catch {}
          }
          if (o.timeout > 0) {
            try { this[kSqliteDb].exec(`PRAGMA busy_timeout = ${Math.trunc(o.timeout)}`); } catch {}
          }
        }
        close() {
          if (!this[kSqliteOpen]) throw new Error('database is not open');
          this[kSqliteDb].close(true);
          this[kSqliteOpen] = false;
          this[kSqliteDb] = null;
        }
        exec(sql) {
          if (!this[kSqliteOpen]) throw new Error('database is not open');
          if (typeof sql !== 'string') throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "sql" argument must be of type string.');
          this[kSqliteDb].exec(sql);
        }
        prepare(sql) {
          if (!this[kSqliteOpen]) throw new Error('database is not open');
          if (typeof sql !== 'string') throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "sql" argument must be of type string.');
          const rawStmt = this[kSqliteDb].prepare(sql);
          return new StatementSync(kSqliteSecret, this, rawStmt, sql, this[kSqliteOpts]);
        }
        enableLoadExtension(allow) {
          if (!this[kSqliteOpen]) throw new Error('database is not open');
          if (typeof allow !== 'boolean') {
            throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "allow" argument must be of type boolean.');
          }
          if (allow && !this[kSqliteOpts].allowExtension) {
            throw Object.assign(new Error('Cannot enable extension loading because allowExtension option was not set'), { code: 'ERR_INVALID_STATE' });
          }
          this[kSqliteOpts].allowExtension = allow;
        }
        loadExtension(pathArg, entryPoint) {
          if (!this[kSqliteOpen]) throw new Error('database is not open');
          if (typeof pathArg !== 'string') {
            throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "path" argument must be of type string.');
          }
          if (entryPoint !== undefined && typeof entryPoint !== 'string') {
            throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "entryPoint" argument must be of type string.');
          }
          if (!this[kSqliteOpts].allowExtension) {
            throw Object.assign(new Error('Extension loading is not allowed'), { code: 'ERR_INVALID_STATE' });
          }
          if (typeof this[kSqliteDb].loadExtension === 'function') {
            this[kSqliteDb].loadExtension(pathArg, entryPoint);
          } else {
            throw new Error('SQLite loadExtension is not supported in this build');
          }
        }
        setAuthorizer(cb) {
          if (!this[kSqliteOpen]) throw new Error('database is not open');
          if (cb !== null && typeof cb !== 'function') {
            throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function or null.');
          }
          this._authorizer = cb;
        }
        function(name, optionsOrFn, maybeFn) {
          if (!this[kSqliteOpen]) throw new Error('database is not open');
          if (typeof name !== 'string') throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "name" argument must be of type string.');
          const fn = typeof optionsOrFn === 'function' ? optionsOrFn : maybeFn;
          const opts = typeof optionsOrFn === 'function' ? {} : optionsOrFn;
          if (opts !== undefined && (typeof opts !== 'object' || opts === null)) {
            throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
          }
          if (typeof fn !== 'function') throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "function" argument must be of type function.');
          if (typeof this[kSqliteDb].function === 'function') {
            this[kSqliteDb].function(name, opts, fn);
          } else {
            throw new Error('SQLite custom functions are not supported by the underlying driver');
          }
        }
        aggregate(name, options) {
          if (!this[kSqliteOpen]) throw new Error('database is not open');
          if (typeof name !== 'string') throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "name" argument must be of type string.');
          if (typeof options !== 'object' || options === null) {
            throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.');
          }
          if (typeof options.step !== 'function') {
            throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "options.step" property must be of type function.');
          }
          if (options.result !== undefined && typeof options.result !== 'function') {
            throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "options.result" property must be of type function.');
          }
          if (typeof this[kSqliteDb].aggregate === 'function') {
            this[kSqliteDb].aggregate(name, options);
          } else {
            throw new Error('SQLite custom aggregates are not supported by the underlying driver');
          }
        }
        createTagStore(maxSize = 1000) {
          if (!Number.isInteger(maxSize) || maxSize < 0) {
            throw Object.assign(new RangeError('The value of "maxSize" is out of range.'), { code: 'ERR_OUT_OF_RANGE' });
          }
          const db = this;
          const cache = new Map();
          const getStmt = (strings) => {
            const sql = strings.join('?');
            let stmt = cache.get(sql);
            if (!stmt) {
              stmt = db.prepare(sql);
              if (maxSize > 0) {
                if (cache.size >= maxSize) cache.delete(cache.keys().next().value);
                cache.set(sql, stmt);
              }
            }
            return stmt;
          };
          return {
            get db() { return db; },
            get capacity() { return maxSize; },
            get size() { return cache.size; },
            clear() { cache.clear(); },
            run(strings, ...values) { return getStmt(strings).run(...values); },
            get(strings, ...values) { return getStmt(strings).get(...values); },
            all(strings, ...values) { return getStmt(strings).all(...values); },
            iterate(strings, ...values) { return getStmt(strings).iterate(...values); },
          };
        }
      }
      if (typeof Symbol.dispose === 'symbol') {
        Object.defineProperty(DatabaseSync.prototype, Symbol.dispose, {
          value() { if (this[kSqliteOpen]) this.close(); },
          configurable: true,
        });
      }

      const sqliteConstants = Object.freeze({
        SQLITE_CHANGESET_OMIT: 0,
        SQLITE_CHANGESET_REPLACE: 1,
        SQLITE_CHANGESET_ABORT: 2,
        SQLITE_CHANGESET_DATA: 1,
        SQLITE_CHANGESET_NOTFOUND: 2,
        SQLITE_CHANGESET_CONFLICT: 3,
        SQLITE_CHANGESET_CONSTRAINT: 4,
        SQLITE_CHANGESET_FOREIGN_KEY: 5,
        SQLITE_OK: 0,
        SQLITE_DENY: 1,
        SQLITE_IGNORE: 2,
        SQLITE_CREATE_INDEX: 1,
        SQLITE_CREATE_TABLE: 2,
        SQLITE_CREATE_TEMP_INDEX: 3,
        SQLITE_CREATE_TEMP_TABLE: 4,
        SQLITE_CREATE_TEMP_TRIGGER: 5,
        SQLITE_CREATE_TEMP_VIEW: 6,
        SQLITE_CREATE_TRIGGER: 7,
        SQLITE_CREATE_VIEW: 8,
        SQLITE_DELETE: 9,
        SQLITE_DROP_INDEX: 10,
        SQLITE_DROP_TABLE: 11,
        SQLITE_DROP_TEMP_INDEX: 12,
        SQLITE_DROP_TEMP_TABLE: 13,
        SQLITE_DROP_TEMP_TRIGGER: 14,
        SQLITE_DROP_TEMP_VIEW: 15,
        SQLITE_DROP_TRIGGER: 16,
        SQLITE_DROP_VIEW: 17,
        SQLITE_INSERT: 18,
        SQLITE_PRAGMA: 19,
        SQLITE_READ: 20,
        SQLITE_SELECT: 21,
        SQLITE_TRANSACTION: 22,
        SQLITE_UPDATE: 23,
        SQLITE_ATTACH: 24,
        SQLITE_DETACH: 25,
        SQLITE_ALTER_TABLE: 26,
        SQLITE_REINDEX: 27,
        SQLITE_ANALYZE: 28,
        SQLITE_CREATE_VTABLE: 29,
        SQLITE_DROP_VTABLE: 30,
        SQLITE_FUNCTION: 31,
        SQLITE_SAVEPOINT: 32,
        SQLITE_COPY: 0,
        SQLITE_RECURSIVE: 33,
      });
      async function backup(sourceDb, pathArg, options) {
        if (!(sourceDb instanceof DatabaseSync)) {
          throw sqliteTypeErr('ERR_INVALID_ARG_TYPE', 'The "sourceDb" argument must be an instance of DatabaseSync.');
        }
        const dest = normalizeSqliteLocation(pathArg);
        const escaped = dest.replace(/'/g, "''");
        sourceDb.exec(`VACUUM INTO '${escaped}'`);
        if (options && typeof options.progress === 'function') {
          options.progress({ totalPages: 1, remainingPages: 0 });
        }
        return 1;
      }
      builtins['node:sqlite'] = { DatabaseSync, StatementSync, constants: sqliteConstants, backup };
    }

  return builtins['node:sqlite'];
};
