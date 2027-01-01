import assert from 'node:assert/strict'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-text-'))
try {
  const file = path.join(dir, 'a.txt')
  // Each is read as text and as bytes made into text, which have to agree.
  const samples = [
    '',
    'plain',
    'caf\u00E9 \u20AC \u{1F600} \u65E5\u672C',
    '\uFEFFafter a byte order mark',
    'before\0after',
    'line\r\nline\n'.repeat(20000),
    '\u00E9'.repeat(70000),
  ]
  for (const text of samples) {
    fs.writeFileSync(file, text)
    for (const encoding of ['utf8', 'utf-8', { encoding: 'utf8' }]) assert.equal(fs.readFileSync(file, encoding), text)
    assert.equal(fs.readFileSync(file).toString(), text)
    assert.equal(await fs.promises.readFile(file, 'utf8'), text)
    assert.equal(await Bun.file(file).text(), text.replace(/^\uFEFF/, ''))
  }

  // What is not UTF-8 is replaced, piece by piece.
  const malformed = [
    [[0xFF, 0x61], '\uFFFDa'],
    [[0x61, 0xC3], 'a\uFFFD'],
    [[0xED, 0xA0, 0x80], '\uFFFD\uFFFD\uFFFD'],
    [[0xF0, 0x9F, 0x98], '\uFFFD'],
    [[0xC0, 0x80, 0x62], '\uFFFD\uFFFDb'],
  ]
  for (const [bytes, text] of malformed) {
    fs.writeFileSync(file, Buffer.from(bytes))
    assert.equal(fs.readFileSync(file, 'utf8'), text)
    assert.equal(Buffer.from(bytes).toString(), text)
  }
  assert.equal(Buffer.from('a\u00E9b').toString('utf8', 1, 3), '\u00E9')
  assert.equal(Buffer.from('a\u00E9b').toString('utf8', 0, 2), 'a\uFFFD')

  const link = path.join(dir, 'link')
  fs.writeFileSync(file, 'through a link')
  fs.symlinkSync(file, link)
  assert.equal(fs.readFileSync(link, 'utf8'), 'through a link')
  fs.writeFileSync(file, 'changed')
  assert.equal(fs.readFileSync(link, 'utf8'), 'changed')

  const missing = path.join(dir, 'missing')
  assert.throws(() => fs.readFileSync(missing, 'utf8'), { code: 'ENOENT', syscall: 'open', path: missing })
  assert.throws(() => fs.readFileSync(dir, 'utf8'), { code: 'EISDIR', syscall: 'read' })
  assert.throws(() => fs.readFileSync(`${file}\0ignored`, 'utf8'))
}
finally {
  fs.rmSync(dir, { recursive: true, force: true })
}

console.log('OK files read as text')
