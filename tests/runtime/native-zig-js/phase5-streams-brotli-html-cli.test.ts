import { describe, expect, test } from 'bun:test';
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import * as zlib from 'node:zlib';

describe('Phase 5 native zig-js runtime: Streams/Request.clone (#858, #512, #701), Brotli & buffer pinning (#513, #516), HTMLRewriter (#199), Crash handler (#429), JSX (#438), Test CLI/JUnit (#876, #901, #722, #703, #202)', () => {
  test('#858, #512, #701: Web Streams direct-reader cancellation, tee(), and 50x Request.clone() / Response.clone() stress', async () => {
    // 1. Direct-reader cancel(reason) propagates reason and settles cleanly
    let cancelReason: any = null;
    const cancelable = new ReadableStream({
      start(controller) {
        controller.enqueue(new Uint8Array([1, 2, 3]));
      },
      cancel(reason) {
        cancelReason = reason;
      },
    });
    const reader = cancelable.getReader();
    expect(cancelable.locked).toBe(true);
    await reader.cancel('stop-now');
    expect(cancelReason).toBe('stop-now');

    // 2. ReadableStream.tee() yields two independent full copies
    const src = new ReadableStream({
      start(controller) {
        controller.enqueue(new TextEncoder().encode('hello '));
        controller.enqueue(new TextEncoder().encode('world'));
        controller.close();
      },
    });
    const [b1, b2] = src.tee();
    const t1 = await new Response(b1).text();
    const t2 = await new Response(b2).text();
    expect(t1).toBe('hello world');
    expect(t2).toBe('hello world');

    // 3. 50-clone stress test on streaming Request and Response + bodyUsed guard (#701)
    const streamBody = new ReadableStream({
      start(controller) {
        controller.enqueue(new TextEncoder().encode('clone-stress-payload-'));
        controller.enqueue(new TextEncoder().encode('native-zig-js'));
        controller.close();
      },
    });
    let req = new Request('https://example.test/stress', { method: 'POST', body: streamBody });
    const clones: Request[] = [];
    for (let i = 0; i < 50; i++) {
      clones.push(req.clone());
    }
    const outputs = await Promise.all([req.text(), ...clones.map((c) => c.text())]);
    expect(outputs.length).toBe(51);
    for (const out of outputs) {
      expect(out).toBe('clone-stress-payload-native-zig-js');
    }
    expect(req.bodyUsed).toBe(true);
    expect(() => req.clone()).toThrow(TypeError);
  });

  test('#513 & #516: Native Brotli codec + pinned ERR_BROTLI_DECODER_* error mapping and async compression buffer pinning', async () => {
    // 1. Brotli roundtrip (empty, small, >64KB multi-metablock)
    const emptyBr = zlib.brotliCompressSync(Buffer.alloc(0));
    expect(zlib.brotliDecompressSync(emptyBr).length).toBe(0);

    const payload = Buffer.from('Native zig-js Brotli roundtrip! '.repeat(3000));
    const compressed = zlib.brotliCompressSync(payload);
    const decompressed = zlib.brotliDecompressSync(compressed);
    expect(decompressed.equals(payload)).toBe(true);

    // 2. Truncated / malformed Brotli error codes (#513)
    let eofErr: any = null;
    try {
      zlib.brotliDecompressSync(compressed.subarray(0, 10));
    } catch (e) { eofErr = e; }
    expect(eofErr?.code).toBe('ERR_BROTLI_DECODER_ERROR_UNREACHABLE');

    let badHdrErr: any = null;
    try {
      zlib.brotliDecompressSync(Buffer.from([0x11, 0xff, 0xff]));
    } catch (e) { badHdrErr = e; }
    expect(badHdrErr?.code).toBe('ERR_BROTLI_DECODER_ERROR_FORMAT_WINDOW_BITS');

    // 3. Async buffer pinning (#516): mutating caller Uint8Array immediately after calling async gzip/brotliCompress
    // must NOT corrupt the compressed output!
    const mutable = Buffer.from('PINNED-INPUT-CONTENT-1234567890');
    const expectedText = mutable.toString('utf8');
    const gzipPromise = new Promise<Buffer>((resolve, reject) => {
      zlib.gzip(mutable, (err, res) => (err ? reject(err) : resolve(res)));
    });
    const brPromise = new Promise<Buffer>((resolve, reject) => {
      zlib.brotliCompress(mutable, (err, res) => (err ? reject(err) : resolve(res)));
    });
    // Mutate buffer synchronously BEFORE async callback runs!
    mutable.fill(0x58); // 'XXXX...'
    const [gzOut, brOut] = await Promise.all([gzipPromise, brPromise]);
    expect(zlib.gunzipSync(gzOut).toString('utf8')).toBe(expectedText);
    expect(zlib.brotliDecompressSync(brOut).toString('utf8')).toBe(expectedText);
  });

  test('#199: Self-contained HTMLRewriter with zero liblolhtml.a dependency (CSS selectors, Element/Comment/Text/DocEnd, Response transform)', async () => {
    const html = '<!DOCTYPE html><html><body><!-- old-comment --><div id="app" class="card active"><a href="/old" data-role="nav">Link</a><p class="drop">bye</p><span>keep</span></div></body></html>';
    const rewriter = new HTMLRewriter()
      .on('a[data-role="nav"]', {
        element(el: any) {
          expect(el.getAttribute('href')).toBe('/old');
          el.setAttribute('href', '/new');
          el.setAttribute('rel', 'noopener');
          el.prepend('[', { html: false });
          el.append(']', { html: false });
        },
      })
      .on('div#app > p.drop', {
        element(el: any) {
          el.remove();
        },
      })
      .on('div.card span', {
        element(el: any) {
          el.setInnerContent('<b>updated</b>', { html: true });
        },
      })
      .onDocument({
        comments(c: any) {
          c.remove();
        },
        end(end: any) {
          end.append('<!-- done -->', { html: true });
        },
      });

    const resp = rewriter.transform(new Response(html, { headers: { 'content-type': 'text/html' } }));
    const result = await resp.text();
    expect(result).toContain('href="/new"');
    expect(result).toContain('rel="noopener"');
    expect(result).toContain('[Link]');
    expect(result).not.toContain('bye');
    expect(result).not.toContain('old-comment');
    expect(result).toContain('<span><b>updated</b></span>');
    expect(result).toContain('<!-- done -->');
  });

  test('#429, #438, #876, #901, #722: Native CLI test filtering, --rerun-each, --reporter=junit XML identity, JSX execution, and POSIX crash-handler', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-p5-cli-'));
    try {
      // 1. Test CLI options: -t filter, --rerun-each, --reporter=junit --reporter-outfile (#876, #901, #722)
      const sampleTest = path.join(dir, 'sample.test.ts');
      const junitOut = path.join(dir, 'junit.xml');
      fs.writeFileSync(sampleTest, `
        import { describe, expect, test } from 'bun:test';
        describe('SampleSuite', () => {
          test('alpha_case', () => { expect(1 + 1).toBe(2); });
          test('beta_case', () => { expect(2 + 2).toBe(4); });
        });
      `);
      const run = Bun.spawnSync([
        process.execPath,
        'test',
        '-t', 'alpha_case',
        '--rerun-each=2',
        '--reporter=junit',
        `--reporter-outfile=${junitOut}`,
        sampleTest,
      ]);
      expect(run.exitCode).toBe(0);
      const report = run.stderr.toString();
      expect(report).toContain(' 2 pass\n');
      expect(report).toContain(' 2 filtered out\n');
      const xml = fs.readFileSync(junitOut, 'utf8');
      expect(xml).toContain('<?xml version="1.0" encoding="UTF-8"?>');
      expect(xml).toContain('<testsuite name=');
      expect(xml).toContain('classname="SampleSuite"');
      expect(xml).toContain('name="alpha_case"');
      expect(xml).not.toContain('name="beta_case"');

      // 2. JSX runtime pipeline verification (#438)
      const jsxFile = path.join(dir, 'component.tsx');
      fs.writeFileSync(jsxFile, `
        const h = (tag: string, props: any, ...children: any[]) => ({ tag, props, children });
        const React = { createElement: h };
        const el = <div id="jsx-ok">hello jsx</div>;
        console.log(JSON.stringify(el));
      `);
      const jsxRun = Bun.spawnSync([process.execPath, 'run', jsxFile]);
      expect(jsxRun.exitCode).toBe(0);
      expect(jsxRun.stdout.toString()).toContain('"tag":"div"');
      expect(jsxRun.stdout.toString()).toContain('hello jsx');

      // 3. POSIX crash-handler reporting (#429): SIGABRT produces structured crash banner + exit 134 (128 + 6)
      const crashRun = Bun.spawnSync([process.execPath, '-e', 'process.kill(process.pid, "SIGABRT")']);
      expect(crashRun.exitCode).toBe(134);
      expect(crashRun.stderr.toString()).toContain('Home crashed with signal SIGABRT');
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });
});
