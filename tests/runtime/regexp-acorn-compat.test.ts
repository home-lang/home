import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';

describe('RegExp Acorn skipWhitespace and constructor error safety (#1157)', () => {
  test('compiles and executes acorn@8.19.2 skipWhitespace literal', () => {
    const skipWhitespace =
      /(?:[\n\r\u2028\u2029]\s*(:?-->.*)?|\s|\/\/.*|<!--.*|\/\*[^]*?\*\/)*/g;

    const sample =
      '  /* block\ncomment */ // line\n<!-- html\n--> close\n\u2028\tconst x = 1;';
    skipWhitespace.lastIndex = 0;
    const match = skipWhitespace.exec(sample);
    expect(match).not.toBeNull();
    expect(match![0].length).toBe(52);
    expect(sample.slice(skipWhitespace.lastIndex)).toBe('const x = 1;');

    // Empty / non-whitespace input matches empty prefix cleanly without advancing.
    skipWhitespace.lastIndex = 0;
    const empty = skipWhitespace.exec('identifier');
    expect(empty).not.toBeNull();
    expect(empty![0]).toBe('');
    expect(skipWhitespace.lastIndex).toBe(0);

    // Works via RegExp constructor with the same source.
    const dynamic = new RegExp(skipWhitespace.source, 'g');
    dynamic.lastIndex = 0;
    const dynMatch = dynamic.exec(sample);
    expect(dynMatch).not.toBeNull();
    expect(dynMatch![0].length).toBe(52);
  });

  test('compiles reduced pattern /(()|[a]*\\*\\/)*/ as literal and constructor', () => {
    const lit = /(()|[a]*\*\/)*/;
    const ok = /((a)|[b]*\*\/)*/;
    const ctor = new RegExp('(()|[a]*\\*/)*');

    expect(lit.test('aa*/')).toBe(true);
    expect(lit.exec('aa*/')![0]).toBe('aa*/');
    expect(lit.exec('xyz')![0]).toBe('');
    expect(lit.exec('a'.repeat(30) + '!')![0]).toBe('');

    expect(ok.test('bb*/')).toBe(true);
    expect(ctor.test('aa*/')).toBe(true);
    expect(ctor.exec('aa*/')![0]).toBe('aa*/');
  });

  test('caught SyntaxError from invalid new RegExp and RegExp.prototype.compile survives GC', () => {
    let caughtCtor = 0;
    let caughtCompile = 0;
    for (let i = 0; i < 100; i++) {
      try {
        new RegExp('[unterminated_' + i);
      } catch (e: any) {
        if (e && e.name === 'SyntaxError') caughtCtor++;
      }
      try {
        const re = /valid/;
        (re as any).compile('[unterminated_compile_' + i);
      } catch (e: any) {
        if (e && e.name === 'SyntaxError') caughtCompile++;
      }
    }
    if (typeof Bun !== 'undefined' && typeof Bun.gc === 'function') {
      Bun.gc(true);
    }
    expect(caughtCtor).toBe(100);
    expect(caughtCompile).toBe(100);
  });

  test('subprocess catching invalid new RegExp exits cleanly with status 0 and no SIGABRT', () => {
    const script = [
      'try {',
      '  new RegExp("(()|[a]*\\\\*/)*");',
      '  console.log("valid:ok");',
      '} catch (e) {',
      '  console.log("valid:err:" + e.name);',
      '}',
      'try {',
      '  new RegExp("[unterminated");',
      '  console.log("invalid:ok");',
      '} catch (e) {',
      '  console.log("invalid:caught:" + e.name);',
      '}',
      'if (typeof Bun !== "undefined" && typeof Bun.gc === "function") Bun.gc(true);',
    ].join('\n');

    const res = spawnSync(process.execPath, ['-e', script], { encoding: 'utf8' });
    expect(res.signal).toBeNull();
    expect(res.status).toBe(0);
    expect(res.stdout).toContain('valid:ok');
    expect(res.stdout).toContain('invalid:caught:SyntaxError');
  });
});
