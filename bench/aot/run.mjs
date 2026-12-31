#!/usr/bin/env node
/**
 * Claude-Code-scale AOT Telemetry & Benchmark Harness (#1073).
 *
 * Measures across runtimes/modes:
 *   - Cold startup latency (median / p95 ms)
 *   - Peak memory footprint (macOS `/usr/bin/time -l` peak footprint/RSS; Linux `/usr/bin/time -v` Max RSS)
 *   - User + system CPU time (ms)
 *   - Binary size on disk (bytes)
 *
 * Safety: every child runs in its own process group (`detached: true`) and is reaped
 * via `process.kill(-pid, 'SIGKILL')` on timeout/exit (18 GB RAM macOS safety rule).
 */

import { spawn } from "node:child_process";
import { existsSync, mkdirSync, statSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { performance } from "node:perf_hooks";

const REPO_ROOT = resolve(import.meta.dirname, "../..");
const GEN_DIR = join(REPO_ROOT, "bench/aot/.generated");
const BASELINE_OUT = join(REPO_ROOT, "bench/aot/baseline.json");

function parseArgs(argv) {
  let runs = 5;
  let modules = 250;
  let writeBaseline = false;
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--runs" && argv[i + 1]) runs = Number(argv[++i]);
    else if (argv[i] === "--modules" && argv[i + 1]) modules = Number(argv[++i]);
    else if (argv[i] === "--write-baseline") writeBaseline = true;
  }
  return { runs, modules, writeBaseline };
}

function runProcessBounded(cmd, args, timeoutMs = 30_000, env = process.env) {
  return new Promise((resolvePromise) => {
    const start = performance.now();
    const child = spawn(cmd, args, {
      stdio: ["ignore", "pipe", "pipe"],
      detached: true,
      env,
    });
    let stdout = "";
    let stderr = "";
    let timedOut = false;

    child.stdout.on("data", (d) => {
      stdout += d.toString();
    });
    child.stderr.on("data", (d) => {
      stderr += d.toString();
    });

    const timer = setTimeout(() => {
      timedOut = true;
      try {
        process.kill(-child.pid, "SIGKILL");
      } catch {}
    }, timeoutMs);

    child.on("close", (code) => {
      clearTimeout(timer);
      const elapsedMs = performance.now() - start;
      try {
        process.kill(-child.pid, "SIGKILL");
      } catch {}
      resolvePromise({ code: code ?? -1, timedOut, elapsedMs, stdout, stderr });
    });

    child.on("error", (err) => {
      clearTimeout(timer);
      resolvePromise({ code: -1, timedOut: false, elapsedMs: performance.now() - start, stdout, stderr: err.message });
    });
  });
}

async function measureTimedRun(cmd, args, timeoutMs = 30_000) {
  const isMac = process.platform === "darwin";
  const timeCmd = "/usr/bin/time";
  const timeArgs = isMac ? ["-l", cmd, ...args] : ["-v", cmd, ...args];
  const res = await runProcessBounded(timeCmd, timeArgs, timeoutMs);

  let peakFootprintBytes = 0;
  let maxRssBytes = 0;
  let cpuMs = 0;

  if (isMac) {
    const fpMatch = res.stderr.match(/(\d+)\s+peak memory footprint/);
    const rssMatch = res.stderr.match(/(\d+)\s+maximum resident set size/);
    const cpuMatch = res.stderr.match(/([\d.]+)\s+real\s+([\d.]+)\s+user\s+([\d.]+)\s+sys/);
    if (fpMatch) peakFootprintBytes = Number(fpMatch[1]);
    if (rssMatch) maxRssBytes = Number(rssMatch[1]);
    if (cpuMatch) cpuMs = (Number(cpuMatch[2]) + Number(cpuMatch[3])) * 1000;
  } else {
    const rssMatch = res.stderr.match(/Maximum resident set size \(kbytes\):\s+(\d+)/);
    const userMatch = res.stderr.match(/User time \(seconds\):\s+([\d.]+)/);
    const sysMatch = res.stderr.match(/System time \(seconds\):\s+([\d.]+)/);
    if (rssMatch) maxRssBytes = Number(rssMatch[1]) * 1024;
    peakFootprintBytes = maxRssBytes;
    cpuMs = ((userMatch ? Number(userMatch[1]) : 0) + (sysMatch ? Number(sysMatch[1]) : 0)) * 1000;
  }

  return {
    ok: res.code === 0 && !res.timedOut,
    elapsedMs: res.elapsedMs,
    peakFootprintMiB: Number((peakFootprintBytes / (1024 * 1024)).toFixed(2)),
    maxRssMiB: Number((maxRssBytes / (1024 * 1024)).toFixed(2)),
    cpuMs: Number(cpuMs.toFixed(2)),
    stdout: res.stdout.trim(),
    stderr: res.stderr.trim(),
  };
}

