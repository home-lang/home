import { describe, expect, test } from 'bun:test';
import * as cluster from 'node:cluster';
import * as crypto from 'node:crypto';
import * as events from 'node:events';
import * as fs from 'node:fs';
import * as fsp from 'node:fs/promises';
import * as os from 'node:os';
import * as path from 'node:path';
import * as tls from 'node:tls';
import * as util from 'node:util';
import * as zlib from 'node:zlib';

describe('Bun and Node APIs Wave 4 (#1154)', () => {
  test('fs/promises exposes fchmod, fchown, read, readv, write, and writev', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-fsp-w4-'));
    const file = path.join(dir, 'sample.txt');
    const fd = fs.openSync(file, 'w+');
    try {
      const written = await (fsp as any).write(fd, Buffer.from('hello '), 0, 6, 0);
      expect(written).toBe(6);

      const wv = await (fsp as any).writev(fd, [Buffer.from('wo'), Buffer.from('rld')], 6);
      expect(wv.bytesWritten).toBe(5);
      expect(wv.buffers.length).toBe(2);

      const b1 = Buffer.alloc(6);
      const readN = await (fsp as any).read(fd, b1, 0, 6, 0);
      expect(readN).toBe(6);
      expect(b1.toString('utf8')).toBe('hello ');

      const b2 = Buffer.alloc(2);
      const b3 = Buffer.alloc(3);
      const rv = await (fsp as any).readv(fd, [b2, b3], 6);
      expect(rv.bytesRead).toBe(5);
      expect(b2.toString('utf8') + b3.toString('utf8')).toBe('world');

      await (fsp as any).fchmod(fd, 0o644);
      expect(fs.statSync(file).mode & 0o777).toBe(0o644);
      expect(typeof (fsp as any).fchown).toBe('function');
    } finally {
      fs.closeSync(fd);
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('zlib exports legacy top-level constants matching zlib.constants', () => {
    const z: any = require('node:zlib');
    expect(z.DEFLATE).toBe(1);
    expect(z.INFLATE).toBe(2);
    expect(z.GZIP).toBe(3);
    expect(z.GUNZIP).toBe(4);
    expect(z.DEFLATERAW).toBe(5);
    expect(z.INFLATERAW).toBe(6);
    expect(z.UNZIP).toBe(7);
    expect(z.Z_NO_FLUSH).toBe(0);
    expect(z.Z_SYNC_FLUSH).toBe(2);
    expect(z.Z_FINISH).toBe(4);
    expect(z.Z_OK).toBe(0);
    expect(z.Z_STREAM_END).toBe(1);
    expect(z.Z_BUF_ERROR).toBe(-5);
    expect(z.Z_BEST_COMPRESSION).toBe(9);
    expect(z.Z_DEFAULT_COMPRESSION).toBe(-1);
    expect(z.Z_DEFAULT_CHUNK).toBe(16384);
    expect(z.Z_DEFAULT_WINDOWBITS).toBe(15);
    expect(z.Z_DEFAULT_MEMLEVEL).toBe(8);
    expect(typeof z.ZLIB_VERNUM).toBe('number');
  });

  test('crypto.fips, util.log, events max-listener symbols, tls.parseCertString, and cluster._maxListeners', () => {
    const cjsCrypto = require('node:crypto');
    expect(cjsCrypto.fips).toBe(cjsCrypto.getFips());

    expect(typeof (util as any).log).toBe('function');

    const cjsEvents = require('node:events');
    expect(typeof cjsEvents.kMaxEventTargetListeners).toBe('symbol');
    expect(typeof cjsEvents.kMaxEventTargetListenersWarned).toBe('symbol');

    expect(typeof (tls as any).parseCertString).toBe('function');
    // Note: Bun 1.4.3 throws ERR_NOT_IMPLEMENTED for tls.parseCertString, while Home implements it.
    if (process.versions && !(process.versions as any).bun || (Bun as any).revision === 'home-zig-js') {
      const parsed = (tls as any).parseCertString('C=US\nST=CA\nO=Home\nCN=a.test\nCN=b.test');
      expect(parsed.C).toBe('US');
      expect(parsed.ST).toBe('CA');
      expect(parsed.O).toBe('Home');
      expect(parsed.CN).toEqual(['a.test', 'b.test']);
    }

    const cjsCluster = require('node:cluster');
    expect('_maxListeners' in cjsCluster).toBe(true);
  });

  test('Bun.fetch and Bun.XML parse/stringify work cleanly', () => {
    expect(typeof Bun.fetch).toBe('function');
    const xml = (Bun as any).XML;
    expect(typeof xml).toBe('object');
    expect(typeof xml.parse).toBe('function');
    expect(typeof xml.stringify).toBe('function');

    const parsed = xml.parse('<root id="1"><item>hi &amp; bye</item><item>two</item></root>');
    expect(parsed.root['@id']).toBe('1');
    expect(parsed.root.item).toEqual(['hi & bye', 'two']);

    const out = xml.stringify({ root: { item: ['hi', 'bye'] } });
    expect(out).toBe('<root><item>hi</item><item>bye</item></root>');
  });
});
