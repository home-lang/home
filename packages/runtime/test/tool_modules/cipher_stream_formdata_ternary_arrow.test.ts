import { describe, expect, it } from 'bun:test';
import { createCipheriv, createDecipheriv } from 'node:crypto';
import { Readable, Writable } from 'node:stream';
import { pipeline } from 'node:stream/promises';

describe('crypto createCipheriv/createDecipheriv incremental update()', () => {
  const key128 = Buffer.alloc(16, 0x42);
  const iv16 = Buffer.alloc(16, 0x24);

  it('emits full AES-128-CBC blocks from update() immediately when autoPadding is false', () => {
    const plain = Buffer.alloc(32, 0x12);
    const cipher = createCipheriv('aes-128-cbc', key128, iv16);
    cipher.setAutoPadding(false);
    const ct = cipher.update(plain);
    expect(ct.length).toBe(32);
    expect(cipher.final().length).toBe(0);

    // Caller decrypting aligned blocks via update() without calling final() (e.g. AAX audio frames)
    const decipher = createDecipheriv('aes-128-cbc', key128, iv16);
    decipher.setAutoPadding(false);
    const pt = decipher.update(ct);
    expect(pt.length).toBe(32);
    expect(pt.equals(plain)).toBe(true);
    expect(decipher.final().length).toBe(0);
  });

  it('chains CBC IV across unaligned multi-chunk update() calls with autoPadding true', () => {
    const plain = Buffer.from('The quick brown fox jumps over the lazy dog 0123456789!');
    const oneShotCipher = createCipheriv('aes-128-cbc', key128, iv16);
    const expectedCt = Buffer.concat([oneShotCipher.update(plain), oneShotCipher.final()]);

    const chunkedCipher = createCipheriv('aes-128-cbc', key128, iv16);
    const c1 = chunkedCipher.update(plain.subarray(0, 5));
    const c2 = chunkedCipher.update(plain.subarray(5, 22));
    const c3 = chunkedCipher.update(plain.subarray(22));
    const cf = chunkedCipher.final();
    expect(c1.length).toBe(0);
    expect(c2.length).toBe(16);
    expect(c3.length).toBe(32);
    expect(cf.length).toBe(16);
    const actualCt = Buffer.concat([c1, c2, c3, cf]);
    expect(actualCt.equals(expectedCt)).toBe(true);

    const chunkedDecipher = createDecipheriv('aes-128-cbc', key128, iv16);
    const d1 = chunkedDecipher.update(actualCt.subarray(0, 16));
    const d2 = chunkedDecipher.update(actualCt.subarray(16, 48));
    const d3 = chunkedDecipher.update(actualCt.subarray(48));
    const df = chunkedDecipher.final();
    // With autoPadding=true, the last full 16-byte block is held back until final().
    expect(d1.length).toBe(0);
    expect(d2.length).toBe(32);
    expect(d3.length).toBe(16);
    expect(Buffer.concat([d1, d2, d3, df]).equals(plain)).toBe(true);
  });

  it('streams AES-128-CTR across arbitrary unaligned update() chunks', () => {
    const plain = Buffer.from('Streaming AES-CTR counter preservation test payload 1234567890!');
    const refCipher = createCipheriv('aes-128-ctr', key128, iv16);
    const expectedCt = Buffer.concat([refCipher.update(plain), refCipher.final()]);

    const chunkedCipher = createCipheriv('aes-128-ctr', key128, iv16);
    const p1 = chunkedCipher.update(plain.subarray(0, 5));
    const p2 = chunkedCipher.update(plain.subarray(5, 25));
    const p3 = chunkedCipher.update(plain.subarray(25));
    const pf = chunkedCipher.final();
    expect(p1.length).toBe(5);
    expect(p2.length).toBe(20);
    expect(p3.length).toBe(plain.length - 25);
    expect(pf.length).toBe(0);
    expect(Buffer.concat([p1, p2, p3, pf]).equals(expectedCt)).toBe(true);

    const decipher = createDecipheriv('aes-128-ctr', key128, iv16);
    const out = Buffer.concat([
      decipher.update(expectedCt.subarray(0, 11)),
      decipher.update(expectedCt.subarray(11, 31)),
      decipher.update(expectedCt.subarray(31)),
      decipher.final(),
    ]);
    expect(out.equals(plain)).toBe(true);
  });

  it('streams through node:stream pipeline incrementally', async () => {
    const key256 = Buffer.alloc(32, 0x7a);
    const payload = Buffer.alloc(64, 0x5c);
    const chunks: Buffer[] = [];
    const sink = new Writable({
      write(chunk, _enc, cb) {
        chunks.push(Buffer.from(chunk));
        cb();
      },
    });
    await pipeline(
      Readable.from([payload.subarray(0, 20), payload.subarray(20, 44), payload.subarray(44)]),
      createCipheriv('aes-256-cbc', key256, iv16),
      createDecipheriv('aes-256-cbc', key256, iv16),
      sink,
    );
    expect(Buffer.concat(chunks).equals(payload)).toBe(true);
  });
});

