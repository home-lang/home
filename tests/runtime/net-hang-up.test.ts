// A peer that hangs up may have said why. What it said arrives, however many writes were still waiting. Also holds on Bun.
import type { AddressInfo } from 'node:net'
import { expect, test } from 'bun:test'
import { connect, createServer } from 'node:net'

test.each([1, 2, 40])('hears why the peer hung up with %i writes left waiting', async (writes) => {
  const server = createServer((peer) => {
    peer.on('error', () => {})
    // It reads nothing, so what is written to it piles up, and hanging up breaks the connection.
    peer.pause()
    peer.write('too much', () => setTimeout(() => peer.destroy(), 50))
  })
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', () => resolve()))
  const socket = connect((server.address() as AddressInfo).port, '127.0.0.1')
  let heard = ''
  const failed: Array<string | undefined> = []
  try {
    await new Promise<void>((resolve) => {
      socket.on('error', () => {})
      socket.on('close', () => resolve())
      socket.on('connect', () => {
        // More than the connection holds, so all of it has to wait but the beginning.
        for (let i = 0; i < writes; i++) socket.write(Buffer.alloc(8 * 1024 * 1024 / writes + 65536, 1), error => failed.push((error as NodeJS.ErrnoException | null)?.code))
        // Too busy to listen until the peer is gone.
        setTimeout(() => {
          const until = Date.now() + 100
          while (Date.now() < until);
          socket.on('data', (chunk) => { heard += chunk })
        }, 10)
      })
    })
  }
  finally { socket.destroy(); server.close() }
  expect(heard).toBe('too much')
  expect(failed).toHaveLength(writes)
  // Which code depends on who notices first.
  expect(failed.at(-1)).toBeString()
})
