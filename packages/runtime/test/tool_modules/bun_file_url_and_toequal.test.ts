import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

let tmpDir = '';

beforeAll(() => {
  tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-bun-file-url-'));
});

afterAll(() => {
  if (tmpDir) fs.rmSync(tmpDir, { recursive: true, force: true });
});

describe('Bun.file and Bun.write with file: URLs', () => {
  test('round-trips text, stat, exists, and percent-encoded paths via URL', async () => {
    const filePath = path.join(tmpDir, 'hello world.txt');
    const url = new URL('file://' + encodeURI(filePath));
    const written = await Bun.write(url, 'hello from file url');
    expect(written).toBe(19);

    const file = Bun.file(url);
    expect(file.name).toBe(filePath);
    expect(await file.exists()).toBe(true);
    expect(await file.text()).toBe('hello from file url');
    const st = await file.stat();
    expect(st.size).toBe(19);
    await file.unlink();
    expect(fs.existsSync(filePath)).toBe(false);
    expect(await Bun.file(url).exists()).toBe(false);
  });

  test('resolves relative file URLs via import.meta.url', async () => {
    const selfFile = Bun.file(new URL('./bun_file_url_and_toequal.test.ts', import.meta.url));
    expect(await selfFile.exists()).toBe(true);
    const content = await selfFile.text();
    expect(content).toContain('round-trips text, stat, exists');
  });

  test('rejects non-file URLs with TypeError', () => {
    expect(() => Bun.file(new URL('https://example.com/file.txt'))).toThrow(TypeError);
  });
});

describe('expect toEqual vs toStrictEqual sparse arrays and undefined properties', () => {
  test('toEqual ignores undefined-valued own properties while toStrictEqual distinguishes them', () => {
    class Node {
      a = 1;
      b: number | undefined = undefined;
    }
    expect({ a: 1, b: undefined }).toEqual({ a: 1 });
    expect({ a: 1 }).toEqual({ a: 1, b: undefined });
    expect(new Node()).toEqual({ a: 1 });
    expect({ a: 1, b: undefined }).not.toStrictEqual({ a: 1 });
    expect(new Node()).not.toStrictEqual({ a: 1, b: undefined });
  });

  test('sparse arrays preserve holes and fail when compared against non-undefined values', () => {
    expect([,]).toEqual([,]);
    expect([1, ,]).toEqual([1, undefined]);
    expect([1, ,]).not.toStrictEqual([1, undefined]);
    expect([1, 2]).not.toEqual([1, ,]);
    expect([1, 2]).not.toStrictEqual([1, ,]);
    expect([, , ,]).toHaveLength(3);
  });
});
