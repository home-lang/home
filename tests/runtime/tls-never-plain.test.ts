import { expect, test } from 'bun:test'
import { Duplex } from 'node:stream'
import tls from 'node:tls'

test('a TLS client never sends what it is given in the clear', async () => {
  for (const connecting of [false, true]) {
    let sent = ''
    const wire: Duplex & { connecting: boolean } = Object.assign(new Duplex({
      read() {},
      write(chunk, _encoding, done) {
        const send = () => {
          if (!wire.destroyed) sent += chunk.toString('latin1')
          done()
        }
        // As a socket does, keep it until there is a connection.
        if (wire.connecting) wire.once('connect', send)
        else send()
      },
    }), { remoteAddress: '203.0.113.7', localAddress: '192.0.2.1', connecting })
    const socket = tls.connect({ socket: wire as never, servername: 'example.com', rejectUnauthorized: false })
    socket.on('error', () => {})
    wire.on('error', () => {})
    socket.write('secret')
    if (connecting) {
      wire.connecting = false
      wire.emit('connect')
    }
    await Bun.sleep(50)
    socket.write('secret')
    await Bun.sleep(50)
    expect(sent).not.toContain('secret')
    socket.destroy()
  }
})
