// Memory, resource and heap reporting. Every figure is measured by
// `tool_memory.zig` or the engine; what cannot be measured throws.
globalThis.__home_tool_memory_factory = function() {
  'use strict';
  const take = name => {
    const value = globalThis[name];
    delete globalThis[name];
    return value;
  };
  const processMemory = take('__home_tool_memory_process');
  const resources = take('__home_tool_memory_resources');
  const heap = take('__home_tool_memory_heap');
  const snapshot = take('__home_tool_memory_snapshot');
  const collect = take('__home_tool_memory_collect');
  const protectedTypes = take('__home_tool_memory_protected');

  const read = (native, syscall) => {
    const values = native();
    if (values === null) {
      const error = new Error(`Failed to get memory usage: ${syscall} is unavailable`);
      error.code = 'ERR_SYSTEM_ERROR';
      error.syscall = syscall;
      throw error;
    }
    return values;
  };
  const readHeap = () => {
    const [live, , external, arrayBuffers, cells, protectedValues, globals] = read(heap, 'heap statistics');
    return { live, external, arrayBuffers, cells, protectedValues, globals };
  };

  function memoryUsage() {
    const { live, external, arrayBuffers } = readHeap();
    return { rss: read(processMemory, 'memoryUsage')[0], heapTotal: live, heapUsed: live, external, arrayBuffers };
  }
  memoryUsage.rss = function rss() { return read(processMemory, 'memoryUsage')[0]; };

  const resourceNames = ['userCPUTime', 'systemCPUTime', 'maxRSS', 'sharedMemorySize', 'unsharedDataSize',
    'unsharedStackSize', 'minorPageFault', 'majorPageFault', 'swappedOut', 'fsRead', 'fsWrite', 'ipcSent',
    'ipcReceived', 'signalsCount', 'voluntaryContextSwitches', 'involuntaryContextSwitches'];
  function resourceUsage() {
    const values = read(resources, 'getrusage');
    const result = {};
    for (let i = 0; i < resourceNames.length; ++i) result[resourceNames[i]] = values[i];
    // Darwin reports bytes, Linux kilobytes; Node and Bun return kilobytes.
    if (globalThis.process.platform === 'darwin') result.maxRSS = Math.floor(result.maxRSS / 1024);
    return result;
  }

  function footprint() {
    const [current, currentCommit, peakCommit] = read(processMemory, 'memoryUsage');
    const usage = resourceUsage();
    return {
      current,
      peak: Math.max(current, usage.maxRSS * 1024),
      currentCommit,
      peakCommit,
      pageFaults: usage.majorPageFault,
    };
  }

  function heapSnapshotText() {
    const text = snapshot();
    if (text === null) throw new Error('Failed to generate a heap snapshot');
    return text;
  }

  // Class names and counts of the reachable graph, read from the snapshot.
  function typeCounts() {
    const { snapshot: { meta }, nodes, strings } = JSON.parse(heapSnapshotText());
    const width = meta.node_fields.length;
    const typeAt = meta.node_fields.indexOf('type'), nameAt = meta.node_fields.indexOf('name');
    const typeNames = meta.node_types[typeAt];
    const counts = {};
    for (let i = 0; i < nodes.length; i += width) {
      const type = typeNames[nodes[i + typeAt]];
      if (type === 'synthetic') continue;
      const name = type === 'object' ? strings[nodes[i + nameAt]] : type === 'closure' ? 'Function' : type;
      counts[name] = (counts[name] || 0) + 1;
    }
    return Object.fromEntries(Object.entries(counts).sort((a, b) => b[1] - a[1]));
  }

  function heapStats() {
    const { live, external, cells, protectedValues, globals } = readHeap();
    return {
      objectTypeCounts: typeCounts(),
      heapSize: live,
      heapCapacity: live,
      extraMemorySize: external,
      objectCount: cells,
      protectedObjectTypeCounts: JSON.parse(read(protectedTypes, 'protected value counts')),
      protectedObjectCount: protectedValues,
      globalObjectCount: globals,
    };
  }

  // The heap size after a completed collection, as Bun.gc and bun:jsc return.
  function gc() {
    collect();
    return readHeap().live;
  }

  // Bun's collectAsync: ask for a collection without waiting for it. Requests
  // made before it runs share it, and it does not keep the process alive.
  let requested = false;
  function requestGC(setImmediate) {
    if (!requested) {
      requested = true;
      setImmediate(() => {
        requested = false;
        collect();
      }).unref();
    }
    return readHeap().live;
  }

  // Bun's `src/js/node/v8.ts`, without building a snapshot for the counts.
  function getHeapStatistics(totalmem) {
    const { live, external, globals } = readHeap();
    const { peak } = footprint();
    const total = totalmem();
    return {
      total_heap_size: live,
      total_heap_size_executable: live >> 1,
      total_physical_size: peak,
      total_available_size: total - live,
      used_heap_size: live,
      heap_size_limit: Math.min(peak * 10, total),
      malloced_memory: live,
      peak_malloced_memory: peak,
      does_zap_garbage: 0,
      number_of_native_contexts: globals,
      number_of_detached_contexts: 0,
      total_global_handles_size: 8192,
      used_global_handles_size: 2208,
      external_memory: external,
    };
  }

  // There is one heap; it is reported as V8's old space, as Bun does.
  function getHeapSpaceStatistics() {
    const { live } = readHeap();
    return ['read_only', 'new', 'old', 'code', 'shared', 'trusted', 'new_large_object', 'large_object',
      'code_large_object', 'shared_large_object', 'shared_trusted', 'shared_trusted_large_object',
      'trusted_large_object'].map(name => {
      const size = name === 'old' ? live : 0;
      return { space_name: `${name}_space`, space_size: size, space_used_size: size, space_available_size: 0, physical_space_size: size };
    });
  }

  // The engine does not account for code separately.
  function getHeapCodeStatistics() {
    return { code_and_metadata_size: 0, bytecode_and_metadata_size: 0, external_script_source_size: 0, cpu_profiler_metadata_size: 0 };
  }

  return { memoryUsage, resourceUsage, footprint, heapStats, heapSize: () => readHeap().live, gc, requestGC, getHeapStatistics, getHeapSpaceStatistics, getHeapCodeStatistics, heapSnapshotText };
};