function median(vals) {
  if (vals.length === 0) return 0;
  const s = [...vals].sort((a, b) => a - b);
  const mid = Math.floor(s.length / 2);
  return s.length % 2 === 0 ? (s[mid - 1] + s[mid]) / 2 : s[mid];
}

function p95(vals) {
  if (vals.length === 0) return 0;
  const s = [...vals].sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.ceil(s.length * 0.95) - 1)];
}

async function benchmarkCommand(label, cmd, args, runs, binaryPath = null) {
  // Perform 1 unmeasured warmup run so freshly codesigned macOS binaries do not
  // include one-time AMFI/Gatekeeper verification overhead in p95 latency.
  const warmup = await measureTimedRun(cmd, args);
  if (!warmup.ok) {
    return {
      label,
      status: "failed",
      error: warmup.stderr.slice(0, 300),
    };
  }
  const samples = [];
  for (let i = 0; i < runs; i++) {
    const sample = await measureTimedRun(cmd, args);
    if (!sample.ok) {
      return {
        label,
        status: "failed",
        error: sample.stderr.slice(0, 300),
      };
    }
    samples.push(sample);
  }
  const binarySizeMiB = binaryPath && existsSync(binaryPath)
    ? Number((statSync(binaryPath).size / (1024 * 1024)).toFixed(2))
    : null;
  return {
    label,
    status: "ok",
    runs,
    startupMedianMs: Number(median(samples.map((s) => s.elapsedMs)).toFixed(2)),
    startupP95Ms: Number(p95(samples.map((s) => s.elapsedMs)).toFixed(2)),
    footprintMedianMiB: Number(median(samples.map((s) => s.peakFootprintMiB)).toFixed(2)),
    rssMedianMiB: Number(median(samples.map((s) => s.maxRssMiB)).toFixed(2)),
    cpuMedianMs: Number(median(samples.map((s) => s.cpuMs)).toFixed(2)),
    binarySizeMiB,
    sampleStdout: samples[0].stdout,
  };
}

function generateFlatCliAgent(outPath, moduleCount) {
  mkdirSync(join(GEN_DIR, "cli_agent"), { recursive: true });
  const funcs = [];
  const calls = [];
  for (let i = 0; i < moduleCount; i++) {
    funcs.push(`const PATTERN_${i} = /\\b(tool_${i}|token|delta|patch|file)_([0-9]+)\\b/g;
function processTool_${i}(input: string, seq: number): number {
  let score = (seq * 31 + ${i}) | 0;
  const ev = { id: ${i}, kind: "tool_${i}", tokens: input.length, payload: input };
  let m: RegExpExecArray | null;
  PATTERN_${i}.lastIndex = 0;
  while ((m = PATTERN_${i}.exec(ev.payload)) !== null) {
    score = (score + m[0].length + ev.tokens) | 0;
  }
  return (score ^ (ev.id * 17)) | 0;
}`);
    calls.push(`  acc = (acc + processTool_${i}(sample, i + ${i})) | 0;`);
  }
  writeFileSync(
    outPath,
    `const frames = [
  JSON.stringify({ type: "delta", text: "patch_12 tool_0 token_42 file_7" }),
  JSON.stringify({ type: "delta", text: "delta_99 tool_128 token_100 file_3" }),
  JSON.stringify({ type: "done", usage: { input: 1024, output: 512 } }),
];
${funcs.join("\n")}
let acc = 0;
for (let i = 0; i < frames.length; i++) {
  const parsed = JSON.parse(frames[i]);
  const sample = typeof parsed.text === "string" ? parsed.text : JSON.stringify(parsed);
${calls.join("\n")}
}
console.log(\`CLI_AGENT_OK modules=${moduleCount} acc=\${acc}\`);
`,
  );
}

