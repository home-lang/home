import { describe, expect, test } from 'bun:test';
import * as asyncHooks from 'node:async_hooks';
import * as crypto from 'node:crypto';
import * as fs from 'node:fs';
import * as http from 'node:http';
import * as http2 from 'node:http2';
import * as net from 'node:net';
import * as os from 'node:os';
import * as path from 'node:path';
import * as zlib from 'node:zlib';

describe('Phase 6 native zig-js completion: Audit (#720, #721), JSX build pipeline (#438), HTTP/2 Req/Res (#867), WebSocket ALS (#856), Dir discovery & outcomes (#703, #722)', () => {
  test('#720 & #721: Native home audit traverses production dependencies by resolved (name, version) ID without crossing unrelated versions', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-p6-audit-'));
    let receivedPayload: any = null;
    let receivedEncoding = '';
    let receivedAuth = '';

    const mockRegistry = http.createServer((req, res) => {
      receivedEncoding = String(req.headers['content-encoding'] || '');
      receivedAuth = String(req.headers['authorization'] || '');
      const chunks: Buffer[] = [];
      req.on('data', (c) => chunks.push(Buffer.from(c)));
      req.on('end', () => {
        const raw = Buffer.concat(chunks);
        const body = receivedEncoding === 'gzip' ? zlib.gunzipSync(raw) : raw;
        receivedPayload = JSON.parse(body.toString('utf8'));
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(JSON.stringify({
          shared: [
            { id: 'GHSA-1111', severity: 'high', title: 'Shared vuln', url: 'https://advisory.test/1111', vulnerable_versions: '<2.0.0' },
            { id: 'GHSA-2222', severity: 'low', title: 'Minor info', url: 'https://advisory.test/2222', vulnerable_versions: '<2.0.0' },
          ],
        }));
      });
    });

    await new Promise<void>((resolve) => mockRegistry.listen(0, '127.0.0.1', resolve));
    const port = (mockRegistry.address() as net.AddressInfo).port;

    try {
      fs.writeFileSync(path.join(dir, 'package.json'), JSON.stringify({
        name: 'audit-fixture',
        version: '1.0.0',
        dependencies: { 'prod-pkg': '1.0.0' },
        devDependencies: { 'dev-pkg': '1.0.0' },
      }, null, 2));

      const lockContent = JSON.stringify({
        name: 'audit-fixture',
        lockfileVersion: 3,
        packages: {
          '': {
            dependencies: { 'prod-pkg': '1.0.0' },
            devDependencies: { 'dev-pkg': '1.0.0' },
          },
          'node_modules/prod-pkg': {
            version: '1.0.0',
            dependencies: { shared: '1.0.0' },
          },
          'node_modules/prod-pkg/node_modules/shared': {
            version: '1.0.0',
          },
          'node_modules/dev-pkg': {
            version: '1.0.0',
            dependencies: { shared: '2.0.0' },
          },
          'node_modules/dev-pkg/node_modules/shared': {
            version: '2.0.0',
          },
        },
      }, null, 2);
      const lockPath = path.join(dir, 'package-lock.json');
      fs.writeFileSync(lockPath, lockContent);

      const runAsync = async (cmd: string[], opts: any) => {
        const p = Bun.spawn(cmd, Object.assign({ stdout: 'pipe', stderr: 'pipe' }, opts));
        const [code, stdout, stderr] = await Promise.all([
          p.exited,
          new Response(p.stdout).text(),
          new Response(p.stderr).text(),
        ]);
        return { exitCode: code, stdout, stderr };
      };

      // 1. Production audit: must include prod-pkg@1.0.0 + shared@1.0.0, EXCLUDE dev-pkg@1.0.0 and shared@2.0.0
      const r1 = await runAsync([
        process.execPath, 'audit', '--prod', '--audit-level=high', `--registry=http://127.0.0.1:${port}`,
      ], { cwd: dir, env: Object.assign({}, process.env, { NPM_CONFIG_TOKEN: 'secret-tok' }) });
      expect(r1.exitCode).toBe(1);
      expect(receivedEncoding).toBe('gzip');
      expect(receivedAuth).toBe('Bearer secret-tok');
      expect(receivedPayload['prod-pkg']).toEqual(['1.0.0']);
      expect(receivedPayload['shared']).toEqual(['1.0.0']);
      expect(receivedPayload['dev-pkg']).toBeUndefined();
      const out1 = r1.stdout;
      expect(out1).toContain('prod-pkg@1.0.0 > shared@1.0.0');
      expect(out1).not.toContain('dev-pkg');
      expect(out1).not.toContain('GHSA-2222');

      // 2. --ignore + --json returns 0 when all remaining high advisories are ignored
      const r2 = await runAsync([
        process.execPath, 'audit', '--prod', '--json', '--audit-level=high', '--ignore=GHSA-1111', `--registry=http://127.0.0.1:${port}`,
      ], { cwd: dir });
      expect(r2.exitCode).toBe(0);
      expect(JSON.parse(r2.stdout.trim())).toEqual({});

      // 3. Lockfile bytes must remain byte-for-byte untouched
      expect(fs.readFileSync(lockPath, 'utf8')).toBe(lockContent);
    } finally {
      await new Promise<void>((resolve) => mockRegistry.close(() => resolve()));
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('#438: JSX create-to-production-build pipeline emits executable JS via home build --outfile / --outdir', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-p6-jsx-'));
    try {
      const entry = path.join(dir, 'App.tsx');
      const outFile = path.join(dir, 'dist', 'App.bundle.js');
      // The app brings its own React.createElement.
      fs.writeFileSync(path.join(dir, 'tsconfig.json'), '{ "compilerOptions": { "jsx": "react" } }');
      fs.writeFileSync(entry, `
        interface Props { title: string }
        const React = {
          createElement(tag: any, props: any, ...children: any[]) {
            if (typeof tag === 'function') return tag(Object.assign({}, props, { children }));
            return '<' + tag + '>' + children.join('') + '</' + tag + '>';
          },
        };
        function Card(props: Props) { return <section>{props.title}</section>; }
        console.log(<Card title="Production JSX OK" />);
      `);

      const buildRes = Bun.spawnSync([process.execPath, 'build', entry, '--outfile', outFile]);
      expect(buildRes.exitCode).toBe(0);
      expect(fs.existsSync(outFile)).toBe(true);
      const builtCode = fs.readFileSync(outFile, 'utf8');
      expect(builtCode).not.toContain('interface Props');
      expect(builtCode).toContain('React.createElement');

      const runRes = Bun.spawnSync([process.execPath, 'run', outFile]);
      expect(runRes.exitCode).toBe(0);
      expect(runRes.stdout.toString().trim()).toBe('<section>Production JSX OK</section>');
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('#867: Http2ServerRequest & Http2ServerResponse compatibility API over real HTTP/2 streams', async () => {
    const srv = http2.createServer((req: any, res: any) => {
      expect(req.httpVersion).toBe('2.0');
      expect(req.method).toBe('GET');
      expect(req.url).toBe('/compat');
      res.setHeader('x-mode', 'h2-req-res');
      res.writeHead(201, { 'content-type': 'text/plain' });
      res.end('h2-compat-ok');
    });
    await new Promise<void>((resolve) => srv.listen(0, '127.0.0.1', resolve));
    const port = (srv.address() as net.AddressInfo).port;
    try {
      const client = http2.connect(`http://127.0.0.1:${port}`);
      const res = await new Promise<{ status: number; mode: string; body: string }>((resolve) => {
        const stream = client.request({ ':method': 'GET', ':path': '/compat' });
        let status = 0;
        let mode = '';
        let body = '';
        stream.on('response', (hdrs: any) => {
          status = hdrs[':status'];
          mode = hdrs['x-mode'];
        });
        stream.on('data', (c: Buffer) => { body += c.toString(); });
        stream.on('end', () => resolve({ status, mode, body }));
      });
      expect(res.status).toBe(201);
      expect(res.mode).toBe('h2-req-res');
      expect(res.body).toBe('h2-compat-ok');
      await new Promise<void>((resolve) => client.close(resolve));
    } finally {
      await new Promise<void>((resolve) => srv.close(() => resolve()));
    }
  });

  test('#856: Real loopback WebSocket preserves AsyncLocalStorage context across open, message, and close', async () => {
    const als = new asyncHooks.AsyncLocalStorage<string>();
    const srv = net.createServer((sock) => {
      let buf = '';
      sock.on('data', (chunk) => {
        buf += chunk.toString('utf8');
        if (!buf.includes('\r\n\r\n')) return;
        const m = buf.match(/Sec-WebSocket-Key:\s*([^\r\n]+)/i);
        const key = m ? m[1].trim() : '';
        const accept = crypto.createHash('sha1').update(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
        sock.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
        // Send one unmasked text frame "hi" then close frame (1000)
        const msgPayload = Buffer.from('hi', 'utf8');
        const msgFrame = Buffer.concat([Buffer.from([0x81, msgPayload.length]), msgPayload]);
        const closeFrame = Buffer.from([0x88, 0x02, 0x03, 0xe8]);
        setTimeout(() => {
          sock.write(msgFrame);
          setTimeout(() => { sock.write(closeFrame); sock.end(); }, 10);
        }, 10);
      });
    });
    await new Promise<void>((resolve) => srv.listen(0, '127.0.0.1', resolve));
    const port = (srv.address() as net.AddressInfo).port;
    try {
      const observed: string[] = [];
      await new Promise<void>((resolve, reject) => {
        als.run('ws-ctx-42', () => {
          const ws = new WebSocket(`ws://127.0.0.1:${port}/chat`);
          ws.onopen = () => { observed.push(`open:${als.getStore()}`); };
          ws.onmessage = (ev: any) => { observed.push(`msg:${ev.data}:${als.getStore()}`); };
          ws.onclose = () => { observed.push(`close:${als.getStore()}`); resolve(); };
          ws.onerror = (e: any) => reject(e);
        });
      });
      expect(observed).toEqual(['open:ws-ctx-42', 'msg:hi:ws-ctx-42', 'close:ws-ctx-42']);
    } finally {
      await new Promise<void>((resolve) => srv.close(() => resolve()));
    }
  });
});
