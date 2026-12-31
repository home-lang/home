// A module read from the cache of emitted modules runs like one just emitted.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const root = mkdtempSync(join(tmpdir(), 'home-emit-cache-'));
try {
  const cache = join(root, 'cache');
  const large = join(root, 'app/large.ts');
  const source = last => `${Array.from({ length: 400 }, (_, i) => `export const value${i}: number = ${i === 399 ? last : i};`).join('\n')}
export const here = import.meta.url;
export const later = () => import('./small.ts');
export function fail(): never { throw new Error('from large'); }
`;
  mkdirSync(join(root, 'app'));
  writeFileSync(large, source(399));
  writeFileSync(join(root, 'app/small.ts'), 'export const small = true;\n');
  writeFileSync(join(root, 'app/entry.ts'), `import { fail, here, later, value399 } from './large.ts';
console.log(value399, here.endsWith('/app/large.ts'), (await later()).small);
try { fail(); } catch (error) { console.log(error.stack.split('\\n').find(line => line.includes('large.ts'))); }
`);
  const run = (env = {}) => {
    const { status, stdout, stderr } = spawnSync(process.execPath, ['run', 'entry.ts'], {
      cwd: join(root, 'app'), encoding: 'utf8', env: { ...process.env, XDG_CACHE_HOME: cache, HOME_DISABLE_SCRIPT_CACHE: '', ...env },
    });
    assert.equal(status, 0, stderr);
    return stdout;
  };
  const entries = () => existingEntries(join(cache, 'home-js-emit'));

  const plain = run({ HOME_DISABLE_SCRIPT_CACHE: '1' });
  assert.match(plain, /^399 true true\n.*large\.ts:403:/);
  assert.deepEqual(entries(), []);
  assert.equal(run(), plain);
  const kept = entries();
  assert.equal(kept.length, 1, 'only the large module is worth a file');
  assert.equal(run(), plain);
  assert.deepEqual(entries(), kept);

  // An entry that cannot be used is made again.
  writeFileSync(join(cache, 'home-js-emit', kept[0]), 'HOMEEMIT');
  assert.equal(run(), plain);
  assert.equal(run(), plain);
  assert.deepEqual(entries(), kept);

  // Another source is another entry.
  writeFileSync(large, source(1399));
  assert.equal(run(), plain.replace('399', '1399'));
  assert.equal(entries().length, 2);
} finally {
  rmSync(root, { recursive: true, force: true });
}
console.log('OK emitted modules kept between runs');

function existingEntries(directory) {
  try { return readdirSync(directory).sort(); }
  catch { return []; }
}
