// Real end-to-end native compilation & differential parity tests for `home compile` (#1070, #1092, #1095-#1098).
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import test from 'node:test'

const REPO_ROOT = resolve(import.meta.dirname, '../../..')
const HOME_BIN = resolve(REPO_ROOT, 'zig-out/bin/home')

function runCmd(cmd, args, cwd, env = process.env) {
  return spawnSync(cmd, args, {
    cwd,
    env,
    encoding: 'utf8',
    timeout: 60000,
  })
}

function compileAndRunAot(entryPath, outPath, extraFlags = []) {
  const cRes = runCmd(HOME_BIN, ['compile', entryPath, ...extraFlags, '-o', outPath], REPO_ROOT)
  assert.equal(cRes.status, 0, `home compile failed (rc=${cRes.status}):\nstdout=${cRes.stdout}\nstderr=${cRes.stderr}`)
  const rRes = runCmd(outPath, [], REPO_ROOT, { PATH: '' })
  assert.equal(rRes.status, 0, `compiled binary exited ${rRes.status}: stderr=${rRes.stderr}`)
  return { compile: cRes, run: rRes, size: statSync(outPath).size }
}

test('home compile AOT compiles loops, mutable let/i++/+=, bitwise ops, and recursive fib matching Node.js', () => {
  assert.ok(existsSync(HOME_BIN), `unified home binary missing at ${HOME_BIN}`)
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-loops-'))
  try {
    const src = `
function fib(n: number): number {
  if (n <= 1) return n;
  return fib(n - 1) + fib(n - 2);
}

function loopKernel(limit: number): number {
  let sum: number = 0;
  let hash: number = 17;
  for (let i: number = 1; i <= limit; i++) {
    sum += i;
    hash = ((hash << 2) ^ (i * 3)) & 65535;
  }
  let k: number = 5;
  while (k > 0) {
    sum += k;
    k--;
  }
  return sum + hash;
}

console.log(fib(20));
console.log(loopKernel(100));
`
    const tsFile = join(dir, 'loops.ts')
    const outBin = join(dir, 'loops_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { compile, run, size } = compileAndRunAot(tsFile, outBin, ['--trim-report', '--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, `AOT output must match Node byte-for-byte`)
    assert.equal(run.stdout.trim(), '6765\n32497')
    assert.match(compile.stderr + compile.stdout, /eval_vm=stripped/)
    assert.ok(size < 256 * 1024, `expected compact AOT binary < 256 KB, got ${size} bytes`)
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT compiles multi-file ESM imports, closed-world classes with methods, and f64 arithmetic', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-multi-'))
  try {
    writeFileSync(
      join(dir, 'math.ts'),
      `export function usedAdd(a: number, b: number): number {
  return a + b;
}
export function unusedDeadHelper(x: number): number {
  return x * 999;
}
`,
    )
    const entry = join(dir, 'entry.ts')
    writeFileSync(
      entry,
      `import { usedAdd } from "./math";

class Vec2 {
  x: number = 0;
  y: number = 0;
  constructor(x: number, y: number) {
    this.x = x;
    this.y = y;
  }
  sum(): number {
    return usedAdd(this.x, this.y);
  }
}

const v = new Vec2(10, 32);
console.log(v.sum());
const scaled = 1.5 * 4 + 0.5;
console.log(scaled);
`,
    )
    const outBin = join(dir, 'multi_aot')
    const { run } = compileAndRunAot(entry, outBin, ['--no-eval'])
    assert.equal(run.stdout.trim(), '42\n6.5')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile enforces --no-eval, supports --explain=json, --macos-app, and home patch-gui', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-flags-'))
  try {
    const evalFile = join(dir, 'bad_eval.ts')
    writeFileSync(evalFile, 'function f() { return eval("1+1"); }\n')
    const badRes = runCmd(HOME_BIN, ['compile', evalFile, '--no-eval', '-o', join(dir, 'bad_out')], REPO_ROOT)
    assert.notEqual(badRes.status, 0, '--no-eval must fail closed when eval() is reachable')
    assert.match(badRes.stderr + badRes.stdout, /--no-eval/)

    const explainRes = runCmd(HOME_BIN, ['check', '--aot', '--explain=json', evalFile], REPO_ROOT)
    assert.equal(explainRes.status, 0, explainRes.stderr)
    const parsed = JSON.parse((explainRes.stderr || explainRes.stdout).trim())
    assert.equal(parsed.usesEval, true)
    assert.ok(parsed.deopts.some(d => d.code === 'HM9108'))

    const okFile = join(dir, 'ok.ts')
    writeFileSync(okFile, 'console.log(12345);\n')
    const appBase = join(dir, 'DemoApp')
    const appRes = runCmd(HOME_BIN, ['compile', okFile, '--macos-app', '-o', appBase], REPO_ROOT)
    assert.equal(appRes.status, 0, appRes.stderr)
    assert.ok(existsSync(`${appBase}.app/Contents/Info.plist`))
    const appRun = runCmd(`${appBase}.app/Contents/MacOS/DemoApp`, [], dir, { PATH: '' })
    assert.equal(appRun.status, 0, appRun.stderr)
    assert.equal(appRun.stdout.trim(), '12345')

    const pePath = join(dir, 'win.exe')
    const peOff = 0x80
    const peBuf = Buffer.alloc(peOff + 24 + 96)
    peBuf[0] = 0x4D
    peBuf[1] = 0x5A
    peBuf.writeUInt32LE(peOff, 0x3C)
    peBuf[peOff] = 0x50
    peBuf[peOff + 1] = 0x45
    peBuf.writeUInt16LE(0x20B, peOff + 24)
    peBuf.writeUInt16LE(3, peOff + 24 + 68)
    writeFileSync(pePath, peBuf)

    const patchRes = runCmd(HOME_BIN, ['patch-gui', pePath], REPO_ROOT)
    assert.equal(patchRes.status, 0, patchRes.stderr)
    assert.equal(readFileSync(pePath).readUInt16LE(peOff + 24 + 68), 2)
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT compiles Math.* intrinsics, native f64 FMA, packed arrays + NEON sum, object literals, and strings matching Node.js', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-features-'))
  try {
    const src = `
function sumArr(arr: number[]): number {
  let s: number = 0;
  for (let i: number = 0; i < arr.length; i++) {
    s += arr[i];
  }
  return s;
}

function testMathAndObjects(): number {
  const p = { x: 3, y: 4 };
  const h = Math.sqrt(p.x * p.x + p.y * p.y);
  const a = Math.abs(-17) + Math.min(9, 4) + Math.max(2, 8);
  const b = Math.floor(3.9) + Math.ceil(3.1) + Math.trunc(-2.8);
  const c = Math.imul(7, 6) + Math.clz32(16);
  return h + a + b + c;
}

const nums = [10, 20, 30, 40, 50];
nums.push(60);
nums[1] = 25;
console.log(nums.length);
console.log(sumArr(nums));
console.log(testMathAndObjects());
const greeting = "hello " + "aot-" + 42;
console.log(greeting);
console.log(greeting.length);
console.log(typeof greeting);
console.log(typeof nums.length);
`
    const tsFile = join(dir, 'features.ts')
    const outBin = join(dir, 'features_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT compiles break/continue, do-while, switch, ternary, logical ops, arrows, try/catch, tail recursion, and untyped JS', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-ctrl-'))
  try {
    const src = `
function tailSum(n, acc) {
  if (n <= 0) return acc;
  return tailSum(n - 1, acc + n);
}

function ctrlDemo(x) {
  let s = 0;
  let i = 0;
  do {
    i++;
    if (i === 3) continue;
    if (i === 8) break;
    s += i;
  } while (i < 20);

  let sw = 0;
  switch (x) {
    case 1:
      sw = 10;
      break;
    case 2:
      sw = 20;
      break;
    default:
      sw = 99;
      break;
  }

  const dbl = (v) => v * 2;
  const pick = x > 1 ? dbl(sw) : 5;
  const bits = (~0 & 255) + (16 >>> 2) + (!0 ? 1 : 0);
  const logic = (x > 0 && 7) + (0 || 11);

  let caught = 0;
  try {
    throw 42;
  } catch (e) {
    caught = e;
  }
  return s + pick + bits + logic + caught;
}

console.log(tailSum(100, 0));
console.log(ctrlDemo(2));
`
    const jsFile = join(dir, 'ctrl.js')
    const outBin = join(dir, 'ctrl_aot')
    writeFileSync(jsFile, src)

    const nodeOut = runCmd(process.execPath, [jsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(jsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT untyped JS output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on fusion, NaN comparisons, block shadowing, class defaults, templates, for..of, strings, Math.*, closures, and multi-file cache invalidation', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-parity-'))
  try {
    const depFile = join(dir, 'dep.ts')
    const entryFile = join(dir, 'main.ts')
    writeFileSync(depFile, `export function mult(n: number): number {\n  return n * 3;\n}\n`)
    writeFileSync(
      entryFile,
      `import { mult } from "./dep";

class Box {
  val = 10;
  scale = 2.5;
}

function hypotSq(a: number, b: number): number {
  return a * a + b * b;
}

function fact(n: number): number {
  if (n <= 1) return 1;
  return n * fact(n - 1);
}

function apply(cb: any, x: number): number {
  return cb(x);
}

function scopeTest(): number {
  let x = 10;
  {
    let x = 25;
    console.log("inner", x);
  }
  return x;
}

const b = new Box();
const arr = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10];
let total = 0;
for (const v of arr) total += v;
const nan = 0.0 / 0.0;
const nanLt = nan < 1.0 ? 1 : 0;
const nanNeq = nan !== nan ? 1 : 0;
const msg = \`total=\${total}\`;
console.log("hypotSq", hypotSq(3, 4), "fact", fact(8), "box", b.val, b.scale);
console.log("scope", scopeTest(), "nan", nanLt, nanNeq, "bits", (3.7 | 0), 5.5 % 2.0);
console.log("str", msg === "total=55" ? 1 : 0, msg.startsWith("total") ? 1 : 0, msg.slice(0, 5));
console.log("math", 2 ** 3, Math.hypot(3, 4), Math.round(3.5), apply(mult, 14));
`,
    )

    const outBin = join(dir, 'parity_aot')
    const { run: run1 } = compileAndRunAot(entryFile, outBin, ['--no-eval'])
    const expected1 = [
      'hypotSq 25 fact 40320 box 10 2.5',
      'inner 25',
      'scope 10 nan 0 1 bits 3 1.5',
      'str 1 1 total',
      'math 8 5 4 42',
    ].join('\n')
    assert.equal(run1.stdout.trim(), expected1)

    // Editing ONLY the imported module MUST invalidate the .home-cache/aot/ object cache!
    writeFileSync(depFile, `export function mult(n: number): number {\n  return n * 5;\n}\n`)
    const { run: run2 } = compileAndRunAot(entryFile, outBin, ['--no-eval'])
    assert.ok(run2.stdout.includes('math 8 5 4 70'), `expected updated dep output 70, got:\n${run2.stdout}`)
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Wave 2 features (extends/super, BCE, Number/Math, casts, rich string/array methods)', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-wave2-'))
  try {
    const src = `class Animal {
  legs = 4;
  weight: number;
  constructor(w: number) {
    this.weight = w;
  }
  mass(): number {
    return this.weight * 2;
  }
}

class Dog extends Animal {
  bonus = 3;
  constructor(w: number) {
    super(w + 1);
  }
  score(): number {
    return super.mass() + this.legs + this.bonus;
  }
}

function scaleInPlace(a: number[]): number {
  for (let i = 0; i < a.length; i++) {
    a[i] = a[i] * 2 + 1;
  }
  return a.length;
}

const bceArr = [1, 2, 3, 4, 5];
scaleInPlace(bceArr);
const dog = new Dog(10);
let pwr = 3;
pwr **= 2;
let greet = "hi";
greet += "!";
const rawStr = "  Home AOT  ";
const xs = [10, 20, 30, 40];
console.log("bce", bceArr.join(","), (-5) % 2, (-7) % 4, (-16) / 4);
console.log("inherit", dog.legs, dog.weight, dog.mass(), dog.score());
console.log("numPred", Number.isNaN(NaN) ? 1 : 0, Number.isFinite(Infinity) ? 1 : 0, Number.isInteger(5.0) ? 1 : 0, Number.isInteger(5.25) ? 1 : 0);
console.log("math2", Math.fround(1.5), Math.cbrt(27), Math.expm1(0), Math.log1p(0));
console.log("casts", String(42), String(true), Number("  12.5 "), +"3.25", Boolean(0) ? 1 : 0, pwr, greet, "ok=" + true);
console.log("str2", rawStr.trim(), rawStr.trim().toUpperCase(), rawStr.trim().toLowerCase(), rawStr.trim().endsWith("AOT") ? 1 : 0, "ab".repeat(3), "abcdef".substring(4, 1));
console.log("arr2", xs.indexOf(30), xs.indexOf(99), xs.includes(20) ? 1 : 0, xs.slice(1, 3).join("-"));
xs.reverse();
console.log("arrRev", xs.join(","));
`
    const tsFile = join(dir, 'wave2.ts')
    const outBin = join(dir, 'wave2_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'Wave 2 AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Wave 3 features (destructuring, spread, capturing closures, inline array HOFs, parseInt/Float, rich str/arr)', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-wave3-'))
  try {
    const src = `class Profile {
  name = "Alice";
  count = 5;
  tags = [10, 20];
}

function apply(cb: any, x: number): number {
  return cb(x);
}

function makeAdder(k: number) {
  return (x: number) => x + k;
}

const cmd = "st" + "art";
let cmdCode = 0;
switch (cmd) {
  case "stop": cmdCode = 1; break;
  case "start": cmdCode = 42; break;
  default: cmdCode = -1; break;
}

const prof = new Profile();
prof.count++;
prof.tags[1]++;
prof.tags.push(30, 40);
let charsOut = "";
for (const ch of "hi!") charsOut += ch + "-";
const spreadArr = [...[1, 2], 99, ...[3, 4]];
const [d0, d1, ...dRest] = spreadArr;
const { name, count } = prof;
const factor = 7;
const baseArr = [1, 2, 3, 4, 5, 6];
const mapped = baseArr.map((v: number) => (v % 2 === 0 ? v * 10 : v + factor));
const evens = baseArr.filter((v: number) => v % 2 === 0);
const redSum = evens.reduce((acc: number, v: number) => acc + v * 2, 100);
const shArr = [2, 3, 2, 4];
const shifted = shArr.shift();
shArr.unshift(8, 9);
console.log("w3_str", cmdCode, prof.name.toUpperCase(), prof.count, prof.tags.join(","), "abc"[1], "abc".at(-1), charsOut, Boolean("") ? 1 : 0);
console.log("w3_destr", d0, d1, dRest.join(":"), name, count);
console.log("w3_clo", apply((n: number) => n * factor, 6), makeAdder(10)(32), ((v: number) => v * 3)(14));
console.log("w3_hof", mapped.join(","), evens.join(","), redSum, baseArr.find((v: number) => v > 3), baseArr.findIndex((v: number) => v > 3));
console.log("w3_built", shifted, shArr.at(-1), shArr.lastIndexOf(2), shArr.concat([100]).join(","), Array.isArray(shArr) ? 1 : 0);
console.log("w3_more", "a-b-a".replaceAll("a", "Z"), "7".padStart(3, "0"), parseInt("0xff"), parseFloat("-3.25x"), Date.now() > 1700000000000 ? 1 : 0);
`
    const tsFile = join(dir, 'wave3.ts')
    const outBin = join(dir, 'wave3_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'Wave 3 AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Wave 4 features (TS casts, string cmp, ||= &&= ??=, string[] split/sort/splice, Map/Set, JSON.stringify, Math.random, and /regex/.test())', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-wave4-'))
  try {
    const src = `class HitCounter {
  hits = 0;
  bump(v: number): number {
    this.hits++;
    return v;
  }
}
const rawVal: unknown = 123;
const unwrapped = ((rawVal as number)! satisfies number) + 7;
const hc = new HitCounter();
let la = 0;
la ||= hc.bump(10);
la ||= hc.bump(99);
let lb = 5;
lb &&= hc.bump(20);
let lc = 0;
lc &&= hc.bump(77);
let ld = 42;
ld ??= hc.bump(88);

const words = "cherry,apple,banana,apple".split(",");
const firstIdx = words.indexOf("apple");
const lastIdx = words.lastIndexOf("apple");
words.sort();
const upperWords = words.map((w: string) => w.toUpperCase());
const spWords = words.splice(1, 2);

const nums = [40, 5, 100, -3, 12];
nums.sort((a: number, b: number) => a - b);
const spNums = nums.splice(1, 2);

const m = new Map<string, number>();
m.set("one", 10).set("two", 20).set("three", 30);
const delOk = m.delete("two") ? 1 : 0;
const s = new Set<number>();
s.add(100);
s.add(200);
s.add(100);

const rnd = Math.random();
const emailRx = /^[a-z0-9._-]+@[a-z0-9.-]+\\.[a-z]{2,4}$/i;
const wordRx = /\\b(cat|dog|fox)\\s+\\d+\\b/;
const redosRx = /^(a+)+b$/;

console.log("w4_ts", unwrapped, "apple" < "banana" ? 1 : 0, "apple".localeCompare("banana") < 0 ? 1 : 0, la, lb, lc, ld, hc.hits);
console.log("w4_arr", firstIdx, lastIdx, upperWords.join("|"), spWords.join(","), words.join(","), nums.join(","), spNums.join(","));
console.log("w4_map", m.get("one"), m.get("three"), m.size, delOk, m.has("two") ? 1 : 0, s.size, s.has(200) ? 1 : 0);
console.log("w4_json", JSON.stringify(42), JSON.stringify(true), JSON.stringify(NaN), JSON.stringify("a\\n\\"b\\""), JSON.stringify(words), rnd >= 0 && rnd < 1 ? 1 : 0);
console.log("w4_rx", emailRx.test("Chris@Home.org") ? 1 : 0, emailRx.test("bad@a.c") ? 1 : 0, wordRx.test("the fox 99") ? 1 : 0, redosRx.test("aaaaaaaaaaaaaaaaaaaa") ? 1 : 0, emailRx.flags);
`
    const tsFile = join(dir, 'wave4.ts')
    const outBin = join(dir, 'wave4_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'Wave 4 AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Wave 5 features (module globals, typeof, Object utilities, JSON.stringify(obj), ES2023 arrays, Set/Map iter, regex search/replace, toFixed/radix)', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-wave5-'))
  try {
    const src = `let gCounter = 0;
const gMap = new Map<string, number>();
function bumpGlobal(v: number): number {
  gCounter++;
  gMap.set("k_" + gCounter, v);
  return gCounter;
}
bumpGlobal(111);
bumpGlobal(222);

const baseObj = { a: 10, b: 20 };
const tag = "home";
const extObj = { ...baseObj, b: 99, tag, nested: { ok: true, nums: [1, 2] } };
const assignDst = { a: 1, b: 2, c: 3 };
Object.assign(assignDst, baseObj);
let inKeys = "";
for (const k in extObj) inKeys += k + ":";

const imm = [3, 1, 4, 1, 5, 9];
const uniqSet = new Set([5, 2, 5, 8, 2]);
let setSum = 0;
for (const sv of uniqSet) setSum = setSum * 10 + sv;

console.log("w5_glob", gCounter, gMap.get("k_1"), gMap.get("k_2"), Array.from(gMap.keys()).join(","), Array.from(gMap.values()).join(","));
console.log("w5_typeof", typeof 42, typeof "hi", typeof null, typeof undefined, typeof /abc/);
console.log("w5_obj", Object.keys(extObj).join(","), Object.values(baseObj).join(","), assignDst.a, assignDst.b, assignDst.c, "tag" in extObj ? 1 : 0, inKeys);
console.log("w5_json", JSON.stringify(extObj));
console.log("w5_arr", imm.join(","), imm.toReversed().join(","), imm.toSorted((a: number, b: number) => a - b).join(","), imm.toSpliced(1, 3).join(","), imm.with(-1, 99).join(","), imm.findLast((v: number) => v % 2 === 1), imm.findLastIndex((v: number) => v % 2 === 1), [1, 2, 3].reduceRight((acc: number, v: number) => acc * 10 + v, 0), setSum);
console.log("w5_std", String.fromCharCode(72, 105, 33), "ab".concat("cd"), "foo_123_bar".search(/\\d+/), "a12b345c".replace(/\\d+/g, "#"), (3.14159).toFixed(2), (255).toString(16), (-42).toString(2), Math.pow(7, 2), 255 & -8);
`
    const tsFile = join(dir, 'wave5.ts')
    const outBin = join(dir, 'wave5_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'Wave 5 AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Wave 6 features (static members, getters/setters, instanceof, rest params, labels, optional chaining, nested arrays, flat/flatMap, str.match, TypedArrays, TBZ/TBNZ, multi-block inline)', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-wave6-'))
  try {
    const src = `class Rect {
  static created = 0;
  w: number;
  h: number;
  constructor(w: number, h: number) {
    this.w = w;
    this.h = h;
  }
  static make(w: number, h: number): Rect {
    Rect.created++;
    return new Rect(w, h);
  }
  get area(): number {
    return this.w * this.h;
  }
  set width(v: number) {
    this.w = v;
  }
}
class Square extends Rect {
  constructor(s: number) {
    super(s, s);
  }
}
function sumRest(base: number, ...nums: number[]): number {
  let total = base;
  for (const n of nums) total += n;
  return total;
}
function clampVal(x: number, lo: number, hi: number): number {
  if (x < lo) return lo;
  if (x > hi) return hi;
  return x;
}

const r1 = Rect.make(3, 4);
const sq = new Square(5);
const a1 = sq.area;
sq.width = 7;

let lblAcc = 0;
outer: for (let i = 0; i < 4; i++) {
  for (let j = 0; j < 4; j++) {
    if (j === 2) continue outer;
    if (i === 2 && j === 1) break outer;
    lblAcc = lblAcc * 10 + (i + j);
  }
}
const nullAny: any = null;
const mat = [[1, 2], [3, 4, 5]];
const fm = [1, 2, 3].flatMap((x: number) => [x, x * 10]);
const mAll = "x10y205z3".match(/\\d+/g);
const i32a = new Int32Array(4);
i32a[2] = 77;
const f64a = new Float64Array([1.5, 2.5]);
let bitScore = 0;
for (let k = 0; k < 20; k++) {
  if ((k & 1) === 0) bitScore += 1;
  if ((k & 8) !== 0) bitScore += 10;
}

console.log("w6_cls", Rect.created, r1.area, a1, sq.area, sq instanceof Rect ? 1 : 0, r1 instanceof Square ? 1 : 0, [1] instanceof Array ? 1 : 0);
console.log("w6_ctrl", sumRest(10, 1, 2, 3, 4), sumRest(50), lblAcc, r1?.w, nullAny?.x ?? 99);
console.log("w6_arr", mat[1][2], mat.flat().join(","), fm.join(","), mAll ? mAll.join(",") : "", i32a.join(","), f64a.join(","));
console.log("w6_opt", clampVal(-5, 0, 10), clampVal(5, 0, 10), clampVal(25, 0, 10), bitScore);
`
    const tsFile = join(dir, 'wave6.ts')
    const outBin = join(dir, 'wave6_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'Wave 6 AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Wave 7 features (spread call args, for..of [k,v] Map/array, Map/Set.forEach, JSON.parse, Object.is/hasOwn, fill/copyWithin, Unicode, toExponential/toPrecision, if-conv, sign-bit TBZ)', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-wave7-'))
  try {
    const src = `function sumRest(base: number, ...nums: number[]): number {
  let total = base;
  for (const n of nums) total += n;
  return total;
}

const spNums = [42, -7, 19, 88, 3];
const pushDst = [0];
pushDst.push(1, ...[2, 3], 4);

const m = new Map<string, number>();
m.set("a", 10).set("b", 20);
let mapIter = "";
for (const [k, v] of m) mapIter += k + "=" + v + ";";
let feSum = 0;
m.forEach((v: number) => { feSum += v; });
let pairSum = 0;
for (const [pa, pb] of [[10, 1], [20, 2]]) pairSum += pa * 10 + pb;

const parsedNums: number[] = JSON.parse("[10, -2, 35]");
const parsedStrs = JSON.parse("[\\"hi\\",\\"bye\\"]");
const fillArr = [1, 2, 3, 4, 5];
fillArr.fill(9, 1, 4);
const cwArr = [1, 2, 3, 4, 5];
cwArr.copyWithin(0, 3, 5);
const emoji = String.fromCodePoint(65, 0x1F600);
const obj = { a: 7, tag: "ok" };

let signAcc = 0;
for (let si = -3; si <= 3; si++) {
  let pick = 0;
  if (si < 0) { pick = -1; } else { pick = 1; }
  signAcc += pick * (si >= 0 ? 10 : 1);
}

console.log("w7_spread", Math.min(...spNums), Math.max(50, ...spNums), pushDst.join(","), sumRest(100, ...[5, 6], 2), mapIter, feSum, pairSum);
console.log("w7_json", parsedNums.join(","), parsedStrs.join("|"), fillArr.join(","), cwArr.join(","), emoji.codePointAt(1));
console.log("w7_misc", Object.is(NaN, NaN) ? 1 : 0, Object.is(0.0, -0.0) ? 1 : 0, Object.hasOwn(obj, "tag") ? 1 : 0, typeof (void 0), (123456).toExponential(2), (3.14159).toPrecision(4), signAcc);
`
    const tsFile = join(dir, 'wave7.ts')
    const outBin = join(dir, 'wave7_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'Wave 7 AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Wave 8 features (Error classes, ES2025 Set algebra, Map/Set copy ctors, Object.entries/fromEntries, renamed/nested/rest destructuring, regex split, float JSON arrays)', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-wave8-'))
  try {
    const src = `let errName = "";
let errMsg = "";
let errIsa = 0;
try {
  throw new TypeError("bad arg");
} catch (e: any) {
  errName = e.name;
  errMsg = e.message;
  errIsa = (e instanceof Error ? 1 : 0) * 10 + (e instanceof TypeError ? 1 : 0) * 2 + (e instanceof RangeError ? 1 : 0);
}

const setA = new Set([1, 2, 3]);
const setB = new Set([3, 4, 5]);
const setSub = new Set([1, 2]);
const setDisj = new Set([8, 9]);
const initMap = new Map([["x", 11], ["y", 22]]);
const copyMap = new Map(initMap);

const richObj = { a: 10, b: 20, c: 30, inner: { u: 7, v: 8 } };
const { a: renA, inner: { u: inU, v: inV }, missing = 99, ...restRich } = richObj;
let swA = 100;
let swB = 200;
[swA, swB] = [swB, swA];

let oeOut = "";
for (const [ok, ov] of Object.entries({ tag: "hi", count: 5 })) oeOut += ok + ":" + ov + ";";
const fromEnt = Object.fromEntries([["p", 3], ["q", 4]]);
const rxParts = "a1b22c333d".split(/\\d+/);
const limParts = "one,two,three,four".split(",", 2);
const fJson = JSON.parse("[1.5, -2.25, 4.0]");
const bitTest = (10 & ~6) + (10 | ~6) + (10 ^ ~6) + (((10 & 6) !== 0) ? 1 : 0) + (!(3 < 2) ? 10 : 0);

console.log("w8_err_set", errName, errMsg, errIsa, [...setA.union(setB)].join(","), [...setA.intersection(setB)].join(","), [...setA.difference(setB)].join(","), [...setA.symmetricDifference(setB)].join(","), setSub.isSubsetOf(setA) ? 1 : 0, setA.isSupersetOf(setSub) ? 1 : 0, setA.isDisjointFrom(setDisj) ? 1 : 0, copyMap.get("x")! + copyMap.get("y")!);
console.log("w8_dest_rx", renA, inU, inV, missing, restRich.b, restRich.c, swA, swB, oeOut, fromEnt.p + fromEnt.q, rxParts.join("-"), limParts.join("|"), fJson[0] + fJson[1] + fJson[2], Number.isSafeInteger(42) ? 1 : 0, Number.isSafeInteger(1.5) ? 1 : 0, bitTest, Number(" 12.5 "));
`
    const tsFile = join(dir, 'wave8.ts')
    const outBin = join(dir, 'wave8_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'Wave 8 AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Wave 9 features (stable merge sort, splice/toSpliced insertion, URI/base64, Array.from mapFn, Map.groupBy, param/callback destructuring, UBFX/FNMUL)', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-wave9-'))
  try {
    const src = `function sumPair([pa, pb]: number[]): number { return pa + pb; }

const bigSort = Array.from({ length: 20 }, (_: any, idx: number) => 20 - idx);
bigSort.sort((a: number, b: number) => a - b);
const words = ["pear", "fig", "kiwi", "plum", "ape"];
words.sort((a: string, b: string) => a.length - b.length);
const spIns = [1, 2, 3, 4];
const spRemoved = spIns.splice(1, 2, 90, 91, 92);
const toSp = [10, 20, 30].toSpliced(1, 1, 77, 88);
const squares = Array.from({ length: 5 }, (_: any, idx: number) => idx * idx);
const mappedFrom = Array.from([1, 2, 3], (v: number) => v * 10);
const grouped = Map.groupBy([1, 2, 3, 4, 5, 6], (n: number) => (n % 2 === 0 ? "even" : "odd"));
const pairMapped = [[1, 2], [3, 4], [5, 6]].map(([x, y]) => x * 10 + y);
const encUri = encodeURIComponent("a b/c?x=1");
const b64Val = btoa("Home AOT!");
const greenCh = (0x12AB34 >>> 8) & 0xFF;

console.log("w9_std", bigSort[0], bigSort[19], words.join(","), spIns.join(","), spRemoved.join(","), toSp.join(","), squares.join(","), mappedFrom.join(","), grouped.get("even")!.join(","), grouped.get("odd")!.join(","), sumPair([17, 25]), pairMapped.join(","), encUri, decodeURIComponent(encUri), encodeURI("https://x.io/a b"), b64Val, atob(b64Val), greenCh, -(3.5 * 4.0));
`
    const tsFile = join(dir, 'wave9.ts')
    const outBin = join(dir, 'wave9_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'Wave 9 AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Wave 10 features (Date, structuredClone, RegExp.exec, multi-arg concat, str pos args, subarray, getOwnPropertyNames, computed keys, UBFIZ/MNEG/FNMSUB)', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-wave10-'))
  try {
    const src = `function w10Run(x: number, b: number, fa: number, fb: number, fc: number): string {
  const utcMs = Date.UTC(2026, 6, 4, 12, 34, 56, 789);
  const d1 = new Date(utcMs);
  const d2 = new Date("2024-02-29T23:59:59.500Z");
  const parsedLeap = Date.parse("2024-02-29T23:59:59.500Z");
  const orig = { tag: "orig", nums: [1, 2, 3], inner: { v: 10 } };
  const cloned = structuredClone(orig);
  cloned.nums.push(99);
  cloned.inner.v = 777;
  const mOrig = new Map<string, number>([["a", 1], ["b", 2]]);
  const mClone = structuredClone(mOrig);
  mClone.set("c", 3);
  const exM = /[a-z]+\\d+/.exec("123 foo99 bar");
  const catMulti = [1, 2].concat([3, 4], 5, [6], 7);
  const catEmpty = [10, 20].concat();
  const s = "hello world";
  const subArr = new Int32Array([10, 20, 30, 40, 50]).subarray(1, 4);
  const ck = "alpha";
  const dynObj = { [ck]: 10, ["x" + "y"]: 20 };
  const ownNames = Object.getOwnPropertyNames(dynObj);
  const ubfiz = (x & 0xF) << 4;
  const mneg = -(x * b);
  const fnmsub = fa * fb - fc;
  const aff = ((x + 10) === 52 ? 1 : 0) + ((-x) !== -7 ? 2 : 0) + ((x | 0xFF) & 0x0F);
  return [
    d1.toISOString(),
    String(d1.getTime() === utcMs ? 1 : 0),
    String(d1 instanceof Date ? 1 : 0),
    \`\${d1.getUTCFullYear()}-\${d1.getUTCMonth()}-\${d1.getUTCDate()}-\${d1.getUTCDay()}-\${d1.getUTCHours()}-\${d1.getUTCMinutes()}-\${d1.getUTCSeconds()}-\${d1.getUTCMilliseconds()}\`,
    d2.toISOString(),
    String(d2.valueOf() === parsedLeap ? 1 : 0),
    \`\${orig.nums.length}/\${cloned.nums.length}/\${orig.inner.v}/\${cloned.inner.v}/\${mOrig.size}/\${mClone.size}\`,
    exM ? exM[0] : "",
    catMulti.join(","),
    catEmpty.join(","),
    \`\${s.startsWith("world", 6) ? 1 : 0}\${s.startsWith("hello", 1) ? 1 : 0}\${s.endsWith("hello", 5) ? 1 : 0}\${s.endsWith("world", 5) ? 1 : 0}\${s.includes("o", 5) ? 1 : 0}\${s.includes("o", 8) ? 1 : 0}\`,
    \`\${s.indexOf("o", 5)}/\${s.indexOf("o", 8)}/\${"hello".indexOf("e", -3)}\`,
    \`\${subArr[0]},\${subArr[1]},\${subArr[2]}\`,
    \`\${ownNames.join(",")}:\${dynObj.alpha + dynObj.xy}\`,
    \`\${ubfiz}/\${mneg}/\${fnmsub}/\${aff}\`,
  ].join("|");
}
console.log("w10_all", w10Run(42, 3, 3.0, 7.0, 5.0));
`
    const tsFile = join(dir, 'wave10.ts')
    const outBin = join(dir, 'wave10_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'Wave 10 AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on TextEncoder/Decoder, Math.f16round, RegExp.escape, Date UTC setters, entries/keys/values loops, and select/bitwise/SBFX/CINC/CNEG/CINV optimizations', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-std-codegen-'))
  try {
    const src = `function stdBuiltinsAndCodegen(x: number, y: number): string {
  const enc = new TextEncoder();
  const dec = new TextDecoder();
  const bytes = enc.encode("Hi!€");
  const roundTrip = dec.decode(bytes);
  const f16 = Math.f16round(1.337);
  const rxEsc = RegExp.escape("a.b+c? (1)");
  const wf = "ok€".isWellFormed() ? 1 : 0;
  const wfStr = "ok€".toWellFormed();
  const codes = [72, 101, 108, 108, 111];
  const fromSpread = String.fromCharCode(...codes) + ":" + String.fromCodePoint(...[72, 105, 33]);
  const d = new Date(Date.UTC(2026, 6, 4, 12, 34, 56, 789));
  d.setUTCFullYear(2030);
  d.setUTCMonth(0);
  d.setUTCDate(15);
  d.setUTCHours(9);
  d.setUTCMinutes(30);
  d.setUTCSeconds(45);
  d.setUTCMilliseconds(123);
  let entOut = "";
  for (const [idx, val] of ["a", "b", "c"].entries()) entOut += \`\${idx}=\${val};\`;
  let keySum = 0;
  for (const k of [10, 20, 30].keys()) keySum += k;
  let valSum = 0;
  for (const v of [10, 20, 30].values()) valSum += v;
  const mp = new Map<string, number>([["p", 7], ["q", 8]]);
  let mpOut = "";
  for (const [mk, mv] of mp.entries()) mpOut += \`\${mk}:\${mv};\`;
  const selDist = ((y > 0 ? 10 : 20) === 10 ? 1 : 0) + ((y > 0 ? 10 : 20) + 5);
  const bitFac = ((x & 0x0F) | (x & 0xF0)) + (-(x - y));
  const condAlu = (y > 0 ? y + 1 : y) + (y > 0 ? -y : y) + (y < 0 ? y : ~y) + (~(y << 2));
  return [
    \`\${enc instanceof TextEncoder ? 1 : 0}\${dec instanceof TextDecoder ? 1 : 0}\`,
    \`\${bytes.length}:\${roundTrip}\`,
    String(f16),
    rxEsc,
    \`\${wf}:\${wfStr}\`,
    fromSpread,
    d.toISOString(),
    \`\${entOut}\${keySum}/\${valSum}/\${mpOut}\`,
    \`\${selDist}/\${bitFac}/\${condAlu}\`,
  ].join("|");
}
console.log("std_builtins_codegen", stdBuiltinsAndCodegen(0x12A, 5));
`
    const tsFile = join(dir, 'std_codegen.ts')
    const outBin = join(dir, 'std_codegen_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on URL, URLSearchParams, ArrayBuffer/DataView, multi-depth flat, and two\'s-complement/CSINC/FCMP optimizations', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-url-dv-'))
  try {
    const src = `function urlDataViewAndOpt(x: number, y: number, f: number): string {
  const u = new URL("/api/v1?b=2&a=hello+world&a=3#sec", "https://user:pass@example.com:8443/old/page");
  const up = u.searchParams;
  const p = new URLSearchParams("b=2&a=hello+world&a=3");
  p.append("c", "x y");
  p.set("b", "99");
  p.sort();
  const pBefore = \`\${p.size}:\${p.has("a") ? 1 : 0}:\${p.get("a")}:\${p.getAll("a").join(",")}:\${p.toString()}\`;
  p.delete("a");
  const pObj = new URLSearchParams({ k1: "v1", k2: "v2" });
  const buf = new ArrayBuffer(16);
  const dv = new DataView(buf);
  dv.setInt8(0, -42);
  dv.setUint8(1, 200);
  dv.setInt16(2, -1234, false);
  dv.setUint16(4, 0xABCD, true);
  dv.setInt32(6, -100000, true);
  dv.setFloat32(10, 1.5, true);
  const buf2 = new ArrayBuffer(8);
  const dv2 = new DataView(buf2);
  dv2.setFloat64(0, 3.141592653589793, true);
  const deepFlat = [[[1, 2], [3]], [[4, 5]]].flat(2);
  const optVals = ((~x) + 1) + ((-y) - 1) + (x & (x | y)) + ((~x) ^ (~y)) + (x - (x - y)) + (Math.min(x, y) <= x ? 1 : 0);
  const cs2 = (y > 0 ? x : y + 1) + (y < 0 ? -x : y) + (f > 0.0 ? 10 : 20);
  return [
    \`\${u instanceof URL ? 1 : 0}\${p instanceof URLSearchParams ? 1 : 0}\${buf instanceof ArrayBuffer ? 1 : 0}\${dv instanceof DataView ? 1 : 0}\${ArrayBuffer.isView(dv) ? 1 : 0}\`,
    \`\${u.protocol}|\${u.username}|\${u.password}|\${u.hostname}|\${u.port}|\${u.host}|\${u.origin}|\${u.pathname}|\${u.search}|\${u.hash}|\${u.href}|\${up.get("a")}\`,
    \`\${pBefore}|\${p.size}:\${p.toString()}|\${pObj.toString()}\`,
    \`\${buf.byteLength}:\${dv.byteLength}:\${dv.getInt8(0)}:\${dv.getUint8(1)}:\${dv.getInt16(2, false)}:\${dv.getUint16(4, true)}:\${dv.getInt32(6, true)}:\${dv.getFloat32(10, true)}:\${dv2.getFloat64(0, true)}\`,
    deepFlat.join(","),
    \`\${optVals}/\${cs2}\`,
  ].join("##");
}
console.log("url_dataview_opt", urlDataViewAndOpt(42, 7, 2.5));
`
    const tsFile = join(dir, 'url_dv.ts')
    const outBin = join(dir, 'url_dv_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on BigInt, String.raw, materialized Object.entries, crypto.getRandomValues, process.argv/env/hrtime, and codegen optimizations', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-bigint-raw-'))
  try {
    const src = `function bigintRawEntriesAndOpt(x: number, y: number): string {
  const a = 1_000_000n;
  const b = 0xffn;
  const c = BigInt("9007199254740993");
  const d = (a + b) * 2n - 5n;
  const q = 17n / 5n;
  const bw = (1n << 40n) | 0x55n;
  const s8 = BigInt.asIntN(8, 255n);
  const u8 = BigInt.asUintN(8, -1n);
  const dynBits = y + 3;
  const dynS = BigInt.asIntN(dynBits, 250n);
  const rawTag = String.raw\`a\\nb\${y}c\\td\`;
  const rawObj = String.raw({ raw: ["p\\\\n", "q"] }, 9);
  const rawStr = String.raw({ raw: "test" }, 0, 1, 2);
  const ents = Object.entries({ alpha: 10, beta: 25 });
  const [ek1, ev1] = ents[1];
  const rnd = crypto.getRandomValues(new Uint8Array(16));
  let anyNonZero = 0;
  let allByteRange = 1;
  for (let i = 0; i < rnd.length; i++) {
    if (rnd[i] !== 0) anyNonZero = 1;
    if (rnd[i] < 0 || rnd[i] > 255) allByteRange = 0;
  }
  const t0 = process.hrtime.bigint();
  const hrOk = (typeof t0 === "bigint" && t0 > 0n) ? 1 : 0;
  const envOk = ((process.env.PATH ?? "").length > 0 && (process.env["PATH"] ?? "").length > 0 && process.argv.length >= 1) ? 1 : 0;
  const mulFac = (x * 3 + x * 4) + (x * 4 + x) + (x - x * 4) + (y * -7);
  const compBit = (x & ~x) + (x | ~x);
  const cmnSel = (x === -y ? 10 : 11) + (y > 0 ? 42 : -42);
  return [
    \`\${typeof a}:\${(a as unknown) === 1000000 ? 1 : 0}:\${String(d)}:\${String(q)}:\${String(c)}:\${String(bw)}\`,
    \`\${String(s8)}:\${String(u8)}:\${String(dynS)}\`,
    \`\${rawTag}|\${rawObj}|\${rawStr}\`,
    \`\${ents.length}:\${ents[0][0]}=\${ents[0][1]}:\${ek1}=\${ev1}\`,
    \`\${rnd.length}:\${anyNonZero}:\${allByteRange}:\${hrOk}:\${envOk}\`,
    \`\${mulFac}:\${compBit}:\${cmnSel}\`,
  ].join("##");
}
console.log("bigint_raw_entries_opt", bigintRawEntriesAndOpt(12, 5));
console.log(123n, -7n);
`
    const tsFile = join(dir, 'bigint_raw.ts')
    const outBin = join(dir, 'bigint_raw_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on DataView BigInt64, ArrayBuffer.slice, URLSearchParams keys/values, overflow-safe Math.hypot, structuredClone, and UBFX/string opts', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-dv64-ubfx-'))
  try {
    const src = `function dataViewHypotAndOpt(x: number, y: number, s: string): string {
  const ab = new ArrayBuffer(16);
  const dv = new DataView(ab);
  dv.setBigInt64(0, 0x0102030405060708n, false);
  dv.setBigInt64(8, -9876543210123n, true);
  const be64 = dv.getBigInt64(0, false);
  const le64 = dv.getBigInt64(8, true);
  const sl = ab.slice(8, 16);
  const dvSl = new DataView(sl);
  const abCl = structuredClone(ab);
  const dvCl = new DataView(abCl);
  dvCl.setBigInt64(0, 99n, false);
  const p = new URLSearchParams("k1=v1&k2=v2&k1=v3");
  const pKeys = [...p.keys()].join(",");
  const pVals = [...p.values()].join(",");
  const d = new Date(Date.UTC(2026, 0, 15, 12, 0, 0));
  const dCl = structuredClone(d);
  const h0 = Math.hypot();
  const h1 = Math.hypot(-7);
  const h3 = Math.hypot(3, 4, 12);
  const hBig = Math.hypot(1e200, 1e200) > 1e200 && Number.isFinite(Math.hypot(1e200, 1e200)) ? 1 : 0;
  const absV = (x < 0 ? -x : x) + Math.abs(-y);
  const optV = (x * 7 === 0 ? 1 : 0) + (x - (x + y)) + ((x & 0x0F) ^ (x & 0x33)) + ((x ^ 0xF0) & 0x0F);
  const ubfxV = ((x >>> 4) & 0xF) + ((x >> 8) & 0xFF) + Math.max(y, 0) + Math.min(y, 1) + Math.max(-15, -1);
  const strV = \`\${s.endsWith("") ? 1 : 0}:\${s.indexOf(s)}:\${"a" + ("b" + s.slice(0, s.length).toLowerCase().toUpperCase())}\`;
  return [
    \`\${typeof be64}:\${String(be64)}:\${String(le64)}:\${sl.byteLength}:\${String(dvSl.getBigInt64(0, true))}:\${String(dv.getBigInt64(0, false))}:\${String(dvCl.getBigInt64(0, false))}\`,
    \`\${pKeys}|\${pVals}|\${dCl.toISOString()}\`,
    \`\${h0}:\${h1}:\${h3}:\${hBig}:\${(255n).toString(16)}:\${(42).valueOf()}:\${"ok".valueOf()}\`,
    \`\${absV}:\${optV}:\${ubfxV}:\${strV}\`,
  ].join("##");
}
console.log("dv64_hypot_ubfx_opt", dataViewHypotAndOpt(0x1FE, 5, "Home"));
`
    const tsFile = join(dir, 'dv64_ubfx.ts')
    const outBin = join(dir, 'dv64_ubfx_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Error.isError, Set(str), BYTES_PER_ELEMENT, RegExp.toString, Date.toJSON, Array keys/values, substr, and shift-align/bijection/pow2-mul opts', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-error-set-substr-'))
  try {
    const src = `function stdlibAndCodegenOpts(x: number, y: number, fx: number, fy: number, s: string): string {
  const errChecks = \`\${Error.isError(new TypeError("x")) ? 1 : 0}:\${Error.isError(new Error("e")) ? 1 : 0}:\${Error.isError({ a: 1 }) ? 1 : 0}:\${Error.isError(42) ? 1 : 0}\`;
  const setFromStr = new Set("abracadabra");
  const setInfo = \`\${setFromStr.size}:\${[...setFromStr].join("")}\`;
  const bpe = \`\${Uint8Array.BYTES_PER_ELEMENT}:\${Int16Array.BYTES_PER_ELEMENT}:\${Int32Array.BYTES_PER_ELEMENT}:\${Float64Array.BYTES_PER_ELEMENT}:\${BigInt64Array.BYTES_PER_ELEMENT}\`;
  const reStr = (/abc\\d+/gi).toString();
  const dateJson = new Date(Date.UTC(2026, 5, 1, 8, 30, 0)).toJSON();
  const arr = ["p", "q", "r"];
  const arrIter = \`\${[...arr.keys()].join(",")}|\${[...arr.values()].join(",")}\`;
  const sub = \`\${"abcdef".substr(2, 3)}:\${"abcdef".substr(-3, 2)}:\${"abcdef".substr(3)}:\${"abcdef".substr(2, 0)}\`;
  const alignV = ((x >>> 4) << 4) + ((x >> 3) << 3);
  const negV = ((-x) * (-y)) + ((-x) * 5);
  const fnegV = (fx + (-fy)) + ((-fx) * (-fy));
  const bijV = ((~x) < (~y) ? 1 : 0) + (((-x) < (-y)) ? 2 : 0) + ((x + y) === (x + 5) ? 4 : 0) + (((x ^ 0x55) === (y ^ 0x55)) ? 8 : 0);
  const strCse = (s === "hi" ? 1 : 0) + ("hi" === s ? 2 : 0);
  const pow2Mul = (x + y * 8) + (x - y * 16) + (-(y * 4)) + (~(y * 8)) + (x & (y * 4)) + (x < y * 8 ? 1 : 0);
  const imulMinMax = Math.imul(x, y) + Math.min(x, y) + Math.max(x, y);
  return [errChecks, setInfo, bpe, reStr, dateJson, arrIter, sub, \`\${alignV}:\${negV}:\${fnegV}:\${bijV}:\${strCse}:\${pow2Mul}:\${imulMinMax}\`].join("##");
}
console.log("stdlib_codegen_opts", stdlibAndCodegenOpts(0x137, 5, 3.5, 1.5, "hi"));
`
    const tsFile = join(dir, 'error_set_substr_pow2.ts')
    const outBin = join(dir, 'error_set_substr_pow2_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Uint8Array hex/base64, URL.canParse, Map.getOrInsert, RegExp flags, and bitwise/math/shifted codegen opts', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-hex-url-upsert-'))
  try {
    const src = `function hexUrlUpsertAndOpt(x: number, y: number, fx: number, s: string): string {
  const u8a = Uint8Array.fromHex("486f6d65");
  const u8b = Uint8Array.fromBase64("SG9tZQ==");
  const u8c = Uint8Array.fromBase64("SG9tZQ", { alphabet: "base64url" });
  const u8Hex = \`\${u8a.toHex()}:\${u8b.toBase64()}:\${u8c.toBase64({ alphabet: "base64url" })}:\${u8c.toBase64({ alphabet: "base64url", omitPadding: true })}\`;
  const urlOk = \`\${URL.canParse("https://example.com/a") ? 1 : 0}:\${URL.canParse("not-a-url") ? 1 : 0}:\${URL.canParse("/rel", "https://example.com") ? 1 : 0}:\${URL.canParse("https://example.com:99999") ? 1 : 0}\`;
  const mp = new Map([["a", 10]]);
  const m1 = mp.getOrInsert("a", 99);
  const m2 = mp.getOrInsert("b", 42);
  const m3 = mp.getOrInsert("b", 77);
  const rx = /abc/uy;
  const rxFlags = \`\${rx.unicode ? 1 : 0}:\${rx.sticky ? 1 : 0}\`;
  const hdV = (((x & ~y) | y) + ((x | y) + (x & y)) + ((x ^ y) + (x & y)) + ((x | y) - (x & y)));
  const mathOpt = (Math.abs(x) * Math.abs(x)) + Math.min(x, Math.max(x, y)) + Math.floor(Math.ceil(fx)) + Math.pow(fx, -1) + s.indexOf("") + s.slice(y, y).length;
  const armSh = (x & ~(y << 4)) + (((x & (y << 4)) !== 0) ? 1 : 0) + ((x === -(y << 4)) ? 2 : 0) + Math.imul(y, 8);
  return [u8Hex, \`\${urlOk}|\${m1}:\${m2}:\${m3}:\${mp.size}|\${rxFlags}\`, \`\${hdV}:\${mathOpt}:\${armSh}\`].join("##");
}
console.info("hex_url_upsert_opt", hexUrlUpsertAndOpt(0x1FE, 5, 4.0, "Home"));
`
    const tsFile = join(dir, 'hex_url_upsert.ts')
    const outBin = join(dir, 'hex_url_upsert_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Buffer, URL.parse, Map.getOrInsertComputed, Date.toUTCString, VRP intervals, and magic div/mod', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-buf-vrp-magic-'))
  try {
    const src = `function bufUrlUpsertVrpAndMagicDiv(x: number, y: number): string {
  const b1 = Buffer.from("Home€", "utf8");
  const b2 = Buffer.from("486f6d65", "hex");
  const b3 = Buffer.from("SG9tZQ==", "base64");
  const b4 = Buffer.alloc(4, 0x41);
  const bc = Buffer.concat([b2, b4]);
  const bufInfo = \`\${b1.length}:\${Buffer.byteLength("Home€")}:\${b1.toString("utf8")}:\${b2.toString("hex")}:\${b2.toString("base64")}:\${b2.toString("base64url")}:\${b3.toString()}:\${bc.toString()}:\${Buffer.isBuffer(b1) ? 1 : 0}:\${Buffer.isBuffer([1, 2]) ? 1 : 0}\`;
  const uOk = URL.parse("https://example.com:8443/api?x=1");
  const uBad = URL.parse("not-a-url");
  const urlInfo = \`\${uOk !== null ? uOk.host : "none"}:\${uBad === null ? 1 : 0}\`;
  const mp = new Map([["a", 10]]);
  let cbCalls = 0;
  const g1 = mp.getOrInsertComputed("a", (k: string) => { cbCalls = cbCalls + 1; return k.length * 100; });
  const g2 = mp.getOrInsertComputed("hello", (k: string) => { cbCalls = cbCalls + 1; return k.length * 100; });
  const mapInfo = \`\${g1}:\${g2}:\${cbCalls}:\${mp.size}\`;
  const utcStr = new Date(Date.UTC(2026, 5, 1, 8, 30, 5)).toUTCString();
  const sm = x & 7;
  const vrpV = Math.min(sm, 100) + Math.max(sm, -1) + (sm % 10) + ((sm + 1) & 0xFF) + Math.abs(-1 - sm) + ((x % 10) < 10 ? 1 : 0);
  const magicV = (x % 3) + (x % 7) + ((-x) % 7) + (x % 10) + ((x + y) % 100) + ((-100) % 7) + Math.trunc(x / 7) + Math.trunc((-x) / 7) + Math.trunc(x / 10);
  return [bufInfo, urlInfo, mapInfo, utcStr, \`\${vrpV}:\${magicV}\`].join("##");
}
console.log("buf_url_vrp_magic", bufUrlUpsertVrpAndMagicDiv(510, 17));
`
    const tsFile = join(dir, 'buf_url_vrp_magic.ts')
    const outBin = join(dir, 'buf_url_vrp_magic_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Buffer binary read/write/compare, Object.isFrozen/isSealed, mod/neg-mul opts, and shifted-mul/neg-div codegen', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-buf-rw-mod-mul-'))
  try {
    const src = `function bufFreezeModAndMul(x: number, y: number, fa: number, fb: number): string {
  const bw = Buffer.alloc(10, 0);
  const w1 = bw.writeUInt8(200, 0);
  const w2 = bw.writeInt8(-42, 1);
  const w3 = bw.writeUInt16BE(0x1234, 2);
  const w4 = bw.writeInt16LE(-1234, 4);
  const w5 = bw.writeUInt32BE(0x11223344, 6);
  const bRead = \`\${w1}:\${w2}:\${w3}:\${w4}:\${w5}|\${bw.readUInt8(0)}:\${bw.readInt8(1)}:\${bw.readUInt16BE(2)}:\${bw.readInt16LE(4)}:\${bw.readUInt32BE(6)}\`;
  const ba = Buffer.from("abc");
  const bb = Buffer.from("abd");
  const bc = Buffer.from("abc");
  const bCmp = \`\${Buffer.compare(ba, bb)}:\${ba.compare(bc)}:\${ba.equals(bc) ? 1 : 0}:\${ba.equals(bb) ? 1 : 0}\`;
  const o1 = Object.freeze({ k: 1 });
  const o2 = Object.seal({ k: 2 });
  const o3 = { k: 3 };
  const fz = \`\${Object.isFrozen(o1) ? 1 : 0}:\${Object.isSealed(o1) ? 1 : 0}:\${Object.isExtensible(o1) ? 1 : 0}:\${Object.isFrozen(o2) ? 1 : 0}:\${Object.isSealed(o2) ? 1 : 0}:\${Object.isExtensible(o3) ? 1 : 0}:\${Object.isFrozen(42) ? 1 : 0}\`;
  const modOpt = (x % -7) + ((x % 100) % 10) + ((x * 12) % 4) + (-(y * 7)) + ((x + 10) - (x + 3));
  const mulDiv = (y * 10) + (y * 14) + (y * 24) + Math.trunc(x / -7) + Math.trunc(x / -4);
  const fMinCse = Math.min(fa, fb) + Math.min(fb, fa);
  return [bRead, bCmp, fz, \`\${modOpt}:\${mulDiv}:\${fMinCse}\`].join("##");
}
console.log("buf_rw_mod_mul", bufFreezeModAndMul(510, 5, 3.5, 1.25));
`
    const tsFile = join(dir, 'buf_rw_mod_mul.ts')
    const outBin = join(dir, 'buf_rw_mod_mul_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on fs sync I/O, os.*, path.resolve/relative, Buffer float/BigInt64, cmp-combining, and const-index array codegen', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-fs-os-buf64-'))
  try {
    const src = `import fs from "node:fs";
import os from "node:os";
import path from "node:path";

function fsOsBufCmpAndArr(a: number, b: number, fa: number): string {
  const base = ${JSON.stringify(join(dir, 'fsroot'))};
  const sub = path.join(base, "sub");
  fs.mkdirSync(sub, { recursive: true });
  const f1 = path.join(sub, "a.txt");
  const f2 = path.join(sub, "b.txt");
  const f3 = path.join(sub, "c.txt");
  const fb = path.join(sub, "raw.bin");
  fs.writeFileSync(f1, "hello");
  fs.appendFileSync(f1, " world");
  const ex1 = fs.existsSync(f1) ? 1 : 0;
  const s1 = fs.readFileSync(f1, "utf8");
  const s2 = fs.readFileSync(f1, { encoding: "utf8" });
  fs.copyFileSync(f1, f2);
  fs.renameSync(f2, f3);
  const s3 = fs.readFileSync(f3, "utf8");
  fs.writeFileSync(fb, Buffer.from("Home"));
  const rb = fs.readFileSync(fb);
  const binInfo = \`\${Buffer.isBuffer(rb) ? 1 : 0}:\${rb.length}:\${rb.toString("utf8")}\`;
  const entries = fs.readdirSync(sub);
  entries.sort();
  const listStr = entries.join(",");
  fs.unlinkSync(f1);
  fs.unlinkSync(f3);
  fs.unlinkSync(fb);
  const exAfter = fs.existsSync(f1) ? 1 : 0;
  const osInfo = \`\${os.platform().length > 0 ? 1 : 0}:\${os.arch().length > 0 ? 1 : 0}:\${os.EOL.length}:\${os.availableParallelism() >= 1 ? 1 : 0}:\${os.homedir().length > 0 ? 1 : 0}:\${os.tmpdir().length > 0 ? 1 : 0}:\${os.hostname().length > 0 ? 1 : 0}\`;
  const pInfo = \`\${path.resolve("/a/b", "c", "../d")}|\${path.resolve("/a/b", "/x/y")}|\${path.relative("/data/orandea/test/aaa", "/data/orandea/impl/bbb")}|\${path.relative("/a/b", "/a/b")}|\${path.relative("/a/b", "/a/b/c/d")}\`;
  let buf = Buffer.alloc(40, 0);
  const o1 = buf.writeFloatBE(1.5, 0);
  const o2 = buf.writeFloatLE(-2.25, 4);
  const o3 = buf.writeDoubleBE(3.5, 8);
  const o4 = buf.writeDoubleLE(-12.75, 16);
  const o5 = buf.writeBigInt64BE(-1234567890123n, 24);
  const o6 = buf.writeBigInt64LE(9876543210987n, 32);
  const bi1 = buf.readBigInt64BE(24);
  const bi2 = buf.readBigInt64LE(32);
  const bufInfo = \`\${o1}:\${o2}:\${o3}:\${o4}:\${o5}:\${o6}|\${buf.readFloatBE(0)}:\${buf.readFloatLE(4)}:\${buf.readDoubleBE(8)}:\${buf.readDoubleLE(16)}|\${typeof bi1}:\${String(bi1)}:\${String(bi2)}\`;
  const cmpOpt = ((a < b || a === b) ? 1 : 0) + ((a <= b && a >= b) ? 2 : 0) + ((a < 10 && a < 20) ? 4 : 0) + ((a === 5 && a === 6) ? 8 : 0) + (((a | 4) === 0) ? 16 : 0) + (((a & 7) !== 8) ? 32 : 0) + (((a + b) === a) ? 64 : 0) + (((a ^ b) === a) ? 128 : 0);
  const rndOpt = (a > 0 ? Math.floor(fa) : Math.ceil(fa)) + (b === 0 ? Math.trunc(fa) : Math.fround(fa));
  const iarr = [10, 20, 30, 40];
  iarr[2] = 99;
  const farr = [1.5, 2.5, 3.5];
  const arrInfo = \`\${iarr[0]}:\${iarr[2]}:\${iarr[3]}:\${farr[0] + farr[2]}\`;
  return [\`\${ex1}:\${s1}:\${s2}:\${s3}:\${binInfo}:\${listStr}:\${exAfter}\`, osInfo, pInfo, bufInfo, \`\${cmpOpt}:\${rndOpt}:\${arrInfo}\`].join("##");
}
console.log(fsOsBufCmpAndArr(5, 5, 3.75));
console.log(fsOsBufCmpAndArr(7, 0, -2.25));
`
    const tsFile = join(dir, 'fs_os_buf64_cmp.ts')
    const outBin = join(dir, 'fs_os_buf64_cmp_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on fs stat/mkdtemp/rm-recursive, path.parse/format, Array.with, crypto.randomBytes, and bitwise/imul opts', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-stat-parse-with-'))
  try {
    const src = `import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";

function fsStatPathParseWithAndCodegen(x: number, fx: number): string {
  const td = fs.mkdtempSync("/tmp/home_aot_stat_e2e_");
  const nested = path.join(td, "nested");
  const emptyDir = path.join(td, "empty");
  fs.mkdirSync(nested, { recursive: true });
  fs.mkdirSync(emptyDir);
  const fp = path.join(nested, "data.txt");
  fs.writeFileSync(fp, "Hello Home!");
  const stF = fs.statSync(fp);
  const stD = fs.lstatSync(nested);
  const rpOk = fs.realpathSync(fp).endsWith("data.txt") ? 1 : 0;
  fs.rmdirSync(emptyDir);
  const emptyGone = fs.existsSync(emptyDir) ? 0 : 1;
  fs.rmSync(td, { recursive: true });
  const treeGone = fs.existsSync(td) ? 0 : 1;
  const fsInfo = \`\${stF.size}:\${stF.isFile() ? 1 : 0}:\${stF.isDirectory() ? 1 : 0}:\${stF.isSymbolicLink() ? 1 : 0}:\${stF.mtimeMs > 0 ? 1 : 0}|\${stD.isDirectory() ? 1 : 0}:\${stD.isFile() ? 1 : 0}|\${rpOk}:\${emptyGone}:\${treeGone}\`;
  const p1 = path.parse("/home/user/dir/file.txt");
  const p2 = path.parse("/a/b/.hidden");
  const p3 = path.parse("/");
  const pInfo = \`\${p1.root}|\${p1.dir}|\${p1.base}|\${p1.ext}|\${p1.name}|\${p2.base}:\${p2.ext}:\${p2.name}|\${p3.root}:\${p3.dir}:\${p3.base}|\${path.format(p1)}|\${path.format({ root: "/", name: "app", ext: ".ts" })}|\${path.format({ dir: "/opt/bin", base: "run" })}\`;
  const ia = [10, 20, 30];
  const iaW = ia.with(-1, 77).with(0, 5);
  const fa = [1.5, 2.5, 3.5];
  const faW = fa.with(1, 9.25);
  const withInfo = \`\${ia.join(",")}|\${iaW.join(",")}|\${fa.join(",")}|\${faW.join(",")}\`;
  const rb = crypto.randomBytes(16);
  let nonZero = 0;
  for (let i = 0; i < rb.length; i++) { if (rb[i] !== 0) nonZero = 1; }
  const rndInfo = \`\${Buffer.isBuffer(rb) ? 1 : 0}:\${rb.length}:\${rb.toString("hex").length}:\${nonZero}\`;
  const optV = (((x & 16) === 16) ? 1 : 0) + (((x & 32) !== 32) ? 2 : 0) + (((x | 0xF0) & 0x0F) + ((x & 0x0F) | 0xFF)) + (x < 0 ? 0 : x) + (x === 7 ? 7 : x);
  const fOpt = -(fx / 4.0);
  const aluV = ((x + 100000) - 100000) + (x * -10) + (x * -14) + Math.imul(x, 5) + Math.imul(x, -4) + Math.imul(x, -7);
  return [fsInfo, pInfo, withInfo, rndInfo, \`\${optV}:\${fOpt}:\${aluV}\`].join("##");
}
console.log(fsStatPathParseWithAndCodegen(23, 12.0));
console.log(fsStatPathParseWithAndCodegen(-5, -8.0));
`
    const tsFile = join(dir, 'stat_parse_with.ts')
    const outBin = join(dir, 'stat_parse_with_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Buffer swap/copy/write/indexOf, fs symlink/chmod/truncate, os/process sysinfo, and De Morgan/telescoping/VRP opts', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-buf-link-dm-'))
  try {
    const src = `import fs from "node:fs";
import os from "node:os";
import path from "node:path";

function bufFsOsDemorganAndCodegen(a: number, b: number, c: number): string {
  const s16 = Buffer.from([1, 2, 3, 4]).swap16();
  const s32 = Buffer.from([1, 2, 3, 4]).swap32();
  const s64 = Buffer.from([1, 2, 3, 4, 5, 6, 7, 8]).swap64();
  const dst = Buffer.alloc(6, 0x2e);
  const cpN = Buffer.from("abcdef").copy(dst, 1, 2, 5);
  const wr = Buffer.alloc(6, 0x5f);
  const wrN = wr.write("Hi!", 2);
  const hay = Buffer.from("hello world hello");
  const subHex = hay.subarray(0, 5).toString("hex");
  const needle = Buffer.from("world");
  const bufInfo = \`\${s16.toString("hex")}:\${s32.toString("hex")}:\${s64.toString("hex")}|\${cpN}:\${dst.toString("utf8")}:\${wrN}:\${wr.toString("utf8")}|\${hay.indexOf("world")}:\${hay.indexOf("hello", -5)}:\${hay.indexOf(111)}:\${hay.indexOf(needle)}:\${hay.includes("world") ? 1 : 0}:\${hay.includes("xyz") ? 1 : 0}:\${subHex}\`;
  const td = fs.mkdtempSync("/tmp/home_aot_link_e2e_");
  const tf = path.join(td, "target.txt");
  const lf = path.join(td, "sym.txt");
  fs.writeFileSync(tf, "0123456789");
  fs.chmodSync(tf, 420);
  fs.truncateSync(tf, 5);
  const truncStr = fs.readFileSync(tf, "utf8");
  fs.symlinkSync(tf, lf);
  const linkTarget = fs.readlinkSync(lf);
  const isSym = fs.lstatSync(lf).isSymbolicLink() ? 1 : 0;
  const linkBody = fs.readFileSync(lf, "utf8");
  fs.rmSync(td, { recursive: true });
  const fsInfo = \`\${truncStr}:\${isSym}:\${linkTarget === tf ? 1 : 0}:\${linkBody}\`;
  const sysInfo = \`\${os.endianness()}:\${os.type().length > 0 ? 1 : 0}:\${os.totalmem() > 0 ? 1 : 0}:\${process.pid > 0 ? 1 : 0}:\${process.ppid > 0 ? 1 : 0}\`;
  const obj = { x: 42, y: 7 };
  obj.x = 0;
  const dmV = (~((~a) & (~b))) + (~((~a) | 7));
  const teleV = ((a - b) + (b - c)) + ((a ^ b) ^ (b ^ c));
  const vrpSh = (((((a & 7) << 3) | 1) < 100) ? 1 : 0) + (((((a & 7) << 3) | 1) > 0) ? 2 : 0);
  const optInfo = \`\${obj.x}:\${obj.y}:\${dmV}:\${teleV}:\${vrpSh}\`;
  return [bufInfo, fsInfo, sysInfo, optInfo].join("##");
}
console.log(bufFsOsDemorganAndCodegen(25, 13, 6));
console.log(bufFsOsDemorganAndCodegen(-10, 4, 9));
`
    const tsFile = join(dir, 'buf_link_demorgan.ts')
    const outBin = join(dir, 'buf_link_demorgan_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on zlib gzip/deflate/crc32, crypto PBKDF2/HKDF, Buffer lastIndexOf/varInt, string/min-max opts, and zero/imm32 stores', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-zlib-kdf-'))
  try {
    const src = `import zlib from "node:zlib";
import crypto from "node:crypto";

function zlibKdfBufAndOpts(a: number, b: number, sa: string, sb: string): string {
  const payload = Buffer.from("Home AOT native zlib compression round-trip payload! ".repeat(6));
  const gz = zlib.gzipSync(payload);
  const gzOut = zlib.gunzipSync(gz).toString("utf8");
  const df = zlib.deflateSync(payload);
  const dfOut = zlib.inflateSync(df).toString("utf8");
  const dr = zlib.deflateRawSync(payload);
  const drOut = zlib.inflateRawSync(dr).toString("utf8");
  const c1 = zlib.crc32("hello");
  const c2 = zlib.crc32(" world", c1);
  const c3 = zlib.crc32(Buffer.from("hello"));
  const zInfo = \`\${gz.length < payload.length ? 1 : 0}:\${gzOut === payload.toString("utf8") ? 1 : 0}:\${dfOut === payload.toString("utf8") ? 1 : 0}:\${drOut === payload.toString("utf8") ? 1 : 0}|\${c1}:\${c2}:\${c3}\`;

  const pbk = crypto.pbkdf2Sync("password", "salt", 100, 16, "sha256").toString("hex");
  const hk = Buffer.from(crypto.hkdfSync("sha256", "secret", "salt", "info", 16)).toString("hex");
  const kdfInfo = \`\${pbk}:\${hk}\`;

  const raw = Buffer.from([0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc]);
  const abra = Buffer.from("abracadabra");
  const bufNeedle = Buffer.from("bra");
  const bufInfo = \`\${raw.readUIntBE(0, 3)}:\${raw.readIntBE(3, 3)}:\${raw.readUIntLE(0, 3)}:\${raw.readIntLE(3, 3)}|\${abra.lastIndexOf("abra")}:\${abra.lastIndexOf("abra", 6)}:\${abra.lastIndexOf(97)}:\${abra.lastIndexOf(97, 5)}:\${abra.lastIndexOf(bufNeedle)}:\${abra.lastIndexOf("xyz")}\`;

  const oddEq = (a * 3 === b * 3) ? 1 : 0;
  const notSub = (~a) - (~b);
  const negSub = (-a) - (-b);
  const clampA = Math.min(Math.min(a, 100), 50);
  const clampB = Math.min(Math.max(a, 100), 50);
  const clampC = Math.max(Math.max(b, -10), 20);
  const repLen = sa.repeat(3).length + sa.repeat(0).length;
  const catChecks = ((sa + sb).endsWith(sb) ? 1 : 0) + ((sa + sb).indexOf(sa) === 0 ? 2 : 0);
  const arr = [10, 20, 30, 40];
  arr[1] = 0;
  for (let i = 2; i < arr.length; i++) {
    arr[i] = 0;
  }
  const obj = { count: 99, flag: 1 };
  obj.count = 0;
  obj.flag = 42;
  const optInfo = \`\${oddEq}:\${notSub}:\${negSub}:\${clampA}:\${clampB}:\${clampC}:\${repLen}:\${catChecks}:\${arr[0]},\${arr[1]},\${arr[2]},\${arr[3]}:\${obj.count},\${obj.flag}\`;
  return [zInfo, kdfInfo, bufInfo, optInfo].join("##");
}
console.log(zlibKdfBufAndOpts(75, 75, "home", "aot"));
console.log(zlibKdfBufAndOpts(-12, 5, "xy", "z"));
`
    const tsFile = join(dir, 'zlib_kdf_buf.ts')
    const outBin = join(dir, 'zlib_kdf_buf_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on Buffer writeVarInt/byteLength/equals, crypto hash/scryptSync, fs access/utimes, os release/machine/uptime, and distributive/bounds opts', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-scrypt-fs-opts-'))
  try {
    const src = `import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

function scryptBufFsOsAndOpts(a: number, b: number, sa: string, sb: string): string {
  const wb = Buffer.alloc(6);
  const w1 = wb.writeUIntBE(0x123456, 0, 3);
  const w2 = wb.writeIntLE(-4416904, 3, 3);
  const eq1 = wb.equals(Buffer.from("123456789abc", "hex")) ? 1 : 0;
  const cmp1 = Buffer.from("abc").compare(Buffer.from("abd"));
  const bl = \`\${Buffer.byteLength("hi€")}:\${Buffer.byteLength("hi€", "latin1")}:\${Buffer.byteLength("hi€", "utf16le")}:\${Buffer.byteLength("4869", "hex")}:\${Buffer.byteLength("SGk=", "base64")}\`;
  const bufInfo = \`\${w1}:\${w2}:\${wb.toString("hex")}:\${eq1}:\${cmp1}|\${bl}\`;

  const hHex = crypto.hash("sha256", "hello", "hex");
  const hBuf = crypto.hash("sha256", Buffer.from("hello")).toString("hex");
  const sc = crypto.scryptSync("password", "salt", 16, { N: 1024, r: 8, p: 1 }).toString("hex");
  const cryptoInfo = \`\${hHex === hBuf ? 1 : 0}:\${hHex.slice(0, 12)}:\${sc}\`;

  const td = fs.mkdtempSync("/tmp/home_aot_access_utimes_e2e_");
  const tf = path.join(td, "f.txt");
  fs.writeFileSync(tf, "ok");
  fs.accessSync(tf);
  let accessThrew = 0;
  try {
    fs.accessSync(path.join(td, "missing.txt"));
  } catch {
    accessThrew = 1;
  }
  fs.utimesSync(tf, 1700000000, 1700000100);
  const mtimeSec = Math.floor(fs.statSync(tf).mtimeMs / 1000);
  fs.rmSync(td, { recursive: true });
  const fsOsInfo = \`\${accessThrew}:\${mtimeSec}:\${os.release().length > 0 ? 1 : 0}:\${os.machine().length > 0 ? 1 : 0}:\${os.uptime() > 0 ? 1 : 0}\`;

  const xorPair = (a & b) ^ (a | b);
  const distBit = ((a & 3) | (a & 12)) + ((b | 5) & (b | 3)) + ((a & 7) ^ (a & 3));
  const distMul = ((b * 3) + (b * 5)) + ((a * 5) + a) + ((a * 7) - a);
  const idxVrp = (sa.indexOf(sb) >= -1) ? 1 : 0;
  const catEq1 = ((sa + sb) === sa) ? 1 : 0;
  const catEq2 = ((sa + "") === sa) ? 1 : 0;
  const repCheck = (sa.repeat(3).endsWith(sa) ? 1 : 0) + (sa.repeat(2).indexOf(sa) === 0 ? 2 : 0);
  const arr = [10, 20, 30];
  arr[0] = a + b;
  const e0 = arr[0];
  const optInfo = \`\${xorPair}:\${distBit}:\${distMul}:\${idxVrp}:\${catEq1}:\${catEq2}:\${repCheck}:\${e0}\`;
  return [bufInfo, cryptoInfo, fsOsInfo, optInfo].join("##");
}
console.log(scryptBufFsOsAndOpts(19, 7, "home", "aot"));
console.log(scryptBufFsOsAndOpts(-8, 12, "xy", ""));
`
    const tsFile = join(dir, 'scrypt_fs_opts.ts')
    const outBin = join(dir, 'scrypt_fs_opts_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on AEAD ciphers, assert, querystring, os version/loadavg, neg-flip/shift-chain/repeat/endsWith opts, and LDP/imm push', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-aead-assert-'))
  try {
    const src = `import assert from "node:assert";
import crypto from "node:crypto";
import os from "node:os";
import querystring from "node:querystring";

function aeadAssertQsAndOpts(x: number, fa: number, fb: number, s: string): string {
  const key32 = Buffer.from("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", "hex");
  const key16 = Buffer.from("000102030405060708090a0b0c0d0e0f", "hex");
  const iv12 = Buffer.from("a0a1a2a3a4a5a6a7a8a9aaab", "hex");

  const c256 = crypto.createCipheriv("aes-256-gcm", key32, iv12);
  c256.setAAD(Buffer.from("hdr"));
  const ct256 = Buffer.concat([c256.update(Buffer.from("hello aead")), c256.final()]);
  const tag256 = c256.getAuthTag();
  const d256 = crypto.createDecipheriv("aes-256-gcm", key32, iv12);
  d256.setAAD(Buffer.from("hdr"));
  d256.setAuthTag(tag256);
  const pt256 = Buffer.concat([d256.update(ct256), d256.final()]).toString("utf8");

  let tamperedThrew = 0;
  try {
    const bad = crypto.createDecipheriv("aes-256-gcm", key32, iv12);
    bad.setAuthTag(tag256);
    bad.update(ct256);
    bad.final();
  } catch {
    tamperedThrew = 1;
  }

  const c128 = crypto.createCipheriv("aes-128-gcm", key16, iv12);
  const ct128 = Buffer.concat([c128.update(Buffer.from("short")), c128.final()]);
  const tag128 = c128.getAuthTag();

  const cCha = crypto.createCipheriv("chacha20-poly1305", key32, iv12, { authTagLength: 16 });
  cCha.setAAD(Buffer.from("aad"));
  const ctCha = Buffer.concat([cCha.update(Buffer.from("poly1305!")), cCha.final()]);
  const tagCha = cCha.getAuthTag();
  const aeadInfo = \`\${ct256.toString("hex")}:\${tag256.toString("hex")}:\${pt256}:\${tamperedThrew}|\${ct128.toString("hex")}:\${tag128.toString("hex")}|\${ctCha.toString("hex")}:\${tagCha.toString("hex")}\`;

  assert.ok(x !== 0);
  assert.strictEqual(pt256, "hello aead");
  assert.notStrictEqual(x, 0);
  let assertThrew = 0;
  try {
    assert.strictEqual(1, 2);
  } catch {
    assertThrew = 1;
  }
  const qsInfo = \`\${querystring.escape("a b&c=1")}|\${querystring.unescape("a+b%26c%3D1")}\`;
  const sysInfo = \`\${assertThrew}:\${os.version().length > 0 ? 1 : 0}:\${os.loadavg().length}:\${process.hrtime.bigint() > 0n ? 1 : 0}\`;

  const fSub = (-fa) - (-fb);
  const fAdd = (-fa) + fb;
  const shL = (x << 2) << 3;
  const shR = (x >> 1) >> 2;
  const repLen = s.repeat(2).repeat(3).length;
  const sufOk = (s + ".json").endsWith("json") ? 1 : 0;
  const sufNo = (s + ".json").endsWith(".toml") ? 1 : 0;
  const arr = [0, 42, 0];
  arr.push(0);
  arr.push(99);
  const optInfo = \`\${fSub}:\${fAdd}:\${shL}:\${shR}:\${repLen}:\${sufOk}:\${sufNo}:\${arr[0]},\${arr[1]},\${arr[3]},\${arr[4]},\${arr[9] ?? 0}\`;
  return [aeadInfo, qsInfo, sysInfo, optInfo].join("##");
}
console.log(aeadAssertQsAndOpts(16, 2.5, 6.0, "cfg"));
console.log(aeadAssertQsAndOpts(-24, -1.5, 3.5, "ab"));
`
    const tsFile = join(dir, 'aead_assert_opts.ts')
    const outBin = join(dir, 'aead_assert_opts_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on AES-CBC/CTR, Ed25519, util.format/types, neg-fp/shift-mod/range/concat-head opts, and inline NaN-boxing', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-cbc-ed25519-'))
  try {
    const src = `import crypto from "node:crypto";
import util from "node:util";

function cbcCtrEd25519UtilAndBox(x: number, fa: number, fb: number, s: string): string {
  const key32 = Buffer.from("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", "hex");
  const key16 = Buffer.from("000102030405060708090a0b0c0d0e0f", "hex");
  const iv16 = Buffer.from("00112233445566778899aabbccddeeff", "hex");

  const c256 = crypto.createCipheriv("aes-256-cbc", key32, iv16);
  const ct256 = Buffer.concat([c256.update(Buffer.from("hello cbc mode!")), c256.final()]);
  const d256 = crypto.createDecipheriv("aes-256-cbc", key32, iv16);
  const pt256 = Buffer.concat([d256.update(ct256), d256.final()]).toString("utf8");

  const c128 = crypto.createCipheriv("aes-128-cbc", key16, iv16);
  const ct128 = Buffer.concat([c128.update(Buffer.from("0123456789abcdef")), c128.final()]);
  const d128 = crypto.createDecipheriv("aes-128-cbc", key16, iv16);
  const pt128 = Buffer.concat([d128.update(ct128), d128.final()]).toString("utf8");

  const ctr256 = crypto.createCipheriv("aes-256-ctr", key32, iv16);
  const ctrCt = Buffer.concat([ctr256.update(Buffer.from("stream ctr payload 12345")), ctr256.final()]);
  const ctrD = crypto.createDecipheriv("aes-256-ctr", key32, iv16);
  const ctrPt = Buffer.concat([ctrD.update(ctrCt), ctrD.final()]).toString("utf8");

  const ctr128 = crypto.createCipheriv("aes-128-ctr", key16, iv16);
  const ctr128Ct = Buffer.concat([ctr128.update(Buffer.from("ctr128")), ctr128.final()]);

  const kp = crypto.generateKeyPairSync("ed25519");
  const sig = crypto.sign(null, Buffer.from("sign me"), kp.privateKey);
  const vOk = crypto.verify(null, Buffer.from("sign me"), kp.publicKey, sig) ? 1 : 0;
  const vBad = crypto.verify(null, Buffer.from("tampered"), kp.publicKey, sig) ? 1 : 0;
  const cryptoInfo = \`\${ct256.toString("hex")}:\${pt256}|\${ct128.toString("hex")}:\${pt128}|\${ctrCt.toString("hex")}:\${ctrPt}|\${ctr128Ct.toString("hex")}|\${sig.length}:\${vOk}:\${vBad}\`;

  const slowB = Buffer.allocUnsafeSlow(4);
  const fmtS = util.format("hi %s n=%d f=%f %%", "home", 42, 3.5, "extra");
  const uTypes = \`\${util.types.isUint8Array(slowB) ? 1 : 0}:\${util.types.isDate(new Date(0)) ? 1 : 0}:\${util.types.isMap(new Map()) ? 1 : 0}:\${util.types.isSet(new Set()) ? 1 : 0}:\${util.types.isRegExp(/ab/) ? 1 : 0}\`;
  const utilInfo = \`\${fmtS}|\${slowB.length}|\${uTypes}\`;

  const fCmp = ((-fa) < (-fb) ? 1 : 0) + ((-fa) >= (-fb) ? 2 : 0);
  const zMod = ((x << 3) % 8) + ((x * 8) % 4);
  const rCmp = ((x >= 10 && x <= 5) ? 1 : 0) + ((x >= 5 && x <= 5) ? 2 : 0);
  const sOpt = \`\${("prefix:" + s).indexOf("fix")}:\${("prefix:" + s).charCodeAt(0)}:\${s.slice(0, 5).length}\`;
  let boxRes = "";
  try { throw x; } catch (e1) { boxRes += \`\${e1},\`; }
  try { throw (x > 0); } catch (e2) { boxRes += \`\${e2},\`; }
  try { throw (fa + fb); } catch (e3) { boxRes += \`\${e3}\`; }
  const optInfo = \`\${fCmp}:\${zMod}:\${rCmp}:\${sOpt}|\${boxRes}\`;
  return [cryptoInfo, utilInfo, optInfo].join("##");
}
console.log(cbcCtrEd25519UtilAndBox(5, 2.5, 6.0, "hello world"));
console.log(cbcCtrEd25519UtilAndBox(-7, 8.0, 1.5, "ab"));
`
    const tsFile = join(dir, 'cbc_ed25519_util.ts')
    const outBin = join(dir, 'cbc_ed25519_util_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('home compile AOT matches Node.js on X25519 DH, stateful hash/HMAC, Buffer.write encodings, util.stripVTControlCharacters, os.freemem, and inline unbox', () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-compile-x25519-hash-'))
  try {
    const src = `import crypto from "node:crypto";
import util from "node:util";
import os from "node:os";

function x25519StreamHashWriteAndUnbox(x: number, y: number, m: number, fx: number, s: string, t: string): string {
  const alice = crypto.generateKeyPairSync("x25519");
  const { publicKey: bobPub, privateKey: bobPriv } = crypto.generateKeyPairSync("x25519");
  const sAB = crypto.diffieHellman({ privateKey: alice.privateKey, publicKey: bobPub });
  const sBA = crypto.diffieHellman({ privateKey: bobPriv, publicKey: alice.publicKey });
  const dhOk = sAB.length === 32 && sAB.equals(sBA) ? 1 : 0;

  const h = crypto.createHash("sha256");
  h.update("hel");
  h.update(Buffer.from("lo"));
  const hHex = h.digest("hex");

  const hRaw = crypto.createHash("sha256");
  hRaw.update(Buffer.from("hello"));
  const hBuf = hRaw.digest();

  const hm = crypto.createHmac("sha256", Buffer.from("key"));
  hm.update("m");
  hm.update(Buffer.from("sg"));
  const hmHex = hm.digest("hex");

  const wb = Buffer.alloc(6, 0x2e);
  const w1 = wb.write("4869", 1, 4, "hex");
  const w2 = wb.write("SGk=", 3, 2, "base64");
  const u8b = Buffer.alloc(4, 0x5f);
  const w3 = u8b.write("hi\\u20ac", 0, 4, "utf8");

  const stripped = util.stripVTControlCharacters("\\x1b[31mhello\\x1b[0m \\x1b]0;title\\x07world");
  const fmOk = os.freemem() > 0 ? 1 : 0;

  const absZ = (Math.abs(x) === 0 ? 1 : 0) + (Math.abs(fx) < 0.0 ? 2 : 0);
  const dBit = ((x & m) ^ (y & m)) + ((x & m) | (y & m)) + ((x | m) & (y | m));
  const repOpt = \`\${s.repeat(3).charCodeAt(0)}:\${t.repeat(2) === t.repeat(3) ? 1 : 0}\`;

  let ubSum = 0;
  try { throw x; } catch (e: any) { ubSum += (e + 1); }
  try { throw (x !== 0); } catch (e: any) { ubSum += (e ? 10 : 0); }
  try { throw (fx + 1.25); } catch (e: any) { ubSum += Math.trunc(e * 4); }
  return \`\${dhOk}|\${hHex}:\${hBuf.length}:\${hBuf.toString("hex") === hHex ? 1 : 0}|\${hmHex}|\${w1}:\${w2}:\${wb.toString("utf8")}|\${w3}:\${u8b.toString("utf8")}|\${stripped}|\${fmOk}|\${absZ}:\${dBit}:\${repOpt}|\${ubSum}\`;
}
console.log(x25519StreamHashWriteAndUnbox(0, 13, 0x0f, -3.5, "home", "abc"));
console.log(x25519StreamHashWriteAndUnbox(-7, 25, 0x1f, 2.25, "Z", ""));
`
    const tsFile = join(dir, 'x25519_hash_unbox.ts')
    const outBin = join(dir, 'x25519_hash_unbox_aot')
    writeFileSync(tsFile, src)

    const nodeOut = runCmd(process.execPath, [tsFile], dir)
    assert.equal(nodeOut.status, 0, nodeOut.stderr)

    const { run } = compileAndRunAot(tsFile, outBin, ['--no-eval'])
    assert.equal(run.stdout, nodeOut.stdout, 'AOT output must match Node.js byte-for-byte')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
})
