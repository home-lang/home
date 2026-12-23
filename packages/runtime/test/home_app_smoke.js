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

    // 5. Bun.spawn streaming stdout + stdin buffer/Blob + Response(stream)
    const bunEchoCmd = isWin ? ['cmd.exe', '/d', '/s', '/c', 'echo bun-stream-ok'] : ['/bin/echo', 'bun-stream-ok'];
    const proc = Bun.spawn(bunEchoCmd, { stdout: 'pipe' });
    const bunOut = (await new Response(proc.stdout).text()).trim();
    assert(bunOut === 'bun-stream-ok' && (await proc.exited) === 0, 'Bun.spawn');
    if (!isWin) {
      const cat1 = Bun.spawn(['/bin/cat'], { stdin: new TextEncoder().encode('hello-u8\n'), stdout: 'pipe', stderr: 'ignore' });
      assert((await new Response(cat1.stdout).text()).trim() === 'hello-u8' && (await cat1.exited) === 0, 'Bun.spawn Uint8Array stdin');
      const cat2 = Bun.spawn(['/bin/cat'], { stdin: new Blob(['hello-blob\n']), stdout: 'pipe', stderr: 'ignore' });
      assert((await new Response(cat2.stdout).text()).trim() === 'hello-blob' && (await cat2.exited) === 0, 'Bun.spawn Blob stdin');
    }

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

    // 8. OS & process primitives + fs.promises.lstat + symlink/readlink + renameSync + watch
    const ls = await fsp.lstat(tmpFile);
    assert(ls.isFile() && ls.size === payload.byteLength, 'fs.promises.lstat');
    if (!isWin) {
      assert(typeof ls.dev === 'number' && typeof ls.uid === 'number' && typeof ls.gid === 'number', 'lstat dev/uid/gid');
      assert(typeof ls.blocks === 'number' && ls.blocks > 0 && typeof ls.blksize === 'number', 'lstat blocks/blksize');
      assert(typeof ls.birthtimeMs === 'number' && ls.birthtime instanceof Date, 'lstat birthtime');
      assert(typeof process.getuid === 'function' && process.getuid() >= 0, 'process.getuid');
      assert(typeof process.geteuid === 'function' && process.geteuid() >= 0, 'process.geteuid');
      assert(typeof process.getgid === 'function' && process.getgid() >= 0, 'process.getgid');
      assert(typeof process.getegid === 'function' && process.getegid() >= 0, 'process.getegid');

      const renamedFile = tmpFile + '.renamed';
      fs.renameSync(tmpFile, renamedFile);
      assert(fs.existsSync(renamedFile) && !fs.existsSync(tmpFile), 'fs.renameSync');
      fs.renameSync(renamedFile, tmpFile);
      assert(fs.existsSync(tmpFile) && !fs.existsSync(renamedFile), 'fs.renameSync back');

      const linkPath = tmpFile + '.lnk';
      fs.symlinkSync(tmpFile, linkPath);
      assert(fs.readlinkSync(linkPath) === tmpFile, 'symlinkSync/readlinkSync');
      fs.unlinkSync(linkPath);

      const watchDir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-app-watch-'));
      try {
        let sawEvent = false;
        const watcher = fs.watch(watchDir, { persistent: false, interval: 250 }, (eventType, name) => {
          if (eventType === 'rename' && name === 'probe.txt') sawEvent = true;
        });
        fs.writeFileSync(path.join(watchDir, 'probe.txt'), 'ok');
        for (let i = 0; i < 12 && !sawEvent; i++) await Bun.sleep(60);
        watcher.close();
        assert(sawEvent, 'fs.watch detects file creation');
      } finally {
        fs.rmSync(watchDir, { recursive: true, force: true });
      }
    }
    assert(os.totalmem() > 0 && os.freemem() > 0 && os.freemem() <= os.totalmem(), 'os.freemem <= os.totalmem');
    assert(os.loadavg().length === 3, 'os.loadavg');
    assert(Object.keys(os.networkInterfaces()).length > 0, 'os.networkInterfaces');
    assert(process.ppid > 0 && process.execPath.length > 0, 'process.ppid/execPath');

    // 9. Native WebCrypto AES-256-GCM (HKDF + PBKDF2 + encrypt/decrypt)
    const rawMaterial = crypto.randomBytes(32);
    const hkdfBase = await crypto.subtle.importKey('raw', rawMaterial, 'HKDF', false, ['deriveKey']);
    const salt = crypto.randomBytes(16);
    const iv = crypto.randomBytes(12);
    const aesKey = await crypto.subtle.deriveKey(
      { name: 'HKDF', hash: 'SHA-256', salt, info: new TextEncoder().encode('home-app-test') },
      hkdfBase,
      { name: 'AES-GCM', length: 256 },
      false,
      ['encrypt', 'decrypt'],
    );
    const pt = new TextEncoder().encode('postline-secret-oauth-token');
    const ct = await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, aesKey, pt);
    const dec = new TextDecoder().decode(await crypto.subtle.decrypt({ name: 'AES-GCM', iv }, aesKey, ct));
    assert(dec === 'postline-secret-oauth-token', 'AES-256-GCM round-trip');

    // 10. Native Ed25519 signing and SPKI/PKCS8 verification
    const { publicKey, privateKey } = crypto.generateKeyPairSync('ed25519');
    const spkiDer = publicKey.export({ format: 'der', type: 'spki' });
    const pubReloaded = crypto.createPublicKey({ key: spkiDer, format: 'der', type: 'spki' });
    assert(pubReloaded.asymmetricKeyType === 'ed25519', 'Ed25519 SPKI reload');
    const msg = Buffer.from('signed-release-manifest', 'utf8');
    const sig = crypto.sign(null, msg, privateKey);
    assert(sig.length === 64 && crypto.verify(null, msg, pubReloaded, sig) === true, 'Ed25519 sign/verify');
    assert(crypto.verify(null, Buffer.from('tampered'), pubReloaded, sig) === false, 'Ed25519 rejects tamper');

    // 11. Bun.password + Intl fallback + fetch redirect:manual & decompress:false
    const pwHash = await Bun.password.hash('s3cret-passphrase');
    assert((await Bun.password.verify('s3cret-passphrase', pwHash)) === true, 'Bun.password verify');
    assert((await Bun.password.verify('wrong', pwHash)) === false, 'Bun.password reject');
    assert(typeof Intl.DateTimeFormat().resolvedOptions().timeZone === 'string', 'Intl.DateTimeFormat');
    const segs = Array.from(new Intl.Segmenter(undefined, { granularity: 'grapheme' }).segment('abc'));
    assert(segs.length === 3, 'Intl.Segmenter');

    const redirServer = Bun.serve({
      hostname: '127.0.0.1',
      port: 0,
      fetch(req) {
        const u = new URL(req.url);
        if (u.pathname === '/redir') {
          return new Response(null, { status: 302, headers: { location: '/target', 'set-cookie': 'sid=ok; Path=/' } });
        }
        if (u.pathname === '/gz') {
          return new Response(Bun.gzipSync(Buffer.from('compressed-body')), {
            headers: { 'content-type': 'text/plain', 'content-encoding': 'gzip' },
          });
        }
        if (u.pathname === '/form') {
          return req.formData().then(async fd => {
            const file = fd.get('file');
            const fileText = file && typeof file.text === 'function' ? await file.text() : '';
            return Response.json({ field: fd.get('name'), fileName: file?.name ?? '', fileText });
          });
        }
        if (u.pathname === '/stream') {
          const enc = new TextEncoder();
          const stream = new ReadableStream({
            start(controller) {
              controller.enqueue(enc.encode('chunk-1\n'));
              setTimeout(() => {
                controller.enqueue(enc.encode('chunk-2\n'));
                controller.close();
              }, 25);
            },
          });
          return new Response(stream, { headers: { 'content-type': 'application/x-ndjson' } });
        }
        return new Response('target');
      },
    });
    try {
      const manual = await fetch(`http://127.0.0.1:${redirServer.port}/redir`, { redirect: 'manual' });
      assert(manual.status === 302 && manual.headers.get('location') === '/target', 'fetch redirect:manual');
      assert(manual.headers.getSetCookie().some(c => c.startsWith('sid=ok')), 'fetch redirect:manual Set-Cookie');
      const rawGz = await fetch(`http://127.0.0.1:${redirServer.port}/gz`, { decompress: false });
      const rawGzBuf = new Uint8Array(await rawGz.arrayBuffer());
      assert(rawGz.headers.get('content-encoding') === 'gzip', 'fetch decompress:false header');
      assert(new TextDecoder().decode(Bun.gunzipSync(rawGzBuf)) === 'compressed-body', 'fetch decompress:false raw bytes');
      const streamedRes = await fetch(`http://127.0.0.1:${redirServer.port}/stream`);
      assert(streamedRes.ok && (await streamedRes.text()) === 'chunk-1\nchunk-2\n', 'HTTP/1.1 chunked ReadableStream response');

      // 12. Bun.listen, Bun.which, Bun.secrets surface, Bun.spawn stdio array + large pipe write + flush
      const listener = Bun.listen({ hostname: '127.0.0.1', port: 0, socket: { data() {} } });
      assert(typeof listener.port === 'number' && listener.port > 0, 'Bun.listen port');
      listener.stop();
      const foundBin = Bun.which(isWin ? 'cmd.exe' : 'sh');
      assert(typeof foundBin === 'string' && foundBin.length > 0, 'Bun.which');
      assert(Bun.secrets && typeof Bun.secrets.get === 'function' && typeof Bun.secrets.set === 'function' && typeof Bun.secrets.delete === 'function', 'Bun.secrets API');
      const stdioProc = Bun.spawn(bunEchoCmd, { stdio: ['ignore', 'pipe', 'pipe'] });
      const stdioOut = (await new Response(stdioProc.stdout).text()).trim();
      assert(stdioOut === 'bun-stream-ok' && (await stdioProc.exited) === 0, 'Bun.spawn stdio array');
      if (!isWin) {
        const bigPayload = Buffer.from('A'.repeat(140 * 1024) + '\n', 'utf8');
        const catProc = Bun.spawn(['/bin/cat'], { stdin: 'pipe', stdout: 'pipe', stderr: 'ignore' });
        catProc.stdin.write(bigPayload);
        await catProc.stdin.flush();
        catProc.stdin.end();
        const echoed = await new Response(catProc.stdout).bytes();
        assert((await catProc.exited) === 0 && echoed.byteLength === bigPayload.byteLength, `large pipe write got ${echoed.byteLength} expected ${bigPayload.byteLength}`);
      }
      const fd = new FormData();
      fd.set('name', 'postline-form');
      fd.append('file', new File([Buffer.from('pixel-bytes')], 'pixel.png', { type: 'image/png' }));
      const formRes = await fetch(`http://127.0.0.1:${redirServer.port}/form`, { method: 'POST', body: fd });
      const formJson = await formRes.json();
      assert(formJson.field === 'postline-form' && formJson.fileName === 'pixel.png' && formJson.fileText === 'pixel-bytes', 'FormData multipart file round-trip');
      const cs = new CompressionStream('gzip');
      const compressed = await new Response(new Response('stream-gz').body.pipeThrough(cs)).arrayBuffer();
      assert(new TextDecoder().decode(Bun.gunzipSync(new Uint8Array(compressed))) === 'stream-gz', 'CompressionStream gzip');
      const iterStream = new ReadableStream({
        start(c) {
          c.enqueue('a');
          c.enqueue('b');
          c.enqueue('c');
          c.close();
        },
      });
      const collected = [];
      for await (const part of iterStream) collected.push(part);
      assert(collected.join('') === 'abc', `ReadableStream asyncIterator got ${JSON.stringify(collected)}`);
      const partialStream = new ReadableStream({
        start(c) {
          c.enqueue('x');
          c.enqueue('y');
          c.close();
        },
      });
      let firstOnly = '';
      for await (const part of partialStream.values({ preventCancel: true })) {
        firstOnly = part;
        break;
      }
      assert(firstOnly === 'x' && !partialStream.locked, 'ReadableStream.values preventCancel releases lock');
      const restReader = partialStream.getReader();
      const restStep = await restReader.read();
      assert(!restStep.done && restStep.value === 'y', 'ReadableStream.values preventCancel preserves unread chunk');
      restReader.releaseLock();
      const { AsyncLocalStorage } = globalThis.__home_require('node:async_hooks');
      assert(typeof AsyncLocalStorage.snapshot === 'function', 'AsyncLocalStorage.snapshot');
      assert(URL.parse('https://example.com/a')?.pathname === '/a' && URL.parse('not a url') === null, 'URL.parse');
      if (process.platform !== 'win32') {
        const net = globalThis.__home_require('node:net');
        assert(typeof net.createConnection === 'function' && typeof net.createServer === 'function', 'node:net socket API');
        const sockPath = path.join(os.tmpdir(), `home_app_unix_${process.pid}_${Date.now()}.sock`);
        try { fs.unlinkSync(sockPath); } catch {}
        const reply = await new Promise((resolve, reject) => {
          const srv = net.createServer(conn => {
            conn.on('data', chunk => {
              if (chunk.toString('utf8').includes('zPING')) {
                conn.write(Buffer.from('PONG\0'));
                conn.end();
              }
            });
          });
          srv.on('error', reject);
          srv.listen(sockPath, () => {
            const client = net.createConnection({ path: sockPath });
            const chunks = [];
            client.on('connect', () => client.write(Buffer.from('zPING\0')));
            client.on('data', d => chunks.push(d));
            client.on('end', () => {
              client.destroy();
              srv.close();
              resolve(Buffer.concat(chunks).toString('utf8'));
            });
            client.on('error', err => { srv.close(); reject(err); });
          });
        });
        try { fs.unlinkSync(sockPath); } catch {}
        assert(reply === 'PONG\0', `Unix socket round-trip got ${JSON.stringify(reply)}`);
        const dnsP = globalThis.__home_require('node:dns/promises');
        const looked = await dnsP.lookup('127.0.0.1');
        assert(looked && looked.address === '127.0.0.1' && looked.family === 4, 'node:dns/promises lookup');
      }
    } finally {
      redirServer.stop();
    }
  } finally {
    try { fs.unlinkSync(tmpFile); } catch {}
  }

  console.log('HOME APP RUNTIME SMOKE OK');
})().catch(err => {
  console.error(err && err.stack ? err.stack : String(err));
  process.exit(1);
});