describe('Request/Response/fetch native Blob, File, and FormData support', () => {
  it('round-trips FormData with attached Blob/File through Request.formData() and Response.formData()', async () => {
    const fd = new FormData();
    fd.append('name', 'Ada');
    fd.append('avatar', new Blob(['png-bytes'], { type: 'image/png' }), 'ada.png');

    const req = new Request('http://example.local/upload', { method: 'POST', body: fd });
    expect(req.headers.get('content-type') || '').toContain('multipart/form-data; boundary=');

    const cloned = req.clone();
    const parsed = await req.formData();
    expect(parsed.get('name')).toBe('Ada');
    const file = parsed.get('avatar') as File;
    expect(file).toBeInstanceOf(File);
    expect(file.name).toBe('ada.png');
    expect(file.size).toBe(9);
    expect(file.type).toBe('image/png');
    expect(await file.text()).toBe('png-bytes');

    const parsedClone = await cloned.formData();
    expect((parsedClone.get('avatar') as File).name).toBe('ada.png');

    const resp = new Response(fd);
    const respFd = await resp.formData();
    const respFile = respFd.get('avatar') as File;
    expect(respFd.get('name')).toBe('Ada');
    expect(respFile.name).toBe('ada.png');
    expect(respFile.size).toBe(9);
  });

  it('preserves native Blob bodies in Request, Response, and fetch()', async () => {
    const blob = new Blob(['hello blob world'], { type: 'text/plain' });
    const req = new Request('http://example.local/blob', { method: 'POST', body: blob });
    expect(req.headers.get('content-type')).toBe('text/plain;charset=utf-8');
    expect(await req.text()).toBe('hello blob world');

    const resp = new Response(blob);
    expect(resp.headers.get('content-type')).toBe('text/plain;charset=utf-8');
    expect(await resp.text()).toBe('hello blob world');

    const server = Bun.serve({
      hostname: '127.0.0.1',
      port: 0,
      async fetch(incoming) {
        const url = new URL(incoming.url);
        if (url.pathname === '/upload') {
          const form = await incoming.formData();
          const avatar = form.get('avatar') as File | null;
          return Response.json({
            name: form.get('name'),
            filename: avatar?.name,
            size: avatar?.size,
            text: avatar ? await avatar.text() : null,
          });
        }
        return new Response(new Blob([await incoming.text()], { type: 'text/plain' }));
      },
    });
    try {
      const fd = new FormData();
      fd.append('name', 'Ada');
      fd.append('avatar', new Blob(['png-bytes'], { type: 'image/png' }), 'ada.png');
      const uploadReq = new Request(`http://127.0.0.1:${server.port}/upload`, {
        method: 'POST',
        body: fd,
      });
      const uploadRes = await fetch(uploadReq);
      expect(await uploadRes.json()).toEqual({
        name: 'Ada',
        filename: 'ada.png',
        size: 9,
        text: 'png-bytes',
      });

      const echoRes = await fetch(`http://127.0.0.1:${server.port}/echo`, {
        method: 'POST',
        body: new Blob(['blob-over-http'], { type: 'text/plain' }),
      });
      expect(await echoRes.text()).toBe('blob-over-http');
    } finally {
      server.stop(true);
    }
  });
});

describe('ts_parser ternary parenthesized expression before arrow else-branch', () => {
  it('parses and executes Vite-style ternary comma expressions followed by : () => ...', () => {
    const makeMatcher = (esmExternals: boolean | string[] | ((id: string) => boolean)) => {
      let esmExternalIds: Set<string>;
      const isEsmExternal =
        typeof esmExternals === 'function'
          ? esmExternals
          : Array.isArray(esmExternals)
          ? ((esmExternalIds = new Set(esmExternals)), (id: string) => esmExternalIds.has(id))
          : () => esmExternals;
      return isEsmExternal;
    };

    const arrMatcher = makeMatcher(['vue', 'pinia']);
    expect(arrMatcher('vue')).toBe(true);
    expect(arrMatcher('react')).toBe(false);
    expect(makeMatcher(false)('vue')).toBe(false);

    const pick = (flag: boolean) => (flag ? (42) : () => 99);
    expect(pick(true)).toBe(42);
    expect((pick(false) as () => number)()).toBe(99);
  });
});
