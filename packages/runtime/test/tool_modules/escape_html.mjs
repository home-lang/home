// Bun.escapeHTML replaces the five characters and leaves everything else as it was.
import assert from 'node:assert/strict';

const entities = { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', '\'': '&#x27;' };
const expected = text => text.split('').map(unit => entities[unit] ?? unit).join('');

const parts = ['plain', '&', '<', '>', '"', '\'', '&amp;', '$&', '$1', '\0', 'é', '’', '😀', '\uD83D', '\uDE00'];
const texts = ['', ...parts, parts.join(''), parts.join('').repeat(300)];
for (const first of parts) for (const second of parts) texts.push(first + second + first);
for (const text of texts) assert.equal(Bun.escapeHTML(text), expected(text), JSON.stringify(text.slice(0, 20)));

for (const [value, text] of [[12, '12'], [true, 'true'], [null, 'null'], [undefined, 'undefined'], [['<', '>'], '&lt;,&gt;'], [{}, '[object Object]']])
  assert.equal(Bun.escapeHTML(value), text);
console.log('OK text escaped for HTML');
