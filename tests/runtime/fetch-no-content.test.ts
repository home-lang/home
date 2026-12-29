// Answers without a body are over at once, also when the server keeps the connection open. Also holds on Node.
import { expect, test } from 'bun:test'
import type { AddressInfo, Socket } from 'node:net'
import { createServer } from 'node:net'

for (const status of ['204 No Content', '304 Not Modified']) {
  test(`${status.slice(0, 3)} does not wait for the server to hang up`, async () => {
    const sockets: Socket[] = []
    const server = createServer((socket) => {
      sockets.push(socket)
      socket.on('error', () => {}).on('data', () => socket.write(`HTTP/1.1 ${status}\r\n\r\n`))
    })
    const port = await new Promise<number>(resolve => server.listen(0, '127.0.0.1', () => resolve((server.address() as AddressInfo).port)))
    const late = setTimeout(() => sockets.forEach(socket => socket.destroy()), 3000)
    const begun = performance.now()
    const response = await fetch(`http://127.0.0.1:${port}`)
    const body = await response.text()
    const took = performance.now() - begun
    clearTimeout(late)
    sockets.forEach(socket => socket.destroy())
    server.close()
    expect(response.status).toBe(Number(status.slice(0, 3)))
    expect(body).toBe('')
    expect(took).toBeLessThan(2000)
  })
}
