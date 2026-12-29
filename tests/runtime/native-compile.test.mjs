// Native end-to-end coverage for `build --compile` and `--bytecode` (#793).
import assert from 'node:assert/strict'
import { spawn, spawnSync } from 'node:child_process'
import { chmodSync, copyFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'

const REPO_ROOT = resolve(import.meta.dir, '../..')
const HOME_BIN = resolve(REPO_ROOT, 'zig-out/bin/home')

function buildCompiled(args, cwd) {
  const res = spawnSync(HOME_BIN, ['build', ...args], {
    cwd,
    encoding: 'utf8',
    timeout: 30000,
  })
  return res
}

function measureColdStartMs(binPath, runs = 5) {
  const samples = []
  let lastStdout = ''
  for (let i = 0; i < runs; i++) {
    const t0 = performance.now()
    const res = spawnSync(binPath, [], {
      env: { PATH: '' },
      encoding: 'utf8',
      timeout: 15000,
    })
    const dt = performance.now() - t0
    assert.equal(res.status, 0, `compiled binary exited ${res.status}: ${res.stderr}`)
    lastStdout = res.stdout
    samples.push(dt)
  }
  samples.sort((a, b) => a - b)
  const median = samples[Math.floor(samples.length / 2)]
  return { median, samples, stdout: lastStdout }
}

const buildDir = mkdtempSync(join(tmpdir(), 'home-compile-build-'))
const isolatedDir = mkdtempSync(join(tmpdir(), 'home-compile-isolated-'))

try {
  // 1. Compile a standalone TypeScript HTTP server, copy it to an isolated dir with no `home` on PATH,
  //    launch it, and hit it over live HTTP.
  const serverTs = join(buildDir, 'server.ts')
  writeFileSync(
    serverTs,
    `import http from 'node:http';
interface HealthPayload { ok: boolean; path: string; standalone: boolean; }
const server = http.createServer((req: any, res: any) => {
  const payload: HealthPayload = { ok: true, path: String(req.url || '/'), standalone: true };
  res.writeHead(200, { 'content-type': 'application/json' });
  res.end(JSON.stringify(payload));
  if (req.url === '/shutdown') {
    setTimeout(() => server.close(), 10);
  }
});
server.listen(0, '127.0.0.1', () => {
  const addr: any = server.address();
  console.log('READY:' + addr.port);
});
`,
  )

  const builtServer = join(buildDir, 'compiled-http-server')
  const compileRes = buildCompiled(['--compile', serverTs, '--outfile', builtServer], buildDir)
  assert.equal(compileRes.status, 0, `compile failed: ${compileRes.stderr}`)

  // Copy compiled executable to isolated directory and delete build directory completely.
  const isolatedServer = join(isolatedDir, 'standalone-server')
  copyFileSync(builtServer, isolatedServer)
  chmodSync(isolatedServer, 0o755)
  rmSync(buildDir, { recursive: true, force: true })

  // Run with empty PATH (proving zero dependency on `home`, `bun`, or `node` on PATH).
  const child = spawn(isolatedServer, [], {
    cwd: isolatedDir,
    env: { PATH: '' },
    stdio: ['ignore', 'pipe', 'pipe'],
  })

  try {
    const port = await new Promise((resolvePort, rejectPort) => {
      let buf = ''
      let stderrBuf = ''
      const timer = setTimeout(() => rejectPort(new Error(`Server startup timeout. stderr=${stderrBuf}`)), 10000)
      child.stdout.on('data', (chunk) => {
        buf += chunk.toString('utf8')
        const match = /READY:(\d+)/.exec(buf)
        if (match) {
          clearTimeout(timer)
          resolvePort(Number(match[1]))
        }
      })
      child.stderr.on('data', (chunk) => {
        stderrBuf += chunk.toString('utf8')
      })
      child.on('exit', (code) => {
        clearTimeout(timer)
        rejectPort(new Error(`Server exited prematurely with code ${code}. stderr=${stderrBuf}`))
      })
    })

    const res1 = await fetch(`http://127.0.0.1:${port}/health`)
    assert.equal(res1.status, 200)
    const body1 = await res1.json()
    assert.deepEqual(body1, { ok: true, path: '/health', standalone: true })

    const res2 = await fetch(`http://127.0.0.1:${port}/shutdown`)
    assert.equal(res2.status, 200)

    const exitCode = await new Promise((resolveExit) => {
      child.on('exit', code => resolveExit(code))
    })
    assert.equal(exitCode, 0)
  }
  finally {
    try { child.kill('SIGKILL') } catch {}
  }

  // 2. Verify `--compile` vs `--compile --bytecode`:
  //    - HOMEBC01 bytecode section exists only in the `--bytecode` binary
  //    - HOME_TRACE_BYTECODE=1 proves the section is consumed at load time
  //    - `--bytecode` skips TS frontend parsing at startup and measurably reduces cold start
  const benchDir = mkdtempSync(join(tmpdir(), 'home-compile-bc-'))
  try {
    const lines = [
      'interface Pair<A, B> { left: A; right: B; weight: number; }',
      'type Metric = { id: number; tag: string; value: number };',
    ]
    for (let i = 0; i < 400; i++) {
      lines.push(
        `function compute_${i}(a: number, b: number): Pair<number, number> { return { left: a + ${i}, right: b * 2, weight: a + b + ${i} }; }`,
      )
    }
    lines.push('let total: number = 0;')
    lines.push('for (let k: number = 0; k < 20; k++) { total += compute_399(k, k + 1).weight; }')
    lines.push('console.log("BYTECODE_RESULT:" + total);')

    const heavyTs = join(benchDir, 'heavy.ts')
    writeFileSync(heavyTs, `${lines.join('\n')}\n`)

    const srcBin = join(benchDir, 'heavy-src')
    const bcBin = join(benchDir, 'heavy-bc')

    const rSrc = buildCompiled(['--compile', heavyTs, '--outfile', srcBin], benchDir)
    assert.equal(rSrc.status, 0, rSrc.stderr)

    const rBc = buildCompiled(['--compile', '--bytecode', heavyTs, '--outfile', bcBin], benchDir)
    assert.equal(rBc.status, 0, rBc.stderr)

    // Inspect binary tails to verify HOMEBC01 section presence.
    const srcTail = readFileSync(srcBin).subarray(-4096)
    const bcBuf = readFileSync(bcBin)
    assert.equal(srcTail.includes(Buffer.from('HOMESTA1')), true)
    assert.equal(bcBuf.subarray(-65536).includes(Buffer.from('HOMEBC01')), true)
    assert.equal(srcTail.includes(Buffer.from('HOMEBC01')), false)

    // Verify HOMEBC01 section is actually consumed at load time.
    const traceRun = spawnSync(bcBin, [], {
      env: { PATH: '', HOME_TRACE_BYTECODE: '1' },
      encoding: 'utf8',
      timeout: 15000,
    })
    assert.equal(traceRun.status, 0, traceRun.stderr)
    assert.match(traceRun.stderr, /\[home:bytecode\] loaded HOMEBC01 section \(\d+ bytes\)/)
    assert.equal(traceRun.stdout.trim(), 'BYTECODE_RESULT:8380')

    // Measure cold-start speedup (5 runs each).
    const srcBench = measureColdStartMs(srcBin, 5)
    const bcBench = measureColdStartMs(bcBin, 5)
    assert.equal(srcBench.stdout.trim(), 'BYTECODE_RESULT:8380')
    assert.equal(bcBench.stdout.trim(), srcBench.stdout.trim())
    assert.ok(
      bcBench.median < srcBench.median,
      `expected --bytecode median (${bcBench.median.toFixed(2)}ms) < source median (${srcBench.median.toFixed(2)}ms)`,
    )

    // 3. UTF-8 --banner / --footer preservation (mirrors bundler_compile.test.ts).
    const utf8Ts = join(benchDir, 'utf8.ts')
    const utf8Bin = join(benchDir, 'utf8-bin')
    writeFileSync(utf8Ts, 'const x: number = 1;\n')
    const rUtf8 = buildCompiled(
      ['--compile', '--bytecode', '--banner', 'console.log("résumé", "こんにちは");', utf8Ts, '--outfile', utf8Bin],
      benchDir,
    )
    assert.equal(rUtf8.status, 0, rUtf8.stderr)
    const utf8Run = spawnSync(utf8Bin, [], { env: { PATH: '' }, encoding: 'utf8', timeout: 15000 })
    assert.equal(utf8Run.status, 0, utf8Run.stderr)
    assert.equal(utf8Run.stdout, 'résumé こんにちは\n')

    // 4. Top-level await, in the entry and in what it imports, and its failures.
    writeFileSync(join(benchDir, 'late.ts'), `export const word: string = await Promise.resolve('late')\n`)
    const awaitTs = join(benchDir, 'await.ts')
    const awaitBin = join(benchDir, 'await-bin')
    writeFileSync(awaitTs, `import { sep } from 'node:path'
import { word } from './late'
try { console.log(word, sep, await Promise.resolve('works')) }
finally { if (process.argv[2]) await Promise.reject(new Error(process.argv[2])) }
`)
    const rAwait = buildCompiled(['--compile', awaitTs, '--outfile', awaitBin], benchDir)
    assert.equal(rAwait.status, 0, rAwait.stderr)
    const awaitRun = spawnSync(awaitBin, [], { env: { PATH: '' }, encoding: 'utf8', timeout: 15000 })
    assert.equal(awaitRun.stdout, 'late / works\n', awaitRun.stderr)
    assert.equal(awaitRun.status, 0)
    const awaitFail = spawnSync(awaitBin, ['broken on purpose'], { env: { PATH: '' }, encoding: 'utf8', timeout: 15000 })
    assert.notEqual(awaitFail.status, 0)
    assert.match(awaitFail.stderr, /broken on purpose/)

    // 5. Fail closed when `--bytecode` is passed without `--compile`.
    const rBad = buildCompiled(['--bytecode', utf8Ts], benchDir)
    assert.notEqual(rBad.status, 0)
    assert.match(rBad.stderr, /--bytecode.*requires.*--compile/i)

    console.log(
      `NATIVE_COMPILE_OK src_median=${srcBench.median.toFixed(2)}ms bc_median=${bcBench.median.toFixed(2)}ms speedup=${(srcBench.median / bcBench.median).toFixed(2)}x`,
    )
  }
  finally {
    rmSync(benchDir, { recursive: true, force: true })
  }
}
finally {
  rmSync(buildDir, { recursive: true, force: true })
  rmSync(isolatedDir, { recursive: true, force: true })
}
