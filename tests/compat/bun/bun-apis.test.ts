import { Database } from 'bun:sqlite';
import {
  afterEach,
  beforeEach,
  describe,
  expect,
  it,
  jest,
  mock,
  spyOn,
  test,
} from 'bun:test';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

describe('Bun compatibility: bun:test runner & matchers', () => {
  let hookLog: string[] = [];

  beforeEach(() => {
    hookLog = ['before'];
  });

  afterEach(() => {
    hookLog.push('after');
  });

  test('core matchers, .not, numeric, string, collection, error', () => {
    expect(hookLog).toEqual(['before']);
    expect(1 + 1).toBe(2);
    expect(1 + 1).not.toBe(3);
    expect({ a: 1, b: [2, 3] }).toEqual({ a: 1, b: [2, 3] });
    expect({ a: 1, b: 2, c: 3 }).toMatchObject({ a: 1, c: 3 });
    expect(true).toBeTruthy();
    expect(0).toBeFalsy();
    expect(null).toBeNull();
    expect(undefined).toBeUndefined();
    expect('defined').toBeDefined();
    expect(NaN).toBeNaN();
    expect(0.1 + 0.2).toBeCloseTo(0.3, 5);
    expect(10).toBeGreaterThan(5);
    expect(10).toBeGreaterThanOrEqual(10);
    expect(3).toBeLessThan(5);
    expect(3).toBeLessThanOrEqual(3);
    expect('hello world').toContain('world');
    expect('hello world').toMatch(/^hello/);
    expect([1, 2, 3]).toContain(2);
    expect([1, 2, 3]).toHaveLength(3);
    expect({ nested: { key: 99 } }).toHaveProperty('nested.key', 99);
    expect(new Date()).toBeInstanceOf(Date);
    expect(() => { throw new RangeError('bad range'); }).toThrow(RangeError);
    expect(() => { throw new Error('boom'); }).toThrow('boom');
  });

  test('async resolves and rejects matchers', async () => {
    await expect(Promise.resolve(42)).resolves.toBe(42);
    await expect(Promise.reject(new Error('nope'))).rejects.toThrow('nope');
  });

  test('asymmetric matchers and mocks', () => {
    expect({ id: 7, name: 'home', tags: ['zig', 'ts'] }).toEqual({
      id: expect.any(Number),
      name: expect.stringContaining('om'),
      tags: expect.arrayContaining(['ts']),
    });
    const fn = mock((x: number) => x + 1);
    expect(fn(4)).toBe(5);
    expect(fn(9)).toBe(10);
    expect(fn).toHaveBeenCalled();
    expect(fn).toHaveBeenCalledTimes(2);
    expect(fn).toHaveBeenCalledWith(4);
    expect(fn).toHaveBeenLastCalledWith(9);
    expect(fn).toHaveReturnedWith(10);

    const obj = { greet: (who: string) => `hi ${who}` };
    const spy = spyOn(obj, 'greet');
    expect(obj.greet('chris')).toBe('hi chris');
    expect(spy).toHaveBeenCalledWith('chris');
    spy.mockRestore();

    const jfn = jest.fn((a: number, b: number) => a * b);
    expect(jfn(3, 4)).toBe(12);
    expect(jfn).toHaveBeenCalledTimes(1);
  });

  test.each([
    [1, 2, 3],
    [10, 20, 30],
    [-5, 5, 0],
  ])('test.each adds %d + %d = %d', (a, b, sum) => {
    expect(a + b).toBe(sum);
  });

  test.failing('test.failing passes when assertion fails', () => {
    expect(1).toBe(2);
  });

  it.skipIf(false)('skipIf(false) runs', () => {
    expect(true).toBeTrue();
  });
});

