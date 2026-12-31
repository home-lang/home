// Lazy-loaded node:readline & node:readline/promises compatibility module.
globalThis.__home_tool_init_readline = function(deps) {
  'use strict';
  const { builtins, Buffer, EventEmitter, stream, Readable, Writable, Duplex, Transform, PassThrough, nodeErr } = deps;
  // ---- 17. node:readline, node:readline/promises, node:zlib/iter, url.resolveObject ----
  if (!builtins.readline || typeof builtins.readline.createInterface !== 'function') {
    function CSI(strings, ...args) {
      let ret = '\x1b[';
      for (let n = 0; n < strings.length; n++) {
        ret += strings[n];
        if (n < args.length) ret += args[n];
      }
      return ret;
    }
    CSI.kEscape = '\x1b';
    CSI.kClearToLineBeginning = CSI`1K`;
    CSI.kClearToLineEnd = CSI`0K`;
    CSI.kClearLine = CSI`2K`;
    CSI.kClearScreenDown = CSI`0J`;

    function isFullWidthCodePoint(code) {
      if (code < 0x1100) return false;
      return (
        code <= 0x115f ||
        code === 0x2329 || code === 0x232a ||
        (code >= 0x2e80 && code <= 0xa4cf && code !== 0x303f) ||
        (code >= 0xac00 && code <= 0xd7a3) ||
        (code >= 0xf900 && code <= 0xfaff) ||
        (code >= 0xfe10 && code <= 0xfe19) ||
        (code >= 0xfe30 && code <= 0xfe6f) ||
        (code >= 0xff00 && code <= 0xff60) ||
        (code >= 0xffe0 && code <= 0xffe6) ||
        (code >= 0x1f200 && code <= 0x1f2ff) ||
        (code >= 0x1f300 && code <= 0x1f64f) ||
        (code >= 0x1f680 && code <= 0x1f6ff) ||
        (code >= 0x1f900 && code <= 0x1f9ff) ||
        (code >= 0x1fa00 && code <= 0x1faff) ||
        (code >= 0x20000 && code <= 0x3fffd)
      );
    }
    function isZeroWidthCodePoint(code) {
      return (
        (code >= 0x0300 && code <= 0x036f) ||
        (code >= 0x1ab0 && code <= 0x1aff) ||
        (code >= 0x1dc0 && code <= 0x1dff) ||
        (code >= 0x200b && code <= 0x200f) ||
        (code >= 0x202a && code <= 0x202e) ||
        (code >= 0x2060 && code <= 0x206f) ||
        (code >= 0x20d0 && code <= 0x20ff) ||
        (code >= 0xfe00 && code <= 0xfe0f) ||
        (code >= 0xfe20 && code <= 0xfe2f) ||
        code === 0xfeff
      );
    }
    function getStringWidth(str) {
      if (typeof str !== 'string' || str.length === 0) return 0;
      const stripped = str.replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, '');
      let width = 0;
      let prevZwj = false;
      for (const ch of stripped) {
        const cp = ch.codePointAt(0);
        if (cp === 0x200d) {
          prevZwj = true;
          continue;
        }
        if (cp <= 0x1f || (cp >= 0x7f && cp <= 0x9f)) {
          prevZwj = false;
          continue;
        }
        if (isZeroWidthCodePoint(cp)) continue;
        if (prevZwj) {
          prevZwj = false;
          continue;
        }
        width += isFullWidthCodePoint(cp) ? 2 : 1;
      }
      return width;
    }

    function validateRlCallback(cb) {
      if (cb !== undefined && typeof cb !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      }
    }
    function clearLine(stream, dir, cb) {
      validateRlCallback(cb);
      if (stream === null || stream === undefined) {
        if (typeof cb === 'function') process.nextTick(cb, null);
        return true;
      }
      const code = dir < 0 ? CSI.kClearToLineBeginning : dir > 0 ? CSI.kClearToLineEnd : CSI.kClearLine;
      if (typeof stream.write === 'function') {
        return typeof cb === 'function' ? stream.write(code, cb) : stream.write(code);
      }
      if (typeof cb === 'function') process.nextTick(cb, null);
      return true;
    }
    function clearScreenDown(stream, cb) {
      validateRlCallback(cb);
      if (stream === null || stream === undefined) {
        if (typeof cb === 'function') process.nextTick(cb, null);
        return true;
      }
      if (typeof stream.write === 'function') {
        return typeof cb === 'function' ? stream.write(CSI.kClearScreenDown, cb) : stream.write(CSI.kClearScreenDown);
      }
      if (typeof cb === 'function') process.nextTick(cb, null);
      return true;
    }
    function cursorTo(stream, x, y, cb) {
      if (typeof y === 'function') { cb = y; y = undefined; }
      validateRlCallback(cb);
      if (stream === null || stream === undefined) {
        if (typeof cb === 'function') process.nextTick(cb, null);
        return true;
      }
      if (typeof x !== 'number') {
        if (typeof y === 'number') {
          throw nodeErr('ERR_INVALID_CURSOR_POS', 'Cannot set cursor row without setting its column', TypeError);
        }
        if (typeof cb === 'function') process.nextTick(cb, null);
        return true;
      }
      if (Number.isNaN(x)) throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'x\' is invalid. Received NaN', TypeError);
      if (typeof y === 'number' && Number.isNaN(y)) throw nodeErr('ERR_INVALID_ARG_VALUE', 'The argument \'y\' is invalid. Received NaN', TypeError);
      const seq = typeof y === 'number' ? CSI`${y + 1};${x + 1}H` : CSI`${x + 1}G`;
      if (typeof stream.write === 'function') {
        return typeof cb === 'function' ? stream.write(seq, cb) : stream.write(seq);
      }
      if (typeof cb === 'function') process.nextTick(cb, null);
      return true;
    }
    function moveCursor(stream, dx, dy, cb) {
      validateRlCallback(cb);
      if (stream === null || stream === undefined) {
        if (typeof cb === 'function') process.nextTick(cb, null);
        return true;
      }
      let seq = '';
      if (dx < 0) seq += CSI`${-dx}D`;
      else if (dx > 0) seq += CSI`${dx}C`;
      if (dy < 0) seq += CSI`${-dy}A`;
      else if (dy > 0) seq += CSI`${dy}B`;
      if (seq && typeof stream.write === 'function') {
        return typeof cb === 'function' ? stream.write(seq, cb) : stream.write(seq);
      }
      if (typeof cb === 'function') process.nextTick(cb, null);
      return true;
    }
    function emitKeypressEvents(stream, iface) {
      if (!stream || stream._keypressDecoderAttached) return;
      stream._keypressDecoderAttached = true;
      const SD = builtins.string_decoder && builtins.string_decoder.StringDecoder;
      if (!stream._rlDecoder && typeof SD === 'function') {
        stream._rlDecoder = new SD('utf8');
      }
      const escTimeout = (iface && typeof iface.escapeCodeTimeout === 'number') ? iface.escapeCodeTimeout : 500;
      const META_KEY_RE = /^(?:\x1b)([a-zA-Z0-9])$/;
      const FN_KEY_RE = /^(?:\x1b+)(O|N|\[|\[\[)(?:(\d+)(?:;(\d+))?([~^$])|(?:1;)?(\d+)?([a-zA-Z]))/;
      const CSI_KEY_NAMES = {
        OP: 'f1', OQ: 'f2', OR: 'f3', OS: 'f4',
        '[11~': 'f1', '[12~': 'f2', '[13~': 'f3', '[14~': 'f4',
        '[[A': 'f1', '[[B': 'f2', '[[C': 'f3', '[[D': 'f4', '[[E': 'f5',
        '[15~': 'f5', '[17~': 'f6', '[18~': 'f7', '[19~': 'f8',
        '[20~': 'f9', '[21~': 'f10', '[23~': 'f11', '[24~': 'f12',
        '[A': 'up', '[B': 'down', '[C': 'right', '[D': 'left', '[E': 'clear', '[F': 'end', '[H': 'home',
        OA: 'up', OB: 'down', OC: 'right', OD: 'left', OE: 'clear', OF: 'end', OH: 'home',
        '[1~': 'home', '[2~': 'insert', '[3~': 'delete', '[4~': 'end', '[5~': 'pageup', '[6~': 'pagedown',
        '[[5~': 'pageup', '[[6~': 'pagedown',
        '[7~': 'home', '[8~': 'end',
        '[a': 'up', '[b': 'down', '[c': 'right', '[d': 'left', '[e': 'clear',
        '[2$': 'insert', '[3$': 'delete', '[5$': 'pageup', '[6$': 'pagedown', '[7$': 'home', '[8$': 'end',
        Oa: 'up', Ob: 'down', Oc: 'right', Od: 'left', Oe: 'clear',
        '[2^': 'insert', '[3^': 'delete', '[5^': 'pageup', '[6^': 'pagedown', '[7^': 'home', '[8^': 'end',
        '[Z': 'tab', '[P': 'f1', '[Q': 'f2', '[R': 'f3', '[S': 'f4',
      };
      const SHIFT_CODES = new Set(['[a', '[b', '[c', '[d', '[e', '[2$', '[3$', '[5$', '[6$', '[7$', '[8$', '[Z']);
      const CTRL_CODES = new Set(['Oa', 'Ob', 'Oc', 'Od', 'Oe', '[2^', '[3^', '[5^', '[6^', '[7^', '[8^']);

      const emitOneKey = (s) => {
        let ch;
        const key = { sequence: s, name: undefined, ctrl: false, meta: false, shift: false };
        let parts;
        if (s === '\r') {
          key.name = 'return';
        } else if (s === '\n') {
          key.name = 'enter';
        } else if (s === '\t') {
          key.name = 'tab';
        } else if (s === '\b' || s === '\x1b\b' || s === '\x1b\x1b\b') {
          key.name = 'backspace';
          key.meta = (s.charAt(0) === '\x1b');
        } else if (s === '\x7f' || s === '\x1b\x7f' || s === '\x1b\x1b\x7f') {
          key.name = 'backspace';
          key.meta = (s.charAt(0) === '\x1b');
        } else if (s === '\x1b' || s === '\x1b\x1b' || s === '\x1b\x1b\x1b') {
          key.name = 'escape';
          key.meta = (s.length >= 2);
        } else if (s === ' ' || s === '\x1b ' || s === '\x1b\x1b ') {
          key.name = 'space';
          key.meta = (s.length >= 2);
        } else if (s.length === 1 && s <= '\x1a') {
          key.name = String.fromCharCode(s.charCodeAt(0) + 96);
          key.ctrl = true;
        } else if (s.length === 1 && s >= '0' && s <= '9') {
          key.name = 'number';
        } else if (s.length === 1 && s >= 'a' && s <= 'z') {
          key.name = s;
        } else if (s.length === 1 && s >= 'A' && s <= 'Z') {
          key.name = s.toLowerCase();
          key.shift = true;
        } else if ((parts = META_KEY_RE.exec(s))) {
          key.meta = true;
          key.shift = /^[A-Z]$/.test(parts[1]);
          key.name = (parts[1] >= '0' && parts[1] <= '9') ? 'number' : parts[1].toLowerCase();
        } else if ((parts = FN_KEY_RE.exec(s))) {
          const segs = s.split('');
          if (segs[0] === '\x1b' && segs[1] === '\x1b') key.meta = true;
          const code = [parts[1], parts[2], parts[4], parts[6]].filter(Boolean).join('');
          const knownName = CSI_KEY_NAMES[code];
          if (knownName) {
            const modifier = ((parts[3] || parts[5] || 1) - 1);
            key.ctrl = !!(modifier & 4);
            key.meta = !!(modifier & 10) || key.meta;
            key.shift = !!(modifier & 1);
            key.code = code;
            if (SHIFT_CODES.has(code)) key.shift = true;
            if (CTRL_CODES.has(code)) key.ctrl = true;
            key.name = knownName;
          } else {
            key.code = s.slice(s.startsWith('\x1b\x1b') ? 2 : 1);
            key.name = 'undefined';
          }
        } else if (s.length > 1 && s[0] === '\x1b') {
          key.meta = true;
          const rest = s.startsWith('\x1b\x1b') ? s.slice(2) : s.slice(1);
          if (rest === '\r') key.name = 'return';
          else if (rest === '\n') key.name = 'enter';
          else if (rest === '\t') key.name = 'tab';
          else if (rest === '\x1b') key.name = 'escape';
          else if (rest === ' ') key.name = 'space';
          else if (rest === '\b' || rest === '\x7f') key.name = 'backspace';
          else if (rest.length === 1 && rest <= '\x1a') { key.name = String.fromCharCode(rest.charCodeAt(0) + 96); key.ctrl = true; }
          else if (rest.length === 1 && rest >= 'a' && rest <= 'z') key.name = rest;
          else if (rest.length === 1 && rest >= 'A' && rest <= 'Z') { key.name = rest.toLowerCase(); key.shift = true; }
        }
        if (s.length === 1 || (s.length === 2 && s.codePointAt(0) > 0xffff)) ch = s;
        if (key.name !== undefined || ch !== undefined || key.meta) {
          stream.emit('keypress', ch, key);
        }
      };

      // Streaming escape-sequence state machine (handles split chunks & escapeCodeTimeout)
      let escBuf = '';
      let escTimer = null;
      const clearEscTimer = () => { if (escTimer) { clearTimeout(escTimer); escTimer = null; } };
      const flushEscBuf = () => {
        clearEscTimer();
        if (!escBuf) return;
        const pending = escBuf;
        escBuf = '';
        if (pending === '\x1b') {
          stream.emit('keypress', undefined, { sequence: '\x1b', name: 'escape', ctrl: false, meta: true, shift: false });
        } else {
          emitOneKey(pending);
        }
      };

      const feedChar = (ch) => {
        clearEscTimer();
        if (!escBuf) {
          if (ch === '\x1b') {
            escBuf = '\x1b';
            escTimer = setTimeout(flushEscBuf, escTimeout);
            if (escTimer && typeof escTimer.unref === 'function') escTimer.unref();
            return;
          }
          emitOneKey(ch);
          return;
        }
        escBuf += ch;
        const afterEsc = escBuf.startsWith('\x1b\x1b') ? escBuf.slice(2) : escBuf.slice(1);
        if (escBuf === '\x1b\x1b') {
          escTimer = setTimeout(flushEscBuf, escTimeout);
          if (escTimer && typeof escTimer.unref === 'function') escTimer.unref();
          return;
        }
        if (afterEsc === '[' || afterEsc === 'O' || afterEsc === 'N' || afterEsc === '[[') {
          escTimer = setTimeout(flushEscBuf, escTimeout);
          if (escTimer && typeof escTimer.unref === 'function') escTimer.unref();
          return;
        }
        if (afterEsc[0] === '[' || afterEsc[0] === 'O' || afterEsc[0] === 'N') {
          if (/^(?:\[\[?|O|N)[\d;]*$/.test(afterEsc)) {
            escTimer = setTimeout(flushEscBuf, escTimeout);
            if (escTimer && typeof escTimer.unref === 'function') escTimer.unref();
            return;
          }
          const seq = escBuf;
          escBuf = '';
          emitOneKey(seq);
          return;
        }
        const seq = escBuf;
        escBuf = '';
        emitOneKey(seq);
      };

      stream.on('data', (chunk) => {
        if (typeof stream.listenerCount === 'function' && stream.listenerCount('keypress') === 0) return;
        const s = typeof chunk === 'string'
          ? chunk
          : (stream._rlDecoder ? stream._rlDecoder.write(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)) : Buffer.from(chunk).toString('utf8'));
        if (!s) return;
        for (let i = 0; i < s.length; i++) {
          const cp = s.codePointAt(i);
          const ch = cp > 0xffff ? (i++, String.fromCodePoint(cp)) : s[i];
          if (ch === '\r' && s[i + 1] === '\n') {
            feedChar('\r');
            i++;
          } else {
            feedChar(ch);
          }
        }
      });
      stream.on('end', () => {
        if (escBuf) {
          clearEscTimer();
          const pending = escBuf;
          escBuf = '';
          emitOneKey(pending);
        }
      });
    }

    function commonPrefixOf(strings) {
      if (!strings.length) return '';
      let prefix = strings[0];
      for (let i = 1; i < strings.length; i++) {
        let j = 0;
        const s = strings[i];
        while (j < prefix.length && j < s.length && prefix[j] === s[j]) j++;
        prefix = prefix.slice(0, j);
        if (!prefix) break;
      }
      return prefix;
    }

    class InterfaceImpl extends EventEmitter {
      constructor(input, output, completer, terminal) {
        super();
        let opts;
        if (input && typeof input === 'object' && 'input' in input) {
          opts = input;
        } else {
          opts = { input, output, completer, terminal };
        }
        if (opts.completer !== undefined && typeof opts.completer !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', "The property 'options.completer' is invalid.", TypeError);
        }
        if (opts.history !== undefined && !Array.isArray(opts.history)) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.history" property must be an instance of Array.', TypeError);
        }
        if (opts.historySize !== undefined) {
          if (typeof opts.historySize !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.historySize" property must be of type number.', TypeError);
          }
          if (Number.isNaN(opts.historySize) || opts.historySize < 0) {
            throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.historySize" is out of range.', RangeError);
          }
        }
        if (opts.tabSize !== undefined) {
          if (typeof opts.tabSize !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.tabSize" property must be of type number.', TypeError);
          }
          if (!Number.isInteger(opts.tabSize) || opts.tabSize < 1) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "tabSize" is out of range. It must be an integer. Received ${opts.tabSize}`, RangeError);
          }
        }
        if (opts.escapeCodeTimeout !== undefined) {
          if (typeof opts.escapeCodeTimeout !== 'number' || Number.isNaN(opts.escapeCodeTimeout) || opts.escapeCodeTimeout < 0) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.escapeCodeTimeout' is invalid. Received ${opts.escapeCodeTimeout}`, TypeError);
          }
          this.escapeCodeTimeout = opts.escapeCodeTimeout;
        } else {
          this.escapeCodeTimeout = 500;
        }
        this.input = opts.input;
        this.output = opts.output || null;
        this.completer = typeof opts.completer === 'function' ? opts.completer : null;
        this.terminal = opts.terminal !== undefined ? Boolean(opts.terminal) : Boolean(this.output && this.output.isTTY);
        this.line = '';
        this.cursor = 0;
        this.tabSize = opts.tabSize !== undefined ? opts.tabSize : 8;
        this.history = Array.isArray(opts.history) ? opts.history.slice() : [];
        this.historySize = opts.historySize !== undefined ? opts.historySize : 30;
        this.removeHistoryDuplicates = Boolean(opts.removeHistoryDuplicates);
        this.historyIndex = -1;
        this._substringSearch = null;
        this._killRing = [];
        this._killRingCursor = 0;
        this._lastWasYank = false;
        this._yankLen = 0;
        this._undoStack = [];
        this._redoStack = [];
        this._savedPrompt = null;
        this._prompt = opts.prompt !== undefined ? String(opts.prompt) : '> ';
        this.crlfDelay = opts.crlfDelay === Infinity ? Infinity : Math.max(100, Number(opts.crlfDelay) || 100);
        this.closed = false;
        this.paused = false;
        this._sawReturnAt = 0;
        this._pendingBuf = '';
        this._questionCallback = null;
        this._lastTabKey = false;
        const SD = builtins.string_decoder && builtins.string_decoder.StringDecoder;
        if (this.input && typeof this.input === 'object') {
          if (!this.input._rlDecoder && typeof SD === 'function') {
            this.input._rlDecoder = new SD('utf8');
          }
          this._decoder = this.input._rlDecoder || null;
        } else {
          this._decoder = typeof SD === 'function' ? new SD('utf8') : null;
        }
        this._iterQueue = null;

        if (opts.signal && typeof opts.signal === 'object') {
          const onAbort = () => this.close();
          if (opts.signal.aborted) queueMicrotask(onAbort);
          else if (typeof opts.signal.addEventListener === 'function') opts.signal.addEventListener('abort', onAbort, { once: true });
        }

        const onData = (chunk) => {
          if (this.closed) return;
          const str = typeof chunk === 'string'
            ? chunk
            : (this._decoder ? this._decoder.write(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)) : Buffer.from(chunk).toString('utf8'));
          if (str) this._onString(str, true);
        };
        const onKeypress = (s, key) => {
          if (this.closed) return;
          if (key && key.name === 'escape' && !key.ctrl && !key.meta) return;
          if (key && (key.ctrl || key.meta || key.name === 'return' || key.name === 'enter' || key.sequence === '\x1f' || key.sequence === '\x1e' ||
              key.name === 'home' || key.name === 'end' || key.name === 'left' || key.name === 'right' ||
              key.name === 'up' || key.name === 'down' || key.name === 'backspace' || key.name === 'delete')) {
            this.write(s, key);
            return;
          }
          const str = s !== undefined ? String(s) : (key && typeof key.sequence === 'string' ? key.sequence : '');
          if (str) this._onString(str, true);
        };
        const onEnd = () => {
          if (this.closed) return;
          if (this._decoder && !this.terminal) {
            const tail = this._decoder.end();
            if (tail) this._onString(tail, true);
          }
          if (this._pendingBuf.length > 0) {
            const line = this._pendingBuf;
            this._pendingBuf = '';
            this._emitLine(line);
          }
          this.close();
        };
        const onError = (err) => {
          this.emit('error', err);
        };
        const onClose = () => {
          if (!this.closed) {
            if (this._pendingBuf.length > 0 && this.input && this.input.readableEnded) {
              const line = this._pendingBuf;
              this._pendingBuf = '';
              this._emitLine(line);
            }
            this.close();
          }
        };
        this._onData = onData;
        this._onKeypress = onKeypress;
        this._onEnd = onEnd;
        this._onError = onError;
        this._onClose = onClose;

        if (this.input && typeof this.input.on === 'function') {
          if (this.terminal) {
            emitKeypressEvents(this.input, this);
            this.input.on('keypress', onKeypress);
          } else {
            this.input.on('data', onData);
          }
          this.input.on('end', onEnd);
          this.input.on('error', onError);
          this.input.on('close', onClose);
          if (this.terminal) this._setRawMode(true);
          if (typeof this.input.resume === 'function') this.input.resume();
        }
      }
      _tabComplete(lastKeypressWasTab) {
        if (!this.completer) return;
        const self = this;
        const finish = (err, result) => {
          if (err) {
            if (self.output && typeof self.output.write === 'function') {
              self.output.write(`Tab completion error: ${err && err.stack ? err.stack : String(err)}\r\n`);
            }
            return;
          }
          if (!Array.isArray(result)) return;
          const completions = Array.isArray(result[0]) ? result[0] : [];
          const completeOn = typeof result[1] === 'string' ? result[1] : '';
          if (completions.length === 0) return;
          if (completions.length === 1) {
            const target = completions[0];
            if (target.startsWith(completeOn)) {
              const add = target.slice(completeOn.length);
              if (add) {
                self._pendingBuf += add;
                self.line = self._pendingBuf;
                self.cursor = self.line.length;
                if (self.output && typeof self.output.write === 'function') self.output.write(add);
              }
            } else {
              const base = completeOn.length > 0 && self._pendingBuf.endsWith(completeOn)
                ? self._pendingBuf.slice(0, self._pendingBuf.length - completeOn.length)
                : self._pendingBuf;
              self._pendingBuf = base + target;
              self.line = self._pendingBuf;
              self.cursor = self.line.length;
              if (self.output && typeof self.output.write === 'function') {
                const colPos = getStringWidth(self._prompt + self.line.slice(0, self.cursor)) + 1;
                self.output.write('\x1b[1G');
                self.output.write('\x1b[0J');
                self.output.write(`${self._prompt}${self.line}`);
                self.output.write(`\x1b[${colPos}G`);
              }
            }
            return;
          }
          const nonEmpty = completions.filter((c) => typeof c === 'string' && c.length > 0);
          const prefix = commonPrefixOf(nonEmpty);
          if (prefix.length > completeOn.length) {
            const add = prefix.slice(completeOn.length);
            self._pendingBuf += add;
            self.line = self._pendingBuf;
            self.cursor = self.line.length;
            if (self.output && typeof self.output.write === 'function') self.output.write(add);
            return;
          }
          if (!lastKeypressWasTab) return;
          if (self.output && typeof self.output.write === 'function') {
            const cols = self.output.columns;
            let table = '';
            if (typeof cols === 'number' && cols > 0) {
              // Group into columns separated by empty-string group markers
              const groups = [];
              let cur = [];
              for (const item of completions) {
                if (item === '') {
                  if (cur.length) groups.push(cur);
                  groups.push(['']);
                  cur = [];
                } else {
                  cur.push(item);
                }
              }
              if (cur.length) groups.push(cur);
              const maxWidth = nonEmpty.reduce((m, s) => Math.max(m, getStringWidth(s)), 0) + 2;
              const perRow = Math.max(1, Math.floor(cols / maxWidth));
              const lines = [];
              for (const g of groups) {
                if (g.length === 1 && g[0] === '') {
                  lines.push('');
                  continue;
                }
                for (let i = 0; i < g.length; i += perRow) {
                  const row = g.slice(i, i + perRow);
                  let lineStr = '';
                  for (let j = 0; j < row.length; j++) {
                    lineStr += row[j];
                    if (j + 1 < row.length) {
                      const pad = Math.max(2, maxWidth - getStringWidth(row[j]));
                      lineStr += ' '.repeat(pad);
                    }
                  }
                  lines.push(lineStr);
                }
              }
              table = lines.join('\r\n');
            } else {
              table = completions.join('\r\n');
            }
            const colPos = getStringWidth(self._prompt + self.line.slice(0, self.cursor)) + 1;
            self.output.write(`\r\n${table}\r\n\r\n`);
            self.output.write('\x1b[1G');
            self.output.write('\x1b[0J');
            self.output.write(`${self._prompt}${self.line}`);
            self.output.write(`\x1b[${colPos}G`);
          }
        };
        try {
          if (this.completer.length >= 2) {
            this.completer(this.line, finish);
          } else {
            const ret = this.completer(this.line);
            if (ret && typeof ret.then === 'function') {
              ret.then((res) => finish(null, res), (err) => finish(err));
            } else if (this._asyncCompleter) {
              Promise.resolve(ret).then((res) => finish(null, res), (err) => finish(err));
            } else {
              finish(null, ret);
            }
          }
        } catch (err) {
          if (this._asyncCompleter) {
            Promise.reject(err).then(null, (e) => finish(e));
          } else {
            finish(err);
          }
        }
      }
      _onString(str, fromInput) {
        let s = str;
        if (this._sawReturnAt && s.startsWith('\n')) {
          const elapsed = Date.now() - this._sawReturnAt;
          this._sawReturnAt = 0;
          if (this.crlfDelay === Infinity || elapsed <= this.crlfDelay) {
            s = s.slice(1);
          }
        } else if (s.length > 0) {
          this._sawReturnAt = 0;
        }
        if (this.terminal && this.completer && s.includes('\t')) {
          for (let k = 0; k < s.length; k++) {
            const ch = s[k];
            if (ch === '\t') {
              const wasTab = this._lastTabKey;
              this._lastTabKey = true;
              this._tabComplete(wasTab);
            } else {
              this._lastTabKey = false;
              if (fromInput && this.output && typeof this.output.write === 'function' && ch !== '\r' && ch !== '\n') {
                this.output.write(ch);
              }
              this._onString(ch, false);
            }
          }
          return;
        }
        if (s.length > 0) this._lastTabKey = false;
        const echo = () => {
          if (!fromInput || !this.terminal || !this.output || typeof this.output.write !== 'function') return;
          const printable = s.replace(/\r?\n/g, '\r\n');
          if (printable) this.output.write(printable);
        };
        // Typed text reaches the line before its echo reaches the output; a line
        // ending is echoed before the line is handed over. Both follow Node.js.
        if (!s.includes('\r') && !s.includes('\n')) {
          if (s.length > 0 && this.cursor < this._pendingBuf.length) {
            this._substringSearch = null;
            this.historyIndex = -1;
            this._lastWasYank = false;
            this._pendingBuf = this._pendingBuf.slice(0, this.cursor) + s + this._pendingBuf.slice(this.cursor);
            this.line = this._pendingBuf;
            this.cursor += s.length;
          } else {
            this._pendingBuf += s;
            this.line = this._pendingBuf;
            this.cursor = this.line.length;
          }
          echo();
          return;
        }
        echo();
        let buf = this._pendingBuf + s;
        this._pendingBuf = '';
        let i = 0;
        while (i < buf.length) {
          const ch = buf[i];
          if (ch === '\r') {
            const line = buf.slice(0, i);
            if (i + 1 < buf.length) {
              const tail = buf[i + 1] === '\n' ? buf.slice(i + 2) : buf.slice(i + 1);
              this._pendingBuf = '';
              this._emitLine(line);
              if (this.closed) return;
              buf = this._pendingBuf + tail;
              this._pendingBuf = '';
              i = 0;
            } else {
              this._sawReturnAt = Date.now();
              this._pendingBuf = '';
              this._emitLine(line);
              if (this.closed) return;
              buf = this._pendingBuf;
              this._pendingBuf = '';
              break;
            }
          } else if (ch === '\n') {
            const line = buf.slice(0, i);
            const tail = buf.slice(i + 1);
            this._pendingBuf = '';
            this._emitLine(line);
            if (this.closed) return;
            buf = this._pendingBuf + tail;
            this._pendingBuf = '';
            i = 0;
          } else {
            i++;
          }
        }
        this._pendingBuf = buf;
        this.line = buf;
        this.cursor = buf.length;
      }
      _emitLine(line) {
        this.line = '';
        this.cursor = 0;
        this.historyIndex = -1;
        this._substringSearch = null;
        this._lastWasYank = false;
        this._undoStack.length = 0;
        this._redoStack.length = 0;
        if (this.historySize > 0 && line.length > 0) {
          if (this.removeHistoryDuplicates) {
            const dupIdx = this.history.indexOf(line);
            if (dupIdx !== -1) this.history.splice(dupIdx, 1);
            this.history.unshift(line);
            if (this.history.length > this.historySize) this.history.pop();
            this.emit('history', this.history);
          } else if (this.history[0] !== line) {
            this.history.unshift(line);
            if (this.history.length > this.historySize) this.history.pop();
            this.emit('history', this.history);
          }
        }
        if (this._questionCallback) {
          const cb = this._questionCallback;
          this._questionCallback = null;
          if (this._savedPrompt !== null) {
            this._prompt = this._savedPrompt;
            this._savedPrompt = null;
          }
          cb(line);
        } else {
          this.emit('line', line);
        }
      }
      getCursorPos() {
        const columns = (this.output && typeof this.output.columns === 'number' && this.output.columns > 0)
          ? this.output.columns
          : Infinity;
        const tabSize = this.tabSize || 8;
        const strBeforeCursor = (this._prompt + this.line.slice(0, this.cursor)).replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, '');
        const lines = strBeforeCursor.split('\n');
        let rows = 0;
        let cols = 0;
        for (let li = 0; li < lines.length; li++) {
          let lineCols = 0;
          let prevZwj = false;
          for (const ch of lines[li]) {
            const cp = ch.codePointAt(0);
            if (cp === 0x09) {
              prevZwj = false;
              lineCols += tabSize - (lineCols % tabSize);
            } else if (cp === 0x200d) {
              prevZwj = true;
            } else if (cp <= 0x1f || (cp >= 0x7f && cp <= 0x9f)) {
              prevZwj = false;
            } else if (isZeroWidthCodePoint(cp)) {
              // zero width
            } else if (prevZwj) {
              prevZwj = false;
            } else {
              lineCols += isFullWidthCodePoint(cp) ? 2 : 1;
            }
          }
          if (li < lines.length - 1) {
            if (Number.isFinite(columns) && lineCols > columns) {
              rows += Math.ceil(lineCols / columns);
            } else {
              rows += 1;
            }
          } else {
            if (Number.isFinite(columns)) {
              rows += Math.floor(lineCols / columns);
              cols = lineCols % columns;
            } else {
              cols = lineCols;
            }
          }
        }
        return { rows, cols };
      }
      setPrompt(prompt) { this._prompt = String(prompt); }
      getPrompt() { return this._prompt; }
      prompt(_preserveCursor) {
        if (this.paused) this.resume();
        if (this.output && typeof this.output.write === 'function') this.output.write(this._prompt);
      }
      question(query, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? {} : (optsOrCb || {});
        if (opts && opts.signal && opts.signal.aborted) return;
        const qStr = query !== undefined && query !== null ? String(query) : '';
        if (this._savedPrompt === null) this._savedPrompt = this._prompt;
        this._prompt = qStr;
        if (this.output && typeof this.output.write === 'function' && qStr) this.output.write(qStr);
        if (typeof cb === 'function') this._questionCallback = cb;
      }
      _pushUndo() {
        this._undoStack.push({ line: this.line, cursor: this.cursor });
        this._redoStack.length = 0;
      }
      _pushKill(text) {
        if (!text) return;
        this._killRing.unshift(text);
        if (this._killRing.length > 32) this._killRing.pop();
        this._killRingCursor = 0;
      }
      _prevCharOffset(pos) {
        if (pos <= 0) return 0;
        const c = this.line.charCodeAt(pos - 1);
        if (pos >= 2 && c >= 0xdc00 && c <= 0xdfff) {
          const hi = this.line.charCodeAt(pos - 2);
          if (hi >= 0xd800 && hi <= 0xdbff) return pos - 2;
        }
        return pos - 1;
      }
      _nextCharOffset(pos) {
        if (pos >= this.line.length) return this.line.length;
        const c = this.line.charCodeAt(pos);
        if (pos + 1 < this.line.length && c >= 0xd800 && c <= 0xdbff) {
          const lo = this.line.charCodeAt(pos + 1);
          if (lo >= 0xdc00 && lo <= 0xdfff) return pos + 2;
        }
        return pos + 1;
      }
      _historyNext() {
        if (this.history.length === 0) return;
        if (this.historyIndex === -1 && this._substringSearch === null && this.line.length > 0) {
          this._substringSearch = this.line;
        }
        const search = this._substringSearch;
        if (search !== null) {
          let idx = this.historyIndex + 1;
          while (idx < this.history.length) {
            if (this.history[idx].startsWith(search)) {
              this.historyIndex = idx;
              this.line = this.history[idx];
              this._pendingBuf = this.line;
              this.cursor = this.line.length;
              return;
            }
            idx++;
          }
          this.historyIndex = this.history.length;
          this.line = search;
          this._pendingBuf = this.line;
          this.cursor = this.line.length;
          return;
        }
        if (this.historyIndex + 1 < this.history.length) {
          this.historyIndex++;
          this.line = this.history[this.historyIndex];
          this._pendingBuf = this.line;
          this.cursor = this.line.length;
        }
      }
      _historyPrev() {
        if (this.history.length === 0) return;
        if (this.historyIndex === -1) {
          this._substringSearch = this.line;
          return;
        }
        const search = this._substringSearch;
        if (search !== null) {
          let idx = Math.min(this.historyIndex - 1, this.history.length - 1);
          while (idx >= 0) {
            if (this.history[idx].startsWith(search)) {
              this.historyIndex = idx;
              this.line = this.history[idx];
              this._pendingBuf = this.line;
              this.cursor = this.line.length;
              return;
            }
            idx--;
          }
          this.historyIndex = -1;
          this.line = search;
          this._pendingBuf = this.line;
          this.cursor = this.line.length;
          return;
        }
        if (this.historyIndex > 0) {
          this.historyIndex--;
          this.line = this.history[this.historyIndex];
          this._pendingBuf = this.line;
          this.cursor = this.line.length;
        } else {
          this.historyIndex = -1;
          this._substringSearch = this.line;
        }
      }
      write(data, key) {
        if (this.paused) this.resume();
        if (key && typeof key === 'object') {
          const isYankPop = Boolean(key.meta && key.name === 'y');
          if (!isYankPop) this._lastWasYank = false;
          if (key.sequence === '\x1f') {
            if (this._undoStack.length > 0) {
              this._redoStack.push({ line: this.line, cursor: this.cursor });
              const st = this._undoStack.pop();
              this.line = st.line;
              this._pendingBuf = this.line;
              this.cursor = st.cursor;
            }
            return;
          }
          if (key.sequence === '\x1e') {
            if (this._redoStack.length > 0) {
              this._undoStack.push({ line: this.line, cursor: this.cursor });
              const st = this._redoStack.pop();
              this.line = st.line;
              this._pendingBuf = this.line;
              this.cursor = st.cursor;
            }
            return;
          }
          if ((key.name === 'up' && !key.ctrl && !key.meta) || (key.ctrl && key.name === 'p')) {
            this._historyNext();
            return;
          }
          if ((key.name === 'down' && !key.ctrl && !key.meta) || (key.ctrl && key.name === 'n')) {
            this._historyPrev();
            return;
          }
          this._substringSearch = null;
          this.historyIndex = -1;
          if (key.ctrl && key.name === 'c') {
            if (this.listenerCount('SIGINT') > 0) this.emit('SIGINT');
            else this.close();
            return;
          }
          if (key.ctrl && key.name === 'l') {
            return;
          }
          if ((key.ctrl && key.name === 'u') || (key.ctrl && key.shift && key.name === 'backspace')) {
            if (this.cursor > 0) {
              this._pushUndo();
              this._pushKill(this.line.slice(0, this.cursor));
              this.line = this.line.slice(this.cursor);
              this._pendingBuf = this.line;
              this.cursor = 0;
            }
            return;
          }
          if ((key.ctrl && key.name === 'k') || (key.ctrl && key.shift && key.name === 'delete')) {
            if (this.cursor < this.line.length) {
              this._pushUndo();
              this._pushKill(this.line.slice(this.cursor));
              this.line = this.line.slice(0, this.cursor);
              this._pendingBuf = this.line;
            }
            return;
          }
          if (key.ctrl && key.name === 'y') {
            if (this._killRing.length > 0) {
              this._pushUndo();
              const txt = this._killRing[0];
              this._killRingCursor = 0;
              this.line = this.line.slice(0, this.cursor) + txt + this.line.slice(this.cursor);
              this._pendingBuf = this.line;
              this.cursor += txt.length;
              this._lastWasYank = true;
              this._yankLen = txt.length;
            }
            return;
          }
          if (key.meta && key.name === 'y') {
            if (this._lastWasYank && this._killRing.length > 1) {
              this._killRingCursor = (this._killRingCursor + 1) % this._killRing.length;
              const txt = this._killRing[this._killRingCursor];
              const start = this.cursor - this._yankLen;
              this.line = this.line.slice(0, start) + txt + this.line.slice(this.cursor);
              this._pendingBuf = this.line;
              this.cursor = start + txt.length;
              this._yankLen = txt.length;
            }
            return;
          }
          if (key.ctrl && key.name === 'a') {
            this.cursor = 0;
            return;
          }
          if (key.ctrl && key.name === 'e') {
            this.cursor = this.line.length;
            return;
          }
          if (key.name === 'home') {
            this.cursor = 0;
            return;
          }
          if (key.name === 'end') {
            this.cursor = this.line.length;
            return;
          }
          if ((key.name === 'left' && !key.ctrl && !key.meta) || (key.ctrl && key.name === 'b')) {
            this.cursor = this._prevCharOffset(this.cursor);
            return;
          }
          if ((key.name === 'right' && !key.ctrl && !key.meta) || (key.ctrl && key.name === 'f')) {
            this.cursor = this._nextCharOffset(this.cursor);
            return;
          }
          if ((key.meta && key.name === 'f') || (key.ctrl && key.name === 'right')) {
            const tail = this.line.slice(this.cursor);
            const m = /^\s*(?:[a-zA-Z0-9_]+|[^a-zA-Z0-9_\s]+)\s*/.exec(tail);
            if (m) this.cursor += m[0].length;
            else this.cursor = this.line.length;
            return;
          }
          if ((key.meta && key.name === 'b') || (key.ctrl && key.name === 'left')) {
            const head = this.line.slice(0, this.cursor);
            const m = /(?:[a-zA-Z0-9_]+|[^a-zA-Z0-9_\s]+)\s*$/.exec(head);
            if (m) this.cursor -= m[0].length;
            else this.cursor = 0;
            return;
          }
          if ((key.ctrl && key.name === 'w') || ((key.ctrl || key.meta) && !key.shift && key.name === 'backspace')) {
            if (this.cursor > 0) {
              this._pushUndo();
              const head = this.line.slice(0, this.cursor);
              const m = /(?:[a-zA-Z0-9_]+|[^a-zA-Z0-9_\s]+)\s*$/.exec(head);
              const newPos = m ? this.cursor - m[0].length : 0;
              this._pushKill(this.line.slice(newPos, this.cursor));
              this.line = this.line.slice(0, newPos) + this.line.slice(this.cursor);
              this._pendingBuf = this.line;
              this.cursor = newPos;
            }
            return;
          }
          if ((key.meta && key.name === 'd') || ((key.ctrl || key.meta) && !key.shift && key.name === 'delete')) {
            if (this.cursor < this.line.length) {
              this._pushUndo();
              const tail = this.line.slice(this.cursor);
              const m = /^\s*(?:[a-zA-Z0-9_]+|[^a-zA-Z0-9_\s]+)\s*/.exec(tail);
              const delLen = m ? m[0].length : tail.length;
              this._pushKill(this.line.slice(this.cursor, this.cursor + delLen));
              this.line = this.line.slice(0, this.cursor) + this.line.slice(this.cursor + delLen);
              this._pendingBuf = this.line;
            }
            return;
          }
          if ((key.name === 'backspace' && !key.ctrl && !key.meta) || (key.ctrl && key.name === 'h')) {
            if (this.cursor > 0) {
              this._pushUndo();
              const prev = this._prevCharOffset(this.cursor);
              this.line = this.line.slice(0, prev) + this.line.slice(this.cursor);
              this._pendingBuf = this.line;
              this.cursor = prev;
            }
            return;
          }
          if (key.ctrl && key.name === 'd' && this.line.length === 0) {
            this.close();
            return;
          }
          if ((key.name === 'delete' && !key.ctrl && !key.meta) || (key.ctrl && key.name === 'd')) {
            if (this.cursor < this.line.length) {
              this._pushUndo();
              const next = this._nextCharOffset(this.cursor);
              this.line = this.line.slice(0, this.cursor) + this.line.slice(next);
              this._pendingBuf = this.line;
            }
            return;
          }
          if (key.name === 'return' || key.name === 'enter') {
            // "enter" is the \n of a \r\n pair when it closely follows "return".
            const elapsed = this._sawReturnAt ? Date.now() - this._sawReturnAt : Infinity;
            const isPairTail = key.name === 'enter' && this._sawReturnAt !== 0 && (this.crlfDelay === Infinity || elapsed <= this.crlfDelay);
            this._sawReturnAt = 0;
            if (isPairTail) return;
            if (this.terminal && this.output && typeof this.output.write === 'function') this.output.write('\r\n');
            this._onString('\n', false);
            if (key.name === 'return') this._sawReturnAt = Date.now();
            return;
          }
        }
        if (data !== null && data !== undefined) {
          const s = String(data);
          if (this.terminal && this.output && typeof this.output.write === 'function') {
            this.output.write(s.replace(/\r?\n/g, '\r\n'));
          }
          this._onString(s, false);
        }
      }
      pause() {
        if (this.paused) return this;
        this.paused = true;
        if (this.input && typeof this.input.pause === 'function') this.input.pause();
        this.emit('pause');
        return this;
      }
      resume() {
        if (!this.paused) return this;
        this.paused = false;
        if (this.input && typeof this.input.resume === 'function') this.input.resume();
        this.emit('resume');
        return this;
      }
      _setRawMode(mode) {
        if (this.input && typeof this.input.setRawMode === 'function') {
          return this.input.setRawMode(mode);
        }
      }
      close() {
        if (this.closed) return;
        this.pause();
        if (this.terminal) this._setRawMode(false);
        this.closed = true;
        if (this.input && typeof this.input.removeListener === 'function') {
          if (this.terminal && this._onKeypress) this.input.removeListener('keypress', this._onKeypress);
          else this.input.removeListener('data', this._onData);
          this.input.removeListener('end', this._onEnd);
          this.input.removeListener('error', this._onError);
          this.input.removeListener('close', this._onClose);
        }
        this.emit('close');
      }
      [Symbol.dispose]() { this.close(); }
      [Symbol.asyncIterator]() {
        const self = this;
        if (!this._iterState) {
          const state = {
            lines: [],
            closed: this.closed,
            err: null,
            waiters: [],
            activeIters: 0,
            onLine(l) {
              if (state.waiters.length > 0) {
                state.waiters.shift().resolve({ value: l, done: false });
              } else {
                state.lines.push(l);
                self.pause();
              }
            },
            onClose() {
              state.closed = true;
              while (state.waiters.length > 0) state.waiters.shift().resolve({ value: undefined, done: true });
            },
            onError(e) {
              state.err = e;
              state.closed = true;
              if (state.waiters.length > 0) {
                state.waiters.shift().reject(e);
                while (state.waiters.length > 0) state.waiters.shift().resolve({ value: undefined, done: true });
              }
            },
          };
          this._iterState = state;
          this.on('line', state.onLine);
          this.once('close', state.onClose);
          this.once('error', state.onError);
        }
        const st = this._iterState;
        st.activeIters++;
        return {
          [Symbol.for('nodejs.watermarkData')]: {
            high: 1024,
            low: 512,
            get size() { return st.lines.length; },
          },
          next() {
            if (st.lines.length > 0) {
              const value = st.lines.shift();
              if (st.lines.length === 0 && !st.closed) {
                self.paused = false;
                if (self.input && typeof self.input.resume === 'function') {
                  const inp = self.input;
                  if (!inp._rlSoftUnpaused) {
                    inp._rlSoftUnpaused = true;
                    const origIsPaused = Object.prototype.hasOwnProperty.call(inp, 'isPaused') ? inp.isPaused : undefined;
                    const restore = () => {
                      if (!inp._rlSoftUnpaused) return;
                      inp._rlSoftUnpaused = false;
                      if (origIsPaused !== undefined) inp.isPaused = origIsPaused;
                      else delete inp.isPaused;
                    };
                    inp._rlRestoreSoftUnpause = restore;
                    inp.isPaused = () => false;
                    const resumeLater = () => {
                      restore();
                      if (!self.paused && !st.closed) inp.resume();
                    };
                    if (typeof setImmediate === 'function') setImmediate(resumeLater);
                    else setTimeout(resumeLater, 0);
                  }
                }
              }
              return Promise.resolve({ value, done: false });
            }
            if (st.err) {
              const e = st.err;
              st.err = null;
              return Promise.reject(e);
            }
            if (st.closed) return Promise.resolve({ value: undefined, done: true });
            if (self.input && typeof self.input._rlRestoreSoftUnpause === 'function') {
              self.input._rlRestoreSoftUnpause();
            }
            if (self.paused) self.resume();
            else if (self.input && typeof self.input.resume === 'function') self.input.resume();
            return new Promise((resolve, reject) => st.waiters.push({ resolve, reject }));
          },
          return() {
            st.activeIters--;
            if (st.activeIters <= 0) {
              self.removeListener('line', st.onLine);
              self.removeListener('close', st.onClose);
              self.removeListener('error', st.onError);
              self._iterState = null;
              self.close();
            }
            return Promise.resolve({ value: undefined, done: true });
          },
          [Symbol.asyncIterator]() { return this; },
        };
      }
      [Symbol.dispose]() { this.close(); }
      [Symbol.asyncDispose]() { this.close(); return Promise.resolve(); }
    }

    function Interface(input, output, completer, terminal) {
      return new InterfaceImpl(input, output, completer, terminal);
    }
    Interface.prototype = InterfaceImpl.prototype;
    Object.setPrototypeOf(Interface, InterfaceImpl);

    function createInterface(input, output, completer, terminal) {
      return new InterfaceImpl(input, output, completer, terminal);
    }

    class PromisesInterface extends InterfaceImpl {
      constructor(input, output, completer, terminal) {
        super(input, output, completer, terminal);
        this._asyncCompleter = true;
      }
      question(query, options) {
        if (options !== undefined && options !== null && typeof options !== 'object') {
          return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError));
        }
        const sig = options && options.signal;
        if (sig !== undefined && (sig === null || typeof sig !== 'object' || typeof sig.aborted !== 'boolean' || typeof sig.addEventListener !== 'function')) {
          return Promise.reject(nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.signal" property must be an instance of AbortSignal.', TypeError));
        }
        const makeRlAbort = (s) => {
          const e = nodeErr('ABORT_ERR', 'The operation was aborted');
          e.name = 'AbortError';
          if (s && s.reason !== undefined) e.cause = s.reason;
          return e;
        };
        return new Promise((resolve, reject) => {
          if (sig && sig.aborted) {
            reject(makeRlAbort(sig));
            return;
          }
          let onAbort = null;
          if (sig) {
            onAbort = () => {
              this._questionCallback = null;
              reject(makeRlAbort(sig));
            };
            sig.addEventListener('abort', onAbort, { once: true });
          }
          super.question(query, options, (answer) => {
            if (sig && onAbort) sig.removeEventListener('abort', onAbort);
            resolve(answer);
          });
        });
      }
    }
    class PromisesReadline {
      constructor(stream, options) {
        if (!stream || typeof stream !== 'object' || typeof stream.write !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "stream" argument must be an instance of Writable.', TypeError);
        }
        this._stream = stream;
        this._autoCommit = Boolean(options && options.autoCommit);
        this._ops = [];
      }
      clearLine(dir) {
        const code = dir < 0 ? CSI.kClearToLineBeginning : dir > 0 ? CSI.kClearToLineEnd : CSI.kClearLine;
        this._ops.push(code);
        if (this._autoCommit) this.commit();
        return this;
      }
      clearScreenDown() {
        this._ops.push(CSI.kClearScreenDown);
        if (this._autoCommit) this.commit();
        return this;
      }
      cursorTo(x, y) {
        if (typeof x !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "x" argument must be of type number.', TypeError);
        if (y !== undefined && typeof y !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "y" argument must be of type number.', TypeError);
        if (!Number.isInteger(x)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "x" is out of range. It must be an integer. Received ${x}`, RangeError);
        if (y !== undefined && !Number.isInteger(y)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "y" is out of range. It must be an integer. Received ${y}`, RangeError);
        this._ops.push(typeof y === 'number' ? CSI`${y + 1};${x + 1}H` : CSI`${x + 1}G`);
        if (this._autoCommit) this.commit();
        return this;
      }
      moveCursor(dx, dy) {
        let seq = '';
        if (dx < 0) seq += CSI`${-dx}D`;
        else if (dx > 0) seq += CSI`${dx}C`;
        if (dy < 0) seq += CSI`${-dy}A`;
        else if (dy > 0) seq += CSI`${dy}B`;
        if (seq) this._ops.push(seq);
        if (this._autoCommit) this.commit();
        return this;
      }
      rollback() { this._ops = []; return this; }
      commit() {
        const seq = this._ops.splice(0).join('');
        if (!seq) return Promise.resolve();
        return new Promise((resolve, reject) => {
          try {
            this._stream.write(seq, (err) => {
              if (err) reject(err);
              else resolve();
            });
          } catch (err) {
            reject(err);
          }
        });
      }
    }

    const readlinePromises = {
      Interface: PromisesInterface,
      Readline: PromisesReadline,
      createInterface(input, output, completer, terminal) {
        return new PromisesInterface(input, output, completer, terminal);
      },
    };
    const existingRl = builtins.readline && typeof builtins.readline === 'object' ? builtins.readline : null;
    const rlTarget = existingRl || {};
    rlTarget.Interface = Interface;
    if (typeof Interface.prototype.question === 'function') {
      Interface.prototype.question[Symbol.for('nodejs.util.promisify.custom')] = function question(query, options) {
        return PromisesInterface.prototype.question.call(this, query, options);
      };
    }
    rlTarget.createInterface = createInterface;
    rlTarget.emitKeypressEvents = emitKeypressEvents;
    rlTarget.clearLine = clearLine;
    rlTarget.clearScreenDown = clearScreenDown;
    rlTarget.cursorTo = cursorTo;
    rlTarget.moveCursor = moveCursor;
    rlTarget[Symbol.for('__BUN_INTERNALS_DO_NOT_USE_OR_YOU_WILL_BE_FIRED__')] = {
      CSI,
      utils: {
        getStringWidth,
        stripVTControlCharacters: (builtins.util && typeof builtins.util.stripVTControlCharacters === 'function')
          ? builtins.util.stripVTControlCharacters
          : ((s) => String(s).replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, '')),
      },
    };
    rlTarget.promises = readlinePromises;
    builtins.readline = rlTarget;
    builtins['node:readline'] = rlTarget;
    builtins['readline/promises'] = readlinePromises;
    builtins['node:readline/promises'] = readlinePromises;
  }

  return {
    readline: builtins.readline,
    'node:readline': builtins['node:readline'],
    'readline/promises': builtins['readline/promises'],
    'node:readline/promises': builtins['node:readline/promises'],
  };
};
