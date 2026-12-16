import { describe, expect, test } from 'bun:test';
import * as cp from 'node:child_process';
import * as http from 'node:http';
import * as net from 'node:net';
import * as zlib from 'node:zlib';

describe('Wave 4: SCM_RIGHTS IPC (#860), fetch hardening (#527-#535), abandoned promises (#595), & post-EOF deadlines (#723)', () => {
  test('#860: POSIX SCM_RIGHTS sends and receives live TCP & UDP socket FDs across unixSocketPair', async () => {
    const socks = (globalThis as any).__home_tool_ipc_sockets || (globalThis as any).__home_tool_sockets;
    expect(typeof socks?.unixSocketPair).toBe('function');
    expect(typeof socks?.sendFd).toBe('function');
    expect(typeof socks?.recvFd).toBe('function');
    expect(typeof socks?.dupFd).toBe('function');

    const pair = socks.unixSocketPair();
    expect(pair.fd0).toBeGreaterThanOrEqual(0);
    expect(pair.fd1).toBeGreaterThanOrEqual(0);

    // 1. Live TCP socket transferred over SCM_RIGHTS
    const echoServer = net.createServer((conn) => {
      conn.on('data', (chunk) => conn.write(Buffer.concat([Buffer.from('echo:'), chunk])));
    });
    await new Promise<void>(resolve => echoServer.listen(0, '127.0.0.1', resolve));
    const port = (echoServer.address() as any).port;

    try {
      const connRes = JSON.parse(socks.tcpConnect('127.0.0.1', port));
      const clientFd = connRes.fd;
      expect(typeof clientFd).toBe('number');
      expect(clientFd).toBeGreaterThanOrEqual(0);
      // Wait for non-blocking connect to complete
      for (let i = 0; i < 50; i++) {
        const chk = socks.checkConnect(clientFd);
        if (chk === 0) break;
        await Bun.sleep(5);
      }

      // Duplicate FD (keepOpen mode) and send via SCM_RIGHTS with envelope payload
      const duped = socks.dupFd(clientFd);
      expect(duped).toBeGreaterThanOrEqual(0);
      const sent = socks.sendFd(pair.fd0, Buffer.from('tcp-handle'), duped);
      expect(sent).toBe(10);
      socks.close(duped);

      const received = socks.recvFd(pair.fd1, 64);
      expect(received).toBeDefined();
      expect(Buffer.from(received.data).toString('utf8')).toBe('tcp-handle');
      expect(received.fd).toBeGreaterThanOrEqual(0);
      expect(received.fd).not.toBe(clientFd);

      // Write on received FD and read echo back!
      socks.writeString(received.fd, 'hello-scm-rights');
      let reply = '';
      for (let i = 0; i < 100 && reply.length === 0; i++) {
        const chunk = socks.read(received.fd, 1024);
        if (chunk && chunk.byteLength > 0) reply = Buffer.from(chunk).toString('utf8');
        else await Bun.sleep(5);
      }
      expect(reply).toBe('echo:hello-scm-rights');
      socks.close(received.fd);
      socks.close(clientFd);

      // 2. Live UDP socket transferred over SCM_RIGHTS
      const udpFd = socks.udpCreate(4);
      expect(udpFd).toBeGreaterThanOrEqual(0);
      const bindRes = JSON.parse(socks.udpBind(udpFd, '127.0.0.1', 0, 4, false));
      expect(bindRes.error).toBeUndefined();
      const udpAddr = JSON.parse(socks.sockAddr(udpFd, false));
      const sentUdp = socks.sendFd(pair.fd0, Buffer.from('udp-handle'), udpFd);
      expect(sentUdp).toBe(10);
      const recvUdp = socks.recvFd(pair.fd1, 64);
      expect(Buffer.from(recvUdp.data).toString('utf8')).toBe('udp-handle');
      expect(recvUdp.fd).toBeGreaterThanOrEqual(0);
      const recvUdpAddr = JSON.parse(socks.sockAddr(recvUdp.fd, false));
      expect(recvUdpAddr.port).toBe(udpAddr.port);
      socks.close(recvUdp.fd);
      socks.close(udpFd);

      // 3. Invalid/closed FD rejected cleanly with EBADF
      const bad = socks.sendFd(pair.fd0, Buffer.from('x'), 999999);
      expect(bad && typeof bad === 'object' && bad.error).toBe('EBADF');
    } finally {
      socks.close(pair.fd0);
      socks.close(pair.fd1);
      await new Promise<void>(resolve => echoServer.close(() => resolve()));
    }
  });

  test('#527/#528/#529/#531/#535: fetch gzip/br/empty-gzip, decompress:false, maxDecompressedBytes, abort, and CONNECT proxy', async () => {
    const payload = 'Hello compressed world! '.repeat(500);
    const gz = zlib.gzipSync(Buffer.from(payload));
    const br = zlib.brotliCompressSync(Buffer.from(payload));

    const server = http.createServer((req, res) => {
      if (req.url === '/gzip') {
        res.writeHead(200, { 'Content-Encoding': 'gzip', 'Content-Length': String(gz.length), 'Content-Type': 'text/plain' });
        res.end(gz);
      } else if (req.url === '/empty-gzip') {
        res.writeHead(200, { 'Content-Encoding': 'gzip', 'Content-Length': '0' });
        res.end();
      } else if (req.url === '/br') {
        res.writeHead(200, { 'Content-Encoding': 'br', 'Content-Length': String(br.length), 'Content-Type': 'text/plain' });
        res.end(br);
      } else if (req.url === '/slow') {
        res.writeHead(200, { 'Content-Type': 'text/plain' });
        const t = setTimeout(() => { try { res.end('late'); } catch {} }, 5000);
        res.on('close', () => clearTimeout(t));
      } else {
        res.writeHead(200, { 'Content-Type': 'text/plain' });
        res.end(`ok:${req.url}`);
      }
    });
    await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve));
    const port = (server.address() as any).port;

    // Minimal HTTP CONNECT tunnel proxy server
    let connectSeen = '';
    const proxyServer = net.createServer((clientSock) => {
      let buf = Buffer.alloc(0);
      let upstream: net.Socket | null = null;
      clientSock.on('data', (chunk) => {
        if (upstream) { upstream.write(chunk); return; }
        buf = Buffer.concat([buf, chunk]);
        const idx = buf.indexOf('\r\n\r\n');
        if (idx < 0) return;
        const head = buf.subarray(0, idx).toString('latin1');
        const m = /^CONNECT\s+([^:\s]+):(\d+)\s+HTTP\/1\.1/i.exec(head);
        if (!m) { clientSock.end('HTTP/1.1 400 Bad Request\r\n\r\n'); return; }
        connectSeen = `${m[1]}:${m[2]}`;
        const trailing = buf.subarray(idx + 4);
        upstream = net.connect({ host: m[1], port: Number(m[2]) }, () => {
          clientSock.write('HTTP/1.1 200 Connection Established\r\n\r\n');
          if (trailing.length > 0) upstream!.write(trailing);
        });
        upstream.on('data', (d) => clientSock.write(d));
        upstream.on('end', () => clientSock.end());
        upstream.on('error', () => clientSock.destroy());
      });
      clientSock.on('end', () => { if (upstream) upstream.end(); });
      clientSock.on('error', () => { if (upstream) upstream.destroy(); });
    });
    await new Promise<void>(resolve => proxyServer.listen(0, '127.0.0.1', resolve));
    const proxyPort = (proxyServer.address() as any).port;

    try {
      // #527: gzip auto-decompression + empty-gzip 0-byte response + decompress: false
      const rGz = await fetch(`http://127.0.0.1:${port}/gzip`);
      expect(await rGz.text()).toBe(payload);
      const rEmptyGz = await fetch(`http://127.0.0.1:${port}/empty-gzip`);
      expect(await rEmptyGz.text()).toBe('');
      const rRawGz = await fetch(`http://127.0.0.1:${port}/gzip`, { decompress: false } as any);
      expect(Buffer.from(await rRawGz.arrayBuffer())).toEqual(gz);

      // #529: brotli auto-decompression + #531 maxDecompressedBytes decompression limit
      const rBr = await fetch(`http://127.0.0.1:${port}/br`);
      expect(await rBr.text()).toBe(payload);
      await expect(fetch(`http://127.0.0.1:${port}/br`, { maxDecompressedBytes: 64 } as any)).rejects.toThrow();

      // #528: mid-flight AbortSignal cancellation
      const ac = new AbortController();
      setTimeout(() => ac.abort(), 30);
      await expect(fetch(`http://127.0.0.1:${port}/slow`, { signal: ac.signal })).rejects.toMatchObject({ name: 'AbortError' });

      // #535: HTTP CONNECT tunnel proxy
      const rProxy = await fetch(`http://127.0.0.1:${port}/via-tunnel`, {
        proxy: `http://127.0.0.1:${proxyPort}`,
        proxyConnect: true,
      } as any);
      expect(await rProxy.text()).toBe('ok:/via-tunnel');
      expect(connectSeen).toBe(`127.0.0.1:${port}`);
    } finally {
      await new Promise<void>(resolve => proxyServer.close(() => resolve()));
      await new Promise<void>(resolve => server.close(() => resolve()));
    }
  });

  test('#595: Bun.serve pendingRequests returns to 0 after abandoned unsettled promises and GC', async () => {
    const server = Bun.serve({
      port: 0,
      hostname: '127.0.0.1',
      fetch(req) {
        if (req.url.endsWith('/never')) {
          return new Promise<Response>(() => {});
        }
        return new Response('ok');
      },
    });
    try {
      const okResp = await fetch(`http://127.0.0.1:${server.port}/ok`);
      expect(await okResp.text()).toBe('ok');
      expect((server as any).pendingRequests).toBe(0);

      // Fire aborted requests whose server handler returns a never-settling Promise
      const aborts = [];
      for (let i = 0; i < 10; i++) {
        const ac = new AbortController();
        const p = fetch(`http://127.0.0.1:${server.port}/never`, { signal: ac.signal }).catch(() => {});
        setTimeout(() => ac.abort(), 20);
        aborts.push(p);
      }
      await Promise.all(aborts);
      (server as any).abortPendingRequests?.();
      Bun.gc(true);
      expect((server as any).pendingRequests).toBe(0);
    } finally {
      server.stop();
    }
  });

  test('#723: spawnSync enforces deadline even after child closes stdout/stderr early', () => {
    const t0 = performance.now();
    // Child immediately closes stdout (fd 1) and stderr (fd 2) so pipe EOF happens right away,
    // then sleeps for 30s. Deadline must still kill & reap it at ~250ms!
    const res = cp.spawnSync('/bin/sh', ['-c', 'exec 1>&- 2>&-; /bin/sleep 30'], { timeout: 250 });
    const dt = performance.now() - t0;
    expect(dt).toBeLessThan(3000);
    expect(res.error).toBeDefined();
    expect((res.error as any).code).toBe('ETIMEDOUT');
    expect(res.signal).toBe('SIGKILL');
    expect(res.pid).toBeGreaterThan(0);
    // Verify child is actually reaped (not alive/zombie)
    let alive = true;
    try { process.kill(res.pid, 0); } catch { alive = false; }
    expect(alive).toBe(false);
  });
});