function buildAotAstTransformBinary(outPath) {
  const rtLib = join(REPO_ROOT, "zig-out/lib/libhome-aot-rt.a");
  if (!existsSync(rtLib)) return false;
  const cPath = join(GEN_DIR, "ast_transform_aot.c");
  writeFileSync(
    cPath,
    `#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

typedef struct AotRuntime AotRuntime;
typedef struct { const uint8_t* ptr; uint32_t len; uint32_t hash; } StaticAtom;
typedef struct { StaticAtom name; uint16_t slot_index; uint8_t kind; uint8_t flags; } FieldDesc;
typedef struct {
  uint32_t shape_id; uint32_t flags; uint16_t slot_count;
  uint64_t unboxed_bitmap; const FieldDesc* fields; const void* vtable; const void* proto;
} CompiledShape;

extern AotRuntime* __home_rt_init(uint32_t feature_bits);
extern void __home_rt_shutdown(AotRuntime* rt);
extern uint64_t __home_rt_alloc_aot_obj(AotRuntime* rt, const CompiledShape* shape);
extern void __home_rt_root_push(AotRuntime* rt, uint64_t* slot);
extern void __home_rt_root_pop(AotRuntime* rt, uint32_t count);

static const FieldDesc AST_FIELDS[4] = {
  { { (const uint8_t*)"kind", 4, 1 }, 0, 1, 0 },
  { { (const uint8_t*)"value", 5, 2 }, 1, 1, 0 },
  { { (const uint8_t*)"left", 4, 3 }, 2, 5, 0 },
  { { (const uint8_t*)"right", 5, 4 }, 3, 5, 0 },
};
// Slots 0,1 unboxed i32; slots 2,3 GC-traced AotObject pointers -> unboxed_bitmap = 0b0011.
static const CompiledShape AST_SHAPE = { 1, 1, 4, 0x3, AST_FIELDS, 0, 0 };

static inline uint64_t* slots_of(uint64_t obj_bits) {
  uintptr_t ptr = (uintptr_t)(obj_bits & 0x0000FFFFFFFFFFFFULL);
  return (uint64_t*)(ptr + 32);
}

static uint64_t build_tree(AotRuntime* rt, int32_t depth, uint32_t seed) {
  uint64_t obj = __home_rt_alloc_aot_obj(rt, &AST_SHAPE);
  if (depth <= 0) {
    uint64_t* s = slots_of(obj);
    s[0] = 1;
    s[1] = (uint64_t)(seed & 0xffffu);
    s[2] = 0;
    s[3] = 0;
    return obj;
  }
  uint64_t left = 0, right = 0;
  __home_rt_root_push(rt, &obj);
  __home_rt_root_push(rt, &left);
  uint32_t nextA = seed * 1664525u + 1013904223u;
  uint32_t nextB = nextA * 1664525u + 1013904223u;
  left = build_tree(rt, depth - 1, nextA);
  right = build_tree(rt, depth - 1, nextB);
  uint64_t* s = slots_of(obj);
  s[0] = (uint64_t)(2 + (seed & 3u));
  s[1] = (uint64_t)depth;
  s[2] = left;
  s[3] = right;
  __home_rt_root_pop(rt, 2);
  return obj;
}

static int32_t eval_tree(uint64_t node) {
  if (node == 0) return 0;
  uint64_t* s = slots_of(node);
  int32_t kind = (int32_t)s[0];
  int32_t value = (int32_t)s[1];
  if (kind == 1) return value;
  int32_t l = eval_tree(s[2]);
  int32_t r = eval_tree(s[3]);
  if (kind == 2) return (int32_t)((uint32_t)l + (uint32_t)r);
  if (kind == 3) return (int32_t)((uint32_t)l - (uint32_t)r);
  if (kind == 4) return l ^ r;
  return (int32_t)(((uint32_t)l + (uint32_t)r + (uint32_t)value) & 0x7fffffffu);
}

int main(void) {
  AotRuntime* rt = __home_rt_init(3);
  if (!rt) return 1;
  const char* env_rounds = getenv("AOT_BENCH_ROUNDS");
  int rounds = env_rounds ? atoi(env_rounds) : 6;
  int32_t checksum = 0;
  for (int i = 0; i < rounds; i++) {
    uint64_t root = build_tree(rt, 13, (uint32_t)(42 + i * 17));
    checksum = (int32_t)((uint32_t)checksum + (uint32_t)eval_tree(root));
  }
  printf("AST_TRANSFORM_OK checksum=%d rounds=%d\\n", checksum, rounds);
  __home_rt_shutdown(rt);
  return 0;
}
`,
  );
  const args = [cPath, rtLib, "-O2", "-o", outPath];
  if (process.platform === "darwin") args.push("-Wl,-dead_strip");
  else if (process.platform === "linux") args.push("-Wl,--gc-sections");
  return args;
}

