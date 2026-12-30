// A packaged app is the `home` binary at `X.app/Contents/MacOS/X` (or beside a
// `resources` folder) with a launcher bundle, or with the script appended to it.
// These paths load a different profile than `home run`, so each check here runs
// through the real layouts.
import assert from 'node:assert/strict'
import { spawn, spawnSync } from 'node:child_process'
import { chmodSync, copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { afterAll, describe, test } from 'bun:test'

const REPO_ROOT = resolve(import.meta.dir, '../..')
const HOME_BIN = process.env.HOME_BIN || resolve(REPO_ROOT, 'zig-out/bin/home')
const root = mkdtempSync(join(tmpdir(), 'home-packaged-app-'))
const isMac = process.platform === 'darwin'
let count = 0

afterAll(() => rmSync(root, { recursive: true, force: true }))

function crc32(bytes) {
  let crc = ~0
  for (const byte of bytes) {
    crc ^= byte
    for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ (crc & 1 ? 0xEDB88320 : 0)
  }
  return ~crc >>> 0
}

function placeBinary(exe) {
  mkdirSync(dirname(exe), { recursive: true })
  copyFileSync(HOME_BIN, exe)
  chmodSync(exe, 0o755)
  return exe
}

const layouts = {
  // `X.app/Contents/MacOS/X` + `Contents/Resources`, or the flat layout elsewhere.
  bundle(source, name = 'Demo') {
    const dir = join(root, `bundle-${count++}`)
    const exe = placeBinary(isMac ? join(dir, `${name}.app/Contents/MacOS`, name) : join(dir, name))
    if (source !== null) {
      const resources = isMac ? join(dirname(exe), '../Resources') : join(dir, 'resources')
      mkdirSync(resources, { recursive: true })
      writeFileSync(join(resources, 'launcher.bundle.js'), source)
    }
    return exe
  },
  flat(source, name = 'Demo') {
    const exe = placeBinary(join(root, `flat-${count++}`, name))
    mkdirSync(join(dirname(exe), 'resources'))
    if (source !== null) writeFileSync(join(dirname(exe), 'resources/launcher.bundle.js'), source)
    return exe
  },
  trailer(source, name = 'Demo') {
    const exe = placeBinary(join(root, `trailer-${count++}`, name))
    const payload = Buffer.from(source)
    const trailer = Buffer.alloc(20)
    trailer.writeBigUInt64LE(BigInt(payload.length), 0)
    trailer.writeUInt32LE(crc32(payload), 8)
    trailer.write('HOMEAPP1', 12, 'ascii')
    writeFileSync(exe, Buffer.concat([readFileSync(HOME_BIN), payload, trailer]), { mode: 0o755 })
    return exe
  },
}

function run(exe, args = [], env = {}) {
  const res = spawnSync(exe, args, { encoding: 'utf8', input: '', timeout: 20000, env: { ...process.env, ...env } })
  return { status: res.status, signal: res.signal, stdout: res.stdout, stderr: res.stderr }
}

function runOk(exe, args, env) {
  const res = run(exe, args, env)
  assert.equal(res.status, 0, `exit ${res.status} ${res.signal}\n${res.stdout}\n${res.stderr}`)
  return res.stdout
}

/** Peak footprint in MB, stopping the app as soon as it passes `limit`. */
const socketScript = `(async () => {
  const req = globalThis.__home_require
  const net = req('node:net'), dgram = req('node:dgram'), cluster = req('node:cluster')
  for (const name of ['connect', 'createConnection', 'createServer', 'Socket', 'Server'])
    if (typeof net[name] !== 'function') throw new Error('net.' + name + ' is ' + typeof net[name])
  if (cluster.isPrimary !== true) throw new Error('node:cluster')

  const echo = net.createServer(socket => socket.on('data', data => socket.end('echo:' + data)))
  await new Promise(done => echo.listen(0, '127.0.0.1', done))
  const viaNet = await new Promise((done, fail) => {
    let text = ''
    const client = net.createConnection({ port: echo.address().port, host: '127.0.0.1' }, () => client.write('net'))
    client.on('data', data => text += data).on('end', () => done(text)).on('error', fail)
  })
  if (viaNet !== 'echo:net') throw new Error('net round trip: ' + viaNet)
  const viaBun = await new Promise((done, fail) => {
    let text = ''
    Bun.connect({ hostname: '127.0.0.1', port: echo.address().port, socket: {
      open(socket) { socket.write('bun') }, data(_, data) { text += data }, end() { done(text) }, error(_, e) { fail(e) },
    } }).catch(fail)
  })
  if (viaBun !== 'echo:bun') throw new Error('Bun.connect round trip: ' + viaBun)
  echo.close()

  // The app host used to leave a port probe here that never accepted anyone.
  const listener = Bun.listen({ hostname: '127.0.0.1', port: 0, socket: { data(socket, data) { socket.end('listen:' + data) } } })
  const viaListen = await new Promise((done, fail) => {
    let text = ''
    const client = net.connect(listener.port, '127.0.0.1', () => client.write('hi'))
    client.on('data', data => text += data).on('end', () => done(text)).on('error', fail)
  })
  listener.stop(true)
  if (viaListen !== 'listen:hi') throw new Error('Bun.listen round trip: ' + viaListen)

  const udp = dgram.createSocket('udp4')
  if (!(udp instanceof dgram.Socket)) throw new Error('dgram.Socket')
  await new Promise(done => udp.bind(0, '127.0.0.1', done))
  const sender = await Bun.udpSocket({ hostname: '127.0.0.1' })
  const datagram = new Promise(done => udp.once('message', message => done(String(message))))
  sender.send('packet', udp.address().port, '127.0.0.1')
  if (await datagram !== 'packet') throw new Error('udp round trip')
  sender.close(); udp.close()
  console.log('SOCKETS_OK')
  process.exit(0)
})().catch(e => { console.error(e && e.stack || e); process.exit(1) })`

describe('packaged apps', () => {
  for (const layout of ['bundle', 'flat', 'trailer']) {
    test(`${layout}: TCP, UDP and Bun sockets work`, () => {
      assert.equal(runOk(layouts[layout](socketScript)).trim(), 'SOCKETS_OK')
    }, 30000)
  }

  test('the app runtime smoke test passes in the app layout', () => {
    const smoke = readFileSync(join(REPO_ROOT, 'packages/runtime/test/home_app_smoke.js'), 'utf8')
    assert.match(runOk(layouts.bundle(smoke)), /HOME APP RUNTIME SMOKE OK/)
  }, 60000)

  test('streaming a file that cannot be read fails instead of never ending', () => {
    const script = `(async () => {
      for (const [target, code] of [['/nonexistent/home-packaged-app', 'ENOENT'], ['/', 'EISDIR']]) {
        let chunks = 0
        try {
          for await (const _ of Bun.file(target).stream()) if (++chunks > 3) break
          console.log(target, 'no error after', chunks)
        }
        catch (error) { console.log(error.code === code ? 'ok' : error.code) }
        const reader = Bun.file(target).stream().getReader()
        for (let i = 0; i < 2; i++) console.log(await reader.read().then(r => JSON.stringify(r), e => e.code === code ? 'ok' : e.code))
        try {
          for await (const _ of globalThis.__home_require('node:fs').createReadStream(target)) if (++chunks > 3) break
          console.log(target, 'no read stream error')
        }
        catch (error) { console.log(error.code === code ? 'ok' : error.code) }
      }
      process.exit(0)
    })()`
    assert.equal(runOk(layouts.bundle(script)).trim(), Array.from({ length: 8 }).fill('ok').join('\n'))
  }, 30000)

  test('releasing a stream reader is not an unhandled rejection', () => {
    const script = `(async () => {
      const stream = () => new ReadableStream({ start(c) { c.enqueue('a'); c.enqueue('b'); c.close() } })
      const parts = []
      for await (const part of stream()) parts.push(part)
      const drained = stream().getReader()
      while (!(await drained.read()).done);
      const open = new ReadableStream({}).getReader()
      for (const reader of [drained, open]) {
        reader.releaseLock()
        await new Promise(done => setTimeout(done, 10))
        console.log(await reader.closed.then(() => 'resolved', e => e.name))
      }
      console.log(parts.join(''))
      process.exit(0)
    })()`
    assert.equal(runOk(layouts.bundle(script)), 'TypeError\nTypeError\nab\n')
  }, 30000)

  test('a long-running app frees garbage without being asked to', () => {
    // The event loop collects at most every five seconds, so this takes longer.
    const script = `const refs = []
      const deadline = Date.now() + 20000
      const step = () => {
        const object = { list: [refs.length] }
        if (refs.length < 100) refs.push(new WeakRef(object))
        else if (refs.every(ref => ref.deref() === undefined)) { console.log('FREED'); process.exit(0) }
        if (Date.now() < deadline) setTimeout(step, 1)
        else { console.log('KEPT ' + refs.filter(ref => ref.deref()).length); process.exit(1) }
      }
      step()`
    assert.equal(runOk(layouts.bundle(script)), 'FREED\n')
  }, 30000)

  test('a missing bundle is an error, not a REPL that exits 0', () => {
    const broken = [layouts.bundle(null), layouts.flat(null), layouts.bundle(null, 'home')]
    if (!isMac) broken.pop()
    for (const exe of broken) {
      for (const args of [[], ['agent'], ['--version']]) {
        if (exe.endsWith('home') && args.length) continue
        const res = run(exe, args)
        assert.equal(res.status, 1, `${exe} ${args}: ${res.stdout}`)
        assert.match(res.stderr, /has no app bundle to run/)
        assert.equal(res.stdout, '')
      }
      assert.match(runOk(exe, ['--version'], { HOME_BE_TOOL: '1' }), /^\d+\.\d+\.\d+/)
    }
  }, 60000)

  test('the home command itself still starts without a bundle', () => {
    assert.match(runOk(layouts.flat(null, 'home'), ['--version']), /^\d+\.\d+\.\d+/)
    assert.equal(run(layouts.flat(null, 'home')).status, 0)
    if (isMac) assert.match(runOk(layouts.bundle(null, 'home'), ['--version']), /^\d+\.\d+\.\d+/)
  }, 30000)
})

describe('home eval', () => {
  test('has the same host APIs as home run', () => {
    const script = `const fs = require('node:fs'), net = require('node:net')
      console.log(typeof fs.watch, typeof net.connect, typeof Bun.connect, typeof Bun.serve)`
    const file = join(root, 'surface.js')
    writeFileSync(file, script)
    const expected = 'function function function function\n'
    assert.equal(runOk(HOME_BIN, ['run', file]), expected)
    assert.equal(runOk(HOME_BIN, ['eval', script]), expected)
  }, 30000)

  test('fs.watch reports a new file', () => {
    const script = `const fs = require('node:fs')
      const dir = fs.mkdtempSync(require('node:path').join(require('node:os').tmpdir(), 'home-eval-watch-'))
      const seen = new Promise(done => { const w = fs.watch(dir, (event, name) => { if (name === 'new.txt') { w.close(); done(event) } }) })
      setTimeout(() => fs.writeFileSync(dir + '/new.txt', 'x'), 50)
      seen.then(event => { fs.rmSync(dir, { recursive: true }); console.log(event); process.exit(0) })`
    assert.equal(runOk(HOME_BIN, ['eval', script]), 'rename\n')
  }, 30000)
})

test('regular expressions that could backtrack badly are not syntax errors', () => {
  // The first is the whitespace skipper of an acorn-based parser. One such
  // literal in Postline's 5 MB launcher made the whole bundle a SyntaxError.
  const script = String.raw`const trivia = /(?:[\n\r\u2028\u2029]\s*(:?-->.*)?|\s|\/\/.*|<!--.*|\/\*[^]*?\*\/)*/g
    console.log(JSON.stringify('  // a\n/* b */x'.match(trivia)[0]), /^(?:\p{N}*)+$/u.test('12\u0663'))`
  assert.equal(runOk(HOME_BIN, ['eval', script]), '"  // a\\n/* b */" true\n')
}, 30000)
