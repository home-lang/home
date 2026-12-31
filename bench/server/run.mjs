#!/usr/bin/env bun

import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, rmSync, statSync, writeFileSync } from "node:fs";
import http from "node:http";
import { arch, cpus, platform, release, tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";

const BENCH_DIR = import.meta.dir;
const REPO_ROOT = resolve(BENCH_DIR, "../..");

function which(binary) {
  const res = spawnSync("which", [binary], { encoding: "utf8" });
  if (res.status !== 0) return null;
  const line = (res.stdout || "").trim().split("\n")[0];
  return line && existsSync(line) ? line : null;
}

function captureVersion(cmd, args = ["--version"]) {
  const res = spawnSync(cmd, args, { encoding: "utf8", timeout: 10_000 });
  const text = `${res.stdout || ""}\n${res.stderr || ""}`.trim();
  return text.split("\n")[0]?.trim() || "unknown";
}

function readRssKb(pid) {
  const res = spawnSync("ps", ["-o", "rss=", "-p", String(pid)], { encoding: "utf8" });
  if (res.status !== 0) return null;
  const n = Number.parseInt((res.stdout || "").trim(), 10);
  return Number.isFinite(n) ? n : null;
}

function httpGetOnce(port, agent) {
  return new Promise((resolveReq, rejectReq) => {
    const req = http.request(
      { agent, host: "127.0.0.1", method: "GET", path: "/health", port },
      (res) => {
        let body = "";
        res.on("data", (c) => {
          body += c;
        });
        res.on("end", () => resolveReq({ body, status: res.statusCode ?? 0 }));
      },
    );
    req.on("error", rejectReq);
    req.end();
  });
}

function spawnAndWaitReady(cmd, timeoutMs = 10_000) {
  return new Promise((resolveReady, rejectReady) => {
    const t0 = performance.now();
    const child = spawn(cmd[0], cmd.slice(1), {
      detached: true,
      env: { ...process.env, PORT: "0" },
      stdio: ["ignore", "pipe", "pipe"],
    });
    let buf = "";
    let errBuf = "";
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      try {
        process.kill(-child.pid, "SIGKILL");
      } catch {}
      rejectReady(new Error(`Timed out waiting for READY (${errBuf.slice(0, 200)})`));
    }, timeoutMs);

    const cleanup = () => {
      clearTimeout(timer);
    };

    child.stderr.on("data", (d) => {
      errBuf += d.toString();
    });

    child.stdout.on("data", (d) => {
      buf += d.toString();
      const match = buf.match(/READY\s+(\d+)/);
      if (match && !settled) {
        settled = true;
        cleanup();
        resolveReady({ child, port: Number.parseInt(match[1], 10), t0 });
      }
    });

    child.on("exit", (code) => {
      if (!settled) {
        settled = true;
        cleanup();
        rejectReady(new Error(`Process exited early (${code}): ${errBuf.slice(0, 200)}`));
      }
    });
  });
}

function killGroup(child) {
  if (!child?.pid) return;
  try {
    process.kill(-child.pid, "SIGKILL");
  } catch {
    try {
      child.kill("SIGKILL");
    } catch {}
  }
}

function median(values) {
  const sorted = [...values].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  return sorted.length % 2 === 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
}

async function measureLane(lane, opts) {
  const coldStarts = [];
  let rps = null;
  let peakRssKb = null;

  for (let i = 0; i < opts.coldRuns; i++) {
    const { child, port, t0 } = await spawnAndWaitReady(lane.cmd);
    try {
      const first = await httpGetOnce(port, false);
      const coldMs = performance.now() - t0;
      if (first.status !== 200 || first.body.trim() !== '{"ok":true}') {
        throw new Error(`Unexpected response: ${first.status} ${first.body}`);
      }
      coldStarts.push(coldMs);

      // Measure throughput + peak RSS on the final spawn
      if (i === opts.coldRuns - 1) {
        const agent = new http.Agent({ keepAlive: false, maxSockets: opts.concurrency });
        let issued = 0;
        let maxRss = readRssKb(child.pid) ?? 0;
        const loadStart = performance.now();

        async function worker() {
          while (issued < opts.requests) {
            issued++;
            const res = await httpGetOnce(port, agent);
            if (res.status !== 200) throw new Error(`HTTP ${res.status}`);
            if (issued % 50 === 0) {
              const rss = readRssKb(child.pid);
              if (rss !== null && rss > maxRss) maxRss = rss;
            }
          }
        }

        await Promise.all(Array.from({ length: opts.concurrency }, () => worker()));
        const loadSec = (performance.now() - loadStart) / 1000;
        const finalRss = readRssKb(child.pid);
        if (finalRss !== null && finalRss > maxRss) maxRss = finalRss;
        agent.destroy();
        rps = Math.round(opts.requests / loadSec);
        peakRssKb = maxRss > 0 ? maxRss : null;
      }
    } finally {
      killGroup(child);
    }
  }

  return {
    binarySizeMb: lane.binarySizeBytes !== null ? Number((lane.binarySizeBytes / (1024 * 1024)).toFixed(2)) : null,
    coldStartMs: Number(median(coldStarts).toFixed(2)),
    id: lane.id,
    label: lane.label,
    peakRssMb: peakRssKb !== null ? Number((peakRssKb / 1024).toFixed(1)) : null,
    rps,
    version: lane.version,
  };
}

