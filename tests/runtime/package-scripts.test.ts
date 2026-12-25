import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

function makeFixtureProject() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-pkg-scripts-'));
  fs.mkdirSync(path.join(dir, 'node_modules', '.bin'), { recursive: true });
  fs.mkdirSync(path.join(dir, 'sub'), { recursive: true });

  fs.writeFileSync(
    path.join(dir, 'package.json'),
    JSON.stringify({
      name: 'fixture-scripts-pkg',
      version: '2.3.4',
      scripts: {
        predev: 'printf "PRE:%s\\n" "$npm_lifecycle_event"',
        dev: 'printf "DEV:%s:%s:%s\\n" "$npm_lifecycle_event" "$npm_package_name" "$npm_package_version"',
        postdev: 'printf "POST:%s\\n" "$npm_lifecycle_event"',
        echoArgs: 'printf "ARGS:%s\\n"',
        useBun: 'bun -e "console.log(\'FROM_BUN_SHIM\')"',
        useBunx: 'bunx my-tool hi',
        useNode: 'node -e "console.log(\'FROM_NODE_SHIM\')"',
        failCode: 'exit 42',
        useBin: 'my-tool from-script',
        noEnvLeak: 'printf "LEAK=%s\\n" "$SECRET_FROM_DOTENV"',
      },
    }),
  );
  fs.writeFileSync(path.join(dir, '.env'), 'SECRET_FROM_DOTENV=leaked\n');

  const toolPath = path.join(dir, 'node_modules', '.bin', 'my-tool');
  fs.writeFileSync(toolPath, '#!/bin/sh\nprintf "MY_TOOL:%s\\n" "$*"\n');
  fs.chmodSync(toolPath, 0o755);

  const jsToolPath = path.join(dir, 'node_modules', '.bin', 'js-tool');
  fs.writeFileSync(jsToolPath, '#!/usr/bin/env node\nconsole.log("JS_TOOL:" + process.argv.slice(2).join(","));\n');
  fs.chmodSync(jsToolPath, 0o755);

  return dir;
}

function runCli(args: string[], cwd: string, envOverride?: Record<string, string>) {
  // Strip any system bun/node from PATH so tests prove zero reliance on system bun.
  const baseEnv: Record<string, string> = {
    HOME: process.env.HOME || os.homedir(),
    TMPDIR: process.env.TMPDIR || os.tmpdir(),
    PATH: '/usr/bin:/bin',
  };
  return spawnSync(process.execPath, args, {
    cwd,
    env: Object.assign(baseEnv, envOverride || {}),
    encoding: 'utf8',
    timeout: 20000,
  });
}

describe('package scripts, home <name>, and home x without system bun (#1140)', () => {
  test('home run <script> runs pre/main/post lifecycle and sets npm_* env', () => {
    const dir = makeFixtureProject();
    try {
      const r = runCli(['run', 'dev'], dir);
      expect(r.status).toBe(0);
      expect(r.stdout).toBe('PRE:predev\nDEV:dev:fixture-scripts-pkg:2.3.4\nPOST:postdev\n');
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('home <name> and home --bun run <name> execute package.json scripts', () => {
    const dir = makeFixtureProject();
    try {
      const r1 = runCli(['dev'], dir);
      expect(r1.status).toBe(0);
      expect(r1.stdout).toBe('PRE:predev\nDEV:dev:fixture-scripts-pkg:2.3.4\nPOST:postdev\n');

      const r2 = runCli(['--bun', 'run', 'dev'], dir);
      expect(r2.status).toBe(0);
      expect(r2.stdout).toBe('PRE:predev\nDEV:dev:fixture-scripts-pkg:2.3.4\nPOST:postdev\n');

      // Subdirectory walks up to nearest package.json
      const r3 = runCli(['run', 'dev'], path.join(dir, 'sub'));
      expect(r3.status).toBe(0);
      expect(r3.stdout).toBe('PRE:predev\nDEV:dev:fixture-scripts-pkg:2.3.4\nPOST:postdev\n');
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('scripts resolve bun, bunx, node (when absent or --bun), and node_modules/.bin without system bun', () => {
    const dir = makeFixtureProject();
    try {
      const rBun = runCli(['run', 'useBun'], dir);
      expect(rBun.status).toBe(0);
      expect(rBun.stdout.trim()).toBe('FROM_BUN_SHIM');

      const rBunx = runCli(['run', 'useBunx'], dir);
      expect(rBunx.status).toBe(0);
      expect(rBunx.stdout.trim()).toBe('MY_TOOL:hi');

      const rNode = runCli(['--bun', 'run', 'useNode'], dir);
      expect(rNode.status).toBe(0);
      expect(rNode.stdout.trim()).toBe('FROM_NODE_SHIM');

      const rNodeFallback = runCli(['run', 'useNode'], dir);
      expect(rNodeFallback.status).toBe(0);
      expect(rNodeFallback.stdout.trim()).toBe('FROM_NODE_SHIM');

      const rBin = runCli(['run', 'useBin'], dir);
      expect(rBin.status).toBe(0);
      expect(rBin.stdout.trim()).toBe('MY_TOOL:from-script');
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('home x <tool> and bunx symlink execute local node_modules/.bin without system bun', () => {
    const dir = makeFixtureProject();
    try {
      const r1 = runCli(['x', 'my-tool', 'alpha', 'beta'], dir);
      expect(r1.status).toBe(0);
      expect(r1.stdout.trim()).toBe('MY_TOOL:alpha beta');

      const r2 = runCli(['--bun', 'x', 'js-tool', 'one', 'two'], dir);
      expect(r2.status).toBe(0);
      expect(r2.stdout.trim()).toBe('JS_TOOL:one,two');

      // Direct node_modules/.bin via `home run my-tool` and `home my-tool`
      const r3 = runCli(['run', 'my-tool', 'direct'], dir);
      expect(r3.status).toBe(0);
      expect(r3.stdout.trim()).toBe('MY_TOOL:direct');

      const r4 = runCli(['my-tool', 'bare'], dir);
      expect(r4.status).toBe(0);
      expect(r4.stdout.trim()).toBe('MY_TOOL:bare');
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test('propagates non-zero exit codes, missing script errors, and skips default .env', () => {
    const dir = makeFixtureProject();
    try {
      const rFail = runCli(['run', 'failCode'], dir);
      expect(rFail.status).toBe(42);

      const rMiss = runCli(['run', 'doesNotExist'], dir);
      expect(rMiss.status).toBe(1);
      expect(rMiss.stderr).toContain('Script not found');

      const rIfPres = runCli(['run', '--if-present', 'doesNotExist'], dir);
      expect(rIfPres.status).toBe(0);

      const rNoEnv = runCli(['run', 'noEnvLeak'], dir);
      expect(rNoEnv.status).toBe(0);
      expect(rNoEnv.stdout.trim()).toBe('LEAK=');
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });
});
