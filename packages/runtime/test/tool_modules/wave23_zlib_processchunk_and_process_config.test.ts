import { describe, expect, test } from 'bun:test';
import zlib from 'node:zlib';

const c = zlib.constants;

// Simulate minizlib's synchronous _processChunk wrapper:
// temporarily stubs close() on both the stream and native handle,
// monkey-patches Buffer.concat = (args) => args, and collects emitted buffers.
function runMinizlibStyle(
  instance: any,
  steps: Array<[Buffer, number]>,
  opts?: { portableGzip?: boolean },
): Buffer {
  const origConcat = Buffer.concat;
  const out: Buffer[] = [];
  let portable = !!opts?.portableGzip;

  for (const [chunk, flushFlag] of steps) {
    const nativeHandle = instance._handle;
    const origNativeClose = nativeHandle.close;
    const origClose = instance.close;
    nativeHandle.close = () => {};
    instance.close = () => {};
    (Buffer as any).concat = (args: Buffer[]) => args;
    let res: any;
    try {
      res = instance._processChunk(chunk, flushFlag);
      Buffer.concat = origConcat;
    } catch (err) {
      Buffer.concat = origConcat;
      throw err;
    } finally {
      instance._handle = nativeHandle;
      nativeHandle.close = origNativeClose;
      instance.close = origClose;
      if (typeof instance.removeAllListeners === 'function') {
        instance.removeAllListeners('error');
      }
    }

    const pushBuf = (buf: Buffer) => {
      if (portable && buf.byteLength > 0) {
        portable = false;
        const copy = Buffer.from(buf);
        copy[9] = 0xff;
        out.push(copy);
        return;
      }
      if (buf.byteLength > 0) out.push(Buffer.from(buf));
    };

    if (res) {
      if (Array.isArray(res) && res.length > 0) {
        for (const item of res) pushBuf(item);
      } else if (!Array.isArray(res)) {
        pushBuf(Buffer.from(res));
      }
    }
  }

  return origConcat(out);
}

