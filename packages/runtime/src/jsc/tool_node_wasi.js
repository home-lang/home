// Lazy-loaded node:wasi compatibility module.
globalThis.__home_tool_init_wasi = function(deps) {
  'use strict';
  const { builtins, Buffer, nodeErr } = deps;
    const WASI_ESUCCESS = 0;
    const WASI_EBADF = 8;
    const WASI_EINVAL = 28;
    const WASI_ENOSYS = 52;
    const kWasiExit = Symbol('kWasiExit');

    class WASI {
      constructor(options = {}) {
        if (options !== undefined && (typeof options !== 'object' || options === null)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const opts = options || {};
        if (opts.version !== 'preview1' && opts.version !== 'unstable') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.version' is invalid. Received '${opts.version}'`, TypeError);
        }
        if (opts.args !== undefined) {
          if (!Array.isArray(opts.args)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.args" property must be an instance of Array.', TypeError);
          }
          for (let i = 0; i < opts.args.length; i++) {
            if (typeof opts.args[i] !== 'string') {
              throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.args[${i}]" property must be of type string.`, TypeError);
            }
          }
        }
        if (opts.env !== undefined && (typeof opts.env !== 'object' || opts.env === null)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.env" property must be of type object.', TypeError);
        }
        if (opts.preopens !== undefined && (typeof opts.preopens !== 'object' || opts.preopens === null)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.preopens" property must be of type object.', TypeError);
        }
        if (opts.returnOnExit !== undefined && typeof opts.returnOnExit !== 'boolean') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.returnOnExit" property must be of type boolean.', TypeError);
        }
        for (const fdKey of ['stdin', 'stdout', 'stderr']) {
          if (opts[fdKey] !== undefined) {
            if (typeof opts[fdKey] !== 'number') {
              throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.${fdKey}" property must be of type number.`, TypeError);
            }
            if (!Number.isInteger(opts[fdKey]) || opts[fdKey] < 0 || opts[fdKey] > 0x7fffffff) {
              throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.${fdKey}" is out of range.`, RangeError);
            }
          }
        }
        this._version = opts.version;
        this._args = Array.isArray(opts.args) ? opts.args.slice() : [];
        this._env = [];
        if (opts.env && typeof opts.env === 'object') {
          for (const [k, v] of Object.entries(opts.env)) {
            if (v !== undefined) this._env.push(`${k}=${v}`);
          }
        }
        this._preopens = [];
        if (opts.preopens && typeof opts.preopens === 'object') {
          let fd = 3;
          for (const [guest, host] of Object.entries(opts.preopens)) {
            if (typeof host !== 'string') {
              throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.preopens['${guest}']" property must be of type string.`, TypeError);
            }
            this._preopens.push({ fd: fd++, guest: String(guest), host });
          }
        }
        this._returnOnExit = opts.returnOnExit !== false;
        this._stdin = typeof opts.stdin === 'number' ? opts.stdin : 0;
        this._stdout = typeof opts.stdout === 'number' ? opts.stdout : 1;
        this._stderr = typeof opts.stderr === 'number' ? opts.stderr : 2;
        this._started = false;
        this._memory = null;

        const self = this;
        const getView = () => {
          if (!self._memory) throw new Error('WASI memory is not initialized');
          return new DataView(self._memory.buffer);
        };
        const getBytes = () => new Uint8Array(self._memory.buffer);

        this.wasiImport = {
          args_sizes_get(argcPtr, argvBufSizePtr) {
            const view = getView();
            let total = 0;
            for (const a of self._args) total += Buffer.byteLength(a, 'utf8') + 1;
            view.setUint32(argcPtr, self._args.length, true);
            view.setUint32(argvBufSizePtr, total, true);
            return WASI_ESUCCESS;
          },
          args_get(argvPtr, argvBufPtr) {
            const view = getView();
            const mem = getBytes();
            let bufOff = argvBufPtr;
            for (let i = 0; i < self._args.length; i++) {
              view.setUint32(argvPtr + i * 4, bufOff, true);
              const enc = Buffer.from(self._args[i], 'utf8');
              mem.set(enc, bufOff);
              mem[bufOff + enc.length] = 0;
              bufOff += enc.length + 1;
            }
            return WASI_ESUCCESS;
          },
          environ_sizes_get(countPtr, bufSizePtr) {
            const view = getView();
            let total = 0;
            for (const e of self._env) total += Buffer.byteLength(e, 'utf8') + 1;
            view.setUint32(countPtr, self._env.length, true);
            view.setUint32(bufSizePtr, total, true);
            return WASI_ESUCCESS;
          },
          environ_get(envPtr, envBufPtr) {
            const view = getView();
            const mem = getBytes();
            let bufOff = envBufPtr;
            for (let i = 0; i < self._env.length; i++) {
              view.setUint32(envPtr + i * 4, bufOff, true);
              const enc = Buffer.from(self._env[i], 'utf8');
              mem.set(enc, bufOff);
              mem[bufOff + enc.length] = 0;
              bufOff += enc.length + 1;
            }
            return WASI_ESUCCESS;
          },
          clock_res_get(clockId, resPtr) {
            if (clockId < 0 || clockId > 3) return WASI_EINVAL;
            getView().setBigUint64(resPtr, 1000n, true);
            return WASI_ESUCCESS;
          },
          clock_time_get(clockId, _precision, timePtr) {
            let ns;
            if (clockId === 0) ns = BigInt(Date.now()) * 1000000n;
            else if (clockId === 1 || clockId === 2 || clockId === 3) {
              ns = (globalThis.process && globalThis.process.hrtime && typeof globalThis.process.hrtime.bigint === 'function')
                ? globalThis.process.hrtime.bigint()
                : BigInt(Math.round((globalThis.performance ? globalThis.performance.now() : Date.now()) * 1e6));
            } else {
              return WASI_EINVAL;
            }
            getView().setBigUint64(timePtr, ns, true);
            return WASI_ESUCCESS;
          },
          random_get(bufPtr, bufLen) {
            const mem = getBytes();
            const slice = mem.subarray(bufPtr, bufPtr + bufLen);
            if (builtins.crypto && typeof builtins.crypto.randomFillSync === 'function') {
              builtins.crypto.randomFillSync(slice);
            } else {
              for (let i = 0; i < slice.length; i++) slice[i] = (Math.random() * 256) | 0;
            }
            return WASI_ESUCCESS;
          },
          fd_write(fd, iovsPtr, iovsLen, nwrittenPtr) {
            const view = getView();
            const mem = getBytes();
            let total = 0;
            for (let i = 0; i < iovsLen; i++) {
              const ptr = view.getUint32(iovsPtr + i * 8, true);
              const len = view.getUint32(iovsPtr + i * 8 + 4, true);
              const chunk = Buffer.from(mem.subarray(ptr, ptr + len));
              if (fd === 1 && globalThis.process && globalThis.process.stdout && typeof globalThis.process.stdout.write === 'function') {
                globalThis.process.stdout.write(chunk);
              } else if (fd === 2 && globalThis.process && globalThis.process.stderr && typeof globalThis.process.stderr.write === 'function') {
                globalThis.process.stderr.write(chunk);
              } else if (builtins.fs && typeof builtins.fs.writeSync === 'function') {
                try { builtins.fs.writeSync(fd, chunk); } catch { return WASI_EBADF; }
              } else {
                return WASI_EBADF;
              }
              total += len;
            }
            view.setUint32(nwrittenPtr, total, true);
            return WASI_ESUCCESS;
          },
          fd_read(fd, iovsPtr, iovsLen, nreadPtr) {
            const view = getView();
            const mem = getBytes();
            let total = 0;
            for (let i = 0; i < iovsLen; i++) {
              const ptr = view.getUint32(iovsPtr + i * 8, true);
              const len = view.getUint32(iovsPtr + i * 8 + 4, true);
              if (builtins.fs && typeof builtins.fs.readSync === 'function') {
                try {
                  const target = Buffer.allocUnsafe(len);
                  const n = builtins.fs.readSync(fd, target, 0, len, null);
                  mem.set(target.subarray(0, n), ptr);
                  total += n;
                  if (n < len) break;
                } catch { return WASI_EBADF; }
              } else {
                return WASI_EBADF;
              }
            }
            view.setUint32(nreadPtr, total, true);
            return WASI_ESUCCESS;
          },
          fd_close(fd) {
            if (fd <= 2) return WASI_ESUCCESS;
            if (builtins.fs && typeof builtins.fs.closeSync === 'function') {
              try { builtins.fs.closeSync(fd); return WASI_ESUCCESS; } catch { return WASI_EBADF; }
            }
            return WASI_EBADF;
          },
          fd_fdstat_get(fd, statPtr) {
            const view = getView();
            const isStd = fd === 0 || fd === 1 || fd === 2;
            const isPreopen = self._preopens.some((p) => p.fd === fd);
            if (!isStd && !isPreopen) return WASI_EBADF;
            view.setUint8(statPtr, isPreopen ? 3 : 2); // DIRECTORY : CHARACTER_DEVICE
            view.setUint16(statPtr + 2, 0, true);
            view.setBigUint64(statPtr + 8, 0xffffffffffffffffn, true);
            view.setBigUint64(statPtr + 16, 0xffffffffffffffffn, true);
            return WASI_ESUCCESS;
          },
          fd_prestat_get(fd, bufPtr) {
            const entry = self._preopens.find((p) => p.fd === fd);
            if (!entry) return WASI_EBADF;
            const view = getView();
            view.setUint8(bufPtr, 0); // PREOPENTYPE_DIR
            view.setUint32(bufPtr + 4, Buffer.byteLength(entry.guest, 'utf8'), true);
            return WASI_ESUCCESS;
          },
          fd_prestat_dir_name(fd, pathPtr, pathLen) {
            const entry = self._preopens.find((p) => p.fd === fd);
            if (!entry) return WASI_EBADF;
            const enc = Buffer.from(entry.guest, 'utf8');
            getBytes().set(enc.subarray(0, pathLen), pathPtr);
            return WASI_ESUCCESS;
          },
          fd_seek() { return WASI_ENOSYS; },
          fd_tell() { return WASI_ENOSYS; },
          fd_advise() { return WASI_ESUCCESS; },
          fd_allocate() { return WASI_ENOSYS; },
          fd_fdstat_set_flags() { return WASI_ENOSYS; },
          fd_fdstat_set_rights() { return WASI_ENOSYS; },
          fd_filestat_get() { return WASI_ENOSYS; },
          fd_filestat_set_size() { return WASI_ENOSYS; },
          fd_filestat_set_times() { return WASI_ENOSYS; },
          fd_pread() { return WASI_ENOSYS; },
          fd_pwrite() { return WASI_ENOSYS; },
          fd_readdir() { return WASI_ENOSYS; },
          fd_renumber() { return WASI_ENOSYS; },
          fd_sync() { return WASI_ESUCCESS; },
          fd_datasync() { return WASI_ESUCCESS; },
          path_create_directory() { return WASI_ENOSYS; },
          path_filestat_get() { return WASI_ENOSYS; },
          path_filestat_set_times() { return WASI_ENOSYS; },
          path_link() { return WASI_ENOSYS; },
          path_open() { return WASI_ENOSYS; },
          path_readlink() { return WASI_ENOSYS; },
          path_remove_directory() { return WASI_ENOSYS; },
          path_rename() { return WASI_ENOSYS; },
          path_symlink() { return WASI_ENOSYS; },
          path_unlink_file() { return WASI_ENOSYS; },
          poll_oneoff() { return WASI_ENOSYS; },
          proc_raise() { return WASI_ENOSYS; },
          sock_accept() { return WASI_ENOSYS; },
          sock_recv() { return WASI_ENOSYS; },
          sock_send() { return WASI_ENOSYS; },
          sock_shutdown() { return WASI_ENOSYS; },
          proc_exit(code) {
            const exitCode = Number(code) | 0;
            if (self._returnOnExit) {
              const sentinel = { [kWasiExit]: exitCode };
              throw sentinel;
            }
            if (globalThis.process && typeof globalThis.process.exit === 'function') {
              globalThis.process.exit(exitCode);
            }
            throw new Error(`WASI proc_exit(${exitCode})`);
          },
          sched_yield() { return WASI_ESUCCESS; },
        };
      }
      getImportObject() {
        const ns = this._version === 'unstable' ? 'wasi_unstable' : 'wasi_snapshot_preview1';
        return { [ns]: this.wasiImport };
      }
      start(instance) {
        if (this._started) throw nodeErr('ERR_WASI_ALREADY_STARTED', 'WASI instance has already started');
        if (!instance || typeof instance !== 'object' || !instance.exports) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "instance" argument must be an instance of WebAssembly.Instance.', TypeError);
        }
        if (!instance.exports.memory || (typeof WebAssembly !== 'undefined' && typeof WebAssembly.Memory === 'function' && !(instance.exports.memory instanceof WebAssembly.Memory))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "instance.exports.memory" property must be an instance of WebAssembly.Memory.', TypeError);
        }
        if (typeof instance.exports._start !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "instance.exports._start" property must be of type function.', TypeError);
        }
        if (instance.exports._initialize !== undefined) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "instance.exports._initialize" property must be undefined.', TypeError);
        }
        this._started = true;
        this._memory = instance.exports.memory;
        try {
          instance.exports._start();
          return 0;
        } catch (err) {
          if (err && typeof err === 'object' && kWasiExit in err) return err[kWasiExit];
          throw err;
        }
      }
      initialize(instance) {
        if (this._started) throw nodeErr('ERR_WASI_ALREADY_STARTED', 'WASI instance has already started');
        if (!instance || typeof instance !== 'object' || !instance.exports) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "instance" argument must be an instance of WebAssembly.Instance.', TypeError);
        }
        if (!instance.exports.memory || (typeof WebAssembly !== 'undefined' && typeof WebAssembly.Memory === 'function' && !(instance.exports.memory instanceof WebAssembly.Memory))) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "instance.exports.memory" property must be an instance of WebAssembly.Memory.', TypeError);
        }
        if (instance.exports._start !== undefined) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "instance.exports._start" property must be undefined.', TypeError);
        }
        if (instance.exports._initialize !== undefined && typeof instance.exports._initialize !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "instance.exports._initialize" property must be of type function.', TypeError);
        }
        this._started = true;
        this._memory = instance.exports.memory;
        if (typeof instance.exports._initialize === 'function') {
          instance.exports._initialize();
        }
      }
    }
    return { WASI };
};
