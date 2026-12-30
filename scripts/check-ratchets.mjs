#!/usr/bin/env bun

import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs'
import { resolve } from 'node:path'

/**
 * Parse a TSV ratchet specification file into structured rules.
 * Format: metric_name<TAB>max_count<TAB>target_path<TAB>regex_pattern
 */
export function parseRatchetTsv(text, sourceLabel = '<inline>') {
  const rules = []
  const lines = text.split(/\r?\n/)

  for (let i = 0; i < lines.length; i += 1) {
    const raw = lines[i].trim()
    if (!raw || raw.startsWith('#')) continue

    const cols = raw.split('\t')
    if (cols.length < 4) {
      throw new Error(`${sourceLabel}:${i + 1}: expected 4 tab-separated columns`)
    }
    const maxCount = Number.parseInt(cols[1], 10)
    if (!Number.isInteger(maxCount) || maxCount < 0) {
      throw new Error(`${sourceLabel}:${i + 1}: invalid max_count '${cols[1]}'`)
    }

    rules.push({
      metric: cols[0],
      maxCount,
      targetPath: cols[2],
      pattern: new RegExp(cols[3], 'g'),
      sourceLabel,
      line: i + 1,
    })
  }

  return rules
}

function collectFiles(absPath, out) {
  if (!existsSync(absPath)) return
  const st = statSync(absPath)
  if (st.isFile()) {
    out.push(absPath)
    return
  }
  if (!st.isDirectory()) return

  for (const entry of readdirSync(absPath, { withFileTypes: true })) {
    if (entry.name === '.git' || entry.name === 'node_modules' || entry.name === '.zig-cache' || entry.name === 'zig-out') {
      continue
    }
    collectFiles(resolve(absPath, entry.name), out)
  }
}

export function countPatternMatches(rootDir, targetPath, regex) {
  const abs = resolve(rootDir, targetPath)
  const files = []
  collectFiles(abs, files)

  let total = 0
  for (const file of files) {
    const content = readFileSync(file, 'utf8')
    const re = new RegExp(regex.source, regex.flags.includes('g') ? regex.flags : `${regex.flags}g`)
    const matches = content.match(re)
    if (matches) total += matches.length
  }
  return total
}

export function evaluateRatchets(rootDir, rules) {
  const failures = []
  const tightenHints = []

  for (const rule of rules) {
    const observed = countPatternMatches(rootDir, rule.targetPath, rule.pattern)
    if (observed > rule.maxCount) {
      failures.push({ rule, observed })
    }
    else if (observed < rule.maxCount) {
      tightenHints.push({ rule, observed })
    }
  }

  return { failures, tightenHints }
}

function runSelfTest() {
  const sampleTsv = [
    '# comment line',
    'alpha\t2\tREADME.md\tHOME_NONEXISTENT_SENTINEL_XYZ',
    'beta\t0\tREADME.md\tHome',
  ].join('\n')

  const parsed = parseRatchetTsv(sampleTsv, 'self-test.tsv')
  if (parsed.length !== 2) {
    throw new Error(`Expected 2 rules, got ${parsed.length}`)
  }

  const rootDir = resolve(import.meta.dir, '..')
  const { failures, tightenHints } = evaluateRatchets(rootDir, parsed)

  // alpha expects <=2 and finds 0 -> tighten hint
  if (tightenHints.length !== 1 || tightenHints[0].rule.metric !== 'alpha') {
    throw new Error('Expected tighten hint for alpha')
  }
  // beta expects 0 occurrences of "Home" in README.md -> must detect regression
  if (failures.length !== 1 || failures[0].rule.metric !== 'beta') {
    throw new Error('Expected ratchet failure for beta')
  }

  console.log('check-ratchets self-test: PASS')
}

function main() {
  const args = process.argv.slice(2)
  if (args.includes('--self-test')) {
    runSelfTest()
    return
  }

  const rootDir = resolve(import.meta.dir, '..')
  const ratchetDir = resolve(rootDir, 'tools/ratchets')
  if (!existsSync(ratchetDir)) {
    console.error(`Missing ratchets directory: ${ratchetDir}`)
    process.exit(1)
  }

  const tsvFiles = readdirSync(ratchetDir)
    .filter(name => name.endsWith('.tsv'))
    .sort()

  const allRules = []
  for (const name of tsvFiles) {
    const abs = resolve(ratchetDir, name)
    const rules = parseRatchetTsv(readFileSync(abs, 'utf8'), `tools/ratchets/${name}`)
    allRules.push(...rules)
  }

  const { failures, tightenHints } = evaluateRatchets(rootDir, allRules)

  for (const hint of tightenHints) {
    console.log(
      `[tighten] ${hint.rule.metric}: observed ${hint.observed} < baseline ${hint.rule.maxCount} (${hint.rule.sourceLabel}:${hint.rule.line})`,
    )
  }

  if (failures.length > 0) {
    for (const f of failures) {
      console.error(
        `[RATCHET FAIL] ${f.rule.metric}: observed ${f.observed} > max ${f.rule.maxCount} (${f.rule.targetPath})`,
      )
    }
    process.exit(1)
  }

  console.log(`check-ratchets: PASS (${allRules.length} metric(s) verified across ${tsvFiles.length} TSV file(s))`)
}

if (import.meta.main) {
  main()
}
