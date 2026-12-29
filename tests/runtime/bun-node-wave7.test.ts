import { describe, expect, test } from 'bun:test';
import { spawn, spawnSync } from 'node:child_process';
import net from 'node:net';

function parseRespCommands(chunk: string): string[][] {
  const lines = chunk.split('\r\n');
  const commands: string[][] = [];
  let i = 0;
  while (i < lines.length) {
    const line = lines[i];
    if (line.startsWith('*')) {
      const count = Number.parseInt(line.slice(1), 10);
      i++;
      const args: string[] = [];
      for (let c = 0; c < count && i < lines.length; c++) {
        if (lines[i].startsWith('$') && i + 1 < lines.length) {
          args.push(lines[i + 1]);
          i += 2;
        } else {
          i++;
        }
      }
      if (args.length > 0) commands.push(args);
    } else {
      i++;
    }
  }
  return commands;
}

describe('Bun and Node APIs Wave 7 (#1154)', () => {
  test('Bun.redis exposes lazy RedisClient singleton backed by REDIS_URL', async () => {
    const bunMod = await import('bun');
    expect('redis' in Bun).toBe(true);
    expect(typeof (Bun as any).redis).toBe('object');
    expect((Bun as any).redis instanceof (Bun as any).RedisClient).toBe(true);
    expect((bunMod as any).redis).toBe((Bun as any).redis);
    expect((Bun as any).redis.connected).toBe(false);

    const store = new Map<string, string>();
    const sockets = new Set<net.Socket>();
    const server = net.createServer((socket) => {
      sockets.add(socket);
      socket.on('close', () => sockets.delete(socket));
      socket.on('data', (buf) => {
        for (const parts of parseRespCommands(buf.toString('utf8'))) {
          const cmd = (parts[0] || '').toUpperCase();
          if (cmd === 'HELLO') {
            socket.write('%1\r\n$6\r\nserver\r\n$5\r\nredis\r\n');
          } else if (cmd === 'PING') {
            socket.write('+PONG\r\n');
          } else if (cmd === 'SET') {
            store.set(parts[1] || '', parts[2] || '');
            socket.write('+OK\r\n');
          } else if (cmd === 'GET') {
            const val = store.get(parts[1] || '');
            if (val === undefined) {
              socket.write('$-1\r\n');
            } else {
              socket.write(`$${Buffer.byteLength(val)}\r\n${val}\r\n`);
            }
          } else {
            socket.write('+OK\r\n');
          }
        }
      });
    });

    await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', () => resolve()));
    const addr = server.address();
    const port = typeof addr === 'object' && addr ? addr.port : 0;
    try {
      const child = await new Promise<{ status: number | null; stdout: string; stderr: string }>((resolve, reject) => {
        const proc = spawn(
          process.execPath,
          [
            '-e',
            '(async () => { await Bun.redis.set("wave7", "hello"); const v = await Bun.redis.get("wave7"); console.log("REDIS_OK:" + v); Bun.redis.close(); process.exit(0); })().catch((e) => { console.error(e); process.exit(1); });',
          ],
          {
            env: { ...process.env, REDIS_URL: `redis://127.0.0.1:${port}`, VALKEY_URL: '' },
          },
        );
        let stdout = '';
        let stderr = '';
        proc.stdout?.on('data', (d) => { stdout += d.toString(); });
        proc.stderr?.on('data', (d) => { stderr += d.toString(); });
        proc.on('error', reject);
        proc.on('close', (status) => resolve({ status, stdout, stderr }));
      });
      expect(child.status).toBe(0);
      expect(child.stdout.trim()).toContain('REDIS_OK:hello');
    } finally {
      for (const s of sockets) s.destroy();
      await new Promise<void>((resolve) => server.close(() => resolve()));
    }
  });

  test('Bun.postgres aliases Bun.sql and Bun.SQL executes queries', async () => {
    const bunMod = await import('bun');
    expect('sql' in Bun).toBe(true);
    expect('postgres' in Bun).toBe(true);
    expect(typeof (Bun as any).postgres).toBe('function');
    expect((Bun as any).postgres).toBe((Bun as any).sql);
    expect((bunMod as any).postgres).toBe((Bun as any).postgres);
    expect((bunMod as any).sql).toBe((Bun as any).sql);

    const db = new (Bun as any).SQL('sqlite://:memory:');
    try {
      const rows = await db`SELECT 21 + 21 AS answer`;
      expect(Array.isArray(rows)).toBe(true);
      expect(Number(rows[0].answer)).toBe(42);
    } finally {
      await db.close();
    }
  });

  test('Bun.registerMacro validates arguments and registers macro functions', async () => {
    const bunMod = await import('bun');
    const reg = (Bun as any).registerMacro;
    expect(typeof reg).toBe('function');
    expect((bunMod as any).registerMacro).toBe(reg);
    expect(reg.length).toBe(1);

    expect(reg(9001, () => 'macro-ok')).toBeUndefined();
    expect(reg(9002.5, () => 'macro-trunc')).toBeUndefined();

    expect(() => reg()).toThrow(TypeError);
    expect(() => reg(1)).toThrow(TypeError);
    expect(() => reg('1', () => 1)).toThrow(TypeError);
    expect(() => reg(1, null)).toThrow(Error);
    expect(() => reg(1, {})).toThrow(Error);
    expect(() => reg(0, () => 1)).toThrow(TypeError);
    expect(() => reg(-1, () => 1)).toThrow(TypeError);
    expect(() => reg(Number.NaN, () => 1)).toThrow(TypeError);
  });

  test('process._eval and debug/profiler hooks match Bun and Node semantics', () => {
    expect('_eval' in process).toBe(true);
    expect((process as any)._eval).toBeUndefined();

    const evalCode = 'console.log(JSON.stringify(process._eval));';
    const res = spawnSync(process.execPath, ['-e', evalCode], { encoding: 'utf8' });
    expect(res.status).toBe(0);
    expect((res.stdout || '').trim()).toBe(JSON.stringify(evalCode));

    expect(typeof (process as any)._debugProcess).toBe('function');
    expect(typeof (process as any)._debugEnd).toBe('function');
    expect(typeof (process as any)._startProfilerIdleNotifier).toBe('function');
    expect(typeof (process as any)._stopProfilerIdleNotifier).toBe('function');

    expect((process as any)._debugProcess(process.pid)).toBeUndefined();
    expect((process as any)._debugEnd()).toBeUndefined();
    expect((process as any)._startProfilerIdleNotifier()).toBeUndefined();
    expect((process as any)._stopProfilerIdleNotifier()).toBeUndefined();
  });
});
