// Bun.spawn, node:child_process and the message channel between processes.
// The channel follows Bun's src/jsc/ipc.zig, the module Bun's child_process.ts.
globalThis.__home_tool_subprocess_factory = function (host) {
  'use strict';
  const { EventEmitter, Buffer, process, builtins, native, openReader, openWriter } = host;
  const inspect = value => builtins.util.inspect(value);
  const nextTick = (fn, ...args) => process.nextTick(fn, ...args);

  // ---- Errors ----
  function coded(Type, code, message) {
    const error = new Type(message);
    error.code = code;
    Object.defineProperty(error, 'toString', {
      value() { return `${this.name} [${code}]: ${this.message}`; }, writable: true, enumerable: false, configurable: true,
    });
    return error;
  }
  function received(value) {
    if (value === undefined || value === null) return `Received ${value}`;
    if (typeof value === 'function') return `Received function ${value.name}`;
    if (typeof value === 'object') {
      return value.constructor && value.constructor.name
        ? `Received an instance of ${value.constructor.name}` : `Received ${inspect(value)}`;
    }
    let shown = inspect(value);
    if (shown.length > 28) shown = `${shown.slice(0, 25)}...`;
    return `Received type ${typeof value} (${shown})`;
  }
  const argumentType = (name, expected, value) => coded(TypeError, 'ERR_INVALID_ARG_TYPE',
    `The "${name}" ${name.includes('.') ? 'property' : 'argument'} must be ${expected}. ${received(value)}`);
  const argumentValue = (name, reason, value) => coded(TypeError, 'ERR_INVALID_ARG_VALUE',
    `The ${name.includes('.') ? 'property' : 'argument'} '${name}' ${reason}. Received ${inspect(value)}`);
  const channelClosed = message => coded(Error, 'ERR_IPC_CHANNEL_CLOSED', message);
  const alreadyDisconnected = () => coded(Error, 'ERR_IPC_DISCONNECTED', 'IPC channel is already disconnected');

  // ---- Signals ----
  const signals = host.signals;
  const signalNames = {};
  for (const name of Object.keys(signals)) if (signalNames[signals[name]] === undefined) signalNames[signals[name]] = name;
  function knownSignal(signal) {
    if (typeof signal === 'number' && signalNames[signal]) return signal;
    const number = typeof signal === 'string' ? signals[signal.toUpperCase()] : undefined;
    if (number) return number;
    throw coded(TypeError, 'ERR_UNKNOWN_SIGNAL', `Unknown signal: ${String(signal)}`);
  }
  function bunSignal(signal) {
    const invalid = message => coded(TypeError, 'ERR_INVALID_ARG_TYPE', message);
    if (signal === undefined || signal === null) return signals.SIGTERM;
    if (typeof signal === 'number') {
      if (!Number.isInteger(signal) || signal < 0) throw invalid('Invalid signal: must be >= 0');
      if (signal > 31) throw invalid('Invalid signal: must be < 32');
      return signal;
    }
    if (typeof signal !== 'string') throw invalid('Invalid signal: must be a string or an integer');
    if (signals[signal] === undefined) {
      throw invalid(`signal must be one of ${Object.keys(signals).map(name => `'${name}'`).join(', ')}`);
    }
    return signals[signal];
  }

  // ---- Message channel ----
  const channels = [];
  const HEADER = 5;
  const NACK = { cmd: 'NODE_HANDLE_NACK' };
  class Channel {
    constructor(fd, mode, handlers) {
      this.fd = fd;
      this.mode = mode;
      this.handlers = handlers;
      this.open = true;
      this.closing = false;
      this.incoming = [];
      this.incomingBytes = 0;
      this.needed = 0;
      this.outgoing = [];
      this.blocked = false;
      this.over = false;
      channels.push(this);
      if (mode === 'advanced') this.enqueue(Buffer.from([1, 1, 0, 0, 0]), null);
    }
    encode(message, internal) {
      if (this.mode === 'advanced') {
        const payload = builtins['node:v8'].serialize(message);
        const packet = Buffer.allocUnsafe(HEADER + payload.length);
        packet[0] = internal ? 3 : 2;
        packet.writeUInt32LE(payload.length, 1);
        packet.set(payload, HEADER);
        return packet;
      }
      const text = JSON.stringify(message);
      if (text === undefined) {
        const error = new TypeError('process.send() failed');
        error.syscall = 'write';
        throw error;
      }
      return Buffer.from(`${internal ? '\x02' : ''}${text}\n`);
    }
    /** Returns whether everything queued has been handed to the system. */
    send(message, callback, internal) {
      this.enqueue(this.encode(message, internal), callback);
      return this.outgoing.length === 0;
    }
    enqueue(bytes, callback) {
      this.outgoing.push({ bytes, offset: 0, callback });
      this.flush();
    }
    flush() {
      while (this.fd >= 0 && !this.over && this.outgoing.length > 0) {
        const head = this.outgoing[0];
        const written = native.write(this.fd, head.bytes, head.offset, head.bytes.length - head.offset);
        if (written === -1) {
          if (!this.blocked) native.watch(this.fd, true, true);
          this.blocked = true;
          return;
        }
        if (written < 0) return this.ended();
        head.offset += written;
        if (head.offset < head.bytes.length) continue;
        this.outgoing.shift();
        if (head.callback) nextTick(head.callback, null);
      }
      if (this.fd < 0 || this.over) return;
      if (this.blocked) native.watch(this.fd, true, false);
      this.blocked = false;
      if (this.closing) this.finish();
    }
    /** The other end is gone: messages already read are delivered first. */
    ended() {
      if (this.over) return;
      this.over = true;
      nextTick(() => this.finish(true));
    }
    /** Closes once the queued messages are written. */
    disconnect() {
      if (!this.open) return;
      this.open = false;
      this.closing = true;
      this.flush();
    }
    finish(delivered = false) {
      if (this.fd < 0) return;
      native.close(this.fd);
      this.fd = -1;
      this.open = false;
      const index = channels.indexOf(this);
      if (index >= 0) channels.splice(index, 1);
      this.incoming = [];
      const unsent = this.outgoing;
      this.outgoing = [];
      for (const { callback } of unsent) if (callback) nextTick(callback, channelClosed('Channel closed'));
      if (delivered) this.handlers.onClose();
      else nextTick(() => this.handlers.onClose());
    }
    /** Reads what has arrived. Returns whether there was anything to do. */
    poll() {
      let worked = this.outgoing.length > 0 && (this.flush(), true);
      for (let round = 0; round < 64 && this.fd >= 0 && !this.over; round++) {
        const count = native.read(this.fd, scratch, 0, scratch.length);
        if (count === -1) break;
        worked = true;
        if (count <= 0) {
          this.ended();
          break;
        }
        this.incoming.push(Buffer.from(scratch.subarray(0, count)));
        this.incomingBytes += count;
        this.decode(this.mode === 'json' && !this.incoming[this.incoming.length - 1].includes(10));
      }
      return worked;
    }
    decode(incomplete) {
      if (incomplete || this.incomingBytes < this.needed) return;
      let data = this.incoming.length === 1 ? this.incoming[0] : Buffer.concat(this.incoming);
      const messages = [];
      let valid = true;
      this.needed = 0;
      while (valid && data.length > 0) {
        if (this.mode === 'json') {
          const end = data.indexOf(10);
          if (end < 0) break;
          const internal = data[0] === 2;
          try {
            messages.push([JSON.parse(data.toString('utf8', internal ? 1 : 0, end)), internal]);
          } catch {
            valid = false;
          }
          data = data.subarray(end + 1);
          continue;
        }
        if (data.length < HEADER) break;
        const type = data[0];
        const length = data.readUInt32LE(1);
        if (type === 1) {
          data = data.subarray(HEADER);
          continue;
        }
        if (type !== 2 && type !== 3) {
          valid = false;
          break;
        }
        if (data.length - HEADER < length) {
          this.needed = HEADER + length;
          break;
        }
        try {
          messages.push([builtins['node:v8'].deserialize(data.subarray(HEADER, HEADER + length)), type === 3]);
        } catch {
          valid = false;
        }
        data = data.subarray(HEADER + length);
      }
      this.incoming = data.length > 0 ? [data] : [];
      this.incomingBytes = data.length;
      // A listener that throws must not lose the messages after its own.
      for (const [message, internal] of messages) nextTick(() => this.deliver(message, internal));
      if (!valid) this.ended();
    }
    deliver(message, internal) {
      const command = message !== null && typeof message === 'object' ? message.cmd : undefined;
      if (command === 'NODE_HANDLE_ACK' || command === 'NODE_HANDLE_NACK') return;
      // Descriptors are not received, as in Bun: the sender is told so.
      if (command === 'NODE_HANDLE') {
        if (this.open) this.send(NACK, null, false);
        return;
      }
      this.handlers.onMessage(message, internal);
    }
  }
  const scratch = new Uint8Array(64 * 1024);

  function checkMessage(message) {
    if (message === undefined) throw coded(TypeError, 'ERR_MISSING_ARGS', 'The "message" argument must be specified');
    if (typeof message === 'symbol' || typeof message === 'bigint') {
      throw argumentType('message', 'one of type string, object, number, or boolean', message);
    }
  }
  /** The arguments of `send(message, handle, options, callback)`. */
  function sendArguments(message, handle, options, callback) {
    if (typeof handle === 'function') [callback, handle, options] = [handle, undefined, undefined];
    else if (typeof options === 'function') [callback, options] = [options, undefined];
    else if (options !== undefined && (options === null || typeof options !== 'object')) {
      throw argumentType('options', 'of type object', options);
    }
    checkMessage(message);
    if (handle !== undefined && handle !== null) {
      const { net, dgram } = builtins;
      const known = typeof handle === 'object' &&
        [net && net.Server, net && net.Socket, dgram && dgram.Socket].some(Type => typeof Type === 'function' && handle instanceof Type);
      if (!known && !(typeof handle === 'object' && handle.constructor === Object && Object.keys(handle).length === 0)) {
        throw coded(TypeError, 'ERR_INVALID_HANDLE_TYPE', 'This handle type cannot be sent');
      }
    }
    return typeof callback === 'function' ? callback : null;
  }
  /** send() of an event emitter: failures reach the callback or an 'error' event. */
  function emitterSend(emitter, channel, args) {
    const callback = sendArguments(...args);
    const failed = error => {
      if (callback) nextTick(callback, error);
      else nextTick(() => emitter.emit('error', error));
      return false;
    };
    if (!channel.open) return failed(channelClosed('Channel closed'));
    try {
      return channel.send(args[0], callback, false);
    } catch (error) {
      // What cannot be copied is the caller's mistake.
      if (error.syscall !== 'write') throw error;
      return failed(error);
    }
  }

  // ---- Starting a process ----
  const PIPED = new Set(['pipe', 'overlapped']);
  /** Starts a process, or throws what Bun.spawn throws. */
  function start(argv, options) {
    const result = native.spawn(JSON.stringify(argv), JSON.stringify(options));
    if (result && result.fds) return result;
    const file = options.file || argv[0];
    const { code, errno, inCwd } = result || { code: 'EINVAL', errno: -22 };
    let error;
    if (code === 'ENOENT' && !inCwd && !file.includes('/')) {
      error = coded(Error, code, `Executable not found in $PATH: ${JSON.stringify(file)}`);
      error.path = file;
    } else {
      error = host.errnoError(code, 'posix_spawn', file);
    }
    error.errno = errno;
    throw error;
  }
  const environment = env => Object.keys(env).filter(key => env[key] !== undefined).map(key => `${key}=${env[key]}`);
  function track(pid, onExit) {
    const child = { pid, referenced: true, exited: false, usage: null, onExit };
    children.push(child);
    return child;
  }
  const children = [];
  function pollChildren() {
    let bits = 0;
    for (const child of children.slice()) {
      const status = native.wait(child.pid, true);
      if (!status || !status.done) {
        if (child.referenced) bits |= 1;
        continue;
      }
      bits |= 2;
      children.splice(children.indexOf(child), 1);
      child.exited = true;
      child.usage = status;
      const number = status.signalNumber || 0;
      child.onExit(number ? null : status.exitCode, number ? signalNames[number] || `SIG${number}` : null, number);
    }
    return bits;
  }
  /** Runs once per turn of the event loop: 1 = keep running, 2 = did work. */
  function poll() {
    let bits = 0;
    for (const channel of channels.slice()) {
      if (channel.poll()) bits |= 2;
      if (channel.outgoing.length > 0 || (channel.fd >= 0 && channel.handlers.keepsAlive && channel.handlers.keepsAlive())) bits |= 1;
    }
    return bits | pollChildren();
  }
  function killAfter(options, kill) {
    if (!options.timeout) return null;
    const timer = setTimeout(kill, options.timeout);
    if (timer && typeof timer.unref === 'function') timer.unref();
    return timer;
  }

  // ---- Bun.spawn ----
  const invalidOption = message => coded(TypeError, 'ERR_INVALID_ARG_TYPE', message);
  const STDIO_ERROR = "stdio must be an array of 'inherit', 'pipe', 'ignore', Bun.file(pathOrFd), number, or null";
  function usageOf(status) {
    const user = BigInt(status.userTime), system = BigInt(status.systemTime);
    return {
      contextSwitches: { voluntary: status.nvcsw, involuntary: status.nivcsw },
      cpuTime: { user, system, total: user + system },
      maxRSS: status.maxrss,
      messages: { sent: status.msgsnd, received: status.msgrcv },
      ops: { in: status.inblock, out: status.oublock },
      shmSize: 0,
      signalCount: status.nsignals,
      swapCount: status.nswap,
    };
  }
  class FileSink {
    #writer;
    #unflushed = 0;
    constructor(writer) { this.#writer = writer; }
    write(chunk) {
      if (this.#writer.closed) return 0;
      const bytes = typeof chunk === 'string' ? Buffer.from(chunk) : ArrayBuffer.isView(chunk)
        ? new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength) : new Uint8Array(chunk);
      this.#writer.write(bytes);
      this.#unflushed += bytes.length;
      return bytes.length;
    }
    flush() {
      const count = this.#unflushed;
      this.#unflushed = 0;
      const pending = this.#writer.flush();
      return pending && typeof pending.then === 'function' ? pending.then(() => count, () => 0) : count;
    }
    end(chunk) {
      if (chunk !== undefined && chunk !== null && !(chunk instanceof Error)) this.write(chunk);
      const result = this.flush();
      this.#writer.end();
      return result;
    }
    close() { this.end(); }
    start() {}
    ref() {}
    unref() {}
  }
  class Subprocess {
    #child = null;
    #channel = null;
    #streams = [];
    #sources = [];
    #killed = false;
    #exitCode = null;
    #signalCode = null;
    #exited;
    #kill(signal) {
      if (this.#child.exited) return;
      const result = native.kill(this.pid, signal);
      if (result === 0 && signal !== 0) this.#killed = true;
    }
    static start(argv, options) {
      const process_ = new Subprocess();
      process_.#start(argv, options);
      return process_;
    }
    #start(argv, options) {
      const opened = [];
      const data = [];
      const stdio = stdioOf(options).map((value, index) => slotOf(value, index, opened, data));
      const env = options.env === undefined ? process.env : options.env;
      if (env === null || typeof env !== 'object') throw invalidOption('env must be an object');
      const pairs = environment(env);
      const mode = options.serialization === undefined ? 'advanced' : options.serialization;
      let ipcIndex = -1;
      if (mode !== 'json' && mode !== 'advanced') throw invalidOption('serialization must be "json" or "advanced"');
      if (options.ipc !== undefined && options.ipc !== null) {
        if (typeof options.ipc !== 'function') throw invalidOption('ipc must be a function');
        ipcIndex = stdio.indexOf('ipc');
        if (ipcIndex < 0) ipcIndex = stdio.push('ipc') - 1;
        pairs.push(`NODE_CHANNEL_FD=${ipcIndex}`, `NODE_CHANNEL_SERIALIZATION_MODE=${mode}`);
      }
      const killSignal = bunSignal(options.killSignal);
      let started;
      try {
        const args = argv.map(String);
        const file = args[0];
        if (options.argv0 !== undefined && options.argv0 !== null) args[0] = String(options.argv0);
        started = start(args, {
          file, stdio, env: pairs, detached: Boolean(options.detached),
          cwd: options.cwd === undefined || options.cwd === null || options.cwd === '' ? undefined : String(options.cwd),
        });
      } finally {
        for (const fd of opened) native.close(fd);
      }
      const { pid, fds } = started;
      const define = (name, value) => Object.defineProperty(this, name, { value, enumerable: true, configurable: true });
      define('pid', pid);
      let onExited;
      this.#exited = new Promise(resolve => { onExited = resolve; });
      const maxBuffer = options.maxBuffer > 0 && options.maxBuffer !== Infinity ? options.maxBuffer : 0;
      const readable = index => {
        if (fds[index] < 0) return typeof stdio[index] === 'number' && opened.indexOf(stdio[index]) < 0 ? stdio[index] : undefined;
        const { stream, source } = readableStream(fds[index]);
        this.#sources.push(source);
        if (maxBuffer) {
          let seen = 0;
          const push = source._pushBytes;
          source._pushBytes = bytes => {
            const rest = maxBuffer - seen;
            seen += bytes.length;
            if (rest > 0) push(bytes.length > rest ? bytes.subarray(0, rest) : bytes);
            if (seen > maxBuffer) this.#kill(killSignal);
          };
        }
        return stream;
      };
      let stdin;
      if (fds[0] >= 0) {
        const writer = openWriter(fds[0]);
        this.#streams.push(writer);
        if (data.length > 0) feed(writer, data[0]);
        else stdin = new FileSink(writer);
      } else if (typeof stdio[0] === 'number' && opened.indexOf(stdio[0]) < 0) {
        stdin = stdio[0];
      }
      define('stdin', stdin);
      define('stdout', readable(1));
      define('stderr', readable(2));
      // Descriptors past stderr belong to the caller.
      define('stdio', [null, null, null, ...fds.slice(3).map((fd, index) => index + 3 === ipcIndex || fd < 0 ? null : fd)]);
      for (const fd of this.stdio) if (typeof fd === 'number') native.watch(fd, false, false);

      let timer = null;
      const { signal } = options;
      const onAbort = () => this.#kill(killSignal);
      this.#child = track(pid, (code, name, number) => {
        clearTimeout(timer);
        if (signal) signal.removeEventListener('abort', onAbort);
        this.#exitCode = code;
        this.#signalCode = name;
        // What the process wrote before it ended is still in the pipes.
        for (const source of this.#sources) source._drain();
        for (const writer of this.#streams) writer.destroy();
        if (this.#channel) this.#channel.poll();
        onExited(name ? 128 + number : code);
        if (typeof options.onExit !== 'function') return;
        // Messages still on their way to `ipc` come first.
        if (this.#channel) nextTick(() => options.onExit(this, code, name, undefined));
        else options.onExit(this, code, name, undefined);
      });
      timer = killAfter(options, onAbort);
      if (signal) {
        if (signal.aborted) onAbort();
        else signal.addEventListener('abort', onAbort, { once: true });
      }
      if (ipcIndex >= 0) {
        this.#channel = new Channel(fds[ipcIndex], mode, {
          onMessage: (message, internal) => { if (!internal) options.ipc.call(this, message, this, undefined); },
          onClose: () => { if (typeof options.onDisconnect === 'function') options.onDisconnect.call(this, true); },
        });
      }
    }
    get readable() { return this.stdout; }
    get writable() { return this.stdin; }
    get exited() { return this.#exited; }
    get exitCode() { return this.#exitCode; }
    get signalCode() { return this.#signalCode; }
    get killed() { return this.#killed; }
    get connected() { return this.#channel !== null && this.#channel.open; }
    get terminal() { return undefined; }
    kill(signal) { this.#kill(bunSignal(signal)); }
    ref() {
      this.#child.referenced = true;
      for (const source of this.#sources) source._referenced = true;
    }
    unref() {
      this.#child.referenced = false;
      for (const source of this.#sources) source._referenced = false;
    }
    resourceUsage() { return this.#child.usage ? usageOf(this.#child.usage) : undefined; }
    send(message, handle, options, callback) {
      callback = sendArguments(message, handle, options, callback);
      const channel = this.#channel;
      if (channel === null || !channel.open) {
        const error = channelClosed(this.#child.exited && channel !== null
          ? 'Subprocess.send() cannot be used after the process has exited.'
          : 'Subprocess.send() can only be used if an IPC channel is open.');
        if (!callback) throw error;
        nextTick(callback, error);
        return false;
      }
      return channel.send(message, callback, false);
    }
    disconnect() { if (this.#channel) this.#channel.disconnect(); }
    async [Symbol.asyncDispose]() {
      this.#kill(signals.SIGTERM);
      await this.#exited;
    }
    [Symbol.dispose]() { this.#kill(signals.SIGTERM); }
  }
  Object.defineProperty(Subprocess.prototype, Symbol.toStringTag, { value: 'Subprocess', configurable: true });

  function stdioOf(options) {
    const { stdio } = options;
    if (stdio === undefined || stdio === null) {
      const or = (value, fallback) => value === undefined ? fallback : value;
      return [or(options.stdin, 'ignore'), or(options.stdout, 'pipe'), or(options.stderr, 'inherit')];
    }
    if (!Array.isArray(stdio)) throw invalidOption('stdio must be an array');
    const all = stdio.slice();
    while (all.length < 3) all.push(undefined);
    return all.map((value, index) => value === undefined ? ['ignore', 'pipe', 'inherit'][index] || 'ignore' : value);
  }
  const isBytes = value => ArrayBuffer.isView(value) || host.isAnyArrayBuffer(value);
  function slotOf(value, index, opened, data) {
    if (value === null) return 'ignore';
    if (value === 'pipe' || value === 'ignore' || value === 'inherit' || (value === 'ipc' && index > 2)) return value;
    if (value === 'overlapped') return 'pipe';
    if (typeof value === 'number') {
      if (!Number.isInteger(value) || value < 0) throw invalidOption('file descriptor must be a positive integer');
      return value;
    }
    const target = host.fileTarget(value);
    if (typeof target === 'number') return target;
    if (typeof target === 'string') {
      const fd = builtins.fs.openSync(target, index === 0 ? 'r' : 'w', 0o664);
      opened.push(fd);
      return fd;
    }
    if (index === 0 && value && typeof value === 'object' &&
      (isBytes(value) || value instanceof Blob || value instanceof Response || value instanceof Request || value instanceof ReadableStream)) {
      data.push(value);
      return 'pipe';
    }
    if (value && typeof value === 'object' && typeof value.fd === 'number') return value.fd;
    throw invalidOption(STDIO_ERROR);
  }
  async function feed(writer, value) {
    writer.on('error', () => {});
    try {
      if (isBytes(value)) {
        writer.write(ArrayBuffer.isView(value) ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength) : new Uint8Array(value));
      } else {
        const body = value instanceof ReadableStream ? value : value instanceof Blob ? value.stream() : value.body;
        if (body) {
          const reader = body.getReader();
          for (let part = await reader.read(); !part.done; part = await reader.read()) {
            if (!writer.write(part.value)) await writer.flush();
          }
        }
      }
    } catch (error) {
      // The process may end before it has read everything.
      if (error.code !== 'EPIPE') queueMicrotask(() => { throw error; });
    }
    if (!writer.destroyed) writer.end();
  }
  function readableStream(fd) {
    let controller;
    let source;
    const stream = new ReadableStream({
      start(value) { controller = value; },
      cancel() { source.destroy(); },
    });
    source = openReader(fd, bytes => controller.enqueue(bytes), () => controller.close());
    return { stream, source };
  }
  function bunSpawn(command, options) {
    const [argv, settings] = commandOf(command, options);
    if (settings.terminal && host.spawnWithTerminal) return host.spawnWithTerminal(argv, settings);
    return Subprocess.start(argv, settings);
  }

  // ---- node:child_process ----
  // ---- Bun.spawnSync ----
  const READABLE = 1, WRITABLE = 2;
  const { hrtime } = process;
  /** Milliseconds, whatever a test does to its clocks. */
  const now = () => {
    const [seconds, nanoseconds] = hrtime();
    return seconds * 1e3 + nanoseconds / 1e6;
  };
  const numberOr = value => typeof value === 'number' ? value : undefined;
  /** Everything a process writes to one descriptor, up to its limit. */
  class Capture {
    #parts = [];
    size = 0;
    constructor(fd) { this.fd = fd; }
    /** Reads what is there. A process that never stops writing gets no more than a few pipes full at a time. */
    read() {
      for (let left = 16; left > 0 && this.fd >= 0; left--) {
        const count = native.read(this.fd, scratch, 0, scratch.length);
        if (count === -1) return;
        if (count <= 0) {
          this.close();
          return;
        }
        this.#parts.push(scratch.slice(0, count));
        this.size += count;
        if (count < scratch.length) return;
      }
    }
    close() {
      if (this.fd >= 0) native.close(this.fd);
      this.fd = -1;
    }
    bytes() { return Buffer.concat(this.#parts, this.size); }
  }
  function syncInput(value) {
    if (value instanceof ReadableStream) throw invalidOption("'stdin' ReadableStream cannot be used in sync mode");
    if (isBytes(value)) return ArrayBuffer.isView(value) ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength) : new Uint8Array(value);
    const bytes = host.bodyBytes(value);
    if (bytes === null) throw invalidOption("'stdin' ReadableStream cannot be used in sync mode");
    return bytes;
  }
  /** Runs a process to its end; timers and other events wait until then. */
  function runSync(argv, options) {
    const opened = [], data = [];
    let started, stdio, input = null;
    const killSignal = bunSignal(options.killSignal);
    const env = options.env === undefined || options.env === null ? process.env : options.env;
    if (typeof env !== 'object') throw invalidOption('env must be an object');
    const { signal } = options;
    try {
      stdio = stdioOf(options).map((value, index) => slotOf(value, index, opened, data));
      if (data.length > 0) input = syncInput(data[0]);
      const args = argv.map(String);
      const file = args[0];
      if (options.argv0 !== undefined && options.argv0 !== null) args[0] = String(options.argv0);
      started = start(args, {
        file, stdio, env: environment(env), detached: Boolean(options.detached), uid: numberOr(options.uid), gid: numberOr(options.gid),
        cwd: options.cwd === undefined || options.cwd === null || options.cwd === '' ? undefined : String(options.cwd),
      });
    } finally {
      for (const fd of opened) native.close(fd);
    }
    const { pid, fds } = started;
    // The event loop does not run meanwhile; these are only read here.
    for (const fd of fds) if (fd >= 0) native.watch(fd, false, false);
    const captures = [1, 2].map(index => new Capture(fds[index]));
    let stdinFd = fds[0], written = 0;
    const closeInput = () => {
      if (stdinFd >= 0) native.close(stdinFd);
      stdinFd = -1;
    };
    if (input === null || input.length === 0) closeInput();

    const limit = options.maxBuffer > 0 ? options.maxBuffer : Infinity;
    let deadline = options.timeout > 0 ? now() + options.timeout : Infinity;
    let status = null, timedOut = false, tooMuch = false, stopped = false, pause = 0;
    const stop = () => {
      stopped = true;
      deadline = Infinity;
      if (status === null) native.kill(pid, killSignal);
    };
    if (signal && signal.aborted) stop();
    while (true) {
      const reading = captures.filter(capture => capture.fd >= 0);
      if (status === null) {
        // With nothing else to wait for, wait for the process alone.
        const ended = native.wait(pid, reading.length > 0 || stdinFd >= 0 || deadline !== Infinity);
        if (ended && ended.done) status = ended;
      }
      // Processes it started may hold on to the pipes of one that was stopped.
      if (status !== null && (stopped || (reading.length === 0 && stdinFd < 0))) break;
      const wait = deadline === Infinity ? Infinity : deadline - now();
      if (wait <= 0) {
        timedOut = true;
        stop();
        continue;
      }
      const waiting = new Int32Array(3), events = new Uint8Array(3);
      let count = 0;
      for (const { fd } of reading) [waiting[count], events[count++]] = [fd, READABLE];
      if (stdinFd >= 0) [waiting[count], events[count++]] = [stdinFd, WRITABLE];
      // The end of a process whose pipes are closed or stay open shows in none of them.
      const often = count === 0 || stopped;
      if (often) pause = Math.min(pause + 1, 10);
      const longest = Math.min(wait, often ? pause : Infinity);
      const ready = native.poll(waiting, events, count, longest === Infinity ? -1 : Math.ceil(longest));
      if (ready <= 0) continue;
      for (let index = 0; index < reading.length; index++) {
        if (events[index] === 0) continue;
        reading[index].read();
        if (reading[index].size > limit && !stopped) {
          tooMuch = true;
          stop();
        }
      }
      if (stdinFd >= 0 && events[reading.length] !== 0) {
        const wrote = native.write(stdinFd, input, written, input.length - written);
        if (wrote > 0) written += wrote;
        // A process that reads no more has closed its end.
        if (wrote < -1 || written >= input.length) closeInput();
      }
    }
    closeInput();
    for (const capture of captures) {
      capture.read();
      capture.close();
    }
    for (const fd of fds.slice(3)) if (fd >= 0) native.close(fd);

    const number = status.signalNumber || 0;
    const exitCode = number ? null : status.exitCode;
    const output = index => fds[index] >= 0 ? captures[index - 1].bytes()
      : typeof stdio[index] === 'number' && opened.indexOf(stdio[index]) < 0 ? stdio[index] : undefined;
    const result = { exitCode };
    if (number) result.signalCode = signalNames[number] || number;
    result.stdout = output(1);
    result.stderr = output(2);
    result.success = exitCode === 0;
    result.resourceUsage = usageOf(status);
    if (timedOut) result.exitedDueToTimeout = true;
    if (tooMuch) result.exitedDueToMaxBuffer = true;
    result.pid = pid;
    if (typeof options.onExit === 'function') options.onExit(undefined, exitCode, number ? result.signalCode : null, undefined);
    return result;
  }
  function commandOf(command, options) {
    let argv = command;
    if (!Array.isArray(command)) {
      if (command !== null && typeof command === 'object') {
        options = command;
        argv = command.cmd;
      }
      if (!Array.isArray(argv)) throw invalidOption('cmd must be an array');
    }
    if (argv.length === 0) throw invalidOption('cmd must not be empty');
    return [argv, options === undefined || options === null ? {} : options];
  }
  function bunSpawnSync(command, options) {
    const [argv, settings] = commandOf(command, options);
    if (settings.terminal) throw invalidOption('terminal option is only supported for Bun.spawn, not Bun.spawnSync');
    // Unlike Bun.spawn, this has the output of both.
    if ((settings.stdio === undefined || settings.stdio === null) && settings.stderr === undefined) return runSync(argv, { ...settings, stderr: 'pipe' });
    return runSync(argv, settings);
  }

  class Control extends EventEmitter {}
  class ChildProcess extends EventEmitter {
    constructor() {
      super();
      this.exitCode = null;
      this.signalCode = null;
      this.killed = false;
      this.spawnfile = null;
      this.spawnargs = undefined;
      this.pid = undefined;
      this.stdin = null;
      this.stdout = null;
      this.stderr = null;
      this.stdio = [null, null, null];
      this._child = null;
      this._sources = [];
      this._ipc = null;
    }
    get connected() { return this._ipc !== null && this._ipc.open; }
    spawn(options) {
      if (options === null || typeof options !== 'object') throw argumentType('options', 'of type object', options);
      const { serialization } = options;
      if (serialization !== undefined && serialization !== 'json' && serialization !== 'advanced') {
        throw argumentValue('options.serialization', "must be one of: undefined, 'json', 'advanced'", serialization);
      }
      const stdio = nodeStdio(options.stdio);
      const ipcIndex = stdio.indexOf('ipc');
      if (ipcIndex >= 0 && options.envPairs !== undefined && !Array.isArray(options.envPairs)) {
        throw argumentType('options.envPairs', 'of type Array', options.envPairs);
      }
      if (typeof options.file !== 'string') throw argumentType('options.file', 'of type string', options.file);
      if (options.args !== undefined && !Array.isArray(options.args)) throw argumentType('options.args', 'of type Array', options.args);
      const env = (options.envPairs || environment(process.env)).slice();
      if (ipcIndex >= 0) env.push(`NODE_CHANNEL_FD=${ipcIndex}`, `NODE_CHANNEL_SERIALIZATION_MODE=${serialization || 'json'}`);
      const args = options.args === undefined ? [options.file] : options.args;
      this.spawnfile = options.file;
      this.spawnargs = args;

      let started;
      try {
        started = start(args, {
          file: options.file, stdio, env, detached: Boolean(options.detached), cwd: options.cwd || undefined, uid: options.uid, gid: options.gid,
        });
      } catch (error) {
        error.syscall = `spawn ${options.file}`;
        error.spawnargs = args.slice(1);
        const full = error.code === 'EMFILE' || error.code === 'ENFILE';
        this.stdio = full ? undefined : stdio.map((mode, index) => mode === 'pipe' ? this._stream(-1, index) : null);
        [this.stdin, this.stdout, this.stderr] = this.stdio || [];
        nextTick(() => {
          this.emit('error', error);
          this.emit('close', error.errno);
        });
        return error.errno;
      }
      this.pid = started.pid;
      this.stdio = started.fds.map((fd, index) => fd >= 0 && index !== ipcIndex ? this._stream(fd, index) : null);
      [this.stdin, this.stdout, this.stderr] = this.stdio;
      let open = 1;
      const closed = () => {
        if (--open === 0) this.emit('close', this.exitCode, this.signalCode);
      };
      for (const stream of this.stdio.slice(1)) {
        if (!stream) continue;
        open++;
        stream.once('close', closed);
      }
      this._child = track(started.pid, (code, signal) => {
        this.exitCode = code;
        this.signalCode = signal;
        if (this._ipc) this._ipc.poll();
        nextTick(() => {
          if (this.stdin) this.stdin.destroy();
          this.emit('exit', code, signal);
          // Output nobody reads must not hold back 'close'.
          for (const stream of this.stdio.slice(1)) {
            if (stream && stream.readable && stream.readableFlowing !== true && stream.listenerCount('readable') === 0) stream.resume();
          }
          nextTick(closed);
        });
      });
      if (ipcIndex >= 0) {
        this._ipc = new Channel(started.fds[ipcIndex], serialization || 'json', {
          onMessage: (message, internal) => this.emit(internal ? 'internalMessage' : 'message', message, undefined),
          onClose: () => this.emit('disconnect'),
        });
        this.channel = new Control();
        this.send = (...sent) => emitterSend(this, this._ipc, sent);
        this.disconnect = () => {
          if (this._ipc.open) this._ipc.disconnect();
          else this.emit('error', alreadyDisconnected());
        };
      }
      nextTick(() => this.emit('spawn'));
      return 0;
    }
    _stream(fd, index) {
      const { stream } = builtins;
      if (index > 2 && fd >= 0 && builtins.net) {
        native.watch(fd, false, false);
        return new builtins.net.Socket({ fd });
      }
      if (!stream || typeof stream.Readable !== 'function') return index === 0 ? openWriter(fd) : host.openEmitter(fd);
      if (index === 0) {
        const writer = openWriter(fd);
        return Object.defineProperty(new stream.Writable({
          write(chunk, _encoding, done) { writer.write(chunk, done); },
          final(done) { writer.end(undefined, done); },
          destroy(error, done) {
            writer.destroy();
            done(error);
          },
        }), 'readable', { value: false, writable: true, configurable: true });
      }
      let source = null;
      const readable = new stream.Readable({
        read() { if (source) source.resume(); },
        destroy(error, done) {
          if (source) source.destroy();
          done(error);
        },
      });
      if (fd < 0) {
        readable.push(null);
        return readable;
      }
      source = openReader(fd, bytes => { if (!readable.push(Buffer.from(bytes))) source.pause(); }, () => readable.push(null));
      this._sources.push(source);
      return readable;
    }
    kill(signal) {
      const number = signal === 0 ? 0 : knownSignal(signal === undefined ? 'SIGTERM' : signal);
      if (!this._child || this._child.exited) return false;
      const result = native.kill(this.pid, number);
      if (result === 0) {
        this.killed = true;
        return true;
      }
      if (result === -3) return false;
      this.emit('error', host.errnoError('EPERM', 'kill'));
      return false;
    }
    ref() { this._reference(true); }
    unref() { this._reference(false); }
    _reference(value) {
      if (this._child) this._child.referenced = value;
      for (const source of this._sources) source._referenced = value;
    }
    [Symbol.dispose]() { if (!this.killed) this.kill(); }
  }
  for (const name of ['_child', '_sources', '_ipc']) {
    const key = Symbol(name);
    Object.defineProperty(ChildProcess.prototype, name, {
      get() { return this[key]; },
      set(value) { Object.defineProperty(this, key, { value, writable: true, enumerable: false }); },
      configurable: true,
    });
  }

  function nodeStdio(stdio) {
    if (stdio === undefined || stdio === null) stdio = 'pipe';
    if (typeof stdio === 'string') {
      if (!PIPED.has(stdio) && stdio !== 'ignore' && stdio !== 'inherit') {
        throw coded(TypeError, 'ERR_INVALID_OPT_VALUE', `The value ${JSON.stringify(stdio)} is invalid for option "stdio"`);
      }
      stdio = [stdio, stdio, stdio];
    }
    if (!Array.isArray(stdio)) throw argumentValue('stdio', 'is invalid', stdio);
    const slots = stdio.slice();
    while (slots.length < 3) slots.push(undefined);
    if (slots.filter(value => value === 'ipc').length > 1) {
      throw coded(Error, 'ERR_IPC_ONE_PIPE', 'Child process can have only one IPC pipe');
    }
    return slots.map((value, index) => {
      if (value === undefined || value === null) return index < 3 ? 'pipe' : 'ignore';
      if (PIPED.has(value)) return 'pipe';
      if (value === 'ignore' || value === 'inherit' || value === 'ipc') return value;
      if (typeof value === 'number' && value >= 0) return value;
      if (typeof value === 'object') {
        const fd = [value.fd, value._fd, value._handle && value._handle.fd].find(candidate => typeof candidate === 'number' && candidate >= 0);
        if (fd !== undefined) return fd;
        const standard = [process.stdin, process.stdout, process.stderr].indexOf(value);
        if (standard >= 0) return standard;
      }
      throw new Error(`Invalid stdio option[${index}] ${JSON.stringify(typeof value === 'object' ? String(value) : value)}`);
    });
  }

  const NUL = '\0';
  function checkText(value, name) {
    if (value.includes(NUL)) throw argumentValue(name, 'must be a string without null bytes', value);
  }
  function checkUint(value, name) {
    if (value === undefined || value === null) return;
    if (!Number.isInteger(value) || value < 0) {
      throw coded(RangeError, 'ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. It must be an unsigned integer. Received ${inspect(value)}`);
    }
  }
  function normalizeSpawn(file, args, options) {
    if (typeof file !== 'string') throw argumentType('file', 'of type string', file);
    checkText(file, 'file');
    if (file.length === 0) throw argumentValue('file', 'cannot be empty', file);
    if (Array.isArray(args)) args = args.slice();
    else if (args === undefined || args === null) args = [];
    else if (typeof args !== 'object') throw argumentType('args', 'of type object', args);
    else [options, args] = [args, []];
    args = args.map((value, index) => {
      const text = String(value);
      checkText(text, `args[${index}]`);
      return text;
    });
    if (options === undefined) options = {};
    else if (options === null || typeof options !== 'object' || Array.isArray(options)) throw argumentType('options', 'of type object', options);
    let { cwd } = options;
    if (cwd !== undefined && cwd !== null) {
      if (cwd instanceof URL) cwd = builtins.url.fileURLToPath(cwd);
      else if (Buffer.isBuffer(cwd)) cwd = cwd.toString();
      else if (typeof cwd !== 'string') throw argumentType('options.cwd', 'of type string or an instance of Buffer or URL', cwd);
      checkText(cwd, 'options.cwd');
    }
    if (options.detached !== undefined && options.detached !== null && typeof options.detached !== 'boolean') {
      throw argumentType('options.detached', 'of type boolean', options.detached);
    }
    for (const name of ['uid', 'gid']) {
      const value = options[name];
      if (value !== undefined && value !== null && !(Number.isInteger(value) && Math.abs(value) < 2 ** 31)) {
        throw argumentType(`options.${name}`, 'of type int32', value);
      }
    }
    const { shell } = options;
    if (shell !== undefined && shell !== null && typeof shell !== 'boolean' && typeof shell !== 'string') {
      throw argumentType('options.shell', 'one of type boolean or string', shell);
    }
    if (options.argv0 !== undefined && options.argv0 !== null && typeof options.argv0 !== 'string') {
      throw argumentType('options.argv0', 'of type string', options.argv0);
    }
    if (options.argv0) checkText(options.argv0, 'options.argv0');
    if (typeof shell === 'string') checkText(shell, 'options.shell');
    checkUint(options.timeout, 'timeout');
    if (options.killSignal !== undefined && options.killSignal !== null) knownSignal(options.killSignal);
    if (shell) {
      args = ['-c', [file, ...args].join(' ')];
      file = typeof shell === 'string' ? shell : '/bin/sh';
    }
    args.unshift(typeof options.argv0 === 'string' ? options.argv0 : file);
    const env = options.env || process.env;
    const envPairs = [];
    // Inherited keys count too, as in Node.
    for (const key in env) if (env[key] !== undefined) envPairs.push(`${key}=${env[key]}`);
    envPairs.forEach((pair, index) => checkText(pair, `options.env['${pair.slice(0, Math.max(0, pair.indexOf('=')))}'] (${index})`));
    return { ...options, file, args, cwd, envPairs, detached: Boolean(options.detached) };
  }
  function abortError(signal) {
    const error = new Error('The operation was aborted', signal.reason === undefined ? undefined : { cause: signal.reason });
    error.name = 'AbortError';
    error.code = 'ABORT_ERR';
    return error;
  }
  function spawn(file, args, options) {
    const normalized = normalizeSpawn(file, args, options);
    const { signal, killSignal } = normalized;
    if (signal !== undefined && (signal === null || typeof signal !== 'object' || !('aborted' in signal))) {
      throw argumentType('options.signal', 'an instance of AbortSignal', signal);
    }
    const child = new ChildProcess();
    const stop = () => { try { child.kill(killSignal || 'SIGTERM'); } catch (error) { child.emit('error', error); } };
    child.spawn(normalized);
    const timer = killAfter(normalized, stop);
    if (timer) child.once('exit', () => clearTimeout(timer));
    if (signal) {
      const onAbort = () => {
        stop();
        child.emit('error', abortError(signal));
      };
      if (signal.aborted) nextTick(onAbort);
      else {
        signal.addEventListener('abort', onAbort, { once: true });
        child.once('exit', () => signal.removeEventListener('abort', onAbort));
      }
    }
    return child;
  }
  function execFile(file, args, options, callback) {
    if (typeof args === 'function') [callback, args, options] = [args, [], undefined];
    else if (args !== undefined && args !== null && !Array.isArray(args)) {
      if (typeof args !== 'object') throw argumentType('args', 'of type object', args);
      [callback, options, args] = [callback === undefined ? options : callback, args, []];
    } else if (typeof options === 'function') [callback, options] = [options, undefined];
    if (options !== undefined && options !== null && (typeof options !== 'object' || Array.isArray(options))) {
      throw argumentType('options', 'of type object', options);
    }
    if (callback !== undefined && callback !== null && typeof callback !== 'function') throw argumentType('callback', 'of type function', callback);
    options = { encoding: 'utf8', timeout: 0, maxBuffer: 1024 * 1024, killSignal: 'SIGTERM', shell: false, ...options };
    checkUint(options.timeout, 'timeout');
    if (typeof options.maxBuffer !== 'number' || !(options.maxBuffer >= 0)) {
      throw coded(RangeError, 'ERR_OUT_OF_RANGE', `The value of "options.maxBuffer" is out of range. It must be a positive number. Received ${inspect(options.maxBuffer)}`);
    }
    const child = spawn(file, args || [], {
      cwd: options.cwd, env: options.env, gid: options.gid, uid: options.uid, shell: options.shell, signal: options.signal, argv0: options.argv0,
    });
    const command = [file, ...(args || [])].join(' ');
    const encoding = options.encoding && Buffer.isEncoding(options.encoding) ? options.encoding : null;
    const output = { stdout: [], stderr: [] };
    const sizes = { stdout: 0, stderr: 0 };
    let failure = null, killed = false, done = false, timer = null;
    const text = name => {
      const parts = output[name];
      return encoding || (child[name] && child[name].readableEncoding) ? parts.join('') : Buffer.concat(parts);
    };
    const stop = () => {
      if (child.stdout) child.stdout.destroy();
      if (child.stderr) child.stderr.destroy();
      killed = true;
      try {
        child.kill(options.killSignal);
      } catch (error) {
        if (!failure) failure = error;
        finish();
      }
    };
    const finish = (code, signal) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      if (!callback) return;
      const stdout = text('stdout'), stderr = text('stderr');
      if (!failure && code === 0 && !signal) return callback(null, stdout, stderr);
      if (!failure) {
        failure = new Error(`Command failed: ${command}${stderr.length > 0 ? `\n${stderr}` : ''}`);
        failure.code = code < 0 ? host.errnoName(code) : code;
        failure.killed = child.killed || killed;
        failure.signal = signal;
      }
      failure.cmd = command;
      callback(failure, stdout, stderr);
    };
    for (const name of ['stdout', 'stderr']) {
      const stream = child[name];
      if (!stream) continue;
      if (encoding && stream.setEncoding) stream.setEncoding(encoding);
      stream.on('data', chunk => {
        const size = typeof chunk === 'string' ? Buffer.byteLength(chunk, stream.readableEncoding || encoding) : chunk.length;
        const rest = options.maxBuffer - sizes[name];
        sizes[name] += size;
        if (size <= rest) {
          output[name].push(chunk);
          return;
        }
        if (rest > 0) output[name].push(chunk.slice(0, rest));
        failure = coded(RangeError, 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER', `${name} maxBuffer length exceeded`);
        stop();
      });
    }
    if (options.timeout > 0) timer = setTimeout(() => { timer = null; stop(); }, options.timeout);
    child.on('close', finish);
    child.on('error', error => {
      failure = error;
      if (child.stdout) child.stdout.destroy();
      if (child.stderr) child.stderr.destroy();
      finish();
    });
    return child;
  }
  function exec(command, options, callback) {
    if (typeof options === 'function') [callback, options] = [options, undefined];
    if (typeof command !== 'string') throw argumentType('command', 'of type string', command);
    const shell = options && typeof options.shell === 'string' ? options.shell : true;
    return execFile(command, [], { ...options, shell }, callback);
  }

  // ---- The functions of child_process that wait ----
  function systemError(name, detail, file) {
    const { errno } = builtins.os.constants;
    const error = new Error(`spawnSync ${file} ${name}${detail}`);
    error.name = 'SystemError';
    Object.defineProperty(error, 'name', { enumerable: false });
    return Object.assign(error, { path: file, syscall: `spawnSync ${file}`, errno: -errno[name], code: name });
  }
  function spawnSync(file, args, options) {
    const normalized = { maxBuffer: 1024 * 1024, ...normalizeSpawn(file, args, options) };
    const { encoding, maxBuffer } = normalized;
    if (maxBuffer !== undefined && maxBuffer !== null && !(typeof maxBuffer === 'number' && maxBuffer >= 0)) {
      throw coded(RangeError, 'ERR_OUT_OF_RANGE', `The value of "options.maxBuffer" is out of range. It must be a positive number. Received ${maxBuffer}`);
    }
    const stdio = nodeStdio(normalized.stdio).map(value => value === 'ipc' ? 'ignore' : value);
    const { input } = normalized;
    if (input) {
      if (typeof input === 'string') stdio[0] = Buffer.from(input, encoding && encoding !== 'buffer' ? encoding : 'utf8');
      else if (ArrayBuffer.isView(input)) stdio[0] = input;
      else throw coded(TypeError, 'ERR_INVALID_ARG_TYPE',
        `The "options.stdio[0]" property must be of type string or an instance of Buffer, TypedArray, or DataView. ${received(input)}`);
    }
    const env = {};
    for (const pair of normalized.envPairs) env[pair.slice(0, pair.indexOf('='))] = pair.slice(pair.indexOf('=') + 1);
    let ran = null, error;
    try {
      ran = runSync([normalized.file, ...normalized.args.slice(1)], {
        argv0: normalized.args[0], env, cwd: normalized.cwd, stdio, detached: normalized.detached, uid: normalized.uid, gid: normalized.gid,
        timeout: normalized.timeout, maxBuffer,
        killSignal: normalized.killSignal === undefined || normalized.killSignal === null ? undefined : knownSignal(normalized.killSignal),
      });
    } catch (failure) {
      error = failure;
    }
    const text = value => {
      if (value === undefined || typeof value === 'number') return null;
      return encoding && encoding !== 'buffer' && value.length > 0 ? value.toString(encoding) : encoding && encoding !== 'buffer' ? '' : value;
    };
    const signal = ran && ran.signalCode !== undefined ? ran.signalCode : null;
    const result = {
      signal: typeof signal === 'number' ? '' : signal,
      status: ran ? ran.exitCode : null,
      output: ran ? [null, text(ran.stdout), text(ran.stderr)] : null,
      pid: ran ? ran.pid : 0,
    };
    if (error) result.error = error;
    result.stdout = result.output ? result.output[1] : undefined;
    result.stderr = result.output ? result.output[2] : undefined;
    if (ran && ran.exitedDueToTimeout) result.error = systemError('ETIMEDOUT', '', normalized.file);
    if (ran && ran.exitedDueToMaxBuffer) result.error = systemError('ENOBUFS', ' (stdout or stderr buffer reached maxBuffer size limit)', normalized.file);
    if (result.error) {
      result.error.syscall = `spawnSync ${normalized.file}`;
      result.error.spawnargs = normalized.args.slice(1);
    }
    return result;
  }
  /** What a successful run printed; anything else throws. */
  function outputOf(result, options, command) {
    if (!options.stdio && result.stderr) process.stderr.write(result.stderr);
    let { error } = result;
    if (error) {
      Object.assign(error, result);
      delete error.error;
      throw error;
    }
    if (result.status === 0) return result.stdout;
    error = new Error(`Command failed: ${command}${result.stderr && result.stderr.length > 0 ? `\n${result.stderr}` : ''}`);
    throw Object.assign(error, result);
  }
  function execFileSync(file, args, options) {
    if (args !== undefined && args !== null && !Array.isArray(args) && typeof args === 'object') [options, args] = [args, []];
    if (options !== undefined && options !== null && (typeof options !== 'object' || Array.isArray(options))) {
      throw argumentType('options', 'of type object', options);
    }
    options = options || {};
    args = args || [];
    return outputOf(spawnSync(file, args, options), options, [options.argv0 || file, ...args].join(' '));
  }
  function execSync(command, options) {
    if (typeof command !== 'string') throw argumentType('command', 'of type string', command);
    options = { ...options, shell: options && typeof options.shell === 'string' ? options.shell : true };
    return outputOf(spawnSync(command, options), options, command);
  }

  const promisify = run => (...args) => {
    let settle;
    // Invalid arguments throw here instead of rejecting.
    const child = run(...args, (...result) => settle(...result));
    const promise = new Promise((resolve, reject) => {
      settle = (error, stdout, stderr) => {
        if (error) reject(Object.assign(error, { stdout, stderr }));
        else resolve({ stdout, stderr });
      };
    });
    promise.child = child;
    return promise;
  };
  for (const run of [exec, execFile]) {
    Object.defineProperty(run, Symbol.for('nodejs.util.promisify.custom'), { value: promisify(run), enumerable: false, configurable: true });
  }
  function fork(modulePath, args, options) {
    if (modulePath instanceof URL) modulePath = builtins.url.fileURLToPath(modulePath);
    else if (Buffer.isBuffer(modulePath)) modulePath = modulePath.toString();
    if (typeof modulePath !== 'string') throw argumentType('modulePath', 'of type string or an instance of Buffer or URL', modulePath);
    checkText(modulePath, 'modulePath');
    if (args === undefined || args === null) args = [];
    else if (typeof args === 'object' && !Array.isArray(args)) [options, args] = [args, []];
    else if (!Array.isArray(args)) throw argumentType('args', 'an instance of Array', args);
    if (options !== undefined && options !== null && (typeof options !== 'object' || Array.isArray(options))) {
      throw argumentType('options', 'of type object', options);
    }
    options = { ...options, shell: false };
    let stdio = options.stdio;
    if (typeof stdio === 'string') {
      if (!['ignore', 'pipe', 'overlapped', 'inherit'].includes(stdio)) throw argumentValue('stdio', 'is invalid', stdio);
      stdio = [...nodeStdio(stdio), 'ipc'];
    }
    else if (!Array.isArray(stdio)) stdio = [...nodeStdio(options.silent ? 'pipe' : 'inherit'), 'ipc'];
    else if (!stdio.includes('ipc')) {
      throw coded(Error, 'ERR_CHILD_PROCESS_IPC_REQUIRED',
        "Forked processes must have an IPC channel, missing value 'ipc' in options.stdio");
    }
    return spawn(options.execPath || process.execPath, [...(options.execArgv || process.execArgv || []), modulePath, ...args], { ...options, stdio });
  }

  // ---- The channel to the parent ----
  function attachToParent() {
    const number = process.env.NODE_CHANNEL_FD;
    let channel = null;
    Object.defineProperty(process, 'connected', { get: () => channel !== null && channel.open, enumerable: true, configurable: true });
    if (number === undefined) return;
    const mode = process.env.NODE_CHANNEL_SERIALIZATION_MODE === 'advanced' ? 'advanced' : 'json';
    // The descriptor is ours, not that of the processes we start.
    // `home run <script>` only stands in for the script, and hands it on.
    Object.defineProperty(process, '__homeParentChannel', { value: { number, mode }, configurable: true });
    delete process.env.NODE_CHANNEL_FD;
    delete process.env.NODE_CHANNEL_SERIALIZATION_MODE;
    const warn = message => process.stderr.write(`warn: ${message}\n`);
    if (!/^\d+$/.test(number) || Number(number) > 0x7fffffff) {
      warn(`Failed to parse IPC channel number '${number}'`);
      return;
    }
    const waiting = [];
    let forced = null;
    const listening = () => process.listenerCount('message') + process.listenerCount('disconnect') > 0;
    const handlers = {
      keepsAlive: () => forced === null ? listening() : forced,
      onMessage(message, internal) {
        if (internal) process.emit('internalMessage', message, undefined);
        else if (process.listenerCount('message') === 0) waiting.push(message);
        else process.emit('message', message, undefined);
      },
      onClose() { process.emit('disconnect'); },
    };
    if (native.adopt(Number(number))) {
      channel = new Channel(Number(number), mode, handlers);
    } else {
      let warned = false;
      channel = {
        get open() {
          if (!warned) warn('Unable to start IPC socket');
          warned = true;
          return false;
        },
      };
    }
    // Messages that arrive first wait for the first listener.
    process.on('newListener', event => {
      if (event !== 'message' || waiting.length === 0) return;
      const messages = waiting.splice(0);
      nextTick(() => { for (const message of messages) process.emit('message', message, undefined); });
    });
    const control = new Control();
    control.ref = () => { forced = true; };
    control.unref = () => { forced = false; };
    const define = (name, value) => Object.defineProperty(process, name, { value, writable: true, enumerable: true, configurable: true });
    define('channel', control);
    define('send', function send(...args) { return emitterSend(process, channel, args); });
    define('disconnect', function disconnect() {
      if (channel.open) channel.disconnect();
      else nextTick(() => process.emit('error', alreadyDisconnected()));
    });
  }

  return { attachToParent, bunSpawn, bunSpawnSync, ChildProcess, exec, execFile, execFileSync, execSync, fork, poll, spawn, spawnSync, Subprocess };
};
