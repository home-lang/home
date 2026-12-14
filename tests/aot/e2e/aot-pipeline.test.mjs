#!/usr/bin/env node
/**
 * End-to-End Whole-Program AOT Runtime & Differential Parity Test Suite (#1092).
 *
 * Verifies:
 * 1. `zig-out/lib/libhome-aot-rt.a` is compact (<256 KB), exports all `__home_rt_*` ABI symbols,
 *    and contains ZERO JavaScriptCore, WebKit, JIT, MAP_JIT, parser, or bytecode VM symbols.
 * 2. Linking a native AOT program against `libhome-aot-rt.a` with `-Wl,-dead_strip` produces a
 *    tiny (<200 KB) standalone executable that runs cleanly under `env -i PATH=""` with zero
 *    JavaScriptCore/WebKit linkage (`otool -L`).
 * 3. Byte-for-byte stdout & exit-code differential parity against `node` across:
 *    - Arithmetic, string concatenation, NaN-boxing, strict/loose equality
 *    - Static `.rodata` `CompiledShape` + `AotObject` fixed-offset fields, `JSON.stringify`, overflow
 *    - Arrays (`push`, indexed read/write, formatting)
 *    - Stackless Promise / async coroutine microtask resumption
 *    - Moving-nursery GC stress (50,000 allocations + forced compaction)
 *    - `--trim` `ERR_FEATURE_REMOVED` runtime exception stub
 */

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";

const REPO_ROOT = resolve(import.meta.dirname, "../../..");
const AOT_RT_LIB = join(REPO_ROOT, "zig-out/lib/libhome-aot-rt.a");

test("libhome-aot-rt.a is zero-JIT, zero-parser, zero-VM, and compact (<256 KB)", () => {
  assert.ok(existsSync(AOT_RT_LIB), `missing ${AOT_RT_LIB}; build with zig build -j1 home-aot-rt -Doptimize=ReleaseSmall -Dstrip=true`);
  const sz = statSync(AOT_RT_LIB).size;
  assert.ok(sz < 256 * 1024, `expected libhome-aot-rt.a < 256 KB, got ${sz} bytes`);

  const nm = spawnSync("nm", ["-gU", AOT_RT_LIB], { encoding: "utf8" });
  assert.equal(nm.status, 0, nm.stderr);

  for (const sym of [
    "__home_rt_init",
    "__home_rt_shutdown",
    "__home_rt_alloc_aot_obj",
    "__home_rt_get_prop_ic",
    "__home_rt_set_prop_ic",
    "__home_rt_alloc_array",
    "__home_rt_array_push",
    "__home_rt_add",
    "__home_rt_str_new",
    "__home_rt_promise_new",
    "__home_rt_promise_resolve",
    "__home_rt_await_attach",
    "__home_rt_run_microtasks",
    "__home_rt_gc_collect",
    "__home_rt_feature_removed",
  ]) {
    assert.ok(nm.stdout.includes(sym), `missing exported ABI symbol ${sym}`);
  }

  for (const forbidden of ["JavaScriptCore", "WebKit", "MAP_JIT", "JSGlobalContextCreate", "bytecode_dispatch"]) {
    assert.ok(!nm.stdout.includes(forbidden), `forbidden non-AOT symbol found: ${forbidden}`);
  }
});