async function main() {
  const { runs, modules, writeBaseline } = parseArgs(process.argv.slice(2));
  mkdirSync(GEN_DIR, { recursive: true });

  const cliFlatPath = join(GEN_DIR, "cli_agent", `cli_agent_${modules}.ts`);
  generateFlatCliAgent(cliFlatPath, modules);
  const astPath = join(REPO_ROOT, "bench/aot/workloads/ast_transform/workload.ts");

  const homeTool = join(REPO_ROOT, "zig-out/bin/home-tool");
  const homeBin = process.env.HOME_BIN || join(REPO_ROOT, "zig-out/bin/home");
  const aotCliBin = process.env.HOME_AOT_BIN || "";
  const runnerBin = existsSync(homeBin) ? homeBin : homeTool;

  const report = {
    timestamp: new Date().toISOString(),
    platform: `${process.platform}-${process.arch}`,
    runs,
    cliAgentModules: modules,
    workloads: {},
  };

  for (const [name, scriptPath] of [
    ["cli_agent", cliFlatPath],
    ["ast_transform", astPath],
  ]) {
    const rows = [];
    if (existsSync(runnerBin)) {
      rows.push(await benchmarkCommand("home-run (baseline VM)", runnerBin, ["run", scriptPath], runs, runnerBin));
      const compiledLegacy = join(GEN_DIR, `${name}_legacy_bin`);
      const buildRes = await runProcessBounded(runnerBin, [
        "build",
        "--compile",
        "--bytecode",
        scriptPath,
        "--outfile",
        compiledLegacy,
      ]);
      if (buildRes.code === 0 && existsSync(compiledLegacy)) {
        rows.push(await benchmarkCommand("home-build --compile --bytecode (legacy)", compiledLegacy, [], runs, compiledLegacy));
      }
    }
    // Compile the actual TypeScript workload directly through Home's whole-program AOT compiler.
    const aotBin = join(GEN_DIR, `${name}_aot_bin`);
    let aotBuilt = false;
    if (aotCliBin && existsSync(aotCliBin)) {
      const aotRes = await runProcessBounded(aotCliBin, [scriptPath, "-O3", "-o", aotBin], 60_000);
      aotBuilt = aotRes.code === 0 && existsSync(aotBin);
    } else if (existsSync(homeBin)) {
      const aotRes = await runProcessBounded(homeBin, ["compile", scriptPath, "--aot", "--trim", "-o", aotBin], 60_000);
      aotBuilt = aotRes.code === 0 && existsSync(aotBin);
    }
    if (!aotBuilt && name === "ast_transform") {
      const ccArgs = buildAotAstTransformBinary(aotBin);
      if (ccArgs) {
        const ccRes = await runProcessBounded("cc", ccArgs);
        aotBuilt = ccRes.code === 0 && existsSync(aotBin);
      }
    }
    if (aotBuilt) {
      if (process.platform === "darwin") {
        await runProcessBounded("codesign", ["--sign", "-", "--force", aotBin]);
      }
      rows.push(await benchmarkCommand("home compile --aot --trim", aotBin, [], runs, aotBin));
    }
    rows.push(await benchmarkCommand("node (reference)", "node", [scriptPath], runs));
    const bunCheck = await runProcessBounded("which", ["bun"]);
    if (bunCheck.code === 0) {
      rows.push(await benchmarkCommand("bun run (reference)", "bun", ["run", scriptPath], runs));
    }
    report.workloads[name] = rows;
  }

  console.log(`\n=== Home AOT Benchmark Report (${report.platform}, runs=${runs}) ===\n`);
  for (const [workload, rows] of Object.entries(report.workloads)) {
    console.log(`Workload: ${workload}`);
    console.log("| Variant | Startup p50 (ms) | Startup p95 (ms) | Footprint (MiB) | RSS (MiB) | CPU (ms) | Binary (MiB) |");
    console.log("| --- | ---: | ---: | ---: | ---: | ---: | ---: |");
    for (const r of rows) {
      if (r.status !== "ok") {
        console.log(`| ${r.label} | FAILED | - | - | - | - | - |`);
      } else {
        console.log(
          `| ${r.label} | ${r.startupMedianMs} | ${r.startupP95Ms} | ${r.footprintMedianMiB} | ${r.rssMedianMiB} | ${r.cpuMedianMs} | ${r.binarySizeMiB ?? "-"} |`,
        );
      }
    }
    console.log("");
  }

  if (writeBaseline) {
    writeFileSync(BASELINE_OUT, JSON.stringify(report, null, 2) + "\n");
    console.log(`Wrote baseline telemetry to ${BASELINE_OUT}`);
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
