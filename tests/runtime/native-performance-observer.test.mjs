import assert from 'node:assert/strict'
import { once } from 'node:events'
import { connect, createServer } from 'node:net'
import { createServer as createHttpServer, get } from 'node:http'
import { PerformanceEntry, PerformanceObserver, PerformanceObserverEntryList, performance } from 'node:perf_hooks'
import { basename as __homeBasename } from 'node:path'

assert.match(__homeBasename(process.execPath), /^home(?:-(?:debug|release-(?:safe|fast|small)))?(?:\.exe)?$/)

assert.equal(PerformanceObserverEntryList.length, 0)
assert.equal(PerformanceObserverEntryList.prototype.getEntries.length, 0)
assert.equal(PerformanceObserverEntryList.prototype.getEntriesByType.length, 1)
assert.equal(PerformanceObserverEntryList.prototype.getEntriesByName.length, 1)
assert.throws(() => new PerformanceObserverEntryList(), { code: 'ERR_ILLEGAL_CONSTRUCTOR' })
for (const method of ['getEntries', 'getEntriesByName', 'getEntriesByType']) {
  assert.throws(() => PerformanceObserverEntryList.prototype[method].call({}), { code: 'ERR_INVALID_THIS' })
}
assert.throws(() => new PerformanceObserver(null), { code: 'ERR_INVALID_ARG_TYPE' })
const delivered = []
const observer = new PerformanceObserver(function (list, owner) {
  assert.equal(this, observer)
  assert.equal(owner, observer)
  assert(list instanceof PerformanceObserverEntryList)
  assert.equal(Object.prototype.toString.call(list), '[object PerformanceObserverEntryList]')
  assert.throws(() => list.getEntriesByType(), { code: 'ERR_MISSING_ARGS' })
  assert.throws(() => list.getEntriesByName(), { code: 'ERR_MISSING_ARGS' })
  const all = list.getEntries()
  const copy = list.getEntries()
  copy.length = 0
  assert.equal(list.getEntries().length, all.length)
  for (const entry of all) {
    assert(list.getEntriesByType({ toString: () => entry.entryType }).includes(entry))
    assert(list.getEntriesByName({ toString: () => entry.name }, null).includes(entry))
    assert(list.getEntriesByName(entry.name, entry.entryType).includes(entry))
  }
  delivered.push(...list.getEntries())
})
observer.observe({ entryTypes: ['net', 'mark'] })
assert.throws(() => observer.observe({ type: 'net' }), { name: 'InvalidModificationError' })
assert.throws(() => observer.observe({ entryTypes: 'net' }), { code: 'ERR_INVALID_ARG_TYPE' })
assert.throws(() => observer.observe({ type: 'net', entryTypes: ['mark'] }), { code: 'ERR_INVALID_ARG_VALUE' })
const empty = new PerformanceObserver(() => {})
empty.observe({ entryTypes: [] })
empty.observe({ type: 'mark' })
empty.disconnect()
const server = createServer(socket => socket.end())
server.listen(0, '127.0.0.1')
await once(server, 'listening')
performance.mark('before-connect')
const socket = connect({ port: server.address().port, host: '127.0.0.1' })
const closed = once(socket, 'close')
await once(socket, 'connect')
performance.mark('after-connect')
const records = observer.takeRecords()
assert(records.some(entry => entry.entryType === 'net' && entry.name === 'connect'))
assert(records.some(entry => entry.entryType === 'mark' && entry.name === 'after-connect'))
const netEntry = records.find(entry => entry.entryType === 'net')
assert(netEntry instanceof PerformanceEntry)
assert.equal(netEntry.constructor.name, 'PerformanceNodeEntry')
assert.equal(Object.prototype.toString.call(netEntry), '[object Object]')
assert.equal(Object.hasOwn(netEntry, 'name'), false)
assert.equal(Object.hasOwn(netEntry, 'entryType'), false)
assert.throws(() => { netEntry.name = 'changed' }, TypeError)
assert.throws(() => { netEntry.duration = -1 }, TypeError)
const netJSON = netEntry.toJSON()
assert.deepEqual(netJSON, { name: netEntry.name, entryType: 'net', startTime: netEntry.startTime, duration: netEntry.duration, detail: netEntry.detail })
assert.notEqual(netEntry.toJSON(), netJSON)
assert.equal(netEntry.toJSON().detail, netEntry.detail)
const nodeEntryPrototype = Object.getPrototypeOf(netEntry)
for (const key of ['name', 'entryType', 'startTime', 'duration', 'detail']) {
  let owner = nodeEntryPrototype
  while (!Object.hasOwn(owner, key)) owner = Object.getPrototypeOf(owner)
  assert.throws(() => Object.getOwnPropertyDescriptor(owner, key).get.call({}), { code: 'ERR_INVALID_THIS' })
}
assert.throws(() => nodeEntryPrototype.toJSON.call({}), { code: 'ERR_INVALID_THIS' })

