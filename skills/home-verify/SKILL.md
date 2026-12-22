---
name: home-verify
description: Write, verify, and audit contracts (`requires`, `ensures`, loop `invariant`, `decreases`), proof certificates, and check-eliminating optimizations in Home (`.home` / `.hm` files). Use when closing `HM91xx` open goals, running `home verify`, or auditing `*.verdict.axioms`.
---

# Writing and Verifying Home Contracts

Home supports design-by-contract verification modeled on the lessons in `docs/docs/rfcs/0002-contracts-and-proof-verification.md`: function preconditions (`requires`), postconditions (`ensures`), inductive loop invariants (`invariant`), termination measures (`decreases`), proof-driven check elimination, an independent minimal certificate checker (`proof_cert`), and an explicit trust ledger (`*.verdict.axioms`).

## The Iterative Verification Loop

1. Write the function contracts (`requires`, `ensures`) and loop clauses (`invariant`, `decreases`) before optimizing the body.
2. Run targeted verification during iteration:
   ```sh
   home verify --only my_prefix path/to/file.home
   ```
   Use `--format=json` when parsing goals programmatically.
3. Read each open goal (`HM9101`–`HM9107`) together with its printed `facts in scope:`:
   - **`HM9101` (`ensures`)**: Postcondition not discharged on a return path. Check whether the body actually implies it, add a branch guard, or strengthen a loop `invariant` / callee `ensures` (callers never see callee bodies).
   - **`HM9102` (`callee_requires`)**: Call site did not establish a callee's `requires`. Establish it in the caller via a guard or caller `requires`.
   - **`HM9103` (`bounds`)**: Array/slice index `0 <= idx && idx < arr.len` not proved.
   - **`HM9104` (`div_non_zero`)**: Divisor `!= 0` not proved (discharging this elides the runtime div-by-zero panic guard in x86-64 codegen).
   - **`HM9105` (`overflow`)**: Checked arithmetic (`+!`, `-!`, `*!`) could overflow `i64` (discharging this elides the runtime overflow panic guard in x86-64 codegen).
   - **`HM9106` (`loop_invariant`)**: Loop invariant failed on entry (`invariant(entry)`) or inductive step (`invariant(step)`).
   - **`HM9107` (`loop_decreases`)**: Termination measure was not proved non-negative (`>= 0`) or did not strictly decrease (`next < old`).
4. Finish with a **full, unfiltered** verdict run with independent certificate rechecking and axiom audit:
   ```sh
   home verify --recheck --emit-axioms path/to/file.home
   ```
   `--only <prefix>` runs are always labeled `PARTIAL (non-verdict)` and must never be treated as a full verification verdict.

## Worked Example

```home
fn clamp(x: i32, lo: i32, hi: i32): i32
  requires lo <= hi
  ensures |r| r >= lo && r <= hi
{
  if (x < lo) { return lo }
  if (x > hi) { return hi }
  return x
}

fn count_up(n: i32): i32
  requires n >= 0 && n <= 1000
  ensures |r| r == n
{
  let mut i: i32 = 0
  while (i < n)
    invariant i >= 0 && i <= n
    decreases n - i
  {
    i = i + 1
  }
  return i
}
```

## Non-Negotiable Soundness & Anti-Gaming Rules

- **Never game verification**: Never manufacture a green `home verify` run by weakening an `ensures` clause, strengthening a public function's `requires` clause unexpectedly, adding `unsafe`/`extern` axioms, disabling `home.sound`, or filtering out failing functions with `--only`. If an obligation cannot be proved, report the exact `HM91xx` goal and blocker.
- **Keep contracts pure**: Contracts (`requires`, `ensures`, `invariant`, `decreases`) are checked outside `unsafe` contexts (even on `unsafe fn`) and may not mutate state, call impure builtins, or call `unsafe`/`extern` functions.
- **Audit the axiom ledger & recheck certificates**: Inspect `*.verdict.axioms` (`--emit-axioms`) for every `extern fn`, `unsafe fn`, `unsafe` block, inline `asm`, and remaining unproved contract. Use `--recheck` / `--emit-cert` so the minimal independent kernel (`packages/types/src/proof_cert.zig`) re-validates every emitted proof witness.
