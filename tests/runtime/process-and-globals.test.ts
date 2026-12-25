import { expect, test } from 'bun:test'

function run(source: string, input = '') {
  const child = Bun.spawnSync({ cmd: [process.execPath, '-e', source], stdin: Buffer.from(input), stdout: 'pipe', stderr: 'pipe' })
  return { code: child.exitCode, out: child.stdout.toString(), err: child.stderr.toString() }
}

test('execve replaces the process', () => {
  const { code, out } = run('console.log("before"); process.execve("/bin/sh", ["sh", "-c", "echo $0 $FOO; exit 3"], { FOO: "bar" })')
  expect([code, out]).toEqual([3, 'before\nsh bar\n'])
  expect(() => process.execve!('/bin/ls', 5 as never)).toThrow('The "args" argument must be an instance of Array')
})

test('reportError lets the caller finish, then fails the process', () => {
  const { code, out, err } = run('reportError(new Error("reported")); console.log("after")')
  expect([code, out]).toEqual([1, 'after\n'])
  expect(err).toContain('reported')
  expect(run('process.on("uncaughtException", error => console.log("caught", error.message)); reportError(new Error("x"))')).toMatchObject({ code: 0, out: 'caught x\n' })
})

test('prompt, confirm and alert read whole lines', () => {
  expect(run('const a = [prompt("Name?"), prompt("Q", "d"), prompt("none")]; console.log(JSON.stringify(a))', 'abc\r\n\n').out).toBe('Name? Q [d] none ["abc","d",null]\n')
  expect(run('const a = [confirm("ok?"), confirm()]; console.log(JSON.stringify(a))', 'y\nyes\n').out).toBe('ok? [y/N] Confirm [y/N] [true,false]\n')
  expect(run('alert("hey"); console.log(prompt("p"))', 'zz\nk\n').out).toBe('hey [Enter] p k\n')
})

test('finalization callbacks run once at exit', () => {
  const { out } = run(`
    const object = { n: 1 }
    process.finalization.register(object, (each, event) => console.log('exit', each.n, event))
    process.finalization.registerBeforeExit(object, (each, event) => console.log('before', each.n, event))
    const dropped = {}
    process.finalization.register(dropped, () => console.log('no'))
    process.finalization.unregister(dropped)
    console.log('end')`)
  expect(out).toBe('end\nbefore 1 beforeExit\nexit 1 exit\n')
})

test('credentials validate before they change anything', () => {
  expect(() => process.setuid!(1.5)).toThrow('It must be an integer')
  expect(() => process.setgid!('no-such-group')).toThrow('Group identifier does not exist: no-such-group')
  expect(process.setuid!(process.getuid!()) as unknown).toBe(0)
  if (process.getuid!() !== 0) expect(() => process.setuid!(0)).toThrow('setuid() failed: EPERM: Operation not permitted')
})

test('thread CPU time', () => {
  const start = process.threadCpuUsage()
  for (let i = 0; i < 2e6; i++);
  const used = process.threadCpuUsage(start)
  expect(used.user).toBeGreaterThan(0)
  expect(() => process.threadCpuUsage(5 as never)).toThrow('The "prevValue" argument must be of type object')
})

test('globals', () => {
  expect(self).toBe(globalThis)
  expect(navigator.userAgent).toBe(`Bun/${Bun.version}`)
  expect(navigator.hardwareConcurrency).toBeGreaterThan(0)
  const strategy = new ByteLengthQueuingStrategy({ highWaterMark: 3 })
  expect([strategy.highWaterMark, strategy.size!(new Uint8Array(7))]).toEqual([3, 7])
})

test('Bun helpers', () => {
  expect(Bun.randomUUIDv5('www.example.com', 'dns')).toBe('2ed6657d-e927-568b-95e1-2665a8aea6a2')
  expect(Bun.deepMatch({ a: { b: 1 } }, { a: { b: 1, c: 2 }, d: 3 })).toBe(true)
  expect(Bun.deepMatch({ a: { b: 2 } }, { a: { b: 1 } })).toBe(false)
  const start = performance.now()
  Bun.sleepSync(20)
  expect(performance.now() - start).toBeGreaterThanOrEqual(19)
  expect(() => Bun.sleepSync(-1)).toThrow('argument to sleepSync must not be negative, got -1')
})
