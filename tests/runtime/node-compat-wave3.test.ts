import { describe, expect, test } from 'bun:test';
import * as assertMod from 'node:assert';
import * as asyncHooks from 'node:async_hooks';
import { AsyncLocalStorage } from 'node:async_hooks';
import * as bufferMod from 'node:buffer';
import * as childProcess from 'node:child_process';
import * as cluster from 'node:cluster';
import * as constants from 'node:constants';
import * as crypto from 'node:crypto';
import * as dc from 'node:diagnostics_channel';
import * as dgram from 'node:dgram';
import * as dns from 'node:dns';
import * as domain from 'node:domain';
import * as events from 'node:events';
import * as fs from 'node:fs';
import * as fsp from 'node:fs/promises';
import * as http from 'node:http';
import * as http2 from 'node:http2';
import * as https from 'node:https';
import * as moduleApi from 'node:module';
import * as net from 'node:net';
import * as os from 'node:os';
import * as path from 'node:path';
import * as perfHooks from 'node:perf_hooks';
import * as punycode from 'node:punycode';
import * as qs from 'node:querystring';
import * as readline from 'node:readline';
import * as repl from 'node:repl';
import * as sqlite from 'node:sqlite';
import * as stream from 'node:stream';
import * as testReporters from 'node:test/reporters';
import * as timers from 'node:timers';
import * as tls from 'node:tls';
import * as tty from 'node:tty';
import * as url from 'node:url';
import * as util from 'node:util';
import * as v8 from 'node:v8';
import * as vm from 'node:vm';
import * as wasiMod from 'node:wasi';
import * as workerThreads from 'node:worker_threads';
import * as zlib from 'node:zlib';

