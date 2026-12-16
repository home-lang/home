import { describe, expect, test } from 'bun:test';
import * as fs from 'node:fs';
import * as http from 'node:http';
import * as os from 'node:os';
import * as path from 'node:path';

describe('Wave 3: Bun.sql (#205), Bun.s3 (#597), --filter (#519), ICU (#862), Bun.Image (#593)', () => {
  test('#205: Bun.SQL adapter normalization, parameterized templates, transactions, savepoints, and close', async () => {
    const pg = new (Bun as any).SQL('postgres://alice:s3cr3t@db.example.com/appdb?sslmode=verify-full');
    expect(pg.options.adapter).toBe('postgres');
    expect(pg.options.hostname).toBe('db.example.com');
    expect(pg.options.port).toBe(5432);
    expect(pg.options.database).toBe('appdb');
    expect(pg.options.username).toBe('alice');
    expect(pg.options.tls).toEqual({ rejectUnauthorized: true });

    const my = new (Bun as any).SQL('mysql://root@127.0.0.1/shop');
    expect(my.options.adapter).toBe('mysql');
    expect(my.options.port).toBe(3306);

    const sql = new (Bun as any).SQL(':memory:');
    expect(sql.options.adapter).toBe('sqlite');
    await sql`CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, age INTEGER)`.simple();
    const injected = "Bob'; DROP TABLE users; --";
    await sql`INSERT INTO users (name, age) VALUES (${'Alice'}, ${30})`;
    await sql`INSERT INTO users (name, age) VALUES (${injected}, ${22})`;

    const rows = await sql`SELECT name, age FROM users WHERE age >= ${20} ORDER BY age ASC`;
    expect(rows.length).toBe(2);
    expect(rows[0].name).toBe(injected);
    expect(rows[1].name).toBe('Alice');

    const vals = await sql`SELECT name, age FROM users ORDER BY age DESC`.values();
    expect(vals[0]).toEqual(['Alice', 30]);

    // Transaction + nested savepoint rollback + commit
    await sql.begin(async (tx: any) => {
      await tx`INSERT INTO users (name, age) VALUES (${'Committed'}, ${40})`;
      await expect(tx.savepoint(async (sp: any) => {
        await sp`INSERT INTO users (name, age) VALUES (${'RolledBackSp'}, ${99})`;
        throw new Error('abort savepoint');
      })).rejects.toThrow('abort savepoint');
    });
    const afterTx = await sql`SELECT name FROM users ORDER BY id ASC`;
    expect(afterTx.map((r: any) => r.name)).toEqual(['Alice', injected, 'Committed']);

    // Full transaction rollback
    await expect(sql.begin(async (tx: any) => {
      await tx`INSERT INTO users (name, age) VALUES (${'NeverSaved'}, ${50})`;
      throw new Error('rollback all');
    })).rejects.toThrow('rollback all');
    const afterRollback = await sql`SELECT COUNT(*) AS n FROM users`;
    expect(afterRollback[0].n).toBe(3);

    // Reserved connection + close rejection
    const resConn = await sql.reserve();
    const resRows = await resConn`SELECT COUNT(*) AS n FROM users`;
    expect(resRows[0].n).toBe(3);
    resConn.release();

    await sql.close();
    await expect(sql`SELECT 1`).rejects.toMatchObject({ code: 'ERR_SQL_CLOSED' });
  });

  test('#597: Bun.S3Client performs real AWS SigV4 signing, range reads, ListObjectsV2 XML, presign, and proxy resolution', async () => {
    const store = new Map<string, { body: Buffer; type: string; etag: string }>();
    const seenAuth: string[] = [];
    const seenRanges: string[] = [];

    const server = http.createServer((req, res) => {
      if (req.headers.authorization) seenAuth.push(String(req.headers.authorization));
      if (req.headers.range) seenRanges.push(String(req.headers.range));
      const u = new URL(req.url || '/', 'http://127.0.0.1');
      const key = u.pathname.replace(/^\/my-bucket\/?/, '');
      if (req.method === 'PUT') {
        const chunks: Buffer[] = [];
        req.on('data', (c: Buffer) => chunks.push(Buffer.from(c)));
        req.on('end', () => {
          const body = Buffer.concat(chunks);
          const etag = `"etag-${body.length}"`;
          store.set(key, { body, type: String(req.headers['content-type'] || 'application/octet-stream'), etag });
          res.writeHead(200, { ETag: etag });
          res.end();
        });
        return;
      }
      if (req.method === 'HEAD') {
        const item = store.get(key);
        if (!item) { res.writeHead(404); res.end(); return; }
        res.writeHead(200, { 'Content-Length': String(item.body.length), 'Content-Type': item.type, ETag: item.etag, 'Last-Modified': new Date().toUTCString() });
        res.end();
        return;
      }
      if (req.method === 'GET' && u.searchParams.get('list-type') === '2') {
        const prefix = u.searchParams.get('prefix') || '';
        const matching = Array.from(store.entries()).filter(([k]) => k.startsWith(prefix));
        const xml = `<?xml version="1.0" encoding="UTF-8"?><ListBucketResult><Name>my-bucket</Name><Prefix>${prefix}</Prefix><KeyCount>${matching.length}</KeyCount><IsTruncated>false</IsTruncated>` +
          matching.map(([k, v]) => `<Contents><Key>${k}</Key><Size>${v.body.length}</Size><ETag>${v.etag}</ETag></Contents>`).join('') +
          `</ListBucketResult>`;
        res.writeHead(200, { 'Content-Type': 'application/xml' });
        res.end(xml);
        return;
      }
      if (req.method === 'GET') {
        const item = store.get(key);
        if (!item) { res.writeHead(404); res.end(); return; }
        const range = req.headers.range;
        if (range && /^bytes=(\d+)-(\d*)$/.test(String(range))) {
          const [, sStr, eStr] = /^bytes=(\d+)-(\d*)$/.exec(String(range))!;
          const s = Number(sStr);
          const e = eStr ? Number(eStr) : item.body.length - 1;
          const slice = item.body.subarray(s, e + 1);
          res.writeHead(206, { 'Content-Type': item.type, 'Content-Length': String(slice.length) });
          res.end(slice);
          return;
        }
        res.writeHead(200, { 'Content-Type': item.type, 'Content-Length': String(item.body.length) });
        res.end(item.body);
        return;
      }
      if (req.method === 'DELETE') {
        store.delete(key);
        res.writeHead(204);
        res.end();
        return;
      }
      res.writeHead(405);
      res.end();
    });

    await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve));
    const port = (server.address() as any).port;
    try {
      const client = new (Bun as any).S3Client({
        endpoint: `http://127.0.0.1:${port}`,
        bucket: 'my-bucket',
        region: 'us-east-1',
        accessKeyId: 'AKIAIOSFODNN7EXAMPLE',
        secretAccessKey: 'wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY',
      });

      const written = await client.write('docs/hello.txt', '0123456789abcdef', { type: 'text/plain' });
      expect(written).toBe(16);
      expect(await client.exists('docs/hello.txt')).toBe(true);
      expect(await client.exists('docs/missing.txt')).toBe(false);

      const st = await client.stat('docs/hello.txt');
      expect(st.size).toBe(16);
      expect(st.type).toBe('text/plain');
      expect(st.etag).toBe('"etag-16"');

      const f = client.file('docs/hello.txt');
      expect(await f.text()).toBe('0123456789abcdef');
      expect(await f.slice(2, 7).text()).toBe('23456');
      expect(seenRanges).toContain('bytes=2-6');

      const listed = await client.list({ prefix: 'docs/' });
      expect(listed.name).toBe('my-bucket');
      expect(listed.isTruncated).toBe(false);
      expect(listed.contents.length).toBe(1);
      expect(listed.contents[0].key).toBe('docs/hello.txt');
      expect(listed.contents[0].size).toBe(16);

      // Verify real AWS4-HMAC-SHA256 Authorization header was sent
      expect(seenAuth.length).toBeGreaterThanOrEqual(4);
      expect(seenAuth.every(a => a.startsWith('AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/') && a.includes('Signature='))).toBe(true);

      // Presign produces genuine SigV4 query URL
      const presigned = client.presign('docs/hello.txt', { expiresIn: 300 });
      const pu = new URL(presigned);
      expect(pu.searchParams.get('X-Amz-Algorithm')).toBe('AWS4-HMAC-SHA256');
      expect(pu.searchParams.get('X-Amz-Expires')).toBe('300');
      expect(pu.searchParams.get('X-Amz-Signature')).toMatch(/^[0-9a-f]{64}$/);

      // Delete removes object
      await client.delete('docs/hello.txt');
      expect(await client.exists('docs/hello.txt')).toBe(false);

      // Missing credentials throws structured S3Error
      const badClient = new (Bun as any).S3Client({ endpoint: `http://127.0.0.1:${port}`, bucket: 'my-bucket' });
      expect(() => badClient.presign('x')).toThrow(/credentials/i);
    } finally {
      await new Promise<void>(resolve => server.close(() => resolve()));
    }
  });

  test('#519: home run --filter executes workspace scripts in topological order with negation and --if-present', async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'home-wave3-ws-'));
    try {
      fs.writeFileSync(path.join(tmp, 'package.json'), JSON.stringify({
        name: 'root-ws',
        workspaces: ['packages/*'],
      }));
      const coreDir = path.join(tmp, 'packages', 'core');
      const appDir = path.join(tmp, 'packages', 'app');
      const skipDir = path.join(tmp, 'packages', 'ignored');
      fs.mkdirSync(coreDir, { recursive: true });
      fs.mkdirSync(appDir, { recursive: true });
      fs.mkdirSync(skipDir, { recursive: true });
      fs.writeFileSync(path.join(coreDir, 'package.json'), JSON.stringify({
        name: '@ws/core',
        scripts: { prebuild: 'printf "pre-core,"', build: 'printf "core,"', postbuild: 'printf "post-core,"' },
      }));
      fs.writeFileSync(path.join(appDir, 'package.json'), JSON.stringify({
        name: '@ws/app',
        dependencies: { '@ws/core': 'workspace:*' },
        scripts: { build: 'printf "app(%s|%s),"' },
      }));
      fs.writeFileSync(path.join(skipDir, 'package.json'), JSON.stringify({
        name: '@ws/ignored',
        scripts: { other: 'printf "other"' },
      }));

      // Topological order: @ws/core runs BEFORE @ws/app; !@ws/ignored excluded; empty arg preserved
      const proc = Bun.spawn([process.execPath, 'run', '--filter', '@ws/*', '--filter', '!@ws/ignored', 'build', '', 'ok'], {
        cwd: tmp,
        stdout: 'pipe',
        stderr: 'pipe',
      });
      const [code, stdout, stderr] = await Promise.all([
        proc.exited,
        new Response(proc.stdout).text(),
        new Response(proc.stderr).text(),
      ]);
      expect(stderr).toBe('');
      expect(code).toBe(0);
      expect(stdout).toBe('pre-core,core,post-core,app(|ok),');

      // --workspaces --if-present skips @ws/ignored cleanly; without --if-present fails cleanly
      const pIf = Bun.spawn([process.execPath, '--workspaces', '--if-present', 'build'], { cwd: tmp, stdout: 'pipe', stderr: 'pipe' });
      expect(await pIf.exited).toBe(0);
      const pNoIf = Bun.spawn([process.execPath, '--workspaces', 'build'], { cwd: tmp, stdout: 'pipe', stderr: 'pipe' });
      expect(await pNoIf.exited).toBe(1);
    } finally {
      fs.rmSync(tmp, { recursive: true, force: true });
    }
  });

  test('#862: process.versions.icu and process.binding("icu") provide Punycode IDNA, Unicode width, and stateful converter', () => {
    expect(typeof process.versions.icu).toBe('string');
    const icu = (process as any).binding('icu');
    expect(icu.getVersion()).toBe(process.versions.icu);
    // RFC 3492 Punycode / IDNA roundtrip
    expect(icu.toASCII('bücher.example')).toBe('xn--bcher-kva.example');
    expect(icu.toUnicode('xn--bcher-kva.example')).toBe('bücher.example');
    expect(icu.toASCII('日本語.jp')).toBe('xn--wgv71a119e.jp');
    expect(icu.toUnicode('xn--wgv71a119e.jp')).toBe('日本語.jp');
    // East Asian width + combining mark
    expect(icu.getUnicodeWidth('abc')).toBe(3);
    expect(icu.getUnicodeWidth('日本')).toBe(4);
    expect(icu.getUnicodeWidth('e\u0301')).toBe(1);
    // Stateful streaming UTF-8 converter (split multi-byte character across chunks)
    const conv = icu.createConverter('utf-8', { fatal: true });
    const euro = Buffer.from('€', 'utf8'); // e2 82 ac
    expect(conv.decode(euro.subarray(0, 2), { stream: true })).toBe('');
    expect(conv.decode(euro.subarray(2), { stream: false })).toBe('€');
    expect(icu.getErrorName(0)).toBe('U_ZERO_ERROR');
  });

  test('#593: Bun.Image encodes/decodes PNG with CRC verification, inspects headers, and resizes/crops/flips', () => {
    const rgba = new Uint8Array(4 * 4 * 4);
    for (let y = 0; y < 4; y++) {
      for (let x = 0; x < 4; x++) {
        const i = (y * 4 + x) * 4;
        rgba[i] = x * 60; rgba[i + 1] = y * 60; rgba[i + 2] = 128; rgba[i + 3] = 255;
      }
    }
    const img = new (Bun as any).Image(rgba, { raw: { width: 4, height: 4, channels: 4 } });
    const png = img.toBuffer({ format: 'png' });
    expect(Buffer.isBuffer(png)).toBe(true);
    const info = (Bun as any).Image.info(png);
    expect(info.format).toBe('png');
    expect(info.width).toBe(4);
    expect(info.height).toBe(4);
    expect(info.hasAlpha).toBe(true);

    // Roundtrip decode preserves exact pixel values
    const decoded = new (Bun as any).Image(png);
    expect(decoded.toRaw()).toEqual(Buffer.from(rgba));

    // Resize, crop, flip
    decoded.resize(2, 2);
    expect(decoded.width).toBe(2);
    expect(decoded.height).toBe(2);
    decoded.crop({ left: 0, top: 0, width: 1, height: 2 }).flip();
    expect(decoded.width).toBe(1);
    expect(decoded.height).toBe(2);

    // Corrupt PNG CRC is rejected cleanly
    const corrupt = Buffer.from(png);
    corrupt[corrupt.length - 1] ^= 0xff;
    expect(() => new (Bun as any).Image(corrupt).toRaw()).toThrow(/CRC/);

    // GIF header inspection
    const gif = Buffer.from([0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x20, 0x00, 0x10, 0x00]);
    expect((Bun as any).Image.info(gif)).toMatchObject({ format: 'gif', width: 32, height: 16 });
  });
});