describe('node:zlib _processChunk multi-chunk streaming (minizlib/tar compatibility)', () => {
  test('Unzip and Gunzip decode multi-chunk gzip and concatenated gzip members via _processChunk', () => {
    const payloadA = Buffer.from('wave23-fsevents-tar-header-and-body '.repeat(1200));
    const payloadB = Buffer.from('second-concatenated-gzip-member '.repeat(400));
    const gzSingle = zlib.gzipSync(payloadA);
    const gzConcat = Buffer.concat([zlib.gzipSync(payloadA), zlib.gzipSync(payloadB)]);

    const singleSteps: Array<[Buffer, number]> = [];
    for (let i = 0; i < gzSingle.length; i += 64) {
      singleSteps.push([gzSingle.subarray(i, i + 64), c.Z_NO_FLUSH]);
    }
    singleSteps.push([Buffer.alloc(0), c.Z_FINISH]);

    const unzipped = runMinizlibStyle(new zlib.Unzip(), singleSteps);
    expect(unzipped.equals(payloadA)).toBe(true);

    const gunzipped = runMinizlibStyle(new zlib.Gunzip(), singleSteps);
    expect(gunzipped.equals(payloadA)).toBe(true);

    const concatSteps: Array<[Buffer, number]> = [];
    for (let i = 0; i < gzConcat.length; i += 37) {
      concatSteps.push([gzConcat.subarray(i, i + 37), c.Z_NO_FLUSH]);
    }
    concatSteps.push([Buffer.alloc(0), c.Z_FINISH]);

    const unzippedConcat = runMinizlibStyle(new zlib.Unzip(), concatSteps);
    expect(unzippedConcat.equals(Buffer.concat([payloadA, payloadB]))).toBe(true);

    // Unzip also auto-detects and decodes zlib/deflate streams across chunks
    const defPayload = zlib.deflateSync(payloadA);
    const defSteps: Array<[Buffer, number]> = [];
    for (let i = 0; i < defPayload.length; i += 53) {
      defSteps.push([defPayload.subarray(i, i + 53), c.Z_NO_FLUSH]);
    }
    defSteps.push([Buffer.alloc(0), c.Z_FINISH]);
    const unzippedDeflate = runMinizlibStyle(new zlib.Unzip(), defSteps);
    expect(unzippedDeflate.equals(payloadA)).toBe(true);
  });

  test('Gunzip handles minipass-fetch Z_SYNC_FLUSH + finishFlush: Z_SYNC_FLUSH', () => {
    const shasums = Buffer.from(
      '479341ad9a1030ee39d64d192e7b30c719f680d096f8b48f0cf512f240fc3285  node-v26.3.0-headers.tar.gz\n'.repeat(30),
    );
    const gz = zlib.gzipSync(shasums);
    const steps: Array<[Buffer, number]> = [];
    for (let i = 0; i < gz.length; i += 40) {
      steps.push([gz.subarray(i, i + 40), c.Z_SYNC_FLUSH]);
    }
    steps.push([Buffer.alloc(0), c.Z_SYNC_FLUSH]);

    const gunzip = new zlib.Gunzip({ flush: c.Z_SYNC_FLUSH, finishFlush: c.Z_SYNC_FLUSH });
    const decoded = runMinizlibStyle(gunzip, steps);
    expect(decoded.equals(shasums)).toBe(true);
  });

  test('Gzip, Deflate, DeflateRaw and Inflate/InflateRaw round-trip across _processChunk with sync flush and portable OS header', () => {
    const payload = Buffer.from('The quick brown fox jumps over the lazy dog.\n'.repeat(250));

    // Gzip portable mode expects the 10-byte header on the first write so byte[9] can be set to 0xff
    const gzSteps: Array<[Buffer, number]> = [
      [payload.subarray(0, 500), c.Z_NO_FLUSH],
      [payload.subarray(500, 1500), c.Z_NO_FLUSH],
      [payload.subarray(1500), c.Z_NO_FLUSH],
      [Buffer.alloc(0), c.Z_FINISH],
    ];
    const portableGz = runMinizlibStyle(new zlib.Gzip(), gzSteps, { portableGzip: true });
    expect(portableGz[0]).toBe(0x1f);
    expect(portableGz[1]).toBe(0x8b);
    expect(portableGz[9]).toBe(0xff);
    expect(zlib.gunzipSync(portableGz).equals(payload)).toBe(true);

    // Gzip with mid-stream Z_SYNC_FLUSH
    const syncGz = runMinizlibStyle(new zlib.Gzip(), [
      [Buffer.from('part-one '), c.Z_NO_FLUSH],
      [Buffer.alloc(0), c.Z_SYNC_FLUSH],
      [Buffer.from('part-two'), c.Z_NO_FLUSH],
      [Buffer.alloc(0), c.Z_FINISH],
    ]);
    expect(zlib.gunzipSync(syncGz).toString()).toBe('part-one part-two');

    // Deflate -> Inflate streaming with mid-stream Z_SYNC_FLUSH
    const def = new zlib.Deflate();
    const inf = new zlib.Inflate();
    const flushedDef = runMinizlibStyle(def, [
      [Buffer.from('hello '), c.Z_NO_FLUSH],
      [Buffer.alloc(0), c.Z_SYNC_FLUSH],
    ]);
    const midInflated = runMinizlibStyle(inf, [
      [flushedDef, c.Z_NO_FLUSH],
      [Buffer.alloc(0), c.Z_SYNC_FLUSH],
    ]);
    expect(midInflated.toString()).toBe('hello ');

    const tailDef = runMinizlibStyle(def, [
      [Buffer.from('world!'), c.Z_NO_FLUSH],
      [Buffer.alloc(0), c.Z_FINISH],
    ]);
    const tailInflated = runMinizlibStyle(inf, [
      [tailDef, c.Z_NO_FLUSH],
      [Buffer.alloc(0), c.Z_FINISH],
    ]);
    expect(tailInflated.toString()).toBe('world!');

    // DeflateRaw -> InflateRaw
    const rawComp = runMinizlibStyle(new zlib.DeflateRaw(), [
      [payload.subarray(0, 777), c.Z_NO_FLUSH],
      [payload.subarray(777), c.Z_NO_FLUSH],
      [Buffer.alloc(0), c.Z_FINISH],
    ]);
    const rawDecomp = runMinizlibStyle(new zlib.InflateRaw(), [
      [rawComp.subarray(0, 50), c.Z_NO_FLUSH],
      [rawComp.subarray(50), c.Z_NO_FLUSH],
      [Buffer.alloc(0), c.Z_FINISH],
    ]);
    expect(rawDecomp.equals(payload)).toBe(true);
  });

  test('BrotliCompress and BrotliDecompress support multi-chunk _processChunk', () => {
    const payload = Buffer.from('brotli-minizlib-chunked-stream '.repeat(300));
    const compressed = runMinizlibStyle(new zlib.BrotliCompress(), [
      [payload.subarray(0, 400), c.BROTLI_OPERATION_PROCESS],
      [payload.subarray(400), c.BROTLI_OPERATION_PROCESS],
      [Buffer.alloc(0), c.BROTLI_OPERATION_FINISH],
    ]);
    expect(compressed.byteLength).toBeGreaterThan(0);

    const decompSteps: Array<[Buffer, number]> = [];
    for (let i = 0; i < compressed.length; i += 19) {
      decompSteps.push([compressed.subarray(i, i + 19), c.BROTLI_OPERATION_PROCESS]);
    }
    decompSteps.push([Buffer.alloc(0), c.BROTLI_OPERATION_FINISH]);
    const decompressed = runMinizlibStyle(new zlib.BrotliDecompress(), decompSteps);
    expect(decompressed.equals(payload)).toBe(true);
  });

  test('Unzip rejects empty, truncated, and invalid-header inputs via _processChunk', () => {
    // Empty stream on Z_FINISH throws Z_BUF_ERROR
    expect(() => {
      runMinizlibStyle(new zlib.Unzip(), [[Buffer.alloc(0), c.Z_FINISH]]);
    }).toThrow();

    // Truncated gzip stream on Z_FINISH throws Z_BUF_ERROR
    const gz = zlib.gzipSync(Buffer.from('truncated payload test'));
    expect(() => {
      runMinizlibStyle(new zlib.Unzip(), [
        [gz.subarray(0, 12), c.Z_NO_FLUSH],
        [Buffer.alloc(0), c.Z_FINISH],
      ]);
    }).toThrow();

    // Invalid header throws immediately on Z_NO_FLUSH
    expect(() => {
      runMinizlibStyle(new zlib.Unzip(), [
        [Buffer.from('not valid gzip or zlib header'), c.Z_NO_FLUSH],
      ]);
    }).toThrow();

    // One-shot _processChunk without stubbing close() still works and closes handle
    const oneShot = new zlib.Gzip();
    const out = (oneShot as any)._processChunk(Buffer.from('one-shot'), c.Z_FINISH);
    expect(zlib.gunzipSync(out).toString()).toBe('one-shot');
    expect((oneShot as any)._handle).toBeNull();
  });
});

describe('process.config variables required by node-gyp common.gypi', () => {
  test('exposes frozen process.config.variables with LTO, compiler, and architecture fields', () => {
    expect(process.config).toBeDefined();
    const vars = process.config.variables as Record<string, unknown>;
    expect(typeof vars).toBe('object');
    expect(typeof vars.enable_lto).toBe('boolean');
    expect(typeof vars.clang).toBe('number');
    expect(typeof vars.host_arch).toBe('string');
    expect(typeof vars.target_arch).toBe('string');
    expect(typeof vars.node_byteorder).toBe('string');
    expect(typeof vars.node_module_version).toBe('number');
    expect(vars.asan).toBe(0);
    expect(() => {
      (process.config as any).variables = {};
    }).toThrow(TypeError);
  });
});