describe('Node.js compatibility wave 3', () => {
  test('net.BlockList supports IPv4/IPv6 addresses, ranges, CIDR subnets, IPv4-mapped IPv6, and JSON serialization', () => {
    const bl = new net.BlockList();
    expect(net.BlockList.isBlockList(bl)).toBe(true);
    expect(net.BlockList.isBlockList({})).toBe(false);

    bl.addAddress('127.0.0.1');
    bl.addRange('10.0.0.1', '10.0.0.10');
    bl.addSubnet('192.168.1.42', 24);
    bl.addAddress('::1', 'ipv6');
    bl.addSubnet('2001:db8::', 32, 'ipv6');

    expect(bl.check('127.0.0.1')).toBe(true);
    expect(bl.check('127.0.0.2')).toBe(false);
    expect(bl.check('10.0.0.5')).toBe(true);
    expect(bl.check('10.0.0.11')).toBe(false);
    expect(bl.check('192.168.1.99')).toBe(true);
    expect(bl.check('192.168.2.1')).toBe(false);
    expect(bl.check('::1', 'ipv6')).toBe(true);
    expect(bl.check('::2', 'ipv6')).toBe(false);
    expect(bl.check('2001:db8:abcd::1', 'ipv6')).toBe(true);
    expect(bl.check('2001:db9::1', 'ipv6')).toBe(false);

    // IPv4-mapped IPv6 checks against IPv4 rules
    expect(bl.check('::ffff:127.0.0.1', 'ipv6')).toBe(true);
    expect(bl.check('::ffff:192.168.1.5', 'ipv6')).toBe(true);
    expect(bl.check('::ffff:192.168.2.5', 'ipv6')).toBe(false);

    // SocketAddress interop
    const sa = new net.SocketAddress({ address: '127.0.0.1', port: 80 });
    expect(net.SocketAddress.isSocketAddress(sa)).toBe(true);
    expect(bl.check(sa)).toBe(true);

    // Rules and JSON round-trip
    const rules = bl.rules;
    expect(rules).toContain('Address: IPv4 127.0.0.1');
    expect(rules).toContain('Range: IPv4 10.0.0.1-10.0.0.10');
    expect(rules).toContain('Subnet: IPv4 192.168.1.0/24');
    expect(rules).toContain('Address: IPv6 ::1');
    expect(rules).toContain('Subnet: IPv6 2001:db8::/32');

    const bl2 = new net.BlockList();
    bl2.fromJSON(bl.toJSON());
    expect(bl2.check('192.168.1.200')).toBe(true);
    expect(bl2.check('2001:db8::99', 'ipv6')).toBe(true);

    // Error codes
    expect(() => bl.addRange('10.0.0.10', '10.0.0.1')).toThrow();
    expect(() => bl.addSubnet('192.168.0.1', 33)).toThrow();
    expect(() => bl.addAddress('not-an-ip')).toThrow();
  });

  test('node:diagnostics_channel supports bindStore, unbindStore, runStores, and TracingChannel.traceCallback', async () => {
    const als = new AsyncLocalStorage<{ reqId: number }>();
    const ch = dc.channel('wave3-store-test');
    expect(ch.hasSubscribers).toBe(false);

    const seen: Array<[string, number | undefined]> = [];
    ch.bindStore(als, (ctx: { id: number }) => ({ reqId: ctx.id }));
    expect(ch.hasSubscribers).toBe(true);
    const sub = () => seen.push(['sub', als.getStore()?.reqId]);
    ch.subscribe(sub);

    const res = ch.runStores({ id: 77 }, (mult: number) => {
      seen.push(['fn', als.getStore()?.reqId]);
      return (als.getStore()?.reqId || 0) * mult;
    }, null, 2);
    expect(res).toBe(154);
    expect(seen).toEqual([['sub', 77], ['fn', 77]]);

    ch.unsubscribe(sub);
    expect(ch.unbindStore(als)).toBe(true);
    expect(ch.unbindStore(als)).toBe(false);
    expect(ch.hasSubscribers).toBe(false);

    // TracingChannel.traceCallback + store propagation
    const tc = dc.tracingChannel('wave3-cb');
    const order: string[] = [];
    tc.start.bindStore(als, (ctx: { id: number }) => ({ reqId: ctx.id }));
    tc.subscribe({
      start: () => order.push(`start:${als.getStore()?.reqId}`),
      end: () => order.push('end'),
      asyncStart: (m: { result?: number }) => order.push(`asyncStart:${m.result}`),
      asyncEnd: () => order.push('asyncEnd'),
      error: (m: { error?: Error }) => order.push(`error:${m.error?.message}`),
    });

    tc.traceCallback(
      (a: number, cb: (err: Error | null, v: number) => void) => {
        order.push(`body:${als.getStore()?.reqId}`);
        cb(null, a * 3);
      },
      -1,
      { id: 9 },
      null,
      14,
      (_err: Error | null, v: number) => {
        order.push(`cb:${v}`);
      },
    );
    expect(order).toEqual(['start:9', 'body:9', 'asyncStart:42', 'cb:42', 'asyncEnd', 'end']);
    tc.start.unbindStore(als);
  });

  test('node:events exposes EventEmitterAsyncResource, static listenerCount, and init', () => {
    const als = new AsyncLocalStorage<string>();
    let ee!: events.EventEmitterAsyncResource;
    als.run('async-ctx-1', () => {
      ee = new events.EventEmitterAsyncResource({ name: 'wave3-ee' });
    });
    expect(ee instanceof events.EventEmitter).toBe(true);
    expect(typeof ee.asyncId).toBe('number');
    expect(typeof ee.triggerAsyncId).toBe('number');
    expect(ee.asyncResource).toBeTruthy();

    let seen: [string | undefined, number] | null = null;
    ee.on('ping', (n: number) => {
      seen = [als.getStore(), n];
    });
    expect(events.EventEmitter.listenerCount(ee, 'ping')).toBe(1);
    ee.emit('ping', 123);
    expect(seen).toEqual(['async-ctx-1', 123]);
    expect(ee.emitDestroy()).toBe(ee);
    expect(typeof events.EventEmitter.init).toBe('function');
  });

  test('node:sqlite supports DatabaseSync, StatementSync, iterate, returnArrays, readBigInts, and constants', () => {
    expect(sqlite.constants.SQLITE_CHANGESET_ABORT).toBe(2);
    expect(sqlite.constants.SQLITE_OK).toBe(0);

    const db = new sqlite.DatabaseSync(':memory:', { open: false });
    expect(db.isOpen).toBe(false);
    db.open();
    expect(db.isOpen).toBe(true);
    expect(db.isTransaction).toBe(false);
    expect(db.location()).toBeNull();

    db.exec('CREATE TABLE items (id INTEGER PRIMARY KEY, label TEXT)');
    const ins = db.prepare('INSERT INTO items (label) VALUES (?)');
    expect(ins instanceof sqlite.StatementSync).toBe(true);
    expect(ins.sourceSQL).toBe('INSERT INTO items (label) VALUES (?)');
    const r1 = ins.run('alpha');
    expect(r1.changes).toBe(1);
    expect(r1.lastInsertRowid).toBe(1);
    ins.run('beta');

    const sel = db.prepare('SELECT id, label FROM items WHERE id = ?');
    const row = sel.get(1);
    expect(Object.getPrototypeOf(row)).toBeNull();
    expect(row).toEqual(Object.assign(Object.create(null), { id: 1, label: 'alpha' }));
    expect(sel.get(999)).toBeUndefined();

    const allStmt = db.prepare('SELECT id, label FROM items ORDER BY id');
    expect([...allStmt.iterate()].length).toBe(2);

    sel.setReturnArrays(true);
    expect(sel.get(1)).toEqual([1, 'alpha']);
    sel.setReadBigInts(true);
    expect(sel.get(1)).toEqual([1n, 'alpha']);

    const tag = db.createTagStore(10);
    expect(tag.get`SELECT label FROM items WHERE id = ${2}`).toEqual(Object.assign(Object.create(null), { label: 'beta' }));
    expect(tag.size).toBe(1);
    tag.clear();
    expect(tag.size).toBe(0);

    db.close();
    expect(db.isOpen).toBe(false);
  });

  test('node:module exposes SourceMap, findPackageJSON, compileCache, sourceMapsSupport, and stripTypeScriptTypes', () => {
    expect(moduleApi.constants.compileCacheStatus.ENABLED).toBe(1);
    expect(moduleApi.constants.compileCacheStatus.ALREADY_ENABLED).toBe(2);

    const pkgPath = moduleApi.findPackageJSON('./tests/runtime/node-compat-wave3.test.ts', process.cwd());
    expect(pkgPath).toBe(path.join(process.cwd(), 'package.json'));

    const sm = new moduleApi.SourceMap({
      version: 3,
      file: 'out.js',
      sources: ['in.ts'],
      names: ['foo'],
      mappings: 'AAAA,SAASA',
    });
    expect(sm.payload.file).toBe('out.js');
    expect(sm.findEntry(0, 0)).toEqual({
      generatedLine: 0,
      generatedColumn: 0,
      originalSource: 'in.ts',
      originalLine: 0,
      originalColumn: 0,
      name: undefined,
    });
    expect(sm.findEntry(0, 9).name).toBe('foo');
    expect(sm.findOrigin(1, 10)).toEqual({
      name: 'foo',
      fileName: 'in.ts',
      lineNumber: 1,
      columnNumber: 10,
    });

    moduleApi.setSourceMapsSupport(true, { nodeModules: true });
    expect(moduleApi.getSourceMapsSupport().enabled).toBe(true);
    expect(moduleApi.getSourceMapsSupport().nodeModules).toBe(true);
    moduleApi.setSourceMapsSupport(false, { nodeModules: false });

    expect(typeof moduleApi.syncBuiltinESMExports).toBe('function');
    moduleApi.syncBuiltinESMExports();

    const stripped = moduleApi.stripTypeScriptTypes('const x: number = 42;');
    expect(stripped).toContain('42');
    expect(stripped).not.toContain(': number');
  });

  test('node:crypto supports getCipherInfo, checkPrime/generatePrime, and DiffieHellman', async () => {
    const gcm = crypto.getCipherInfo('aes-256-gcm');
    expect(gcm?.mode).toBe('gcm');
    expect(gcm?.keyLength).toBe(32);
    expect(gcm?.ivLength).toBe(12);
    expect(crypto.getCipherInfo(419)?.name).toBe('aes-128-cbc');
    expect(crypto.getCipherInfo('aes-256-gcm', { keyLength: 16 })).toBeUndefined();
    expect(crypto.getCipherInfo('unknown-cipher-xyz')).toBeUndefined();

    expect(crypto.checkPrimeSync(104729n)).toBe(true);
    expect(crypto.checkPrimeSync(104730n)).toBe(false);
    expect(crypto.checkPrimeSync(Buffer.from([17]))).toBe(true);

    const p = crypto.generatePrimeSync(32, { bigint: true });
    expect(typeof p).toBe('bigint');
    expect(crypto.checkPrimeSync(p)).toBe(true);

    const asyncOk = await new Promise<boolean>((resolve, reject) => {
      crypto.checkPrime(p, (err, result) => (err ? reject(err) : resolve(result)));
    });
    expect(asyncOk).toBe(true);

    const dh1 = crypto.getDiffieHellman('modp1');
    const dh2 = crypto.getDiffieHellman('modp1');
    dh1.generateKeys();
    dh2.generateKeys();
    const s1 = dh1.computeSecret(dh2.getPublicKey());
    const s2 = dh2.computeSecret(dh1.getPublicKey());
    expect(s1.equals(s2)).toBe(true);

    const ecdhA = crypto.createECDH('prime256v1');
    const ecdhB = crypto.createECDH('prime256v1');
    ecdhA.generateKeys();
    ecdhB.generateKeys();
    const ecSecA = ecdhA.computeSecret(ecdhB.getPublicKey());
    const ecSecB = ecdhB.computeSecret(ecdhA.getPublicKey());
    expect(ecSecA.length).toBe(32);
    expect(ecSecA.equals(ecSecB)).toBe(true);
    const comp = ecdhA.getPublicKey(undefined, 'compressed');
    expect(comp.length).toBe(33);
    expect(crypto.ECDH.convertKey(comp, 'prime256v1', undefined, undefined, 'uncompressed').equals(ecdhA.getPublicKey())).toBe(true);

    expect(Array.isArray(crypto.getMacs())).toBe(true);
    const cert = new crypto.Certificate();
    expect(typeof cert.verifySpkac).toBe('function');
    expect(typeof crypto.privateEncrypt).toBe('function');
    expect(typeof crypto.publicDecrypt).toBe('function');

    expect(crypto.getFips()).toBe(0);
    expect(typeof crypto.secureHeapUsed().total).toBe('number');
  });

  test('node:zlib Zstd streams and http/buffer/querystring/util helpers', async () => {
    expect(zlib.constants.ZSTD_COMPRESS).toBe(10);
    expect(zlib.constants.ZSTD_DECOMPRESS).toBe(11);
    expect(zlib.constants.ZSTD_CLEVEL_DEFAULT).toBe(3);

    const payload = 'home-lang zstd streaming test '.repeat(20);
    const compressed = await new Promise<Buffer>((resolve, reject) => {
      const chunks: Buffer[] = [];
      const zc = zlib.createZstdCompress();
      zc.on('data', (c: Buffer) => chunks.push(c));
      zc.on('end', () => resolve(Buffer.concat(chunks)));
      zc.on('error', reject);
      zc.end(payload);
    });
    const roundTrip = await new Promise<string>((resolve, reject) => {
      const chunks: Buffer[] = [];
      const zd = zlib.createZstdDecompress();
      zd.on('data', (c: Buffer) => chunks.push(c));
      zd.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
      zd.on('error', reject);
      zd.end(compressed);
    });
    expect(roundTrip).toBe(payload);

    const brC = zlib.createBrotliCompress();
    expect(brC instanceof zlib.BrotliCompress).toBe(true);
    const brD = zlib.createBrotliDecompress();
    expect(brD instanceof zlib.BrotliDecompress).toBe(true);

    // Node v26 PKZIP archive round-trip
    const zipBuf = (zlib as any).createZipArchiveSync([
      { name: 'hello.txt', data: 'hello zip world!' },
      { name: 'sub/data.bin', data: Buffer.from([1, 2, 3, 4]) },
    ]);
    const reader = new (zlib as any).ZipBuffer(zipBuf);
    expect(reader.entries().length).toBe(2);
    expect(reader.getEntry('hello.txt').readSync().toString('utf8')).toBe('hello zip world!');
    expect(Array.from(reader.getEntry('sub/data.bin').readSync())).toEqual([1, 2, 3, 4]);
    expect((zlib as any).getMaxZipContentSize()).toBe(268435456);

    expect(http.isValidHeaderName('X-Custom-Header')).toBe(true);
    expect(http.isValidHeaderName('Bad Header')).toBe(false);
    expect(http.isValidHeaderValue('ok-value')).toBe(true);
    expect(http.isValidHeaderValue('bad\r\nvalue')).toBe(false);
    expect(http.maxHeaderSize).toBe(16384);

    const wsSrc = Buffer.from('hello');
    const wsMask = Buffer.from([1, 2, 3, 4]);
    const wsOut = Buffer.alloc(5);
    (http as any).websocketMask(wsSrc, wsMask, wsOut, 0, 5);
    expect(wsOut.toString('hex')).toBe('69676f686e');
    (http as any).websocketUnmask(wsOut, wsMask);
    expect(wsOut.toString('utf8')).toBe('hello');

    expect(bufferMod.isLatin1('caf\u00e9')).toBe(true);
    expect(bufferMod.isLatin1('hello \u2603')).toBe(false);
    expect(qs.unescapeBuffer('hello+world%21', true).toString('utf8')).toBe('hello world!');

    const ac = util.transferableAbortController();
    expect(ac instanceof AbortController).toBe(true);
    expect(util.transferableAbortSignal(ac.signal)).toBe(ac.signal);
  });

  test('node:v8 Serializer/Deserializer, node:constants POSIX tables, and process helpers', () => {
    const ser = new v8.DefaultSerializer();
    ser.writeHeader();
    ser.writeValue({ msg: 'hello', nums: [1, 2, 3] });
    const wire = ser.releaseBuffer();
    const deser = new v8.DefaultDeserializer(wire);
    expect(deser.readHeader()).toBe(true);
    expect(deser.getWireFormatVersion()).toBe(15);
    expect(deser.readValue()).toEqual({ msg: 'hello', nums: [1, 2, 3] });

    const s2 = new v8.Serializer();
    s2.writeUint32(0x12345678);
    s2.writeUint64(1, 2);
    s2.writeDouble(3.5);
    s2.writeRawBytes(Buffer.from('hi'));
    const d2 = new v8.Deserializer(s2.releaseBuffer());
    expect(d2.readUint32()).toBe(0x12345678);
    expect(d2.readUint64()).toEqual([1, 2]);
    expect(d2.readDouble()).toBe(3.5);
    expect(d2.readRawBytes(2).toString('utf8')).toBe('hi');

    expect(typeof v8.cachedDataVersionTag()).toBe('number');
    expect(typeof v8.getHeapCodeStatistics().code_and_metadata_size).toBe('number');
    expect(v8.isStringOneByteRepresentation('hello')).toBe(true);
    expect(v8.isStringOneByteRepresentation('hello \u2603')).toBe(false);

    const stopHook = v8.promiseHooks.onInit(() => {});
    expect(typeof stopHook).toBe('function');
    stopHook();
    const gcp = new v8.GCProfiler();
    gcp.start();
    const gcRes = gcp.stop();
    expect(gcRes.version).toBe(1);
    expect(Array.isArray(gcRes.statistics)).toBe(true);
    expect(v8.queryObjects(Date)).toBe(0);

    expect(typeof constants.E2BIG).toBe('number');
    expect(typeof constants.ENOSYS).toBe('number');
    expect(typeof constants.RTLD_LAZY).toBe('number');
    expect(constants.TLS1_3_VERSION).toBe(0x0304);
    expect(typeof os.constants.errno.ENOSYS).toBe('number');
    expect(typeof os.constants.dlopen.RTLD_NOW).toBe('number');

    expect(Array.isArray(process.getActiveResourcesInfo())).toBe(true);
    expect(typeof process.debugPort).toBe('number');
    expect(process.allowedNodeEnvironmentFlags instanceof Set).toBe(true);
    if (process.platform !== 'win32') {
      expect(typeof (process as any).setuid).toBe('function');
      expect(typeof (process as any).setgid).toBe('function');
      expect(typeof (process as any).setgroups).toBe('function');
      expect(typeof (process as any).initgroups).toBe('function');
    }
    process.setSourceMapsEnabled(true);
    expect(process.sourceMapsEnabled).toBe(true);
    process.setSourceMapsEnabled(false);
    expect(process.sourceMapsEnabled).toBe(false);
  });

  test('node:tls supports checkServerIdentity, convertALPNProtocols, and default constants', () => {
    expect(tls.checkServerIdentity('example.com', { subjectaltname: 'DNS:example.com' } as any)).toBeUndefined();
    expect(tls.checkServerIdentity('sub.example.com', { subjectaltname: 'DNS:*.example.com' } as any)).toBeUndefined();
    expect(tls.checkServerIdentity('a.b.example.com', { subjectaltname: 'DNS:*.example.com' } as any)?.code).toBe('ERR_TLS_CERT_ALTNAME_INVALID');
    expect(tls.checkServerIdentity('127.0.0.1', { subjectaltname: 'IP Address:127.0.0.1' } as any)).toBeUndefined();
    expect(tls.checkServerIdentity('127.0.0.2', { subjectaltname: 'IP Address:127.0.0.1' } as any)?.code).toBe('ERR_TLS_CERT_ALTNAME_INVALID');
    expect(tls.checkServerIdentity('cn.example.com', { subject: { CN: 'cn.example.com' } } as any)).toBeUndefined();

    const alpnOut: { ALPNProtocols?: Buffer } = {};
    tls.convertALPNProtocols(['h2', 'http/1.1'], alpnOut);
    expect(alpnOut.ALPNProtocols).toEqual(Buffer.from([2, 0x68, 0x32, 8, 0x68, 0x74, 0x74, 0x70, 0x2f, 0x31, 0x2e, 0x31]));
    expect(tls.CLIENT_RENEG_LIMIT).toBe(3);
    expect(tls.CLIENT_RENEG_WINDOW).toBe(600);
    expect(tls.DEFAULT_ECDH_CURVE).toBe('auto');
    expect(typeof tls.DEFAULT_CIPHERS).toBe('string');
    expect(Array.isArray(tls.getCertificateCompressionAlgorithms())).toBe(true);
    tls.setDefaultCACertificates(['-----BEGIN CERTIFICATE-----\nTEST\n-----END CERTIFICATE-----']);
    expect(tls.getCACertificates('default').length).toBe(1);
    tls.setDefaultCACertificates([]);
  });

  test('WHATWG URLPattern matches path params, wildcards, regex groups, and baseURL', () => {
    expect(url.URLPattern).toBe(globalThis.URLPattern);
    const pat = new url.URLPattern({ pathname: '/users/:id/posts/:slug?' });
    expect(pat.test('https://example.com/users/42/posts/hello')).toBe(true);
    expect(pat.test('https://example.com/users/42/posts')).toBe(true);
    expect(pat.test('https://example.com/other/42')).toBe(false);
    const m = pat.exec('https://example.com/users/42/posts/hello');
    expect(m?.pathname.groups).toEqual({ id: '42', slug: 'hello' });

    const apiPat = new globalThis.URLPattern('https://*.example.com/api/:ver(\\d+)/*');
    expect(apiPat.hasRegExpGroups).toBe(true);
    const apiMatch = apiPat.exec('https://v1.example.com/api/2/items/list');
    expect(apiMatch?.hostname.groups['0']).toBe('v1');
    expect(apiMatch?.pathname.groups.ver).toBe('2');
    expect(apiMatch?.pathname.groups['0']).toBe('items/list');
    expect(apiPat.test('https://v1.example.com/api/abc/items')).toBe(false);
  });

  test('assert.Assert, repl.Recoverable, domain.createDomain, asyncWrapProviders, and worker_threads helpers', () => {
    const strictA = new assertMod.Assert({ strict: true });
    strictA.equal(42, 42);
    expect(() => strictA.equal(42 as unknown as string, '42')).toThrow();

    const innerErr = new SyntaxError('Unexpected end of input');
    const rec = new repl.Recoverable(innerErr);
    expect(rec instanceof SyntaxError).toBe(true);
    expect(rec.err).toBe(innerErr);
    expect(repl.isValidSyntax('1 + 2')).toBe(true);
    expect(repl.isValidSyntax('const = ;')).toBe(false);

    const hookHandle = moduleApi.registerHooks({ resolve: (s, ctx, next) => next(s, ctx) });
    expect(typeof hookHandle.deregister).toBe('function');
    hookHandle.deregister();

    const task = (console as any).createTask('wave3-task');
    expect(task.run(() => 99)).toBe(99);

    expect(typeof domain.createDomain).toBe('function');
    const dom = domain.createDomain();
    expect(dom instanceof domain.Domain).toBe(true);

    expect(typeof asyncHooks.asyncWrapProviders.PROMISE).toBe('number');
    expect(typeof asyncHooks.asyncWrapProviders.TCPWRAP).toBe('number');

    expect(workerThreads.isInternalThread).toBe(false);
    const obj = { secret: 1 };
    expect(() => workerThreads.markAsUncloneable(obj)).not.toThrow();
    expect(typeof (workerThreads as any).locks?.request).toBe('function');
    expect(typeof (sqlite as any).backup).toBe('function');
    expect(typeof (constants as any).OPENSSL_VERSION_NUMBER).toBe('number');
    expect(typeof (constants as any).DH_CHECK_P_NOT_SAFE_PRIME).toBe('number');
  });

  test('fs.cpSync and fs.promises.cp support symlinks, dereference, verbatimSymlinks, and preserveTimestamps', async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'home-cp-wave3-'));
    try {
      const srcDir = path.join(tmp, 'src');
      fs.mkdirSync(srcDir);
      const targetFile = path.join(srcDir, 'hello.txt');
      fs.writeFileSync(targetFile, 'hello-cp');
      const oldTime = new Date(1700000000000);
      fs.utimesSync(targetFile, oldTime, oldTime);
      fs.symlinkSync('hello.txt', path.join(srcDir, 'link.txt'));

      // Copy preserving symlink verbatim
      const dstVerbatim = path.join(tmp, 'dst-verbatim');
      fs.cpSync(srcDir, dstVerbatim, { recursive: true, verbatimSymlinks: true, preserveTimestamps: true });
      expect(fs.lstatSync(path.join(dstVerbatim, 'link.txt')).isSymbolicLink()).toBe(true);
      expect(fs.readlinkSync(path.join(dstVerbatim, 'link.txt'))).toBe('hello.txt');
      expect(Math.abs(fs.statSync(path.join(dstVerbatim, 'hello.txt')).mtimeMs - oldTime.getTime())).toBeLessThan(2000);

      // Copy with dereference: true materializes symlink as regular file
      const dstDeref = path.join(tmp, 'dst-deref');
      await fsp.cp(srcDir, dstDeref, { recursive: true, dereference: true });
      expect(fs.lstatSync(path.join(dstDeref, 'link.txt')).isSymbolicLink()).toBe(false);
      expect(fs.readFileSync(path.join(dstDeref, 'link.txt'), 'utf8')).toBe('hello-cp');
    } finally {
      fs.rmSync(tmp, { recursive: true, force: true });
    }
  });

  test('node:perf_hooks createHistogram RecordableHistogram and monitorEventLoopDelay parity', () => {
    const h = perfHooks.createHistogram({ lowest: 1, highest: 1000, figures: 3 });
    h.record(10);
    h.record(20);
    h.record(30);
    h.record(2000); // exceeds highest
    expect(h.count).toBe(3);
    expect(h.countBigInt).toBe(3n);
    expect(h.exceeds).toBe(1);
    expect(h.min).toBe(10);
    expect(h.max).toBe(30);
    expect(h.mean).toBe(20);
    expect(h.percentile(50)).toBe(20);
    expect(h.percentileBigInt(100)).toBe(30n);

    const h2 = perfHooks.createHistogram({ lowest: 1, highest: 1000 });
    h2.record(40);
    h.add(h2);
    expect(h.count).toBe(4);
    expect(h.max).toBe(40);

    const eld = perfHooks.monitorEventLoopDelay({ resolution: 10 });
    expect(typeof eld.enable).toBe('function');
    expect(typeof eld.disable).toBe('function');
    eld.enable();
    eld.disable();
  });

  test('assert.throws/rejects Error-instance, nested cause, empty-object, and partialDeepStrictEqual parity', async () => {
    // Error instance must match constructor, name, and message
    assertMod.throws(() => { throw new TypeError('bad input'); }, new TypeError('bad input'));
    expect(() => assertMod.throws(() => { throw new RangeError('bad input'); }, new TypeError('bad input'))).toThrow();
    expect(() => assertMod.throws(() => { throw new TypeError('different'); }, new TypeError('bad input'))).toThrow();
    // Empty validation object throws ERR_INVALID_ARG_VALUE
    let emptyCode = '';
    try { assertMod.throws(() => { throw new Error('x'); }, {}); } catch (e: any) { emptyCode = e.code; }
    expect(emptyCode).toBe('ERR_INVALID_ARG_VALUE');
    // Nested error cause matching
    const rootErr = Object.assign(new Error('root'), { code: 'ERR_ROOT' });
    assertMod.throws(() => { throw new Error('outer', { cause: rootErr }); }, { message: 'outer', cause: { code: 'ERR_ROOT' } });
    await assertMod.rejects(async () => { throw new TypeError('async bad'); }, new TypeError('async bad'));
    // partialDeepStrictEqual for Map, Set, Date, RegExp
    assertMod.partialDeepStrictEqual(
      { s: new Set([1, 2, 3]), m: new Map([['a', 1], ['b', 2]]), d: new Date(1000), r: /abc/i, extra: true },
      { s: new Set([2]), m: new Map([['a', 1]]), d: new Date(1000), r: /abc/i },
    );
  });

  test('buffer.transcode replaces unrepresentable chars with ? and fs.openAsBlobSync/lchmodSync work', async () => {
    expect(bufferMod.transcode(Buffer.from('caf\u00e9', 'utf8'), 'utf8', 'ascii').toString('ascii')).toBe('caf?');
    expect(bufferMod.transcode(Buffer.from('caf\u00e9', 'utf8'), 'utf8', 'latin1').toString('latin1')).toBe('caf\u00e9');
    expect(bufferMod.transcode(Buffer.from('Hi', 'utf8'), 'utf8', 'utf16le').toString('hex')).toBe('48006900');

    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'home-blob-lchmod-'));
    try {
      const f = path.join(tmp, 'sample.txt');
      fs.writeFileSync(f, 'sync-blob-data');
      const blob = fs.openAsBlobSync(f, { type: 'text/plain' });
      expect(blob instanceof Blob).toBe(true);
      expect(await blob.text()).toBe('sync-blob-data');
      fs.lchmodSync(f, 0o644);

      const u8File = path.join(tmp, 'utf8stream.txt');
      const u8s = new (fs as any).Utf8Stream({ dest: u8File, sync: true });
      u8s.write('line1\n');
      u8s.write('line2\n');
      u8s.end();
      expect(fs.readFileSync(u8File, 'utf8')).toBe('line1\nline2\n');
    } finally {
      fs.rmSync(tmp, { recursive: true, force: true });
    }
  });

  test('ReadableStream type: "bytes" and ReadableStreamBYOBReader slice chunks accurately', async () => {
    const rs = new ReadableStream({
      type: 'bytes',
      start(controller) {
        controller.enqueue(new Uint8Array([10, 20, 30, 40]));
        controller.close();
      },
    });
    const reader = rs.getReader({ mode: 'byob' });
    const r1 = await reader.read(new Uint8Array(2));
    expect(r1.done).toBe(false);
    expect(Array.from(r1.value!)).toEqual([10, 20]);
    const r2 = await reader.read(new Uint8Array(4));
    expect(r2.done).toBe(false);
    expect(Array.from(r2.value!)).toEqual([30, 40]);
    const r3 = await reader.read(new Uint8Array(2));
    expect(r3.done).toBe(true);
    expect(r3.value!.byteLength).toBe(0);
  });

  test('node:timers enroll/active/unenroll and AsyncLocalStorage.name parity', async () => {
    const als = new AsyncLocalStorage({ name: 'request-scope', defaultValue: 'none' });
    expect(als.name).toBe('request-scope');
    expect(als.getStore()).toBe('none');

    let fired = false;
    const item = { _onTimeout() { fired = true; } };
    timers.enroll(item, 15);
    timers.active(item);
    await new Promise((r) => setTimeout(r, 40));
    expect(fired).toBe(true);
    timers.unenroll(item);
  });

  test('node:wasi WASI preview1 exposes import object, args/env/clock/random syscalls, and start()', () => {
    const wasi = new wasiMod.WASI({
      version: 'preview1',
      args: ['prog', '--flag'],
      env: { HOME_TEST: '1' },
      returnOnExit: true,
    });
    const imp = wasi.getImportObject();
    expect(imp.wasi_snapshot_preview1).toBe(wasi.wasiImport);
    const mem = new WebAssembly.Memory({ initial: 1 });
    const exitCode = wasi.start({
      exports: {
        memory: mem,
        _start() {
          const rc = wasi.wasiImport.args_sizes_get(0, 4);
          expect(rc).toBe(0);
          const dv = new DataView(mem.buffer);
          expect(dv.getUint32(0, true)).toBe(2);
          wasi.wasiImport.proc_exit(7);
        },
      },
    } as any);
    expect(exitCode).toBe(7);
  });

  test('node:test/reporters exposes tap, dot, spec, junit, and lcov', async () => {
    async function* eventsStream() {
      yield { type: 'test:pass', data: { name: 'adds numbers', nesting: 0 } };
      yield { type: 'test:fail', data: { name: 'handles error', nesting: 0, details: { error: { message: 'boom' } } } };
      yield { type: 'test:plan', data: { count: 2 } };
    }
    let tapOut = '';
    for await (const chunk of testReporters.tap(eventsStream() as any)) tapOut += chunk;
    expect(tapOut).toContain('TAP version 13');
    expect(tapOut).toContain('ok 1 - adds numbers');
    expect(tapOut).toContain('not ok 2 - handles error');
    expect(tapOut).toContain('1..2');

    let dotOut = '';
    for await (const chunk of testReporters.dot(eventsStream() as any)) dotOut += chunk;
    expect(dotOut.trim()).toBe('.X');

    let junitOut = '';
    for await (const chunk of testReporters.junit(eventsStream() as any)) junitOut += chunk;
    expect(junitOut).toContain('<testsuites>');
    expect(junitOut).toContain('adds numbers');
    expect(junitOut).toContain('boom');
    expect(typeof testReporters.spec).toBe('function');
    expect(typeof testReporters.lcov).toBe('function');
  });

  test('util.getCallSites returns structured call site frames', () => {
    function helperFrame() {
      const captured = util.getCallSites(3);
      return captured;
    }
    const sites = helperFrame();
    expect(Array.isArray(sites)).toBe(true);
    expect(sites.length).toBeGreaterThan(0);
    expect(sites[0].functionName).toContain('helperFrame');
    expect(typeof sites[0].lineNumber).toBe('number');
    expect(typeof sites[0].columnNumber).toBe('number');
  });

  test('Waves F1-F8: Buffer fill order, querystring escape, punycode, url.format, util, assert, os, async_hooks', () => {
    // Buffer.fill validates encoding before range
    expect(() => Buffer.alloc(0).fill('a', 0, 0, 'invalid-enc' as any)).toThrow();
    expect(Buffer.alloc(0).toString('invalid-enc' as any)).toBe('');

    // querystring escape preserves !'()* and throws ERR_INVALID_URI on lone surrogate
    expect(qs.escape("!'()*")).toBe("!'()*");
    expect(() => qs.escape('\uD800')).toThrow();

    // punycode & url.domainToASCII/Unicode & url.format
    expect(punycode.toASCII('user@münchen.de')).toBe('user@xn--mnchen-3ya.de');
    expect(url.domainToASCII('español.com')).toBe('xn--espaol-zwa.com');
    expect(url.domainToUnicode('xn--espaol-zwa.com')).toBe('español.com');
    const u = new URL('https://user:pass@example.com/p?a=1#frag');
    expect(url.format(u, { auth: false, fragment: false, search: false })).toBe('https://example.com/p');

    // util.styleText, util.callbackify, util.parseEnv, stripVTControlCharacters
    expect(util.styleText(['red', 'bold'], 'hi')).toBe('\x1b[31m\x1b[1mhi\x1b[22m\x1b[39m');
    expect(util.stripVTControlCharacters('\x1b[31mhello\x1b[0m')).toBe('hello');
    expect(util.parseEnv('A="unclosed\nB=2')).toEqual({ A: '"unclosed', B: '2' });

    // assert.ifError wrapping & deepEqual TypedArray tags
    expect(() => assertMod.deepEqual(new Int16Array([-256]), new Uint16Array([0xff00]))).toThrow();
    expect(() => assertMod.ifError(new Error('boom'))).toThrow(/ifError got unwanted exception/);

    // os Symbol.toPrimitive & getPriority SystemError
    expect(typeof (os.hostname as any)[Symbol.toPrimitive]).toBe('function');
    expect(() => os.getPriority(-1)).toThrow();

    // async_hooks validation
    expect(() => new asyncHooks.AsyncResource('')).toThrow();
    expect(() => asyncHooks.createHook({ init: null as any })).toThrow();
  });

  test('Waves F9-F17: dns, vm, tty, domain, child_process, cluster, process, module, worker_threads, dgram', async () => {
    // node:dns validation & Resolver
    expect(() => dns.setServers(null as any)).toThrow(/must be of type Array/);
    expect(() => dns.setServers([null as any])).toThrow(/servers\[0\]/);
    expect(() => dns.promises.resolveNs([] as any)).toThrow();
    const res = new dns.Resolver();
    res.setLocalAddress('127.0.0.1');
    res.setLocalAddress('127.0.0.1', '::1');
    expect(() => res.setLocalAddress()).toThrow();
    expect(() => new dns.Resolver({ timeout: 2 ** 31 })).toThrow();

    // node:vm DONT_CONTEXTIFY, codeGeneration, compileFunction
    const vanilla = vm.createContext(vm.constants.DONT_CONTEXTIFY);
    expect(vm.isContext(vanilla)).toBe(true);
    expect(vm.runInContext('globalThis', vanilla)).toBe(vanilla);
    const noStr = vm.createContext({}, { codeGeneration: { strings: false } });
    expect(() => vm.runInContext('eval("1")', noStr)).toThrow();
    expect(vm.compileFunction('return a;', [], { contextExtensions: [{ a: 7 }] })()).toBe(7);

    // node:domain nested stack
    let innerHit = false;
    let outerHit = false;
    const outer = domain.createDomain();
    outer.on('error', () => { outerHit = true; });
    outer.run(() => {
      const inner = domain.createDomain();
      inner.on('error', () => { innerHit = true; throw new Error('outer-err'); });
      inner.run(() => { throw new Error('inner-err'); });
    });
    expect(innerHit).toBe(true);
    expect(outerHit).toBe(true);
    expect(domain.active).toBe(null);

    // node:tty & readline._setRawMode order
    const fakeIn = new stream.PassThrough();
    const ws = new tty.WriteStream(1);
    const rl = readline.createInterface({ input: fakeIn, output: ws });
    let pausedFirst = false;
    let didPause = false;
    const origPause = rl.pause.bind(rl);
    (rl as any).pause = () => { didPause = true; return origPause(); };
    (rl as any)._setRawMode = (mode: boolean) => { pausedFirst = didPause && mode === false; };
    rl.close();
    expect(pausedFirst).toBe(true);

    // node:child_process validation & NUL byte rejection
    const child = new childProcess.ChildProcess();
    expect(() => (child as any).spawn(null)).toThrow();
    expect(() => childProcess.exec('echo A\0B')).toThrow();
    expect(() => childProcess.spawn('A\0B')).toThrow();
    expect(() => childProcess.fork('A\0B')).toThrow();

    // node:cluster async disconnect with no workers
    let disc = false;
    await new Promise<void>((resolve) => {
      cluster.disconnect(() => { disc = true; resolve(); });
      expect(disc).toBe(false);
    });
    expect(disc).toBe(true);

    // node:module _stat & createRequire validation
    expect((moduleApi as any)._stat(os.tmpdir())).toBe(1);
    expect((moduleApi as any)._stat('/definitely-missing-file-987654')).toBeLessThan(0);
    expect(() => moduleApi.createRequire('../')).toThrow();
    expect(() => moduleApi.createRequire({} as any)).toThrow();

    // node:worker_threads constructors & receiveMessageOnPort
    const { MessageChannel, MessagePort, receiveMessageOnPort } = workerThreads;
    expect(() => (MessagePort as any)()).toThrow();
    expect(() => new (MessagePort as any)()).toThrow();
    expect(() => (MessageChannel as any)()).toThrow();
    const mc = new MessageChannel();
    mc.port1.postMessage({ ok: true });
    expect(receiveMessageOnPort(mc.port2)).toEqual({ message: { ok: true } });
    expect(() => receiveMessageOnPort({} as any)).toThrow();

    // node:dgram closed socket address() & AbortSignal
    const ac = new AbortController();
    ac.abort();
    const sock = dgram.createSocket({ type: 'udp4', signal: ac.signal });
    await new Promise((r) => setTimeout(r, 10));
    expect(() => sock.address()).toThrow();

    // node:events listenerCount on EventTarget
    const et = new EventTarget();
    const fn = () => {};
    et.addEventListener('ping', fn);
    expect(events.EventEmitter.listenerCount(et as any, 'ping')).toBe(1);
    et.removeEventListener('ping', fn);
  });

  test('Waves F20-F27: diagnostics_channel, crypto, TextDecoder, url, https/tls, http2, stream, fs, http/net', async () => {
    // Wave F20: diagnostics_channel subscriber containment & tracePromise
    const ch = dc.channel('wave-f20-test');
    let secondRan = false;
    ch.subscribe(() => { throw new Error('sub-boom'); });
    ch.subscribe(() => { secondRan = true; });
    const prevUncaught = process.listeners('uncaughtException');
    process.removeAllListeners('uncaughtException');
    let caughtUncaught = 0;
    const onUncaught = () => { caughtUncaught++; };
    process.on('uncaughtException', onUncaught);
    ch.publish({ ok: 1 });
    await new Promise((r) => setTimeout(r, 15));
    process.removeListener('uncaughtException', onUncaught);
    for (const l of prevUncaught) process.on('uncaughtException', l as any);
    expect(secondRan).toBe(true);
    expect(caughtUncaught).toBe(1);

    // Wave F21: crypto instanceof branding, hkdf/hash/randomBytes/getCipherInfo/Cipheriv validation
    expect(crypto.createHash('sha256') instanceof crypto.Hash).toBe(true);
    expect(crypto.createHmac('sha256', 'k') instanceof crypto.Hmac).toBe(true);
    expect(crypto.createCipheriv('aes-128-cbc', Buffer.alloc(16), Buffer.alloc(16)) instanceof crypto.Cipheriv).toBe(true);
    expect(crypto.createDecipheriv('aes-128-cbc', Buffer.alloc(16), Buffer.alloc(16)) instanceof crypto.Decipheriv).toBe(true);
    expect(() => crypto.hkdfSync('sha256', 'ikm', 'salt', Buffer.alloc(1025), 16)).toThrow();
    expect(() => crypto.hash('sha256', 123 as any)).toThrow();
    expect(() => crypto.randomBytes(-1)).toThrow();
    expect(crypto.randomBytes(2.9).length).toBe(2);
    expect(() => crypto.getCipherInfo('aes-128-cbc', { keyLength: '16' as any })).toThrow();
    const cipher = crypto.createCipheriv('aes-128-cbc', Buffer.alloc(16), Buffer.alloc(16));
    cipher.update('abc', 'utf8', 'hex');
    expect(() => cipher.final('base64')).toThrow(/Cannot change encoding/);

    // Wave F22: TextDecoder & URL.canParse & url.parse / domainToASCII
    expect(() => new TextDecoder('utf-8\u0000')).toThrow();
    expect(new TextDecoder('utf-8', null as any).encoding).toBe('utf-8');
    expect(() => (URL as any).canParse()).toThrow();
    expect(() => (url as any).domainToASCII()).toThrow();
    expect(() => (url as any).domainToUnicode()).toThrow();
    expect(() => url.parse('http://%E0%A4%A@example.com')).toThrow();
    expect(() => url.parse('http://[::1')).toThrow();

    // Wave F23: https.Agent & tls validation / checkServerIdentity / convertALPNProtocols
    expect((https.Agent as any)() instanceof https.Agent).toBe(true);
    expect(https.globalAgent.getName({ host: 'example.com', port: 443 })).toContain('example.com:443');
    expect(() => tls.createSecureContext({ ciphers: 123 as any })).toThrow();
    expect(() => tls.convertALPNProtocols(['x'.repeat(256)], {})).toThrow();
    expect(tls.checkServerIdentity('foo.example.com', { subject: { CN: '*.example.com.' } } as any)).toBeUndefined();
    expect(tls.checkServerIdentity('a\nb.example.com', { subject: { CN: '*.example.com' } } as any)).toBeInstanceOf(Error);

    // Wave F24: http2 constants & session/stream API surface
    expect(typeof http2.constants.NGHTTP2_NO_ERROR).toBe('number');
    expect(typeof http2.createServer).toBe('function');

    // Wave F25: stream destroy error swallowing, _final double cb, addAbortSignal
    let sawErr = false;
    const sw = new stream.Writable({
      write(_c, _e, cb) { cb(); },
      destroy(_err, cb) { cb(); },
    });
    sw.on('error', () => { sawErr = true; });
    sw.destroy(new Error('swallowed'));
    await new Promise((r) => setTimeout(r, 10));
    expect(sawErr).toBe(false);
    expect(() => stream.addAbortSignal({} as any, new stream.PassThrough())).toThrow();

    // Wave F26: fs synchronous path/NUL/fd/exists/octal mode validation
    expect(() => fs.openSync('bad\0path', 'r')).toThrow();
    expect(() => fs.accessSync('bad\0path')).toThrow();
    expect(() => fs.realpathSync('bad\0path')).toThrow();
    expect(() => fs.closeSync('not-an-fd' as any)).toThrow();
    expect(fs.existsSync('bad\0path')).toBe(false);
    expect(() => fs.exists('foo', null as any)).toThrow();
    expect(() => fs.chownSync('bad\0path', 0, 0)).toThrow();
    expect(() => fs.mkdtempSync('bad\0prefix')).toThrow();

    // Wave F27: http IncomingMessage headersDistinct null-proto, Agent.getName, net connect validation & AbortSignal
    const im = new http.IncomingMessage(null as any);
    expect(Object.getPrototypeOf(im.headersDistinct)).toBe(null);
    expect(Object.getPrototypeOf(im.trailersDistinct)).toBe(null);
    expect(new http.Agent().getName({ socketPath: '/tmp/a.sock' })).toBe('localhost:::/tmp/a.sock');
    expect(() => (net as any).connect()).toThrow();
    expect(() => (net as any).connect({})).toThrow();
    expect(() => new net.Socket({ signal: 123 as any })).toThrow();
    const acNet = new AbortController();
    acNet.abort('stop-net');
    const abortedSock = net.connect({ port: 12345, signal: acNet.signal });
    let abortedErr: any = null;
    abortedSock.on('error', (e) => { abortedErr = e; });
    await new Promise((r) => setTimeout(r, 15));
    expect(abortedErr?.code).toBe('ABORT_ERR');
    expect(abortedErr?.cause).toBe('stop-net');
  });

  test('Waves F29-F39: zlib, readline, timers, console, buffer, fs/url/events, dgram, util, assert, http', async () => {
    // Wave F29: zlib option/params/Brotli validation, zero windowBits, objectMode write, early error
    expect(() => zlib.createGzip({ windowBits: 0 })).toThrow(/must be >= 9 and <= 15/);
    expect(zlib.createGunzip({ windowBits: 0 }) instanceof zlib.Gunzip).toBe(true);
    expect(() => new zlib.Deflate().params('bad' as any, 0, () => {})).toThrow(/must be of type number/);
    expect(() => (zlib.BrotliCompress as any)({ params: { [zlib.constants.BROTLI_PARAM_MODE]: 'lol' } })).toThrow();
    expect(() => zlib.deflateSync(null as any)).toThrow(/The "buffer" argument/);
    const gzObj = new zlib.Gunzip({ objectMode: true } as any);
    expect(() => gzObj.write({} as any)).toThrow();

    // Wave F30: readline CSI, getStringWidth, getCursorPos, escapeCodeTimeout
    const rlInternals = (readline as any)[Symbol.for('__BUN_INTERNALS_DO_NOT_USE_OR_YOU_WILL_BE_FIRED__')];
    expect(rlInternals.CSI.kClearLine).toBe('\x1b[2K');
    expect(rlInternals.utils.getStringWidth('丁')).toBe(2);
    expect(() => new readline.Interface({ input: new stream.PassThrough(), escapeCodeTimeout: '50' as any })).toThrow();
    const rlPos = readline.createInterface({ input: new stream.PassThrough(), terminal: true, prompt: '' });
    rlPos.write('a\u0301丁');
    expect(rlPos.getCursorPos().cols).toBe(3);
    rlPos.close();

    // Wave F31: timers callback this-binding, numeric/string clearTimeout, clearImmediate guard
    let thisMatched = false;
    await new Promise<void>((resolve) => {
      const handle = setTimeout(function(this: any) {
        thisMatched = this === handle;
        resolve();
      }, 1);
      clearImmediate(handle as any); // must be noop
    });
    expect(thisMatched).toBe(true);
    const tNum = setTimeout(() => { throw new Error('should be cleared'); }, 50);
    clearTimeout(`${tNum}` as any);

    // Wave F32: console non-constructible methods, colorMode validation, revoked proxy inspect
    const { Console } = console;
    const cInst = new Console(process.stdout);
    expect(cInst.log.name).toBe('log');
    expect(() => new (cInst.log as any)()).toThrow(TypeError);
    expect(() => new Console({ stdout: process.stdout, colorMode: true, inspectOptions: { colors: false } })).toThrow();
    const rev = Proxy.revocable({}, {});
    rev.revoke();
    expect(typeof util.inspect(rev.proxy)).toBe('string');

    // Wave F33: Buffer byteLength/write/equals messages, *Write/*Slice, custom inspect extra props
    expect(() => Buffer.byteLength(32 as any, 'latin1')).toThrow(/The "string" argument/);
    expect(() => Buffer.alloc(9).write('foo', -1)).toThrow(/must be >= 0 and <= 9/);
    expect(() => Buffer.alloc(1).equals('abc' as any)).toThrow(/The "otherBuffer" argument/);
    const bExtra: any = Buffer.alloc(0);
    bExtra.prop = 123;
    expect(util.inspect(bExtra)).toBe('<Buffer prop: 123>');

    // Wave F34: fs.open flags/mode range, URLSearchParams iterator proto tag, URL invalid this
    expect(() => fs.openSync(__filename, 4_294_967_296)).toThrow();
    expect(() => fs.openSync(__filename, 0, 4_294_967_296)).toThrow();
    const spIter = new URL('http://example.org/?a=1').searchParams.entries();
    expect(Object.getPrototypeOf(spIter)[Symbol.toStringTag]).toBe('URLSearchParams Iterator');
    expect(() => Reflect.get(URL.prototype, 'href', {})).toThrow(/can only be used on instances of URL/);

    // Wave F35: dgram sendto, setBroadcast EBADF, setTTL, membership validation
    const udp = dgram.createSocket('udp4');
    expect(() => (udp as any).sendto()).toThrow(/The "offset" argument/);
    expect(() => udp.setBroadcast(true)).toThrow(/EBADF/);
    expect(() => udp.setTTL('foo' as any)).toThrow();
    expect(() => (udp as any).addMembership()).toThrow(/multicastAddress/);
    udp.close();

    // Wave F36: util.deprecate/inherits messages, promisify custom names, util/types
    expect(() => util.deprecate(() => {}, 'msg', 1 as any)).toThrow(/The "code" argument/);
    expect(() => util.inherits(function A() {}, null as any)).toThrow(/The "superCtor" argument/);
    expect(util.promisify(timers.setTimeout).name).toBe('setTimeout');
    expect(util.promisify(timers.setImmediate).name).toBe('setImmediate');
    expect(util.promisify(fs.exists).name).toBe('exists');
    expect(util.promisify(readline.Interface.prototype.question).name).toBe('question');

    // Wave F37: assert.fail generatedMessage & NodeAssertionError Symbol formatting
    let failErr: any = null;
    try { assertMod.fail(''); } catch (e) { failErr = e; }
    expect(failErr?.code).toBe('ERR_ASSERTION');
    expect(failErr?.generatedMessage).toBe(false);
    const aeSym = new assertMod.AssertionError({ actual: Symbol('s'), expected: Object.create(null), operator: 'strictEqual' });
    expect(aeSym.message).toContain('Symbol(s)');

    // Wave F38-F39: http ClientRequest validations, IncomingMessage.connection setter, writeEarlyHints
    const imConn = new http.IncomingMessage(undefined as any);
    expect(imConn.connection).toBeUndefined();
    (imConn as any).connection = 'conn-val';
    expect(imConn.socket).toBe('conn-val' as any);
    expect(() => http.get({ path: 'a\tb' })).toThrow(/unescaped characters/);
    expect(() => http.request({ method: 1 as any, path: '/' })).toThrow(/options\.method/);
    expect(() => http.request({ hostname: 123 as any })).toThrow(/options\.hostname/);
    expect(() => http.request({ host: '127.0.0.1', port: 80, agent: {} as any })).toThrow(/options\.agent/);
    const sr = new http.ServerResponse(new http.IncomingMessage(undefined as any));
    expect(() => sr.writeEarlyHints('bad' as any)).toThrow();
    expect(() => sr.writeEarlyHints({ link: 'invalid' })).toThrow();
  });

  test('Waves F41-F49: stream helpers/backpressure, crypto DH/ECDH/GCM, process.versions.openssl, http2, https/tls, fs, vm/process/net, cp/worker_threads', async () => {
    // Wave F41-F42: Readable drop/take coercion, Duplex.from single-side, validateHelperOpts concurrency
    expect(await stream.Readable.from([1, 2, 3]).take('2' as any).toArray()).toEqual([1, 2]);
    expect(await stream.Readable.from([1, 2, 3]).take('cat' as any).toArray()).toEqual([]);
    const acTake = new AbortController();
    acTake.abort();
    await expect(stream.Readable.from([1, 2]).take(0, { signal: acTake.signal }).toArray()).rejects.toMatchObject({ name: 'AbortError', code: 'ABORT_ERR' });
    const roDuplex = stream.Duplex.from({ readable: stream.Readable.from(['x']) });
    expect(roDuplex.readable).toBe(true);
    expect(roDuplex.writable).toBe(false);
    expect(() => stream.Readable.from([1]).forEach(() => {}, { concurrency: 'Foo' as any })).toThrow();

    // Wave F43: crypto DH/ECDH callable without new, DH/GCM validation, process.versions.openssl
    expect(typeof process.versions.openssl).toBe('string');
    expect((crypto.DiffieHellmanGroup as any)('modp5') instanceof crypto.DiffieHellmanGroup).toBe(true);
    expect((crypto.ECDH as any)('prime256v1') instanceof crypto.ECDH).toBe(true);
    expect(() => crypto.createDiffieHellman(13.37)).toThrow(/must be an integer/);
    expect(() => crypto.createDiffieHellman(-1)).toThrow(/modulus too small/);
    expect(() => crypto.createDiffieHellman('abcdef', -1)).toThrow(/bad generator/i);
    expect(() => crypto.getDiffieHellman('unknown-group')).toThrow(/^Unknown DH group$/);
    expect(() => (crypto as any).createECDH()).toThrow(/The "curve" argument must be of type string/);
    expect(() => crypto.createDecipheriv('aes-256-gcm', crypto.randomBytes(32), crypto.randomBytes(16), { authTagLength: 14 }).setAuthTag(crypto.randomBytes(12))).toThrow(/Invalid authentication tag length: 12/);

    // Wave F44: http2 settings validation & packed settings
    expect(() => http2.getPackedSettings({ maxFrameSize: 1 })).toThrow();
    expect(() => http2.getPackedSettings({ enablePush: 1 as any })).toThrow();
    expect(http2.getDefaultSettings().initialWindowSize).toBe(65535);

    // Wave F45: https.Server validation, tls clientCertEngine & checkServerIdentity validation
    expect(() => new (https.Server as any)('foo')).toThrow();
    expect(() => tls.createSecureContext({ clientCertEngine: 0 as any })).toThrow(/Received type number \(0\)/);
    expect(() => tls.connect({ checkServerIdentity: undefined as any })).toThrow();

    // Wave F46: fs invalid encoding ERR_INVALID_ARG_VALUE, mkdtempDisposableSync, chown validation
    let encErr: any = null;
    try { fs.readFileSync('/tmp/nonexistent-wave-f46', 'test' as any); } catch (e) { encErr = e; }
    expect(encErr?.code).toBe('ERR_INVALID_ARG_VALUE');
    expect(() => fs.chownSync('x', 'bad' as any, 1)).toThrow();
    const disp = (fs as any).mkdtempDisposableSync(path.join(os.tmpdir(), 'home-f50-'));
    expect(fs.existsSync(disp.path)).toBe(true);
    disp.remove();
    expect(fs.existsSync(disp.path)).toBe(false);
    disp.remove();

    // Wave F47: process.config frozen, process.binding('util'), vm.runInContext checks, net path/bytesWritten
    expect(() => { (process.config as any).variables = 42; }).toThrow(TypeError);
    const ub = (process as any).binding('util');
    expect(ub.isUint8Array).toBe(util.types.isUint8Array);
    expect(ub.isEventTarget).toBe(util.types.isEventTarget);
    expect(() => vm.runInContext('', null as any)).toThrow(/must be of type object/);
    expect(() => vm.runInContext('', {} as any)).toThrow(/must be an vm\.Context/);
    expect((net.Socket.prototype as any).bytesWritten).toBeUndefined();
    expect(() => net.createConnection({ path: {} as any })).toThrow();

    // Wave F48: worker_threads MessagePort/Channel/Worker workerData DataCloneError
    expect(() => (workerThreads.MessagePort as any)()).toThrow();
    expect(() => new (workerThreads.MessagePort as any)()).toThrow();
    expect(() => (workerThreads.MessageChannel as any)()).toThrow();
    expect(() => new workerThreads.Worker('./nonexistent.js', { workerData: { fn: () => {} } })).toThrow(/DataCloneError/);

    // Wave F49: stream eventNames ordering, Readable big-push, Writable HWM backpressure, consumers lock error
    const rEv = new stream.Readable();
    rEv.on('foo', () => {});
    rEv.on('data', () => {});
    rEv.on('error', () => {});
    expect(rEv.eventNames()).toEqual(['error', 'data', 'foo']);

    const wEv = new stream.Writable();
    wEv.on('foo', () => {});
    wEv.on('drain', () => {});
    wEv.on('prefinish', () => {});
    expect(wEv.eventNames()).toEqual(['prefinish', 'drain', 'foo']);

    const { writable: wTs, readable: rTs } = new TransformStream();
    const consumers = (stream as any).consumers;
    if (consumers) {
      const p1 = consumers.text(rTs);
      await expect(consumers.text(rTs)).rejects.toMatchObject({ code: 'ERR_INVALID_STATE' });
      const writer = wTs.getWriter();
      await writer.write('ok');
      await writer.close();
      expect(await p1).toBe('ok');
    }
  });

  test('Waves F51-F61: http/https/http2/features/ECDH, WHATWG TextDecoder/URL/EventTarget, stream2/stream3/NodeError, Buffer, readline, util/timers', async () => {
    // Wave F53: process.features exact keys & crypto ECDH validation
    expect(process.features.openssl_is_boringssl).toBe(false);
    expect(process.features.tls).toBe(true);
    expect(process.features.tls_sni).toBe(true);
    expect(process.features.tls_alpn).toBe(true);
    expect(() => crypto.createECDH('nonexistent-curve')).toThrow(/Invalid EC curve name/);

    // Wave F55: WHATWG TextDecoder streaming UTF-8/UTF-16LE/UTF-16BE + URL inspect/branding + EventTarget passive/signal
    const utf8Str = '\x00123ABCabc\x80\xFF\u0100\u1000\uFFFD\uD800\uDC00\uDBFF\uDFFF';
    const utf8Bytes = new TextEncoder().encode(utf8Str);
    const td = new TextDecoder('utf-8');
    let decoded = '';
    for (let i = 0; i < utf8Bytes.length; i += 2) {
      decoded += td.decode(utf8Bytes.subarray(i, i + 2), { stream: true });
    }
    decoded += td.decode();
    expect(decoded).toBe(utf8Str);
    expect(() => new TextDecoder('utf-16le', { fatal: true }).decode(new Uint8Array([0x00, 0xd8]))).toThrow(/ERR_ENCODING_INVALID_ENCODED_DATA/);
    expect(() => new TextDecoder('utf-8', { fatal: true }).decode(new Uint8Array([0xc0, 0x80]))).toThrow(/ERR_ENCODING_INVALID_ENCODED_DATA/);

    class MyURL extends URL {}
    const u = new URL('https://user:pass@host.name:8080/p/?a=1#h');
    expect(util.inspect({ a: u }, { depth: 0 })).toBe('{ a: URL {} }');
    expect(util.inspect(new MyURL(u.href)).startsWith('MyURL {')).toBe(true);
    expect(Object.prototype.toString.call(u)).toBe('[object URL]');
    expect(() => Reflect.apply(URL.prototype.toString, {}, [])).toThrow(/Can only call URL\.toString on instances of URL/);

    const et = new EventTarget();
    const acEt = new AbortController();
    let etCalls = 0;
    et.addEventListener('ping', () => { etCalls++; }, { signal: acEt.signal });
    et.dispatchEvent(new Event('ping'));
    acEt.abort();
    et.dispatchEvent(new Event('ping'));
    expect(etCalls).toBe(1);
    let passivePrevented: boolean | undefined;
    et.addEventListener('p', (e) => { e.preventDefault(); passivePrevented = e.defaultPrevented; }, { passive: true });
    et.dispatchEvent(new Event('p', { cancelable: true }));
    expect(passivePrevented).toBe(false);

    // Waves F56-F58: stream2/stream3, NodeError toString(), stream.destroy, Writable inheritance, concurrent filter/map, reduce abort, compose validation
    const pt = new stream.PassThrough();
    pt.write(Buffer.from('foog'));
    pt.write(Buffer.from('bark'));
    pt.write(Buffer.from('bazy'));
    pt.write(Buffer.from('kuel'));
    pt.end();
    expect(pt.read(5).toString()).toBe('foogb');
    expect(pt.read(5).toString()).toBe('arkba');
    expect(pt.read(5).toString()).toBe('zykue');
    expect(pt.read(5).toString()).toBe('l');

    function CustomW() {}
    Object.setPrototypeOf(CustomW, stream.Writable);
    Object.setPrototypeOf(CustomW.prototype, stream.Writable.prototype);
    expect(new (CustomW as any)() instanceof stream.Writable).toBe(true);

    expect(() => stream.Readable.from([]).take(-1)).toThrow(/ERR_OUT_OF_RANGE/);
    expect(() => (stream.Readable.from(['a']) as any).compose(stream.Readable.from(['b']))).toThrow(/ERR_INVALID_ARG_VALUE/);
    expect(await stream.Readable.from([1, 2, 3, 4]).filter(async (x) => x % 2 === 0, { concurrency: 2 }).toArray()).toEqual([2, 4]);
    expect(await stream.Readable.from([1, 2, 3]).map(async (x) => x * 10, { concurrency: 2, highWaterMark: 0 } as any).toArray()).toEqual([10, 20, 30]);
    const rRed = stream.Readable.from([1, 2, 3]);
    await expect(rRed.reduce(async (a, b) => a + b, 0, { signal: AbortSignal.abort() })).rejects.toMatchObject({ name: 'AbortError' });
    expect(rRed.destroyed).toBe(true);
    const rDest = new stream.Readable({ read() {} });
    rDest.on('error', () => {});
    (stream as any).destroy(rDest);
    expect(rDest.destroyed).toBe(true);

    // Wave F59: Buffer ucs2 search, fill/copy/from error codes, non-constructible indexOf/lastIndexOf
    expect(Buffer.from('ff').indexOf(Buffer.from('f'), 1, 'ucs2')).toBe(-1);
    expect(Buffer.from('ff').includes(Buffer.from('f'), 1, 'ucs2')).toBe(false);
    expect(() => Buffer.alloc(4).fill('yKJh', 'hex')).toThrow(/ERR_INVALID_ARG_VALUE/);
    expect(() => Buffer.prototype.copy.call(0 as any, Buffer.alloc(1))).toThrow(/ERR_INVALID_THIS/);
    expect(() => Buffer.from(new ArrayBuffer(5), 6)).toThrow(/ERR_BUFFER_OUT_OF_BOUNDS/);
    expect(() => new (Buffer.prototype.lastIndexOf as any)(1, 'str')).toThrow(TypeError);
    expect(Buffer.alloc(5, [] as any).toString()).toBe('\x00\x00\x00\x00\x00');

    // Wave F60: readline cursorTo, emitKeypressEvents, watermarkData
    expect(() => readline.cursorTo(new stream.PassThrough(), 'a' as any, 1)).toThrow(/ERR_INVALID_CURSOR_POS/);
    expect(readline.cursorTo(new stream.PassThrough(), 'a' as any)).toBe(true);
    const kpStream = new stream.PassThrough();
    const kpSeq: string[] = [];
    readline.emitKeypressEvents(kpStream);
    kpStream.on('keypress', (s: string) => kpSeq.push(s));
    kpStream.write('ok');
    expect(kpSeq).toEqual(['o', 'k']);
    const rliIter = readline.createInterface({ input: new stream.PassThrough() });
    const wm = (rliIter[Symbol.asyncIterator]() as any)[Symbol.for('nodejs.watermarkData')];
    expect(typeof wm?.high).toBe('number');
    rliIter.close();

    // Wave F61: util.inherits, util.callbackify asyncFn prototype, util.inspect prototype getters, timers promisify.custom
    function BaseA(this: any) { this.a = 1; }
    BaseA.prototype.getA = function() { return this.a; };
    function SubB(this: any) { BaseA.call(this); }
    util.inherits(SubB, BaseA);
    expect((SubB as any).super_).toBe(BaseA);
    expect(new (SubB as any)().getA()).toBe(1);
    async function asyncSample(x: number) { return x + 1; }
    const cbSample = util.callbackify(asyncSample);
    expect(Object.getPrototypeOf(cbSample)).toBe(Function.prototype);
    class WithGetter { _y = 123; get y() { return this._y; } }
    expect(util.inspect(new WithGetter(), { getters: true, showHidden: true })).toBe('WithGetter { _y: 123, [y]: [Getter: 123] }');
    expect(util.promisify(timers.setTimeout)).toBe((timers as any).promises.setTimeout);
    expect(util.promisify(timers.setImmediate)).toBe((timers as any).promises.setImmediate);
  });

  test('Waves F63-F76: zlib Zstd/Brotli, fs.cp/fs validation, http Agent/OutgoingMessage/signal, http2 altsvc/respondWithFile/trailers, diagnostics_channel, worker_threads, timers, util, assert', async () => {
    const http = require('node:http');
    const http2 = require('node:http2');
    const httpCommon = require('_http_common');
    const wt = require('node:worker_threads');
    const assertMod = require('node:assert');
    const dc = require('node:diagnostics_channel');

    // Waves F63-F64: zlib Zstd framing + Brotli info + NaN level/strategy + _processChunk
    const zPayload = Buffer.from('hello wave f63-f64 zstd payload '.repeat(12));
    const zComp = (zlib as any).zstdCompressSync(zPayload);
    expect((zlib as any).zstdDecompressSync(zComp).equals(zPayload)).toBe(true);
    const brInfo = (zlib as any).brotliCompressSync(zPayload, { info: true });
    expect(brInfo.engine instanceof (zlib as any).BrotliCompress).toBe(true);
    const defNan = zlib.createDeflate({ level: NaN, strategy: NaN });
    expect((defNan as any)._level).toBe(-1);
    expect((defNan as any)._strategy).toBe(0);
    expect(() => (zlib as any).zstdCompressSync(zPayload, { params: { 999999: 1 } })).toThrow(/ERR_ZSTD_INVALID_PARAM/);

    // Waves F65-F66: fs.cp validation + fs fchmod/fchown/open/read/truncate/symlink/stat-bigint
    expect(() => fs.cpSync('/tmp/a', '/tmp/b', { dereference: true, verbatimSymlinks: true })).toThrow(/ERR_INCOMPATIBLE_OPTION_PAIR/);
    expect(() => fs.cpSync('/tmp/a', '/tmp/b', { mode: 99 })).toThrow(/ERR_OUT_OF_RANGE/);
    expect(() => fs.fchmodSync(1, '123x' as any)).toThrow(/ERR_INVALID_ARG_VALUE/);
    expect(() => fs.fchmodSync(NaN, 0o666)).toThrow(/It must be an integer/);
    expect(() => fs.fchownSync(Infinity, 0, 0)).toThrow(/It must be an integer/);
    expect(() => fs.openSync(__filename, 'r', 'boom' as any)).toThrow(/ERR_INVALID_ARG_VALUE/);
    expect(() => fs.symlinkSync('', '', 'invalidType' as any)).toThrow(/ERR_INVALID_ARG_VALUE/);
    expect(() => fs.truncateSync('/nonexistent', 1.5)).toThrow(/It must be an integer/);
    const bigSt = fs.statSync(__filename, { bigint: true });
    expect(typeof bigSt.mode).toBe('bigint');
    expect(bigSt.isFile()).toBe(true);
    expect(bigSt.isDirectory()).toBe(false);

    // Waves F67-F69: http OutgoingMessage, _http_common, METHODS QUERY, setMaxIdleHTTPParsers, IncomingMessage.signal, writeInformation
    expect(http.METHODS.includes('QUERY')).toBe(true);
    expect(httpCommon._checkIsHttpToken('content-type')).toBe(true);
    expect(httpCommon._checkIsHttpToken('bad header')).toBe(false);
    expect(httpCommon._checkInvalidHeaderChar('ok')).toBe(false);
    expect(httpCommon._checkInvalidHeaderChar('bad\r\n')).toBe(true);
    expect(() => http.setMaxIdleHTTPParsers(0)).toThrow(/ERR_OUT_OF_RANGE/);
    const outMsg = new http.OutgoingMessage();
    (outMsg as any)._implicitHeader = () => {};
    expect(outMsg.writableObjectMode).toBe(false);
    expect(outMsg.write('abc')).toBe(true);
    expect(outMsg.writableLength).toBe(3);
    outMsg.destroy();
    expect(outMsg.destroyed).toBe(true);
    const inMsg = new http.IncomingMessage(null as any);
    inMsg.destroy();
    expect(inMsg.signal.aborted).toBe(true);

    // Waves F70-F74: http2 promisify connect, altsvc/setLocalWindowSize, sentHeaders, respondWithFile, trailers, diagnostics_channel
    const h2DcCh = dc.channel('http2.client.stream.bodyChunkSent');
    expect(typeof h2DcCh.subscribe).toBe('function');
    const h2Server = http2.createServer();
    h2Server.on('stream', (s: any) => {
      s.session.altsvc('h2=":8000"', s.id);
      s.respond({ ':status': 200, 'x-wave': 'f74' }, { waitForTrailers: true });
      s.on('wantTrailers', () => s.sendTrailers({ 'x-trailer': 'ok' }));
      s.end('hello-h2');
    });
    await new Promise<void>((resolve) => h2Server.listen(0, resolve));
    const h2Port = (h2Server.address() as any).port;
    const h2Client = await util.promisify(http2.connect)(`http://localhost:${h2Port}`);
    h2Client.setLocalWindowSize(20);
    expect(h2Client.state.effectiveLocalWindowSize).toBe(20);
    const h2Req = h2Client.request({ ':path': '/test' });
    expect(h2Req.sentHeaders[':method']).toBe('GET');
    expect(h2Req.sentHeaders[':path']).toBe('/test');
    let h2Trailer = '';
    h2Req.on('trailers', (t: any) => { h2Trailer = t['x-trailer']; });
    let h2Body = '';
    h2Req.setEncoding('utf8');
    h2Req.on('data', (c: string) => { h2Body += c; });
    await new Promise<void>((resolve) => h2Req.on('end', resolve));
    expect(h2Body).toBe('hello-h2');
    expect(h2Trailer).toBe('ok');
    h2Client.close();
    await new Promise<void>((resolve) => h2Server.close(() => resolve()));

    // Waves F75-F76: worker_threads receiveMessageOnPort/duplicate transfer, timers.close, util.parseEnv, util.callbackify, assert.rejects
    expect(() => wt.receiveMessageOnPort({} as any)).toThrow(/must be a MessagePort instance/);
    const mc = new wt.MessageChannel();
    const dupBuf = new Uint8Array(4);
    expect(() => mc.port1.postMessage(dupBuf, [dupBuf.buffer, dupBuf.buffer])).toThrow(/duplicate ArrayBuffer/);
    mc.port1.close();
    expect(() => new wt.Worker(123 as any)).toThrow(/ERR_INVALID_ARG_TYPE/);
    const tInt = setInterval(() => {}, 1000);
    expect(typeof (tInt as any).close).toBe('function');
    (tInt as any).close();
    expect(Object.getPrototypeOf((util as any).parseEnv('A=1'))).toBe(null);
    expect(() => util.callbackify('not-a-fn' as any)).toThrow(/Received type string \('not-a-fn'\)/);
    await expect(assertMod.rejects({ then: (r: any) => r() } as any, {})).rejects.toMatchObject({ code: 'ERR_INVALID_ARG_TYPE' });
  });

  test('Waves F78-F83: https/tls sessions & X509, dns lookup/reverse, vm Module/SourceTextModule/SyntheticModule, cluster setupPrimary', async () => {
    const https = require('node:https');
    const tls = require('node:tls');
    const http = require('node:http');
    const dns = require('node:dns');
    const vm = require('node:vm');
    const cluster = require('node:cluster');

    // Wave F78: setImmediate works, IncomingMessage readableLength/HWM, https.Agent session cache & boolean key/cert
    const immRan = await new Promise<boolean>((resolve) => {
      setImmediate(() => resolve(true));
    });
    expect(immRan).toBe(true);
    const im = new http.IncomingMessage(null as any);
    expect(im.readableLength).toBe(0);
    expect(im.readableHighWaterMark).toBeGreaterThan(0);
    const hAgent = new https.Agent({ maxCachedSessions: 1 });
    hAgent._cacheSession('k1', Buffer.from('s1'));
    expect(hAgent._getSession('k1').toString()).toBe('s1');
    hAgent._cacheSession('k2', Buffer.from('s2'));
    expect(hAgent._getSession('k1')).toBeNull();
    expect(hAgent._getSession('k2').toString()).toBe('s2');
    expect(() => https.createServer({ key: false, cert: false })).not.toThrow();
    expect(() => https.createServer({ key: true as any, cert: false })).toThrow(/ERR_INVALID_ARG_TYPE/);

    // Waves F79-F80: tls.Server without new, SecureContext null/secureProtocol/keyEngine, checkServerIdentity, TLSSocket methods
    const tlsSrv = tls.Server({ key: false, cert: false });
    expect(tlsSrv.getTicketKeys().length).toBe(48);
    expect(() => tls.createSecureContext({ ciphers: null, passphrase: null, sessionTimeout: null })).not.toThrow();
    expect(() => tls.createSecureContext({ secureProtocol: 'SSLv2_method' })).toThrow(/SSLv2 methods disabled/);
    expect(() => tls.createSecureContext({ secureProtocol: 'SSLv3_method' })).toThrow(/SSLv3 methods disabled/);
    expect(() => tls.createSecureContext({ secureProtocol: 'blargh' })).toThrow(/Unknown method: blargh/);
    expect(() => tls.createSecureContext({ privateKeyEngine: 0 as any })).toThrow(/Received type number \(0\)/);
    expect(tls.checkServerIdentity('xn--bcher-kva.example.com', { subject: { CN: '*.example.com' } })).toBeUndefined();
    const uriOnlyErr = tls.checkServerIdentity('a.example.com', { subject: {}, subjectaltname: 'URI:http://a.example.com/' });
    expect(uriOnlyErr.reason).toBe('Cert does not contain a DNS name');
    const sc = tls.createSecureContext();
    expect(typeof sc.context.addCACert).toBe('function');
    const srvSock = new tls.TLSSocket(null, { isServer: true });
    expect(() => srvSock.setServername('localhost')).toThrow(/ERR_TLS_SNI_FROM_SERVER/);
    expect(() => srvSock.exportKeyingMaterial(16, 'label')).toThrow(/ERR_TLS_INVALID_STATE/);

    // Wave F81: dns.lookup validates hostname before callback
    expect(() => dns.lookup(1 as any, {})).toThrow(/The "hostname" argument must be of type string/);

    // Wave F82: vm.measureMemory sync validation, Module/SyntheticModule/SourceTextModule
    expect(() => vm.measureMemory(null as any)).toThrow(/ERR_INVALID_ARG_TYPE/);
    expect(() => vm.measureMemory({ mode: 'bad' as any })).toThrow(/ERR_INVALID_ARG_VALUE/);
    expect(() => new vm.Module()).toThrow(/Module is not a constructor/);
    const synth = new vm.SyntheticModule(['x'], () => {
      synth.setExport('x', 10);
    });
    const stMod = new vm.SourceTextModule('import { x } from "s"; export const getX = () => x;');
    expect(stMod.hasTopLevelAwait()).toBe(false);
    stMod.linkRequests([synth]);
    stMod.instantiate();
    expect(stMod.hasAsyncGraph()).toBe(false);
    await stMod.evaluate();
    expect(stMod.namespace.getX()).toBe(10);
    synth.setExport('x', 42);
    expect(stMod.namespace.getX()).toBe(42);
    expect(() => stMod.createCachedData()).toThrow(/ERR_VM_MODULE_CANNOT_CREATE_CACHED_DATA/);

    // Wave F83: cluster.setupPrimary cumulative settings & disconnect with 0 workers
    const origArgs = ['--a'];
    cluster.setupPrimary({ args: origArgs });
    origArgs.push('--mutated');
    expect(cluster.settings.args).toEqual(['--a']);
    await new Promise<void>((resolve) => cluster.disconnect(() => resolve()));
  });

  test('Waves F85-F88: stream/iter, zlib/iter, stream compose/toWeb/finished/promises/awaitDrainWriters, timers Reflect.apply/_repeat', async () => {
    const streamPromises = require('node:stream/promises');

    // Waves F85-F86: node:stream/iter & node:zlib/iter (gated behind --experimental-stream-iter)
    if (process.execArgv.includes('--experimental-stream-iter')) {
      const streamIter = require('node:stream/iter');
      const zlibIter = require('node:zlib/iter');
      expect(Object.isFrozen(streamIter.Stream)).toBe(true);
      expect(await streamIter.text(streamIter.from(['hello ', 'world']))).toBe('hello world');
      expect(streamIter.textSync(streamIter.fromSync(['sync ', 'iter']))).toBe('sync iter');
      const { writer, broadcast } = streamIter.broadcast({ highWaterMark: 4 });
      const c1 = broadcast.push();
      await writer.write('alpha');
      await writer.write('beta');
      await writer.end();
      expect(await streamIter.text(c1)).toBe('alphabeta');
      const mergedText = await streamIter.text(streamIter.merge(streamIter.from(['A']), streamIter.from(['B'])));
      expect(mergedText.includes('A') && mergedText.includes('B')).toBe(true);
      const compressed = await streamIter.bytes(streamIter.pull(streamIter.from(['compress-me '.repeat(10)]), zlibIter.compressGzip()));
      const decompressed = await streamIter.text(streamIter.pull(streamIter.from([compressed]), zlibIter.decompressGzip()));
      expect(decompressed).toBe('compress-me '.repeat(10));
    } else {
      expect(() => require('node:stream/iter')).toThrow(/No such built-in module/);
      const out = childProcess.execFileSync(
        process.execPath,
        [
          '--experimental-stream-iter',
          '-e',
          `
            (async () => {
              const streamIter = require('node:stream/iter');
              const zlibIter = require('node:zlib/iter');
              if (!Object.isFrozen(streamIter.Stream)) throw new Error('Stream not frozen');
              if (await streamIter.text(streamIter.from(['hello ', 'world'])) !== 'hello world') throw new Error('text mismatch');
              if (streamIter.textSync(streamIter.fromSync(['sync ', 'iter'])) !== 'sync iter') throw new Error('textSync mismatch');
              const { writer, broadcast } = streamIter.broadcast({ highWaterMark: 4 });
              const c1 = broadcast.push();
              await writer.write('alpha');
              await writer.write('beta');
              await writer.end();
              if (await streamIter.text(c1) !== 'alphabeta') throw new Error('broadcast mismatch');
              const mergedText = await streamIter.text(streamIter.merge(streamIter.from(['A']), streamIter.from(['B'])));
              if (!(mergedText.includes('A') && mergedText.includes('B'))) throw new Error('merge mismatch');
              const compressed = await streamIter.bytes(streamIter.pull(streamIter.from(['compress-me '.repeat(10)]), zlibIter.compressGzip()));
              const decompressed = await streamIter.text(streamIter.pull(streamIter.from([compressed]), zlibIter.decompressGzip()));
              if (decompressed !== 'compress-me '.repeat(10)) throw new Error('zlib/iter mismatch');
              console.log('STREAM_ITER_OK');
            })().catch((e) => { console.error(e); process.exit(1); });
          `,
        ],
        { encoding: 'utf8' },
      );
      expect(out.trim()).toBe('STREAM_ITER_OK');
    }

    // Wave F87: stream Duplex.toWeb, Duplex.from, compose, finished/promises, awaitDrainWriters
    const dWeb = stream.Duplex.toWeb(new stream.PassThrough(), { readableType: 'bytes' } as any);
    expect(typeof dWeb.readable.getReader).toBe('function');
    expect(typeof dWeb.writable.getWriter).toBe('function');
    expect(() => stream.Duplex.from(() => {})).toThrow(/ERR_INVALID_RETURN_VALUE/);
    const composedRO = (stream as any).compose(stream.Readable.from(['hi']), new stream.PassThrough());
    expect(composedRO.readable).toBe(true);
    expect(composedRO.writable).toBe(false);
    expect(util.promisify(stream.pipeline)).toBe(streamPromises.pipeline);
    expect(util.promisify(stream.finished)).toBe(streamPromises.finished);
    const srcPipe = new stream.Readable({ read() {} });
    const dstPipe = new stream.Writable({ highWaterMark: 2, write(_c, _e, _cb) {} });
    srcPipe.pipe(dstPipe);
    srcPipe.push('abcd');
    await new Promise<void>((r) => setImmediate(r));
    expect((srcPipe as any)._readableState.awaitDrainWriters).toBe(dstPipe);

    // Wave F88: timers Reflect.apply resilience & _repeat rescheduling
    let timerHits = 0;
    await new Promise<void>((resolve) => {
      const cb: any = function(this: any) {
        timerHits++;
        if (timerHits === 1) {
          this._repeat = 1;
        } else {
          clearInterval(this);
          resolve();
        }
      };
      cb.call = () => { throw new Error('must not invoke fn.call'); };
      cb.apply = () => { throw new Error('must not invoke fn.apply'); };
      setTimeout(cb, 1);
    });
    expect(timerHits).toBe(2);
  });

  test('Waves F89-F114: process, crypto, fs, http/https, net/dgram, util, assert, url, buffer, vm, sqlite, wasi, console, dns', async () => {
    const bufferMod = require('node:buffer');
    const sqliteMod = require('node:sqlite');
    const stringDecoderMod = require('node:string_decoder');

    // Wave F89: process.umask / hrtime / kill validation
    expect(() => process.umask('not-octal' as any)).toThrow();
    expect(() => process.hrtime('bad' as any)).toThrow();
    expect(() => process.kill('bad' as any)).toThrow();

    // Wave F91 & F106: crypto generateKeyPair promisify.custom & KeyObject / X509 validation
    expect(typeof (crypto.generateKeyPair as any)[util.promisify.custom]).toBe('function');
    const secKey = crypto.createSecretKey(Buffer.from('secret-key-bytes'));
    expect(() => secKey.equals({} as any)).toThrow();
    expect((secKey as any)[Symbol.toStringTag]).toBe('KeyObject');

    // Wave F97: util.diff, util.getSystemErrorMap, util.parseArgs, assert.partialDeepStrictEqual
    expect(Array.isArray((util as any).diff(['a', 'b'], ['a', 'c']))).toBe(true);
    expect(util.getSystemErrorMap().size).toBeGreaterThan(20);
    expect(() => util.parseArgs({ args: ['--a'], options: { a: { type: 'boolean', short: '-' } } })).toThrow();
    const symKey = Symbol('k');
    expect(() => (assertMod as any).partialDeepStrictEqual({ [symKey]: 1 }, { [symKey]: 2 })).toThrow();

    // Wave F101: URL.parse, url.resolve, StringDecoder without new
    expect((URL as any).parse('https://example.com/a')?.hostname).toBe('example.com');
    expect((URL as any).parse(':::bad')).toBe(null);
    expect((stringDecoderMod.StringDecoder as any)('utf8').write(Buffer.from('ok'))).toBe('ok');

    // Wave F102 & F111: buffer.transcode, Buffer.copyBytesFrom, console.table
    expect(bufferMod.transcode(Buffer.from('hello', 'utf8'), 'utf8', 'ascii').toString('ascii')).toBe('hello');
    const u16 = new Uint16Array([0x0102, 0x0304]);
    expect(Buffer.copyBytesFrom(u16, 1, 1).length).toBe(2);
    const outChunks: string[] = [];
    const tableOut = new stream.Writable({
      write(chunk, _enc, cb) {
        outChunks.push(String(chunk));
        cb();
      },
    });
    const tblConsole = new console.Console(tableOut);
    tblConsole.table([{ a: 1, b: 'x' }]);
    expect(outChunks.join('')).toContain('│');

    // Wave F103 & F108: stream.isReadable/isWritable non-stream null, Transform custom final
    expect((stream as any).isReadable({})).toBe(null);
    expect((stream as any).isWritable({})).toBe(null);
    const order: string[] = [];
    await new Promise<void>((resolve) => {
      const tr = new stream.Transform({
        transform(c, _e, cb) { cb(null, c); },
        final(cb) { order.push('final'); cb(); },
        flush(cb) { order.push('flush'); cb(); },
      });
      tr.resume();
      tr.on('end', () => resolve());
      tr.end('x');
    });
    expect(order).toEqual(['final', 'flush']);

    // Wave F105: tls.getCiphers & TLSSocket methods
    expect(tls.getCiphers().length).toBeGreaterThan(10);

    // Wave F110: dns.lookup promisify.custom
    expect(typeof (dns.lookup as any)[util.promisify.custom]).toBe('function');

    // Wave F112: vm.constants null-proto, Script sourceMapURL, int32 offset & brand checks
    expect(Object.getPrototypeOf(vm.constants)).toBe(null);
    const smScript = new vm.Script('1 + 1\n//# sourceMappingURL=demo.js.map');
    expect(smScript.sourceMapURL).toBe('demo.js.map');
    expect(() => new vm.Script('1', { lineOffset: 1.5 })).toThrow();
    expect(() => new vm.Script('1', { importModuleDynamically: 42 as any })).toThrow();
    expect(() => vm.Script.prototype.runInThisContext.call({})).toThrow();

    // Wave F113: node:sqlite validation & node:wasi options/exports validation
    expect(() => new sqliteMod.DatabaseSync(':memory:', { timeout: -1 })).toThrow();
    expect(() => new wasiMod.WASI({ version: 'preview1', args: 'bad' as any })).toThrow();
    const w = new wasiMod.WASI({ version: 'preview1' });
    expect(typeof w.wasiImport.path_open).toBe('function');
    expect(typeof w.wasiImport.fd_tell).toBe('function');

    // Wave F114: http STATUS_CODES & https.Server instanceof
    expect(http.STATUS_CODES[207]).toBe('Multi-Status');
    expect(http.STATUS_CODES[511]).toBe('Network Authentication Required');
    const hs = https.createServer();
    expect(hs instanceof https.Server).toBe(true);
    expect(hs instanceof http.Server).toBe(true);
  });

  test('Waves F116-F123: stream helpers, cluster, fs, module, path.matchesGlob, util.aborted, perf_hooks, crypto, process, buffer, net', async () => {
    const bufferMod = require('node:buffer');
    const pathMod = require('node:path');
    const perfHooks = require('node:perf_hooks');

    // Wave F116: stream Readable helpers concurrency/Infinity/flatMap non-iterable
    expect(() => stream.Readable.from([1]).map(x => x, { concurrency: Infinity })).toThrow();
    await expect(stream.Readable.from([1]).flatMap(() => 42 as any).toArray()).rejects.toThrow(TypeError);
    expect(await stream.Readable.from([1, 2, 3]).some(async x => x === 2, { concurrency: 2 })).toBe(true);
    expect(await stream.Readable.from([1, 2, 3]).find(async x => x > 1, { concurrency: 2 })).toBe(2);
    expect(await stream.Readable.from([2, 4, 6]).every(async x => x % 2 === 0, { concurrency: 2 })).toBe(true);

    // Wave F117: cluster.setupPrimary schedulingPolicy validation & Worker.state
    expect(() => cluster.setupPrimary({ schedulingPolicy: 999 as any })).toThrow();
    const fakeW = new (cluster as any).Worker({ id: 99 });
    expect(fakeW.state).toBe('none');

    // Wave F118: fs.promises.mkdtempDisposable & fs.StatWatcher
    expect(typeof (fs.promises as any).mkdtempDisposable).toBe('function');
    expect(typeof (fs as any).StatWatcher).toBe('function');

    // Wave F119: module enableCompileCache, findPackageJSON, setSourceMapsSupport validation
    expect(() => (moduleApi as any).enableCompileCache(123)).toThrow();
    expect(() => (moduleApi as any).findPackageJSON('./x')).toThrow();
    expect(() => (moduleApi as any).setSourceMapsSupport(true, { nodeModules: 'yes' })).toThrow();

    // Wave F120: path.matchesGlob, async util.aborted rejection, perf_hooks validation
    expect(pathMod.matchesGlob('/foo/bar.js', '/foo/*.js')).toBe(true);
    expect(pathMod.posix.matchesGlob('a/b/c.ts', '**/*.ts')).toBe(true);
    expect(pathMod.posix.matchesGlob('a/b', 'a/{b,c}')).toBe(true);
    expect(() => pathMod.matchesGlob(123 as any, '*')).toThrow();
    const abortedRes = (util as any).aborted(null, {});
    expect(abortedRes instanceof Promise).toBe(true);
    await expect(abortedRes).rejects.toThrow();
    expect(() => perfHooks.createHistogram({ lowest: '1' as any })).toThrow();

    // Wave F121: crypto pbkdf2/scrypt/checkPrime/generatePrime validation
    expect(() => (crypto as any).pbkdf2Sync('p', 's', 1, 16)).toThrow();
    expect(() => crypto.pbkdf2Sync('p', 's', 0, 16, 'sha256')).toThrow();
    expect(() => crypto.scryptSync('p', 's', '16' as any)).toThrow();
    expect(() => crypto.scryptSync('p', 's', 16, { N: 16, cost: 16 })).toThrow();
    expect(() => crypto.checkPrimeSync(-1n)).toThrow();
    expect(() => crypto.checkPrimeSync(7n, { checks: '1' as any })).toThrow();
    expect(() => crypto.generatePrimeSync(16, { safe: 1 as any })).toThrow();

    // Wave F122: buffer.isUtf8/isAscii, allowedNodeEnvironmentFlags, process.getBuiltinModule/nextTick
    expect(bufferMod.isUtf8(Buffer.from('hello 🌍', 'utf8'))).toBe(true);
    expect(bufferMod.isUtf8(Buffer.from([0xff, 0xfe]))).toBe(false);
    expect(bufferMod.isAscii(Buffer.from('hello'))).toBe(true);
    expect(bufferMod.isAscii(Buffer.from([0x80]))).toBe(false);
    expect(() => bufferMod.isUtf8('str' as any)).toThrow();
    expect(process.allowedNodeEnvironmentFlags.has('--max_old_space_size=512')).toBe(true);
    expect(process.allowedNodeEnvironmentFlags.has('no-warnings')).toBe(true);
    expect(() => (process as any).getBuiltinModule(123)).toThrow();
    expect(() => process.nextTick(null as any)).toThrow();

    // Wave F123: net.Socket cork/uncork/pipe/asyncIterator
    const sock = new net.Socket();
    expect(typeof sock.cork).toBe('function');
    expect(typeof sock.uncork).toBe('function');
    expect(typeof sock.pipe).toBe('function');
    expect(typeof sock[Symbol.asyncIterator]).toBe('function');
    sock.cork();
    expect(sock.writableCorked).toBe(1);
    sock.uncork();
    expect(sock.writableCorked).toBe(0);
    sock.destroy();
  });

  test('Waves F125-F131: crypto Writable Sign/Verify, worker_threads, child_process, url windows, querystring, util.types, assert, zlib', async () => {
    // Wave F125: crypto.createSign / createVerify Writable streams & validation
    const signer = crypto.createSign('sha256');
    const verifier = crypto.createVerify('sha256');
    expect(signer instanceof stream.Writable).toBe(true);
    expect(verifier instanceof stream.Writable).toBe(true);
    expect(() => crypto.createSign(123 as any)).toThrow();
    expect(() => crypto.createVerify(null as any)).toThrow();

    // Wave F126: worker_threads isInternalThread, markAsUncloneable, moveMessagePortToContext, postMessageToThread
    expect((workerThreads as any).isInternalThread).toBe(false);
    expect(typeof (workerThreads as any).markAsUncloneable).toBe('function');
    expect(typeof (workerThreads as any).postMessageToThread).toBe('function');
    expect(() => workerThreads.moveMessagePortToContext({} as any, vm.createContext({}))).toThrow();
    const mc126 = new workerThreads.MessageChannel();
    expect(() => workerThreads.moveMessagePortToContext(mc126.port1, {})).toThrow();
    const uncloneObj = { secret: 1 };
    (workerThreads as any).markAsUncloneable(uncloneObj);
    expect(() => mc126.port1.postMessage(uncloneObj)).toThrow();
    mc126.port1.close();
    mc126.port2.close();
    await expect((workerThreads as any).postMessageToThread(workerThreads.threadId, 'hi')).rejects.toThrow();

    // Wave F127: child_process execFile maxBuffer/timeout validation
    expect(() => childProcess.execFile('echo', ['hi'], { maxBuffer: -1 }, () => {})).toThrow();
    expect(() => childProcess.execFile('echo', ['hi'], { timeout: -5 }, () => {})).toThrow();

    // Wave F128: url fileURLToPath / pathToFileURL / fileURLToPathBuffer { windows } & querystring
    expect((url.fileURLToPath as any)('file:///C:/foo/bar.txt', { windows: true })).toBe('C:\\foo\\bar.txt');
    expect((url.fileURLToPath as any)('file://host/share/a.txt', { windows: true })).toBe('\\\\host\\share\\a.txt');
    expect((url.pathToFileURL as any)('C:\\foo\\bar.txt', { windows: true }).href).toBe('file:///C:/foo/bar.txt');
    expect(Buffer.isBuffer((url as any).fileURLToPathBuffer('file:///C:/a', { windows: true }))).toBe(true);
    expect(() => qs.escape('\uD800a')).toThrow();
    expect(qs.stringify({ a: 1, b: 2 }, '', '')).toBe('a=1&b=2');

    // Wave F129: util.types internal-slot brand checks & isKeyObject no false positives
    expect(util.types.isKeyObject({ type: 'public' } as any)).toBe(false);
    expect(util.types.isKeyObject({ type: 'secret' } as any)).toBe(false);
    expect(util.types.isArrayBuffer({ [Symbol.toStringTag]: 'ArrayBuffer' } as any)).toBe(false);
    expect(util.types.isUint8Array({ [Symbol.toStringTag]: 'Uint8Array' } as any)).toBe(false);
    expect(util.types.isRegExp({ [Symbol.toStringTag]: 'RegExp' } as any)).toBe(false);
    expect(util.types.isModuleNamespaceObject({ [Symbol.toStringTag]: 'Module' } as any)).toBe(false);

    // Wave F130: assert cross-realm RegExp & throws validator message
    const crossRe = vm.runInNewContext('/hello/');
    assertMod.match('say hello', crossRe);
    assertMod.doesNotMatch('say bye', crossRe);
    expect(() => assertMod.throws(() => { throw new Error('boom'); }, () => false)).toThrow(/expected to return "true"/);

    // Wave F131: zlib async sync-validation of options
    expect(() => zlib.gzip('hi', { level: 99 }, () => {})).toThrow();
    expect(() => zlib.brotliCompress('hi', { params: { 0: 'bad' as any } }, () => {})).toThrow();

    // Wave F133: HttpServer headersTimeout/requestTimeout clamping & validation
    const srv133 = http.createServer({ requestTimeout: 1000 });
    expect(srv133.headersTimeout).toBe(1000);
    expect(() => http.createServer({ requestTimeout: 1000, headersTimeout: 2000 })).toThrow();

    // Wave F134: FSWatcher[Symbol.dispose], fs.watch validation, Readable.from default highWaterMark
    expect(typeof (fs as any).FSWatcher.prototype[Symbol.dispose]).toBe('function');
    expect(() => fs.watch(__filename, { persistent: 'yes' as any })).toThrow();
    expect(stream.Readable.from(['a'], { objectMode: false }).readableHighWaterMark).toBe((stream as any).getDefaultHighWaterMark(false));
    expect(stream.Readable.from([1, 2]).readableHighWaterMark).toBe(16);

    // Wave F135: node:repl REPLServer & node:trace_events validation/tracking
    const replMod = require('node:repl');
    const traceEvents = require('node:trace_events');
    const replIn = new stream.PassThrough();
    const replOutChunks: string[] = [];
    const replOut = new stream.Writable({
      write(chunk, _e, cb) { replOutChunks.push(String(chunk)); cb(); },
    });
    const r = replMod.start({ input: replIn, output: replOut, prompt: '' });
    r.write('2 + 3\n');
    r.close();
    expect(replOutChunks.join('')).toContain('5');
    expect(() => traceEvents.createTracing({ categories: [] })).toThrow();
    const tr = traceEvents.createTracing({ categories: ['node.perf'] });
    tr.enable();
    expect(traceEvents.getEnabledCategories()).toContain('node.perf');
    tr.disable();

    // Wave F137: fs.StatFs, stream.pipeline single-stage return value, DiffieHellmanGroup
    const stfs = fs.statfsSync(__dirname);
    expect(stfs instanceof (fs as any).StatFs).toBe(true);
    expect(() => fs.statfsSync(__dirname, { bigint: 'yes' as any })).toThrow();
    const pipeVal = await require('node:stream/promises').pipeline(async () => 42);
    expect(pipeVal).toBe(42);
    const dhg = crypto.getDiffieHellman('modp14');
    expect('setPublicKey' in dhg).toBe(false);
    expect('setPrivateKey' in dhg).toBe(false);

    // Wave F139: crypto.createHash / createHmac Transform streams & getRandomValues validation
    const hStream = crypto.createHash('sha512');
    const hmStream = crypto.createHmac('sha256', 'k');
    expect(hStream instanceof stream.Transform).toBe(true);
    expect(hmStream instanceof stream.Transform).toBe(true);
    hStream.write('abc');
    hStream.end();
    expect(Buffer.isBuffer(hStream.read())).toBe(true);
    expect(() => crypto.getRandomValues(new Float32Array(4) as any)).toThrow();
    expect(() => crypto.getRandomValues(new Uint8Array(65537))).toThrow();
  });

  test('Waves F141-F148: stream signal/defaultEncoding, fs flush/fd, tls/https/Blob, isDeepStrictEqual, formatWithOptions, EventEmitter, async_hooks, v8', async () => {
    const v8Mod = require('node:v8');

    // Wave F142: stream Writable AbortSignal & defaultEncoding / setDefaultHighWaterMark validation
    const acW = new AbortController();
    acW.abort('stop-w');
    const wSig = new stream.Writable({ signal: acW.signal, write(_c, _e, cb) { cb(); } });
    let wSigErr: any = null;
    wSig.on('error', (e) => { wSigErr = e; });
    await new Promise((r) => setTimeout(r, 15));
    expect(wSigErr?.code).toBe('ABORT_ERR');
    expect(() => new stream.Writable({ defaultEncoding: 'bogus' as any })).toThrow();
    expect(() => (stream as any).setDefaultHighWaterMark(false, '16')).toThrow();

    // Wave F143: fs options.flush & numeric fd validation
    expect(() => fs.writeFileSync('/tmp/__never_written_f143', 'a', { flush: 'yes' as any })).toThrow();
    expect(() => fs.readFileSync(-1)).toThrow();

    // Wave F144: TLSSocket.getSharedSigalgs, HttpsAgent maxCachedSessions validation, Blob.prototype.bytes
    expect(typeof tls.TLSSocket.prototype.getSharedSigalgs).toBe('function');
    expect(() => new https.Agent({ maxCachedSessions: 'bad' as any })).toThrow();
    const b144 = new Blob(['hello']);
    expect(Buffer.from(await b144.bytes()).toString('utf8')).toBe('hello');

    // Wave F145: util.isDeepStrictEqual extra properties on Buffer/Date/RegExp & cross-realm Date
    const bufA: any = Buffer.from('x');
    bufA.extra = 1;
    expect(util.isDeepStrictEqual(bufA, Buffer.from('x'))).toBe(false);
    const dateA: any = new Date(0);
    dateA.tag = 'a';
    expect(util.isDeepStrictEqual(dateA, new Date(0))).toBe(false);
    const reA: any = /abc/;
    reA.extra = true;
    expect(util.isDeepStrictEqual(reA, /abc/)).toBe(false);
    expect(assertMod.deepEqual(new Number(NaN), new Number(NaN))).toBeUndefined();

    // Wave F146: util.formatWithOptions validation, %c specifier, EventEmitter cross-realm Error
    expect(() => util.formatWithOptions(null as any, 'hi')).toThrow();
    expect(() => util.formatWithOptions('bad' as any, 'hi')).toThrow();
    expect(util.format('%c hi', 'color:red')).toBe(' hi');
    const crossErr = vm.runInNewContext('new Error("cross-realm")');
    const ee146 = new events.EventEmitter();
    expect(() => ee146.emit('error', crossErr)).toThrow(crossErr);

    // Wave F147: AsyncLocalStorage.bind fn.length & AsyncResource.bind empty type
    const boundAls = asyncHooks.AsyncLocalStorage.bind(function twoArgs(a: any, b: any) { return [a, b]; });
    expect(boundAls.length).toBe(2);
    expect(() => asyncHooks.AsyncResource.bind(() => {}, '')).toThrow();

    // Wave F148: v8 Serializer/Deserializer validation
    const ser = new v8Mod.Serializer();
    expect(() => ser.transferArrayBuffer('bad' as any, new ArrayBuffer(4))).toThrow();
    const deser = new v8Mod.Deserializer(Buffer.alloc(4));
    expect(() => deser.readRawBytes('2' as any)).toThrow();
  });

  test('Waves F150-F158: process.report, stream/web, ChildProcess/http2, SubtleCrypto, dgram/Console/perf_hooks, events/AbortSignal, node:sea, crypto, zlib/dns/v8', async () => {
    const streamWeb = require('node:stream/web');
    const streamConsumers = require('node:stream/consumers');
    const perfHooks = require('node:perf_hooks');
    const sea = require('node:sea');
    const tr = require('node:test/reporters');
    const v8Mod = require('node:v8');

    // Wave F150: process.report & loadEnvFile/finalization validation
    const rep = process.report.getReport(new Error('diag-test'));
    expect(rep.header.processId).toBe(process.pid);
    expect(rep.javascriptStack.message).toContain('diag-test');
    expect(() => { (process.report as any).directory = 123; }).toThrow();
    expect(() => { (process.report as any).compact = 'yes'; }).toThrow();
    expect(() => { (process.report as any).signal = 'NOT_A_SIGNAL'; }).toThrow();
    expect(() => (process as any).loadEnvFile(123)).toThrow();
    expect(() => (process as any).finalization.register(123, () => {})).toThrow();

    // Wave F151: stream/web CompressionStream brotli/validation, QueuingStrategies, ReadableStream.from, consumers
    expect(() => new streamWeb.CompressionStream('invalid')).toThrow();
    expect(() => new streamWeb.DecompressionStream('invalid')).toThrow();
    expect(new streamWeb.CompressionStream('brotli')).toBeTruthy();
    expect(() => new streamWeb.ByteLengthQueuingStrategy()).toThrow();
    expect(() => new streamWeb.CountQueuingStrategy({})).toThrow();
    const rsFrom = streamWeb.ReadableStream.from(['a', 'b']);
    expect(await streamConsumers.text(rsFrom)).toBe('ab');
    await expect(streamConsumers.buffer(null)).rejects.toThrow(TypeError);

    // Wave F152: ChildProcess[Symbol.dispose], http2 connect protocol & getUnpackedSettings validation
    expect(typeof (childProcess.ChildProcess.prototype as any)[Symbol.dispose]).toBe('function');
    expect(() => http2.connect('ftp://example.com')).toThrow();
    expect(() => http2.getUnpackedSettings('bad' as any)).toThrow();

    // Wave F153: WebCrypto SubtleCrypto HMAC generateKey, JWK alg, DOMException & key usage enforcement
    const hmacKey = await crypto.subtle.generateKey({ name: 'HMAC', hash: 'SHA-256' }, true, ['sign', 'verify']);
    expect((hmacKey.algorithm as any).length).toBe(512);
    const hmacJwk = await crypto.subtle.exportKey('jwk', hmacKey);
    expect(hmacJwk.alg).toBe('HS256');
    const nonExt = await crypto.subtle.generateKey({ name: 'AES-CBC', length: 128 }, false, ['encrypt']);
    await expect(crypto.subtle.exportKey('raw', nonExt)).rejects.toMatchObject({ name: 'InvalidAccessError' });
    await expect(crypto.subtle.decrypt({ name: 'AES-CBC', iv: new Uint8Array(16) }, nonExt, new Uint8Array(16))).rejects.toMatchObject({ name: 'InvalidAccessError' });
    await expect(crypto.subtle.digest('MD5', new Uint8Array(1))).rejects.toMatchObject({ name: 'NotSupportedError' });

    // Wave F154: dgram buffer size validation, Console options, perf_hooks exports & constants
    const uSock = dgram.createSocket('udp4');
    await new Promise<void>((resolve) => uSock.bind(0, resolve));
    expect(() => uSock.setRecvBufferSize('bad' as any)).toThrow();
    expect(() => uSock.setSendBufferSize(0)).toThrow();
    await (uSock as any)[Symbol.asyncDispose]();
    const cChunks: string[] = [];
    const cOut = new stream.Writable({ write(c, _e, cb) { cChunks.push(String(c)); cb(); } });
    const cInst = new console.Console({ stdout: cOut, groupIndentation: 4 });
    cInst.group('top');
    cInst.log('child');
    cInst.groupEnd();
    expect(cChunks.join('')).toBe('top\n    child\n');
    expect(() => new console.Console({ stdout: cOut, colorMode: 'invalid' as any })).toThrow();
    expect(() => new console.Console({ stdout: cOut, groupIndentation: -1 })).toThrow();
    expect(perfHooks.constants.NODE_PERFORMANCE_GC_MINOR_MARK_SWEEP).toBe(2);
    expect(perfHooks.performance instanceof perfHooks.Performance).toBe(true);

    // Wave F155: events.addAbortListener, AbortSignal.any, util.parseEnv null-prototype
    const ac1 = new AbortController();
    let abFired = 0;
    const disp = (events as any).addAbortListener(ac1.signal, () => { abFired++; });
    disp[Symbol.dispose]();
    ac1.abort();
    expect(abFired).toBe(0);
    const ac2 = new AbortController();
    const ac3 = new AbortController();
    const anySig = AbortSignal.any([ac2.signal, ac3.signal]);
    expect(anySig.aborted).toBe(false);
    ac3.abort('done');
    expect(anySig.aborted).toBe(true);
    expect(anySig.reason).toBe('done');
    expect(() => AbortSignal.any([123 as any])).toThrow();

    // Wave F156: node:sea, assert.Assert diff validation, test/reporters constructors
    expect(sea.isSea()).toBe(false);
    expect(() => sea.getAsset('k')).toThrow();
    expect(() => new (assertMod as any).Assert({ diff: 'bad' })).toThrow();
    expect(new tr.spec() instanceof stream.Transform).toBe(true);
    expect(new tr.lcov() instanceof stream.Transform).toBe(true);

    // Wave F157: crypto.getCipherInfo, randomUUIDv7, secureHeapUsed, getFips, Certificate
    const cInfo = crypto.getCipherInfo('aes-256-gcm');
    expect(cInfo?.name).toBe('id-aes256-gcm');
    expect(cInfo?.nid).toBe(901);
    expect(crypto.getCipherInfo('aes-256-gcm', { keyLength: 16 })).toBeUndefined();
    expect((crypto as any).randomUUIDv7()).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
    expect(typeof crypto.secureHeapUsed().total).toBe('number');
    expect(crypto.getFips()).toBe(0);
    expect(typeof crypto.Certificate.verifySpkac).toBe('function');

    // Wave F158: zlib ZSTD constants, dns.Resolver.prototype.resolveTlsa, v8.getCppHeapStatistics
    expect((zlib.constants as any).ZSTD_error_srcSize_wrong).toBe(72);
    expect(typeof (dns.Resolver.prototype as any).resolveTlsa).toBe('function');
    const cppStats = v8Mod.getCppHeapStatistics('brief');
    expect(Object.getPrototypeOf(cppStats)).toBe(null);
    expect(Array.isArray(cppStats.type_names)).toBe(true);

    // Wave F160: readline terminal reopen UTF-8 continuity, recursive writes, punycode leading hyphen
    const punycodeMod = require('node:punycode');
    const rlReopenIn = new stream.PassThrough();
    const rlReopenOut = new stream.PassThrough();
    const rl1 = readline.createInterface({ input: rlReopenIn, output: rlReopenOut, terminal: true });
    const rlLines: string[] = [];
    rl1.on('line', (l) => {
      rlLines.push(l);
      rl1.close();
      const rl2 = readline.createInterface({ input: rlReopenIn, output: rlReopenOut, terminal: true });
      rl2.on('line', (l2) => {
        rlLines.push(l2);
        rl2.close();
      });
      rlReopenIn.write(Buffer.from([0x98, 0x83]));
      rlReopenIn.write('bar\n');
    });
    rlReopenIn.write(Buffer.concat([Buffer.from('foo\n'), Buffer.from([0xe2])]));
    await new Promise((r) => setTimeout(r, 10));
    expect(rlLines).toEqual(['foo', '☃bar']);
    expect(punycodeMod.decode('-with-SUPER-MONKEYS-pc58ag80a8qai00g7n9n')).toContain('-with-SUPER-MONKEYS');

    // Wave F161: events.on iterable.throw delivers queued events before throwing
    const eeOn = new events.EventEmitter();
    const onIter = events.on(eeOn, 'ev');
    const onErr = new Error('boom-on');
    process.nextTick(() => {
      eeOn.emit('ev', 'a');
      onIter.throw(onErr);
    });
    const seenOn: any[] = [];
    let caughtOn: any = null;
    try {
      for await (const ev of onIter) seenOn.push(ev);
    } catch (e) {
      caughtOn = e;
    }
    expect(seenOn).toEqual([['a']]);
    expect(caughtOn).toBe(onErr);

    // Wave F162: assert.rejects/doesNotReject non-Promise return value throws ERR_INVALID_RETURN_VALUE
    await expect(assertMod.rejects(() => undefined as any, () => true)).rejects.toMatchObject({ code: 'ERR_INVALID_RETURN_VALUE' });
    await expect(assertMod.doesNotReject(() => undefined as any)).rejects.toMatchObject({ code: 'ERR_INVALID_RETURN_VALUE' });

    // Wave F163: timers Timeout/Immediate constructor names & AsyncLocalStorage propagation
    const als163 = new asyncHooks.AsyncLocalStorage<string>();
    const immResult = await new Promise<{ ctor: string; val: string | undefined }>((resolve) => {
      als163.run('ctx-163', () => {
        const imm = setImmediate(() => {
          resolve({ ctor: imm.constructor.name, val: als163.getStore() });
        });
      });
    });
    expect(immResult).toEqual({ ctor: 'Immediate', val: 'ctx-163' });
    const t163 = setTimeout(() => {}, 100);
    expect(t163.constructor.name).toBe('Timeout');
    clearTimeout(t163);

    // Wave F164: url.format Received type message & urlToHttpOptions copied URL port NaN
    expect(() => url.format(new URL('http://example.com'), 1 as any)).toThrow(/Received type number \(1\)/);
    const copiedOpts = url.urlToHttpOptions({ ...new URL('http://example.com:8080/a') } as any);
    expect(Number.isNaN(copiedOpts.port)).toBe(true);

    // Wave F166: dns.setServers IP/port validation & zlib async sync-option validation
    expect(() => dns.setServers(['not-an-ip'])).toThrow(/ERR_INVALID_IP_ADDRESS|Invalid IP address/);
    expect(() => dns.setServers(['127.0.0.1:65536'])).toThrow(/ERR_SOCKET_BAD_PORT|Port should be/);
    expect(() => zlib.deflate('hi', { level: 99 }, () => {})).toThrow();

    // Wave F167: FileHandle.prototype.pull, pullSync, and writer for stream/iter
    const fhPath = path.join(os.tmpdir(), `home-fh-iter-${process.pid}-${Date.now()}.txt`);
    try {
      if (process.execArgv.includes('--experimental-stream-iter')) {
        const streamIter = require('node:stream/iter');
        const wfh = await fs.promises.open(fhPath, 'w');
        const writer = (wfh as any).writer({ autoClose: true });
        await writer.write('hello ');
        await writer.writev([Buffer.from('stream'), Buffer.from('/iter')]);
        const totalWritten = await writer.end();
        expect(totalWritten).toBe(17);

        const rfh = await fs.promises.open(fhPath, 'r');
        const pulledText = await streamIter.text((rfh as any).pull({ autoClose: true }));
        expect(pulledText).toBe('hello stream/iter');

        const rfhSync = await fs.promises.open(fhPath, 'r');
        const syncText = streamIter.textSync((rfhSync as any).pullSync({ autoClose: true }));
        expect(syncText).toBe('hello stream/iter');
      } else {
        const out = childProcess.execFileSync(
          process.execPath,
          [
            '--experimental-stream-iter',
            '-e',
            `
              (async () => {
                const fs = require('node:fs');
                const streamIter = require('node:stream/iter');
                const fhPath = ${JSON.stringify(fhPath)};
                const wfh = await fs.promises.open(fhPath, 'w');
                const writer = wfh.writer({ autoClose: true });
                await writer.write('hello ');
                await writer.writev([Buffer.from('stream'), Buffer.from('/iter')]);
                const totalWritten = await writer.end();
                if (totalWritten !== 17) throw new Error('totalWritten=' + totalWritten);
                const rfh = await fs.promises.open(fhPath, 'r');
                const pulledText = await streamIter.text(rfh.pull({ autoClose: true }));
                if (pulledText !== 'hello stream/iter') throw new Error('pulledText=' + pulledText);
                const rfhSync = await fs.promises.open(fhPath, 'r');
                const syncText = streamIter.textSync(rfhSync.pullSync({ autoClose: true }));
                if (syncText !== 'hello stream/iter') throw new Error('syncText=' + syncText);
                console.log('FH_ITER_OK');
              })().catch((e) => { console.error(e); process.exit(1); });
            `,
          ],
          { encoding: 'utf8' },
        );
        expect(out.trim()).toBe('FH_ITER_OK');
      }
    } finally {
      try { fs.unlinkSync(fhPath); } catch {}
    }

    // Wave F168: fs.watch & fs.promises.watch ignore option validation
    await expect((async () => {
      for await (const _ of (fs.promises.watch as any)(os.tmpdir(), { ignore: 123 })) {
        break;
      }
    })()).rejects.toMatchObject({ code: 'ERR_INVALID_ARG_TYPE' });
    await expect((async () => {
      for await (const _ of (fs.promises.watch as any)(os.tmpdir(), { ignore: '' })) {
        break;
      }
    })()).rejects.toMatchObject({ code: 'ERR_INVALID_ARG_VALUE' });
  });
});
