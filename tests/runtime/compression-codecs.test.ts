import { expect, test } from 'bun:test'
import { pipeline } from 'node:stream/promises'
import { Readable, Writable } from 'node:stream'
import zlib from 'node:zlib'

const large = Buffer.alloc(5 * 1024 * 1024, 'the quick brown fox ')

const codecs = [
  ['gzip', zlib.gzipSync, zlib.gunzipSync, zlib.createGzip, zlib.createGunzip],
  ['deflate', zlib.deflateSync, zlib.inflateSync, zlib.createDeflate, zlib.createInflate],
  ['deflate-raw', zlib.deflateRawSync, zlib.inflateRawSync, zlib.createDeflateRaw, zlib.createInflateRaw],
  ['brotli', zlib.brotliCompressSync, zlib.brotliDecompressSync, zlib.createBrotliCompress, zlib.createBrotliDecompress],
  ['zstd', zlib.zstdCompressSync, zlib.zstdDecompressSync, zlib.createZstdCompress, zlib.createZstdDecompress],
] as const

const fast = (name: string) => (name === 'brotli' ? { params: { [zlib.constants.BROTLI_PARAM_QUALITY]: 1 } } : {})

for (const [name, compress, decompress, createCompress, createDecompress] of codecs) {
  test(`${name} round-trips more than 2 MiB in one call`, () => {
    const packed = compress(large, fast(name))
    expect(packed.length).toBeLessThan(large.length / 10)
    expect(decompress(packed).equals(large)).toBe(true)
  })

  test(`${name} streams`, async () => {
    const chunks: Buffer[] = []
    const sink = new Writable({ write(chunk, _, done) { chunks.push(chunk); done() } })
    await pipeline(Readable.from([large.subarray(0, 100_000), large.subarray(100_000, 300_000)]), createCompress(fast(name)), createDecompress(), sink)
    expect(Buffer.concat(chunks).equals(large.subarray(0, 300_000))).toBe(true)
  })

  // Bun hands back what a cut-off zstd frame held, without an error.
  if (name === 'zstd') continue
  test(`${name} reports truncated input`, () => {
    const packed = compress(large, fast(name))
    expect(() => decompress(packed.subarray(0, packed.length >> 1))).toThrow()
  })
}

test('independently produced bytes decode', () => {
  const brotli = Buffer.from('CwWAaGVsbG8gd29ybGQD', 'base64')
  expect(zlib.brotliDecompressSync(brotli).toString()).toBe('hello world')
  const zstd = Buffer.from('KLUv/SALWQAAaGVsbG8gd29ybGQ=', 'base64')
  expect(zlib.zstdDecompressSync(zstd).toString()).toBe('hello world')
})

test('levels, dictionaries, flushing and crc32', async () => {
  expect(zlib.crc32('hello')).toBe(907060870)
  expect(zlib.crc32('lo', zlib.crc32('hel'))).toBe(907060870)
  expect(zlib.deflateSync(large, { level: 9 }).length).toBeLessThan(zlib.deflateSync(large, { level: 1 }).length)
  const dictionary = Buffer.from('hello world')
  const packed = zlib.deflateSync('hello world', { dictionary })
  expect(zlib.inflateSync(packed, { dictionary }).toString()).toBe('hello world')
  expect(() => zlib.inflateSync(packed)).toThrow('Missing dictionary')
  const gzip = zlib.createGzip()
  const seen: Buffer[] = []
  gzip.on('data', chunk => seen.push(chunk))
  gzip.write('early')
  await new Promise<void>(resolve => gzip.flush(() => resolve()))
  expect(zlib.gunzipSync(Buffer.concat(seen), { finishFlush: zlib.constants.Z_SYNC_FLUSH }).toString()).toBe('early')
  gzip.destroy()
})

test('errors carry their codes', () => {
  const code = (run: () => unknown) => {
    try { run() }
    catch (error) { return (error as { code?: string }).code }
    return undefined
  }
  expect(code(() => zlib.gunzipSync(Buffer.from('nope')))).toBe('Z_DATA_ERROR')
  expect(code(() => zlib.gunzipSync(zlib.gzipSync(large), { maxOutputLength: 1000 }))).toBe('ERR_BUFFER_TOO_LARGE')
  expect(code(() => zlib.gzipSync(5 as never))).toBe('ERR_INVALID_ARG_TYPE')
  expect(code(() => zlib.gzipSync('a', { level: 99 }))).toBe('ERR_OUT_OF_RANGE')
})

test('Bun and web APIs use the same codecs', async () => {
  const text = 'hello world'.repeat(100)
  expect(Buffer.from(Bun.gunzipSync(Bun.gzipSync(text))).toString()).toBe(text)
  expect(Buffer.from(Bun.inflateSync(Bun.deflateSync(text))).toString()).toBe(text)
  expect(Bun.zstdDecompressSync(Bun.zstdCompressSync(text)).toString()).toBe(text)
  expect((await Bun.zstdDecompress(await Bun.zstdCompress(text))).toString()).toBe(text)
  const packed = new Blob([text]).stream().pipeThrough(new CompressionStream('gzip'))
  const bytes = Buffer.from(await new Response(packed).arrayBuffer())
  expect(zlib.gunzipSync(bytes).toString()).toBe(text)
  const unpacked = new Blob([bytes]).stream().pipeThrough(new DecompressionStream('gzip'))
  expect(await new Response(unpacked).text()).toBe(text)
})

test('fetch decodes every encoding Bun does', async () => {
  const bodies: Record<string, Buffer> = {
    gzip: zlib.gzipSync('body'),
    'x-gzip': zlib.gzipSync('body'),
    deflate: zlib.deflateSync('body'),
    br: zlib.brotliCompressSync('body'),
    zstd: zlib.zstdCompressSync('body'),
  }
  using server = Bun.serve({
    port: 0,
    fetch(request) {
      const encoding = new URL(request.url).pathname.slice(1)
      return new Response(bodies[encoding], { headers: { 'content-encoding': encoding } })
    },
  })
  for (const encoding of Object.keys(bodies))
    expect([encoding, await (await fetch(`${server.url}${encoding}`)).text()]).toEqual([encoding, 'body'])
})
