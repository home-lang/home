import assert from 'node:assert/strict'
import { AsyncLocalStorage } from 'node:async_hooks'
import dns from 'node:dns'

const isLocal = address => address === '127.0.0.1' || address === '::1'

// More than run at once, so some wait for their turn.
const context = new AsyncLocalStorage()
const found = await Promise.all(Array.from({ length: 20 }, (_, index) => context.run(index, async () => {
  const { address } = await dns.promises.lookup('localhost')
  assert.ok(isLocal(address), address)
  return context.getStore()
})))
assert.deepEqual(found, Array.from({ length: 20 }, (_, index) => index))

// The same answer through a callback, whose lookup alone keeps the program running.
const all = await new Promise((resolve, reject) => {
  dns.lookup('localhost', { all: true }, (error, records) => error ? reject(error) : resolve(records))
})
assert.ok(all.length > 0 && all.every(record => isLocal(record.address)))

// A failure belongs to the name that had it, and the next lookup still works.
const outcomes = await Promise.allSettled(['localhost', 'no-such-host.invalid', '127.0.0.1', 'localhost'].map(name => dns.promises.lookup(name)))
assert.deepEqual(outcomes.map(outcome => outcome.status), ['fulfilled', 'rejected', 'fulfilled', 'fulfilled'])
assert.equal(outcomes[1].reason.syscall, 'getaddrinfo')
assert.equal(outcomes[1].reason.hostname, 'no-such-host.invalid')
assert.equal(outcomes[2].value.address, '127.0.0.1')

// The program goes on while a name is looked up.
let turns = 0
const counting = setInterval(() => { turns++ }, 1)
await new Promise(resolve => setTimeout(resolve, 20))
await dns.promises.lookup('localhost')
clearInterval(counting)
assert.ok(turns > 0)

console.log('OK names looked up in the background')
