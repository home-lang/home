import { describe, expect, test } from 'bun:test'
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix))
}

describe('home test --preload, .jsx dispatch, and Bun.Transpiler TSX/define', () => {
  test('Bun.Transpiler supports tsx/jsx loaders and define replacements', () => {
    const tsx = new Bun.Transpiler({
      loader: 'tsx',
      target: 'browser',
      define: { __APP_ENV__: '"production"' },
    })
    const out = tsx.transformSync('export const App = () => <div data-env={__APP_ENV__}>hi</div>;')
    expect(out).toContain('"production"')
    expect(out).not.toContain('<div')

    const ts = new Bun.Transpiler({ loader: 'ts', target: 'bun' })
    const outTs = ts.transformSync('export const x: number = 42;')
    expect(outTs).toContain('export const x = 42')
  })

  test('home test --preload loads preload modules before test files execute', () => {
    const dir = makeTempDir('home-test-preload-')
    try {
      const preloadA = path.join(dir, 'preload-a.ts')
      const preloadB = path.join(dir, 'preload-b.ts')
      const testFile = path.join(dir, 'sample.test.ts')
      fs.writeFileSync(preloadA, '(globalThis as any).__PRELOAD_ORDER = ["a"];\n')
      fs.writeFileSync(preloadB, '(globalThis as any).__PRELOAD_ORDER.push("b");\n')
      fs.writeFileSync(
        testFile,
        `import { expect, test } from 'bun:test';
const seenAtImport = [...((globalThis as any).__PRELOAD_ORDER || [])];
test('preload ran before test module import', () => {
  expect(seenAtImport).toEqual(['a', 'b']);
});
`,
      )

      const res = spawnSync(
        process.execPath,
        ['test', '--preload', preloadA, '-r', preloadB, testFile],
        { encoding: 'utf8', cwd: dir },
      )
      expect(res.status).toBe(0)
      expect(res.stderr).toContain(' 1 pass\n 0 fail\n')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('direct home <file.jsx> executes JSX via Home TSX emitter', () => {
    const dir = makeTempDir('home-jsx-direct-')
    try {
      const jsxFile = path.join(dir, 'hello.jsx')
      // The script brings its own React.createElement.
      fs.writeFileSync(path.join(dir, 'tsconfig.json'), '{ "compilerOptions": { "jsx": "react" } }')
      fs.writeFileSync(
        jsxFile,
        `const React = { createElement: (tag, props, ...children) => ({ tag, props, children }) };
const el = <span id="ok">hello</span>;
console.log(JSON.stringify(el));
`,
      )
      const res = spawnSync(process.execPath, [jsxFile], { encoding: 'utf8', cwd: dir })
      expect(res.status).toBe(0)
      expect(res.stdout.trim()).toBe('{"tag":"span","props":{"id":"ok"},"children":["hello"]}')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('bare home test with no arguments discovers test and spec files in JS/TS projects', () => {
    const dir = makeTempDir('home-bare-test-')
    try {
      fs.writeFileSync(path.join(dir, 'package.json'), JSON.stringify({ name: 'bare-test-pkg', type: 'module' }))
      fs.mkdirSync(path.join(dir, 'test'), { recursive: true })
      fs.writeFileSync(
        path.join(dir, 'test', 'alpha.spec.mts'),
        `import { expect, test } from 'bun:test';
test('bare discovery runs spec.mts', () => {
  expect(2 + 3).toBe(5);
});
`,
      )
      const res = spawnSync(process.execPath, ['test'], { encoding: 'utf8', cwd: dir })
      expect(res.status).toBe(0)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })
})
