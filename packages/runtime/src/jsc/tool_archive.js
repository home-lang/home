// Bun.Archive: tar archives, optionally gzipped, built and read in memory.
// Written after Bun's src/runtime/api/Archive.zig; what libarchive decides there
// (names in headers, pax and GNU extensions, sparse files) follows Bun 1.4.4.
globalThis.__home_tool_archive_factory = function(host) {
  'use strict';
  const { fs, path, zlib, Buffer, Blob, File, Glob, blobBytes, formatSize, isAnyArrayBuffer } = host;
  const BLOCK = 512;
  const RECORD = 10240;

  const invalid = message => { throw Object.assign(new TypeError(message), { code: 'ERR_INVALID_ARG_TYPE' }); };
  const EXPECTED = 'Expected an object, Blob, TypedArray, or ArrayBuffer';

  // ---- Writing ----
  function header(name, prefix, size, seconds, type) {
    const block = Buffer.alloc(BLOCK);
    const octal = (value, digits) => value.toString(8).padStart(digits, '0');
    block.write(name, 0, 100, 'latin1');
    block.write('000644 \0', 100);
    block.write('000000 \0', 108);
    block.write('000000 \0', 116);
    block.write(`${octal(size, 11)} `, 124);
    block.write(`${octal(seconds, 11)} `, 136);
    block.write('        ', 148);
    block.write(type, 156);
    block.write('ustar\x0000', 257, 'latin1');
    block.write('000000 \0', 329);
    block.write('000000 \0', 337);
    block.write(prefix, 345, 155, 'latin1');
    let sum = 0;
    for (const byte of block) sum += byte;
    block.write(`${octal(sum, 6)}\0 `, 148);
    return block;
  }
  function paxRecord(key, value) {
    const tail = ` ${key}=${value}\n`;
    const length = Buffer.byteLength(tail);
    let total = length + 1;
    while (String(total).length + length !== total) total = length + String(total).length;
    return total + tail;
  }
  // Names below are latin1 strings of UTF-8 bytes, since the fields are measured in bytes.
  /** Where a name splits into ustar's prefix and name fields, or undefined when it does not fit. */
  function splitName(name) {
    if (name.length <= 100) return ['', name];
    const slash = name.indexOf('/', name.length - 101);
    return slash > 0 && slash <= 155 && slash < name.length - 1 ? [name.slice(0, slash), name.slice(slash + 1)] : undefined;
  }
  /** libarchive's stand-in for a name that needs a pax record: what fits of each part, in order. */
  function shortened(name, inserted = '') {
    if (name.length < 100 && inserted === '') return name;
    const trimmed = name.replace(/(?:\/|\/\.)+$/, '');
    const ending = trimmed === name ? '' : '/';
    const start = trimmed.lastIndexOf('/') + 1;
    let room = 98 - ending.length - (inserted === '' ? 0 : inserted.length + 1);
    const file = trimmed.slice(start, start + room);
    room -= file.length;
    const upTo = (from, limit) => (from + limit >= start ? start : Math.max(from, name.lastIndexOf('/', from + limit) + 1));
    const prefixEnd = upTo(0, 155);
    return name.slice(0, prefixEnd) + name.slice(prefixEnd, upTo(prefixEnd, room)) + inserted + file + ending;
  }
  function pushData(chunks, data) {
    chunks.push(data);
    const rest = data.length % BLOCK;
    if (rest) chunks.push(Buffer.alloc(BLOCK - rest));
  }
  function build(entries) {
    const seconds = Math.floor(Date.now() / 1000);
    const chunks = [];
    for (const [name, value] of Object.entries(entries)) {
      if (name === '') continue;
      const data = bytesOf(value) || Buffer.from(String(value));
      const bytes = Buffer.from(name).toString('latin1');
      const plain = bytes === name && !/[\x80-\xff]/.test(name);
      const split = splitName(bytes);
      let extended = '';
      if (!plain) extended += paxRecord('hdrcharset', 'BINARY');
      if (!plain || !split) extended += paxRecord('path', name);
      if (extended !== '') {
        const records = Buffer.from(extended);
        const [prefix, short] = splitName(shortened(bytes.replace(/\/+$/, ''), 'PaxHeader/'));
        chunks.push(header(short, prefix, records.length, seconds, 'x'));
        pushData(chunks, records);
      }
      const [prefix, short] = split || splitName(shortened(bytes));
      chunks.push(header(short, prefix, data.length, seconds, '0'));
      if (data.length > 0) pushData(chunks, data);
    }
    const length = chunks.reduce((sum, chunk) => sum + chunk.length, 0) + 2 * BLOCK;
    chunks.push(Buffer.alloc(Math.ceil(length / RECORD) * RECORD - length + 2 * BLOCK));
    return Buffer.concat(chunks);
  }

  // ---- Reading ----
  const field = (block, start, length) => {
    const end = block.indexOf(0, start);
    return block.toString('utf8', start, end < 0 || end > start + length ? start + length : end);
  };
  function number(block, start, length) {
    if (block[start] & 0x80) { // GNU's base-256 form, for values octal digits cannot hold.
      let value = block[start] & 0x3f;
      for (let i = start + 1; i < start + length; i++) value = value * 256 + block[i];
      return value;
    }
    return parseInt(field(block, start, length).trim(), 8) || 0;
  }
  function checksumMatches(block) {
    let unsigned = 0;
    let signed = 0;
    for (let i = 0; i < BLOCK; i++) {
      const byte = i >= 148 && i < 156 ? 32 : block[i];
      unsigned += byte;
      signed += byte > 127 ? byte - 256 : byte;
    }
    const expected = number(block, 148, 8);
    return expected === unsigned || expected === signed;
  }
  function parsePax(data) {
    const values = new Map();
    const sparse = [];
    for (let at = 0; at < data.length;) {
      const space = data.indexOf(32, at);
      const length = space < 0 ? NaN : Number(data.toString('latin1', at, space));
      if (!(length > space - at) || at + length > data.length) break;
      const equals = data.indexOf(61, space);
      const key = data.toString('utf8', space + 1, equals);
      const value = data.toString('utf8', equals + 1, at + length - 1);
      if (key === 'GNU.sparse.offset' || key === 'GNU.sparse.numbytes') sparse.push(Number(value));
      values.set(key, value);
      at += length;
    }
    if (sparse.length > 0) values.set('GNU.sparse.map', sparse.join());
    return values;
  }
  /** Puts a sparse file's stored pieces back where they belong. */
  function expand(data, map, size) {
    const full = Buffer.alloc(size);
    let at = 0;
    for (let i = 0; i + 1 < map.length; i += 2) {
      data.copy(full, map[i], at, at + map[i + 1]);
      at += map[i + 1];
    }
    return full;
  }
  class Truncated extends Error {}
  function* entriesOf(source) {
    let data = source;
    if (data[0] === 0x1f && data[1] === 0x8b) {
      try { data = zlib.gunzipSync(data); }
      catch (error) { throw new Error(error.code === 'Z_BUF_ERROR' ? 'truncated gzip input' : 'gzip decompression failed'); }
    }
    const first = data.subarray(0, BLOCK);
    if (first.length < BLOCK || (first.some(byte => byte !== 0) && !checksumMatches(first))) throw new Error('Unrecognized archive format');
    let own = new Map();
    let longName;
    let longLink;
    for (let at = 0; at + BLOCK <= data.length;) {
      const block = data.subarray(at, at + BLOCK);
      at += BLOCK;
      if (block.every(byte => byte === 0)) continue; // Archives may be concatenated.
      if (!checksumMatches(block)) return;
      const type = block[156] === 0 ? '0' : String.fromCharCode(block[156]);
      const extra = key => own.get(key);
      const stored = extra('size') === undefined || 'xgLK'.includes(type) ? number(block, 124, 12) : Number(extra('size'));
      let start = at;
      const map = [];
      let realSize;
      if (type === 'S') { // GNU's own sparse header, continued in further blocks.
        const read = (from, base, count) => {
          for (let i = 0; i < count && from[base + i * 24] !== 0; i++) map.push(number(from, base + i * 24, 12), number(from, base + i * 24 + 12, 12));
        };
        read(block, 386, 4);
        realSize = number(block, 483, 12);
        for (let more = block[482]; more && start + BLOCK <= data.length; start += BLOCK) {
          const next = data.subarray(start, start + BLOCK);
          read(next, 0, 21);
          more = next[504];
        }
      }
      let body = data.subarray(start, start + stored);
      const complete = body.length === stored;
      at = start + Math.ceil(stored / BLOCK) * BLOCK;
      if ('xgLK'.includes(type)) {
        if (!complete) return;
        if (type === 'x') own = parsePax(body);
        else if (type === 'L') longName = field(Buffer.concat([body, Buffer.alloc(1)]), 0, body.length + 1);
        else if (type === 'K') longLink = field(Buffer.concat([body, Buffer.alloc(1)]), 0, body.length + 1);
        continue;
      }
      const gnu = field(block, 257, 8).startsWith('ustar  ');
      const prefix = !gnu && field(block, 257, 6) === 'ustar' ? field(block, 345, 155) : '';
      const name = extra('GNU.sparse.name') ?? extra('path') ?? longName ?? (prefix ? `${prefix}/${field(block, 0, 100)}` : field(block, 0, 100));
      const link = extra('linkpath') ?? longLink ?? field(block, 157, 100);
      if (complete && extra('GNU.sparse.major') === '1') { // The map comes first, in its own blocks.
        let offset = 0;
        const line = () => {
          const end = body.indexOf(10, offset);
          const value = Number(body.toString('latin1', offset, end));
          offset = end + 1;
          return value;
        };
        for (let count = line() * 2; count > 0; count--) map.push(line());
        body = body.subarray(Math.ceil(offset / BLOCK) * BLOCK);
        realSize = Number(extra('GNU.sparse.realsize'));
      } else if (extra('GNU.sparse.map') !== undefined) {
        map.push(...extra('GNU.sparse.map').split(',').map(Number));
        realSize = Number(extra('GNU.sparse.size'));
      }
      const kind = type === '5' || ('07S'.includes(type) && name.endsWith('/')) ? 'directory' : '07S'.includes(type) ? 'file' : type === '2' ? 'link' : 'other';
      yield {
        kind,
        name,
        link,
        mode: number(block, 100, 8),
        seconds: extra('mtime') === undefined ? number(block, 136, 12) : Math.floor(Number(extra('mtime'))),
        read() {
          if (!complete) throw new Truncated('Truncated tar archive detected while reading data');
          return realSize === undefined ? body : expand(body, map, realSize);
        },
      };
      own = new Map();
      longName = longLink = undefined;
    }
  }

  // ---- Patterns ----
  function patternsOf(value, method) {
    if (typeof value === 'string') return value === '' ? undefined : [value];
    if (!Array.isArray(value)) invalid(`Archive.${method}: glob must be a string or array of strings`);
    if (value.some(each => typeof each !== 'string')) invalid(`Archive.${method}: glob array must contain only strings`);
    const patterns = value.filter(each => each !== '');
    return patterns.length > 0 ? patterns : undefined;
  }
  /** At least one positive pattern has to match, if there are any, and no negative one. */
  function filterFor(patterns) {
    if (!patterns) return () => true;
    const compile = list => list.map(each => new Glob(each));
    const wanted = compile(patterns.filter(each => each[0] !== '!'));
    const refused = compile(patterns.filter(each => each[0] === '!' && each.length > 1).map(each => each.slice(1)));
    return name => !refused.some(glob => glob.match(name)) && (wanted.length === 0 || wanted.some(glob => glob.match(name)));
  }

  // ---- Extracting ----
  /** The path inside the root, with every way out of it removed. */
  function inside(name) {
    const parts = [];
    for (const part of name.split(process.platform === 'win32' ? /[\\/]/ : '/')) {
      if (part === '..') parts.pop();
      else if (part !== '' && part !== '.') parts.push(part);
    }
    return parts.join('/');
  }
  function linkStaysInside(name, target) {
    if (path.isAbsolute(target)) return false;
    const resolved = path.posix.normalize(path.posix.join(path.posix.dirname(name), target));
    return resolved !== '..' && !resolved.startsWith('../');
  }
  function extractTo(source, root, patterns) {
    const selected = filterFor(patterns);
    const links = new Set();
    let count = 0;
    let opened = false;
    const makeParents = name => {
      // Never write through a link the archive itself made.
      const parts = name.split('/').slice(0, -1);
      for (let i = 1; i <= parts.length; i++) {
        const parent = parts.slice(0, i).join('/');
        if (links.delete(parent)) fs.unlinkSync(path.join(root, parent));
      }
      if (parts.length > 0) fs.mkdirSync(path.join(root, ...parts), { recursive: true });
    };
    const entries = entriesOf(source);
    for (const entry of entries) {
      if (!opened) {
        fs.mkdirSync(root, { recursive: true });
        opened = true;
      }
      const name = inside(entry.name);
      if (name === '' || !selected(entry.name)) continue;
      const target = path.join(root, name);
      try {
        if (entry.kind === 'directory') {
          makeParents(`${name}/`);
        } else if (entry.kind === 'file') {
          const data = entry.read();
          makeParents(name);
          if (links.delete(name)) fs.unlinkSync(target);
          fs.writeFileSync(target, data, { mode: entry.mode & 0o777 || 0o644 });
        } else if (entry.kind === 'link' && linkStaysInside(name, entry.link)) {
          makeParents(name);
          fs.symlinkSync(entry.link, target);
          links.add(name);
        } else if (patterns) {
          continue;
        }
      } catch (error) {
        if (error instanceof Truncated || !['ENAMETOOLONG', 'EACCES', 'EPERM', 'EEXIST', 'ENOTDIR', 'EISDIR'].includes(error.code)) throw error;
        // One entry the disk refuses does not stop the others.
        continue;
      }
      count++;
    }
    if (!opened) fs.mkdirSync(root, { recursive: true });
    return count;
  }

  // ---- Bun.Archive ----
  function bytesOf(value) {
    if (value instanceof Blob) return Buffer.from(blobBytes(value));
    if (ArrayBuffer.isView(value)) return Buffer.from(value.buffer, value.byteOffset, value.byteLength);
    if (isAnyArrayBuffer(value)) return Buffer.from(value);
    return undefined;
  }
  function compressionOf(options) {
    if (options === undefined || options === null) return undefined;
    if (typeof options !== 'object') invalid('Archive: options must be an object');
    const { compress, level } = options;
    if (!compress) return undefined;
    if (typeof compress !== 'string') invalid('Archive: compress option must be a string');
    if (compress !== 'gzip') invalid('Archive: compress option must be "gzip"');
    if (level === undefined || level === null) return { level: 6 };
    if (typeof level !== 'number') invalid('Archive: level must be a number');
    if (!(level >= 1 && level <= 12)) invalid('Archive: level must be between 1 and 12');
    return { level: Math.trunc(level) };
  }
  // zlib stops at 9; Bun's libdeflate levels above it only trade time for a little size.
  const compressed = (data, compression) => {
    if (!compression) return data;
    const packed = zlib.gzipSync(data, { level: Math.min(compression.level, 9) });
    packed[9] = 0xff; // The unknown operating system, so output does not depend on the host.
    return packed;
  };
  const contents = new WeakMap();
  const contentsOf = (value, expected) => bytesOf(value) || (value !== null && typeof value === 'object' ? build(value) : invalid(expected));

  class Archive {
    constructor(data, options) {
      const compression = data === undefined || data === null ? undefined : compressionOf(options);
      contents.set(this, { data: Buffer.from(contentsOf(data, EXPECTED)), compression });
    }
    async blob() {
      const { data, compression } = contents.get(this);
      return new Blob([compressed(data, compression)]);
    }
    async bytes() {
      const { data, compression } = contents.get(this);
      return new Uint8Array(compressed(data, compression));
    }
    extract(directory, options) {
      if (typeof directory !== 'string') invalid('Archive.extract requires a path argument');
      let patterns;
      if (options !== undefined && options !== null) {
        if (typeof options !== 'object') invalid('Archive.extract: second argument must be an options object');
        if (options.glob !== undefined && options.glob !== null) patterns = patternsOf(options.glob, 'extract');
      }
      const { data } = contents.get(this);
      const root = path.resolve(directory);
      return Promise.resolve().then(() => {
        try { return extractTo(data, root, patterns); }
        catch (cause) { throw new Error('ReadError', { cause }); }
      });
    }
    files() {
      const glob = arguments[0];
      const selected = filterFor(glob === undefined || glob === null ? undefined : patternsOf(glob, 'files'));
      const { data } = contents.get(this);
      return Promise.resolve().then(() => {
        const files = new Map();
        for (const entry of entriesOf(data)) {
          if (entry.kind === 'file' && selected(entry.name)) files.set(entry.name, new File([entry.read()], entry.name, { lastModified: entry.seconds * 1000 }));
        }
        return files;
      });
    }
    static write(file, data) {
      const options = arguments[2];
      if (typeof file !== 'string') invalid('Archive.write: first argument must be a string path');
      let compression = compressionOf(options);
      const archive = contents.get(data);
      if (archive) compression = compression || archive.compression;
      const bytes = compressed(archive ? archive.data : contentsOf(data, 'Expected an object, Blob, TypedArray, ArrayBuffer, or Archive'), compression);
      return fs.promises.writeFile(file, bytes);
    }
  }
  for (const name of ['blob', 'bytes', 'extract', 'files']) Object.defineProperty(Archive.prototype, name, { enumerable: true });
  Object.defineProperty(Archive, 'length', { value: 0, configurable: true });
  Object.defineProperty(Archive.prototype, Symbol.toStringTag, { value: 'Archive', configurable: true });
  Object.defineProperty(Archive.prototype, Symbol.for('nodejs.util.inspect.custom'), {
    configurable: true,
    writable: true,
    value() {
      const { data } = contents.get(this);
      let files = 0;
      try { for (const entry of entriesOf(data)) if (entry.kind === 'file') files++; }
      catch { /* Not an archive after all: no files. */ }
      return `Archive (${formatSize(data.length)}) {\n  files: ${files}\n}`;
    },
  });
  /** Bun.write stores an archive as it is, uncompressed. */
  const archiveBytes = value => { const archive = contents.get(value); return archive && archive.data; };
  return { Archive, archiveBytes };
};
