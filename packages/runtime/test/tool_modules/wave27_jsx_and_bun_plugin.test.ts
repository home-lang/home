import { afterEach, describe, expect, test } from 'bun:test'
import { plugin } from 'bun'
import { spawnSync } from 'node:child_process'
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const tmpDirs: string[] = []

function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix))
  tmpDirs.push(dir)
  return dir
}

afterEach(() => {
  if (typeof (plugin as unknown as { clearAll?: () => void }).clearAll === 'function') {
    ;(plugin as unknown as { clearAll: () => void }).clearAll()
  }
  while (tmpDirs.length > 0) {
    const dir = tmpDirs.pop()!
    rmSync(dir, { recursive: true, force: true })
  }
})

describe('wave27: tsconfig.json jsx automatic runtime & Bun.plugin module hooks', () => {
  test('honors tsconfig.json jsx: react-jsx and jsxImportSource without importing React', () => {
    const dir = makeTempDir('wave27-react-jsx-')
    mkdirSync(join(dir, 'node_modules/fake-jsx'), { recursive: true })
    writeFileSync(
      join(dir, 'node_modules/fake-jsx/package.json'),
      JSON.stringify({
        name: 'fake-jsx',
        exports: {
          '.': './index.js',
          './jsx-runtime': './jsx-runtime.js',
          './jsx-dev-runtime': './jsx-runtime.js',
        },
      }),
    )
    writeFileSync(
      join(dir, 'node_modules/fake-jsx/index.js'),
      `export function createElement(type, props, ...children) { return { kind: 'ce', type, props, children }; }\n`,
    )
    writeFileSync(
      join(dir, 'node_modules/fake-jsx/jsx-runtime.js'),
      `export const Fragment = Symbol.for('fake-jsx.fragment');\nexport function jsx(type, props, key) { return { kind: 'jsx', type, props, key }; }\nexport function jsxs(type, props, key) { return { kind: 'jsxs', type, props, key }; }\nexport function jsxDEV(type, props, key) { return { kind: 'jsxDEV', type, props, key }; }\n`,
    )
    writeFileSync(
      join(dir, 'tsconfig.base.json'),
      JSON.stringify({ compilerOptions: { jsx: 'react-jsx', jsxImportSource: 'fake-jsx' } }),
    )
    mkdirSync(join(dir, 'pkg'), { recursive: true })
    writeFileSync(
      join(dir, 'pkg/tsconfig.json'),
      JSON.stringify({ extends: '../tsconfig.base.json' }),
    )
    writeFileSync(
      join(dir, 'pkg/component.tsx'),
      `export function Card({ title }: { title: string }) {\n  return <section className="card"><h1>{title}</h1><span>ok</span></section>\n}\nexport function KeyedSpread(props: Record<string, unknown>) {\n  return <div {...props} key="k1" />\n}\nconsole.log(JSON.stringify({ card: Card({ title: 'Hello' }), spread: KeyedSpread({ id: 's1' }) }))\n`,
    )

    const res = spawnSync(process.execPath, ['run', join(dir, 'pkg/component.tsx')], {
      cwd: join(dir, 'pkg'),
      encoding: 'utf8',
    })
    expect(res.status).toBe(0)
    const parsed = JSON.parse(res.stdout.trim())
    expect(parsed.card.type).toBe('section')
    expect(parsed.card.props.className).toBe('card')
    expect(Array.isArray(parsed.card.props.children)).toBe(true)
    expect(parsed.card.props.children[0].type).toBe('h1')
    expect(parsed.card.props.children[0].props.children).toBe('Hello')
    expect(parsed.spread.type).toBe('div')
  })

  test('executes async Bun.plugin onLoad hooks for custom file extensions and relative imports', async () => {
    const dir = makeTempDir('wave27-plugin-custom-')
    writeFileSync(join(dir, 'helper.ts'), `export const suffix = '!'\n`)
    writeFileSync(join(dir, 'greeting.widget'), `hello-widget`)

    plugin({
      name: 'widget-compiler',
      setup(build) {
        build.onLoad({ filter: /\.widget$/ }, async (args) => {
          const text = (await Bun.file(args.path).text()).trim()
          return {
            contents: `import { suffix } from './helper.ts'\nexport default ${JSON.stringify(text)} + suffix\n`,
            loader: 'js',
          }
        })
      },
    })

    const mod = await import(join(dir, 'greeting.widget'))
    expect(mod.default).toBe('hello-widget!')
  })

  test('executes async Bun.plugin onLoad override for .tsx files returning loader: js', async () => {
    const dir = makeTempDir('wave27-plugin-tsx-')
    writeFileSync(join(dir, 'solid-like.tsx'), `export const view = <custom-tag />\n`)

    plugin({
      name: 'solid-like-tsx',
      setup(build) {
        build.onLoad({ filter: /\.tsx$/ }, async (args) => {
          const src = await Bun.file(args.path).text()
          return {
            contents: src.replace('<custom-tag />', '"compiled-by-plugin"'),
            loader: 'js',
          }
        })
      },
    })

    const mod = await import(join(dir, 'solid-like.tsx'))
    expect(mod.view).toBe('compiled-by-plugin')
  })

  test('executes Bun.plugin onLoad with loader: object for custom config files', async () => {
    const dir = makeTempDir('wave27-plugin-obj-')
    const cfgPath = join(dir, 'settings.w27cfg')
    writeFileSync(cfgPath, 'raw')

    plugin({
      name: 'object-config',
      setup(build) {
        build.onLoad({ filter: /\.w27cfg$/ }, () => ({
          exports: { default: { ok: true }, version: 27 },
          loader: 'object',
        }))
      },
    })

    const mod = await import(cfgPath)
    expect(mod.version).toBe(27)
    expect(mod.default).toEqual({ ok: true })
  })

  test('honors --conditions=browser passed after the test subcommand', () => {
    const dir = makeTempDir('wave27-test-conditions-')
    mkdirSync(join(dir, 'node_modules/cond-pkg'), { recursive: true })
    writeFileSync(
      join(dir, 'node_modules/cond-pkg/package.json'),
      JSON.stringify({
        name: 'cond-pkg',
        type: 'module',
        exports: {
          '.': {
            browser: './client.js',
            default: './server.js',
          },
        },
      }),
    )
    writeFileSync(join(dir, 'node_modules/cond-pkg/client.js'), `export const env = 'browser'\n`)
    writeFileSync(join(dir, 'node_modules/cond-pkg/server.js'), `export const env = 'server'\n`)
    writeFileSync(
      join(dir, 'cond.test.ts'),
      `import { expect, test } from 'bun:test'\nimport { env } from 'cond-pkg'\ntest('resolves browser condition', () => { expect(env).toBe('browser') })\n`,
    )

    const res = spawnSync(process.execPath, ['test', '--conditions=browser', './cond.test.ts'], {
      cwd: dir,
      encoding: 'utf8',
    })
    expect(res.status).toBe(0)
  })
})
