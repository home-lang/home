import * as api from 'node:v8';
const failures = [], passed = [];
function group(name, fn) {
  try { if (!fn()) throw new Error('predicate failed'); passed.push(name); }
  catch (e) { failures.push(name + ': ' + String(e)); }
}
const clone = value => api.deserialize(api.serialize(value));
group('regexp', () => { const copy = clone(/a\/b/gi); return copy instanceof RegExp && copy.source === 'a\\/b' && copy.flags === 'gi'; });
group('error', () => { const copy = clone(new TypeError('real error', { cause: [7] })); return copy instanceof TypeError && copy.message === 'real error' && copy.cause[0] === 7; });
group('large-bigint', () => clone(-(1n << 4096n)) === -(1n << 4096n));
group('array-length', () => { const copy = clone(new Array(100001)); return copy.length === 100001 && !(0 in copy); });
group('large-binary', () => { const bytes = new Uint8Array(16 * 1024 * 1024 + 1); bytes[bytes.length - 1] = 9; const copy = clone(bytes); return copy.length === bytes.length && copy[copy.length - 1] === 9; });
group('depth', () => {
  let nested = null;
  for (let i = 0; i < 300; ++i) nested = { child: nested };
  let copy = clone(nested), depth = 0;
  while (copy) { copy = copy.child; ++depth; }
  return depth === 300;
});
group('resizable-array-buffer', () => {
  const resizable = new ArrayBuffer(1, { maxByteLength: 2 });
  new Uint8Array(resizable)[0] = 3;
  const copy = clone(resizable);
  return copy.resizable && copy.maxByteLength === 2 && copy.byteLength === 1 && new Uint8Array(copy)[0] === 3;
});
group('class-instance-and-boxed', () => {
  class Point { x = 1; }
  const copy = clone([new Point(), new Number(2), new String('s'), Object(3n), new Boolean(false)]);
  return copy[0].x === 1 && copy[0].constructor === Object && copy[1] instanceof Number && copy[2].valueOf() === 's' && copy[3].valueOf() === 3n && copy[4].valueOf() === false;
});
group('future-wire-version', () => {
  try { api.deserialize(Buffer.from('ff105f', 'hex')); return false; }
  catch (e) { return e.code === 'ERR_HOME_UNSUPPORTED'; }
});
console.log('HOME V8 PROFILE RESULTS ' + JSON.stringify({ groups: passed.length + failures.length, passed: passed.length, failures }));
if (failures.length) throw new Error('Serialization profile failed');
console.log('HOME V8 PROFILE 9 GROUPS OK');
