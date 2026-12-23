#!/usr/bin/env bun
// Report whether GitHub Actions is still executing for this repository.
//
// A silent outage (Actions disabled at the repository/organization level, or
// hosted-runner minutes exhausted) produces no failing run at all, so nothing
// ever turns red. This check looks at the evidence directly: when did the most
// recent workflow run on the default branch start, and how many commits have
// landed on that branch since then? See home-lang/home#753.
//
// Usage:
//   bun scripts/check-ci-liveness.mjs [--max-age-days N] [--repo owner/name]
//                                     [--branch main] [--warn-only]
//
// Exit codes: 0 = live (or --warn-only), 1 = stale, 2 = could not determine.
// Requires an authenticated `gh` CLI on PATH.

import { execFileSync } from 'node:child_process'
import process from 'node:process'

function parseArgs(argv) {
  const options = { maxAgeDays: 7, repo: 'home-lang/home', branch: 'main', warnOnly: false }
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]
    if (arg === '--warn-only') {
      options.warnOnly = true
    }
    else if (arg === '--max-age-days') {
      options.maxAgeDays = Number(argv[++i])
    }
    else if (arg === '--repo') {
      options.repo = argv[++i]
    }
    else if (arg === '--branch') {
      options.branch = argv[++i]
    }
    else {
      throw new Error(`unknown argument: ${arg}`)
    }
  }
  if (!Number.isFinite(options.maxAgeDays) || options.maxAgeDays <= 0)
    throw new Error('--max-age-days must be a positive number')
  return options
}

function gh(path) {
  const out = execFileSync('gh', ['api', path], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })
  return JSON.parse(out)
}

function main() {
  const options = parseArgs(process.argv.slice(2))
  const fail = code => process.exit(options.warnOnly ? 0 : code)

  let latestRun
  let commitsSince
  try {
    const runs = gh(`repos/${options.repo}/actions/runs?branch=${encodeURIComponent(options.branch)}&per_page=1`)
    latestRun = runs.workflow_runs?.[0] ?? null
    const since = latestRun ? `&since=${encodeURIComponent(latestRun.created_at)}` : ''
    const commits = gh(`repos/${options.repo}/commits?sha=${encodeURIComponent(options.branch)}&per_page=100${since}`)
    commitsSince = Array.isArray(commits) ? commits.length : 0
  }
  catch (error) {
    console.error(`ci-liveness: could not query GitHub: ${error.stderr?.toString().trim() || error.message}`)
    fail(2)
    return
  }

  if (!latestRun) {
    console.error(`ci-liveness: STALE — ${options.repo} has no workflow runs on ${options.branch}.`)
    fail(1)
    return
  }

  const ageDays = (Date.now() - Date.parse(latestRun.created_at)) / 86_400_000
  const commitLabel = commitsSince >= 100 ? '100+' : String(commitsSince)
  const summary = `latest run on ${options.branch}: "${latestRun.name}" ${latestRun.created_at} `
    + `(${ageDays.toFixed(1)} days ago, ${latestRun.conclusion ?? latestRun.status}); `
    + `${commitLabel} commit(s) on ${options.branch} since then`

  if (ageDays > options.maxAgeDays && commitsSince > 0) {
    console.error(`ci-liveness: STALE — ${summary}.`)
    console.error('ci-liveness: pushes are not producing workflow runs. Check Settings → Actions → General,')
    console.error('ci-liveness: the organization Actions policy, and the Actions billing/spending limit (#753).')
    fail(1)
    return
  }

  console.log(`ci-liveness: ok — ${summary}.`)
}

main()
