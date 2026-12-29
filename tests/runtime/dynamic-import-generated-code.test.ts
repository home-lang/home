import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const AsyncFunction = Object.getPrototypeOf(async () => {}).constructor;
let tmpDir = '';
let modPath = '';

beforeAll(() => {
  tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-dyn-generated-'));
  modPath = path.join(tmpDir, 'value.ts');
  fs.writeFileSync(modPath, 'export const value: number = 42;\nexport default { token: Symbol() };\n');
});

afterAll(() => {
  if (tmpDir) fs.rmSync(tmpDir, { recursive: true, force: true });
});

describe('dynamic import() in code made at runtime', () => {
  const makers: [string, (specifier: string) => Promise<any>][] = [
    ['Function', specifier => new Function('s', 'return import(s)')(specifier)],
    ['AsyncFunction', specifier => new AsyncFunction('s', 'const module = await import(s); return module')(specifier)],
    ['indirect eval', specifier => (0, eval)(`import(${JSON.stringify(specifier)})`)],
    ['direct eval', specifier => eval(`import(${JSON.stringify(specifier)})`)],
  ];

  for (const [name, load] of makers) {
    test(`${name} loads files and builtins, sharing the module instance`, async () => {
      const direct = await import(modPath);
      const generated = await load(modPath);
      expect(generated.value).toBe(42);
      expect(generated.default).toBe(direct.default);
      expect((await load('node:path')).join('a', 'b')).toBe(path.join('a', 'b'));
    });

    test(`${name} rejects a module that does not exist`, async () => {
      await expect(load(path.join(tmpDir, 'missing.ts'))).rejects.toThrow();
    });
  }
});