function prepareLanes(buildDir, selected) {
  const lanes = [];
  const want = (id) => !selected || selected.has(id);
  const jsServer = resolve(BENCH_DIR, "server.mjs");

  const homeCandidates = [
    process.env.HOME_BIN,
    resolve(REPO_ROOT, "zig-out/bin/home"),
    which("home"),
  ].filter((p) => p && existsSync(p));
  const homeBin = homeCandidates[0];
  const homeAotBin = process.env.HOME_AOT_BIN && existsSync(process.env.HOME_AOT_BIN)
    ? process.env.HOME_AOT_BIN
    : null;

  if (want("home-aot") && (homeAotBin || homeBin)) {
    const out = join(buildDir, "server-home-aot");
    const cmd = homeAotBin
      ? [homeAotBin, jsServer, "-O3", "-o", out]
      : [homeBin, "compile", jsServer, "--aot", "--trim", "-o", out];
    const res = spawnSync(cmd[0], cmd.slice(1), {
      cwd: REPO_ROOT,
      encoding: "utf8",
      timeout: 60_000,
    });
    if (res.status === 0 && existsSync(out)) {
      if (platform() === "darwin") {
        spawnSync("codesign", ["--sign", "-", "--force", out], { encoding: "utf8", timeout: 10_000 });
      }
      lanes.push({
        binarySizeBytes: statSync(out).size,
        cmd: [out],
        id: "home-aot",
        label: "Home --aot",
        version: homeBin ? captureVersion(homeBin, ["--version"]) : "ts-aot",
      });
    } else {
      lanes.push({
        error: (res.stderr || res.stdout || `exit ${res.status}`).trim().split("\n")[0],
        id: "home-aot",
        label: "Home --aot",
        version: homeBin ? captureVersion(homeBin, ["--version"]) : "ts-aot",
      });
    }
  }

  if (want("home-compile") && homeBin) {
    const out = join(buildDir, "server-home");
    const res = spawnSync(homeBin, ["build", jsServer, "--compile", "--outfile", out], {
      encoding: "utf8",
      timeout: 30_000,
    });
    if (res.status === 0 && existsSync(out)) {
      lanes.push({
        binarySizeBytes: statSync(out).size,
        cmd: [out],
        id: "home-compile",
        label: "Home --compile",
        version: captureVersion(homeBin, ["--version"]),
      });
    } else {
      lanes.push({
        error: (res.stderr || res.stdout || `exit ${res.status}`).trim().split("\n")[0],
        id: "home-compile",
        label: "Home --compile",
        version: captureVersion(homeBin, ["--version"]),
      });
    }
  }

  if (want("home-bytecode") && homeBin) {
    const out = join(buildDir, "server-home-bc");
    const res = spawnSync(homeBin, ["build", jsServer, "--compile", "--bytecode", "--outfile", out], {
      encoding: "utf8",
      timeout: 30_000,
    });
    if (res.status === 0 && existsSync(out)) {
      lanes.push({
        binarySizeBytes: statSync(out).size,
        cmd: [out],
        id: "home-bytecode",
        label: "Home --compile --bytecode",
        version: captureVersion(homeBin, ["--version"]),
      });
    } else {
      lanes.push({
        error: (res.stderr || res.stdout || `exit ${res.status}`).trim().split("\n")[0],
        id: "home-bytecode",
        label: "Home --compile --bytecode",
        version: captureVersion(homeBin, ["--version"]),
      });
    }
  }

  const bunBin = which("bun");
  if (want("bun-compile") && bunBin) {
    const out = join(buildDir, "server-bun");
    const res = spawnSync(bunBin, ["build", jsServer, "--compile", "--outfile", out], {
      encoding: "utf8",
      timeout: 30_000,
    });
    if (res.status === 0 && existsSync(out)) {
      lanes.push({
        binarySizeBytes: statSync(out).size,
        cmd: [out],
        id: "bun-compile",
        label: "Bun --compile",
        version: captureVersion(bunBin, ["--version"]),
      });
    }
  }

  const nodeBin = which("node");
  if (want("node") && nodeBin) {
    lanes.push({
      binarySizeBytes: null,
      cmd: [nodeBin, jsServer],
      id: "node",
      label: "Node.js",
      version: captureVersion(nodeBin, ["--version"]),
    });
  }

  const denoBin = which("deno");
  if (want("deno-compile") && denoBin) {
    const out = join(buildDir, "server-deno");
    const res = spawnSync(denoBin, ["compile", "--allow-net", "--allow-env", "-o", out, jsServer], {
      encoding: "utf8",
      timeout: 30_000,
    });
    if (res.status === 0 && existsSync(out)) {
      lanes.push({
        binarySizeBytes: statSync(out).size,
        cmd: [out],
        id: "deno-compile",
        label: "Deno compile",
        version: captureVersion(denoBin, ["--version"]),
      });
    }
  }

  const ccBin = which("clang") || which("gcc") || which("cc");
  if (want("c") && ccBin) {
    const out = join(buildDir, "server-c");
    const res = spawnSync(ccBin, ["-O3", "-DNDEBUG", resolve(BENCH_DIR, "c/server.c"), "-o", out], {
      encoding: "utf8",
      timeout: 30_000,
    });
    if (res.status === 0 && existsSync(out)) {
      lanes.push({
        binarySizeBytes: statSync(out).size,
        cmd: [out],
        id: "c",
        label: "C (-O3)",
        version: captureVersion(ccBin, ["--version"]),
      });
    }
  }

  const rustcBin = which("rustc");
  if (want("rust") && rustcBin) {
    const out = join(buildDir, "server-rust");
    const res = spawnSync(rustcBin, ["-C", "opt-level=3", resolve(BENCH_DIR, "rust/server.rs"), "-o", out], {
      encoding: "utf8",
      timeout: 60_000,
    });
    if (res.status === 0 && existsSync(out)) {
      lanes.push({
        binarySizeBytes: statSync(out).size,
        cmd: [out],
        id: "rust",
        label: "Rust (-O)",
        version: captureVersion(rustcBin, ["--version"]),
      });
    }
  }

  return lanes;
}

