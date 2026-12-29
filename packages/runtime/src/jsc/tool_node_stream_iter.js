// Lazy-loaded node:stream/iter and node:zlib/iter compatibility module.
globalThis.__home_tool_init_stream_iter = function(deps) {
  'use strict';
  const { builtins, Buffer, EventEmitter, stream, Readable, Writable, Duplex, Transform, PassThrough, nodeErr } = deps;

  return { streamIterMod, zlibIterMod };
};
