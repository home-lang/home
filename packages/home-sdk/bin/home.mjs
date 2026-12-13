#!/usr/bin/env node
import { spawnSync } from 'node:child_process'
import { resolveHomeBinary } from '../dist/index.js'

try {
  const binary = resolveHomeBinary()
  const result = spawnSync(binary, process.argv.slice(2), { stdio: 'inherit' })
  if (result.error) {
    throw result.error
  }
  process.exit(result.status ?? 1)
}
catch (error) {
  const message = error instanceof Error ? error.message : String(error)
  process.stderr.write(`@home-lang/home: ${message}\n`)
  process.exit(1)
}
