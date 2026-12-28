//! Fast-track .d.ts emitter via zig-dtsx (pantry install).
//!
//! Per TS_PARITY_PLAN section 0 / Phase 4. zig-dtsx publishes
//! 15.1×–19.5× faster `.d.ts` output than tsgo on single-file CLI
//! runs and 13.3–13.5× faster on multi-file projects (Apple M3 Pro,
//! Bun 1.3.11).
//!
//! Sourced from `pantry/@stacksjs/zig-dtsx/` — installed via
//! `pantry add @stacksjs/zig-dtsx`. The build wires the package in
//! through `zig_dtsx_root` and this file forwards calls.
//!
//! Routing logic (driver-side):
//!   - When `tsconfig.compilerOptions.isolatedDeclarations: true`:
//!     route through this fast path.
//!   - Otherwise: route through `d_ts_emit.zig` (symbol-driven
//!     re-printer that consults the type checker output).

const std = @import("std");
const dtsx = @import("zig_dtsx");

/// True at compile time when the real `@stacksjs/zig-dtsx` pantry package is linked
/// (false when compiled against the fallback stub `vendor/zig_dtsx_stub.zig`).
pub const have_dtsx: bool = !@hasDecl(dtsx, "is_stub");

pub const EmitError = error{
    OutOfMemory,
    InternalError,
};

/// Emit `.d.ts` output from `source` using zig-dtsx. Caller owns
/// the returned slice (allocated from `gpa`).
///
/// zig-dtsx's `processDeclarations` allocates `len + 1` bytes (for
/// a null terminator the FFI callers expect) but returns a slice
/// of `len`. Calling `gpa.free(slice)` on that mismatched length
/// trips the debug allocator's size-check. We dupe the bytes into
/// a properly-sized buffer here so the caller can free normally.
pub fn emit(gpa: std.mem.Allocator, source: []const u8) EmitError![]u8 {
    if (source.len == 0) return gpa.dupe(u8, "") catch error.OutOfMemory;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    var sc = dtsx.Scanner.init(arena_alloc, source, false, false);
    _ = sc.scan() catch return error.InternalError;

    const default_import_order = [_][]const u8{"bun"};
    const out = dtsx.processDeclarations(
        arena_alloc,
        gpa,
        sc.declarations.items,
        source,
        false,
        &default_import_order,
    ) catch return error.InternalError;
    // Always free the upstream null-terminated allocation using its actual size,
    // even if `gpa.dupe` fails with OutOfMemory.
    defer gpa.free(out.ptr[0 .. out.len + 1]);
    return gpa.dupe(u8, out) catch error.OutOfMemory;
}

// =============================================================================
// Tests
// =============================================================================

const T = std.testing;

test "fast .d.ts: have_dtsx says whether the real package produces output" {
    const out = try emit(T.allocator, "export declare const a: number;");
    defer T.allocator.free(out);
    try T.expectEqual(have_dtsx, std.mem.indexOf(u8, out, "a: number") != null);
}

test "fast .d.ts: empty source produces empty output" {
    const out = try emit(T.allocator, "");
    defer T.allocator.free(out);
    // zig-dtsx returns at minimum a null-terminator buffer.
    try T.expect(out.len == 0 or out[0] == 0);
}

test "fast .d.ts: declared function is preserved" {
    const out = try emit(T.allocator, "export function add(a: number, b: number): number { return a + b; }");
    defer T.allocator.free(out);
    // zig-dtsx emits a declaration; we verify it's nonempty and
    // contains the function name when the real upstream package is
    // wired in. The pantry/ directory is gitignored so fresh
    // checkouts pull the local stub, which returns an empty buffer —
    // skip the content check in that case so the build stays green
    // until pantry installs the real `@stacksjs/zig-dtsx` package.
    if (out.len == 0) return error.SkipZigTest;
    try T.expect(std.mem.indexOf(u8, out, "add") != null);
}
