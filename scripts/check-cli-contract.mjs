#!/usr/bin/env bun

import { spawn } from 'node:child_process'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const ANSI_ESCAPE_RE = /\x1b\[[0-9;]*[A-Za-z]/

/**
 * Spawn a subprocess in its own process group and guarantee the entire group
 * is reaped on completion or timeout (prevents orphaned grandchild leaks).
 */
export function runBounded(cmd, args, { env = process.env, timeoutMs = 5000 } = {}) {
  return new Promise((resolvePromise) => {
    const child = spawn(cmd, args, {
      env,
      detached: true,
      stdio: ['ignore', 'pipe', 'pipe'],
    })

    let stdout = ''
    let stderr = ''
    let timedOut = false

    child.stdout?.on('data', (chunk) => {
      stdout += chunk.toString('utf8')
    })
    child.stderr?.on('data', (chunk) => {
      stderr += chunk.toString('utf8')
    })

    const reapGroup = () => {
      if (child.pid) {
        try {
          process.kill(-child.pid, 'SIGKILL')
        }
        catch {
          // Process group already exited.
        }
      }
    }

    const timer = setTimeout(() => {
      timedOut = true
      reapGroup()
    }, timeoutMs)

    child.on('close', (code, signal) => {
      clearTimeout(timer)
      reapGroup()
      resolvePromise({ code, signal, stdout, stderr, timedOut })
    })
  })
}

/**
 * Verify universal black-box CLI contract invariants against `binCmd` + `baseArgs`.
 */
export async function verifyCliContract(binCmd, baseArgs = []) {
  const results = []
  const check = (name, ok, detail) => {
    results.push({ name, ok, detail })
  }

  // 1) --help exits 0 with non-empty text
  const help = await runBounded(binCmd, [...baseArgs, '--help'])
  const helpText = `${help.stdout}${help.stderr}`
  check('help-flag', help.code === 0 && !help.timedOut && helpText.trim().length > 0, `exit=${help.code}`)

  // 2) --version exits 0 with non-empty text
  const ver = await runBounded(binCmd, [...baseArgs, '--version'])
  const verText = `${ver.stdout}${ver.stderr}`
  check('version-flag', ver.code === 0 && !ver.timedOut && verText.trim().length > 0, `exit=${ver.code}`)

  // 3) Unknown flag exits non-zero without crashing by signal
  const bad = await runBounded(binCmd, [...baseArgs, '--home-definitely-unknown-flag-999'])
  check(
    'unknown-flag-nonzero',
    bad.code !== 0 && bad.signal === null && !bad.timedOut,
    `exit=${bad.code}, signal=${bad.signal}`,
  )

  // 4) NO_COLOR=1 suppresses ANSI color sequences on --help
  const noColor = await runBounded(binCmd, [...baseArgs, '--help'], {
    env: { ...process.env, NO_COLOR: '1' },
  })
  const noColorCombined = `${noColor.stdout}${noColor.stderr}`
  check(
    'no-color-honored',
    noColor.code === 0 && !ANSI_ESCAPE_RE.test(noColorCombined),
    ANSI_ESCAPE_RE.test(noColorCombined) ? 'found ANSI escape under NO_COLOR=1' : 'clean',
  )

  // 5) `--` end-of-flags terminator does not trigger crash/timeout
  const dashDash = await runBounded(binCmd, [...baseArgs, '--', '--not-a-flag'])
  check(
    'double-dash-safe',
    dashDash.signal === null && !dashDash.timedOut,
    `exit=${dashDash.code}, signal=${dashDash.signal}`,
  )

  return results
}

async function runSelfTest() {
  const compliantScript = `
    const args = process.argv.slice(2);
    const noColor = Boolean(process.env.NO_COLOR);
    const prefix = noColor ? '' : '\\x1b[32m';
    const reset = noColor ? '' : '\\x1b[0m';
    if (args.includes('--help') || args.includes('-h')) {
      console.log(prefix + 'Usage: mock-cli [options]' + reset);
      process.exit(0);
    }
    if (args.includes('--version')) {
      console.log('mock-cli 0.1.0');
      process.exit(0);
    }
    if (args[0] === '--') {
      process.exit(0);
    }
    console.error('unknown flag: ' + args[0]);
    process.exit(2);
  `

  const dir = mkdtempSync(join(tmpdir(), 'home-cli-contract-'))
  try {
    const scriptPath = join(dir, 'mock-cli.mjs')
    writeFileSync(scriptPath, compliantScript)
    const okResults = await verifyCliContract(process.execPath, [scriptPath])

    const failed = okResults.filter(r => !r.ok)
    if (failed.length > 0) {
      throw new Error(`Self-test failed: ${JSON.stringify(failed)}`)
    }

    console.log(`check-cli-contract self-test: PASS (${okResults.length} contract checks verified)`)
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
}

async function main() {
  const args = process.argv.slice(2)
  if (args.includes('--self-test')) {
    await runSelfTest()
    return
  }

  const binIdx = args.indexOf('--bin')
  if (binIdx === -1 || !args[binIdx + 1]) {
    console.error('Usage: bun scripts/check-cli-contract.mjs [--self-test | --bin <path>]')
    process.exit(1)
  }

  const binPath = args[binIdx + 1]
  const results = await verifyCliContract(binPath)
  let hasFail = false
  for (const r of results) {
    const tag = r.ok ? 'PASS' : 'FAIL'
    console.log(`[${tag}] ${r.name} (${r.detail})`)
    if (!r.ok) hasFail = true
  }
  if (hasFail) process.exit(1)
}

if (import.meta.main) {
  await main()
}
