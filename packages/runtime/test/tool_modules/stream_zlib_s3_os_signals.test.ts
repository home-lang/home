import { describe, expect, test } from 'bun:test';
import fs from 'node:fs';
import { mkdtemp, rm } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { Readable, Transform, Writable } from 'node:stream';
import zlib from 'node:zlib';

describe('Stream readable/writable setters', () => {
  test('Transform / Readable / Writable subclasses can assign this.readable and this.writable', () => {
    class LegacyTransform extends Transform {
      constructor() {
        super();
        this.readable = true;
        this.writable = true;
      }
    }
    const t = new LegacyTransform();
    expect(t.readable).toBe(true);
    expect(t.writable).toBe(true);
    t.readable = false;
    expect(t.readable).toBe(false);
    t.writable = false;
    expect(t.writable).toBe(false);

    class LegacyReadable extends Readable {
      constructor() { super(); this.readable = true; }
      _read() {}
    }
    expect(new LegacyReadable().readable).toBe(true);

    class LegacyWritable extends Writable {
      constructor() { super(); this.writable = true; }
      _write(_c: unknown, _e: string, cb: () => void) { cb(); }
    }
    expect(new LegacyWritable().writable).toBe(true);
  });
});

describe('zlib level:0 stored blocks', () => {
  test('deflateSync, deflateRawSync, and gzipSync honor level:0 and round-trip cleanly', () => {
    const payload = Buffer.alloc(4096, 0xaa);

    const def0 = zlib.deflateSync(payload, { level: 0 });
    const def6 = zlib.deflateSync(payload, { level: 6 });
    expect(def0.byteLength).toBeGreaterThan(payload.byteLength);
    expect(def6.byteLength).toBeLessThan(def0.byteLength);
    expect(zlib.inflateSync(def0).equals(payload)).toBe(true);

    const raw0 = zlib.deflateRawSync(payload, { level: 0 });
    expect(raw0.byteLength).toBeGreaterThan(payload.byteLength);
    expect(zlib.inflateRawSync(raw0).equals(payload)).toBe(true);

    const gz0 = zlib.gzipSync(payload, { level: 0 });
    expect(gz0.byteLength).toBeGreaterThan(payload.byteLength);
    expect(zlib.gunzipSync(gz0).equals(payload)).toBe(true);

    // Multi-block (>65535 bytes) stored deflate round-trip
    const big = Buffer.alloc(70_000);
    for (let i = 0; i < big.length; i++) big[i] = i & 0xff;
    expect(zlib.inflateSync(zlib.deflateSync(big, { level: 0 })).equals(big)).toBe(true);
  });
});

describe('os.constants.signals', () => {
  test('exposes standard POSIX signal constants required by human-signals / execa', () => {
    const signals = os.constants.signals as Record<string, number>;
    expect(signals).toBeDefined();
    expect(typeof signals).toBe('object');
    expect(signals.SIGINT).toBe(2);
    expect(signals.SIGKILL).toBe(9);
    expect(signals.SIGTERM).toBe(15);
    expect(typeof signals.SIGABRT).toBe('number');
    expect(typeof signals.SIGHUP).toBe('number');
  });
});

describe('Bun.S3Client.write with BunFile / Blob and S3Client.size()', () => {
  test('uploads Bun.file() and Blob payloads and reports stored size via client.size()', async () => {
    const objects = new Map<string, Uint8Array>();
    const srv = Bun.serve({
      port: 0,
      async fetch(req) {
        const url = new URL(req.url);
        const key = url.pathname.replace(/^\/bucket\//, '');
        if (req.method === 'PUT') {
          objects.set(key, new Uint8Array(await req.arrayBuffer()));
          return new Response(null, { status: 200, headers: { etag: '"ok"' } });
        }
        if (req.method === 'HEAD') {
          const data = objects.get(key);
          if (!data) return new Response(null, { status: 404 });
          return new Response(null, {
            status: 200,
            headers: { 'content-length': String(data.byteLength), etag: '"ok"' },
          });
        }
        return new Response(null, { status: 405 });
      },
    });
    const dir = await mkdtemp(path.join(os.tmpdir(), 'home-s3-file-'));
    try {
      const localPath = path.join(dir, 'backup.bin');
      const content = Buffer.from('wave12-s3-bunfile-payload-1234567890');
      fs.writeFileSync(localPath, content);

      const client = new Bun.S3Client({
        endpoint: `http://127.0.0.1:${srv.port}`,
        bucket: 'bucket',
        accessKeyId: 'AKIAEXAMPLE',
        secretAccessKey: 'SECRETEXAMPLE',
      });

      const written = await client.write('db/backup.bin', Bun.file(localPath));
      expect(written).toBe(content.byteLength);
      expect(await client.size('db/backup.bin')).toBe(content.byteLength);
      expect(Buffer.from(objects.get('db/backup.bin')!).equals(content)).toBe(true);

      const blobBytes = await client.write('db/blob.txt', new Blob(['hello-blob']));
      expect(blobBytes).toBe(10);
      expect(await client.size('db/blob.txt')).toBe(10);
    } finally {
      srv.stop(true);
      await rm(dir, { recursive: true, force: true });
    }
  });
});
