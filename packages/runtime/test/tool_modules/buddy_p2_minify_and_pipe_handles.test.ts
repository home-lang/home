import { describe, expect, it } from 'bun:test';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

describe('Bun.build native minification (whitespace, syntax, identifiers)', () => {
  it('minifies whitespace, syntax, and local identifiers while preserving runtime semantics', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-p2-minify-'));
    try {
      const helperPath = join(dir, 'helper.js');
      const entryPath = join(dir, 'entry.js');
      const outDir = join(dir, 'dist');

      writeFileSync(
        helperPath,
        [
          '// helper module with comments, shorthand props, destructuring, regex, and shadowing',
          'export function formatRecord(inputRecord, suffixKeys) {',
          '  const { alphaKey, betaKey: localBeta } = inputRecord;',
          '  let matchedKey = undefined;',
          '  for (let e = 0; e < suffixKeys.length; e++) {',
          '    const candidateSuffix = suffixKeys[e];',
          '    if (alphaKey.endsWith(`-${candidateSuffix}`)) {',
          '      matchedKey = candidateSuffix;',
          '      break;',
          '    }',
          '  }',
          '  const hasMatch = matchedKey !== undefined ? true : false;',
          '  const pattern = /foo\\/bar/i;',
          '  const regexOk = pattern.test("FOO/bar");',
          '  return { alphaKey, localBeta, matchedKey, hasMatch, regexOk, literalTrue: true, literalFalse: false };',
          '}',
          'export function evalProtected(secretInput) {',
          '  const secretLocalName = secretInput + 1;',
          '  return eval("secretLocalName * 2");',
          '}',
          'export function asiReturn(inputValue) {',
          '  if (inputValue > 0) return',
          '  inputValue + 100;',
          '}',
        ].join('\n'),
      );

      writeFileSync(
        entryPath,
        [
          'import { formatRecord, evalProtected, asiReturn } from "./helper.js";',
          'globalThis.__p2MinifyResult = {',
          '  rec: formatRecord({ alphaKey: "thread-42", betaKey: 7 }, ["10", "42"]),',
          '  ev: evalProtected(20),',
          '  asiPos: asiReturn(5),',
          '  asiNeg: asiReturn(-1),',
          '};',
        ].join('\n'),
      );

      const unmin = await Bun.build({ entrypoints: [entryPath], format: 'iife', minify: false });
      expect(unmin.success).toBe(true);
      const rawCode = await unmin.outputs[0]!.text();

      const min = await Bun.build({ entrypoints: [entryPath], format: 'iife', minify: true, outdir: outDir });
      expect(min.success).toBe(true);
      const minCode = await min.outputs[0]!.text();
      const diskCode = readFileSync(min.outputs[0]!.path, 'utf8');
      expect(diskCode).toBe(minCode);
      expect(min.outputs[0]!.size).toBe(Buffer.byteLength(minCode, 'utf8'));

      // Substantially smaller than unminified output, comments removed, local identifiers mangled
      expect(minCode.length).toBeLessThan(Math.floor(rawCode.length * 0.8));
      expect(minCode).not.toContain('helper module with comments');
      expect(minCode).not.toContain('candidateSuffix');
      expect(minCode).not.toContain('inputRecord');
      // eval() scope keeps its binding intact
      expect(minCode).toContain('secretLocalName');

      // Execute minified IIFE and verify identical runtime behavior
      delete (globalThis as any).__p2MinifyResult;
      new Function(minCode)();
      expect((globalThis as any).__p2MinifyResult).toEqual({
        rec: {
          alphaKey: 'thread-42',
          localBeta: 7,
          matchedKey: '42',
          hasMatch: true,
          regexOk: true,
          literalTrue: true,
          literalFalse: false,
        },
        ev: 42,
        asiPos: undefined,
        asiNeg: undefined,
      });
      delete (globalThis as any).__p2MinifyResult;
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('respects granular minify options (whitespace only vs identifiers)', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-p2-minify-opts-'));
    try {
      const entryPath = join(dir, 'entry.js');
      writeFileSync(
        entryPath,
        [
          'function computeDetailedTotal(firstOperandValue, secondOperandValue) {',
          '  const computedSumResult = firstOperandValue + secondOperandValue;',
          '  return computedSumResult > 0 ? true : false;',
          '}',
          'globalThis.__p2Granular = computeDetailedTotal(3, 4);',
        ].join('\n'),
      );

      const wsOnly = await Bun.build({
        entrypoints: [entryPath],
        format: 'iife',
        minify: { whitespace: true, syntax: false, identifiers: false },
      });
      expect(wsOnly.success).toBe(true);
      const wsCode = await wsOnly.outputs[0]!.text();
      expect(wsCode).toContain('firstOperandValue');
      expect(wsCode).toContain('computedSumResult');

      const fullMin = await Bun.build({
        entrypoints: [entryPath],
        format: 'iife',
        minify: { whitespace: true, syntax: true, identifiers: true },
      });
      expect(fullMin.success).toBe(true);
      const fullCode = await fullMin.outputs[0]!.text();
      expect(fullCode.length).toBeLessThan(wsCode.length);
      expect(fullCode).not.toContain('firstOperandValue');

      delete (globalThis as any).__p2Granular;
      new Function(fullCode)();
      expect((globalThis as any).__p2Granular).toBe(true);
      delete (globalThis as any).__p2Granular;
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe('Bun.spawn concurrent pipe handle isolation', () => {
  it('never closes a concurrent child stdout FD when Blob stdin finishes before exit', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-p2-pipes-'));
    try {
      const echoScript = join(dir, 'echo-stdin.js');
      writeFileSync(
        echoScript,
        [
          'const chunks = [];',
          'for await (const c of Bun.stdin.stream()) chunks.push(c);',
          'const text = Buffer.concat(chunks.map(c => Buffer.from(c))).toString("utf8");',
          'process.stdout.write("HTTP/2.0 200 OK\\r\\n\\r\\n" + text);',
          'process.exit(0);',
        ].join('\n'),
      );

      const runs = Array.from({ length: 12 }, (_, idx) => {
        const payload = JSON.stringify({ id: idx, marker: `payload-${idx}`, pad: 'x'.repeat(256) });
        return (async () => {
          const child = Bun.spawn([process.execPath, echoScript], {
            stdin: new Blob([payload]),
            stdout: 'pipe',
            stderr: 'ignore',
          });
          const [output, exitCode] = await Promise.all([new Response(child.stdout).text(), child.exited]);
          return { idx, exitCode, output, expected: `HTTP/2.0 200 OK\r\n\r\n${payload}` };
        })();
      });

      const results = await Promise.all(runs);
      for (const item of results) {
        expect(item.exitCode).toBe(0);
        expect(item.output).toBe(item.expected);
      }
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }, 30_000);

  it('ignores repeated stdin close without disturbing a subsequent child stdout pipe', async () => {
    const first = Bun.spawn([process.execPath, '-e', 'process.exit(0)'], {
      stdin: 'pipe',
      stdout: 'pipe',
      stderr: 'ignore',
    });
    if (first.stdin && typeof first.stdin.end === 'function') first.stdin.end();
    await first.exited;

    const second = Bun.spawn([process.execPath, '-e', 'process.stdout.write("ok-after-double-close")'], {
      stdin: 'ignore',
      stdout: 'pipe',
      stderr: 'ignore',
    });
    // Closing an already-closed stdin pipe handle must be a no-op even after a new pipe opens.
    if (first.stdin && typeof (first.stdin as any).destroy === 'function') {
      (first.stdin as any).destroy();
    }
    const [out, code] = await Promise.all([new Response(second.stdout).text(), second.exited]);
    expect(code).toBe(0);
    expect(out).toBe('ok-after-double-close');
  }, 15_000);
});
