import { afterEach, describe, expect, it } from 'bun:test';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tempDirs: string[] = [];

function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}

afterEach(() => {
  while (tempDirs.length > 0) {
    const dir = tempDirs.pop()!;
    rmSync(dir, { recursive: true, force: true });
  }
});

describe('Wave 14: node_modules tsconfig fallback, require(esm) module.exports, bundler ESM scope, and --workspaces run', () => {
  it('ignores missing tsconfig.json extends inside node_modules while preserving strict user tsconfig validation', () => {
    const root = makeTempDir('home-w14-tsconfig-');
    const pkgA = join(root, 'node_modules', 'pkg-a');
    const pkgB = join(root, 'node_modules', 'pkg-b');
    mkdirSync(pkgA, { recursive: true });
    mkdirSync(pkgB, { recursive: true });

    // Published package inside node_modules with a dev-only extends target not installed in consumers
    writeFileSync(join(pkgA, 'package.json'), JSON.stringify({ name: 'pkg-a', main: 'index.js' }));
    writeFileSync(join(pkgA, 'tsconfig.json'), JSON.stringify({ extends: '@nonexistent/dev-tsconfig' }));
    writeFileSync(join(pkgA, 'index.js'), 'module.exports = require("pkg-b/sub");\n');

    writeFileSync(join(pkgB, 'package.json'), JSON.stringify({ name: 'pkg-b', exports: { './sub': './sub.js' } }));
    writeFileSync(join(pkgB, 'sub.js'), 'module.exports = { answer: 42 };\n');

    const req = createRequire(join(root, 'entry.js'));
    expect(req('pkg-a')).toEqual({ answer: 42 });

    // Outside node_modules, a user tsconfig.json with a missing extends must still fail loudly
    const userDir = makeTempDir('home-w14-user-tsconfig-');
    writeFileSync(join(userDir, 'tsconfig.json'), JSON.stringify({ extends: '@missing/user-base' }));
    writeFileSync(join(userDir, 'index.js'), 'require("anything");\n');
    let failed = false;
    try {
      execFileSync(process.execPath, [join(userDir, 'index.js')], { stdio: 'pipe' });
    } catch {
      failed = true;
    }
    expect(failed).toBe(true);
  });

  it('unwraps ESM "module.exports" named export when loaded via CommonJS require()', async () => {
    const dir = makeTempDir('home-w14-req-esm-');
    const esmPath = join(dir, 'dual.mjs');
    writeFileSync(
      esmPath,
      [
        'const Yargs = (args) => ({ parsed: args });',
        'Yargs.version = "18.0.0";',
        'export default Yargs;',
        'export { Yargs as "module.exports" };',
      ].join('\n') + '\n',
    );

    const req = createRequire(join(dir, 'caller.cjs'));
    const first = req('./dual.mjs');
    expect(typeof first).toBe('function');
    expect(first(['--ok'])).toEqual({ parsed: ['--ok'] });
    expect(first.version).toBe('18.0.0');

    // Cached second require() must also unwrap module.exports
    const second = req('./dual.mjs');
    expect(second).toBe(first);

    // Dynamic ESM import still receives the full Module Namespace Object
    const ns = await import(esmPath);
    expect(typeof ns.default).toBe('function');
    expect(ns['module.exports']).toBe(first);
  });

  it('gives Bun.build bundled ESM modules their own scope so `const require` does not collide', async () => {
    const dir = makeTempDir('home-w14-bundler-scope-');
    const outDir = join(dir, 'dist');
    writeFileSync(join(dir, 'package.json'), JSON.stringify({ name: 'bundle-scope-test', type: 'module' }));
    writeFileSync(
      join(dir, 'helper.mjs'),
      [
        'import { createRequire } from "node:module";',
        'const require = createRequire(import.meta.url);',
        'const path = require("node:path");',
        'export const joined = path.posix.join("a", "b");',
      ].join('\n') + '\n',
    );
    writeFileSync(
      join(dir, 'entry.mjs'),
      'import { joined } from "./helper.mjs";\nexport default joined;\n',
    );

    const built = await Bun.build({
      entrypoints: [join(dir, 'entry.mjs')],
      outdir: outDir,
      target: 'bun',
    });
    expect(built.success).toBe(true);

    const bundlePath = join(outDir, 'entry.js');
    const imported = await import(bundlePath);
    expect(imported.default).toBe('a/b');
  });

  it('accepts optional `run` subcommand after `--workspaces`', () => {
    const dir = makeTempDir('home-w14-ws-run-');
    const pkgDir = join(dir, 'packages', 'alpha');
    mkdirSync(pkgDir, { recursive: true });
    writeFileSync(join(dir, 'package.json'), JSON.stringify({
      name: 'ws-root',
      workspaces: ['packages/*'],
    }));
    writeFileSync(join(pkgDir, 'package.json'), JSON.stringify({
      name: 'alpha',
      scripts: {
        build: 'echo WS_BUILD_OK',
      },
    }));

    const out = execFileSync(process.execPath, ['run', '--workspaces', 'run', 'build'], {
      cwd: dir,
      encoding: 'utf8',
    });
    expect(out).toContain('WS_BUILD_OK');
  });
});
