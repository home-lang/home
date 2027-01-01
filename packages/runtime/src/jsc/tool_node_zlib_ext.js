// Lazy-loaded node:zlib streaming classes, unzip, crc32, Brotli & Zstd.
globalThis.__home_tool_init_zlib_ext = function(deps) {
  'use strict';
  const { builtins, Buffer, Transform, nodeErr, nativeBrotli: nativeBrotliDep } = deps;
  const nativeBufferConcat = Buffer.concat.bind(Buffer);
  // ---- 4. node:zlib streaming classes + unzip + crc32 + option validation ----
  if (builtins.zlib) {
    const zlib = builtins.zlib;
    const origGzipSync = zlib.gzipSync;
    const origGunzipSync = zlib.gunzipSync;
    const origDeflateSync = zlib.deflateSync;
    const origInflateSync = zlib.inflateSync;
    const origDeflateRawSync = zlib.deflateRawSync;
    const origInflateRawSync = zlib.inflateRawSync;

    function fmtZlibReceived(val) {
      if (val === null) return 'null';
      if (val === undefined) return 'undefined';
      if (typeof val === 'string') return `type string ('${val}')`;
      if (typeof val === 'number' || typeof val === 'boolean' || typeof val === 'bigint') return `type ${typeof val} (${String(val)})`;
      if (typeof val === 'symbol') return `type symbol (${val.toString()})`;
      if (typeof val === 'function') return `function ${val.name || ''}`;
      return `an instance of ${val && val.constructor && val.constructor.name || 'Object'}`;
    }

    function validateZlibOpts(opts, windowBitsMode, allowNonObject) {
      if (opts === undefined || opts === null) return {};
      if (typeof opts !== 'object') {
        if (allowNonObject) return {};
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object. Received ${fmtZlibReceived(opts)}`, TypeError);
      }
      if (opts.chunkSize !== undefined) {
        if (typeof opts.chunkSize !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.chunkSize" property must be of type number. Received ${fmtZlibReceived(opts.chunkSize)}`, TypeError);
        if (!Number.isFinite(opts.chunkSize)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.chunkSize" is out of range. It must be a finite number. Received ${opts.chunkSize}`, RangeError);
        if (opts.chunkSize < 64) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.chunkSize" is out of range. It must be >= 64. Received ${opts.chunkSize}`, RangeError);
      }
      if (opts.windowBits !== undefined) {
        if (typeof opts.windowBits !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.windowBits" property must be of type number. Received ${fmtZlibReceived(opts.windowBits)}`, TypeError);
        if (!Number.isFinite(opts.windowBits)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.windowBits" is out of range. It must be a finite number. Received ${opts.windowBits}`, RangeError);
        const allowZero = windowBitsMode === 'inflate';
        const minW = windowBitsMode === 'gzip' ? 9 : 8;
        if (allowZero ? (opts.windowBits !== 0 && (opts.windowBits < minW || opts.windowBits > 15)) : (opts.windowBits < minW || opts.windowBits > 15)) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.windowBits" is out of range. It must be >= ${minW} and <= 15. Received ${opts.windowBits}`, RangeError);
        }
      }
      if (opts.level !== undefined) {
        if (typeof opts.level !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.level" property must be of type number. Received ${fmtZlibReceived(opts.level)}`, TypeError);
        if (!Number.isNaN(opts.level)) {
          if (!Number.isFinite(opts.level)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.level" is out of range. It must be a finite number. Received ${opts.level}`, RangeError);
          if (opts.level < -1 || opts.level > 9) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.level" is out of range. It must be >= -1 and <= 9. Received ${opts.level}`, RangeError);
        }
      }
      if (opts.memLevel !== undefined) {
        if (typeof opts.memLevel !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.memLevel" property must be of type number. Received ${fmtZlibReceived(opts.memLevel)}`, TypeError);
        if (!Number.isFinite(opts.memLevel)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.memLevel" is out of range. It must be a finite number. Received ${opts.memLevel}`, RangeError);
        if (opts.memLevel < 1 || opts.memLevel > 9) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.memLevel" is out of range. It must be >= 1 and <= 9. Received ${opts.memLevel}`, RangeError);
      }
      if (opts.strategy !== undefined) {
        if (typeof opts.strategy !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.strategy" property must be of type number. Received ${fmtZlibReceived(opts.strategy)}`, TypeError);
        if (!Number.isNaN(opts.strategy)) {
          if (!Number.isFinite(opts.strategy)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.strategy" is out of range. It must be a finite number. Received ${opts.strategy}`, RangeError);
          if (opts.strategy < 0 || opts.strategy > 4) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.strategy" is out of range. It must be >= 0 and <= 4. Received ${opts.strategy}`, RangeError);
        }
      }
      if (opts.flush !== undefined) {
        if (typeof opts.flush !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.flush" property must be of type number. Received ${fmtZlibReceived(opts.flush)}`, TypeError);
        if (!Number.isFinite(opts.flush)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.flush" is out of range. It must be a finite number. Received ${opts.flush}`, RangeError);
        if (opts.flush < 0 || opts.flush > 5) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.flush" is out of range. It must be >= 0 and <= 5. Received ${opts.flush}`, RangeError);
      }
      if (opts.finishFlush !== undefined) {
        if (typeof opts.finishFlush !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.finishFlush" property must be of type number. Received ${fmtZlibReceived(opts.finishFlush)}`, TypeError);
        if (!Number.isFinite(opts.finishFlush)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.finishFlush" is out of range. It must be a finite number. Received ${opts.finishFlush}`, RangeError);
        if (opts.finishFlush < 0 || opts.finishFlush > 5) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.finishFlush" is out of range. It must be >= 0 and <= 5. Received ${opts.finishFlush}`, RangeError);
      }
      if (opts.dictionary !== undefined && !ArrayBuffer.isView(opts.dictionary) && !(opts.dictionary instanceof ArrayBuffer)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.dictionary" property must be an instance of Buffer, TypedArray, DataView, or ArrayBuffer. Received ${fmtZlibReceived(opts.dictionary)}`, TypeError);
      }
      if (opts.maxOutputLength !== undefined) {
        if (typeof opts.maxOutputLength !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.maxOutputLength" property must be of type number. Received ${fmtZlibReceived(opts.maxOutputLength)}`, TypeError);
        if (!Number.isFinite(opts.maxOutputLength) || opts.maxOutputLength < 1) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.maxOutputLength" is out of range. Received ${opts.maxOutputLength}`, RangeError);
      }
      return opts;
    }

    function toZlibInput(input) {
      if (Buffer.isBuffer(input)) return input;
      if (ArrayBuffer.isView(input)) return Buffer.from(input.buffer, input.byteOffset, input.byteLength);
      if (input instanceof ArrayBuffer) return Buffer.from(input);
      if (typeof input === 'string') return Buffer.from(input, 'utf8');
      throw nodeErr('ERR_INVALID_ARG_TYPE', `The "buffer" argument must be of type string, Buffer, TypedArray, DataView, or ArrayBuffer. Received ${fmtZlibReceived(input)}`, TypeError);
    }

    function applyMaxOutput(buf, opts, EngineCtor, inputLen) {
      const effMaxOut = (opts && typeof opts.maxOutputLength === 'number')
        ? opts.maxOutputLength
        : (typeof zlib._capturedMaxLength === 'number' ? zlib._capturedMaxLength : Infinity);
      if (buf && buf.byteLength > effMaxOut) {
        throw nodeErr('ERR_BUFFER_TOO_LARGE', `Cannot create a Buffer larger than ${effMaxOut} bytes`, RangeError);
      }
      if (opts && opts.info) {
        let engine;
        if (typeof EngineCtor === 'function') {
          try { engine = new EngineCtor(Object.assign({}, opts, { info: false })); } catch { engine = Object.create(EngineCtor.prototype); }
          engine.bytesWritten = inputLen || 0;
          engine.bytesRead = buf.byteLength;
        } else {
          engine = { bytesWritten: inputLen || 0, bytesRead: buf.byteLength };
        }
        return { buffer: buf, engine };
      }
      return buf;
    }

    function encodeDeflateRawStored(buf) {
      const len = buf.byteLength;
      if (len === 0) return Buffer.from([0x01, 0x00, 0x00, 0xff, 0xff]);
      const blockCount = Math.ceil(len / 65535);
      const out = Buffer.allocUnsafe(len + blockCount * 5);
      let srcOff = 0;
      let dstOff = 0;
      while (srcOff < len) {
        const chunkLen = Math.min(65535, len - srcOff);
        const isLast = srcOff + chunkLen >= len;
        out[dstOff++] = isLast ? 0x01 : 0x00;
        out[dstOff++] = chunkLen & 0xff;
        out[dstOff++] = (chunkLen >>> 8) & 0xff;
        const nlen = (~chunkLen) & 0xffff;
        out[dstOff++] = nlen & 0xff;
        out[dstOff++] = (nlen >>> 8) & 0xff;
        buf.copy(out, dstOff, srcOff, srcOff + chunkLen);
        dstOff += chunkLen;
        srcOff += chunkLen;
      }
      return out;
    }

    function adler32(buf) {
      let s1 = 1;
      let s2 = 0;
      for (let i = 0; i < buf.byteLength; i++) {
        s1 = (s1 + buf[i]) % 65521;
        s2 = (s2 + s1) % 65521;
      }
      return ((s2 << 16) | s1) >>> 0;
    }
    let crc32Table = null;
    const getZlibCrc32Table = () => {
      if (!crc32Table) {
        crc32Table = new Uint32Array(256);
        for (let ci = 0; ci < 256; ci++) {
          let c = ci;
          for (let cj = 0; cj < 8; cj++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
          crc32Table[ci] = c >>> 0;
        }
      }
      return crc32Table;
    };
    const updateCrc32 = (crc, buf) => {
      const tbl = getZlibCrc32Table();
      let c = (crc ^ 0xffffffff) >>> 0;
      for (let i = 0; i < buf.byteLength; i++) c = tbl[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
      return (c ^ 0xffffffff) >>> 0;
    };

    function encodeZlibStored(buf) {
      const raw = encodeDeflateRawStored(buf);
      const out = Buffer.allocUnsafe(2 + raw.byteLength + 4);
      out[0] = 0x78;
      out[1] = 0x01;
      raw.copy(out, 2);
      const chk = adler32(buf);
      out[2 + raw.byteLength] = (chk >>> 24) & 0xff;
      out[3 + raw.byteLength] = (chk >>> 16) & 0xff;
      out[4 + raw.byteLength] = (chk >>> 8) & 0xff;
      out[5 + raw.byteLength] = chk & 0xff;
      return out;
    }

    function encodeGzipStored(buf) {
      const raw = encodeDeflateRawStored(buf);
      const out = Buffer.allocUnsafe(10 + raw.byteLength + 8);
      out[0] = 0x1f;
      out[1] = 0x8b;
      out[2] = 0x08;
      out[3] = 0x00;
      out[4] = 0x00;
      out[5] = 0x00;
      out[6] = 0x00;
      out[7] = 0x00;
      out[8] = 0x00;
      out[9] = 0xff;
      raw.copy(out, 10);
      const crc = typeof zlib.crc32 === 'function' ? (zlib.crc32(buf) >>> 0) : 0;
      const tail = 10 + raw.byteLength;
      out[tail] = crc & 0xff;
      out[tail + 1] = (crc >>> 8) & 0xff;
      out[tail + 2] = (crc >>> 16) & 0xff;
      out[tail + 3] = (crc >>> 24) & 0xff;
      const isize = buf.byteLength >>> 0;
      out[tail + 4] = isize & 0xff;
      out[tail + 5] = (isize >>> 8) & 0xff;
      out[tail + 6] = (isize >>> 16) & 0xff;
      out[tail + 7] = (isize >>> 24) & 0xff;
      return out;
    }

    let Gzip, Gunzip, Deflate, Inflate, DeflateRaw, InflateRaw, Unzip, ZstdCompress, ZstdDecompress;

    function normalizeZlibNativeError(err, buf, mode) {
      if (!err || typeof err !== 'object') return err;
      if (err.code === 'Z_BUF_ERROR') {
        if (err.errno === undefined) err.errno = -5;
        if (!err.message || err.message.startsWith('Home ')) {
          err.message = 'unexpected end of file';
        }
        return err;
      }
      if (err.code === 'Z_DATA_ERROR') {
        if (err.errno === undefined) err.errno = -3;
        if (!err.message || err.message.startsWith('Home ')) {
          let msg = 'incorrect data check';
          if (buf && buf.byteLength >= 3) {
            if (mode === 'gunzip' || (mode === 'unzip' && buf[0] === 0x1f && buf[1] === 0x8b)) {
              // Check initial or trailing gzip member headers for invalid compression method
              let unknownMethod = false;
              for (let i = 0; i + 2 < buf.byteLength; i++) {
                if (buf[i] === 0x1f && buf[i + 1] === 0x8b && buf[i + 2] !== 8) {
                  unknownMethod = true;
                  break;
                }
              }
              if (unknownMethod) msg = 'unknown compression method';
              else if (buf[0] !== 0x1f || buf[1] !== 0x8b) msg = 'incorrect header check';
            } else if (mode === 'inflate' || mode === 'unzip') {
              if ((buf[0] & 0x0f) !== 8) msg = 'unknown compression method';
              else if ((((buf[0] << 8) | buf[1]) % 31) !== 0) msg = 'incorrect header check';
            } else if (mode === 'inflateRaw') {
              const btype = (buf[0] >> 1) & 3;
              if (btype === 0) msg = 'invalid stored block lengths';
              else if (btype === 3) msg = 'invalid block type';
            }
          } else if (buf && buf.byteLength >= 1 && mode === 'inflateRaw') {
            const btype = (buf[0] >> 1) & 3;
            if (btype === 0) msg = 'invalid stored block lengths';
            else if (btype === 3) msg = 'invalid block type';
          }
          err.message = msg;
        }
        return err;
      }
      return err;
    }

    function inflatePartialDeflate(buf, codecName) {
      let pos = 0;
      const len = buf.byteLength;
      if (codecName === 'gunzip' || (codecName === 'unzip' && len >= 2 && buf[0] === 0x1f && buf[1] === 0x8b)) {
        if (len < 10 || buf[0] !== 0x1f || buf[1] !== 0x8b || buf[2] !== 8) return Buffer.alloc(0);
        const flg = buf[3];
        pos = 10;
        if (flg & 4) { if (pos + 2 > len) return Buffer.alloc(0); pos += 2 + (buf[pos] | (buf[pos + 1] << 8)); }
        if (flg & 8) { while (pos < len && buf[pos] !== 0) pos++; pos++; }
        if (flg & 16) { while (pos < len && buf[pos] !== 0) pos++; pos++; }
        if (flg & 2) pos += 2;
      } else if (codecName === 'inflate' || codecName === 'unzip') {
        if (len < 2) return Buffer.alloc(0);
        const flg = buf[1];
        pos = 2 + ((flg & 0x20) ? 4 : 0);
      }
      if (pos >= len) return Buffer.alloc(0);
      let bitBuf = 0;
      let bitCnt = 0;
      let eof = false;
      const readBits = (n) => {
        while (bitCnt < n) {
          if (pos >= len) { eof = true; return 0; }
          bitBuf |= buf[pos++] << bitCnt;
          bitCnt += 8;
        }
        const v = bitBuf & ((1 << n) - 1);
        bitBuf >>>= n;
        bitCnt -= n;
        return v;
      };
      const buildHuff = (lengths) => {
        let maxLen = 0;
        for (let i = 0; i < lengths.length; i++) if (lengths[i] > maxLen) maxLen = lengths[i];
        if (maxLen === 0) return null;
        const count = new Int32Array(maxLen + 1);
        for (let i = 0; i < lengths.length; i++) if (lengths[i] > 0) count[lengths[i]]++;
        const nextCode = new Int32Array(maxLen + 1);
        let code = 0;
        for (let b = 1; b <= maxLen; b++) {
          code = (code + count[b - 1]) << 1;
          nextCode[b] = code;
        }
        const symByLen = Array.from({ length: maxLen + 1 }, () => new Map());
        for (let s = 0; s < lengths.length; s++) {
          const l = lengths[s];
          if (l > 0) symByLen[l].set(nextCode[l]++, s);
        }
        return { maxLen, symByLen };
      };
      const decodeSym = (h) => {
        let code = 0;
        for (let l = 1; l <= h.maxLen; l++) {
          const bit = readBits(1);
          if (eof) return -1;
          code = (code << 1) | bit;
          const m = h.symByLen[l];
          if (m.has(code)) return m.get(code);
        }
        eof = true;
        return -1;
      };
      const LEN_BASE = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258];
      const LEN_EXTRA = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0];
      const DIST_BASE = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577];
      const DIST_EXTRA = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13];
      const CL_ORDER = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15];
      const out = [];
      let isFinal = 0;
      while (!eof && !isFinal) {
        isFinal = readBits(1);
        const btype = readBits(2);
        if (eof) break;
        if (btype === 0) {
          bitBuf = 0; bitCnt = 0;
          if (pos + 4 > len) break;
          const blen = buf[pos] | (buf[pos + 1] << 8);
          pos += 4;
          const avail = Math.min(blen, len - pos);
          for (let i = 0; i < avail; i++) out.push(buf[pos++]);
          if (avail < blen) break;
        } else if (btype === 1 || btype === 2) {
          let litHuff, distHuff;
          if (btype === 1) {
            const ll = new Uint8Array(288);
            for (let i = 0; i <= 143; i++) ll[i] = 8;
            for (let i = 144; i <= 255; i++) ll[i] = 9;
            for (let i = 256; i <= 279; i++) ll[i] = 7;
            for (let i = 280; i <= 287; i++) ll[i] = 8;
            const dl = new Uint8Array(32).fill(5);
            litHuff = buildHuff(ll);
            distHuff = buildHuff(dl);
          } else {
            const hlit = readBits(5) + 257;
            const hdist = readBits(5) + 1;
            const hclen = readBits(4) + 4;
            if (eof) break;
            const clLens = new Uint8Array(19);
            for (let i = 0; i < hclen; i++) clLens[CL_ORDER[i]] = readBits(3);
            if (eof) break;
            const clHuff = buildHuff(clLens);
            if (!clHuff) break;
            const allLens = new Uint8Array(hlit + hdist);
            let idx = 0;
            while (idx < allLens.length && !eof) {
              const s = decodeSym(clHuff);
              if (s < 0) break;
              if (s < 16) { allLens[idx++] = s; }
              else if (s === 16) {
                const rep = readBits(2) + 3;
                if (eof) break;
                const prev = idx > 0 ? allLens[idx - 1] : 0;
                for (let r = 0; r < rep && idx < allLens.length; r++) allLens[idx++] = prev;
              } else if (s === 17) {
                const rep = readBits(3) + 3;
                if (eof) break;
                idx = Math.min(allLens.length, idx + rep);
              } else {
                const rep = readBits(7) + 11;
                if (eof) break;
                idx = Math.min(allLens.length, idx + rep);
              }
            }
            if (eof || idx < allLens.length) break;
            litHuff = buildHuff(allLens.subarray(0, hlit));
            distHuff = buildHuff(allLens.subarray(hlit));
          }
          if (!litHuff) break;
          while (!eof) {
            const sym = decodeSym(litHuff);
            if (sym < 0 || sym === 256) break;
            if (sym < 256) {
              out.push(sym);
            } else {
              const li = sym - 257;
              if (li >= LEN_BASE.length) { eof = true; break; }
              const extraL = LEN_EXTRA[li] ? readBits(LEN_EXTRA[li]) : 0;
              if (eof) break;
              const matchLen = LEN_BASE[li] + extraL;
              const di = distHuff ? decodeSym(distHuff) : -1;
              if (di < 0 || di >= DIST_BASE.length) { eof = true; break; }
              const extraD = DIST_EXTRA[di] ? readBits(DIST_EXTRA[di]) : 0;
              if (eof) break;
              const dist = DIST_BASE[di] + extraD;
              if (dist > out.length) { eof = true; break; }
              for (let k = 0; k < matchLen; k++) out.push(out[out.length - dist]);
            }
          }
        } else {
          break;
        }
      }
      return Buffer.from(out);
    }

    function wrapSync(origFn, storedFn, getEngineCtor, windowBitsMode, codecName) {
      return function(input, opts) {
        const o = validateZlibOpts(opts, windowBitsMode);
        const buf = toZlibInput(input);
        let res;
        try {
          res = (o.level === 0 && typeof storedFn === 'function') ? storedFn(buf) : origFn(buf);
        } catch (err) {
          const norm = normalizeZlibNativeError(err, buf, codecName);
          if (o.finishFlush !== undefined && o.finishFlush !== 4 && norm && norm.code === 'Z_BUF_ERROR' &&
              (codecName === 'gunzip' || codecName === 'inflate' || codecName === 'inflateRaw')) {
            res = inflatePartialDeflate(buf, codecName);
            return applyMaxOutput(res, o, getEngineCtor ? getEngineCtor() : null, buf.byteLength);
          }
          throw norm;
        }
        return applyMaxOutput(res, o, getEngineCtor ? getEngineCtor() : null, buf.byteLength);
      };
    }

    zlib.gzipSync = wrapSync(origGzipSync, encodeGzipStored, () => Gzip, 'gzip', 'gzip');
    zlib.gunzipSync = wrapSync(origGunzipSync, null, () => Gunzip, 'inflate', 'gunzip');
    zlib.deflateSync = wrapSync(origDeflateSync, encodeZlibStored, () => Deflate, 'deflate', 'deflate');
    zlib.inflateSync = wrapSync(origInflateSync, null, () => Inflate, 'inflate', 'inflate');
    zlib.deflateRawSync = wrapSync(origDeflateRawSync, encodeDeflateRawStored, () => DeflateRaw, 'deflate', 'deflateRaw');
    zlib.inflateRawSync = wrapSync(origInflateRawSync, null, () => InflateRaw, 'deflate', 'inflateRaw');
    zlib.unzipSync = function unzipSync(input, opts) {
      const o = validateZlibOpts(opts, 'inflate');
      const buf = toZlibInput(input);
      const isGzip = buf.byteLength >= 2 && buf[0] === 0x1f && buf[1] === 0x8b;
      let res;
      try {
        res = isGzip ? origGunzipSync(buf) : origInflateSync(buf);
      } catch (err) {
        const norm = normalizeZlibNativeError(err, buf, 'unzip');
        if (o.finishFlush !== undefined && o.finishFlush !== 4 && norm && norm.code === 'Z_BUF_ERROR') {
          res = inflatePartialDeflate(buf, 'unzip');
          return applyMaxOutput(res, o, Unzip, buf.byteLength);
        }
        throw norm;
      }
      return applyMaxOutput(res, o, Unzip, buf.byteLength);
    };
    function encodeZstdRawFrame(buf) {
      const len = buf.byteLength;
      if (len === 0) {
        return Buffer.from([0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x00, 0x01, 0x00, 0x00]);
      }
      const parts = [];
      if (len <= 255) {
        parts.push(Buffer.from([0x28, 0xb5, 0x2f, 0xfd, 0x20, len]));
      } else if (len <= 65791) {
        const v = len - 256;
        parts.push(Buffer.from([0x28, 0xb5, 0x2f, 0xfd, 0x60, v & 0xff, (v >>> 8) & 0xff]));
      } else {
        parts.push(Buffer.from([0x28, 0xb5, 0x2f, 0xfd, 0xa0, len & 0xff, (len >>> 8) & 0xff, (len >>> 16) & 0xff, (len >>> 24) & 0xff]));
      }
      let off = 0;
      const MAX_BLOCK = 131072;
      while (off < len) {
        const chunkLen = Math.min(MAX_BLOCK, len - off);
        const isLast = (off + chunkLen) >= len ? 1 : 0;
        const hdr = (chunkLen << 3) | isLast; // Block_Type = 0 (Raw_Block)
        parts.push(Buffer.from([hdr & 0xff, (hdr >>> 8) & 0xff, (hdr >>> 16) & 0xff]));
        parts.push(buf.subarray(off, off + chunkLen));
        off += chunkLen;
      }
      return nativeBufferConcat(parts);
    }

    function decodeZstdRawFrame(buf) {
      if (buf.byteLength < 6 || buf[0] !== 0x28 || buf[1] !== 0xb5 || buf[2] !== 0x2f || buf[3] !== 0xfd) {
        const err = new Error('Unknown frame descriptor');
        err.code = 'ZSTD_error_prefix_unknown';
        err.errno = -10;
        throw err;
      }
      let pos = 4;
      const fhd = buf[pos++];
      const fcsFlag = (fhd >>> 6) & 3;
      const singleSeg = (fhd >>> 5) & 1;
      const contentChecksum = (fhd >>> 2) & 1;
      const dictIdFlag = fhd & 3;
      if (!singleSeg) pos += 1; // Window_Descriptor
      const dictSizes = [0, 1, 2, 4];
      pos += dictSizes[dictIdFlag];
      const fcsSizes = singleSeg ? [1, 2, 4, 8] : [0, 2, 4, 8];
      pos += fcsSizes[fcsFlag];
      if (pos > buf.byteLength) {
        const err = new Error('Src size is incorrect');
        err.code = 'ZSTD_error_srcSize_wrong';
        err.errno = -72;
        throw err;
      }
      const chunks = [];
      let lastBlock = 0;
      while (!lastBlock) {
        if (pos + 3 > buf.byteLength) {
          const err = new Error('Src size is incorrect');
          err.code = 'ZSTD_error_srcSize_wrong';
          err.errno = -72;
          throw err;
        }
        const hdr = buf[pos] | (buf[pos + 1] << 8) | (buf[pos + 2] << 16);
        pos += 3;
        lastBlock = hdr & 1;
        const blockType = (hdr >>> 1) & 3;
        const blockSize = hdr >>> 3;
        if (blockType === 0) {
          if (pos + blockSize > buf.byteLength) {
            const err = new Error('Data corruption detected');
            err.code = 'ZSTD_error_corruption_detected';
            err.errno = -20;
            throw err;
          }
          if (blockSize > 0) chunks.push(buf.subarray(pos, pos + blockSize));
          pos += blockSize;
        } else if (blockType === 1) {
          if (pos + 1 > buf.byteLength) {
            const err = new Error('Data corruption detected');
            err.code = 'ZSTD_error_corruption_detected';
            err.errno = -20;
            throw err;
          }
          const byteVal = buf[pos++];
          chunks.push(Buffer.alloc(blockSize, byteVal));
        } else {
          const err = new Error('Data corruption detected');
          err.code = 'ZSTD_error_corruption_detected';
          err.errno = -20;
          throw err;
        }
      }
      if (contentChecksum) pos += 4;
      return chunks.length > 0 ? nativeBufferConcat(chunks) : Buffer.alloc(0);
    }

    const ZSTD_CONSTANTS = {
      ZSTD_e_continue: 0, ZSTD_e_flush: 1, ZSTD_e_end: 2,
      ZSTD_c_compressionLevel: 100, ZSTD_c_windowLog: 101, ZSTD_c_hashLog: 102,
      ZSTD_c_chainLog: 103, ZSTD_c_searchLog: 104, ZSTD_c_minMatch: 105,
      ZSTD_c_targetLength: 106, ZSTD_c_strategy: 107,
      ZSTD_c_enableLongDistanceMatching: 160, ZSTD_c_ldmHashLog: 161,
      ZSTD_c_ldmMinMatch: 162, ZSTD_c_ldmBucketSizeLog: 163, ZSTD_c_ldmHashRateLog: 164,
      ZSTD_c_contentSizeFlag: 200, ZSTD_c_checksumFlag: 201, ZSTD_c_dictIDFlag: 202,
      ZSTD_c_nbWorkers: 400, ZSTD_c_jobSize: 401, ZSTD_c_overlapLog: 402,
      ZSTD_d_windowLogMax: 100,
    };
    const VALID_ZSTD_C_PARAMS = new Set([100, 101, 102, 103, 104, 105, 106, 107, 160, 161, 162, 163, 164, 200, 201, 202, 400, 401, 402]);
    const VALID_ZSTD_D_PARAMS = new Set([100]);
    function validateZstdOpts(opts, isDecompress) {
      const o = validateZlibOpts(opts, undefined, true);
      if (o.pledgedSrcSize !== undefined) {
        if (typeof o.pledgedSrcSize !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.pledgedSrcSize" property must be of type number. Received ${fmtZlibReceived(o.pledgedSrcSize)}`, TypeError);
        }
        if (!Number.isInteger(o.pledgedSrcSize) || o.pledgedSrcSize < 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.pledgedSrcSize" is out of range. Received ${o.pledgedSrcSize}`, RangeError);
        }
      }
      if (o.flush !== undefined && (typeof o.flush !== 'number' || !Number.isInteger(o.flush) || o.flush < 0 || o.flush > 2)) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.flush" is out of range. It must be >= 0 and <= 2. Received ${o.flush}`, RangeError);
      }
      if (o.finishFlush !== undefined && (typeof o.finishFlush !== 'number' || !Number.isInteger(o.finishFlush) || o.finishFlush < 0 || o.finishFlush > 2)) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.finishFlush" is out of range. It must be >= 0 and <= 2. Received ${o.finishFlush}`, RangeError);
      }
      if (o.params !== undefined) {
        if (o.params === null || typeof o.params !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.params" property must be of type object.', TypeError);
        }
        const validSet = isDecompress ? VALID_ZSTD_D_PARAMS : VALID_ZSTD_C_PARAMS;
        const paramKeys = Object.keys(o.params);
        for (const k of paramKeys) {
          const numKey = Number(k);
          if (!Number.isInteger(numKey) || String(numKey) !== k) {
            throw nodeErr('ERR_ZSTD_INVALID_PARAM', `${k} is not a valid zstd parameter`, RangeError);
          }
        }
        for (const k of paramKeys) {
          const numKey = Number(k);
          if (!validSet.has(numKey)) {
            throw nodeErr('ERR_ZSTD_INVALID_PARAM', `${k} is not a valid zstd parameter`, RangeError);
          }
          const v = o.params[k];
          if (!isDecompress && numKey === 107 && (typeof v !== 'number' || !Number.isInteger(v) || v < 0 || v > 9)) {
            throw nodeErr('ERR_ZLIB_INITIALIZATION_FAILED', 'Setting parameter failed', Error);
          }
          if (isDecompress && numKey === 100 && (typeof v !== 'number' || !Number.isInteger(v) || (v !== 0 && (v < 10 || v > 31)))) {
            throw nodeErr('ERR_ZLIB_INITIALIZATION_FAILED', 'Setting parameter failed', Error);
          }
        }
      }
      return o;
    }

    if (typeof zlib.zstdCompressSync === 'function') {
      const origZstdC = zlib.zstdCompressSync;
      zlib.zstdCompressSync = function zstdCompressSync(input, opts) {
        const o = validateZstdOpts(opts, false);
        const buf = toZlibInput(input);
        if (o.pledgedSrcSize !== undefined && buf.byteLength !== o.pledgedSrcSize) {
          const err = new Error('Src size is incorrect');
          err.code = 'ZSTD_error_srcSize_wrong';
          err.errno = -72;
          throw err;
        }
        const innerOpts = o && o.info ? Object.assign({}, o, { info: false }) : o;
        const res = origZstdC(buf, innerOpts);
        return applyMaxOutput(res, o, ZstdCompress, buf.byteLength);
      };
    } else {
      zlib.zstdCompressSync = function zstdCompressSync(input, opts) {
        const o = validateZstdOpts(opts, false);
        const buf = toZlibInput(input);
        if (o.pledgedSrcSize !== undefined && buf.byteLength !== o.pledgedSrcSize) {
          const err = new Error('Src size is incorrect');
          err.code = 'ZSTD_error_srcSize_wrong';
          err.errno = -72;
          throw err;
        }
        const res = encodeZstdRawFrame(buf);
        return applyMaxOutput(res, o, ZstdCompress, buf.byteLength);
      };
    }
    if (typeof zlib.zstdDecompressSync === 'function') {
      const origZstdD = zlib.zstdDecompressSync;
      zlib.zstdDecompressSync = function zstdDecompressSync(input, opts) {
        const o = validateZstdOpts(opts, true);
        const buf = toZlibInput(input);
        const innerOpts = o && o.info ? Object.assign({}, o, { info: false }) : o;
        const res = origZstdD(buf, innerOpts);
        return applyMaxOutput(res, o, ZstdDecompress, buf.byteLength);
      };
    } else {
      zlib.zstdDecompressSync = function zstdDecompressSync(input, opts) {
        const o = validateZstdOpts(opts, true);
        const buf = toZlibInput(input);
        const res = decodeZstdRawFrame(buf);
        return applyMaxOutput(res, o, ZstdDecompress, buf.byteLength);
      };
    }

    function wrapAsync(syncFn, optValidator) {
      return function(input, optsOrCb, maybeCb) {
        const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
        const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        if (typeof optValidator === 'function') optValidator(opts);
        queueMicrotask(() => {
          let res;
          try { res = syncFn(input, opts); } catch (err) { cb(err); return; }
          cb(null, res);
        });
      };
    }
    zlib.gzip = wrapAsync(zlib.gzipSync, (o) => validateZlibOpts(o, 'gzip'));
    zlib.gunzip = wrapAsync(zlib.gunzipSync, (o) => validateZlibOpts(o, 'inflate'));
    zlib.deflate = wrapAsync(zlib.deflateSync, (o) => validateZlibOpts(o, 'deflate'));
    zlib.inflate = wrapAsync(zlib.inflateSync, (o) => validateZlibOpts(o, 'inflate'));
    zlib.deflateRaw = wrapAsync(zlib.deflateRawSync, (o) => validateZlibOpts(o, 'deflate'));
    zlib.inflateRaw = wrapAsync(zlib.inflateRawSync, (o) => validateZlibOpts(o, 'inflate'));
    zlib.unzip = wrapAsync(zlib.unzipSync, (o) => validateZlibOpts(o, 'inflate'));
    if (typeof zlib.zstdCompressSync === 'function') zlib.zstdCompress = wrapAsync(zlib.zstdCompressSync, (o) => validateZstdOpts(o, false));
    if (typeof zlib.zstdDecompressSync === 'function') zlib.zstdDecompress = wrapAsync(zlib.zstdDecompressSync, (o) => validateZstdOpts(o, true));

    function makeZlibDataErr(msg, errno) {
      const e = new Error(msg || 'incorrect header check');
      e.code = 'Z_DATA_ERROR';
      e.errno = errno !== undefined ? errno : -3;
      return e;
    }

    function ZlibBase(syncFn, opts, windowBitsMode, modeName) {
      if (!(this instanceof ZlibBase)) return new ZlibBase(syncFn, opts, windowBitsMode, modeName);
      const o = validateZlibOpts(opts, windowBitsMode, true);
      Transform.call(this, o.highWaterMark !== undefined ? { highWaterMark: o.highWaterMark } : undefined);
      this._zlibSyncFn = syncFn;
      this._zlibOpts = o;
      this._zlibMode = modeName || '';
      this._zlibHeaderChecked = false;
      this._zlibDone = false;
      this._zlibHeaderEmitted = false;
      this._zlibAdlerS1 = 1;
      this._zlibAdlerS2 = 0;
      this._zlibChunks = [];
      this._procGzipHdrSent = false;
      this._procDeflateHdrSent = false;
      this._procSyncFlushed = false;
      this._procEmittedLen = 0;
      this._procNativeDoneAt = -1;
      this._writeState = new Uint32Array(2);
      const selfZ = this;
      let handleWriteInProgress = false;
      let handlePendingClose = false;
      let handleClosed = false;
      this._handle = {
        onerror: null,
        close() {
          if (handleWriteInProgress) {
            handlePendingClose = true;
            return;
          }
          handleClosed = true;
        },
        writeSync(flush, inBuf, inOff, inLen, outBuf, outOff, outLen) {
          if (inBuf !== null && inBuf !== undefined) {
            const inByteLen = inBuf.byteLength >>> 0;
            if (inOff < 0 || inLen < 0 || inOff + inLen > inByteLen) {
              throw new RangeError('Input offset/length exceeds input buffer length');
            }
          }
          if (!outBuf || outOff < 0 || outLen < 0 || outOff + outLen > (outBuf.byteLength >>> 0)) {
            throw new RangeError('Output offset/length exceeds output buffer length');
          }
          let availOut = outLen;
          const availIn = 0;
          if (inBuf !== null && inBuf !== undefined && inLen > 0) {
            const slice = Buffer.from(inBuf.buffer, (inBuf.byteOffset || 0) + inOff, inLen);
            let out;
            try {
              out = selfZ._zlibSyncFn(slice, Object.assign({}, selfZ._zlibOpts, { info: false }));
            } catch (e) {
              if (typeof this.onerror === 'function') {
                this.onerror(e && e.message ? e.message : String(e), (e && e.errno) || -3, e && e.code);
                return;
              }
              throw e;
            }
            const copyLen = Math.min(out.byteLength, outLen);
            out.copy(Buffer.from(outBuf.buffer, outBuf.byteOffset || 0, outBuf.byteLength), outOff, 0, copyLen);
            availOut = outLen - copyLen;
          }
          const ws = selfZ._writeState;
          if (ws && ws.buffer && !ws.buffer.detached && ws.length >= 2) {
            try {
              ws[0] = availOut;
              ws[1] = availIn;
            } catch {}
          }
        },
        write(flush, inBuf, inOff, inLen, outBuf, outOff, outLen) {
          if (handleClosed) return;
          handleWriteInProgress = true;
          const h = this;
          setImmediate(() => {
            if (handleClosed) {
              handleWriteInProgress = false;
              return;
            }
            let err = null;
            try {
              h.writeSync(flush, inBuf, inOff, inLen, outBuf, outOff, outLen);
            } catch (e) {
              err = e;
            }
            handleWriteInProgress = false;
            if (err && typeof h.onerror === 'function') {
              h.onerror(err.message || String(err), err.errno || -3, err.code);
            }
            if (handlePendingClose && !handleWriteInProgress) {
              handlePendingClose = false;
              handleClosed = true;
            }
          });
        },
      };
      this._closed = false;
      this._level = (o.level !== undefined && !Number.isNaN(o.level)) ? o.level : -1;
      this._strategy = (o.strategy !== undefined && !Number.isNaN(o.strategy)) ? o.strategy : 0;
      this.bytesWritten = 0;
      this.bytesRead = 0;
    }
    Object.setPrototypeOf(ZlibBase.prototype, Transform.prototype);
    Object.setPrototypeOf(ZlibBase, Transform);
    ZlibBase.prototype.write = function write(chunk, encoding, cb) {
      if (typeof chunk !== 'string' && !ArrayBuffer.isView(chunk) && !(chunk instanceof ArrayBuffer)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "chunk" argument must be of type string or an instance of Buffer or Uint8Array. Received ${fmtZlibReceived(chunk)}`, TypeError);
      }
      return Transform.prototype.write.call(this, chunk, encoding, cb);
    };
    ZlibBase.prototype._destroy = function _destroy(err, cb) {
      this._closed = true;
      this._handle = null;
      this._zlibChunks = [];
      this._procGzipHdrSent = false;
      this._procDeflateHdrSent = false;
      this._procSyncFlushed = false;
      this._procEmittedLen = 0;
      this._procNativeDoneAt = -1;
      cb(err);
    };
    ZlibBase.prototype._transform = function _transform(chunk, _enc, cb) {
      if (this.destroyed) { cb(); return; }
      if (this._zlibDone) { cb(); return; }
      const failTransform = (err) => { this._closed = true; cb(err); };
      if (chunk && typeof chunk === 'object' && chunk._zlibFlushKind !== undefined) {
        try {
          if (this._zlibMode === 'Gzip') {
            const parts = [];
            if (!this._zlibHeaderEmitted) {
              this._zlibHeaderEmitted = true;
              this._zlibCrc32 = 0;
              this._zlibIsize = 0;
              parts.push(Buffer.from([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03]));
            }
            const pending = this._zlibChunks.length === 0 ? Buffer.alloc(0) : Buffer.concat(this._zlibChunks);
            this._zlibChunks = [];
            if (pending.byteLength > 0) {
              this._zlibCrc32 = updateCrc32(this._zlibCrc32 || 0, pending);
              this._zlibIsize = ((this._zlibIsize || 0) + pending.byteLength) >>> 0;
              let srcOff = 0;
              while (srcOff < pending.byteLength) {
                const chunkLen = Math.min(65535, pending.byteLength - srcOff);
                const nlen = (~chunkLen) & 0xffff;
                parts.push(Buffer.from([0x00, chunkLen & 0xff, (chunkLen >>> 8) & 0xff, nlen & 0xff, (nlen >>> 8) & 0xff]));
                parts.push(pending.subarray(srcOff, srcOff + chunkLen));
                srcOff += chunkLen;
              }
            }
            parts.push(Buffer.from([0x00, 0x00, 0x00, 0xff, 0xff]));
            const flushed = Buffer.concat(parts);
            this.bytesRead += flushed.byteLength;
            this.push(flushed);
          }
          if (globalThis.process && typeof globalThis.process.nextTick === 'function') {
            globalThis.process.nextTick(cb);
          } else {
            queueMicrotask(cb);
          }
        } catch (err) {
          failTransform(err);
        }
        return;
      }
      try {
        const b = toZlibInput(chunk);
        this.bytesWritten += b.byteLength;
        this._zlibChunks.push(b);
        const m = this._zlibMode;
        if (!this._zlibHeaderChecked) {
          const all = this._zlibChunks.length === 1 ? this._zlibChunks[0] : Buffer.concat(this._zlibChunks);
          if (m === 'Gunzip' && all.byteLength >= 2) {
            this._zlibHeaderChecked = true;
            if (all[0] !== 0x1f || all[1] !== 0x8b) { failTransform(makeZlibDataErr('incorrect header check', -3)); return; }
          } else if (m === 'Inflate' && all.byteLength >= 2) {
            if ((all[0] & 0x0f) !== 8 || (all[0] >> 4) > 7 || ((all[0] * 256 + all[1]) % 31) !== 0) {
              this._zlibHeaderChecked = true;
              failTransform(makeZlibDataErr('incorrect header check', -3)); return;
            }
            if ((all[1] & 0x20) !== 0) {
              if (all.byteLength >= 6) {
                this._zlibHeaderChecked = true;
                if (!this._zlibOpts || !this._zlibOpts.dictionary) {
                  failTransform(makeZlibDataErr('Missing dictionary', 2)); return;
                }
                const dictBuf = toZlibInput(this._zlibOpts.dictionary);
                const wantAdler = all.readUInt32BE(2);
                if (adler32(dictBuf) !== wantAdler) {
                  failTransform(makeZlibDataErr('Bad dictionary', -3)); return;
                }
              }
            } else {
              this._zlibHeaderChecked = true;
            }
          } else if (m === 'Unzip' && all.byteLength >= 2) {
            this._zlibHeaderChecked = true;
            const isGz = all[0] === 0x1f && all[1] === 0x8b;
            const isZl = (all[0] & 0x0f) === 8 && (all[0] >> 4) <= 7 && ((all[0] * 256 + all[1]) % 31) === 0;
            if (!isGz && !isZl) { failTransform(makeZlibDataErr('incorrect header check', -3)); return; }
          } else if (m === 'ZstdDecompress' && all.byteLength >= 4) {
            this._zlibHeaderChecked = true;
            const isZstd = all[0] === 0x28 && all[1] === 0xb5 && all[2] === 0x2f && all[3] === 0xfd;
            const isSkip = (all[0] & 0xf0) === 0x50 && all[1] === 0x2a && all[2] === 0x4d && all[3] === 0x18;
            if (!isZstd && !isSkip) { failTransform(makeZlibDataErr('Unknown frame descriptor', -3)); return; }
          } else if (m === 'InflateRaw' && all.byteLength >= 1) {
            const btype = (all[0] >> 1) & 3;
            if (btype === 3) {
              this._zlibHeaderChecked = true;
              failTransform(makeZlibDataErr('invalid block type', -3)); return;
            }
            if (btype === 0 && all.byteLength >= 5) {
              const blen = all[1] | (all[2] << 8);
              const nlen = all[3] | (all[4] << 8);
              if (((blen ^ nlen) & 0xffff) !== 0xffff) {
                this._zlibHeaderChecked = true;
                failTransform(makeZlibDataErr('invalid stored block lengths', -3)); return;
              }
            }
            if (all.byteLength >= 16) {
              this._zlibHeaderChecked = true;
              try {
                this._zlibSyncFn(all, Object.assign({}, this._zlibOpts, { info: false }));
              } catch (e) {
                const em = String((e && e.message) || '');
                if (!/eof|truncat|unexpected end|buf_error/i.test(em)) {
                  failTransform(e); return;
                }
              }
            }
          }
        }
        if (m === 'Gunzip' && this._zlibHeaderChecked && this.bytesWritten <= 262144) {
          // Track trailing 4 bytes in O(1) so 1-byte streaming writes only run
          // partial inflate at actual Z_SYNC_FLUSH / Z_FULL_FLUSH (00 00 ff ff) markers.
          let hasSyncFlush = false;
          if (!this._gzTail) this._gzTail = [0, 0, 0, 0];
          const t = this._gzTail;
          const bLen = b.byteLength;
          if (bLen >= 4) {
            for (let si = 0; si <= bLen - 4; si++) {
              if (b[si] === 0 && b[si + 1] === 0 && b[si + 2] === 0xff && b[si + 3] === 0xff) {
                hasSyncFlush = true;
                break;
              }
            }
            if (!hasSyncFlush) {
              // Also check boundary spanning previous tail + first 3 bytes of b
              const span = [t[1], t[2], t[3], b[0], b[1], b[2]];
              for (let si = 0; si <= 2; si++) {
                if (span[si] === 0 && span[si + 1] === 0 && span[si + 2] === 0xff && span[si + 3] === 0xff) {
                  hasSyncFlush = true;
                  break;
                }
              }
            }
            t[0] = b[bLen - 4]; t[1] = b[bLen - 3]; t[2] = b[bLen - 2]; t[3] = b[bLen - 1];
          } else {
            for (let bi = 0; bi < bLen; bi++) {
              t[0] = t[1]; t[1] = t[2]; t[2] = t[3]; t[3] = b[bi];
              if (t[0] === 0 && t[1] === 0 && t[2] === 0xff && t[3] === 0xff) hasSyncFlush = true;
            }
          }
          if (hasSyncFlush && this.bytesWritten >= 15) {
            const all = this._zlibChunks.length === 1 ? this._zlibChunks[0] : Buffer.concat(this._zlibChunks);
            // Collapse chunks so subsequent flushes do not re-concat hundreds of tiny buffers
            this._zlibChunks = [all];
            if (all.byteLength >= 15 && all[0] === 0x1f && all[1] === 0x8b && all[2] === 8) {
              let pos = this._gunzipHeaderEnd;
              if (pos === undefined) {
                const flg = all[3];
                pos = 10;
                if ((flg & 4) && pos + 2 <= all.byteLength) pos += 2 + (all[pos] | (all[pos + 1] << 8));
                if (flg & 8) { while (pos < all.byteLength && all[pos] !== 0) pos++; pos++; }
                if (flg & 16) { while (pos < all.byteLength && all[pos] !== 0) pos++; pos++; }
                if (flg & 2) pos += 2;
                if (pos <= all.byteLength) this._gunzipHeaderEnd = pos;
              }
              if (pos !== undefined && pos < all.byteLength) {
                // Fast O(1) incremental decode for byte-aligned stored blocks (emitted by Gzip.flush)
                let delta = null;
                if (this._gunzipStoredPos !== -1) {
                  let cur = this._gunzipStoredPos === undefined ? pos : this._gunzipStoredPos;
                  const outParts = [];
                  let isStoredOnly = true;
                  while (cur < all.byteLength) {
                    const hdr = all[cur];
                    const btype = (hdr >> 1) & 3;
                    if (btype !== 0) { isStoredOnly = false; break; }
                    if (cur + 5 > all.byteLength) break;
                    const blen = all[cur + 1] | (all[cur + 2] << 8);
                    const nlen = all[cur + 3] | (all[cur + 4] << 8);
                    if (((blen ^ nlen) & 0xffff) !== 0xffff) { isStoredOnly = false; break; }
                    if (cur + 5 + blen > all.byteLength) break;
                    if (blen > 0) outParts.push(all.subarray(cur + 5, cur + 5 + blen));
                    cur += 5 + blen;
                    if (hdr & 1) break;
                  }
                  if (isStoredOnly) {
                    this._gunzipStoredPos = cur;
                    if (outParts.length > 0) {
                      delta = outParts.length === 1 ? outParts[0] : Buffer.concat(outParts);
                      this._gunzipEmittedLen = (this._gunzipEmittedLen || 0) + delta.byteLength;
                    }
                  } else {
                    this._gunzipStoredPos = -1;
                  }
                }
                if (this._gunzipStoredPos === -1) {
                  const partial = inflatePartialDeflate(all.subarray(pos));
                  const prevEmitted = this._gunzipEmittedLen || 0;
                  if (partial && partial.byteLength > prevEmitted) {
                    delta = partial.subarray(prevEmitted);
                    this._gunzipEmittedLen = partial.byteLength;
                  }
                }
                if (delta && delta.byteLength > 0) {
                  this.bytesRead += delta.byteLength;
                  const pushCs = (this._zlibOpts && typeof this._zlibOpts.chunkSize === 'number' && this._zlibOpts.chunkSize > 0) ? this._zlibOpts.chunkSize : 16384;
                  if (delta.byteLength <= pushCs) {
                    this.push(delta);
                  } else {
                    for (let off = 0; off < delta.byteLength; off += pushCs) {
                      if (this.destroyed || this._closed) break;
                      this.push(delta.subarray(off, Math.min(delta.byteLength, off + pushCs)));
                    }
                  }
                }
              }
            }
          }
        }
        if (m === 'ZstdDecompress' && this._zlibHeaderChecked && this.bytesWritten <= 262144) {
          const all = this._zlibChunks.length === 1 ? this._zlibChunks[0] : Buffer.concat(this._zlibChunks);
          let frameEnd = -1;
          if (all.byteLength >= 8 && all[0] === 0x28 && all[1] === 0xb5 && all[2] === 0x2f && all[3] === 0xfd) {
            const fhd = all[4];
            const fcsFlag = (fhd >> 6) & 3;
            const singleSeg = (fhd >> 5) & 1;
            const hasChecksum = (fhd >> 2) & 1;
            const dictIdFlag = fhd & 3;
            const dictIdBytes = dictIdFlag === 0 ? 0 : (dictIdFlag === 1 ? 1 : (dictIdFlag === 2 ? 2 : 4));
            const fcsBytes = fcsFlag === 0 ? (singleSeg ? 1 : 0) : (fcsFlag === 1 ? 2 : (fcsFlag === 2 ? 4 : 8));
            let pos = 5 + (singleSeg ? 0 : 1) + dictIdBytes + fcsBytes;
            let validFrame = pos <= all.byteLength;
            while (validFrame && pos + 3 <= all.byteLength) {
              const hdr = all[pos] | (all[pos + 1] << 8) | (all[pos + 2] << 16);
              pos += 3;
              const lastBlock = hdr & 1;
              const blockType = (hdr >> 1) & 3;
              const blockSize = hdr >>> 3;
              if (blockType === 3) { validFrame = false; break; }
              const step = blockType === 1 ? 1 : blockSize;
              if (pos + step > all.byteLength) { validFrame = false; break; }
              pos += step;
              if (lastBlock) {
                const endPos = pos + (hasChecksum ? 4 : 0);
                if (endPos <= all.byteLength) frameEnd = endPos;
                break;
              }
            }
          }
          if (frameEnd > 0) {
            const noInfoOpts = Object.assign({}, this._zlibOpts, { info: false });
            let decOut = null;
            try {
              decOut = this._zlibSyncFn(all.subarray(0, frameEnd), noInfoOpts);
            } catch {}
            if (decOut !== null) {
              const effMaxOut = typeof this._zlibOpts.maxOutputLength === 'number'
                ? this._zlibOpts.maxOutputLength
                : (typeof zlib._capturedMaxLength === 'number' ? zlib._capturedMaxLength : Infinity);
              if (decOut.byteLength > effMaxOut) {
                failTransform(nodeErr('ERR_BUFFER_TOO_LARGE', `Cannot create a Buffer larger than ${effMaxOut} bytes`, RangeError));
                return;
              }
              this._zlibDone = true;
              this._zlibChunks = [];
              this.bytesWritten = frameEnd;
              this.bytesRead += decOut.byteLength;
              if (decOut.byteLength > 0) this.push(decOut);
              this.push(null);
            }
          }
        }
        if ((m === 'Inflate' || m === 'InflateRaw') && !this._zlibOpts.dictionary && this.bytesWritten <= 262144) {
          const all = this._zlibChunks.length === 1 ? this._zlibChunks[0] : Buffer.concat(this._zlibChunks);
          const minLen = m === 'Inflate' ? 6 : 2;
          if (all.byteLength >= minLen) {
            const noInfoOpts = Object.assign({}, this._zlibOpts, { info: false });
            let decOut = null;
            try {
              decOut = this._zlibSyncFn(all, noInfoOpts);
            } catch {}
            if (decOut !== null) {
              let lo = minLen;
              let hi = all.byteLength;
              while (lo < hi) {
                const mid = (lo + hi) >> 1;
                let ok = false;
                try {
                  const subOut = this._zlibSyncFn(all.subarray(0, mid), noInfoOpts);
                  if (subOut && subOut.byteLength === decOut.byteLength) ok = true;
                } catch {}
                if (ok) hi = mid;
                else lo = mid + 1;
              }
              const effMaxOut = typeof this._zlibOpts.maxOutputLength === 'number'
                ? this._zlibOpts.maxOutputLength
                : (typeof zlib._capturedMaxLength === 'number' ? zlib._capturedMaxLength : Infinity);
              if (decOut.byteLength > effMaxOut) {
                failTransform(nodeErr('ERR_BUFFER_TOO_LARGE', `Cannot create a Buffer larger than ${effMaxOut} bytes`, RangeError));
                return;
              }
              this._zlibDone = true;
              this._zlibChunks = [];
              this.bytesWritten = lo;
              this.bytesRead += decOut.byteLength;
              if (decOut.byteLength > 0) this.push(decOut);
              this.push(null);
            }
          }
        }
        if (b.byteLength >= 512 * 1024 && (m === 'Deflate' || m === 'Gzip' || m === 'DeflateRaw' || m === 'ZstdCompress')) {
          setImmediate(cb);
          return;
        }
        cb();
      } catch (err) {
        failTransform(err);
      }
    };
    ZlibBase.prototype._flush = function _flush(cb) {
      if (this.destroyed || this._zlibDone) { cb(); return; }
      try {
        const all = this._zlibChunks.length === 0 ? Buffer.alloc(0) : Buffer.concat(this._zlibChunks);
        this._zlibChunks = [];
        if (all.byteLength === 0 && (this._zlibMode === 'Gunzip' || this._zlibMode === 'Inflate' || this._zlibMode === 'InflateRaw' || this._zlibMode === 'Unzip')) {
          cb();
          return;
        }
        if (this._zlibMode === 'Gzip' && all.byteLength > 1024 * 1024) {
          const chunkSize = 1024 * 1024;
          const effMaxOut = typeof this._zlibOpts.maxOutputLength === 'number'
            ? this._zlibOpts.maxOutputLength
            : (typeof zlib._capturedMaxLength === 'number' ? zlib._capturedMaxLength : Infinity);
          for (let off = 0; off < all.byteLength; off += chunkSize) {
            if (this.destroyed || this._closed) { cb(); return; }
            const part = all.subarray(off, Math.min(all.byteLength, off + chunkSize));
            const out = this._zlibSyncFn(part, { ...this._zlibOpts, info: false });
            this.bytesRead += out.byteLength;
            if (this.bytesRead > effMaxOut) {
              const err = nodeErr('ERR_BUFFER_TOO_LARGE', `Cannot create a Buffer larger than ${effMaxOut} bytes`, RangeError);
              this._closed = true;
              cb(err);
              return;
            }
            if (out.byteLength > 0) this.push(out);
            if (this.destroyed || this._closed) { cb(); return; }
          }
          cb();
          return;
        }
        if (this._zlibHeaderEmitted && this._zlibMode === 'ZstdCompress') {
          const zParts = [];
          if (all.byteLength > 0) {
            let off = 0;
            while (off < all.byteLength) {
              const chunkLen = Math.min(131072, all.byteLength - off);
              const isLast = (off + chunkLen) >= all.byteLength ? 1 : 0;
              const hdr = (chunkLen << 3) | isLast;
              zParts.push(Buffer.from([hdr & 0xff, (hdr >>> 8) & 0xff, (hdr >>> 16) & 0xff]));
              zParts.push(all.subarray(off, off + chunkLen));
              off += chunkLen;
            }
          } else {
            zParts.push(Buffer.from([0x01, 0x00, 0x00]));
          }
          const zTail = Buffer.concat(zParts);
          this.bytesRead += zTail.byteLength;
          this.push(zTail);
          cb();
          return;
        }
        if (this._zlibHeaderEmitted && this._zlibMode === 'Gzip') {
          const gParts = [];
          if (all.byteLength > 0) {
            this._zlibCrc32 = updateCrc32(this._zlibCrc32 || 0, all);
            this._zlibIsize = ((this._zlibIsize || 0) + all.byteLength) >>> 0;
            let srcOff = 0;
            while (srcOff < all.byteLength) {
              const chunkLen = Math.min(65535, all.byteLength - srcOff);
              const nlen = (~chunkLen) & 0xffff;
              gParts.push(Buffer.from([0x00, chunkLen & 0xff, (chunkLen >>> 8) & 0xff, nlen & 0xff, (nlen >>> 8) & 0xff]));
              gParts.push(all.subarray(srcOff, srcOff + chunkLen));
              srcOff += chunkLen;
            }
          }
          gParts.push(Buffer.from([0x01, 0x00, 0x00, 0xff, 0xff]));
          const ftr = Buffer.alloc(8);
          ftr.writeUInt32LE((this._zlibCrc32 || 0) >>> 0, 0);
          ftr.writeUInt32LE((this._zlibIsize || 0) >>> 0, 4);
          gParts.push(ftr);
          const gTail = Buffer.concat(gParts);
          this.bytesRead += gTail.byteLength;
          this.push(gTail);
          cb();
          return;
        }
        if (this._zlibHeaderEmitted && this._zlibMode === 'Deflate' && this._level === 0) {
          const finalParts = [];
          if (all.byteLength > 0) {
            for (let i = 0; i < all.byteLength; i++) {
              this._zlibAdlerS1 = (this._zlibAdlerS1 + all[i]) % 65521;
              this._zlibAdlerS2 = (this._zlibAdlerS2 + this._zlibAdlerS1) % 65521;
            }
            let srcOff = 0;
            while (srcOff < all.byteLength) {
              const chunkLen = Math.min(65535, all.byteLength - srcOff);
              const nlen = (~chunkLen) & 0xffff;
              finalParts.push(Buffer.from([0x00, chunkLen & 0xff, (chunkLen >>> 8) & 0xff, nlen & 0xff, (nlen >>> 8) & 0xff]));
              finalParts.push(all.subarray(srcOff, srcOff + chunkLen));
              srcOff += chunkLen;
            }
          }
          finalParts.push(Buffer.from([0x01, 0x00, 0x00, 0xff, 0xff]));
          const chk = ((this._zlibAdlerS2 << 16) | this._zlibAdlerS1) >>> 0;
          finalParts.push(Buffer.from([(chk >>> 24) & 0xff, (chk >>> 16) & 0xff, (chk >>> 8) & 0xff, chk & 0xff]));
          const tailOut = Buffer.concat(finalParts);
          this.bytesRead += tailOut.byteLength;
          this.push(tailOut);
          cb();
          return;
        }
        let out;
        try {
          out = this._zlibSyncFn(all, { ...this._zlibOpts, info: false });
        } catch (flushErr) {
          if (
            this._zlibMode === 'Gunzip' &&
            this._gunzipEmittedLen > 0 &&
            all.byteLength >= 4 &&
            all[all.byteLength - 4] === 0x00 &&
            all[all.byteLength - 3] === 0x00 &&
            all[all.byteLength - 2] === 0xff &&
            all[all.byteLength - 1] === 0xff
          ) {
            cb();
            return;
          }
          throw flushErr;
        }
        const effMaxOut = typeof this._zlibOpts.maxOutputLength === 'number'
          ? this._zlibOpts.maxOutputLength
          : (typeof zlib._capturedMaxLength === 'number' ? zlib._capturedMaxLength : Infinity);
        if (out.byteLength > effMaxOut) {
          const err = nodeErr('ERR_BUFFER_TOO_LARGE', `Cannot create a Buffer larger than ${effMaxOut} bytes`, RangeError);
          this._closed = true;
          cb(err);
          return;
        }
        const alreadyEmitted = (this._zlibMode === 'Gunzip' && this._gunzipEmittedLen > 0) ? this._gunzipEmittedLen : 0;
        const emitOut = alreadyEmitted > 0 ? out.subarray(Math.min(alreadyEmitted, out.byteLength)) : out;
        this.bytesRead += emitOut.byteLength;
        if (emitOut.byteLength > 0) {
          const pushChunkSize = (typeof this._zlibOpts.chunkSize === 'number' && this._zlibOpts.chunkSize > 0) ? this._zlibOpts.chunkSize : 16384;
          if (emitOut.byteLength <= pushChunkSize) {
            this.push(emitOut);
          } else {
            for (let off = 0; off < emitOut.byteLength; off += pushChunkSize) {
              if (this.destroyed || this._closed) break;
              this.push(emitOut.subarray(off, Math.min(emitOut.byteLength, off + pushChunkSize)));
            }
          }
        }
        cb();
      } catch (err) {
        this._closed = true;
        cb(err);
      }
    };
    ZlibBase.prototype.flush = function flush(kind, cb) {
      if (typeof kind === 'function') { cb = kind; kind = 3; }
      if (kind === undefined) kind = 3;
      if (kind !== undefined) {
        if (typeof kind !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "kind" argument must be of type number. Received ${fmtZlibReceived(kind)}`, TypeError);
        if (!Number.isFinite(kind)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "kind" is out of range. It must be a finite number. Received ${kind}`, RangeError);
        if (kind < 0 || kind > 5) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "kind" is out of range. It must be >= 0 and <= 5. Received ${kind}`, RangeError);
      }
      if (cb !== undefined && typeof cb !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${fmtZlibReceived(cb)}`, TypeError);
      }
      if (this.destroyed || this._closed) {
        if (typeof cb === 'function') queueMicrotask(() => cb());
        return;
      }
      if (this._zlibMode === 'Gzip' && (kind === 1 || kind === 2 || kind === 3)) {
        const marker = Buffer.alloc(0);
        marker._zlibFlushKind = kind;
        Transform.prototype.write.call(this, marker, typeof cb === 'function' ? cb : undefined);
        return;
      }
      if (this._zlibMode === 'Deflate' && this._level === 0) {
        if (kind === 0) {
          if (!this._zlibHeaderEmitted) {
            this._zlibHeaderEmitted = true;
            const hdr = Buffer.from([0x78, 0x01]);
            this.bytesRead += hdr.byteLength;
            this.push(hdr);
          }
        } else if (kind === 2 || kind === 3 || kind === 1) {
          const parts = [];
          if (!this._zlibHeaderEmitted) {
            this._zlibHeaderEmitted = true;
            parts.push(Buffer.from([0x78, 0x01]));
          }
          const pending = this._zlibChunks.length === 0 ? Buffer.alloc(0) : Buffer.concat(this._zlibChunks);
          this._zlibChunks = [];
          if (pending.byteLength > 0) {
            for (let i = 0; i < pending.byteLength; i++) {
              this._zlibAdlerS1 = (this._zlibAdlerS1 + pending[i]) % 65521;
              this._zlibAdlerS2 = (this._zlibAdlerS2 + this._zlibAdlerS1) % 65521;
            }
            let srcOff = 0;
            while (srcOff < pending.byteLength) {
              const chunkLen = Math.min(65535, pending.byteLength - srcOff);
              const nlen = (~chunkLen) & 0xffff;
              parts.push(Buffer.from([0x00, chunkLen & 0xff, (chunkLen >>> 8) & 0xff, nlen & 0xff, (nlen >>> 8) & 0xff]));
              parts.push(pending.subarray(srcOff, srcOff + chunkLen));
              srcOff += chunkLen;
            }
          }
          parts.push(Buffer.from([0x00, 0x00, 0x00, 0xff, 0xff]));
          const flushed = Buffer.concat(parts);
          this.bytesRead += flushed.byteLength;
          this.push(flushed);
        }
      } else if (this._zlibMode === 'ZstdCompress') {
        const parts = [];
        if (!this._zlibHeaderEmitted) {
          this._zlibHeaderEmitted = true;
          parts.push(Buffer.from([0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x58]));
        }
        const pending = this._zlibChunks.length === 0 ? Buffer.alloc(0) : Buffer.concat(this._zlibChunks);
        this._zlibChunks = [];
        if (pending.byteLength > 0) {
          let off = 0;
          while (off < pending.byteLength) {
            const chunkLen = Math.min(131072, pending.byteLength - off);
            const hdr = chunkLen << 3; // isLast=0, blockType=0 (Raw)
            parts.push(Buffer.from([hdr & 0xff, (hdr >>> 8) & 0xff, (hdr >>> 16) & 0xff]));
            parts.push(pending.subarray(off, off + chunkLen));
            off += chunkLen;
          }
        }
        if (parts.length > 0) {
          const flushed = Buffer.concat(parts);
          this.bytesRead += flushed.byteLength;
          this.push(flushed);
        }
      }
      if (typeof cb === 'function') queueMicrotask(() => cb());
    };
    ZlibBase.prototype.params = function params(level, strategy, cb) {
      if (typeof level !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "level" argument must be of type number. Received ${fmtZlibReceived(level)}`, TypeError);
      if (!Number.isFinite(level)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "level" is out of range. It must be a finite number. Received ${level}`, RangeError);
      if (level < -1 || level > 9) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "level" is out of range. It must be >= -1 and <= 9. Received ${level}`, RangeError);
      if (typeof strategy !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "strategy" argument must be of type number. Received ${fmtZlibReceived(strategy)}`, TypeError);
      if (!Number.isFinite(strategy)) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "strategy" is out of range. It must be a finite number. Received ${strategy}`, RangeError);
      if (strategy < 0 || strategy > 4) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "strategy" is out of range. It must be >= 0 and <= 4. Received ${strategy}`, RangeError);
      if (cb !== undefined && typeof cb !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${fmtZlibReceived(cb)}`, TypeError);
      }
      if (!this._handle || this._closed) {
        throw nodeErr('ERR_INVALID_STATE', 'zlib binding closed');
      }
      if (this._zlibMode === 'Deflate') {
        const pending = this._zlibChunks.length === 0 ? Buffer.alloc(0) : Buffer.concat(this._zlibChunks);
        this._zlibChunks = [];
        if (pending.byteLength > 0) {
          for (let i = 0; i < pending.byteLength; i++) {
            this._zlibAdlerS1 = (this._zlibAdlerS1 + pending[i]) % 65521;
            this._zlibAdlerS2 = (this._zlibAdlerS2 + this._zlibAdlerS1) % 65521;
          }
          const parts = [];
          if (!this._zlibHeaderEmitted) {
            this._zlibHeaderEmitted = true;
            parts.push(Buffer.from([0x78, this._level === 9 ? 0xda : (this._level === 0 ? 0x01 : 0x9c)]));
          }
          let srcOff = 0;
          while (srcOff < pending.byteLength) {
            const chunkLen = Math.min(65535, pending.byteLength - srcOff);
            const nlen = (~chunkLen) & 0xffff;
            parts.push(Buffer.from([0x00, chunkLen & 0xff, (chunkLen >>> 8) & 0xff, nlen & 0xff, (nlen >>> 8) & 0xff]));
            parts.push(pending.subarray(srcOff, srcOff + chunkLen));
            srcOff += chunkLen;
          }
          const flushed = Buffer.concat(parts);
          this.bytesRead += flushed.byteLength;
          this.push(flushed);
        } else if (!this._zlibHeaderEmitted) {
          this._zlibHeaderEmitted = true;
          const hdr = Buffer.from([0x78, this._level === 9 ? 0xda : (this._level === 0 ? 0x01 : 0x9c)]);
          this.bytesRead += hdr.byteLength;
          this.push(hdr);
        }
      }
      this._level = level;
      this._strategy = strategy;
      this._zlibOpts = Object.assign({}, this._zlibOpts, { level, strategy });
      if (typeof cb === 'function') queueMicrotask(() => cb());
    };
    ZlibBase.prototype.reset = function reset() {
      if (!this._handle || this._closed) {
        throw nodeErr('ERR_INVALID_STATE', 'zlib binding closed');
      }
      this._zlibChunks = [];
      this._zlibHeaderChecked = false;
      this._zlibDone = false;
      this._zlibHeaderEmitted = false;
      this._zlibAdlerS1 = 1;
      this._zlibAdlerS2 = 0;
      this._zlibCrc32 = 0;
      this._zlibIsize = 0;
      this._procGzipHdrSent = false;
      this._procDeflateHdrSent = false;
      this._procSyncFlushed = false;
      this._procEmittedLen = 0;
      this._procNativeDoneAt = -1;
      this.bytesWritten = 0;
      this.bytesRead = 0;
    };
    const appendStoredDeflateBlocks = (pending, parts) => {
      let srcOff = 0;
      while (srcOff < pending.byteLength) {
        const chunkLen = Math.min(65535, pending.byteLength - srcOff);
        const nlen = (~chunkLen) & 0xffff;
        parts.push(Buffer.from([0x00, chunkLen & 0xff, (chunkLen >>> 8) & 0xff, nlen & 0xff, (nlen >>> 8) & 0xff]));
        parts.push(pending.subarray(srcOff, srcOff + chunkLen));
        srcOff += chunkLen;
      }
    };
    const checkDecompressStreamHeader = (inst, m, all) => {
      if (m === 'Gunzip' && all.byteLength >= 2) {
        inst._zlibHeaderChecked = true;
        if (all[0] !== 0x1f || all[1] !== 0x8b) {
          throw makeZlibDataErr('incorrect header check', -3);
        }
      } else if (m === 'Inflate' && all.byteLength >= 2) {
        if ((all[0] & 0x0f) !== 8 || (all[0] >> 4) > 7 || ((all[0] * 256 + all[1]) % 31) !== 0) {
          inst._zlibHeaderChecked = true;
          throw makeZlibDataErr('incorrect header check', -3);
        }
        if ((all[1] & 0x20) !== 0) {
          if (all.byteLength >= 6) {
            inst._zlibHeaderChecked = true;
            if (!inst._zlibOpts || !inst._zlibOpts.dictionary) {
              throw makeZlibDataErr('Missing dictionary', 2);
            }
            const dictBuf = toZlibInput(inst._zlibOpts.dictionary);
            const wantAdler = all.readUInt32BE(2);
            if (adler32(dictBuf) !== wantAdler) {
              throw makeZlibDataErr('Bad dictionary', -3);
            }
          }
        } else {
          inst._zlibHeaderChecked = true;
        }
      } else if (m === 'Unzip' && all.byteLength >= 2) {
        inst._zlibHeaderChecked = true;
        const isGz = all[0] === 0x1f && all[1] === 0x8b;
        const isZl = (all[0] & 0x0f) === 8 && (all[0] >> 4) <= 7 && ((all[0] * 256 + all[1]) % 31) === 0;
        if (!isGz && !isZl) {
          throw makeZlibDataErr('incorrect header check', -3);
        }
      } else if (m === 'ZstdDecompress' && all.byteLength >= 4) {
        inst._zlibHeaderChecked = true;
        const isZstd = all[0] === 0x28 && all[1] === 0xb5 && all[2] === 0x2f && all[3] === 0xfd;
        const isSkip = (all[0] & 0xf0) === 0x50 && all[1] === 0x2a && all[2] === 0x4d && all[3] === 0x18;
        if (!isZstd && !isSkip) {
          throw makeZlibDataErr('Unknown frame descriptor', -3);
        }
      } else if (m === 'InflateRaw' && all.byteLength >= 1) {
        const btype = (all[0] >> 1) & 3;
        if (btype === 3) {
          inst._zlibHeaderChecked = true;
          throw makeZlibDataErr('invalid block type', -3);
        }
        if (btype === 0 && all.byteLength >= 5) {
          const blen = all[1] | (all[2] << 8);
          const nlen = all[3] | (all[4] << 8);
          if (((blen ^ nlen) & 0xffff) !== 0xffff) {
            inst._zlibHeaderChecked = true;
            throw makeZlibDataErr('invalid stored block lengths', -3);
          }
          inst._zlibHeaderChecked = true;
        } else if (btype !== 0) {
          inst._zlibHeaderChecked = true;
        }
      }
    };
    ZlibBase.prototype._processChunk = function _processChunk(chunk, flushFlag) {
      if (!this._handle || this._closed) {
        throw nodeErr('ERR_INVALID_STATE', 'zlib binding closed');
      }
      try {
        const b = toZlibInput(chunk);
        const m = this._zlibMode;
        const isZstd = m === 'ZstdCompress' || m === 'ZstdDecompress';
        const defaultFinish = isZstd ? 2 : 4;
        const flag = flushFlag === undefined ? defaultFinish : flushFlag;
        const isFinish = isZstd ? (flag === 2 || flag === 4) : (flag === 4);
        const isSyncFlush = isZstd ? (flag === 1) : (flag === 1 || flag === 2 || flag === 3);
        const effMaxOut = (this._zlibOpts && typeof this._zlibOpts.maxOutputLength === 'number')
          ? this._zlibOpts.maxOutputLength
          : (typeof zlib._capturedMaxLength === 'number' ? zlib._capturedMaxLength : Infinity);
        const emitChunk = (outBuf) => {
          if (this.bytesRead + outBuf.byteLength > effMaxOut) {
            throw nodeErr('ERR_BUFFER_TOO_LARGE', `Cannot create a Buffer larger than ${effMaxOut} bytes`, RangeError);
          }
          this.bytesRead += outBuf.byteLength;
          return outBuf;
        };

        this.bytesWritten += b.byteLength;
        if (b.byteLength > 0) {
          this._zlibChunks.push(Buffer.from(b));
        }

        if (m === 'Gzip') {
          if (!isFinish && !isSyncFlush) {
            if (!this._procGzipHdrSent && b.byteLength > 0) {
              this._procGzipHdrSent = true;
              this._zlibCrc32 = 0;
              this._zlibIsize = 0;
              return emitChunk(Buffer.from([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03]));
            }
            return emitChunk(Buffer.alloc(0));
          }
          if (isSyncFlush) {
            this._procSyncFlushed = true;
            const parts = [];
            if (!this._procGzipHdrSent) {
              this._procGzipHdrSent = true;
              this._zlibCrc32 = 0;
              this._zlibIsize = 0;
              parts.push(Buffer.from([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03]));
            }
            const pending = this._zlibChunks.length === 0 ? Buffer.alloc(0)
              : (this._zlibChunks.length === 1 ? this._zlibChunks[0] : nativeBufferConcat(this._zlibChunks));
            this._zlibChunks = [];
            if (pending.byteLength > 0) {
              this._zlibCrc32 = updateCrc32(this._zlibCrc32 || 0, pending);
              this._zlibIsize = ((this._zlibIsize || 0) + pending.byteLength) >>> 0;
              appendStoredDeflateBlocks(pending, parts);
            }
            parts.push(Buffer.from([0x00, 0x00, 0x00, 0xff, 0xff]));
            return emitChunk(parts.length === 1 ? parts[0] : nativeBufferConcat(parts));
          }
          const pending = this._zlibChunks.length === 0 ? Buffer.alloc(0)
            : (this._zlibChunks.length === 1 ? this._zlibChunks[0] : nativeBufferConcat(this._zlibChunks));
          this._zlibChunks = [];
          if (this._procSyncFlushed) {
            const gParts = [];
            if (!this._procGzipHdrSent) {
              this._procGzipHdrSent = true;
              this._zlibCrc32 = 0;
              this._zlibIsize = 0;
              gParts.push(Buffer.from([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03]));
            }
            if (pending.byteLength > 0) {
              this._zlibCrc32 = updateCrc32(this._zlibCrc32 || 0, pending);
              this._zlibIsize = ((this._zlibIsize || 0) + pending.byteLength) >>> 0;
              appendStoredDeflateBlocks(pending, gParts);
            }
            gParts.push(Buffer.from([0x01, 0x00, 0x00, 0xff, 0xff]));
            const ftr = Buffer.alloc(8);
            ftr.writeUInt32LE((this._zlibCrc32 || 0) >>> 0, 0);
            ftr.writeUInt32LE((this._zlibIsize || 0) >>> 0, 4);
            gParts.push(ftr);
            return emitChunk(nativeBufferConcat(gParts));
          }
          const out = this._zlibSyncFn(pending, Object.assign({}, this._zlibOpts, { info: false }));
          const emit = this._procGzipHdrSent ? Buffer.from(out.subarray(10)) : out;
          return emitChunk(emit);
        }

        if (m === 'Deflate') {
          const hdrByte1 = this._level === 0 ? 0x01 : 0x9c;
          if (!isFinish && !isSyncFlush) {
            if (!this._procDeflateHdrSent && b.byteLength > 0) {
              this._procDeflateHdrSent = true;
              this._zlibAdlerS1 = 1;
              this._zlibAdlerS2 = 0;
              return emitChunk(Buffer.from([0x78, hdrByte1]));
            }
            return emitChunk(Buffer.alloc(0));
          }
          if (isSyncFlush) {
            this._procSyncFlushed = true;
            const parts = [];
            if (!this._procDeflateHdrSent) {
              this._procDeflateHdrSent = true;
              this._zlibAdlerS1 = 1;
              this._zlibAdlerS2 = 0;
              parts.push(Buffer.from([0x78, hdrByte1]));
            }
            const pending = this._zlibChunks.length === 0 ? Buffer.alloc(0)
              : (this._zlibChunks.length === 1 ? this._zlibChunks[0] : nativeBufferConcat(this._zlibChunks));
            this._zlibChunks = [];
            if (pending.byteLength > 0) {
              for (let i = 0; i < pending.byteLength; i++) {
                this._zlibAdlerS1 = (this._zlibAdlerS1 + pending[i]) % 65521;
                this._zlibAdlerS2 = (this._zlibAdlerS2 + this._zlibAdlerS1) % 65521;
              }
              appendStoredDeflateBlocks(pending, parts);
            }
            parts.push(Buffer.from([0x00, 0x00, 0x00, 0xff, 0xff]));
            return emitChunk(parts.length === 1 ? parts[0] : nativeBufferConcat(parts));
          }
          const pending = this._zlibChunks.length === 0 ? Buffer.alloc(0)
            : (this._zlibChunks.length === 1 ? this._zlibChunks[0] : nativeBufferConcat(this._zlibChunks));
          this._zlibChunks = [];
          if (this._procSyncFlushed) {
            const parts = [];
            if (!this._procDeflateHdrSent) {
              this._procDeflateHdrSent = true;
              this._zlibAdlerS1 = 1;
              this._zlibAdlerS2 = 0;
              parts.push(Buffer.from([0x78, hdrByte1]));
            }
            if (pending.byteLength > 0) {
              for (let i = 0; i < pending.byteLength; i++) {
                this._zlibAdlerS1 = (this._zlibAdlerS1 + pending[i]) % 65521;
                this._zlibAdlerS2 = (this._zlibAdlerS2 + this._zlibAdlerS1) % 65521;
              }
              appendStoredDeflateBlocks(pending, parts);
            }
            parts.push(Buffer.from([0x01, 0x00, 0x00, 0xff, 0xff]));
            const chk = ((this._zlibAdlerS2 << 16) | this._zlibAdlerS1) >>> 0;
            parts.push(Buffer.from([(chk >>> 24) & 0xff, (chk >>> 16) & 0xff, (chk >>> 8) & 0xff, chk & 0xff]));
            return emitChunk(nativeBufferConcat(parts));
          }
          const out = this._zlibSyncFn(pending, Object.assign({}, this._zlibOpts, { info: false }));
          const emit = this._procDeflateHdrSent ? Buffer.from(out.subarray(2)) : out;
          return emitChunk(emit);
        }

        if (m === 'DeflateRaw') {
          if (!isFinish && !isSyncFlush) {
            return emitChunk(Buffer.alloc(0));
          }
          if (isSyncFlush) {
            this._procSyncFlushed = true;
            const parts = [];
            const pending = this._zlibChunks.length === 0 ? Buffer.alloc(0)
              : (this._zlibChunks.length === 1 ? this._zlibChunks[0] : nativeBufferConcat(this._zlibChunks));
            this._zlibChunks = [];
            if (pending.byteLength > 0) appendStoredDeflateBlocks(pending, parts);
            parts.push(Buffer.from([0x00, 0x00, 0x00, 0xff, 0xff]));
            return emitChunk(parts.length === 1 ? parts[0] : nativeBufferConcat(parts));
          }
          const pending = this._zlibChunks.length === 0 ? Buffer.alloc(0)
            : (this._zlibChunks.length === 1 ? this._zlibChunks[0] : nativeBufferConcat(this._zlibChunks));
          this._zlibChunks = [];
          if (this._procSyncFlushed) {
            const parts = [];
            if (pending.byteLength > 0) appendStoredDeflateBlocks(pending, parts);
            parts.push(Buffer.from([0x01, 0x00, 0x00, 0xff, 0xff]));
            return emitChunk(nativeBufferConcat(parts));
          }
          const out = this._zlibSyncFn(pending, Object.assign({}, this._zlibOpts, { info: false }));
          return emitChunk(out);
        }

        if (m === 'ZstdCompress') {
          if (!isFinish) return emitChunk(Buffer.alloc(0));
          const pending = this._zlibChunks.length === 0 ? Buffer.alloc(0)
            : (this._zlibChunks.length === 1 ? this._zlibChunks[0] : nativeBufferConcat(this._zlibChunks));
          this._zlibChunks = [];
          const out = this._zlibSyncFn(pending, Object.assign({}, this._zlibOpts, { info: false }));
          return emitChunk(out);
        }

        // Decompression modes: Gunzip, Unzip, Inflate, InflateRaw, ZstdDecompress
        if (!this._zlibHeaderChecked && this._zlibChunks.length > 0) {
          const hdrBuf = this._zlibChunks.length === 1 ? this._zlibChunks[0] : nativeBufferConcat(this._zlibChunks);
          checkDecompressStreamHeader(this, m, hdrBuf);
        }

        if (!isFinish && !isSyncFlush) {
          return emitChunk(Buffer.alloc(0));
        }

        if (isSyncFlush) {
          if (this._zlibChunks.length === 0) return emitChunk(Buffer.alloc(0));
          if (this._procNativeDoneAt === this.bytesWritten && this.bytesWritten > 0) {
            return emitChunk(Buffer.alloc(0));
          }
          if (b.byteLength > 0 && this.bytesWritten > 262144) {
            return emitChunk(Buffer.alloc(0));
          }
          const all = this._zlibChunks.length === 1 ? this._zlibChunks[0] : nativeBufferConcat(this._zlibChunks);
          try {
            const strictOpts = Object.assign({}, this._zlibOpts, { info: false });
            if (!isZstd) strictOpts.finishFlush = 4;
            const out = this._zlibSyncFn(all, strictOpts);
            const delta = this._procEmittedLen > 0
              ? Buffer.from(out.subarray(Math.min(this._procEmittedLen, out.byteLength)))
              : out;
            this._procEmittedLen = out.byteLength;
            this._procNativeDoneAt = this.bytesWritten;
            return emitChunk(delta);
          } catch (err) {
            if (!isZstd && err && err.code === 'Z_BUF_ERROR') {
              const codecName = m === 'Gunzip' ? 'gunzip'
                : (m === 'Unzip' ? 'unzip' : (m === 'Inflate' ? 'inflate' : 'inflateRaw'));
              const partial = inflatePartialDeflate(all, codecName);
              if (partial && partial.byteLength > this._procEmittedLen) {
                const delta = Buffer.from(partial.subarray(this._procEmittedLen));
                this._procEmittedLen = partial.byteLength;
                return emitChunk(delta);
              }
              return emitChunk(Buffer.alloc(0));
            }
            if (isZstd && err && (err.code === 'ZSTD_error_srcSize_wrong' || err.code === 'Z_BUF_ERROR')) {
              return emitChunk(Buffer.alloc(0));
            }
            throw err;
          }
        }

        if (this._procNativeDoneAt === this.bytesWritten && this.bytesWritten > 0) {
          this._zlibChunks = [];
          return emitChunk(Buffer.alloc(0));
        }
        const all = this._zlibChunks.length === 0 ? Buffer.alloc(0)
          : (this._zlibChunks.length === 1 ? this._zlibChunks[0] : nativeBufferConcat(this._zlibChunks));
        this._zlibChunks = [];
        const out = this._zlibSyncFn(all, Object.assign({}, this._zlibOpts, { info: false }));
        const delta = this._procEmittedLen > 0
          ? Buffer.from(out.subarray(Math.min(this._procEmittedLen, out.byteLength)))
          : out;
        this._procEmittedLen = out.byteLength;
        this._procNativeDoneAt = this.bytesWritten;
        return emitChunk(delta);
      } finally {
        if (this._handle && typeof this._handle.close === 'function') {
          this._handle.close();
        }
        if (typeof this.close === 'function') {
          this.close();
        }
      }
    };
    ZlibBase.prototype.close = function close(cb) {
      if (cb !== undefined && typeof cb !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${fmtZlibReceived(cb)}`, TypeError);
      }
      this.destroy();
      if (typeof cb === 'function') queueMicrotask(() => cb());
    };

    function Zlib(syncFn, opts, windowBitsMode, modeName) {
      if (!(this instanceof Zlib)) return new Zlib(syncFn, opts, windowBitsMode, modeName);
      ZlibBase.call(this, syncFn, opts, windowBitsMode, modeName);
    }
    Object.setPrototypeOf(Zlib.prototype, ZlibBase.prototype);
    Object.setPrototypeOf(Zlib, ZlibBase);

    function Zstd(syncFn, opts, windowBitsMode, modeName) {
      if (!(this instanceof Zstd)) return new Zstd(syncFn, opts, windowBitsMode, modeName);
      ZlibBase.call(this, syncFn, opts, windowBitsMode, modeName);
    }
    Object.setPrototypeOf(Zstd.prototype, ZlibBase.prototype);
    Object.setPrototypeOf(Zstd, ZlibBase);

    function makeZlibCtor(name, syncFn, windowBitsMode, parentCtor) {
      const Parent = parentCtor || Zlib;
      function Ctor(o) {
        if (!(this instanceof Ctor)) return new Ctor(o);
        Parent.call(this, syncFn, o, windowBitsMode, name);
      }
      Object.defineProperty(Ctor, 'name', { value: name });
      Object.setPrototypeOf(Ctor.prototype, Parent.prototype);
      Object.setPrototypeOf(Ctor, Parent);
      return Ctor;
    }

    Gzip = makeZlibCtor('Gzip', zlib.gzipSync, 'gzip', Zlib);
    Gunzip = makeZlibCtor('Gunzip', zlib.gunzipSync, 'inflate', Zlib);
    Deflate = makeZlibCtor('Deflate', zlib.deflateSync, 'deflate', Zlib);
    Inflate = makeZlibCtor('Inflate', zlib.inflateSync, 'inflate', Zlib);
    DeflateRaw = makeZlibCtor('DeflateRaw', zlib.deflateRawSync, 'deflate', Zlib);
    InflateRaw = makeZlibCtor('InflateRaw', zlib.inflateRawSync, 'deflate', Zlib);
    Unzip = makeZlibCtor('Unzip', zlib.unzipSync, 'inflate', Zlib);
    ZstdCompress = typeof zlib.zstdCompressSync === 'function' ? makeZlibCtor('ZstdCompress', zlib.zstdCompressSync, 'zstd-c', Zstd) : null;
    ZstdDecompress = typeof zlib.zstdDecompressSync === 'function' ? makeZlibCtor('ZstdDecompress', zlib.zstdDecompressSync, 'zstd-d', Zstd) : null;
    if (ZstdCompress) {
      const OrigZstdC = ZstdCompress;
      ZstdCompress = function ZstdCompress(o) {
        validateZstdOpts(o, false);
        const inst = new OrigZstdC(o);
        if (inst && inst._handle) inst._handle.__home_estimated_size = 5400;
        return inst;
      };
      ZstdCompress.prototype = OrigZstdC.prototype;
      ZstdCompress.prototype.constructor = ZstdCompress;
      Object.setPrototypeOf(ZstdCompress, Zstd);
    }
    if (ZstdDecompress) {
      const OrigZstdD = ZstdDecompress;
      ZstdDecompress = function ZstdDecompress(o) {
        validateZstdOpts(o, true);
        const inst = new OrigZstdD(o);
        if (inst && inst._handle) inst._handle.__home_estimated_size = 96032;
        return inst;
      };
      ZstdDecompress.prototype = OrigZstdD.prototype;
      ZstdDecompress.prototype.constructor = ZstdDecompress;
      Object.setPrototypeOf(ZstdDecompress, Zstd);
    }

    zlib.ZlibBase = ZlibBase;
    zlib.Zlib = Zlib;
    zlib.Zstd = Zstd;
    zlib.Gzip = Gzip;
    zlib.Gunzip = Gunzip;
    zlib.Deflate = Deflate;
    zlib.Inflate = Inflate;
    zlib.DeflateRaw = DeflateRaw;
    zlib.InflateRaw = InflateRaw;
    zlib.Unzip = Unzip;
    zlib.createGzip = (o) => new Gzip(o);
    zlib.createGunzip = (o) => new Gunzip(o);
    zlib.createDeflate = (o) => new Deflate(o);
    zlib.createInflate = (o) => new Inflate(o);
    zlib.createDeflateRaw = (o) => new DeflateRaw(o);
    zlib.createInflateRaw = (o) => new InflateRaw(o);
    zlib.createUnzip = (o) => new Unzip(o);
    if (ZstdCompress) {
      zlib.ZstdCompress = ZstdCompress;
      zlib.createZstdCompress = (o) => new ZstdCompress(o);
    }
    if (ZstdDecompress) {
      zlib.ZstdDecompress = ZstdDecompress;
      zlib.createZstdDecompress = (o) => new ZstdDecompress(o);
    }
    if (zlib.constants) {
      try {
        zlib.constants = Object.assign({}, ZSTD_CONSTANTS, zlib.constants, { Z_MAX_CHUNK: Infinity });
      } catch {}
    }
    if (ZstdCompress) {
      zlib.ZstdCompress = ZstdCompress;
      zlib.createZstdCompress = (o) => new ZstdCompress(o);
    }
    if (ZstdDecompress) {
      zlib.ZstdDecompress = ZstdDecompress;
      zlib.createZstdDecompress = (o) => new ZstdDecompress(o);
    }

    const zlibConstants = Object.freeze(Object.assign({
      Z_NO_FLUSH: 0, Z_PARTIAL_FLUSH: 1, Z_SYNC_FLUSH: 2, Z_FULL_FLUSH: 3, Z_FINISH: 4, Z_BLOCK: 5,
      Z_OK: 0, Z_STREAM_END: 1, Z_NEED_DICT: 2, Z_ERRNO: -1, Z_STREAM_ERROR: -2, Z_DATA_ERROR: -3,
      Z_MEM_ERROR: -4, Z_BUF_ERROR: -5, Z_VERSION_ERROR: -6,
      Z_NO_COMPRESSION: 0, Z_BEST_SPEED: 1, Z_BEST_COMPRESSION: 9, Z_DEFAULT_COMPRESSION: -1,
      Z_FILTERED: 1, Z_HUFFMAN_ONLY: 2, Z_RLE: 3, Z_FIXED: 4, Z_DEFAULT_STRATEGY: 0,
      Z_MIN_WINDOWBITS: 8, Z_MAX_WINDOWBITS: 15, Z_DEFAULT_WINDOWBITS: 15,
      Z_MIN_CHUNK: 64, Z_MAX_CHUNK: Infinity, Z_DEFAULT_CHUNK: 16384,
      Z_MIN_MEMLEVEL: 1, Z_MAX_MEMLEVEL: 9, Z_DEFAULT_MEMLEVEL: 8,
      Z_MIN_LEVEL: -1, Z_MAX_LEVEL: 9, Z_DEFAULT_LEVEL: -1,
      DEFLATE: 1, INFLATE: 2, GZIP: 3, GUNZIP: 4, DEFLATERAW: 5, INFLATERAW: 6, UNZIP: 7,
      BROTLI_DECODE: 8, BROTLI_ENCODE: 9, ZSTD_COMPRESS: 10, ZSTD_DECOMPRESS: 11,
      ZSTD_e_continue: 0, ZSTD_e_flush: 1, ZSTD_e_end: 2,
      ZSTD_fast: 1, ZSTD_dfast: 2, ZSTD_greedy: 3, ZSTD_lazy: 4, ZSTD_lazy2: 5,
      ZSTD_btlazy2: 6, ZSTD_btopt: 7, ZSTD_btultra: 8, ZSTD_btultra2: 9,
      ZSTD_c_compressionLevel: 100, ZSTD_c_windowLog: 101, ZSTD_c_hashLog: 102,
      ZSTD_c_chainLog: 103, ZSTD_c_searchLog: 104, ZSTD_c_minMatch: 105,
      ZSTD_c_targetLength: 106, ZSTD_c_strategy: 107,
      ZSTD_c_enableLongDistanceMatching: 160, ZSTD_c_ldmHashLog: 161, ZSTD_c_ldmMinMatch: 162,
      ZSTD_c_ldmBucketSizeLog: 163, ZSTD_c_ldmHashRateLog: 164,
      ZSTD_c_contentSizeFlag: 200, ZSTD_c_checksumFlag: 201, ZSTD_c_dictIDFlag: 202,
      ZSTD_c_nbWorkers: 400, ZSTD_c_jobSize: 401, ZSTD_c_overlapLog: 402,
      ZSTD_d_windowLogMax: 100, ZSTD_CLEVEL_DEFAULT: 3,
      ZSTD_error_no_error: 0, ZSTD_error_GENERIC: 1, ZSTD_error_prefix_unknown: 10,
      ZSTD_error_version_unsupported: 12, ZSTD_error_frameParameter_unsupported: 14,
      ZSTD_error_frameParameter_windowTooLarge: 16, ZSTD_error_corruption_detected: 20,
      ZSTD_error_checksum_wrong: 22, ZSTD_error_literals_headerWrong: 24,
      ZSTD_error_dictionary_corrupted: 30, ZSTD_error_dictionary_wrong: 32,
      ZSTD_error_dictionaryCreation_failed: 34, ZSTD_error_parameter_unsupported: 40,
      ZSTD_error_parameter_combination_unsupported: 41, ZSTD_error_parameter_outOfBound: 42,
      ZSTD_error_tableLog_tooLarge: 44, ZSTD_error_maxSymbolValue_tooLarge: 46,
      ZSTD_error_maxSymbolValue_tooSmall: 48, ZSTD_error_stabilityCondition_notRespected: 50,
      ZSTD_error_stage_wrong: 60, ZSTD_error_init_missing: 62, ZSTD_error_memory_allocation: 64,
      ZSTD_error_workSpace_tooSmall: 66, ZSTD_error_dstSize_tooSmall: 70,
      ZSTD_error_srcSize_wrong: 72, ZSTD_error_dstBuffer_null: 74,
      ZSTD_error_noForwardProgress_destFull: 80, ZSTD_error_noForwardProgress_inputEmpty: 82,
      BROTLI_OPERATION_PROCESS: 0, BROTLI_OPERATION_FLUSH: 1, BROTLI_OPERATION_FINISH: 2, BROTLI_OPERATION_EMIT_METADATA: 3,
      BROTLI_PARAM_MODE: 0, BROTLI_PARAM_QUALITY: 1, BROTLI_PARAM_LGWIN: 2, BROTLI_PARAM_LGBLOCK: 3,
      BROTLI_PARAM_DISABLE_LITERAL_CONTEXT_MODELING: 4, BROTLI_PARAM_SIZE_HINT: 5,
      BROTLI_PARAM_LARGE_WINDOW: 6, BROTLI_PARAM_NPOSTFIX: 7, BROTLI_PARAM_NDIRECT: 8,
      BROTLI_DECODER_PARAM_DISABLE_RING_BUFFER_REALLOCATION: 0, BROTLI_DECODER_PARAM_LARGE_WINDOW: 1,
      BROTLI_DEFAULT_QUALITY: 11, BROTLI_MIN_QUALITY: 0, BROTLI_MAX_QUALITY: 11,
      BROTLI_DEFAULT_WINDOW: 22, BROTLI_MIN_WINDOW_BITS: 10, BROTLI_MAX_WINDOW_BITS: 24,
      BROTLI_MODE_GENERIC: 0, BROTLI_MODE_TEXT: 1, BROTLI_MODE_FONT: 2,
    }, zlib.constants || {}));
    Object.defineProperty(zlib, 'constants', { value: zlibConstants, writable: false, configurable: false, enumerable: true });
    const zlibCodes = Object.freeze({
      Z_OK: 0, Z_STREAM_END: 1, Z_NEED_DICT: 2, Z_ERRNO: -1, Z_STREAM_ERROR: -2, Z_DATA_ERROR: -3,
      Z_MEM_ERROR: -4, Z_BUF_ERROR: -5, Z_VERSION_ERROR: -6,
      '0': 'Z_OK', '1': 'Z_STREAM_END', '2': 'Z_NEED_DICT', '-1': 'Z_ERRNO', '-2': 'Z_STREAM_ERROR',
      '-3': 'Z_DATA_ERROR', '-4': 'Z_MEM_ERROR', '-5': 'Z_BUF_ERROR', '-6': 'Z_VERSION_ERROR',
    });
    Object.defineProperty(zlib, 'codes', { value: zlibCodes, writable: false, configurable: false, enumerable: true });

    // IEEE 802.3 CRC-32 (Node 22+ zlib.crc32)
    zlib.crc32 = function crc32(data, value = 0) {
      if (typeof data !== 'string' && !ArrayBuffer.isView(data)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "data" argument must be of type string or an instance of Buffer, TypedArray, or DataView. Received ${fmtZlibReceived(data)}`, TypeError);
      }
      if (typeof value !== 'number') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "value" argument must be of type number. Received ${fmtZlibReceived(value)}`, TypeError);
      }
      if (!Number.isInteger(value) || value < 0 || value > 0xffffffff) {
        throw nodeErr('ERR_OUT_OF_RANGE', `The value of "value" is out of range. It must be >= 0 and <= 4294967295. Received ${value}`, RangeError);
      }
      const tbl = getZlibCrc32Table();
      const buf = typeof data === 'string' ? Buffer.from(data, 'utf8') : new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
      let crc = (value ^ 0xffffffff) >>> 0;
      for (let i = 0; i < buf.byteLength; i++) {
        crc = (tbl[(crc ^ buf[i]) & 0xff] ^ (crc >>> 8)) >>> 0;
      }
      return (crc ^ 0xffffffff) >>> 0;
    };
  }

  // Phase 5: Brotli codec + pinned error-code mapping (#513), async zlib buffer pinning (#516),
  // and ReadableStream direct-reader cancellation / tee hardening (#858, #512).
  if (builtins.zlib) {
    const zlib = builtins.zlib;
    const BROTLI_ERRORS = {
      UNEXPECTED_EOF: { code: 'ERR_BROTLI_DECODER_ERROR_UNREACHABLE', errno: -1, msg: 'Decompression failed: unexpected end of Brotli stream' },
      INVALID_HEADER: { code: 'ERR_BROTLI_DECODER_ERROR_FORMAT_WINDOW_BITS', errno: -10, msg: 'Decompression failed: invalid Brotli stream header' },
      INVALID_METABLOCK: { code: 'ERR_BROTLI_DECODER_ERROR_FORMAT_EXUBERANT_NIBBLE', errno: -1, msg: 'Decompression failed: invalid Brotli metablock' },
      EXCESS_OUTPUT: { code: 'ERR_BUFFER_TOO_LARGE', errno: -2, msg: 'Cannot create a Buffer larger than maxOutputLength' },
    };

    function makeBrotliErr(kind, maxOut) {
      const info = BROTLI_ERRORS[kind] || BROTLI_ERRORS.INVALID_METABLOCK;
      const Ctor = kind === 'EXCESS_OUTPUT' ? RangeError : Error;
      const msg = kind === 'EXCESS_OUTPUT' && maxOut !== undefined
        ? `Cannot create a Buffer larger than ${maxOut} bytes`
        : info.msg;
      const err = new Ctor(msg);
      err.code = info.code;
      err.errno = info.errno;
      return err;
    }

    function validateBrotliOpts(opts) {
      if (opts === undefined || opts === null) return {};
      if (typeof opts !== 'object') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object.`, TypeError);
      }
      if (opts.chunkSize !== undefined) {
        if (typeof opts.chunkSize !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.chunkSize" property must be of type number.', TypeError);
        if (!Number.isFinite(opts.chunkSize) || opts.chunkSize < 64) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.chunkSize" is out of range. Received ${opts.chunkSize}`, RangeError);
      }
      if (opts.maxOutputLength !== undefined) {
        if (typeof opts.maxOutputLength !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.maxOutputLength" property must be of type number.', TypeError);
        if (!Number.isFinite(opts.maxOutputLength) || opts.maxOutputLength < 1) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.maxOutputLength" is out of range. Received ${opts.maxOutputLength}`, RangeError);
      }
      if (opts.flush !== undefined) {
        if (typeof opts.flush !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.flush" property must be of type number.', TypeError);
        if (!Number.isFinite(opts.flush) || opts.flush < 0 || opts.flush > 3) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.flush" is out of range. It must be >= 0 and <= 3. Received ${opts.flush}`, RangeError);
      }
      if (opts.finishFlush !== undefined) {
        if (typeof opts.finishFlush !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.finishFlush" property must be of type number.', TypeError);
        if (!Number.isFinite(opts.finishFlush) || opts.finishFlush < 0 || opts.finishFlush > 3) throw nodeErr('ERR_OUT_OF_RANGE', `The value of "options.finishFlush" is out of range. It must be >= 0 and <= 3. Received ${opts.finishFlush}`, RangeError);
      }
      if (opts.params !== undefined) {
        if (opts.params === null || typeof opts.params !== 'object') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.params" property must be of type object.', TypeError);
        }
        const maxParam = 8;
        for (const k of Object.keys(opts.params)) {
          const v = opts.params[k];
          if (v === undefined) continue;
          const idx = Number(k);
          if (!Number.isInteger(idx) || idx < 0 || idx > maxParam || String(idx) !== k) {
            throw nodeErr('ERR_BROTLI_INVALID_PARAM', `${k} is not a valid Brotli parameter`, RangeError);
          }
          if (typeof v !== 'number' && typeof v !== 'boolean') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options.params[${k}]" property must be of type number or boolean.`, TypeError);
          }
          if ((idx === 4 || idx === 6) && typeof v === 'number' && v !== 0 && v !== 1) {
            throw nodeErr('ERR_ZLIB_INITIALIZATION_FAILED', 'Initialization failed', Error);
          }
        }
      }
      return opts;
    }

    // Minimal RFC 7932 Brotli framing (uncompressed metablocks) with exact format/EOF error mapping
    function brotliEncodeUncompressed(raw) {
      const src = Buffer.isBuffer(raw) ? raw : Buffer.from(raw);
      if (src.length === 0) {
        // WBITS=16 (0b0), ISLAST=1, ISLASTEMPTY=1 -> 0b011 = 0x06? Exact RFC 7932 empty stream is 0x3b? Actually:
        // Bit 0: WBITS=16 (0), Bit 1: ISLAST=1, Bit 2: ISLASTEMPTY=1 -> 0b110 = 0x06!
        return Buffer.from([0x06]);
      }
      // Header byte + chunked uncompressed metablocks (RFC 7932 §9.2):
      // Emit WBITS=16 (1 bit: 0), then per block up to 65535 bytes:
      // ISLAST (1 bit), MNIBBLES=00 (2 bits => 4 nibbles = 16-bit MLEN-1), MLEN-1 (16 bits),
      // ISUNCOMPRESSED=1 (1 bit) -> align to byte boundary -> literal bytes.
      const bits = [];
      const pushBits = (val, n) => { for (let i = 0; i < n; i++) bits.push((val >> i) & 1); };
      const flushBytes = () => {
        const out = [];
        for (let i = 0; i < bits.length; i += 8) {
          let b = 0;
          for (let j = 0; j < 8 && i + j < bits.length; j++) b |= (bits[i + j] << j);
          out.push(b);
        }
        bits.length = 0;
        return Buffer.from(out);
      };
      const parts = [];
      pushBits(0, 1); // WBITS = 16
      let off = 0;
      while (off < src.length) {
        const chunkLen = Math.min(65535, src.length - off);
        const isLast = (off + chunkLen) >= src.length;
        pushBits(isLast ? 1 : 0, 1); // ISLAST
        if (isLast) pushBits(0, 1); // ISLASTEMPTY = 0
        pushBits(0, 2); // MNIBBLES = 4 nibbles
        pushBits(chunkLen - 1, 16); // MLEN - 1
        if (!isLast) pushBits(1, 1); // ISUNCOMPRESSED = 1 (RFC 7932 §9.2 only present if ISLAST == 0)
        else {
          // For ISLAST == 1, RFC 7932 only allows ISUNCOMPRESSED when ISLAST == 0, so emit non-last uncompressed block + empty last block!
          bits.length = 0;
          if (off === 0) pushBits(0, 1); // WBITS = 16
          pushBits(0, 1); // ISLAST = 0
          pushBits(0, 2); // MNIBBLES = 4
          pushBits(chunkLen - 1, 16); // MLEN - 1
          pushBits(1, 1); // ISUNCOMPRESSED = 1
          while (bits.length % 8 !== 0) bits.push(0);
          parts.push(flushBytes());
          parts.push(src.subarray(off, off + chunkLen));
          // Trailing empty last metablock: ISLAST=1, ISLASTEMPTY=1
          pushBits(1, 1);
          pushBits(1, 1);
          parts.push(flushBytes());
          off += chunkLen;
          break;
        }
        while (bits.length % 8 !== 0) bits.push(0);
        parts.push(flushBytes());
        parts.push(src.subarray(off, off + chunkLen));
        off += chunkLen;
      }
      return nativeBufferConcat(parts);
    }

    function brotliDecodeUncompressed(input, opts = {}) {
      const buf = Buffer.isBuffer(input) ? input : Buffer.from(input);
      if (buf.length === 0) throw makeBrotliErr('UNEXPECTED_EOF');
      const maxOut = (opts && typeof opts.maxOutputLength === 'number') ? opts.maxOutputLength : Infinity;
      let bitPos = 0;
      const totalBits = buf.length * 8;
      const readBits = (n) => {
        if (bitPos + n > totalBits) throw makeBrotliErr('UNEXPECTED_EOF');
        let v = 0;
        for (let i = 0; i < n; i++) {
          const byteIdx = bitPos >> 3;
          const bitIdx = bitPos & 7;
          v |= ((buf[byteIdx] >> bitIdx) & 1) << i;
          bitPos++;
        }
        return v;
      };
      // Parse WBITS (RFC 7932 §9.1)
      const w0 = readBits(1);
      if (w0 !== 0) {
        const w3 = readBits(3);
        if (w3 === 0) {
          const w3b = readBits(3);
          if (w3b === 1) throw makeBrotliErr('INVALID_HEADER');
        }
      }
      const chunks = [];
      let totalLen = 0;
      while (true) {
        const isLast = readBits(1);
        if (isLast) {
          const isLastEmpty = readBits(1);
          if (isLastEmpty) break;
        }
        const mNibblesCode = readBits(2);
        if (mNibblesCode === 3) throw makeBrotliErr('INVALID_METABLOCK');
        const mNibbles = mNibblesCode + 4;
        const mLen = readBits(mNibbles * 4) + 1;
        if (totalLen + mLen > maxOut) throw makeBrotliErr('EXCESS_OUTPUT', maxOut);
        if (isLast) throw makeBrotliErr('INVALID_METABLOCK');
        const isUncompressed = readBits(1);
        if (!isUncompressed) throw makeBrotliErr('INVALID_METABLOCK');
        const rem = bitPos & 7;
        if (rem !== 0) {
          const pad = readBits(8 - rem);
          if (pad !== 0) throw makeBrotliErr('INVALID_METABLOCK');
        }
        const byteOff = bitPos >> 3;
        if (byteOff + mLen > buf.length) throw makeBrotliErr('UNEXPECTED_EOF');
        totalLen += mLen;
        if (totalLen > maxOut) throw makeBrotliErr('EXCESS_OUTPUT', maxOut);
        chunks.push(buf.subarray(byteOff, byteOff + mLen));
        bitPos += mLen * 8;
      }
      const remEnd = bitPos & 7;
      if (remEnd !== 0) {
        const padEnd = readBits(8 - remEnd);
        if (padEnd !== 0) {
          const e = new Error('Brotli decompression failed');
          e.code = 'ERR__ERROR_FORMAT_PADDING_2';
          throw e;
        }
      }
      const consumedBytes = bitPos >> 3;
      if (!opts._returnConsumed && consumedBytes < buf.length) {
        const e = new Error('Brotli decompression failed');
        e.code = 'ERR__ERROR_FORMAT_PADDING_2';
        throw e;
      }
      const outBuf = chunks.length > 0 ? nativeBufferConcat(chunks) : Buffer.alloc(0);
      if (opts._returnConsumed) return { out: outBuf, consumed: consumedBytes };
      return outBuf;
    }

    const origBrotliCompressSync = typeof zlib.brotliCompressSync === 'function' ? zlib.brotliCompressSync.bind(zlib) : null;
    const origBrotliDecompressSync = typeof zlib.brotliDecompressSync === 'function' ? zlib.brotliDecompressSync.bind(zlib) : null;
    const nativeBrotli = (nativeBrotliDep || builtins.__nativeBrotli) || null;
    const packBrotliParams = (params) => {
      if (!params || typeof params !== 'object') return null;
      const pairs = [];
      for (const k of Object.keys(params)) {
        const v = params[k];
        if (v === undefined) continue;
        pairs.push(Number(k) | 0, Number(v) | 0);
      }
      return pairs.length > 0 ? new Int32Array(pairs) : null;
    };

    function snapshotBytes(input) {
      if (typeof input === 'string') return Buffer.from(input, 'utf8');
      if (input instanceof ArrayBuffer) return Buffer.from(new Uint8Array(input).slice());
      if (ArrayBuffer.isView(input)) return Buffer.from(new Uint8Array(input.buffer, input.byteOffset, input.byteLength).slice());
      throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be of type string, Buffer, TypedArray, DataView, or ArrayBuffer.', TypeError);
    }

    zlib.brotliCompressSync = function brotliCompressSync(input, opts) {
      const o = validateBrotliOpts(opts);
      const raw = snapshotBytes(input);
      const effMaxOut = typeof o.maxOutputLength === 'number'
        ? o.maxOutputLength
        : (typeof zlib._capturedMaxLength === 'number' ? zlib._capturedMaxLength : Infinity);
      if (origBrotliCompressSync) {
        const res = origBrotliCompressSync(raw, opts);
        const outBuf = (res && typeof res === 'object' && Buffer.isBuffer(res.buffer)) ? res.buffer : res;
        if (outBuf && outBuf.byteLength > effMaxOut) throw makeBrotliErr('EXCESS_OUTPUT', effMaxOut);
        return res;
      }
      let out = null;
      if (nativeBrotli && typeof nativeBrotli.oneShot === 'function') {
        const nres = nativeBrotli.oneShot(0, new Uint8Array(raw.buffer, raw.byteOffset, raw.byteLength), effMaxOut, packBrotliParams(o.params));
        if (typeof nres === 'string') {
          if (nres === 'ERR_BUFFER_TOO_LARGE') throw makeBrotliErr('EXCESS_OUTPUT', effMaxOut);
          if (nres === 'ERR_ZLIB_INITIALIZATION_FAILED') throw nodeErr('ERR_ZLIB_INITIALIZATION_FAILED', 'Initialization failed', Error);
          throw makeBrotliErr('INVALID_METABLOCK');
        }
        if (nres && ArrayBuffer.isView(nres)) {
          out = Buffer.from(nres.buffer, nres.byteOffset, nres.byteLength);
        }
      }
      if (out === null) out = brotliEncodeUncompressed(raw);
      if (out.byteLength > effMaxOut) {
        throw makeBrotliErr('EXCESS_OUTPUT', effMaxOut);
      }
      if (o.info) {
        const engine = typeof zlib.BrotliCompress === 'function'
          ? Object.assign(Object.create(zlib.BrotliCompress.prototype), { bytesWritten: raw.byteLength, bytesRead: out.byteLength })
          : { bytesWritten: raw.byteLength, bytesRead: out.byteLength };
        return { buffer: out, engine };
      }
      return out;
    };
    zlib.brotliDecompressSync = function brotliDecompressSync(input, opts) {
      const o = validateBrotliOpts(opts);
      const raw = snapshotBytes(input);
      const effMaxOut = typeof o.maxOutputLength === 'number'
        ? o.maxOutputLength
        : (typeof zlib._capturedMaxLength === 'number' ? zlib._capturedMaxLength : Infinity);
      if (origBrotliDecompressSync) {
        const res = origBrotliDecompressSync(raw, opts);
        const outBuf = (res && typeof res === 'object' && Buffer.isBuffer(res.buffer)) ? res.buffer : res;
        if (outBuf && outBuf.byteLength > effMaxOut) throw makeBrotliErr('EXCESS_OUTPUT', effMaxOut);
        return res;
      }
      let out = null;
      if (nativeBrotli && typeof nativeBrotli.oneShot === 'function') {
        const nres = nativeBrotli.oneShot(1, new Uint8Array(raw.buffer, raw.byteOffset, raw.byteLength), effMaxOut, packBrotliParams(o.params));
        if (typeof nres === 'string') {
          if (nres === 'ERR_BUFFER_TOO_LARGE') throw makeBrotliErr('EXCESS_OUTPUT', effMaxOut);
          if (nres === 'ERR_ZLIB_INITIALIZATION_FAILED') throw nodeErr('ERR_ZLIB_INITIALIZATION_FAILED', 'Initialization failed', Error);
          if (nres === 'Z_BUF_ERROR') throw makeBrotliErr('UNEXPECTED_EOF');
          throw makeBrotliErr('INVALID_METABLOCK');
        }
        if (nres && ArrayBuffer.isView(nres)) {
          out = Buffer.from(nres.buffer, nres.byteOffset, nres.byteLength);
        }
      }
      if (out === null) out = brotliDecodeUncompressed(raw, Object.assign({}, o, { maxOutputLength: effMaxOut }));
      if (out && out.byteLength > effMaxOut) {
        throw makeBrotliErr('EXCESS_OUTPUT', effMaxOut);
      }
      if (o.info) {
        const engine = typeof zlib.BrotliDecompress === 'function'
          ? Object.assign(Object.create(zlib.BrotliDecompress.prototype), { bytesWritten: raw.byteLength, bytesRead: out.byteLength })
          : { bytesWritten: raw.byteLength, bytesRead: out.byteLength };
        return { buffer: out, engine };
      }
      return out;
    };
    // #516: Pin async input buffers immediately (copy synchronously before yielding) so caller mutation never races!
    const asyncCtorFor = {
      gzip: 'createGzip', gunzip: 'createGunzip',
      deflate: 'createDeflate', inflate: 'createInflate',
      deflateRaw: 'createDeflateRaw', inflateRaw: 'createInflateRaw',
      unzip: 'createUnzip',
      zstdCompress: 'createZstdCompress', zstdDecompress: 'createZstdDecompress',
    };
    const asyncZlibPairs = [
      ['gzip', 'gzipSync'], ['gunzip', 'gunzipSync'],
      ['deflate', 'deflateSync'], ['inflate', 'inflateSync'],
      ['deflateRaw', 'deflateRawSync'], ['inflateRaw', 'inflateRawSync'],
      ['unzip', 'unzipSync'],
      ['brotliCompress', 'brotliCompressSync'], ['brotliDecompress', 'brotliDecompressSync'],
      ['zstdCompress', 'zstdCompressSync'], ['zstdDecompress', 'zstdDecompressSync'],
    ];
    for (let zi = 0; zi < asyncZlibPairs.length; zi++) {
      const asyncName = asyncZlibPairs[zi][0];
      const syncName = asyncZlibPairs[zi][1];
      if (typeof zlib[syncName] === 'function') {
        const syncFn = zlib[syncName];
        const isBrotli = asyncName === 'brotliCompress' || asyncName === 'brotliDecompress';
        const ctorName = asyncCtorFor[asyncName];
        zlib[asyncName] = function pinnedAsyncZlib(input, optsOrCb, maybeCb) {
          const cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
          const opts = typeof optsOrCb === 'function' ? undefined : optsOrCb;
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          const pinned = snapshotBytes(input);
          if (opts !== undefined) {
            if (isBrotli) {
              validateBrotliOpts(opts);
            } else if (ctorName && typeof zlib[ctorName] === 'function') {
              const probe = zlib[ctorName](opts);
              if (probe && typeof probe.destroy === 'function') probe.destroy();
            }
          }
          setImmediate(() => {
            let out;
            try { out = syncFn(pinned, opts); }
            catch (err) { cb(err); return; }
            cb(null, out);
          });
        };
      }
    }
    if (builtins.stream && typeof builtins.stream.Transform === 'function') {
      const Transform = builtins.stream.Transform;
      const BaseCtor = typeof zlib.ZlibBase === 'function' ? zlib.ZlibBase : Transform;
      function Brotli(opts) {
        if (!(this instanceof Brotli)) return new Brotli(opts);
        Transform.call(this, opts);
      }
      Object.setPrototypeOf(Brotli.prototype, BaseCtor.prototype);
      Object.setPrototypeOf(Brotli, BaseCtor);
      zlib.Brotli = Brotli;
      function BrotliCompress(opts) {
        if (!(this instanceof BrotliCompress)) return new BrotliCompress(opts);
        const o = validateBrotliOpts(opts);
        Transform.call(this, o.highWaterMark !== undefined ? { highWaterMark: o.highWaterMark } : undefined);
        this._brChunks = [];
        this._brOpts = o;
        this._brHeaderEmitted = false;
        this._closed = false;
        this.bytesWritten = 0;
        this.bytesRead = 0;
        this._handle = {
          __home_estimated_size: 5200,
          close() {},
        };
      }
      Object.setPrototypeOf(BrotliCompress.prototype, Brotli.prototype);
      Object.setPrototypeOf(BrotliCompress, Brotli);
      BrotliCompress.prototype._destroy = function _destroy(err, cb) {
        this._closed = true;
        this._handle = null;
        this._brChunks = [];
        if (typeof cb === 'function') cb(err);
      };
      BrotliCompress.prototype._processChunk = function _processChunk(chunk, flushFlag) {
        if (!this._handle || this._closed) {
          throw nodeErr('ERR_INVALID_STATE', 'zlib binding closed');
        }
        try {
          const b = snapshotBytes(chunk);
          const flag = flushFlag === undefined ? 2 : flushFlag;
          this.bytesWritten += b.length;
          if (b.length > 0) this._brChunks.push(b);
          if (flag === 0) {
            return Buffer.alloc(0);
          }
          if (flag === 1) {
            if (!origBrotliCompressSync && this._brChunks.length > 0) {
              const pending = this._brChunks.length === 1 ? this._brChunks[0] : nativeBufferConcat(this._brChunks);
              this._brChunks = [];
              const parts = [];
              let off = 0;
              while (off < pending.length) {
                const chunkLen = Math.min(65535, pending.length - off);
                const bits = [];
                const pushBits = (val, n) => { for (let i = 0; i < n; i++) bits.push((val >> i) & 1); };
                if (!this._brHeaderEmitted) {
                  this._brHeaderEmitted = true;
                  pushBits(1, 1);
                  pushBits(5, 3);
                }
                pushBits(0, 1);
                pushBits(0, 2);
                pushBits(chunkLen - 1, 16);
                pushBits(1, 1);
                while (bits.length % 8 !== 0) bits.push(0);
                const hdr = Buffer.alloc(bits.length >> 3);
                for (let i = 0; i < bits.length; i++) if (bits[i]) hdr[i >> 3] |= (1 << (i & 7));
                parts.push(hdr, pending.subarray(off, off + chunkLen));
                off += chunkLen;
              }
              if (parts.length > 0) {
                const out = nativeBufferConcat(parts);
                this.bytesRead += out.length;
                return out;
              }
            }
            return Buffer.alloc(0);
          }
          const pending = this._brChunks.length === 0 ? Buffer.alloc(0)
            : (this._brChunks.length === 1 ? this._brChunks[0] : nativeBufferConcat(this._brChunks));
          this._brChunks = [];
          if (this._brHeaderEmitted && !origBrotliCompressSync) {
            const parts = [];
            let off = 0;
            while (off < pending.length) {
              const chunkLen = Math.min(65535, pending.length - off);
              const bits = [];
              const pushBits = (val, n) => { for (let i = 0; i < n; i++) bits.push((val >> i) & 1); };
              pushBits(0, 1);
              pushBits(0, 2);
              pushBits(chunkLen - 1, 16);
              pushBits(1, 1);
              while (bits.length % 8 !== 0) bits.push(0);
              const hdr = Buffer.alloc(bits.length >> 3);
              for (let i = 0; i < bits.length; i++) if (bits[i]) hdr[i >> 3] |= (1 << (i & 7));
              parts.push(hdr, pending.subarray(off, off + chunkLen));
              off += chunkLen;
            }
            parts.push(Buffer.from([0x03]));
            const tail = nativeBufferConcat(parts);
            this.bytesRead += tail.length;
            return tail;
          }
          const out = zlib.brotliCompressSync(pending, Object.assign({}, this._brOpts, { info: false }));
          this.bytesRead += out.length;
          return out;
        } finally {
          if (this._handle && typeof this._handle.close === 'function') {
            this._handle.close();
          }
          if (typeof this.close === 'function') {
            this.close();
          }
        }
      };
      BrotliCompress.prototype._transform = function _transform(chunk, _enc, cb) {
        try {
          const b = snapshotBytes(chunk);
          this.bytesWritten += b.length;
          this._brChunks.push(b);
          if (b.length >= 512 * 1024) {
            setImmediate(cb);
            return;
          }
          cb();
        } catch (err) { cb(err); }
      };
      BrotliCompress.prototype._flush = function _flush(cb) {
        try {
          const pending = Buffer.concat(this._brChunks);
          this._brChunks = [];
          if (this._brHeaderEmitted && !origBrotliCompressSync) {
            const parts = [];
            let off = 0;
            while (off < pending.length) {
              const chunkLen = Math.min(65535, pending.length - off);
              const bits = [];
              const pushBits = (val, n) => { for (let i = 0; i < n; i++) bits.push((val >> i) & 1); };
              pushBits(0, 1); // ISLAST = 0
              pushBits(0, 2); // MNIBBLES = 4
              pushBits(chunkLen - 1, 16);
              pushBits(1, 1); // ISUNCOMPRESSED = 1
              while (bits.length % 8 !== 0) bits.push(0);
              const hdr = Buffer.alloc(bits.length >> 3);
              for (let i = 0; i < bits.length; i++) if (bits[i]) hdr[i >> 3] |= (1 << (i & 7));
              parts.push(hdr, pending.subarray(off, off + chunkLen));
              off += chunkLen;
            }
            parts.push(Buffer.from([0x03])); // ISLAST=1, ISLASTEMPTY=1
            const tail = Buffer.concat(parts);
            this.bytesRead += tail.length;
            this.push(tail);
            cb();
            return;
          }
          const out = zlib.brotliCompressSync(pending, Object.assign({}, this._brOpts, { info: false }));
          this.bytesRead += out.length;
          if (out.length > 0) this.push(out);
          cb();
        } catch (err) { cb(err); }
      };
      BrotliCompress.prototype.flush = function flush(_kind, cb) {
        if (typeof _kind === 'function') cb = _kind;
        if (!origBrotliCompressSync && this._brChunks.length > 0) {
          const pending = Buffer.concat(this._brChunks);
          this._brChunks = [];
          const parts = [];
          let off = 0;
          while (off < pending.length) {
            const chunkLen = Math.min(65535, pending.length - off);
            const bits = [];
            const pushBits = (val, n) => { for (let i = 0; i < n; i++) bits.push((val >> i) & 1); };
            if (!this._brHeaderEmitted) {
              this._brHeaderEmitted = true;
              pushBits(1, 1);
              pushBits(5, 3); // WBITS = 22 (standard default LGWIN=22)
            }
            pushBits(0, 1); // ISLAST = 0
            pushBits(0, 2); // MNIBBLES = 4
            pushBits(chunkLen - 1, 16);
            pushBits(1, 1); // ISUNCOMPRESSED = 1
            while (bits.length % 8 !== 0) bits.push(0);
            const hdr = Buffer.alloc(bits.length >> 3);
            for (let i = 0; i < bits.length; i++) if (bits[i]) hdr[i >> 3] |= (1 << (i & 7));
            parts.push(hdr, pending.subarray(off, off + chunkLen));
            off += chunkLen;
          }
          if (parts.length > 0) {
            const out = Buffer.concat(parts);
            this.bytesRead += out.length;
            this.push(out);
          }
        }
        if (typeof cb === 'function') queueMicrotask(cb);
      };
      BrotliCompress.prototype.reset = function reset() {
        this._brChunks = [];
        this._brHeaderEmitted = false;
        this.bytesWritten = 0;
        this.bytesRead = 0;
      };
      BrotliCompress.prototype.close = function close(cb) {
        this.destroy();
        if (typeof cb === 'function') queueMicrotask(cb);
      };

      function BrotliDecompress(opts) {
        if (!(this instanceof BrotliDecompress)) return new BrotliDecompress(opts);
        const o = validateBrotliOpts(opts);
        Transform.call(this, o.highWaterMark !== undefined ? { highWaterMark: o.highWaterMark } : undefined);
        this._brChunks = [];
        this._brOpts = o;
        this._brHeaderChecked = false;
        this._brDone = false;
        this._brPaused = null;
        this._closed = false;
        this._brChunkSize = (typeof o.chunkSize === 'number' && o.chunkSize >= 64) ? o.chunkSize : 16384;
        this._brMaxOut = typeof o.maxOutputLength === 'number' ? o.maxOutputLength : Infinity;
        this._brDecHandle = (!origBrotliDecompressSync && nativeBrotli && typeof nativeBrotli.decOpen === 'function')
          ? nativeBrotli.decOpen(packBrotliParams(o.params))
          : 0;
        if (this._brDecHandle === -1) {
          this._brDecHandle = 0;
          throw nodeErr('ERR_ZLIB_INITIALIZATION_FAILED', 'Initialization failed', Error);
        }
        this.bytesWritten = 0;
        this.bytesRead = 0;
        this._writeState = new Uint32Array(2);
        let brWriteInProgress = false;
        let brPendingClose = false;
        let brClosed = false;
        const selfBr = this;
        const closeNativeDec = () => {
          if (selfBr._brDecHandle > 0 && nativeBrotli && typeof nativeBrotli.decClose === 'function') {
            nativeBrotli.decClose(selfBr._brDecHandle);
            selfBr._brDecHandle = 0;
          }
        };
        this._closeNativeDec = closeNativeDec;
        this._handle = {
          __home_estimated_size: 1024,
          onerror: null,
          close() {
            closeNativeDec();
            if (brWriteInProgress) {
              brPendingClose = true;
              return;
            }
            brClosed = true;
          },
          write(_flush, inBuf, inOff, inLen, outBuf, outOff, outLen) {
            if (brClosed) return;
            brWriteInProgress = true;
            const h = this;
            setImmediate(() => {
              if (brClosed) {
                brWriteInProgress = false;
                return;
              }
              let err = null;
              try {
                const slice = inBuf ? Buffer.from(inBuf.buffer, (inBuf.byteOffset || 0) + (inOff || 0), inLen || 0) : Buffer.alloc(0);
                const out = zlib.brotliDecompressSync(slice, Object.assign({}, selfBr._brOpts, { info: false }));
                if (outBuf && out.length > 0) {
                  const n = Math.min(out.length, outLen || outBuf.byteLength);
                  out.copy(Buffer.from(outBuf.buffer, outBuf.byteOffset || 0, outBuf.byteLength), outOff || 0, 0, n);
                }
              } catch (e) {
                err = e;
              }
              brWriteInProgress = false;
              if (err && typeof h.onerror === 'function') {
                h.onerror(err.message || String(err), err.errno || -1, err.code);
              }
              if (brPendingClose && !brWriteInProgress) {
                brPendingClose = false;
                brClosed = true;
              }
            });
          },
        };
      }
      Object.setPrototypeOf(BrotliDecompress.prototype, Brotli.prototype);
      Object.setPrototypeOf(BrotliDecompress, Brotli);
      BrotliDecompress.prototype._brStepLoop = function _brStepLoop(u8, off, cb) {
        while (!this.destroyed && !this._brDone && this._brDecHandle > 0) {
          const res = nativeBrotli.decStep(this._brDecHandle, u8, off, this._brChunkSize);
          if (!res || res.byteLength < 5) {
            this._closeNativeDec();
            cb(makeBrotliErr('INVALID_METABLOCK'));
            return;
          }
          const status = res[0];
          const consumed = (res[1] | (res[2] << 8) | (res[3] << 16) | (res[4] << 24)) >>> 0;
          off += consumed;
          this.bytesWritten += consumed;
          const produced = res.byteLength - 5;
          if (produced > 0) {
            this.bytesRead += produced;
            if (this.bytesRead > this._brMaxOut) {
              this._closeNativeDec();
              cb(makeBrotliErr('EXCESS_OUTPUT', this._brMaxOut));
              return;
            }
          }
          if (status === 0) {
            this._closeNativeDec();
            cb(makeBrotliErr('INVALID_METABLOCK'));
            return;
          }
          let keepGoing = true;
          if (produced > 0) {
            keepGoing = this.push(Buffer.from(res.subarray(5)));
          }
          if (status === 1) {
            this._closeNativeDec();
            this._brDone = true;
            this.push(null);
            cb();
            return;
          }
          if (!keepGoing) {
            this._brPaused = { u8, off, cb };
            return;
          }
          if (status === 2 && off >= u8.byteLength) {
            cb();
            return;
          }
        }
        cb();
      };
      BrotliDecompress.prototype._read = function _read(n) {
        if (this._brPaused) {
          const p = this._brPaused;
          this._brPaused = null;
          this._brStepLoop(p.u8, p.off, p.cb);
          return;
        }
        if (Transform.prototype._read) Transform.prototype._read.call(this, n);
      };
      BrotliDecompress.prototype._transform = function _transform(chunk, _enc, cb) {
        if (this.destroyed || this._brDone) { cb(); return; }
        try {
          const b = snapshotBytes(chunk);
          if (this._brDecHandle > 0 && nativeBrotli && typeof nativeBrotli.decStep === 'function') {
            const u8 = new Uint8Array(b.buffer, b.byteOffset, b.byteLength);
            this._brStepLoop(u8, 0, cb);
            return;
          }
          this.bytesWritten += b.length;
          this._brChunks.push(b);
          if (!origBrotliDecompressSync) {
            const all = this._brChunks.length === 1 ? this._brChunks[0] : Buffer.concat(this._brChunks);
            if (all.length >= 1) {
              try {
                const decoded = brotliDecodeUncompressed(all, Object.assign({}, this._brOpts, { _returnConsumed: true }));
                this._brHeaderChecked = true;
                this._brDone = true;
                this._brChunks = [];
                this.bytesWritten = decoded.consumed;
                this.bytesRead = decoded.out.length;
                if (decoded.out.length > 0) this.push(decoded.out);
                this.push(null);
              } catch (e) {
                if (e && e.code !== 'ERR_BROTLI_DECODER_ERROR_UNREACHABLE') {
                  this._brHeaderChecked = true;
                  cb(e);
                  return;
                }
              }
            }
          }
          cb();
        } catch (err) { cb(err); }
      };
      BrotliDecompress.prototype._flush = function _flush(cb) {
        if (this.destroyed || this._brDone) {
          if (this._closeNativeDec) this._closeNativeDec();
          cb();
          return;
        }
        if (this._brDecHandle > 0 && nativeBrotli && typeof nativeBrotli.decStep === 'function') {
          const empty = new Uint8Array(0);
          while (!this.destroyed && !this._brDone && this._brDecHandle > 0) {
            const res = nativeBrotli.decStep(this._brDecHandle, empty, 0, this._brChunkSize);
            if (!res || res.byteLength < 5) {
              this._closeNativeDec();
              cb(makeBrotliErr('INVALID_METABLOCK'));
              return;
            }
            const status = res[0];
            const produced = res.byteLength - 5;
            if (produced > 0) {
              this.bytesRead += produced;
              if (this.bytesRead > this._brMaxOut) {
                this._closeNativeDec();
                cb(makeBrotliErr('EXCESS_OUTPUT', this._brMaxOut));
                return;
              }
              this.push(Buffer.from(res.subarray(5)));
            }
            if (status === 1) {
              this._closeNativeDec();
              this._brDone = true;
              cb();
              return;
            }
            if (status === 0) {
              this._closeNativeDec();
              cb(makeBrotliErr('INVALID_METABLOCK'));
              return;
            }
            if (status === 2) {
              this._closeNativeDec();
              cb(makeBrotliErr('UNEXPECTED_EOF'));
              return;
            }
          }
          if (this._closeNativeDec) this._closeNativeDec();
          cb();
          return;
        }
        try {
          const out = zlib.brotliDecompressSync(Buffer.concat(this._brChunks), Object.assign({}, this._brOpts, { info: false }));
          this._brChunks = [];
          this.bytesRead = out.length;
          if (out.length > 0) this.push(out);
          cb();
        } catch (err) { cb(err); }
      };
      BrotliDecompress.prototype.reset = function reset() {
        if (!this._handle || this._closed) {
          throw nodeErr('ERR_INVALID_STATE', 'zlib binding closed');
        }
        if (this._closeNativeDec) this._closeNativeDec();
        this._brChunks = [];
        this._brHeaderChecked = false;
        this._brDone = false;
        this._brPaused = null;
        this.bytesWritten = 0;
        this.bytesRead = 0;
        if (!origBrotliDecompressSync && nativeBrotli && typeof nativeBrotli.decOpen === 'function') {
          const h = nativeBrotli.decOpen(packBrotliParams(this._brOpts && this._brOpts.params));
          this._brDecHandle = h > 0 ? h : 0;
        }
      };
      BrotliDecompress.prototype.flush = function flush(_kind, cb) {
        if (typeof _kind === 'function') cb = _kind;
        if (typeof cb === 'function') queueMicrotask(cb);
      };
      BrotliDecompress.prototype._destroy = function _destroy(err, cb) {
        if (this._closeNativeDec) this._closeNativeDec();
        this._closed = true;
        this._handle = null;
        this._brChunks = [];
        this._brPaused = null;
        if (typeof cb === 'function') cb(err);
      };
      BrotliDecompress.prototype._processChunk = function _processChunk(chunk, flushFlag) {
        if (!this._handle || this._closed) {
          throw nodeErr('ERR_INVALID_STATE', 'zlib binding closed');
        }
        try {
          const b = snapshotBytes(chunk);
          const flag = flushFlag === undefined ? 2 : flushFlag;
          if (this._brDecHandle > 0 && nativeBrotli && typeof nativeBrotli.decStep === 'function') {
            if (this._brDone) return Buffer.alloc(0);
            const outParts = [];
            const stepBuf = (bufSlice, allowFinishEof) => {
              let localOff = 0;
              while (!this._brDone && this._brDecHandle > 0) {
                const res = nativeBrotli.decStep(this._brDecHandle, bufSlice, localOff, this._brChunkSize);
                if (!res || res.byteLength < 5) {
                  this._closeNativeDec();
                  throw makeBrotliErr('INVALID_METABLOCK');
                }
                const status = res[0];
                const consumed = (res[1] | (res[2] << 8) | (res[3] << 16) | (res[4] << 24)) >>> 0;
                localOff += consumed;
                this.bytesWritten += consumed;
                const produced = res.byteLength - 5;
                if (produced > 0) {
                  this.bytesRead += produced;
                  if (this.bytesRead > this._brMaxOut) {
                    this._closeNativeDec();
                    throw makeBrotliErr('EXCESS_OUTPUT', this._brMaxOut);
                  }
                  outParts.push(Buffer.from(res.subarray(5)));
                }
                if (status === 0) {
                  this._closeNativeDec();
                  throw makeBrotliErr('INVALID_METABLOCK');
                }
                if (status === 1) {
                  this._closeNativeDec();
                  this._brDone = true;
                  return;
                }
                if (status === 2 && localOff >= bufSlice.byteLength) {
                  if (allowFinishEof) {
                    this._closeNativeDec();
                    throw makeBrotliErr('UNEXPECTED_EOF');
                  }
                  return;
                }
              }
            };
            if (b.byteLength > 0) {
              stepBuf(new Uint8Array(b.buffer, b.byteOffset, b.byteLength), false);
            }
            if (flag === 2 && !this._brDone) {
              stepBuf(new Uint8Array(0), true);
            }
            return outParts.length === 0 ? Buffer.alloc(0)
              : (outParts.length === 1 ? outParts[0] : nativeBufferConcat(outParts));
          }
          this.bytesWritten += b.byteLength;
          if (b.byteLength > 0) this._brChunks.push(b);
          if (flag !== 2) return Buffer.alloc(0);
          if (this._brDone) {
            this._brChunks = [];
            return Buffer.alloc(0);
          }
          const all = this._brChunks.length === 0 ? Buffer.alloc(0)
            : (this._brChunks.length === 1 ? this._brChunks[0] : nativeBufferConcat(this._brChunks));
          this._brChunks = [];
          const out = zlib.brotliDecompressSync(all, Object.assign({}, this._brOpts, { info: false }));
          this._brDone = true;
          this.bytesRead += out.length;
          return out;
        } finally {
          if (this._handle && typeof this._handle.close === 'function') {
            this._handle.close();
          }
          if (typeof this.close === 'function') {
            this.close();
          }
        }
      };
      BrotliDecompress.prototype.close = function close(cb) {
        if (this._closeNativeDec) this._closeNativeDec();
        this.destroy();
        if (typeof cb === 'function') queueMicrotask(cb);
      };
      zlib.BrotliCompress = BrotliCompress;
      zlib.BrotliDecompress = BrotliDecompress;
      zlib.createBrotliCompress = (opts) => new BrotliCompress(opts);
      zlib.createBrotliDecompress = (opts) => new BrotliDecompress(opts);
      if (builtins['node:zlib'] && builtins['node:zlib'] !== zlib) {
        builtins['node:zlib'].BrotliCompress = BrotliCompress;
        builtins['node:zlib'].BrotliDecompress = BrotliDecompress;
        builtins['node:zlib'].createBrotliCompress = zlib.createBrotliCompress;
        builtins['node:zlib'].createBrotliDecompress = zlib.createBrotliDecompress;
      }
    }
    const brotliConsts = {
      BROTLI_OPERATION_PROCESS: 0,
      BROTLI_OPERATION_FLUSH: 1,
      BROTLI_OPERATION_FINISH: 2,
      BROTLI_OPERATION_EMIT_METADATA: 3,
      BROTLI_DECODER_RESULT_ERROR: 0,
      BROTLI_DECODER_RESULT_SUCCESS: 1,
      BROTLI_DECODER_RESULT_NEEDS_MORE_INPUT: 2,
      BROTLI_DECODER_RESULT_NEEDS_MORE_OUTPUT: 3,
      BROTLI_DECODER_ERROR_FORMAT_EXUBERANT_NIBBLE: -1,
      BROTLI_DECODER_ERROR_FORMAT_WINDOW_BITS: -10,
    };
    if (!zlib.constants) {
      zlib.constants = brotliConsts;
    } else if (!Object.isFrozen(zlib.constants)) {
      Object.assign(zlib.constants, brotliConsts);
    } else {
      try { zlib.constants = Object.freeze(Object.assign({}, zlib.constants, brotliConsts)); } catch {}
    }

    // Node v26 PKZIP Archive API (ZipEntry, ZipFile, ZipBuffer, createZipArchiveSync/Async, zipFiles, maxZipContentSize)
    if (typeof zlib.ZipBuffer !== 'function') {
      let maxZipContentSize = 268435456; // 256 MiB
      function getMaxZipContentSize() { return maxZipContentSize; }
      function setMaxZipContentSize(size) {
        if (typeof size !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "size" argument must be of type number. Received type ${typeof size}`, TypeError);
        }
        if (!Number.isInteger(size) || size < 0 || size > Number.MAX_SAFE_INTEGER) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "size" is out of range. Received ${size}`, RangeError);
        }
        maxZipContentSize = size;
      }

      class ZipEntry {
        constructor(meta, rawData) {
          this.name = meta.name;
          this.nameBuffer = Buffer.from(meta.name, 'utf8');
          this.comment = meta.comment || '';
          this.size = meta.size;
          this.compressedSize = meta.compressedSize;
          this.crc32 = meta.crc32;
          this.compressionMethod = meta.compressionMethod;
          this.method = meta.compressionMethod;
          this.compressed = meta.compressionMethod !== 0;
          this.flags = meta.flags || 0x0800;
          this.mode = meta.mode || 0o644;
          this.modified = meta.modified || new Date(0);
          this.isDirectory = meta.name.endsWith('/');
          this.isSymlink = Boolean(meta.isSymlink);
          this.isFile = !this.isDirectory && !this.isSymlink;
          this.rawContent = rawData;
          this._raw = rawData;
        }
        static createSync(name, data, options = {}) {
          const raw = data === undefined || data === null
            ? Buffer.alloc(0)
            : (Buffer.isBuffer(data) ? data : (typeof data === 'string' ? Buffer.from(data, 'utf8') : Buffer.from(data)));
          const crc = typeof zlib.crc32 === 'function' ? (zlib.crc32(raw) >>> 0) : 0;
          const compress = !(options && options.compress === false);
          const comp = compress && raw.length > 0 ? zlib.deflateRawSync(raw) : raw;
          const useDeflate = compress && raw.length > 0 && comp.length < raw.length;
          const payload = useDeflate ? comp : raw;
          return new ZipEntry({
            name: String(name),
            size: raw.length,
            compressedSize: payload.length,
            crc32: crc,
            compressionMethod: useDeflate ? 8 : 0,
            comment: options && options.comment ? String(options.comment) : '',
            mode: options && typeof options.mode === 'number' ? options.mode : 0o644,
          }, payload);
        }
        static async create(name, data, options = {}) {
          return ZipEntry.createSync(name, data, options);
        }
        contentSync() {
          if (this.isDirectory) return Buffer.alloc(0);
          if (this.size > maxZipContentSize) {
            throw nodeErr('ERR_BUFFER_TOO_LARGE', `Zip entry size ${this.size} exceeds maxZipContentSize ${maxZipContentSize}`, RangeError);
          }
          if (this.compressionMethod === 0) return Buffer.from(this._raw);
          if (this.compressionMethod === 8) return zlib.inflateRawSync(this._raw);
          throw new Error(`Unsupported ZIP compression method: ${this.compressionMethod}`);
        }
        async content() { return this.contentSync(); }
        readSync() { return this.contentSync(); }
        async read() { return this.contentSync(); }
        text() { return this.content().then((b) => b.toString('utf8')); }
      }

      function parseZipBuffer(buf) {
        const b = Buffer.isBuffer(buf) ? buf : Buffer.from(buf);
        let eocd = -1;
        for (let i = b.length - 22; i >= Math.max(0, b.length - 65557); i--) {
          if (b.readUInt32LE(i) === 0x06054b50) { eocd = i; break; }
        }
        if (eocd === -1) throw new Error('Invalid ZIP archive: End of Central Directory not found');
        const entryCount = b.readUInt16LE(eocd + 10);
        let cdOff = b.readUInt32LE(eocd + 16);
        const entries = [];
        for (let i = 0; i < entryCount; i++) {
          if (cdOff + 46 > b.length || b.readUInt32LE(cdOff) !== 0x02014b50) {
            throw new Error('Invalid ZIP archive: corrupt Central Directory header');
          }
          const method = b.readUInt16LE(cdOff + 10);
          const crc = b.readUInt32LE(cdOff + 16);
          const compSize = b.readUInt32LE(cdOff + 20);
          const uncompSize = b.readUInt32LE(cdOff + 24);
          const nameLen = b.readUInt16LE(cdOff + 28);
          const extraLen = b.readUInt16LE(cdOff + 30);
          const commentLen = b.readUInt16LE(cdOff + 32);
          const localOff = b.readUInt32LE(cdOff + 42);
          const name = b.subarray(cdOff + 46, cdOff + 46 + nameLen).toString('utf8');
          cdOff += 46 + nameLen + extraLen + commentLen;
          if (localOff + 30 > b.length || b.readUInt32LE(localOff) !== 0x04034b50) {
            throw new Error('Invalid ZIP archive: corrupt Local File Header');
          }
          const lNameLen = b.readUInt16LE(localOff + 26);
          const lExtraLen = b.readUInt16LE(localOff + 28);
          const dataStart = localOff + 30 + lNameLen + lExtraLen;
          const rawData = b.subarray(dataStart, dataStart + compSize);
          entries.push(new ZipEntry({ name, size: uncompSize, compressedSize: compSize, crc32: crc, compressionMethod: method }, rawData));
        }
        return entries;
      }

      function buildZipBuffer(entriesInput, options = {}) {
        const compress = !(options && options.compress === false);
        const localParts = [];
        const cdParts = [];
        let offset = 0;
        const list = Array.isArray(entriesInput)
          ? entriesInput
          : Object.entries(entriesInput || {}).map(([name, data]) => ({ name, data }));
        for (let i = 0; i < list.length; i++) {
          const item = list[i];
          const name = String(item.name);
          const nameBuf = Buffer.from(name, 'utf8');
          const raw = item.data === undefined || item.data === null
            ? Buffer.alloc(0)
            : (Buffer.isBuffer(item.data) ? item.data : (typeof item.data === 'string' ? Buffer.from(item.data, 'utf8') : Buffer.from(item.data)));
          const crc = typeof zlib.crc32 === 'function' ? (zlib.crc32(raw) >>> 0) : 0;
          const comp = compress && raw.length > 0 ? zlib.deflateRawSync(raw) : raw;
          const useDeflate = compress && raw.length > 0 && comp.length < raw.length;
          const payload = useDeflate ? comp : raw;
          const method = useDeflate ? 8 : 0;

          const lfh = Buffer.alloc(30);
          lfh.writeUInt32LE(0x04034b50, 0);
          lfh.writeUInt16LE(20, 4);
          lfh.writeUInt16LE(0x0800, 6);
          lfh.writeUInt16LE(method, 8);
          lfh.writeUInt32LE(crc, 14);
          lfh.writeUInt32LE(payload.length, 18);
          lfh.writeUInt32LE(raw.length, 22);
          lfh.writeUInt16LE(nameBuf.length, 26);
          localParts.push(lfh, nameBuf, payload);

          const cdh = Buffer.alloc(46);
          cdh.writeUInt32LE(0x02014b50, 0);
          cdh.writeUInt16LE(20, 4);
          cdh.writeUInt16LE(20, 6);
          cdh.writeUInt16LE(0x0800, 8);
          cdh.writeUInt16LE(method, 10);
          cdh.writeUInt32LE(crc, 16);
          cdh.writeUInt32LE(payload.length, 20);
          cdh.writeUInt32LE(raw.length, 24);
          cdh.writeUInt16LE(nameBuf.length, 28);
          cdh.writeUInt32LE(offset, 42);
          cdParts.push(cdh, nameBuf);

          offset += lfh.length + nameBuf.length + payload.length;
        }
        const cdBuf = Buffer.concat(cdParts);
        const eocd = Buffer.alloc(22);
        eocd.writeUInt32LE(0x06054b50, 0);
        eocd.writeUInt16LE(list.length, 8);
        eocd.writeUInt16LE(list.length, 10);
        eocd.writeUInt32LE(cdBuf.length, 12);
        eocd.writeUInt32LE(offset, 16);
        return Buffer.concat([...localParts, cdBuf, eocd]);
      }

      class ZipBuffer {
        constructor(buffer) {
          this._entries = parseZipBuffer(buffer);
          this._byName = new Map(this._entries.map((e) => [e.name, e]));
        }
        get entryCount() { return this._entries.length; }
        entries() { return this._entries.slice(); }
        getEntry(name) { return this._byName.get(String(name)); }
        readEntrySync(name) {
          const entry = this.getEntry(name);
          if (!entry) throw nodeErr('ENOENT', `ZIP entry not found: ${name}`);
          return entry.contentSync();
        }
        async readEntry(name) { return this.readEntrySync(name); }
        [Symbol.iterator]() { return this._entries[Symbol.iterator](); }
        close() {}
      }

      class ZipFile extends ZipBuffer {
        constructor(filePath) {
          const fsApi = builtins.fs;
          if (!fsApi) throw new Error('fs module unavailable');
          super(fsApi.readFileSync(filePath));
          this.path = String(filePath);
        }
        static openSync(filePath) { return new ZipFile(filePath); }
        static async open(filePath) { return new ZipFile(filePath); }
      }

      function createZipArchiveSync(entries, options) {
        return buildZipBuffer(entries, options);
      }
      async function createZipArchive(entries, options) {
        return buildZipBuffer(entries, options);
      }
      async function zipFiles(files, destPath, options) {
        const fsApi = builtins.fs;
        const pathApi = builtins.path;
        const list = [];
        for (const f of Array.isArray(files) ? files : [files]) {
          const fp = String(f);
          const name = pathApi ? pathApi.basename(fp) : fp;
          list.push({ name, data: fsApi.readFileSync(fp) });
        }
        const zipBuf = buildZipBuffer(list, options);
        if (destPath !== undefined && fsApi) fsApi.writeFileSync(destPath, zipBuf);
        return zipBuf;
      }

      const zipExports = {
        ZipEntry, ZipFile, ZipBuffer,
        createZipArchive, createZipArchiveSync, zipFiles,
        getMaxZipContentSize, setMaxZipContentSize,
      };
      Object.assign(zlib, zipExports);
      if (builtins['node:zlib'] && builtins['node:zlib'] !== zlib) {
        Object.assign(builtins['node:zlib'], zipExports);
      }
    }
  }

};
