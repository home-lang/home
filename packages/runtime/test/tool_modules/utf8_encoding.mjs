// Text becomes the same bytes whatever it holds, and at every size the host treats apart.
import assert from 'node:assert/strict';

const expected = text => {
  const bytes = [];
  for (const character of text) {
    let code = character.codePointAt(0);
    if (code >= 0xD800 && code <= 0xDFFF) code = 0xFFFD;
    if (code < 0x80) bytes.push(code);
    else if (code < 0x800) bytes.push(0xC0 | code >> 6, 0x80 | code & 63);
    else if (code < 0x10000) bytes.push(0xE0 | code >> 12, 0x80 | code >> 6 & 63, 0x80 | code & 63);
    else bytes.push(0xF0 | code >> 18, 0x80 | code >> 12 & 63, 0x80 | code >> 6 & 63, 0x80 | code & 63);
  }
  return bytes;
};
const parts = ['a', '\0', 'é', '€', '😀', '\uD83D', '\uDE00', '\uDE00\uD83D', 'a\0b', '\uD83Dx', 'plain text'];
const texts = ['', ...parts, parts.join('')];
// Room for three bytes a character and an ending: 170 characters are the last that fit 512 bytes.
for (const length of [169, 170, 171, 5000]) for (const part of ['a', '€', '\0', '\uD83D']) texts.push(part.repeat(length));
texts.push('x'.repeat(100_000) + '😀');

for (const text of texts) {
  const bytes = expected(text);
  const label = JSON.stringify(text.slice(0, 12)) + ' × ' + text.length;
  const buffer = Buffer.from(text);
  assert.ok(Buffer.isBuffer(buffer), label);
  assert.deepEqual([...buffer], bytes, label);
  assert.deepEqual([...new Uint8Array(await new Response(text).arrayBuffer())], bytes, `response ${label}`);
}
console.log('OK text encoded as UTF-8');
