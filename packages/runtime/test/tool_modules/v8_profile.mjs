import * as api from 'node:v8';
const failures = [], passed = [];
function check(name, fn) {
  try {
    if (!fn()) failures.push(name + ': predicate failed');
    else passed.push(name);
  } catch (e) {
    failures.push(name + ': ' + String(e));
  }
}
check('regexp', () => {
  const out = api.deserialize(api.serialize(/a/gim));
  return out instanceof RegExp && out.source === 'a' && out.flags === 'gim';
});
check('error', () => {
  const err = new TypeError('real error', { cause: new RangeError('inner') });
  const out = api.deserialize(api.serialize(err));
  return out instanceof TypeError && out.message === 'real error' && out.cause instanceof RangeError && out.cause.message === 'inner';
});
check('large-bigint', () => {
  const big = 1n << 4096n;
  return api.deserialize(api.serialize(big)) === big;
});
check('array-length', () => {
  const arr = new Array(100001);
  arr[0] = 'start';
  arr[100000] = 'end';
  const out = api.deserialize(api.serialize(arr));
  return Array.isArray(out) && out.length === 100001 && out[0] === 'start' && !(1 in out) && out[100000] === 'end';
});
check('wire-limit', () => {
  const bigBuf = new Uint8Array(16 * 1024 * 1024 + 1);
  bigBuf[0] = 42;
  bigBuf[bigBuf.length - 1] = 99;
  const out = api.deserialize(api.serialize(bigBuf));
  return out instanceof Uint8Array && out.length === bigBuf.length && out[0] === 42 && out[out.length - 1] === 99;
});
check('depth-limit', () => {
  let nested = { leaf: 7 };
  for (let i = 0; i < 258; ++i) nested = { child: nested };
  let out = api.deserialize(api.serialize(nested));
  for (let i = 0; i < 258; ++i) out = out.child;
  return out.leaf === 7;
});
check('resizable-array-buffer', () => {
  const resizable = new ArrayBuffer(1, { maxByteLength: 2 });
  new Uint8Array(resizable)[0] = 77;
  const out = api.deserialize(api.serialize(resizable));
  return out instanceof ArrayBuffer && out.byteLength === 1 && out.maxByteLength === 2 && out.resizable === true && new Uint8Array(out)[0] === 77;
});
try { api.deserialize(Buffer.from('ff105f', 'hex')); failures.push('future-wire-version: accepted'); }
catch (e) { if (e.code !== 'ERR_HOME_UNSUPPORTED') failures.push('future-wire-version: ' + String(e)); else passed.push('future-wire-version'); }
check('heap-stats-and-absent-surfaces', () => {
  const stats = typeof api.getHeapStatistics === 'function' ? api.getHeapStatistics() : null;
  const statsOk = stats === null || (stats.total_heap_size > 0 && stats.used_heap_size > 0);
  return statsOk && api.Serializer === undefined;
});
console.log('HOME V8 PROFILE RESULTS ' + JSON.stringify({ groups: passed.length + failures.length, passed: passed.length, failures }));
if (failures.length) throw new Error('Serialization profile guard failed');
console.log('HOME V8 PROFILE 9 GUARDS OK');
