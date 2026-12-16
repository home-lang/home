import { describe, expect, test } from 'bun:test';
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import { MessageChannel, receiveMessageOnPort } from 'node:worker_threads';

describe('Wave 2: node:path (#898-#900) and node:fs (#895-#897) parity', () => {
  test('#898: path.posix and path.win32 preserve lone and paired UTF-16 surrogates', () => {
    const hi = '\ud800';
    const lo = '\udfff';
    const pair = '🚀';
    const p = `/dir/${hi}a/${lo}b/${pair}.txt`;
    expect(path.posix.normalize(p)).toBe(p);
    expect(path.posix.basename(path.posix.dirname(p))).toBe(`${lo}b`);
    expect(path.posix.extname(`/x/${hi}.${lo}`)).toBe(`.${lo}`);
    const parsed = path.posix.parse(p);
    expect(parsed.dir).toBe(`/dir/${hi}a/${lo}b`);
    expect(parsed.base).toBe(`${pair}.txt`);
    expect(path.posix.format(parsed)).toBe(p);
    expect(path.posix.relative(`/dir/${hi}a`, p)).toBe(`${lo}b/${pair}.txt`);

    const wp = `C:\\${hi}dir\\${lo}sub\\${pair}.bin`;
    expect(path.win32.normalize(wp)).toBe(wp);
    expect(path.win32.basename(wp)).toBe(`${pair}.bin`);
    expect(path.win32.dirname(wp)).toBe(`C:\\${hi}dir\\${lo}sub`);
    expect(path.win32.format(path.win32.parse(wp))).toBe(wp);
    expect(path.win32.toNamespacedPath(wp)).toBe(`\\\\?\\${wp}`);
  });

  test('#899: path.win32.relative uses Unicode lowercase comparison and preserves destination spelling', () => {
    // Latin, Greek, Cyrillic, Turkish length-expanding U+0130, supplementary Deseret
    expect(path.win32.relative('C:\\Äpfel\\Ωmega\\Дерево', 'c:\\äpfel\\ωmega\\дерево\\SubDir\\File.TXT')).toBe('SubDir\\File.TXT');
    expect(path.win32.relative('C:\\\u0130stanbul\\Dir', 'c:\\i\u0307stanbul\\dir\\Target.txt')).toBe('Target.txt');
    expect(path.win32.relative('C:\\\uD801\uDC00\\A', 'C:\\\uD801\uDC28\\B\\C')).toBe('..\\B\\C');
    // UNC shares (case-insensitive match vs mismatch)
    expect(path.win32.relative('\\\\Server\\Share\\Dir', '\\\\SERVER\\SHARE\\dir\\Sub\\File.JS')).toBe('Sub\\File.JS');
    expect(path.win32.relative('\\\\ServerA\\Share\\Dir', '\\\\ServerB\\Share\\Dir')).toBe('\\\\ServerB\\Share\\Dir');
    // Different drive letters return full resolved destination
    expect(path.win32.relative('C:\\foo\\bar', 'D:\\baz\\Qux')).toBe('D:\\baz\\Qux');
    // Exact case-insensitive equality yields ''
    expect(path.win32.relative('C:\\Foo\\Ä', 'c:\\foo\\ä')).toBe('');
  });

  test('#900: path.format preserves indexed extension, coercion, getter order, and root identity', () => {
    // Indexed extension check before coercion: ext[0] === '.' prevents double dot
    const dotIndexed = { 0: '.', toString() { return 'txt'; } };
    expect(path.posix.format({ dir: '/a', name: 'f', ext: dotIndexed as unknown as string })).toBe('/a/ftxt');
    expect(path.win32.format({ dir: 'C:\\a', name: 'f', ext: dotIndexed as unknown as string })).toBe('C:\\a\\ftxt');
    // Non-dot truthy non-string ext prepends '.'
    expect(path.posix.format({ dir: '/a', name: 'f', ext: 123 as unknown as string })).toBe('/a/f.123');
    // Falsy ext produces ''
    expect(path.posix.format({ dir: '/a', name: 'f', ext: 0 as unknown as string })).toBe('/a/f');
    expect(path.posix.format({ dir: '/a', name: 'f', ext: false as unknown as string })).toBe('/a/f');
    // Symbol ext throws TypeError on coercion
    expect(() => path.posix.format({ name: 'f', ext: Symbol('x') as unknown as string })).toThrow(TypeError);
    // Direct base return when !dir
    expect(path.posix.format({ base: 42 as unknown as string })).toBe(42 as unknown as string);
    // Getter short-circuit order: base suppresses name & ext
    const order: string[] = [];
    const res = path.posix.format({
      get dir() { order.push('dir'); return '/'; },
      get root() { order.push('root'); return '/'; },
      get base() { order.push('base'); return 'file.js'; },
      get name() { order.push('name'); return 'ignored'; },
      get ext() { order.push('ext'); return '.ignored'; },
    });
    expect(res).toBe('/file.js');
    expect(order).toEqual(['dir', 'base', 'root']);
  });

  test('#896/#897: native recursive readdir supports Buffer Dirents, hex/latin1 async encodings, and zero FD leaks', async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'home-wave2-readdir-'));
    try {
      fs.mkdirSync(path.join(tmp, 'sub', 'deep'), { recursive: true });
      fs.writeFileSync(path.join(tmp, 'root.txt'), 'a');
      fs.writeFileSync(path.join(tmp, 'sub', 'café.txt'), 'b');
      fs.writeFileSync(path.join(tmp, 'sub', 'deep', 'leaf.bin'), 'c');
      fs.symlinkSync('root.txt', path.join(tmp, 'link.txt'));

      const fdBefore = (globalThis as any).__home_tool_fs_fd_count?.() ?? 0;

      // 1. Buffer Dirent sync + recursive
      const syncBufDirents = fs.readdirSync(Buffer.from(tmp), { withFileTypes: true, encoding: 'buffer', recursive: true });
      expect(syncBufDirents.length).toBe(6);
      const cafeEntry = syncBufDirents.find((d: any) => Buffer.isBuffer(d.name) && d.name.toString('utf8') === 'café.txt');
      expect(cafeEntry).toBeDefined();
      expect(Buffer.isBuffer(cafeEntry!.name)).toBe(true);
      expect(Buffer.isBuffer(cafeEntry!.parentPath)).toBe(true);
      expect(cafeEntry!.parentPath.toString('utf8')).toBe(path.join(tmp, 'sub'));
      expect(cafeEntry!.path).toBe(cafeEntry!.parentPath);
      expect(cafeEntry!.isFile()).toBe(true);
      const linkEntry = syncBufDirents.find((d: any) => d.name.toString('utf8') === 'link.txt');
      expect(linkEntry?.isSymbolicLink()).toBe(true);
      const subDirEntry = syncBufDirents.find((d: any) => d.name.toString('utf8') === 'sub');
      expect(subDirEntry?.isDirectory()).toBe(true);

      // 2. Recursive async (promises & callback) with 'hex' and 'buffer' encodings
      const asyncHex = await fs.promises.readdir(tmp, { recursive: true, encoding: 'hex' as any });
      expect(asyncHex).toContain(Buffer.from('sub/café.txt', 'utf8').toString('hex'));

      const cbBufDirents = await new Promise<any[]>((resolve, reject) => {
        fs.readdir(tmp, { withFileTypes: true, encoding: 'buffer', recursive: true }, (err, list) => {
          if (err) reject(err);
          else resolve(list as any[]);
        });
      });
      expect(cbBufDirents.every(d => Buffer.isBuffer(d.name) && Buffer.isBuffer(d.parentPath))).toBe(true);
      expect(cbBufDirents.length).toBe(6);

      // 3. 100x recursive stress loop with strict timing & zero FD leaks
      const t0 = performance.now();
      for (let i = 0; i < 100; i++) {
        const list = fs.readdirSync(tmp, { withFileTypes: true, recursive: true });
        if (list.length !== 6) throw new Error(`Expected 6 entries, got ${list.length}`);
      }
      const elapsed = performance.now() - t0;
      expect(elapsed).toBeLessThan(5000);
      const fdAfter = (globalThis as any).__home_tool_fs_fd_count?.() ?? 0;
      expect(fdAfter).toBe(fdBefore);
    } finally {
      fs.rmSync(tmp, { recursive: true, force: true });
    }
  });

  test('#895: native FileHandle structuredClone & MessagePort transfer ownership, rollback, and cleanup', async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'home-wave2-fh-'));
    const f1 = path.join(tmp, 'one.txt');
    const f2 = path.join(tmp, 'two.txt');
    const f3 = path.join(tmp, 'three.txt');
    fs.writeFileSync(f1, 'hello-transferred-fd');
    fs.writeFileSync(f2, 'rollback-preserved');
    fs.writeFileSync(f3, 'unused-cleanup');
    const fdValid = (globalThis as any).__home_tool_fs_fd_valid as ((fd: number) => boolean) | undefined;

    try {
      // 1. Direct MessageChannel transfer with cycle + alias identity + plain duck data
      const h1 = await fs.promises.open(f1, 'r');
      const origFd1 = h1.fd;
      if (fdValid) expect(fdValid(origFd1)).toBe(true);

      const mc = new MessageChannel();
      const payload: any = { first: h1, list: [h1], map: new Map([['k', h1]]), set: new Set([h1]), plain: { fd: origFd1 } };
      payload.self = payload;
      mc.port1.postMessage(payload, [h1 as any]);

      // Source handle is now detached & EBADF
      expect(h1.fd).toBe(-1);
      await expect(h1.read(Buffer.alloc(4), 0, 4, 0)).rejects.toMatchObject({ code: 'EBADF' });

      const recv = receiveMessageOnPort(mc.port2)?.message;
      expect(recv).toBeDefined();
      expect(recv.self).toBe(recv);
      expect(recv.first).toBe(recv.list[0]);
      expect(recv.map.get('k')).toBe(recv.first);
      expect(recv.set.has(recv.first)).toBe(true);
      expect(recv.plain).toEqual({ fd: origFd1 });
      expect(recv.plain).not.toBe(recv.first);

      // Receiver performs real FD I/O
      const buf = Buffer.alloc(32);
      const { bytesRead } = await recv.first.read(buf, 0, 32, 0);
      expect(buf.subarray(0, bytesRead).toString('utf8')).toBe('hello-transferred-fd');
      await recv.first.close();
      if (fdValid) expect(fdValid(origFd1)).toBe(false);
      mc.port1.close();
      mc.port2.close();

      // 2. Duplicate transfer entry & atomic rollback on uncloneable payload
      const h2 = await fs.promises.open(f2, 'r');
      expect(() => structuredClone({ h2 }, { transfer: [h2 as any, h2 as any] })).toThrow();
      expect(() => structuredClone({ h2, bad: () => {} }, { transfer: [h2 as any] })).toThrow();
      // Rollback preserved h2 open & readable!
      expect(h2.fd).toBeGreaterThanOrEqual(0);
      expect((await h2.readFile('utf8'))).toBe('rollback-preserved');
      // Direct structuredClone transfer succeeds
      const clonedH2 = structuredClone(h2, { transfer: [h2 as any] });
      expect(h2.fd).toBe(-1);
      expect(await clonedH2.readFile('utf8')).toBe('rollback-preserved');
      await clonedH2.close();

      // 3. Unused transferList entry closes FD cleanly
      const h3 = await fs.promises.open(f3, 'r');
      const origFd3 = h3.fd;
      structuredClone({ noHandleHere: true }, { transfer: [h3 as any] });
      expect(h3.fd).toBe(-1);
      if (fdValid) expect(fdValid(origFd3)).toBe(false);
    } finally {
      fs.rmSync(tmp, { recursive: true, force: true });
    }
  });
});