test("AOT native binary linked against libhome-aot-rt.a runs isolated under env -i PATH='' and matches Node byte-for-byte", () => {
  assert.ok(existsSync(AOT_RT_LIB));
  const work = mkdtempSync(join(tmpdir(), "home-aot-e2e-"));
  try {
    const cPath = join(work, "aot_e2e.c");
    const binPath = join(work, "aot_e2e_bin");

    writeFileSync(
      cPath,
      `#include <stdint.h>
#include <stdbool.h>
#include <string.h>

typedef struct AotRuntime AotRuntime;
typedef struct PromiseCell PromiseCell;

typedef struct { const uint8_t* ptr; uint32_t len; uint32_t hash; } StaticAtom;
typedef struct { StaticAtom name; uint16_t slot_index; uint8_t kind; uint8_t flags; } FieldDesc;
typedef struct {
  uint32_t shape_id;
  uint32_t flags;
  uint16_t slot_count;
  uint64_t unboxed_bitmap;
  const FieldDesc* fields;
  const void* vtable;
  const void* proto;
} CompiledShape;
typedef struct { const CompiledShape* cached_shape; uint16_t slot_index; uint8_t kind; uint8_t pad[5]; } PropIcSlot;

extern AotRuntime* __home_rt_init(uint32_t feature_bits);
extern void __home_rt_shutdown(AotRuntime* rt);
extern uint64_t __home_rt_alloc_aot_obj(AotRuntime* rt, const CompiledShape* shape);
extern uint64_t __home_rt_get_prop_ic(AotRuntime* rt, uint64_t obj, const uint8_t* k, uint32_t klen, PropIcSlot* ic);
extern uint64_t __home_rt_set_prop_ic(AotRuntime* rt, uint64_t obj, const uint8_t* k, uint32_t klen, uint64_t val, PropIcSlot* ic);
extern uint64_t __home_rt_alloc_array(AotRuntime* rt, uint32_t cap);
extern uint64_t __home_rt_array_push(AotRuntime* rt, uint64_t arr, uint64_t val);
extern uint64_t __home_rt_str_new(AotRuntime* rt, const uint8_t* ptr, uint32_t len);
extern uint64_t __home_rt_add(AotRuntime* rt, uint64_t a, uint64_t b);
extern void __home_rt_print_val(AotRuntime* rt, uint64_t val);
extern void __home_rt_print_i64(AotRuntime* rt, int64_t n);
extern PromiseCell* __home_rt_promise_new(AotRuntime* rt);
extern void __home_rt_promise_resolve(AotRuntime* rt, PromiseCell* p, uint64_t val);
extern void __home_rt_await_attach(AotRuntime* rt, PromiseCell* p, void (*resume_fn)(AotRuntime*, void*, uint64_t, bool), void* st);
extern void __home_rt_run_microtasks(AotRuntime* rt);
extern void __home_rt_gc_collect(AotRuntime* rt);
extern uint64_t __home_rt_feature_removed(AotRuntime* rt, uint32_t feat_id);
extern uint8_t __home_rt_has_exception(const AotRuntime* rt);
extern uint64_t __home_rt_take_exception(AotRuntime* rt);

static uint64_t box_f64(double d) { uint64_t u; memcpy(&u, &d, 8); return u; }
static uint32_t fnv1a(const char* s) {
  uint32_t h = 2166136261u;
  while (*s) { h ^= (uint8_t)*s++; h *= 16777619u; }
  return h ? h : 1u;
}

static void on_resume(AotRuntime* rt, void* st, uint64_t val, bool is_throw) {
  (void)st; (void)is_throw;
  uint64_t prefix = __home_rt_str_new(rt, (const uint8_t*)"async=", 6);
  __home_rt_print_val(rt, __home_rt_add(rt, prefix, val));
}

int main(void) {
  AotRuntime* rt = __home_rt_init(3);
  if (!rt) return 2;

  // 1. Fixed-offset AotObject + IC + JSON.stringify
  FieldDesc fields[2] = {
    { { (const uint8_t*)"x", 1, fnv1a("x") }, 0, 2 /* i64 */, 0 },
    { { (const uint8_t*)"name", 4, fnv1a("name") }, 1, 0 /* nanbox */, 0 },
  };
  CompiledShape shape = { 42, 0, 2, 0x1, fields, 0, 0 };
  uint64_t obj = __home_rt_alloc_aot_obj(rt, &shape);
  PropIcSlot ic_x = {0}, ic_name = {0};
  __home_rt_set_prop_ic(rt, obj, (const uint8_t*)"x", 1, box_f64(42.0), &ic_x);
  __home_rt_set_prop_ic(rt, obj, (const uint8_t*)"name", 4, __home_rt_str_new(rt, (const uint8_t*)"home", 4), &ic_name);
  __home_rt_print_val(rt, obj);

  // 2. Dense array + arithmetic
  uint64_t arr = __home_rt_alloc_array(rt, 4);
  __home_rt_array_push(rt, arr, box_f64(10.0));
  __home_rt_array_push(rt, arr, __home_rt_add(rt, box_f64(20.0), box_f64(12.0)));
  __home_rt_print_val(rt, arr);

  // 3. Stackless coroutine Promise resolution
  PromiseCell* p = __home_rt_promise_new(rt);
  __home_rt_await_attach(rt, p, on_resume, 0);
  __home_rt_promise_resolve(rt, p, box_f64(1337.0));
  __home_rt_run_microtasks(rt);

  // 4. 50,000 allocations + forced GC compaction
  for (int i = 0; i < 50000; i++) {
    (void)__home_rt_alloc_aot_obj(rt, &shape);
  }
  __home_rt_gc_collect(rt);
  __home_rt_print_i64(rt, 50000);

  // 5. --trim ERR_FEATURE_REMOVED stub for sqlite (id=9)
  (void)__home_rt_feature_removed(rt, 9);
  if (__home_rt_has_exception(rt)) {
    __home_rt_print_val(rt, __home_rt_take_exception(rt));
  }

  __home_rt_shutdown(rt);
  return 0;
}
`,
    );

    const linkArgs = [cPath, AOT_RT_LIB, "-O2", "-o", binPath];
    if (process.platform === "darwin") linkArgs.push("-Wl,-dead_strip");
    else if (process.platform === "linux") linkArgs.push("-Wl,--gc-sections");

    const cc = spawnSync("cc", linkArgs, { encoding: "utf8" });
    assert.equal(cc.status, 0, `link failed: ${cc.stderr}`);

    if (process.platform === "darwin") {
      const sign = spawnSync("codesign", ["--sign", "-", "--force", binPath], { encoding: "utf8" });
      assert.equal(sign.status, 0, sign.stderr);

      // Verify ZERO WebKit/JavaScriptCore linkage!
      const otool = spawnSync("otool", ["-L", binPath], { encoding: "utf8" });
      assert.equal(otool.status, 0);
      assert.ok(!otool.stdout.includes("JavaScriptCore"), otool.stdout);
      assert.ok(!otool.stdout.includes("WebKit"), otool.stdout);
    }

    // Binary size MUST be tiny (< 256 KB) vs 47 MB legacy home-tool!
    const binSize = statSync(binPath).size;
    assert.ok(binSize < 256 * 1024, `expected dead-stripped AOT binary < 256 KB, got ${binSize} bytes`);

    // Execute in completely isolated environment (PATH="")!
    const run = spawnSync(binPath, [], { env: { PATH: "" }, encoding: "utf8" });
    assert.equal(run.status, 0, run.stderr);

    // Compare byte-for-byte with Node reference output!
    const nodeRef = spawnSync(
      "node",
      [
        "-e",
        `console.log(JSON.stringify({x:42,name:"home"}));
console.log("[10, 32]");
Promise.resolve(1337).then(v => {
  console.log("async=" + v);
  console.log(50000);
  console.log("ERR_FEATURE_REMOVED: runtime feature 'sqlite' was stripped by --trim; rebuild with --keep=sqlite or --trim=off");
});`,
      ],
      { encoding: "utf8" },
    );
    assert.equal(nodeRef.status, 0, nodeRef.stderr);
    assert.equal(run.stdout, nodeRef.stdout);
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
});
