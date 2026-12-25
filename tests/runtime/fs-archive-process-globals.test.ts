import { describe, expect, test } from 'bun:test';
import { fork, spawnSync } from 'node:child_process';
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';

describe('fs.Stats, utimes/futimes/lutimes, watchFile, Bun.Archive, navigator, reportError, execve, and IPC (#1154)', () => {
  test('fs.Stats, F_OK/R_OK/W_OK/X_OK, and utimes/futimes/lutimes work', async () => {
    expect(fs.F_OK).toBe(0);
    expect(fs.R_OK).toBe(4);
    expect(fs.W_OK).toBe(2);
    expect(fs.X_OK).toBe(1);

    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-fs-1154-'));
    try {
      const file = path.join(dir, 'sample.txt');
      fs.writeFileSync(file, 'hello');
      const st = fs.statSync(file);
      expect(st instanceof fs.Stats).toBe(true);
      expect(st.isFile()).toBe(true);
      expect(st.isDirectory()).toBe(false);

      const targetSec = 1700000123;
      await new Promise<void>((resolve, reject) => {
        fs.utimes(file, targetSec, targetSec, (err) => (err ? reject(err) : resolve()));
      });
      expect(Math.floor(fs.statSync(file).mtimeMs / 1000)).toBe(targetSec);

      const fd = fs.openSync(file, 'r+');
      try {
        const fdTargetSec = 1700000456;
        fs.futimesSync(fd, fdTargetSec, fdTargetSec);
        expect(Math.floor(fs.fstatSync(fd).mtimeMs / 1000)).toBe(fdTargetSec);

        const fdTargetSec2 = 1700000789;
        await new Promise<void>((resolve, reject) => {
          fs.futimes(fd, fdTargetSec2, fdTargetSec2, (err) => (err ? reject(err) : resolve()));
        });
        expect(Math.floor(fs.fstatSync(fd).mtimeMs / 1000)).toBe(fdTargetSec2);
      } finally {
        fs.closeSync(fd);
      }

      const link = path.join(dir, 'sym.txt');
      fs.symlinkSync(file, link);
      const linkSec = 1700000999;
      await new Promise<void>((resolve, reject) => {
        fs.lutimes(link, linkSec, linkSec, (err) => (err ? reject(err) : resolve()));
      });
      expect(Math.floor(fs.lstatSync(link).mtimeMs / 1000)).toBe(linkSec);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('fs.watchFile and fs.unwatchFile detect modifications and stop cleanly', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-watchfile-'));
    const file = path.join(dir, 'watched.txt');
    fs.writeFileSync(file, 'initial');
    try {
      const changed = await new Promise<{ currSize: number; prevSize: number }>((resolve, reject) => {
        const timer = setTimeout(() => {
          fs.unwatchFile(file);
          reject(new Error('watchFile timed out'));
        }, 4000);
        const listener = (curr: fs.Stats, prev: fs.Stats) => {
          if (curr.size !== prev.size) {
            clearTimeout(timer);
            fs.unwatchFile(file, listener);
            resolve({ currSize: curr.size, prevSize: prev.size });
          }
        };
        fs.watchFile(file, { interval: 25 }, listener);
        setTimeout(() => fs.writeFileSync(file, 'updated payload!'), 80);
      });
      expect(changed.prevSize).toBe(7);
      expect(changed.currSize).toBe(16);
    } finally {
      fs.unwatchFile(file);
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('Bun.Archive creates, reads, gzips, writes, and extracts tar archives', async () => {
    const archive = new Bun.Archive({
      'hello.txt': 'Hello, Archive!',
      'nested/bin.dat': new Uint8Array([10, 20, 30, 40]),
    });
    const bytes = await archive.bytes();
    expect(bytes instanceof Uint8Array).toBe(true);
    expect(bytes.byteLength).toBeGreaterThanOrEqual(1024);

    const blob = await archive.blob();
    expect(blob instanceof Blob).toBe(true);
    expect(blob.size).toBe(bytes.byteLength);

    const parsed = new Bun.Archive(bytes);
    const files = await parsed.files();
    expect(files instanceof Map).toBe(true);
    expect(files.size).toBe(2);
    expect(await files.get('hello.txt')!.text()).toBe('Hello, Archive!');
    expect(Array.from(new Uint8Array(await files.get('nested/bin.dat')!.arrayBuffer()))).toEqual([10, 20, 30, 40]);

    const gz = new Bun.Archive({ 'a.txt': 'gzipped content' }, { compress: 'gzip' });
    const gzBytes = await gz.bytes();
    expect(gzBytes[0]).toBe(0x1f);
    expect(gzBytes[1]).toBe(0x8b);
    const gzFiles = await new Bun.Archive(gzBytes).files();
    expect(await gzFiles.get('a.txt')!.text()).toBe('gzipped content');

    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-archive-'));
    try {
      const count = await parsed.extract(dir);
      expect(count).toBe(2);
      expect(fs.readFileSync(path.join(dir, 'hello.txt'), 'utf8')).toBe('Hello, Archive!');
      expect(Array.from(fs.readFileSync(path.join(dir, 'nested/bin.dat')))).toEqual([10, 20, 30, 40]);

      const outTar = path.join(dir, 'written.tar');
      await Bun.Archive.write(outTar, { 'w.txt': 'from-write' });
      const wFiles = await new Bun.Archive(fs.readFileSync(outTar)).files();
      expect(await wFiles.get('w.txt')!.text()).toBe('from-write');
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('navigator, reportError, process.execve, and process IPC properties work', () => {
    expect(typeof navigator).toBe('object');
    expect(typeof navigator.userAgent).toBe('string');
    expect(navigator.userAgent.length).toBeGreaterThan(0);
    expect(navigator.hardwareConcurrency).toBeGreaterThanOrEqual(1);

    expect(typeof reportError).toBe('function');
    const rErr = spawnSync(
      process.execPath,
      [
        '-e',
        'let seen = ""; process.on("uncaughtException", (e) => { seen = e.message; }); reportError(new Error("reported-1154")); console.log("SEEN:" + seen);',
      ],
      { encoding: 'utf8', timeout: 10000 },
    );
    expect(rErr.status).toBe(0);
    expect(rErr.stdout.trim()).toBe('SEEN:reported-1154');

    expect('connected' in process).toBe(true);
    expect('send' in process).toBe(true);
    expect('disconnect' in process).toBe(true);
    expect(process.connected).toBe(false);

    expect(typeof process.execve).toBe('function');
    const r = spawnSync(
      process.execPath,
      ['-e', 'process.execve("/bin/echo", ["/bin/echo", "EXECVE_OK"], { PATH: "/bin:/usr/bin" });'],
      { encoding: 'utf8', timeout: 10000 },
    );
    expect(r.status).toBe(0);
    expect(r.stdout.trim()).toBe('EXECVE_OK');
  });

  test('child_process.fork IPC sends and receives messages via process.send / disconnect / connected', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-ipc-'));
    const childScript = path.join(dir, 'child.mjs');
    fs.writeFileSync(
      childScript,
      `if (!process.connected || typeof process.send !== 'function' || typeof process.disconnect !== 'function') {
        process.exit(2);
      }
      process.on('message', (msg) => {
        process.send({ pong: msg.ping, doubled: msg.n * 2 });
        process.disconnect();
      });
      process.send({ ready: true });
      `,
    );
    try {
      const reply = await new Promise<any>((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error('IPC timed out')), 8000);
        const child = fork(childScript, [], { stdio: 'pipe' });
        child.on('message', (msg: any) => {
          if (msg && msg.ready) {
            child.send({ ping: 'hello', n: 21 });
          } else if (msg && msg.pong) {
            clearTimeout(timer);
            resolve(msg);
          }
        });
        child.on('error', (err) => {
          clearTimeout(timer);
          reject(err);
        });
      });
      expect(reply).toEqual({ pong: 'hello', doubled: 42 });
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });
});
