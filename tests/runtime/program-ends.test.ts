import { describe, expect, test } from 'bun:test'

function run(source: string, args: string[] = ['-']) {
  const { stdout, exitCode } = Bun.spawnSync({ cmd: [process.execPath, ...args], stdin: Buffer.from(source), stderr: 'ignore' })
  return [stdout.toString(), exitCode]
}

describe('a program', () => {
  test('may come from standard input', () => {
    expect(run('import { sep } from "node:path"; const x: number = await Promise.resolve(1); console.log(x, sep, process.argv.slice(1))', ['run', '-', 'a']))
      .toEqual(['1 / [ "-", "a" ]\n', 0])
    expect(run('throw new Error("x")')).toEqual(['', 1])
  })

  test('tells before it ends, as often as there is new work', () => {
    expect(run(`let n = 0
      process.on('beforeExit', code => { console.log('before', code); if (n++ < 2) setTimeout(() => console.log('more'), 1) })
      process.on('exit', code => console.log('exit', code))
      process.exitCode = 3`)).toEqual(['before 3\nmore\nbefore 3\nmore\nbefore 3\nexit 3\n', 3])
  })

  test('does not tell when it is made to end', () => {
    expect(run('process.on("beforeExit", () => console.log("before")); process.on("exit", () => console.log("exit")); process.exit(2)')).toEqual(['exit\n', 2])
  })
})

describe('process.exit()', () => {
  const seen = 'process.on("exit", code => console.log(code, process.exitCode));'
  const codes: [string, string, number][] = [
    ['process.exit()', '0 undefined', 0],
    ['process.exit(2)', '2 2', 2],
    ['process.exit("3")', '3 3', 3],
    ['process.exit(null)', '0 undefined', 0],
    ['process.exit(256)', '0 0', 0],
    ['process.exit(-1)', '255 255', 255],
    ['process.exitCode = 4; process.exit()', '4 4', 4],
    ['process.exitCode = 4; process.exit(0)', '0 0', 0],
    ['process.exitCode = "5"', '5 5', 5],
    ['Promise.resolve().then(() => process.exit(6))', '6 6', 6],
    ['setTimeout(() => process.exit(7), 1)', '7 7', 7],
    ['process.exit("x")', '1 1', 1],
    ['process.exit(1.5)', '1 1', 1],
    ['process.exitCode = {}', '1 1', 1],
    ['throw new Error("x")', '1 1', 1],
  ]
  for (const [source, output, code] of codes)
    test(source, () => expect(run(seen + source)).toEqual([`${output}\n`, code]))

  test('lets its listeners change the code or end at once', () => {
    expect(run('process.on("exit", () => { process.exitCode = 9 }); process.exit(2)')).toEqual(['', 9])
    expect(run('process.on("exit", () => { console.log("a"); process.exit(5) }); process.on("exit", () => console.log("b")); process.exit(2)')).toEqual(['a\n', 5])
    expect(run('process.on("exit", () => { throw new Error("x") }); try { process.exit(2) } catch { console.log("caught") }')).toEqual(['', 1])
    expect(run('process.on("exit", () => { setTimeout(() => console.log("a"), 1); Promise.resolve().then(() => console.log("b")) }); process.exit()')).toEqual(['', 0])
  })
  test('says what is wrong with a code', () => {
    expect(() => process.exit('x' as any)).toThrow('The "code" argument must be of type number. Received type string (\'x\')')
    expect(() => { process.exitCode = 1.5 }).toThrow('The value of "code" is out of range. It must be an integer. Received 1.5')
  })
})

describe('streams', () => {
  test('report an error only where it is read', () => {
    expect(run(`process.on('unhandledRejection', () => console.log('unhandled'))
      const failing = () => new ReadableStream({ pull(controller) { controller.error(new Error('x')) } }, { highWaterMark: 0 })
      const wait = () => new Promise(resolve => setTimeout(resolve, 5))
      await failing().getReader().read().catch(() => console.log('read')); await wait()
      await new Response(failing()).text().catch(() => console.log('text')); await wait()
      await new Response(failing().pipeThrough(new TransformStream())).text().catch(() => console.log('piped')); await wait()`)).toEqual(['read\ntext\npiped\n', 0])
  })
})

describe('toThrow', () => {
  const failing = () => { throw Object.assign(new TypeError('some message'), { code: 'E' }) }
  const fails = (check: () => void) => {
    try { check() }
    catch { return true }
    return false
  }
  test('compares with a matcher', () => {
    expect(failing).toThrow(expect.objectContaining({ code: 'E' }))
    expect(failing).toThrow(expect.any(TypeError))
    expect(failing).not.toThrow(expect.any(RangeError))
    expect(fails(() => expect(failing).toThrow(expect.objectContaining({ code: 'F' })))).toBe(true)
  })
  test('compares the message of an error or object', () => {
    expect(failing).toThrow(new Error('some message'))
    expect(failing).toThrow({ message: 'some message' } as any)
    expect(fails(() => expect(failing).toThrow(new TypeError('some')))).toBe(true)
    expect(failing).toThrow('some')
    expect(failing).toThrow('')
    expect(fails(() => expect(failing).toThrow(null as any))).toBe(true)
  })
})
