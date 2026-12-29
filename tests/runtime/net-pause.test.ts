// What a paused socket does: it hands out nothing, loses nothing, and does not keep the processor busy. Also holds on Bun.
import { describe, expect, test } from 'bun:test'
import type { AddressInfo, Server, Socket } from 'node:net'
import { connect, createServer } from 'node:net'

const sleep = (ms: number) => new Promise(resolve => setTimeout(resolve, ms))

/** Both ends of a connection. */
async function pair(use: (here: Socket, there: Socket) => Promise<void>) {
  let accepted!: (socket: Socket) => void
  const there = new Promise<Socket>(resolve => accepted = resolve)
  const server: Server = createServer({ allowHalfOpen: true }, socket => accepted(socket))
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', () => resolve()))
  const here = connect((server.address() as AddressInfo).port, '127.0.0.1')
  const sockets = [here, await there]
  for (const socket of sockets) socket.on('error', () => {})
  try { await use(here, sockets[1]) }
  finally {
    for (const socket of sockets) socket.destroy()
    server.close()
  }
}

describe('a paused socket', () => {
  test('hands out nothing until it goes on, and then everything in order', () => pair(async (here, there) => {
    let got = ''
    here.on('data', chunk => got += chunk)
    await sleep(10)
    here.pause()
    for (const part of ['one ', 'two ', 'three']) {
      there.write(part)
      await sleep(10)
    }
    expect(got).toBe('')
    here.resume()
    await sleep(20)
    expect(got).toBe('one two three')
  }))

  test('keeps what is left when it is paused in between', () => pair(async (here, there) => {
    const total = 3_000_000
    let received = 0
    let sum = 0
    const ended = new Promise(resolve => here.on('end', resolve))
    here.on('data', (chunk) => {
      received += chunk.length
      for (let i = 0; i < chunk.length; i += 997) sum += chunk[i]
      here.pause()
      setTimeout(() => here.resume(), 1)
    })
    there.end(Buffer.alloc(total, 1))
    await ended
    expect(received).toBe(total)
    expect(sum).toBeGreaterThan(0)
  }))

  test('ends after what came before the end', () => pair(async (here, there) => {
    const events: string[] = []
    here.on('data', chunk => events.push(String(chunk))).on('end', () => events.push('end'))
    await sleep(10)
    here.pause()
    there.end('last')
    await sleep(30)
    expect(events).toEqual([])
    here.resume()
    await sleep(20)
    expect(events).toEqual(['last', 'end'])
  }))

  test('hears that the peer has ended when nothing else waits', () => pair(async (here, there) => {
    let ended = false
    here.on('data', () => {}).on('end', () => ended = true)
    await sleep(10)
    here.pause()
    there.end()
    await sleep(30)
    expect(ended).toBe(true)
  }))

  test('drops what waits and ends when it goes on with nobody listening', () => pair(async (here, there) => {
    let ended = false
    const ignore = () => {}
    here.on('data', ignore).on('end', () => ended = true)
    await sleep(10)
    here.pause()
    there.end('nobody wants this')
    await sleep(30)
    here.removeListener('data', ignore)
    expect(ended).toBe(false)
    here.resume()
    await sleep(20)
    expect(ended).toBe(true)
  }))

  test('skips what comes while nobody listens, then hands out the rest and ends', () => pair(async (here, there) => {
    const skipped = 3 * 1024 * 1024
    let text = ''
    const ended = new Promise<void>(resolve => here.on('end', () => resolve()))
    here.resume()
    await new Promise<void>(resolve => there.write(Buffer.alloc(skipped, 1), () => resolve()))
    while (here.bytesRead < skipped) await sleep(5)
    here.on('data', chunk => text += chunk)
    there.end('for whoever listens now')
    await ended
    expect(text.slice(0, 60)).toBe('for whoever listens now')
    expect(here.bytesRead).toBe(skipped + text.length)
  }))

  test('holds back a peer that sends more than fits, at no cost', () => pair(async (here, there) => {
    here.on('data', () => {})
    await sleep(10)
    here.pause()
    const size = 32 * 1024 * 1024
    there.write(Buffer.alloc(size))
    await sleep(100)
    const before = process.cpuUsage()
    await sleep(300)
    const { user, system } = process.cpuUsage(before)
    expect((user + system) / 1000).toBeLessThan(150)
    expect(there.writableLength).toBeGreaterThan(0)
    let received = 0
    here.on('data', chunk => received += chunk.length)
    here.resume()
    while (received < size) await sleep(5)
    expect(received).toBe(size)
  }))
})

test('pipe stops when its target closes', () => pair(async (here, there) => {
  await pair(async (target) => {
    const unpiped = new Promise(resolve => target.on('unpipe', resolve))
    const errors: Error[] = []
    here.pipe(target)
    target.on('error', error => errors.push(error)).destroy()
    await unpiped
    there.write('late')
    await sleep(20)
    expect(errors).toEqual([])
    expect(here.isPaused()).toBe(true)
    expect([here.listenerCount('data'), target.listenerCount('drain')]).toEqual([0, 0])
  })
}))
