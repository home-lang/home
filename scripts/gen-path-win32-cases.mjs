#!/usr/bin/env node
// Writes what Node's `path.win32` gives for a set of paths, which the tests of
// packages/runtime/src/aot_rt/path_win32.zig compare with.
//
//   node scripts/gen-path-win32-cases.mjs                 the cases in the repository
//   node scripts/gen-path-win32-cases.mjs --random 200000 out.json
//
// Each case is an array: the function, its arguments and the result.
import { writeFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { win32 } from 'node:path'

// The machine that `TestHost` in path_win32.zig stands for.
process.cwd = () => 'C:\\work\\dir'
Object.defineProperty(process, 'env', { value: { '=D:': 'D:\\other' } })

const cases = []

function add(name, args) {
  let result
  if (['root', 'dir', 'base', 'ext', 'name'].includes(name))
    result = win32.parse(args[0])[name]
  else if (name === 'format')
    result = win32.format({ dir: args[0], root: args[1], base: args[2], name: args[3], ext: args[4] })
  else
    result = win32[name](...args)
  cases.push([name, ...args, String(result)])
}

const single = ['normalize', 'join', 'resolve', 'isAbsolute', 'dirname', 'basename', 'extname', 'root', 'dir', 'base', 'ext', 'name']

function addFixed() {
  const paths = [
    '', '.', '..', '...', '/', '\\', '//', 'a', 'a.b', '.a', 'a.', 'a.b.c', '..a', 'é.ü',
    // Drive letters
    'C:', 'c:', 'C:\\', 'C:/', 'C:\\\\', 'C:a', 'C:.', 'C:..', 'C:..\\a', 'C:\\a', 'C:\\a\\', 'C:/a/b.txt',
    'C:\\a\\..\\..\\b', 'C:\\.a', 'D:a', 'D:', 'E:a', '1:\\a', 'CC:\\a', 'C:\\Programs\\é ü\\x.tar.gz',
    // UNC and device paths
    '\\\\server', '\\\\server\\', '\\\\server\\share', '\\\\server\\share\\', '//server/share/a/../b.txt',
    '\\\\server\\\\share\\\\a', '\\\\server\\share\\..\\..', '\\\\\\server\\share', '\\\\.\\pipe\\x', '\\\\?\\C:\\a\\..\\b',
    '\\\\?\\UNC\\server\\share\\a', '\\\\.\\COM1:', '\\\\?\\COM1:\\x',
    // Mixed separators
    '\\a/b\\c', '/a\\b/', 'a\\b/c.d', 'a//b\\\\c\\/d', './a\\..\\..\\b', '..\\..\\a/', 'a\\.\\b/..', 'a/b/../../..',
    // Colons and reserved names
    'a:b', 'a:', 'x/../C:/y', 'a/../b:', 'NUL', 'nul:', 'CON:a', 'a\\COM1:\\b', 'CON1', 'LPT¹:x',
  ]
  for (const path of paths) {
    for (const name of single) add(name, [path])
  }

  for (const [path, suffix] of [
    ['C:\\a\\b.txt', '.txt'], ['C:/a/b.txt', 'b.txt'], ['C:b.txt', '.txt'], ['a\\b.txt/', '.txt'], ['b.txt', 'b.txt'],
    ['a\\b.txt', '.TXT'], ['a/b/', 'xb'], ['\\\\', 'x'], ['a\\é.ü', '.ü'],
  ]) add('basename', [path, suffix])

  for (const args of [
    ['C:\\a', '..', 'b'], ['C:', 'a'], ['C:\\', 'a'], ['\\\\server', 'share'], ['//server/share', '..', 'a'], ['//', 'server', 'share'],
    ['\\', '\\server', 'share'], ['', '\\\\a', 'b'], ['a/b', '../../..', 'c\\'], ['a', '', 'C:\\b'], ['', ''], ['CON:', '..', 'a/b'],
  ]) add('join', args)

  for (const args of [
    [], ['C:\\a', 'b', '..\\c'], ['C:\\a', 'D:\\b'], ['C:\\a', 'D:b'], ['D:\\a', 'C:b'], ['C:\\a', '\\b'], ['c:\\a', 'C:b'], ['D:', 'a'],
    ['\\\\server\\share', 'a', '..\\..\\b'], ['\\\\server\\share\\x', '/y'], ['C:\\a', '\\\\server\\share\\b', 'c'], ['E:a', '..', '..'],
    ['C:/ignore', 'd:\\a/b\\c/d', '\\e.exe'], ['a', '', 'b/'], ['.', ''],
  ]) add('resolve', args)

  const pairs = [
    'C:\\a\\b', 'C:\\a\\b\\c\\d', 'c:/A/B', 'C:\\a\\bc', 'C:\\', 'C:\\x', 'C:', 'a', '..\\a', '\\a', '', 'D:\\a\\b', 'D:\\', 'D:a', 'E:\\a',
    '\\\\server\\share', '\\\\SERVER\\share\\a', '\\\\server\\other\\a', '\\\\else\\share\\a',
  ]
  for (const from of pairs) {
    for (const to of pairs) add('relative', [from, to])
  }

  for (const args of [
    ['C:\\', 'C:\\', 'a', '', ''], ['C:\\a', 'C:\\', 'b.c', 'x', '.y'], ['', 'C:\\', '', 'a', '.b'], ['C:\\a', '', '', 'a', 'b'],
    ['', '', '', 'a', ''], ['', '', '', '', 'b'], ['a/', '', 'b', '', ''], ['', '', '', '', ''],
  ]) add('format', args)
}

function addRandom(count) {
  const tokens = [
    '/', '\\', '/', '\\', '\\\\', '//', '.', '..', ':', 'C:', 'c:', 'D:', 'E:', 'a', 'A', 'b', 'ab', '.x', 'x.y', '?', ' ',
    'server', 'share', 'CON', 'com1', 'COM¹', 'é', '😀',
  ]
  const pick = list => list[Math.floor(Math.random() * list.length)]
  const path = () => Array.from({ length: Math.floor(Math.random() * 8) }, () => pick(tokens)).join('')
  const names = [...single, 'join', 'resolve', 'relative', 'relative', 'basename', 'format']
  for (let i = 0; i < count; i++) {
    const name = pick(names)
    const counts = { join: 1 + Math.floor(Math.random() * 3), resolve: Math.floor(Math.random() * 4), relative: 2, basename: 1 + Math.floor(Math.random() * 2), format: 5 }
    add(name, Array.from({ length: counts[name] ?? 1 }, path))
  }
}

const random = process.argv[2] === '--random'
if (random) addRandom(Number(process.argv[3]))
else addFixed()
const out = random ? process.argv[4] : fileURLToPath(new URL('../packages/runtime/src/aot_rt/path_win32_cases.json', import.meta.url))
writeFileSync(out, `[\n${cases.map(one => JSON.stringify(one)).join(',\n')}\n]\n`)
console.log(`${cases.length} cases from Node ${process.version}`)