assert(records.every((entry, index) => index === 0 || records[index - 1].startTime <= entry.startTime))
assert.deepEqual(observer.takeRecords(), [])
await closed
await new Promise(resolve => setImmediate(resolve))
assert(!delivered.some(entry => entry.name === 'after-connect' || entry.entryType === 'net'))
performance.mark('discarded')
observer.disconnect()
observer.observe({ type: 'mark' })
performance.mark('fresh')
await new Promise(resolve => setImmediate(resolve))
await new Promise(resolve => setImmediate(resolve))
assert(!delivered.some(entry => entry.name === 'discarded'))
assert.equal(delivered.filter(entry => entry.name === 'fresh').length, 1)
observer.disconnect()
let batches = 0
let finishDelivery
const delivery = new Promise(resolve => { finishDelivery = resolve })
const mergedObserver = new PerformanceObserver(list => {
  batches++
  assert(list instanceof PerformanceObserverEntryList)
  const entries = list.getEntries()
  assert(entries.some(entry => entry.entryType === 'net'))
  assert(entries.some(entry => entry.name === 'merged-mark'))
  finishDelivery()
})
mergedObserver.observe({ entryTypes: ['net', 'mark'] })
const mergedSocket = connect({ port: server.address().port, host: '127.0.0.1' })
const mergedClosed = once(mergedSocket, 'close')
await once(mergedSocket, 'connect')
performance.mark('merged-mark')
await delivery
await mergedClosed
await new Promise(resolve => setImmediate(resolve))
assert.equal(batches, 1)
mergedObserver.disconnect()
const serverClosed = once(server, 'close')
server.close()
await serverClosed
performance.clearMarks()
const supported = PerformanceObserver.supportedEntryTypes
assert.equal(PerformanceObserver.supportedEntryTypes, supported)
assert(Object.isFrozen(supported))
assert.deepEqual([...supported].sort(), supported)
assert.throws(() => supported.push('invented'), TypeError)
const replacementDelivered = []
const replacement = new PerformanceObserver(list => replacementDelivered.push(...list.getEntries()))
replacement.observe({ entryTypes: ['mark', 'resource'] })
performance.mark('queued-before-replacement')
replacement.observe({ entryTypes: ['resource'] })
performance.mark('excluded-after-replacement')
const retained = replacement.takeRecords()
assert.deepEqual(retained.map(entry => entry.name), ['queued-before-replacement'])
await new Promise(resolve => setImmediate(resolve))
await new Promise(resolve => setImmediate(resolve))
assert.deepEqual(replacementDelivered, [])
replacement.disconnect()
let replacementBatch
let replacementResolve
const replacementReady = new Promise(resolve => { replacementResolve = resolve })
const callbackReplacement = new PerformanceObserver(list => { replacementBatch = list.getEntries(); replacementResolve() })
callbackReplacement.observe({ entryTypes: ['mark', 'resource'] })
performance.mark('delivered-before-replacement')
callbackReplacement.observe({ entryTypes: ['resource'] })
performance.mark('excluded-from-replacement-delivery')
await replacementReady
assert.deepEqual(replacementBatch.map(entry => entry.name), ['delivered-before-replacement'])
callbackReplacement.disconnect()
performance.clearResourceTimings()
const resourceOne = performance.markResourceTiming({ startTime: 1, endTime: 2 }, 'buffered-one', 'fetch', globalThis, '')
const resourceTwo = performance.markResourceTiming({ startTime: 2, endTime: 3 }, 'buffered-two', 'fetch', globalThis, '')
const resourceObserver = new PerformanceObserver(() => {})
resourceObserver.observe({ type: 'resource', buffered: true })
assert.deepEqual(resourceObserver.takeRecords(), [resourceOne, resourceTwo])
resourceObserver.observe({ type: 'resource', buffered: true })
assert.deepEqual(resourceObserver.takeRecords(), [resourceOne, resourceTwo])
resourceObserver.disconnect()
performance.clearResourceTimings()
performance.clearMarks()

const httpEntries = []
let httpResolve
const httpReady = new Promise(resolve => { httpResolve = resolve })
const httpObserver = new PerformanceObserver(list => {
  httpEntries.push(...list.getEntries())
  if (httpEntries.some(entry => entry.name === 'HttpClient') && httpEntries.some(entry => entry.name === 'HttpRequest')) httpResolve()
})
httpObserver.observe({ type: 'http' })
const httpServer = createHttpServer((request, response) => response.end('entry-body'))
httpServer.listen(0, '127.0.0.1')
await once(httpServer, 'listening')
await new Promise((resolve, reject) => {
  get({ host: '127.0.0.1', port: httpServer.address().port }, response => {
    response.resume()
    response.on('end', resolve)
  }).on('error', reject)
})
await httpReady
for (const entry of httpEntries) {
  assert(entry instanceof PerformanceEntry)
  assert.equal(entry.constructor.name, 'PerformanceNodeEntry')
  assert.equal(entry.toJSON().detail, entry.detail)
  assert.equal(entry.detail.req.method, 'GET')
  assert.equal(entry.detail.res.statusCode, 200)
  assert.equal(typeof entry.detail.req.headers, 'object')
  assert.equal(typeof entry.detail.res.headers, 'object')
  assert(entry.duration >= 0)
}
httpObserver.disconnect()
await new Promise((resolve, reject) => httpServer.close(error => error ? reject(error) : resolve()))

console.log('native observer mixed queue draining, atomic validation, mode reset and callback receiver passed')
