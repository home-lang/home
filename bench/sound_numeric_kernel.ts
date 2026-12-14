// Benchmark kernel for RFC #817: Machine Number Types for Sound TypeScript.
//
// Compares a 20M-iteration linear congruential PRNG + integer checksum loop in:
//   1. Plain TypeScript (`number` — IEEE-754 double arithmetic, modulo 2^32)
//   2. Home Sound TypeScript (`i32` — lowered with `sound_jit_int_arith_hints`
//      to `Math.imul` / `| 0` on JIT and direct 32-bit integer instructions on AOT)
//
// Run with: `bun bench/sound_numeric_kernel.ts`

// Ambient sound-mode machine numeric type aliases so standard TS/Bun runs this file directly.
type i32 = number;

export function checksumPlain(iterations: number, seed: number): number {
  let state = seed;
  let acc = 0;
  for (let i = 0; i < iterations; i++) {
    state = (state * 1664525 + 1013904223) % 4294967296;
    acc = (acc + state) % 4294967296;
  }
  return acc;
}

// Sound-mode typed source (erases to plain JS; under `sound_jit_int_arith_hints`
// or AOT lowers directly to 32-bit integer `imul` + `add`):
export function checksumI32(iterations: i32, seed: i32): i32 {
  let state: i32 = seed | 0;
  let acc: i32 = 0;
  for (let i: i32 = 0; i < iterations; i = (i + 1) | 0) {
    state = (Math.imul(state, 1664525) + 1013904223) | 0;
    acc = (acc + state) | 0;
  }
  return acc;
}

if (import.meta.main) {
  const N = 20_000_000;
  // Warm up JIT tiers
  checksumPlain(100_000, 1);
  checksumI32(100_000, 1);

  const t0 = performance.now();
  const rPlain = checksumPlain(N, 123456789);
  const plainMs = performance.now() - t0;

  const t1 = performance.now();
  const rI32 = checksumI32(N, 123456789);
  const i32Ms = performance.now() - t1;

  console.log(
    JSON.stringify(
      {
        iterations: N,
        plain_ms: Number(plainMs.toFixed(2)),
        i32_sound_ms: Number(i32Ms.toFixed(2)),
        speedup: Number((plainMs / i32Ms).toFixed(2)),
        plain_result: rPlain,
        i32_result: rI32 >>> 0,
      },
      null,
      2,
    ),
  );
}
