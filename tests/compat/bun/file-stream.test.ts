// A stream of a file that cannot be read has to fail. It used to hand out empty chunks forever.
import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { createReadStream, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

let dir: string;
beforeAll(() => {
  dir = mkdtempSync(join(tmpdir(), 'home-file-stream-'));
});
afterAll(() => {
  rmSync(dir, { recursive: true, force: true });
});

/** The size of the whole stream, the code of its error, or `endless`. */
async function outcome(open: () => AsyncIterable<Uint8Array>) {
  let size = 0;
  let count = 0;
  try {
    for await (const chunk of open()) {
      size += chunk.length;
      if (++count > 100) return 'endless';
    }
  }
  catch (error) {
    return (error as { code?: string }).code;
  }
  return size;
}

async function firstRead(path: string) {
  try {
    return await Bun.file(path).stream().getReader().read();
  }
  catch (error) {
    return (error as { code?: string }).code;
  }
}

describe('Bun compatibility: file streams', () => {
  test('a missing file ends the stream with ENOENT', async () => {
    const path = join(dir, 'missing');
    expect(await outcome(() => Bun.file(path).stream())).toBe('ENOENT');
    expect(await outcome(() => createReadStream(path))).toBe('ENOENT');
    expect(await firstRead(path)).toBe('ENOENT');
  });

  test('a directory ends the stream with EISDIR', async () => {
    expect(await outcome(() => Bun.file(dir).stream())).toBe('EISDIR');
    expect(await firstRead(dir)).toBe('EISDIR');
  });

  test('a readable file is streamed whole', async () => {
    for (const size of [0, 5, 64 * 1024, 200_000]) {
      const path = join(dir, `size-${size}`);
      writeFileSync(path, Buffer.alloc(size, 1));
      expect(await outcome(() => Bun.file(path).stream())).toBe(size);
      expect(await outcome(() => createReadStream(path))).toBe(size);
    }
  });
});