function parseCli(argv) {
  const opts = {
    coldRuns: 5,
    concurrency: 8,
    jsonOut: null,
    lanes: null,
    requests: 500,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--cold-runs" && argv[i + 1]) opts.coldRuns = Math.max(1, Number(argv[++i]));
    else if (a === "--requests" && argv[i + 1]) opts.requests = Math.max(1, Number(argv[++i]));
    else if (a === "--concurrency" && argv[i + 1]) opts.concurrency = Math.max(1, Number(argv[++i]));
    else if (a === "--json" && argv[i + 1]) opts.jsonOut = resolve(argv[++i]);
    else if (a === "--lanes" && argv[i + 1]) {
      opts.lanes = new Set(argv[++i].split(",").map((s) => s.trim()).filter(Boolean));
    }
  }
  return opts;
}

async function main() {
  const opts = parseCli(process.argv.slice(2));
  const cpuInfo = cpus();
  const metadata = {
    arch: arch(),
    coldRuns: opts.coldRuns,
    concurrency: opts.concurrency,
    cores: cpuInfo.length,
    cpuModel: cpuInfo[0]?.model?.trim() || "unknown",
    platform: `${platform()} ${release()}`,
    requests: opts.requests,
    timestamp: new Date().toISOString(),
  };

  const buildDir = mkdtempSync(join(tmpdir(), "home-server-bench-"));
  const results = [];
  try {
    const lanes = prepareLanes(buildDir, opts.lanes);
    for (const lane of lanes) {
      if (lane.error) {
        results.push({ error: lane.error, id: lane.id, label: lane.label, version: lane.version });
        continue;
      }
      try {
        results.push(await measureLane(lane, opts));
      } catch (err) {
        results.push({
          error: String(err instanceof Error ? err.message : err),
          id: lane.id,
          label: lane.label,
          version: lane.version,
        });
      }
    }
  } finally {
    rmSync(buildDir, { force: true, recursive: true });
  }

  console.log(`# Compiled Server Benchmark (${metadata.timestamp})`);
  console.log(
    `Machine: ${metadata.cpuModel} (${metadata.cores} cores) | OS: ${metadata.platform} (${metadata.arch}) | Cold runs: ${metadata.coldRuns} | Load: ${metadata.requests} reqs @ c=${metadata.concurrency}`,
  );
  console.log("");
  console.log("| Lane | Version | Binary Size | Cold Start (median) | Throughput | Peak RSS |");
  console.log("| --- | --- | --- | --- | --- | --- |");
  for (const r of results) {
    if (r.error) {
      console.log(`| ${r.label} | ${r.version} | — | FAIL (${r.error.slice(0, 64)}) | — | — |`);
    } else {
      const sz = r.binarySizeMb !== null ? `${r.binarySizeMb} MB` : "runtime";
      const rss = r.peakRssMb !== null ? `${r.peakRssMb} MB` : "n/a";
      console.log(`| ${r.label} | ${r.version} | ${sz} | ${r.coldStartMs} ms | ${r.rps} req/s | ${rss} |`);
    }
  }

  if (opts.jsonOut) {
    mkdirSync(dirname(opts.jsonOut), { recursive: true });
    writeFileSync(opts.jsonOut, `${JSON.stringify({ metadata, results }, null, 2)}\n`, "utf8");
    console.log(`\nWrote JSON artifact: ${opts.jsonOut}`);
  }
}

await main();
