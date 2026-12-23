import { describe, expect, test } from 'bun:test'
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix))
}

describe('home build CLI multi-file bundling and --compile standalone bundling', () => {
  test('bundles multi-entry TypeScript projects with --outdir, --splitting, and --minify', async () => {
    const dir = makeTempDir('home-build-cli-multi-')
    try {
      fs.mkdirSync(path.join(dir, 'src'), { recursive: true })
      fs.mkdirSync(path.join(dir, 'bin'), { recursive: true })
      fs.writeFileSync(path.join(dir, 'src/shared.ts'), 'export const TAG: string = "cli-ok";\n')
      fs.writeFileSync(path.join(dir, 'src/index.ts'), 'import { TAG } from "./shared";\nexport const getTag = () => TAG;\n')
      fs.writeFileSync(path.join(dir, 'bin/cli.ts'), 'import { TAG } from "../src/shared";\nexport const runCli = () => `run:${TAG}`;\n')

      const res = spawnSync(
        process.execPath,
        ['build', 'src/index.ts', 'bin/cli.ts', '--outdir', './dist', '--splitting', '--minify', '--target', 'bun'],
        { cwd: dir, encoding: 'utf8' },
      )
      expect(res.status).toBe(0)
      expect(fs.existsSync(path.join(dir, 'dist/src/index.js'))).toBe(true)
      expect(fs.existsSync(path.join(dir, 'dist/bin/cli.js'))).toBe(true)

      const idxMod = await import(path.join(dir, 'dist/src/index.js'))
      const cliMod = await import(path.join(dir, 'dist/bin/cli.js'))
      expect(idxMod.getTag()).toBe('cli-ok')
      expect(cliMod.runCli()).toBe('run:cli-ok')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('compiles multi-file CLI entrypoint into standalone executable and rejects cross-OS targets honestly', () => {
    const srcDir = makeTempDir('home-build-compile-src-')
    const runDir = makeTempDir('home-build-compile-run-')
    try {
      fs.mkdirSync(path.join(srcDir, 'src'), { recursive: true })
      fs.mkdirSync(path.join(srcDir, 'bin'), { recursive: true })
      fs.writeFileSync(
        path.join(srcDir, 'src/lib.ts'),
        'import path from "node:path";\nexport function formatArg(a: string): string { return path.basename(a).toUpperCase(); }\n',
      )
      fs.writeFileSync(
        path.join(srcDir, 'bin/cli.ts'),
        '#!/usr/bin/env bun\nimport { formatArg } from "../src/lib";\nconsole.log("STANDALONE:" + formatArg(process.argv[2] || "none"));\n',
      )

      const outBin = path.join(runDir, 'mytool')
      const buildRes = spawnSync(
        process.execPath,
        ['build', './bin/cli.ts', '--compile', '--minify', '--outfile', outBin],
        { cwd: srcDir, encoding: 'utf8' },
      )
      expect(buildRes.status).toBe(0)
      expect(fs.existsSync(outBin)).toBe(true)

      // Delete original source tree BEFORE running compiled binary to prove it is genuinely self-contained
      fs.rmSync(srcDir, { recursive: true, force: true })

      const execRes = spawnSync(outBin, ['/some/dir/hello.ts'], { cwd: runDir, encoding: 'utf8' })
      expect(execRes.status).toBe(0)
      expect(execRes.stdout.trim()).toBe('STANDALONE:HELLO.TS')

      // Cross-OS target must fail honestly rather than writing a host binary under a foreign target name
      const dummySrc = path.join(runDir, 'dummy.ts')
      fs.writeFileSync(dummySrc, 'console.log("hi");\n')
      const foreignTarget = process.platform === 'win32' ? 'bun-linux-x64' : 'bun-windows-x64'
      const crossRes = spawnSync(
        process.execPath,
        ['build', dummySrc, '--compile', `--target=${foreignTarget}`, '--outfile', path.join(runDir, 'foreign-bin')],
        { cwd: runDir, encoding: 'utf8' },
      )
      expect(crossRes.status).not.toBe(0)
      expect(fs.existsSync(path.join(runDir, 'foreign-bin'))).toBe(false)
    } finally {
      fs.rmSync(srcDir, { recursive: true, force: true })
      fs.rmSync(runDir, { recursive: true, force: true })
    }
  })
})
