import { afterAll, describe, expect, test } from 'bun:test'
import { chmodSync, closeSync, existsSync, mkdtempSync, openSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

const directory = mkdtempSync(join(tmpdir(), 'home-files-'))
afterAll(() => rmSync(directory, { recursive: true, force: true }))
const at = (name: string) => join(directory, name)
const file = (name: string, content: string | Uint8Array) => {
  writeFileSync(at(name), content)
  return at(name)
}

describe('Blob', () => {
  test('reads as text, JSON, bytes and form data', async () => {
    expect(await new Blob(['{"a":', '1}']).json()).toEqual({ a: 1 })
    expect(await new Blob(['\uFEFFtext']).text()).toBe('text')
    expect(await new Blob([new Uint8Array([1]), new Uint8Array([2, 3]).buffer]).bytes()).toEqual(new Uint8Array([1, 2, 3]))
    expect((await new Blob(['a=1&b=2'], { type: 'application/x-www-form-urlencoded' }).formData()).get('b')).toBe('2')
    expect(new Blob(['']).json()).rejects.toThrow('Unexpected end of JSON input')
    expect(new Blob(['x']).formData()).rejects.toThrow('Invalid encoding')
  })
  test('completes well-known types', () => {
    const types = ['text/plain', 'application/json', 'application/javascript', 'TEXT/HTML', 'image/png', 'é']
    expect(types.map(type => new Blob([], { type }).type)).toEqual(['text/plain;charset=utf-8', 'application/json;charset=utf-8', 'text/javascript;charset=utf-8', 'text/html', 'image/png', ''])
  })
  test('slices', async () => {
    const blob = new Blob(['0123456789'], { type: 'a/b' })
    expect(await blob.slice(-3, -1).text()).toBe('78')
    expect(blob.slice(1, 3, 'c/d').type).toBe('c/d')
    expect(blob.slice('c/d' as any).type).toBe('c/d')
    expect(blob.slice().type).toBe('')
  })
  test('can be extended and cloned', async () => {
    class Named extends Blob {
      get double() { return this.size * 2 }
    }
    const named = new Named(['abc'])
    expect(named.double).toBe(6)
    expect(named).toBeInstanceOf(Named)
    expect(await structuredClone(new Blob(['x'], { type: 'q/r' })).text()).toBe('x')
  })
  test('is checked, and never written to', () => {
    expect(() => new Blob('text' as any)).toThrow(expect.objectContaining({ code: 'ERR_INVALID_ARG_TYPE' }))
    expect(() => (Blob as any)([])).toThrow(expect.objectContaining({ code: 'ERR_ILLEGAL_CONSTRUCTOR' }))
    expect(() => (new Blob(['a']) as any).writer()).toThrow('read-only')
  })
  test('File has a name and a time', async () => {
    const made = new File(['ab'], 'n.txt', { type: 'text/plain', lastModified: 5 })
    expect([made.name, made.lastModified, made.size, await made.text()]).toEqual(['n.txt', 5, 2, 'ab'])
    expect(made).toBeInstanceOf(Blob)
    expect(Math.abs(new File([], 'x').lastModified - Date.now())).toBeLessThan(5000)
    expect(() => new (File as any)(['a'])).toThrow('expects at least 2 arguments')
  })
})

describe('Bun.file', () => {
  test('is a Blob without own properties', () => {
    const found = Bun.file(file('a.txt', 'héllo'))
    expect(found).toBeInstanceOf(Blob)
    expect(Object.keys(found)).toEqual([])
    expect([found.name, found.size, found.type]).toEqual([at('a.txt'), 6, 'text/plain;charset=utf-8'])
    expect(Bun.inspect(Bun.file('a.txt'))).toBe('FileRef ("a.txt") {\n  type: "text/plain;charset=utf-8"\n}')
  })
  test('takes paths, URLs, bytes and descriptors', async () => {
    const path = file('any.txt', 'any')
    for (const target of [path, pathToFileURL(path), Buffer.from(path)]) expect(await Bun.file(target as any).text()).toBe('any')
    const fd = openSync(path, 'r')
    expect(await Bun.file(fd).text()).toBe('any')
    closeSync(fd)
    expect(() => Bun.file({} as any)).toThrow('Expected file path string or file descriptor')
    expect(() => Bun.file(-1)).toThrow(expect.objectContaining({ code: 'ERR_OUT_OF_RANGE' }))
  })
  test('knows types by extension', () => {
    const types = { 'a.ts': 'text/javascript;charset=utf-8', 'a.csv': 'text/csv', 'a.mp4': 'video/mp4', 'a.md': 'text/markdown', 'a.gz': 'application/gzip', 'a.HTML': 'text/html;charset=utf-8', 'noext': 'application/octet-stream', '.env': 'application/octet-stream' }
    for (const [name, type] of Object.entries(types)) expect(Bun.file(name).type).toBe(type)
    expect(Bun.file('a.txt', { type: 'Foo/Bar' }).type).toBe('foo/bar')
  })
  test('what is missing or a directory', async () => {
    const missing = Bun.file(at('missing'))
    expect(missing.size).toBe(0)
    expect(await missing.exists()).toBe(false)
    expect(await Bun.file(directory).exists()).toBe(false)
    for (const read of [async () => missing.text(), async () => missing.json(), async () => new Response(missing.stream()).text()])
      expect(await read().catch((error: any) => [error.code, error.syscall, error.path])).toEqual(['ENOENT', 'open', at('missing')])
    expect(Bun.file(directory).text()).rejects.toThrow('Directories cannot be read like files')
  })
  test('slices and streams', async () => {
    const found = Bun.file(file('slice.txt', '0123456789'))
    expect(await found.slice(2, 5).text()).toBe('234')
    expect(found.size).toBe(10)
    expect(await found.slice(-3).text()).toBe('789')
    expect(await found.slice(2).slice(1, 3).text()).toBe('34')
    expect(await new Response(found.slice(0, 4).stream()).text()).toBe('0123')
    let size = 0
    for await (const chunk of Bun.file(file('large', new Uint8Array(1_000_000))).stream()) size += chunk.length
    expect(size).toBe(1_000_000)
  })
  test('stat, unlink and delete', async () => {
    const path = file('gone', 'x')
    expect((await Bun.file(path).stat()).size).toBe(1)
    await Bun.file(path).delete()
    expect(existsSync(path)).toBe(false)
    expect(Bun.file(path).unlink()).rejects.toThrow(expect.objectContaining({ code: 'ENOENT' }))
  })
  test('in responses and forms', async () => {
    const found = Bun.file(file('body.json', '{"x":1}'))
    const response = new Response(found)
    expect(response.headers.get('content-type')).toBe('application/json;charset=utf-8')
    expect(await response.json()).toEqual({ x: 1 })
    const form = new FormData()
    form.append('upload', found)
    form.append('blob', new Blob(['bytes']), 'b.bin')
    const parsed = await new Response(form).formData()
    expect((parsed.get('upload') as File).name.endsWith('body.json')).toBe(true)
    expect(await (parsed.get('upload') as File).text()).toBe('{"x":1}')
    expect(await (parsed.get('blob') as File).text()).toBe('bytes')
  })
  test('survives cloning', async () => {
    expect(await structuredClone(Bun.file(file('clone', 'cloned'))).text()).toBe('cloned')
  })
})

describe('writer', () => {
  test('buffers until flushed', async () => {
    const path = at('sink')
    const sink = Bun.file(path).writer()
    expect([sink.write('abc'), sink.write(new Uint8Array([100])), await sink.flush()]).toEqual([3, 1, 4])
    expect(readFileSync(path, 'utf8')).toBe('abcd')
    sink.write('é')
    expect(await sink.end()).toBe(2)
    expect(readFileSync(path, 'utf8')).toBe('abcdé')
    expect(() => Bun.file(path).writer().write(5 as any)).toThrow(expect.objectContaining({ code: 'ERR_INVALID_ARG_TYPE' }))
  })
  test('writes by itself after a while', async () => {
    Bun.file(at('auto')).writer().write('auto')
    await Bun.sleep(30)
    expect(readFileSync(at('auto'), 'utf8')).toBe('auto')
  })
})

describe('Bun.write', () => {
  test('takes every kind of content', async () => {
    const contents: [any, string][] = [
      ['héllo', 'héllo'], [new Uint8Array([65, 66]), 'AB'], [new Uint8Array([67]).buffer, 'C'], [new Blob(['bl', 'ob']), 'blob'], [new Response('resp'), 'resp'],
      [new Request('http://localhost', { method: 'POST', body: 'req' }), 'req'], [Bun.file(file('source', 'src')), 'src'], [new Response(Bun.file(at('source'))), 'src'],
      [new Response(new ReadableStream({ start(controller) { controller.enqueue('s1'); controller.enqueue(new Uint8Array([50])); controller.close() } })), 's12'], [5, '5'], ['', ''],
    ]
    for (const [content, expected] of contents) {
      expect(await Bun.write(at('out'), content)).toBe(Buffer.byteLength(expected))
      expect(readFileSync(at('out'), 'utf8')).toBe(expected)
    }
  })
  test('creates directories unless told not to', async () => {
    await Bun.write(at('deep/er/file'), 'x')
    expect(readFileSync(at('deep/er/file'), 'utf8')).toBe('x')
    expect(Bun.write(at('other/file'), 'x', { createPath: false })).rejects.toThrow(expect.objectContaining({ code: 'ENOENT' }))
  })
  test('writes to files, URLs and descriptors', async () => {
    await Bun.write(Bun.file(at('t1')), '1')
    await Bun.write(pathToFileURL(at('t2')), '2')
    const fd = openSync(at('t3'), 'w')
    await Bun.write(fd, '3')
    closeSync(fd)
    expect(await Bun.file(at('t4')).write('4')).toBe(1)
    expect(['t1', 't2', 't3', 't4'].map(name => readFileSync(at(name), 'utf8'))).toEqual(['1', '2', '3', '4'])
  })
  test('a copy keeps the mode', async () => {
    chmodSync(file('script', '#!/bin/sh'), 0o755)
    await Bun.write(at('script2'), Bun.file(at('script')))
    expect(statSync(at('script2')).mode & 0o777).toBe(0o755)
  })
  test('rejects what cannot be written', async () => {
    expect(() => Bun.write(at('x'), undefined as any)).toThrow('expects a Blob-y thing to write')
    expect(() => Bun.write(null as any, 'x')).toThrow(expect.objectContaining({ code: 'ERR_INVALID_ARG_TYPE' }))
    expect(() => Bun.write(new Blob(['a']) as any, 'x')).toThrow('read-only')
    expect(Bun.write(at('x'), Bun.file(at('none')))).rejects.toThrow(expect.objectContaining({ code: 'ENOENT' }))
    const used = new Response('x')
    await used.text()
    expect(Bun.write(at('x'), used)).rejects.toThrow('Body already used')
  })
})

test('standard streams', async () => {
  const program = file('echo.ts', `
    const text = await Bun.stdin.text()
    await Bun.write(Bun.stdout, text.toUpperCase())
    const sink = Bun.stdout.writer()
    sink.write('!')
    await sink.end()
    await Bun.write(Bun.stderr, 'err')`)
  const child = Bun.spawn([process.execPath, program], { stdin: new Blob(['piped']), stderr: 'pipe' })
  expect(await child.stdout.text()).toBe('PIPED!')
  expect(await child.stderr.text()).toBe('err')
})
