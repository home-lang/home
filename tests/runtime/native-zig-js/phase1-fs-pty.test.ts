import { describe, expect, test } from 'bun:test';
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';

describe('Phase 1 native zig-js runtime: Stats Temporal (#894), Dir (#878), FSWatcher (#433), Bun.Terminal PTY (#503)', () => {
  test('#894: Stats Temporal.Instant accessors and exact signed pre-1970 timestamps', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-p1-stats-'));
    const file = path.join(dir, 'sample.txt');
    try {
      fs.writeFileSync(file, 'hello temporal');
      // Set exact pre-1970 negative timestamp (-86400.25s => 1969-12-30T23:59:59.750Z)
      // and exact positive nanosecond timestamp
      const pre1970 = Temporal.Instant.fromEpochNanoseconds(-86_400_250_000_000n);
      const pos2025 = Temporal.Instant.fromEpochNanoseconds(1_735_689_600_123_456_000n);
      fs.utimesSync(file, pre1970, pos2025);

      const st = fs.statSync(file);
      expect(st.atimeInstant instanceof Temporal.Instant).toBe(true);
      expect(st.mtimeInstant instanceof Temporal.Instant).toBe(true);
      expect(st.ctimeInstant instanceof Temporal.Instant).toBe(true);
      expect(st.birthtimeInstant instanceof Temporal.Instant).toBe(true);
      expect(st.atimeInstant.epochNanoseconds).toBe(-86_400_250_000_000n);
      expect(st.mtimeInstant.epochNanoseconds).toBe(1_735_689_600_123_456_000n);

      const bst = fs.statSync(file, { bigint: true });
      expect(typeof bst.atimeNs).toBe('bigint');
      expect(typeof bst.mtimeNs).toBe('bigint');
      expect(bst.atimeNs).toBe(-86_400_250_000_000n);
      expect(bst.mtimeNs).toBe(1_735_689_600_123_456_000n);
      expect(bst.atimeInstant.epochNanoseconds).toBe(-86_400_250_000_000n);
      expect(bst.mtimeInstant.epochNanoseconds).toBe(1_735_689_600_123_456_000n);

      const fd = fs.openSync(file, 'r');
      try {
        const fst = fs.fstatSync(fd, { bigint: true });
        expect(fst.mtimeNs).toBe(1_735_689_600_123_456_000n);
        expect(fst.atimeInstant.epochNanoseconds).toBe(-86_400_250_000_000n);
      } finally {
        fs.closeSync(fd);
      }
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('#878: Native POSIX DIR* handles, encoding=buffer, async iteration, and closed/concurrent guards', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-p1-dir-'));
    try {
      fs.writeFileSync(path.join(dir, 'alpha.txt'), 'a');
      fs.mkdirSync(path.join(dir, 'subdir'));
      fs.symlinkSync('alpha.txt', path.join(dir, 'link.txt'));

      const d = fs.opendirSync(dir);
      const seen = new Map<string, string>();
      while (true) {
        const ent = d.readSync();
        if (ent === null) break;
        const kind = ent.isFile() ? 'file' : ent.isDirectory() ? 'dir' : ent.isSymbolicLink() ? 'symlink' : 'other';
        seen.set(ent.name, kind);
      }
      expect(seen.get('alpha.txt')).toBe('file');
      expect(seen.get('subdir')).toBe('dir');
      expect(seen.get('link.txt')).toBe('symlink');
      d.closeSync();

      let closedErr: any = null;
      try { d.readSync(); } catch (e) { closedErr = e; }
      expect(closedErr?.code).toBe('ERR_DIR_CLOSED');

      // Buffer encoding preserves raw entry bytes
      const dbuf = fs.opendirSync(dir, { encoding: 'buffer' });
      const bufNames: string[] = [];
      for await (const ent of dbuf) {
        expect(Buffer.isBuffer(ent.name)).toBe(true);
        bufNames.push(ent.name.toString('utf8'));
      }
      expect(bufNames.sort()).toEqual(['alpha.txt', 'link.txt', 'subdir']);

      // Concurrent read guard
      const d2 = fs.opendirSync(dir);
      const p1 = d2.read();
      let concurrentErr: any = null;
      try { d2.readSync(); } catch (e) { concurrentErr = e; }
      expect(concurrentErr?.code).toBe('ERR_DIR_CONCURRENT_OPERATION');
      await p1;
      await d2.close();

      // ENOTDIR on regular file
      let notDirErr: any = null;
      try { fs.opendirSync(path.join(dir, 'alpha.txt')); } catch (e) { notDirErr = e; }
      expect(notDirErr?.code).toBe('ENOTDIR');
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('#433: Native Darwin kqueue FSWatcher delivers real changes and releases handles with zero growth', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-p1-watch-'));
    const file = path.join(dir, 'watched.txt');
    fs.writeFileSync(file, 'initial');
    try {
      const watchCountFn = (globalThis as any).__home_tool_watch_count;
      const beforeCount = typeof watchCountFn === 'function' ? watchCountFn() : 0;

      // 40 open/close cycles must leave zero active native handles
      for (let i = 0; i < 40; i++) {
        const w = fs.watch(file);
        w.close();
      }
      if (typeof watchCountFn === 'function') {
        expect(watchCountFn()).toBe(beforeCount);
      }

      // Real file modification event delivery
      const events: Array<{ eventType: string; filename: string }> = [];
      const watcher = fs.watch(file, (eventType: string, filename: string) => {
        events.push({ eventType, filename: String(filename) });
      });
      await new Promise((r) => setTimeout(r, 25));
      fs.writeFileSync(file, 'modified-content');
      await new Promise((r) => setTimeout(r, 80));
      watcher.close();

      expect(events.length).toBeGreaterThan(0);
      expect(events.some((e) => e.eventType === 'change' || e.eventType === 'rename')).toBe(true);
      if (typeof watchCountFn === 'function') {
        expect(watchCountFn()).toBe(beforeCount);
      }
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('fs.watch on a directory names the entry that was created and removed', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-watch-dir-'));
    const events: string[] = [];
    try {
      const watcher = fs.watch(dir, (eventType: string, filename: string) => {
        events.push(`${eventType}:${filename}`);
      });
      const waitFor = async (count: number) => {
        for (let i = 0; i < 100 && events.length < count; i++) await new Promise((r) => setTimeout(r, 20));
      };
      fs.writeFileSync(path.join(dir, 'probe.txt'), 'ok');
      await waitFor(1);
      fs.rmSync(path.join(dir, 'probe.txt'));
      await waitFor(2);
      watcher.close();
      expect(events).toEqual(['rename:probe.txt', 'rename:probe.txt']);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('#503: Real POSIX PTY Bun.Terminal + Bun.spawn({ terminal }) interactive I/O and resize', async () => {
    let output = '';
    const proc = Bun.spawn(['/bin/sh', '-c', 'if [ -t 1 ]; then echo PTY_IS_TTY; else echo NOT_TTY; fi; stty size'], {
      terminal: {
        cols: 92,
        rows: 31,
        data(_term: any, chunk: Uint8Array) {
          output += Buffer.from(chunk).toString('utf8');
        },
      },
    });
    const code = await proc.exited;
    expect(code).toBe(0);
    expect(output).toContain('PTY_IS_TTY');
    expect(output).toContain('31 92');

    // Direct Terminal instance resize & close lifecycle
    const term = new Bun.Terminal({ cols: 80, rows: 24 });
    expect(term.closed).toBe(false);
    term.resize(120, 40);
    expect(term.cols).toBe(120);
    expect(term.rows).toBe(40);
    term.close();
    expect(term.closed).toBe(true);
  });
});
