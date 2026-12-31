#!/usr/bin/env bun

import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { arch, cpus, platform, release, tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";

const BENCH_DIR = import.meta.dir;
const REPO_ROOT = resolve(BENCH_DIR, "../..");

const KERNELS = [
  {
    arg: "500000",
    c: "c/nbody.c",
    expected: "-0.169075164 -0.169096567",
    js: "js/nbody.mjs",
    name: "nbody",
    quickArg: "5000",
    rust: "rust/nbody.rs",
  },
  {
    arg: "10",
    c: "c/fannkuch-redux.c",
    expected: "73196 38",
    js: "js/fannkuch-redux.mjs",
    name: "fannkuch-redux",
    quickArg: "7",
    rust: "rust/fannkuch-redux.rs",
  },
  {
    arg: "15",
    c: "c/binary-trees.c",
    expected: "131071 6247776 65535",
    js: "js/binary-trees.mjs",
    name: "binary-trees",
    quickArg: "10",
    rust: "rust/binary-trees.rs",
  },
  {
    arg: "1000",
    c: "c/spectral-norm.c",
    expected: "1.274224148",
    js: "js/spectral-norm.mjs",
    name: "spectral-norm",
    quickArg: "100",
    rust: "rust/spectral-norm.rs",
  },
  {
    arg: "1600",
    c: "c/mandelbrot.c",
    expected: "1600 75d62014",
    js: "js/mandelbrot.mjs",
    name: "mandelbrot",
    quickArg: "200",
    rust: "rust/mandelbrot.rs",
  },
  {
    arg: "200",
    expected: null,
    js: "js/json-roundtrip.mjs",
    name: "json-roundtrip",
    quickArg: "20",
  },
  {
    arg: "200000",
    expected: null,
    js: "js/regex-redux.mjs",
    name: "regex-redux",
    quickArg: "20000",
  },
  {
    arg: "1000",
    expected: null,
    js: "js/http-throughput.mjs",
    name: "http-throughput",
    quickArg: "200",
  },
];

function which(binary) {
  const probe = spawnSync("which", [binary], { encoding: "utf8" });
  if (probe.status !== 0) return null;
  const line = (probe.stdout || "").trim().split("\n")[0];
  return line && existsSync(line) ? line : null;
}

function captureVersion(cmd, args = ["--version"]) {
  const res = spawnSync(cmd, args, { encoding: "utf8", timeout: 10_000 });
  const text = `${res.stdout || ""}\n${res.stderr || ""}`.trim();
  return text.split("\n")[0]?.trim() || "unknown";
}

function detectRuntimes(selected) {
  const found = [];
  const want = (id) => !selected || selected.has(id);

  const homeCandidates = [
    process.env.HOME_BIN,
    resolve(REPO_ROOT, "zig-out/bin/home"),
    which("home"),
  ].filter(Boolean);
  const homeBin = homeCandidates.find((p) => existsSync(p));
  const homeAotBin = process.env.HOME_AOT_BIN && existsSync(process.env.HOME_AOT_BIN)
    ? process.env.HOME_AOT_BIN
    : null;
  if (want("home-aot") && (homeAotBin || homeBin)) {
    found.push({
      aotCliBin: homeAotBin,
      homeBin,
      id: "home-aot",
      kind: "home-aot",
      label: "Home (AOT)",
      version: homeBin ? captureVersion(homeBin, ["--version"]) : "ts-aot",
    });
  }
  if (want("home") && homeBin) {
    found.push({
      id: "home",
      kind: "js",
      label: "Home (JIT)",
      runArgs: (script, arg) => [homeBin, "run", script, arg],
      version: captureVersion(homeBin, ["--version"]),
    });
  }

  const bunBin = which("bun");
  if (want("bun") && bunBin) {
    found.push({
      id: "bun",
      kind: "js",
      label: "Bun",
      runArgs: (script, arg) => [bunBin, script, arg],
      version: captureVersion(bunBin, ["--version"]),
    });
  }

  const nodeBin = which("node");
  if (want("node") && nodeBin) {
    found.push({
      id: "node",
      kind: "js",
      label: "Node.js",
      runArgs: (script, arg) => [nodeBin, script, arg],
      version: captureVersion(nodeBin, ["--version"]),
    });
  }

  const denoBin = which("deno");
  if (want("deno") && denoBin) {
    found.push({
      id: "deno",
      kind: "js",
      label: "Deno",
      runArgs: (script, arg) => [denoBin, "run", "--allow-net", script, arg],
      version: captureVersion(denoBin, ["--version"]),
    });
  }

  const ccBin = which("clang") || which("gcc") || which("cc");
  if (want("c") && ccBin) {
    found.push({
      ccBin,
      id: "c",
      kind: "c",
      label: "C (-O3)",
      version: captureVersion(ccBin, ["--version"]),
    });
  }

  const rustcBin = which("rustc");
  if (want("rust") && rustcBin) {
    found.push({
      id: "rust",
      kind: "rust",
      label: "Rust (-O)",
      rustcBin,
      version: captureVersion(rustcBin, ["--version"]),
    });
  }

  return found;
}

function parseMaxRssKb(stderr) {
  if (platform() === "darwin") {
    // `/usr/bin/time -l` reports maximum resident set size in bytes on macOS
    const m = stderr.match(/(\d+)\s+maximum resident set size/i);
    return m ? Math.round(Number(m[1]) / 1024) : null;
  }
  // GNU `/usr/bin/time -v` reports Maximum resident set size (kbytes)
  const m = stderr.match(/Maximum resident set size \(kbytes\):\s*(\d+)/i);
  return m ? Number(m[1]) : null;
}

function measureOnce(cmdArgs, timeoutMs = 60_000) {
  const hasTime = existsSync("/usr/bin/time");
  const fullCmd = hasTime
    ? ["/usr/bin/time", platform() === "darwin" ? "-l" : "-v", ...cmdArgs]
    : cmdArgs;

  const t0 = performance.now();
  const proc = spawnSync(fullCmd[0], fullCmd.slice(1), {
    encoding: "utf8",
    killSignal: "SIGKILL",
    timeout: timeoutMs,
  });
  const ms = performance.now() - t0;

  if (proc.error || proc.status !== 0) {
    const firstStderrLine = (proc.stderr || "")
      .split("\n")
      .map((l) => l.trim())
      .find((l) => l.length > 0 && !/^\d+\.\d+\s+real\b/.test(l)) || "";
    return {
      error: proc.error ? String(proc.error) : firstStderrLine || `exit ${proc.status}`,
      ms,
      ok: false,
      rssKb: null,
      stdout: (proc.stdout || "").trim(),
    };
  }

  return {
    ms,
    ok: true,
    rssKb: hasTime ? parseMaxRssKb(proc.stderr || "") : null,
    stdout: (proc.stdout || "").trim(),
  };
}

function median(values) {
  const sorted = [...values].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  return sorted.length % 2 === 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
}

function mean(values) {
  return values.reduce((acc, v) => acc + v, 0) / values.length;
}

function stddev(values) {
  if (values.length < 2) return 0;
  const avg = mean(values);
  const variance = values.reduce((acc, v) => acc + (v - avg) ** 2, 0) / (values.length - 1);
  return Math.sqrt(variance);
}

function compileNative(runtime, kernel, buildDir) {
  if (runtime.kind === "home-aot") {
    if (kernel.name === "http-throughput") return null;
    const src = resolve(BENCH_DIR, kernel.js);
    const out = join(buildDir, `${kernel.name}-home-aot`);
    const cmd = runtime.aotCliBin
      ? [runtime.aotCliBin, src, "-O3", "-o", out]
      : [runtime.homeBin, "compile", src, "--aot", "--trim", "-o", out];
    const res = spawnSync(cmd[0], cmd.slice(1), {
      cwd: REPO_ROOT,
      encoding: "utf8",
      timeout: 60_000,
    });
    if (res.status !== 0 || !existsSync(out)) return null;
    if (platform() === "darwin") {
      spawnSync("codesign", ["--sign", "-", "--force", out], { encoding: "utf8", timeout: 10_000 });
    }
    return out;
  }
  if (runtime.kind === "c") {
    if (!kernel.c) return null;
    const src = resolve(BENCH_DIR, kernel.c);
    const out = join(buildDir, `${kernel.name}-c`);
    const res = spawnSync(
      runtime.ccBin,
      ["-O3", "-ffp-contract=off", "-DNDEBUG", src, "-lm", "-o", out],
      {
        encoding: "utf8",
        timeout: 30_000,
      },
    );
    if (res.status !== 0) {
      throw new Error(`Failed compiling ${src}: ${res.stderr}`);
    }
    return out;
  }
  if (runtime.kind === "rust") {
    if (!kernel.rust) return null;
    const src = resolve(BENCH_DIR, kernel.rust);
    const out = join(buildDir, `${kernel.name}-rs`);
    const res = spawnSync(runtime.rustcBin, ["-C", "opt-level=3", src, "-o", out], {
      encoding: "utf8",
      timeout: 60_000,
    });
    if (res.status !== 0) {
      throw new Error(`Failed compiling ${src}: ${res.stderr}`);
    }
    return out;
  }
  return null;
}

function parseCli(argv) {
  const opts = {
    jsonOut: null,
    kernels: null,
    quick: false,
    rounds: 5,
    runtimes: null,
    warmup: 1,
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--quick") opts.quick = true;
    else if (arg === "--rounds" && argv[i + 1]) opts.rounds = Math.max(1, Number(argv[++i]));
    else if (arg === "--warmup" && argv[i + 1]) opts.warmup = Math.max(0, Number(argv[++i]));
    else if (arg === "--json" && argv[i + 1]) opts.jsonOut = resolve(argv[++i]);
    else if (arg === "--kernels" && argv[i + 1]) {
      opts.kernels = new Set(argv[++i].split(",").map((s) => s.trim()).filter(Boolean));
    } else if (arg === "--runtimes" && argv[i + 1]) {
      opts.runtimes = new Set(argv[++i].split(",").map((s) => s.trim()).filter(Boolean));
    }
  }
  return opts;
}

function main() {
  const opts = parseCli(process.argv.slice(2));
  const runtimes = detectRuntimes(opts.runtimes);
  if (runtimes.length === 0) {
    console.error("No supported runtimes detected.");
    process.exit(1);
  }

  const kernels = KERNELS.filter((k) => !opts.kernels || opts.kernels.has(k.name));
  const cpuInfo = cpus();
  const metadata = {
    arch: arch(),
    cores: cpuInfo.length,
    cpuModel: cpuInfo[0]?.model?.trim() || "unknown",
    platform: `${platform()} ${release()}`,
    quick: opts.quick,
    rounds: opts.rounds,
    runtimes: Object.fromEntries(runtimes.map((r) => [r.id, { label: r.label, version: r.version }])),
    timestamp: new Date().toISOString(),
    warmup: opts.warmup,
  };

  const buildDir = mkdtempSync(join(tmpdir(), "home-compute-bench-"));
  const results = [];

  try {
    for (const kernel of kernels) {
      const arg = opts.quick ? kernel.quickArg : kernel.arg;
      const entries = [];
      for (const rt of runtimes) {
        if (rt.kind === "js") {
          entries.push({
            cmd: rt.runArgs(resolve(BENCH_DIR, kernel.js), arg),
            runtime: rt,
          });
        } else {
          const bin = compileNative(rt, kernel, buildDir);
          if (bin) entries.push({ cmd: [bin, arg], runtime: rt });
        }
      }

      const samples = new Map(entries.map((e) => [e.runtime.id, { error: null, ms: [], rssKb: [], stdout: null }]));
      let referenceOutput = opts.quick ? null : kernel.expected;

      // Warmup
      for (let w = 0; w < opts.warmup; w++) {
        for (const entry of entries) {
          const bucket = samples.get(entry.runtime.id);
          if (bucket.error) continue;
          const probe = measureOnce(entry.cmd);
          if (!probe.ok) {
            bucket.error = probe.error;
            continue;
          }
          if (referenceOutput === null) referenceOutput = probe.stdout;
          else if (probe.stdout !== referenceOutput) {
            bucket.error = `checksum mismatch (got "${probe.stdout}", expected "${referenceOutput}")`;
          }
        }
      }

      // Rotating same-machine rounds
      for (let r = 0; r < opts.rounds; r++) {
        for (let offset = 0; offset < entries.length; offset++) {
          const entry = entries[(r + offset) % entries.length];
          const bucket = samples.get(entry.runtime.id);
          if (bucket.error) continue;
          const run = measureOnce(entry.cmd);
          if (!run.ok) {
            bucket.error = run.error;
            continue;
          }
          if (referenceOutput === null) referenceOutput = run.stdout;
          else if (run.stdout !== referenceOutput) {
            bucket.error = `checksum mismatch (got "${run.stdout}", expected "${referenceOutput}")`;
            continue;
          }
          bucket.ms.push(run.ms);
          if (run.rssKb !== null) bucket.rssKb.push(run.rssKb);
          bucket.stdout = run.stdout;
        }
      }

      const byRuntime = {};
      for (const entry of entries) {
        const b = samples.get(entry.runtime.id);
        if (b.error || b.ms.length === 0) {
          byRuntime[entry.runtime.id] = { error: b.error || "no samples" };
        } else {
          byRuntime[entry.runtime.id] = {
            maxMs: Number(Math.max(...b.ms).toFixed(2)),
            meanMs: Number(mean(b.ms).toFixed(2)),
            medianMs: Number(median(b.ms).toFixed(2)),
            medianRssMb: b.rssKb.length > 0 ? Number((median(b.rssKb) / 1024).toFixed(1)) : null,
            minMs: Number(Math.min(...b.ms).toFixed(2)),
            stddevMs: Number(stddev(b.ms).toFixed(2)),
          };
        }
      }

      results.push({
        arg,
        checksum: referenceOutput,
        kernel: kernel.name,
        runtimes: byRuntime,
      });
    }
  } finally {
    rmSync(buildDir, { force: true, recursive: true });
  }

  // Print clean Markdown summary
  console.log(`# Home Compute Benchmark (${metadata.timestamp})`);
  console.log(
    `Machine: ${metadata.cpuModel} (${metadata.cores} cores) | OS: ${metadata.platform} (${metadata.arch}) | Rounds: ${metadata.rounds} (warmup: ${metadata.warmup})`,
  );
  console.log("");
  for (const rt of runtimes) {
    console.log(`- **${rt.label}** (\`${rt.id}\`): ${rt.version}`);
  }
  console.log("");
  const headers = ["Kernel", "Scale", ...runtimes.map((r) => `${r.label} (ms / MB)`), "Home vs C"];
  console.log(`| ${headers.join(" | ")} |`);
  console.log(`| ${headers.map(() => "---").join(" | ")} |`);
  for (const row of results) {
    const cells = [row.kernel, `\`${row.arg}\``];
    for (const rt of runtimes) {
      const m = row.runtimes[rt.id];
      if (!m) {
        cells.push("—");
      } else if (m.error) {
        cells.push(`FAIL (${m.error.slice(0, 48)})`);
      } else {
        const rss = m.medianRssMb !== null ? `${m.medianRssMb} MB` : "n/a";
        cells.push(`${m.medianMs} ± ${m.stddevMs} (${rss})`);
      }
    }
    const homeM = row.runtimes["home-aot"] && !row.runtimes["home-aot"].error
      ? row.runtimes["home-aot"]
      : row.runtimes.home;
    const cM = row.runtimes.c;
    cells.push(
      homeM && !homeM.error && cM && !cM.error
        ? `${(homeM.medianMs / cM.medianMs).toFixed(2)}x`
        : "—",
    );
    console.log(`| ${cells.join(" | ")} |`);
  }

  if (opts.jsonOut) {
    mkdirSync(dirname(opts.jsonOut), { recursive: true });
    writeFileSync(opts.jsonOut, `${JSON.stringify({ metadata, results }, null, 2)}\n`, "utf8");
    console.log(`\nWrote JSON artifact: ${opts.jsonOut}`);
  }
}

main();
