import { describe, expect, test } from 'bun:test';
import * as crypto from 'node:crypto';
import * as net from 'node:net';
import * as tls from 'node:tls';
import * as https from 'node:https';
import * as http2 from 'node:http2';
import * as perfHooks from 'node:perf_hooks';

describe('Phase 4 native zig-js runtime: RSA (#587), net localAddress/localPort (#434), TLS SecureContext/ALPN (#532, #875), RFC 7540 HTTP/2 (#420-#423, #533, #867, #254, #592)', () => {
  test('#587: Native RSA keygen, SPKI/PKCS8 DER & PEM & JWK roundtrip, PKCS1-v1_5, RSA-PSS, and RSA-OAEP', async () => {
    // 1. Node crypto.generateKeyPairSync + SPKI/PKCS8 DER/PEM/JWK export & re-import
    const { publicKey, privateKey } = crypto.generateKeyPairSync('rsa', { modulusLength: 1024 });
    expect(publicKey.asymmetricKeyType).toBe('rsa');
    expect(privateKey.asymmetricKeyType).toBe('rsa');
    expect((publicKey as any).asymmetricKeyDetails.modulusLength).toBe(1024);

    const spkiDer = publicKey.export({ type: 'spki', format: 'der' });
    const pkcs8Der = privateKey.export({ type: 'pkcs8', format: 'der' });
    const spkiPem = publicKey.export({ type: 'spki', format: 'pem' }) as string;
    const jwkPriv = privateKey.export({ format: 'jwk' }) as any;
    expect(spkiPem).toContain('BEGIN PUBLIC KEY');
    expect(jwkPriv.kty).toBe('RSA');
    expect(typeof jwkPriv.n).toBe('string');
    expect(typeof jwkPriv.d).toBe('string');

    const reimportedPub = crypto.createPublicKey({ key: spkiDer, format: 'der', type: 'spki' });
    const reimportedPriv = crypto.createPrivateKey({ key: pkcs8Der, format: 'der', type: 'pkcs8' });
    const fromJwkPriv = crypto.createPrivateKey({ key: jwkPriv, format: 'jwk' });

    const msg = Buffer.from('native-zig-js-rsa-message');
    const sig = crypto.sign('sha256', msg, reimportedPriv);
    expect(crypto.verify('sha256', msg, reimportedPub, sig)).toBe(true);
    expect(crypto.verify('sha256', Buffer.from('tampered'), reimportedPub, sig)).toBe(false);
    expect(crypto.verify('sha256', msg, fromJwkPriv, sig)).toBe(true);

    // 2. WebCrypto subtle RSASSA-PKCS1-v1_5, RSA-PSS, RSA-OAEP + JWK/SPKI/PKCS8 export/import
    const subtle = crypto.webcrypto.subtle;
    const importedSubtlePriv = await subtle.importKey('pkcs8', pkcs8Der, { name: 'RSA-PSS', hash: 'SHA-256' }, true, ['sign']);
    const importedSubtlePub = await subtle.importKey('spki', spkiDer, { name: 'RSA-PSS', hash: 'SHA-256' }, true, ['verify']);
    const pssSig = await subtle.sign({ name: 'RSA-PSS', saltLength: 32 }, importedSubtlePriv, msg);
    expect(await subtle.verify({ name: 'RSA-PSS', saltLength: 32 }, importedSubtlePub, pssSig, msg)).toBe(true);
    expect(await subtle.verify({ name: 'RSA-PSS', saltLength: 32 }, importedSubtlePub, pssSig, Buffer.from('wrong'))).toBe(false);

    const oaepPub = await subtle.importKey('jwk', { kty: 'RSA', n: jwkPriv.n, e: jwkPriv.e }, { name: 'RSA-OAEP', hash: 'SHA-256' }, true, ['encrypt']);
    const oaepPriv = await subtle.importKey('jwk', jwkPriv, { name: 'RSA-OAEP', hash: 'SHA-256' }, true, ['decrypt']);
    const ciphertext = await subtle.encrypt({ name: 'RSA-OAEP' }, oaepPub, msg);
    const plaintext = await subtle.decrypt({ name: 'RSA-OAEP' }, oaepPriv, ciphertext);
    expect(Buffer.from(plaintext).toString('utf8')).toBe('native-zig-js-rsa-message');
  });

  test('#434: net.connect localAddress and localPort binding + invalid/busy bind error reporting', async () => {
    const server = net.createServer((sock) => {
      sock.end(`peer=${sock.remoteAddress}:${sock.remotePort}`);
    });
    await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
    const srvAddr = server.address() as net.AddressInfo;

    // Pick a free ephemeral local port by binding & closing a temporary server
    const probe = net.createServer();
    await new Promise<void>((resolve) => probe.listen(0, '127.0.0.1', resolve));
    const freeLocalPort = (probe.address() as net.AddressInfo).port;
    await new Promise<void>((resolve) => probe.close(() => resolve()));

    try {
      const response = await new Promise<string>((resolve, reject) => {
        const client = net.connect({
          host: '127.0.0.1',
          port: srvAddr.port,
          localAddress: '127.0.0.1',
          localPort: freeLocalPort,
        });
        let data = '';
        client.on('data', (c) => { data += c.toString(); });
        client.on('end', () => resolve(data));
        client.on('error', reject);
      });
      expect(response).toBe(`peer=127.0.0.1:${freeLocalPort}`);

      // Negative test: binding to an already-listening localPort must fail with EADDRINUSE
      const bindErr: any = await new Promise((resolve) => {
        const badClient = net.connect({
          host: '127.0.0.1',
          port: srvAddr.port,
          localAddress: '127.0.0.1',
          localPort: srvAddr.port,
        });
        badClient.on('error', resolve);
      });
      expect(bindErr.code).toBe('EADDRINUSE');
    } finally {
      await new Promise<void>((resolve) => server.close(() => resolve()));
    }
  });

  test('#532 & #875: TLS SecureContext ownership/validation and HTTPS/TLS ALPNProtocols negotiation', async () => {
    // Version validation
    let verErr: any = null;
    try {
      tls.createSecureContext({ minVersion: 'TLSv1.3', maxVersion: 'TLSv1.2' });
    } catch (e) { verErr = e; }
    expect(verErr?.code).toBe('ERR_TLS_INVALID_PROTOCOL_VERSION');

    let pemErr: any = null;
    try {
      tls.createSecureContext({ cert: 'NOT_A_PEM_CERT' });
    } catch (e) { pemErr = e; }
    expect(pemErr?.code).toBe('ERR_OSSL_PEM_NO_START_LINE');

    // Ownership isolation: mutating caller buffer after createSecureContext does not corrupt stored context
    const certBuf = Buffer.from('-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n');
    const sc: any = tls.createSecureContext({ cert: certBuf, minVersion: 'TLSv1.2', maxVersion: 'TLSv1.3', ALPNProtocols: ['h2', 'http/1.1'] });
    certBuf.fill(0);
    expect(sc.cert[0].toString('utf8')).toContain('BEGIN CERTIFICATE');

    // Real ALPN negotiation over TLS server/client + HTTPS server forwarding
    const srv = tls.createServer({ ALPNProtocols: ['h2', 'http/1.1'] }, (sock) => {
      sock.end('ok');
    });
    await new Promise<void>((resolve) => srv.listen(0, '127.0.0.1', resolve));
    const port = (srv.address() as net.AddressInfo).port;
    try {
      const negotiated = await new Promise<string | false>((resolve, reject) => {
        const c = tls.connect({ host: '127.0.0.1', port, ALPNProtocols: ['http/1.1', 'h2'] }, () => {
          const proto = c.alpnProtocol;
          c.end();
          resolve(proto);
        });
        c.on('error', reject);
      });
      expect(negotiated).toBe('h2');

      const httpsSrv: any = https.createServer({ ALPNProtocols: ['h2', 'http/1.1'] }, (_req, res) => res.end('ok'));
      expect(httpsSrv.alpnProtocols).toEqual(['h2', 'http/1.1']);
    } finally {
      await new Promise<void>((resolve) => srv.close(() => resolve()));
    }
  });

  test('#420-#423, #533, #867, #254, #592: Real RFC 7540 HTTP/2 wire framing, header validation, WINDOW_UPDATE flow control, allowHTTP1, telemetry, and zero session leaks', async () => {
    // 1. Settings packing/unpacking (#867)
    const packed = http2.getPackedSettings({ initialWindowSize: 16384, maxFrameSize: 32768, enablePush: false });
    expect(packed.length).toBe(18);
    const unpacked = http2.getUnpackedSettings(packed);
    expect(unpacked.initialWindowSize).toBe(16384);
    expect(unpacked.maxFrameSize).toBe(32768);
    expect(unpacked.enablePush).toBe(false);

    // 2. Real HTTP/2 performance telemetry observer (#421)
    const h2PerfEntries: any[] = [];
    const obs = new perfHooks.PerformanceObserver((list) => {
      for (const e of list.getEntries()) h2PerfEntries.push(e);
    });
    obs.observe({ entryTypes: ['http2'] });

    // 3. Real TCP HTTP/2 server with small initialWindowSize (4096) to force real WINDOW_UPDATE flow control (#422)
    const h2Server = http2.createServer({ settings: { initialWindowSize: 4096 } });
    h2Server.on('stream', (stream: any, headers: any) => {
      if (headers[':path'] === '/bad-header') {
        expect(() => stream.respond({ ':status': 200, 'X-Uppercase': 'bad' })).toThrow();
        expect(() => stream.respond({ ':status': 200, 'connection': 'keep-alive' })).toThrow();
        stream.respond({ ':status': 200, 'x-validated': 'true' });
        stream.end('validated');
        return;
      }
      const chunks: Buffer[] = [];
      stream.on('data', (c: Buffer) => chunks.push(c));
      stream.on('end', () => {
        const body = Buffer.concat(chunks);
        stream.respond({ ':status': 200, 'content-type': 'application/octet-stream', 'x-echo-len': String(body.length) });
        // Send 20KB payload across 4KB initial flow-control window -> requires WINDOW_UPDATE frames
        stream.end(body);
      });
    });

    await new Promise<void>((resolve) => h2Server.listen(0, '127.0.0.1', resolve));
    const port = (h2Server.address() as net.AddressInfo).port;
    const beforeSessions = (http2 as any)._activeSessionCount();

    try {
      const client = http2.connect(`http://127.0.0.1:${port}`, { settings: { initialWindowSize: 4096 } });

      // Real PING / PING ACK roundtrip (#420)
      const pingMs = await new Promise<number>((resolve, reject) => {
        client.ping(Buffer.from('12345678'), (err: any, duration: number, payload: Buffer) => {
          if (err) reject(err);
          else {
            expect(payload.toString()).toBe('12345678');
            resolve(duration);
          }
        });
      });
      expect(pingMs).toBeGreaterThanOrEqual(0);

      // Strict header validation on server (#533)
      const valText = await new Promise<string>((resolve) => {
        const req = client.request({ ':method': 'GET', ':path': '/bad-header' });
        let out = '';
        req.on('data', (c: Buffer) => { out += c.toString(); });
        req.on('end', () => resolve(out));
      });
      expect(valText).toBe('validated');

      // 20KB roundtrip exceeding 4KB initialWindowSize proves real WINDOW_UPDATE flow control (#422)
      const bigPayload = Buffer.alloc(20 * 1024, 0x41);
      const echoed = await new Promise<{ status: number; body: Buffer }>((resolve) => {
        const req = client.request({ ':method': 'POST', ':path': '/echo' }, { endStream: false });
        let status = 0;
        const parts: Buffer[] = [];
        req.on('response', (hdrs: any) => { status = hdrs[':status']; });
        req.on('data', (c: Buffer) => parts.push(Buffer.from(c)));
        req.on('end', () => resolve({ status, body: Buffer.concat(parts) }));
        req.end(bigPayload);
      });
      expect(echoed.status).toBe(200);
      expect(echoed.body.length).toBe(bigPayload.length);
      expect(echoed.body.equals(bigPayload)).toBe(true);
      expect((client as any)._windowUpdatesReceived).toBeGreaterThan(0);
      expect((client as any)._windowUpdatesSent).toBeGreaterThan(0);

      await new Promise<void>((resolve) => client.close(resolve));
    } finally {
      await new Promise<void>((resolve) => h2Server.close(() => resolve()));
    }

    // Allow microtasks & teardown to complete -> verify telemetry (#421) and zero leaked sessions (#254, #592)
    await new Promise((r) => setTimeout(r, 25));
    obs.disconnect();
    expect(h2PerfEntries.some((e) => e.name === 'Http2Stream' && e.bytesRead >= 20 * 1024)).toBe(true);
    expect(h2PerfEntries.some((e) => e.name === 'Http2Session')).toBe(true);
    expect((http2 as any)._activeSessionCount()).toBe(beforeSessions);

    // 4. SecureServer allowHTTP1 real wire fallback (#423)
    const dualSrv = http2.createSecureServer({ allowHTTP1: true }, (req: any, res: any) => {
      res.writeHead(200, { 'x-proto': req.httpVersion });
      res.end('http1-fallback-ok');
    });
    await new Promise<void>((resolve) => dualSrv.listen(0, '127.0.0.1', resolve));
    const dualPort = (dualSrv.address() as net.AddressInfo).port;
    try {
      const rawResp = await new Promise<string>((resolve, reject) => {
        const s = net.connect(dualPort, '127.0.0.1', () => {
          s.write('GET /fallback HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n');
        });
        let data = '';
        s.on('data', (c) => { data += c.toString(); });
        s.on('end', () => resolve(data));
        s.on('error', reject);
      });
      expect(rawResp).toContain('HTTP/1.1 200 OK');
      expect(rawResp).toContain('x-proto: 1.1');
      expect(rawResp).toContain('http1-fallback-ok');
    } finally {
      await new Promise<void>((resolve) => dualSrv.close(() => resolve()));
    }
  });
});
