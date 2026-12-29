// Lazy-loaded node:v8 extensions (heap snapshots, heap statistics, startupSnapshot, Serializer/Deserializer).
globalThis.__home_tool_init_v8_ext = function(deps) {
  'use strict';
  const { builtins, Buffer, Readable, nodeErr } = deps;
  if (builtins.v8) {
    const v8Mod = builtins.v8;
    const buildHeapSnapshotJson = () => {
      const strings = [''];
      const stringMap = new Map([['', 0]]);
      const intern = (s) => {
        const str = String(s);
        let idx = stringMap.get(str);
        if (idx === undefined) {
          idx = strings.length;
          strings.push(str);
          stringMap.set(str, idx);
        }
        return idx;
      };
      const nodes = [];
      const edges = [];
      const visited = new Map();
      const pending = [];
      const MAX_NODES = 256;
      const nodeTypeIndex = (val) => {
        if (Array.isArray(val)) return 1;
        if (typeof val === 'string') return 2;
        if (typeof val === 'function') return 5;
        if (val instanceof RegExp) return 6;
        if (typeof val === 'number') return 7;
        if (typeof val === 'symbol') return 12;
        if (typeof val === 'bigint') return 13;
        return 3;
      };
      const addNode = (typeIdx, name, selfSize) => {
        const idx = nodes.length / 7;
        nodes.push(typeIdx, intern(name), idx + 1, selfSize, 0, 0, 0);
        return idx;
      };
      const rootIdx = addNode(9, '(GC roots)', 0);
      const mem = (globalThis.process && typeof globalThis.process.memoryUsage === 'function') ? globalThis.process.memoryUsage() : { heapUsed: 0 };
      const globalIdx = addNode(3, 'globalThis', Math.max(64, Math.floor((mem.heapUsed || 0) * 0.1)));
      visited.set(globalThis, globalIdx);
      pending.push([globalThis, globalIdx]);

      const rootEdges = [[2, intern('globalThis'), globalIdx * 7]];
      const nodeEdges = new Map([[rootIdx, rootEdges], [globalIdx, []]]);

      while (pending.length > 0 && (nodes.length / 7) < MAX_NODES) {
        const [obj, objIdx] = pending.shift();
        const edgeList = nodeEdges.get(objIdx);
        let keys;
        try { keys = Object.getOwnPropertyNames(obj); } catch { continue; }
        for (let i = 0; i < keys.length && (nodes.length / 7) < MAX_NODES; i++) {
          const k = keys[i];
          let v;
          try { v = obj[k]; } catch { continue; }
          if (v === null || v === undefined) continue;
          const t = typeof v;
          if (t !== 'object' && t !== 'function') continue;
          let childIdx = visited.get(v);
          if (childIdx === undefined) {
            const name = (t === 'function' && v.name) ? v.name : ((v.constructor && v.constructor.name) || 'Object');
            const size = ArrayBuffer.isView(v) ? (64 + v.byteLength) : (v instanceof ArrayBuffer ? (32 + v.byteLength) : 64);
            childIdx = addNode(nodeTypeIndex(v), name, size);
            visited.set(v, childIdx);
            nodeEdges.set(childIdx, []);
            if (pending.length < MAX_NODES) pending.push([v, childIdx]);
          }
          edgeList.push([2, intern(k), childIdx * 7]);
        }
      }
      const totalNodes = nodes.length / 7;
      for (let i = 0; i < totalNodes; i++) {
        const list = nodeEdges.get(i) || [];
        nodes[i * 7 + 4] = list.length;
        for (let j = 0; j < list.length; j++) {
          edges.push(list[j][0], list[j][1], list[j][2]);
        }
      }
      return JSON.stringify({
        snapshot: {
          meta: {
            node_fields: ['type', 'name', 'id', 'self_size', 'edge_count', 'trace_node_id', 'detachedness'],
            node_types: [['hidden', 'array', 'string', 'object', 'code', 'closure', 'regexp', 'number', 'native', 'synthetic', 'concatenated string', 'sliced string', 'symbol', 'bigint'], 'string', 'number', 'number', 'number', 'number', 'number'],
            edge_fields: ['type', 'name_or_index', 'to_node'],
            edge_types: [['context', 'element', 'property', 'internal', 'hidden', 'shortcut', 'weak'], 'string_or_number', 'node'],
            trace_function_info_fields: ['function_id', 'name', 'script_name', 'script_id', 'line', 'column'],
            trace_node_fields: ['id', 'function_info_index', 'count', 'size', 'children'],
            sample_fields: ['timestamp_us', 'last_assigned_id'],
            location_fields: ['object_index', 'script_id', 'line', 'column'],
          },
          node_count: totalNodes,
          edge_count: edges.length / 3,
          trace_function_count: 0,
        },
        nodes,
        edges,
        trace_function_infos: [],
        trace_tree: [],
        samples: [],
        locations: [],
        strings,
      });
    };
    if (typeof v8Mod.getHeapSnapshot !== 'function') {
      v8Mod.getHeapSnapshot = function getHeapSnapshot(_options) {
        const data = Buffer.from(buildHeapSnapshotJson(), 'utf8');
        let sent = false;
        return new Readable({
          read() {
            if (!sent) {
              sent = true;
              this.push(data);
            }
            this.push(null);
          },
        });
      };
    }
    if (typeof v8Mod.writeHeapSnapshot !== 'function') {
      v8Mod.writeHeapSnapshot = function writeHeapSnapshot(filename) {
        const target = filename || `Heap.${Date.now()}.${globalThis.process ? globalThis.process.pid : 0}.heapsnapshot`;
        if (builtins.fs && typeof builtins.fs.writeFileSync === 'function') {
          builtins.fs.writeFileSync(target, buildHeapSnapshotJson(), 'utf8');
        }
        return target;
      };
    }
  }

  if (builtins.v8) {
    const v8_29 = builtins.v8;
    if (typeof v8_29.getHeapStatistics !== 'function') {
      v8_29.getHeapStatistics = function getHeapStatistics() {
        const mem = (globalThis.process && typeof globalThis.process.memoryUsage === 'function') ? globalThis.process.memoryUsage() : {};
        const rss = Math.max(0, Math.floor(mem.rss || 0));
        const total = Math.max(1, Math.floor(mem.heapTotal || rss));
        const used = Math.max(1, Math.floor(mem.heapUsed || total));
        const peak = (typeof globalThis.__home_tool_process_memory_usage === 'function' ? globalThis.__home_tool_process_memory_usage().peakRss : rss) || rss;
        return {
          total_heap_size: total,
          total_heap_size_executable: Math.floor(used * 0.5),
          total_physical_size: Math.max(rss, total),
          total_available_size: Math.max(total * 4, 256 * 1024 * 1024),
          used_heap_size: used,
          total_allocated_bytes: Math.max(rss, total),
          heap_size_limit: Math.max(rss * 10, 512 * 1024 * 1024),
          malloced_memory: used,
          peak_malloced_memory: Math.max(used, Math.floor(peak)),
          does_zap_garbage: 0,
          number_of_native_contexts: 1,
          number_of_detached_contexts: 0,
          total_global_handles_size: 8192,
          used_global_handles_size: 2048,
          external_memory: Math.max(0, Math.floor(mem.external || 0)),
        };
      };
    }
    if (typeof v8_29.getHeapSpaceStatistics !== 'function') {
      v8_29.getHeapSpaceStatistics = function getHeapSpaceStatistics() {
        const mem = (globalThis.process && typeof globalThis.process.memoryUsage === 'function') ? globalThis.process.memoryUsage() : {};
        const total = Math.max(1, Math.floor(mem.heapTotal || 0));
        const used = Math.max(1, Math.floor(mem.heapUsed || 0));
        const newSize = Math.floor(total * 0.25);
        const newUsed = Math.floor(used * 0.25);
        const oldSize = Math.max(1, total - newSize);
        const oldUsed = Math.max(1, used - newUsed);
        return [
          { space_name: 'read_only_space', space_size: 0, space_used_size: 0, space_available_size: 0, physical_space_size: 0 },
          { space_name: 'new_space', space_size: newSize, space_used_size: newUsed, space_available_size: Math.max(0, newSize - newUsed), physical_space_size: newSize },
          { space_name: 'old_space', space_size: oldSize, space_used_size: oldUsed, space_available_size: Math.max(0, oldSize - oldUsed), physical_space_size: oldSize },
          { space_name: 'code_space', space_size: Math.floor(used * 0.1), space_used_size: Math.floor(used * 0.05), space_available_size: Math.floor(used * 0.05), physical_space_size: Math.floor(used * 0.1) },
          { space_name: 'large_object_space', space_size: Math.floor(mem.arrayBuffers || 0), space_used_size: Math.floor(mem.arrayBuffers || 0), space_available_size: 0, physical_space_size: Math.floor(mem.arrayBuffers || 0) },
        ];
      };
    }
    if (!v8_29.startupSnapshot) {
      v8_29.startupSnapshot = {
        isBuildingSnapshot() { return false; },
        addSerializeCallback() {},
        addDeserializeCallback() {},
        setDeserializeMainFunction() {},
      };
    }
    if (typeof v8_29.cachedDataVersionTag !== 'function') {
      v8_29.cachedDataVersionTag = function cachedDataVersionTag() { return 0x484f4d45; };
    }
    if (typeof v8_29.getHeapCodeStatistics !== 'function') {
      v8_29.getHeapCodeStatistics = function getHeapCodeStatistics() {
        return {
          code_and_metadata_size: 0,
          bytecode_and_metadata_size: 0,
          external_script_source_size: 0,
          cpu_profiler_metadata_size: 0,
        };
      };
    }
    if (typeof v8_29.setFlagsFromString !== 'function') {
      v8_29.setFlagsFromString = function setFlagsFromString(flags) {
        if (typeof flags !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "flags" argument must be of type string.', TypeError);
        }
      };
    }
    if (typeof v8_29.setHeapSnapshotNearHeapLimit !== 'function') {
      v8_29.setHeapSnapshotNearHeapLimit = function setHeapSnapshotNearHeapLimit(limit) {
        if (typeof limit !== 'number') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "limit" argument must be of type number.', TypeError);
        }
        if (!Number.isInteger(limit) || limit < 0 || limit > 0xffffffff) {
          throw nodeErr('ERR_OUT_OF_RANGE', `The value of "limit" is out of range. Received ${limit}`, RangeError);
        }
      };
    }
    if (typeof v8_29.queryObjects !== 'function') {
      v8_29.queryObjects = function queryObjects(ctor, options) {
        if (typeof ctor !== 'function') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "ctor" argument must be of type function.', TypeError);
        }
        if (options !== undefined && (options === null || typeof options !== 'object')) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
        }
        const format = options && options.format !== undefined ? options.format : 'count';
        if (format !== 'count' && format !== 'summary') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.format' must be 'count' or 'summary'. Received '${format}'`, TypeError);
        }
        return format === 'count' ? 0 : [];
      };
    }
    if (typeof v8_29.GCProfiler !== 'function') {
      v8_29.GCProfiler = class GCProfiler {
        constructor() { this._startTime = 0; }
        start() { this._startTime = Date.now() * 1000; }
        stop() {
          const endTime = Date.now() * 1000;
          return { version: 1, startTime: this._startTime || endTime, endTime, statistics: [] };
        }
      };
    }

    // V8 Serializer / Deserializer / DefaultSerializer / DefaultDeserializer (wire format 15)
    if (typeof v8_29.Serializer !== 'function') {
      const kSerChunks = Symbol('kSerChunks');
      const kSerHasHeader = Symbol('kSerHasHeader');
      const kDeserBuf = Symbol('kDeserBuf');
      const kDeserPos = Symbol('kDeserPos');
      const kDeserVer = Symbol('kDeserVer');

      function encodeVarintBig(val) {
        const bytes = [];
        let v = val;
        do {
          let b = Number(v & 0x7fn);
          v >>= 7n;
          if (v > 0n) b |= 0x80;
          bytes.push(b);
        } while (v > 0n);
        return Buffer.from(bytes);
      }

      function decodeVarintBig(buf, state) {
        let result = 0n;
        let shift = 0n;
        while (state.pos < buf.length) {
          const b = buf[state.pos++];
          result |= BigInt(b & 0x7f) << shift;
          if ((b & 0x80) === 0) return result;
          shift += 7n;
        }
        throw new Error('Unexpected end of V8 serialized buffer');
      }

      class Serializer {
        constructor() {
          this[kSerChunks] = [];
          this[kSerHasHeader] = false;
        }
        writeHeader() {
          this[kSerChunks].push(Buffer.from([0xff, 0x0f]));
          this[kSerHasHeader] = true;
        }
        writeValue(val) {
          const encoded = v8_29.serialize(val);
          const buf = Buffer.isBuffer(encoded) ? encoded : Buffer.from(encoded);
          if (this[kSerHasHeader] && buf.length >= 2 && buf[0] === 0xff) {
            this[kSerChunks].push(buf.subarray(2));
          } else {
            this[kSerChunks].push(buf);
          }
          return true;
        }
        releaseBuffer() {
          const out = this[kSerChunks].length === 0 ? Buffer.alloc(0) : Buffer.concat(this[kSerChunks]);
          this[kSerChunks] = [];
          this[kSerHasHeader] = false;
          return out;
        }
        transferArrayBuffer(id, arrayBuffer) {
          if (typeof id !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "id" argument must be of type number.', TypeError);
          if (!(arrayBuffer instanceof ArrayBuffer)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "arrayBuffer" argument must be an instance of ArrayBuffer.', TypeError);
        }
        writeUint32(value) {
          if (typeof value !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "value" argument must be of type number.', TypeError);
          this[kSerChunks].push(encodeVarintBig(BigInt(value >>> 0)));
        }
        writeUint64(hi, lo) {
          if (typeof hi !== 'number' || typeof lo !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hi" and "lo" arguments must be of type number.', TypeError);
          }
          const combined = (BigInt(hi >>> 0) << 32n) | BigInt(lo >>> 0);
          this[kSerChunks].push(encodeVarintBig(combined));
        }
        writeDouble(value) {
          if (typeof value !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "value" argument must be of type number.', TypeError);
          const b = Buffer.allocUnsafe(8);
          b.writeDoubleLE(value, 0);
          this[kSerChunks].push(b);
        }
        writeRawBytes(buffer) {
          if (!ArrayBuffer.isView(buffer)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be an instance of Buffer, TypedArray, or DataView.', TypeError);
          }
          this[kSerChunks].push(Buffer.from(buffer.buffer, buffer.byteOffset, buffer.byteLength));
        }
        _getDataCloneError(message) {
          return new Error(message);
        }
      }

      class Deserializer {
        constructor(buffer) {
          if (!ArrayBuffer.isView(buffer)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "buffer" argument must be an instance of Buffer, TypedArray, or DataView.', TypeError);
          }
          this[kDeserBuf] = Buffer.from(buffer.buffer, buffer.byteOffset, buffer.byteLength);
          this[kDeserPos] = { pos: 0 };
          this[kDeserVer] = 0;
        }
        readHeader() {
          const buf = this[kDeserBuf];
          const st = this[kDeserPos];
          if (st.pos + 2 > buf.length || buf[st.pos] !== 0xff) {
            throw new Error('Unable to deserialize cloned data due to invalid or unsupported version.');
          }
          this[kDeserVer] = buf[st.pos + 1];
          st.pos += 2;
          return true;
        }
        readValue() {
          const buf = this[kDeserBuf];
          const st = this[kDeserPos];
          const slice = buf.subarray(st.pos);
          const withHeader = (slice.length >= 2 && slice[0] === 0xff)
            ? slice
            : Buffer.concat([Buffer.from([0xff, this[kDeserVer] || 0x0f]), slice]);
          const value = v8_29.deserialize(withHeader);
          st.pos = buf.length;
          return value;
        }
        transferArrayBuffer(id, arrayBuffer) {
          if (typeof id !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "id" argument must be of type number.', TypeError);
          if (!(arrayBuffer instanceof ArrayBuffer)) throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "arrayBuffer" argument must be an instance of ArrayBuffer.', TypeError);
        }
        getWireFormatVersion() { return this[kDeserVer]; }
        readUint32() {
          return Number(decodeVarintBig(this[kDeserBuf], this[kDeserPos]) & 0xffffffffn) >>> 0;
        }
        readUint64() {
          const v = decodeVarintBig(this[kDeserBuf], this[kDeserPos]);
          const hi = Number((v >> 32n) & 0xffffffffn) >>> 0;
          const lo = Number(v & 0xffffffffn) >>> 0;
          return [hi, lo];
        }
        readDouble() {
          const buf = this[kDeserBuf];
          const st = this[kDeserPos];
          if (st.pos + 8 > buf.length) throw new Error('Unexpected end of V8 serialized buffer');
          const v = buf.readDoubleLE(st.pos);
          st.pos += 8;
          return v;
        }
        readRawBytes(length) {
          if (typeof length !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "length" argument must be of type number.', TypeError);
          }
          if (!Number.isInteger(length) || length < 0) {
            throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "length" is out of range.', RangeError);
          }
          const buf = this[kDeserBuf];
          const st = this[kDeserPos];
          if (st.pos + length > buf.length) throw new Error('Unexpected end of V8 serialized buffer');
          const out = Buffer.from(buf.subarray(st.pos, st.pos + length));
          st.pos += length;
          return out;
        }
      }

      class DefaultSerializer extends Serializer {}
      class DefaultDeserializer extends Deserializer {}

      v8_29.Serializer = Serializer;
      v8_29.Deserializer = Deserializer;
      v8_29.DefaultSerializer = DefaultSerializer;
      v8_29.DefaultDeserializer = DefaultDeserializer;
    }

    if (typeof v8_29.cachedDataVersionTag !== 'function') {
      v8_29.cachedDataVersionTag = function cachedDataVersionTag() { return 0x484f4d45; };
    }
    if (typeof v8_29.getHeapCodeStatistics !== 'function') {
      v8_29.getHeapCodeStatistics = function getHeapCodeStatistics() {
        return {
          code_and_metadata_size: 0,
          bytecode_and_metadata_size: 0,
          external_script_source_size: 0,
          cpu_profiler_metadata_size: 0,
        };
      };
    }
    if (typeof v8_29.getCppHeapStatistics !== 'function') {
      v8_29.getCppHeapStatistics = function getCppHeapStatistics(detailLevel = 'detailed') {
        if (detailLevel !== 'brief' && detailLevel !== 'detailed') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'type' must be one of: 'brief', 'detailed'. Received '${detailLevel}'`, TypeError);
        }
        return Object.assign(Object.create(null), {
          committed_size_bytes: 0,
          resident_size_bytes: 0,
          used_size_bytes: 0,
          space_statistics: [],
          type_names: [],
          detail_level: detailLevel,
        });
      };
    }
    if (typeof v8_29.setFlagsFromString !== 'function') {
      v8_29.setFlagsFromString = function setFlagsFromString(flags) {
        if (typeof flags !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "flags" argument must be of type string.', TypeError);
        }
      };
    }
    if (typeof v8_29.isStringOneByteRepresentation !== 'function') {
      v8_29.isStringOneByteRepresentation = function isStringOneByteRepresentation(content) {
        if (typeof content !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "content" argument must be of type string.', TypeError);
        }
        for (let i = 0; i < content.length; i++) {
          if (content.charCodeAt(i) > 0xff) return false;
        }
        return true;
      };
    }
    if (!v8_29.promiseHooks) {
      const hooks = { init: new Set(), before: new Set(), after: new Set(), settled: new Set() };
      const addHook = (kind, fn) => {
        if (typeof fn !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${kind}" argument must be of type function.`, TypeError);
        hooks[kind].add(fn);
        return () => { hooks[kind].delete(fn); };
      };
      v8_29.promiseHooks = {
        onInit: (fn) => addHook('init', fn),
        onBefore: (fn) => addHook('before', fn),
        onAfter: (fn) => addHook('after', fn),
        onSettled: (fn) => addHook('settled', fn),
        createHook(callbacks = {}) {
          if (callbacks !== undefined && (typeof callbacks !== 'object' || callbacks === null)) {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callbacks" argument must be of type object.', TypeError);
          }
          const stops = [];
          if (callbacks.init) stops.push(addHook('init', callbacks.init));
          if (callbacks.before) stops.push(addHook('before', callbacks.before));
          if (callbacks.after) stops.push(addHook('after', callbacks.after));
          if (callbacks.settled) stops.push(addHook('settled', callbacks.settled));
          return () => { while (stops.length) stops.pop()(); };
        },
      };
    }
    if (typeof v8_29.GCProfiler !== 'function') {
      class GCProfiler {
        constructor() {
          this._active = false;
          this._startTime = 0;
          this._statistics = [];
        }
        start() {
          if (this._active) return;
          this._active = true;
          this._startTime = Date.now();
          this._statistics = [];
        }
        stop() {
          const endTime = Date.now();
          const result = {
            version: 1,
            startTime: this._startTime || endTime,
            endTime,
            statistics: this._statistics.slice(),
          };
          this._active = false;
          this._statistics = [];
          return result;
        }
      }
      v8_29.GCProfiler = GCProfiler;
    }
    if (typeof v8_29.takeCoverage !== 'function') v8_29.takeCoverage = () => {};
    if (typeof v8_29.stopCoverage !== 'function') v8_29.stopCoverage = () => {};
    if (typeof v8_29.setHeapSnapshotNearHeapLimit !== 'function') {
      v8_29.setHeapSnapshotNearHeapLimit = function setHeapSnapshotNearHeapLimit(limit) {
        if (typeof limit !== 'number' || !Number.isInteger(limit) || limit < 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "limit" is out of range.', RangeError);
        }
      };
    }
    if (typeof v8_29.setHeapProfileNearHeapLimit !== 'function') {
      v8_29.setHeapProfileNearHeapLimit = function setHeapProfileNearHeapLimit(limit) {
        if (typeof limit !== 'number' || !Number.isInteger(limit) || limit < 0) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "limit" is out of range.', RangeError);
        }
      };
    }
    if (typeof v8_29.queryObjects !== 'function') {
      v8_29.queryObjects = function queryObjects(ctor, options) {
        if (typeof ctor !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "ctor" argument must be of type function.', TypeError);
        const fmt = options && options.format !== undefined ? options.format : 'count';
        if (fmt !== 'count' && fmt !== 'summary') {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The option "options.format" must be 'count' or 'summary'.`, TypeError);
        }
        return fmt === 'summary' ? [] : 0;
      };
    }
    if (typeof v8_29.startCpuProfile !== 'function') {
      v8_29.startCpuProfile = function startCpuProfile() {
        return { stop: () => JSON.stringify({ nodes: [], startTime: 0, endTime: 0, samples: [], timeDeltas: [] }) };
      };
    }
    if (typeof v8_29.startHeapProfile !== 'function') {
      v8_29.startHeapProfile = function startHeapProfile() {
        return { stop: () => JSON.stringify({ head: { callFrame: { functionName: '(root)', scriptId: '0', url: '', lineNumber: -1, columnNumber: -1 }, selfSize: 0, id: 1, children: [] }, samples: [] }) };
      };
    }
    if (builtins['node:v8'] && builtins['node:v8'] !== v8_29) {
      for (const k of [
        'Serializer', 'Deserializer', 'DefaultSerializer', 'DefaultDeserializer',
        'cachedDataVersionTag', 'getHeapCodeStatistics', 'getCppHeapStatistics',
        'setFlagsFromString', 'isStringOneByteRepresentation', 'promiseHooks',
        'GCProfiler', 'takeCoverage', 'stopCoverage', 'setHeapSnapshotNearHeapLimit',
        'setHeapProfileNearHeapLimit', 'queryObjects', 'startCpuProfile', 'startHeapProfile',
      ]) {
        builtins['node:v8'][k] = v8_29[k];
      }
    }
  }

};
