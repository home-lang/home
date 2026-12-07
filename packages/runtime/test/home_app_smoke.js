// End-to-end smoke test for Home's slim standalone application runtime (`home-app`).
// Exercises SQLite, POSIX fs (opendirSync errno, statfsSync, zero-copy streams,
// promises.open), streaming SHA-256, child_process.spawn + stdout.setEncoding,
// Bun.spawn streaming pipes, concurrent Bun.serve + zero-copy Bun.file() + fetch(),
// and os/process host APIs without requiring external network access.
(async () => {
  const fs = globalThis.__home_require('node:fs');
  const fsp = globalThis.__home_require('node:fs/promises');
  const cp = globalThis.__home_require('node:child_process');
  const crypto = globalThis.__home_require('node:crypto');
  const os = globalThis.__home_require('node:os');
  const path = globalThis.__home_require('node:path');
  const { Database } = globalThis.__home_require('bun:sqlite');

  function assert(cond, msg) {
    if (!cond) throw new Error('home-app smoke failed: ' + msg);
  }

  // 1. SQLite
  const db = new Database(':memory:');
  db.exec('CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT)');
  db.prepare('INSERT INTO kv (k, v) VALUES (?, ?)').run('runtime', 'home-app');
  const row = db.prepare('SELECT v FROM kv WHERE k = ?').get('runtime');
  assert(row && row.v === 'home-app', 'bun:sqlite query');
  db.close();

  // 2. fs.statfsSync + fs.opendirSync errno
  const stfs = fs.statfsSync('/');
  assert(stfs.bsize > 0 && stfs.blocks > 0, 'statfsSync');
  let errCode = null;
  try { fs.opendirSync('/nonexistent-home-app-smoke-dir'); } catch (e) { errCode = e.code; }
  assert(errCode === 'ENOENT', 'opendirSync ENOENT');

  // 3. Zero-copy fs streams + promises.open + streaming SHA-256
  const tmpFile = path.join(os.tmpdir(), `home-app-smoke-${process.pid}.bin`);
  const payload = Buffer.from('Home standalone app runtime! '.repeat(1024), 'utf8');
  const expectedHash = crypto.createHash('sha256').update(payload).digest('hex');
  try {
    await new Promise((resolve, reject) => {
      const ws = fs.createWriteStream(tmpFile);
      ws.on('error', reject);
      ws.on('finish', resolve);
      ws.write(payload.subarray(0, 4096));
      ws.end(payload.subarray(4096));
    });
    const hasher = crypto.createHash('sha256');
    await new Promise((resolve, reject) => {
      const rs = fs.createReadStream(tmpFile, { highWaterMark: 4096 });
      rs.on('error', reject);
      rs.on('data', chunk => hasher.update(chunk));
      rs.on('end', resolve);
    });
    assert(hasher.digest('hex') === expectedHash, 'streaming sha256');

    const fh = await fsp.open(tmpFile, 'r');
    const head = Buffer.alloc(29);
    const rd = await fh.read(head, 0, 29, 0);
    await fh.close();
    assert(rd.bytesRead === 29 && head.toString('utf8') === 'Home standalone app runtime! ', 'promises.open');

    // 4. child_process.spawn + stdout.setEncoding('utf8')
    const isWin = process.platform === 'win32';
    const echoCmd = isWin ? 'cmd.exe' : '/bin/echo';
    const echoArgs = isWin ? ['/d', '/s', '/c', 'echo home-pipe-ok'] : ['home-pipe-ok'];
    const cpOut = await new Promise((resolve, reject) => {
      const child = cp.spawn(echoCmd, echoArgs);
      let text = '';
      child.stdout.setEncoding('utf8');
      child.stdout.on('data', chunk => {
        assert(typeof chunk === 'string', 'setEncoding emits strings');
        text += chunk;
      });
      child.on('error', reject);
      child.on('close', code => {
        assert(code === 0, 'child exit 0');
        resolve(text.trim());
      });
    });
    assert(cpOut === 'home-pipe-ok', 'child_process.spawn');

    // 5. Bun.spawn streaming stdout + Response(stream)
    const bunEchoCmd = isWin ? ['cmd.exe', '/d', '/s', '/c', 'echo bun-stream-ok'] : ['/bin/echo', 'bun-stream-ok'];
    const proc = Bun.spawn(bunEchoCmd, { stdout: 'pipe' });
    const bunOut = (await new Response(proc.stdout).text()).trim();
    assert(bunOut === 'bun-stream-ok' && (await proc.exited) === 0, 'Bun.spawn');

    // 6. Concurrent Bun.serve + zero-copy Bun.file() + fetch()
    const server = Bun.serve({
      hostname: '127.0.0.1',
      port: 0,
      async fetch(req) {
        const u = new URL(req.url);
        if (u.pathname === '/echo') return Response.json({ method: req.method, body: await req.text() });
        if (u.pathname === '/static') return new Response(Bun.file(tmpFile));
        return new Response('missing', { status: 404 });
      },
    });
    try {
      const [r1, r2, r3] = await Promise.all([
        fetch(`http://127.0.0.1:${server.port}/echo`, { method: 'POST', body: 'hello-home' }),
        fetch(`http://127.0.0.1:${server.port}/static`),
        fetch(`http://127.0.0.1:${server.port}/static`, { method: 'HEAD' }),
      ]);
      assert(r1.ok && r2.ok && r3.ok, 'concurrent HTTP responses');
      const j = await r1.json();
      assert(j.method === 'POST' && j.body === 'hello-home', 'POST echo');
      const bytes = await r2.bytes();
      assert(bytes.byteLength === payload.byteLength, 'zero-copy Bun.file length');
      assert(Number(r3.headers.get('content-length')) === payload.byteLength, 'HEAD Content-Length');
      assert((await r3.bytes()).byteLength === 0, 'HEAD empty body');
    } finally {
      server.stop();
    }

    // 7. Pipe stream cancel() + Bun.gc() quiescent hook
    const sleepCmd = isWin ? ['cmd.exe', '/d', '/s', '/c', 'ping -n 30 127.0.0.1'] : ['/bin/sleep', '30'];
    const sleeper = Bun.spawn(sleepCmd, { stdout: 'pipe', stderr: 'pipe', stdin: 'pipe' });
    sleeper.kill('SIGKILL');
    await sleeper.stdout.cancel();
    await sleeper.stderr.cancel();
    await sleeper.exited;
    assert(typeof Bun.gc === 'function', 'Bun.gc exists');
    Bun.gc();
    await Bun.sleep(20);

    // 8. OS & process primitives + fs.promises.lstat + symlink/readlink
    const ls = await fsp.lstat(tmpFile);
    assert(ls.isFile() && ls.size === payload.byteLength, 'fs.promises.lstat');
    if (!isWin) {
      const linkPath = tmpFile + '.lnk';
      fs.symlinkSync(tmpFile, linkPath);
      assert(fs.readlinkSync(linkPath) === tmpFile, 'symlinkSync/readlinkSync');
      fs.unlinkSync(linkPath);
    }
    assert(os.totalmem() > 0 && os.freemem() > 0 && os.freemem() <= os.totalmem(), 'os.freemem <= os.totalmem');
    assert(os.loadavg().length === 3, 'os.loadavg');
    assert(Object.keys(os.networkInterfaces()).length > 0, 'os.networkInterfaces');
    assert(process.ppid > 0 && process.execPath.length > 0, 'process.ppid/execPath');
  } finally {
    try { fs.unlinkSync(tmpFile); } catch {}
  }

  console.log('HOME APP RUNTIME SMOKE OK');
})().catch(err => {
  console.error(err && err.stack ? err.stack : String(err));
  process.exit(1);
});
