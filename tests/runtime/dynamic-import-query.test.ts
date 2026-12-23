import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

let tmpDir = '';
let modPath = '';

beforeAll(() => {
  tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-dyn-query-'));
  modPath = path.join(tmpDir, 'counter.ts');
  fs.writeFileSync(
    modPath,
    `export const instanceToken = Symbol('copy');
export const metaUrl = import.meta.url;
export function tag() { return instanceToken; }
`,
  );
});

afterAll(() => {
  if (tmpDir) fs.rmSync(tmpDir, { recursive: true, force: true });
});

describe('compat dynamic import() URL queries and fragments', () => {
  test('evaluates distinct module copies per query suffix and caches repeated identical queries', async () => {
    const base = await import(modPath);
    const copy1a = await import(`${modPath}?copy=1`);
    const copy1b = await import(`${modPath}?copy=1`);
    const copy2 = await import(`${modPath}?copy=2`);

    expect(copy1a.tag).not.toBe(base.tag);
    expect(copy1a.tag).toBe(copy1b.tag);
    expect(copy2.tag).not.toBe(copy1a.tag);
    expect(copy1a.metaUrl).toContain('?copy=1');
    expect(copy2.metaUrl).toContain('?copy=2');
  });

  test('supports file: URL specifiers with query and fragment suffixes', async () => {
    const fileUrl = pathToFileURL(modPath).href;
    const withQuery = await import(`${fileUrl}?v=42#section`);
    expect(withQuery.metaUrl).toContain('counter.ts');
    expect(typeof withQuery.tag()).toBe('symbol');
  });
});
