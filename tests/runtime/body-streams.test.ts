// Bodies are real streams, whatever they were made from. Also holds on Bun.
import { describe, expect, test } from 'bun:test'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const decoder = new TextDecoder()
async function read(stream: ReadableStream<Uint8Array>): Promise<string> {
  let text = ''
  const reader = stream.getReader()
  for (;;) {
    const { done, value } = await reader.read()
    if (done) return text
    text += decoder.decode(value, { stream: true })
  }
}

describe('Response.body', () => {
  test('is one ReadableStream, or null without a body', async () => {
    const response = new Response('hello')
    expect(response.body).toBeInstanceOf(ReadableStream)
    expect(response.body).toBe(response.body)
    expect(await read(response.body!)).toBe('hello')
    expect(response.bodyUsed).toBe(true)
    expect(new Response(null).body).toBeNull()
    expect(new Response().body).toBeNull()
  })
  test('can be teed and piped', async () => {
    const [left, right] = new Response('twice').body!.tee()
    expect([await read(left), await read(right)]).toEqual(['twice', 'twice'])
    const upper = new TransformStream<Uint8Array, Uint8Array>({
      transform(chunk, controller) { controller.enqueue(new TextEncoder().encode(decoder.decode(chunk).toUpperCase())) },
    })
    expect(await new Response(new Response('pipe').body!.pipeThrough(upper)).text()).toBe('PIPE')
  })
  test('still gives its text after it was looked at', async () => {
    const response = new Response('seen')
    expect(response.body!.locked).toBe(false)
    expect(await response.text()).toBe('seen')
  })
})

test('files and blobs give streams too', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'home-body-'))
  try {
    const text = 'line\n'.repeat(50_000)
    writeFileSync(join(dir, 'big.txt'), text)
    expect(await read(Bun.file(join(dir, 'big.txt')).stream())).toBe(text)
    expect(await read(new Response(Bun.file(join(dir, 'big.txt'))).body!)).toBe(text)
    expect(await read(new Blob(['a', 'b']).stream())).toBe('ab')
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})