describe('Bun compatibility: Bun.* utilities', () => {
  test('Bun.deepEquals, escapeHTML, stripANSI, stringWidth, inspect', () => {
    expect(Bun.deepEquals({ a: [1, 2] }, { a: [1, 2] })).toBe(true);
    expect(Bun.deepEquals({ a: 1 }, { a: 1, b: undefined }, false)).toBe(true);
    expect(Bun.deepEquals({ a: 1 }, { a: 1, b: undefined }, true)).toBe(false);
    expect(Bun.escapeHTML('<script>"a" & \'b\'</script>')).toBe('&lt;script&gt;&quot;a&quot; &amp; &#x27;b&#x27;&lt;/script&gt;');
    expect(Bun.stripANSI('\x1b[31mred\x1b[0m text')).toBe('red text');
    expect(Bun.stringWidth('hello')).toBe(5);
    expect(Bun.stringWidth('\x1b[32mhello\x1b[0m')).toBe(5);
    expect(Bun.inspect({ k: 'v' })).toContain('k:');
    expect(Bun.inspect.table([{ a: 1, b: 2 }])).toContain('│');
  });

  test('Bun.hash, Bun.CryptoHasher, Bun.randomUUIDv7', () => {
    const h1 = Bun.hash('hello world');
    const h2 = Bun.hash('hello world');
    const h3 = Bun.hash('hello world!');
    expect(h1).toBe(h2);
    expect(h1).not.toBe(h3);
    expect(Bun.hash.crc32('123456789')).toBe(0xcbf43926);
    expect(Bun.hash.adler32('Wikipedia')).toBe(0x11e60398);

    const hasher = new Bun.CryptoHasher('sha256');
    hasher.update('hello');
    expect(hasher.digest('hex')).toBe('2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824');

    const uuid7 = Bun.randomUUIDv7();
    expect(uuid7).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
  });

  test('Bun.gzipSync/gunzipSync and deflateSync/inflateSync', () => {
    const raw = new TextEncoder().encode('Bun compression test payload '.repeat(25));
    const gz = Bun.gzipSync(raw);
    expect(new TextDecoder().decode(Bun.gunzipSync(gz))).toBe(new TextDecoder().decode(raw));
    const df = Bun.deflateSync(raw);
    expect(new TextDecoder().decode(Bun.inflateSync(df))).toBe(new TextDecoder().decode(raw));
  });

  test('Bun.semver, Bun.JSONL, Bun.JSON5, Bun.TOML, Bun.YAML, Bun.markdown', () => {
    expect(Bun.semver.satisfies('1.2.3', '^1.0.0')).toBe(true);
    expect(Bun.semver.satisfies('2.0.0', '^1.0.0')).toBe(false);
    expect(Bun.semver.order('1.2.3', '1.2.4')).toBe(-1);
    expect(Bun.semver.order('2.0.0', '1.9.9')).toBe(1);
    expect(Bun.semver.order('1.0.0', '1.0.0')).toBe(0);

    expect(Bun.JSONL.parse('{"a":1}\n{"b":2}\n')).toEqual([{ a: 1 }, { b: 2 }]);
    expect(Bun.JSON5.parse('{ a: 1, b: \'two\', /* comment */ }')).toEqual({ a: 1, b: 'two' });
    expect(Bun.TOML.parse('[pkg]\nname = "home"\nport = 8080\nenabled = true\n')).toEqual({
      pkg: { name: 'home', port: 8080, enabled: true },
    });
    expect(Bun.YAML.parse('name: home\nitems:\n  - one\n  - two\n')).toEqual({
      name: 'home',
      items: ['one', 'two'],
    });
    expect(Bun.markdown.html('# Hello **Home**')).toContain('<strong>Home</strong>');
  });

  test('Bun.Cookie & Bun.CookieMap', () => {
    const cookie = new Bun.Cookie('session', 'abc123', {
      httpOnly: true,
      secure: true,
      sameSite: 'strict',
      path: '/',
    });
    const serialized = cookie.serialize();
    expect(serialized).toContain('session=abc123');
    expect(serialized).toContain('HttpOnly');
    expect(serialized).toContain('Secure');
    const parsed = Bun.Cookie.parse(serialized);
    expect(parsed.name).toBe('session');
    expect(parsed.value).toBe('abc123');
    expect(parsed.httpOnly).toBe(true);
    expect(parsed.secure).toBe(true);

    const map = new Bun.CookieMap('a=1; b=2');
    expect(map.get('a')).toBe('1');
    expect(map.has('b')).toBe(true);
    map.set('c', '3', { path: '/' });
    expect(map.get('c')).toBe('3');
    map.delete('a');
    expect(map.has('a')).toBe(false);
    expect(map.toSetCookieHeaders().length).toBeGreaterThanOrEqual(2);
  });

  test('Bun.file, Bun.write, Bun.pathToFileURL, Bun.fileURLToPath, Bun.nanoseconds, Bun.sleep', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-bun-compat-'));
    try {
      const target = path.join(dir, 'data.json');
      await Bun.write(target, JSON.stringify({ hello: 'bun' }));
      const f = Bun.file(target);
      expect(await f.exists()).toBe(true);
      expect(await f.json()).toEqual({ hello: 'bun' });
      expect(await f.text()).toBe('{"hello":"bun"}');

      const u = Bun.pathToFileURL(target);
      expect(Bun.fileURLToPath(u)).toBe(target);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }

    const t0 = Bun.nanoseconds();
    await Bun.sleep(5);
    const t1 = Bun.nanoseconds();
    expect(t1).toBeGreaterThan(t0);

    const merged = Bun.concatArrayBuffers([new Uint8Array([1, 2]).buffer, new Uint8Array([3, 4]).buffer]);
    expect(Array.from(new Uint8Array(merged))).toEqual([1, 2, 3, 4]);
  });

  test('bun:sqlite in-memory CRUD & transactions', () => {
    const db = new Database(':memory:');
    db.exec('CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL, qty INTEGER)');
    const insert = db.query('INSERT INTO items (name, qty) VALUES (?, ?)');
    insert.run('apple', 3);
    insert.run('banana', 7);
    const rows = db.query('SELECT name, qty FROM items ORDER BY id').all() as Array<{ name: string; qty: number }>;
    expect(rows).toEqual([
      { name: 'apple', qty: 3 },
      { name: 'banana', qty: 7 },
    ]);
    const one = db.query('SELECT qty FROM items WHERE name = ?').get('banana') as { qty: number };
    expect(one.qty).toBe(7);
    db.close();
  });

  test('Bun.RedisClient reads a null array as null, nested ones too', async () => {
    const server = Bun.listen({
      hostname: '127.0.0.1',
      port: 0,
      socket: {
        data(socket, data) {
          const command = data.toString();
          if (/HELLO/i.test(command)) socket.write('%1\r\n+proto\r\n:3\r\n');
          else if (command.includes('NESTED')) socket.write('*2\r\n*-1\r\n:1\r\n');
          else socket.write('*-1\r\n');
        },
      },
    });
    const client = new Bun.RedisClient(`redis://127.0.0.1:${server.port}`, { autoReconnect: false });
    try {
      expect(await client.send('MISSING', [])).toBeNull();
      expect(await client.send('NESTED', [])).toEqual([null, 1]);
    } finally {
      client.close();
      server.stop(true);
    }
  });

  test('HTMLRewriter streams a Response and keeps its place between chunks', async () => {
    const chunks = ['<div><p cla', 'ss="a">one <b>t', 'wo</b></p><script>if (a<b) x("</scr', 'ipts>")</script><!-- no', 'te --></div>'];
    let source: ReadableStreamDefaultController<Uint8Array> | undefined;
    const input = new Response(new ReadableStream<Uint8Array>({ start(controller) { source = controller; } }));
    const send = (text: string) => source!.enqueue(new TextEncoder().encode(text));
    let bold = '';
    const reader = new HTMLRewriter()
      .on('div', { element(el) { el.append('[end]'); } })
      .on('div > p.a', { element(el) { el.setAttribute('x', '1'); } })
      .on('p b', { text(t) { bold += t.text; if (t.lastInTextNode) bold += '|'; } })
      .on('script', { text(t) { if (t.lastInTextNode) t.after('/**/', { html: true }); } })
      .transform(input)
      .body!.getReader();
    const decoder = new TextDecoder();
    send(chunks[0]);
    let html = decoder.decode((await reader.read()).value, { stream: true });
    expect(html).toStartWith('<div>');
    for (const chunk of chunks.slice(1)) send(chunk);
    source!.close();
    for (let next = await reader.read(); !next.done; next = await reader.read()) html += decoder.decode(next.value, { stream: true });
    expect(html).toBe('<div><p class="a" x="1">one <b>two</b></p><script>if (a<b) x("</scripts>")/**/</script><!-- note -->[end]</div>');
    expect(bold).toBe('two|');
  });

  test('Bun.$ tagged shell template supports .cwd(), .env(), .quiet(), .nothrow(), and .text() (#1039)', async () => {
    const bunMod = await import('bun');
    expect(typeof bunMod.$).toBe('function');
    expect(typeof Bun.$).toBe('function');

    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-bun-shell-'));
    try {
      const greeting = 'hello world';
      const out = await bunMod.$`echo ${greeting}`.cwd(dir).quiet().text();
      expect(out.trim()).toBe('hello world');

      const pwdOut = await Bun.$`pwd`.cwd(dir).quiet().text();
      expect(fs.realpathSync(pwdOut.trim())).toBe(fs.realpathSync(dir));

      const envOut = await Bun.$`printf %s "$HOME_SHELL_TEST_VAR"`.env({ ...process.env, HOME_SHELL_TEST_VAR: 'ok-1039' }).quiet().text();
      expect(envOut).toBe('ok-1039');

      const failed = await Bun.$`exit 7`.nothrow().quiet();
      expect(failed.exitCode).toBe(7);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });
});
