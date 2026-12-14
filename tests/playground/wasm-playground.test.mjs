import { beforeAll, describe, expect, test } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { resolve } from "node:path";

import { PLAYGROUND_EXAMPLES } from "../../playground/examples.mjs";
import {
  decodeShareCode,
  encodeShareCode,
  formatWasmHex,
  HomeWasmCompiler,
  runHomeWasm,
} from "../../playground/home-playground.mjs";

const COMPILER_WASM = resolve(import.meta.dir, "../../zig-out/playground/home-compiler.wasm");

let compiler;

beforeAll(async () => {
  if (!existsSync(COMPILER_WASM)) {
    throw new Error(
      `Missing ${COMPILER_WASM}. Build it first with: zig build playground-wasm -Denable_jsc=false`,
    );
  }
  compiler = await HomeWasmCompiler.fromBytes(readFileSync(COMPILER_WASM));
});

describe("Home in-browser WebAssembly playground (#12)", () => {
  test("compiles and executes Hello World with string interpolation", async () => {
    const example = PLAYGROUND_EXAMPLES.find((e) => e.id === "hello");
    const compiled = compiler.compile(example.code);
    expect(compiled.ok).toBe(true);
    expect(Array.from(compiled.wasm.subarray(0, 8))).toEqual([0, 97, 115, 109, 1, 0, 0, 0]);
    expect(compiled.wat).toContain('(func $main (export "main")');
    expect(compiled.ast).toContain("FnDecl `main`");

    const run = await runHomeWasm(compiled.wasm);
    expect(run.stdout).toBe("Hello, Home!\nRunning compiled wasm32-wasi in 2026\n");
  });

  test("compiles and executes recursive Fibonacci with exported fib function", async () => {
    const example = PLAYGROUND_EXAMPLES.find((e) => e.id === "fibonacci");
    const compiled = compiler.compile(example.code);
    expect(compiled.ok).toBe(true);

    const run = await runHomeWasm(compiled.wasm);
    expect(run.stdout).toContain("fib(0) = 0\n");
    expect(run.stdout).toContain("fib(10) = 55\n");
    expect(run.exports.fib(20n)).toBe(6765n);
  });

  test("compiles and executes Prime Counter example", async () => {
    const example = PLAYGROUND_EXAMPLES.find((e) => e.id === "primes");
    const compiled = compiler.compile(example.code);
    expect(compiled.ok).toBe(true);

    const run = await runHomeWasm(compiled.wasm);
    expect(run.stdout).toBe("Primes up to 100: 25\n");
    expect(run.exports.is_prime(97n)).toBe(1n);
    expect(run.exports.is_prime(99n)).toBe(0n);
  });

  test("compiles and executes Collatz and Factorial examples", async () => {
    for (const [id, expected] of [
      ["collatz", "collatz(27) = 111 steps\ncollatz(871) = 178 steps\n"],
      ["factorial", "12! = 479001600\n"],
    ]) {
      const example = PLAYGROUND_EXAMPLES.find((e) => e.id === id);
      const compiled = compiler.compile(example.code);
      expect(compiled.ok).toBe(true);
      const run = await runHomeWasm(compiled.wasm);
      expect(run.stdout).toContain(expected);
    }
  });

  test("handles negative integers, booleans, break/continue, and arithmetic", async () => {
    const source = `
fn sum_odd_below(limit: int) -> int {
    let mut sum = 0
    let mut i = 0
    while true {
        i = i + 1
        if i >= limit {
            break
        }
        if i % 2 == 0 {
            continue
        }
        sum = sum + i
    }
    return sum
}

fn main() {
    let neg = -42
    print("neg=\${neg} flag=\${neg < 0} odd=\${sum_odd_below(10)}")
}
`;
    const compiled = compiler.compile(source);
    expect(compiled.ok).toBe(true);
    const run = await runHomeWasm(compiled.wasm);
    expect(run.stdout).toBe("neg=-42 flag=true odd=25\n");
  });

  test("reports structured parse errors without crashing compiler WASM", () => {
    const bad = compiler.compile("fn broken( { return }");
    expect(bad.ok).toBe(false);
    expect(bad.error).toContain("Parse error");

    // Compiler arena cleanly recovers for subsequent compilations.
    const good = compiler.compile('fn main() { print("recovered") }');
    expect(good.ok).toBe(true);
  });

  test("round-trips shareable URL code encoding and formats hex", () => {
    const sample = 'fn main() { print("Hello, 世界 🚀") }';
    const encoded = encodeShareCode(sample);
    expect(encoded).not.toMatch(/[+/=]/);
    expect(decodeShareCode(encoded)).toBe(sample);
    expect(formatWasmHex(new Uint8Array([0x00, 0x61, 0x73, 0x6d]))).toContain("00 61 73 6d");
  });
});
