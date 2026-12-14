//! Lightweight zero-dependency emitter facade for `packages/ts_aot` (Epic #1070).
//!
//! Exposes only the low-level assemblers, object writers, DWARF generator, and target triple
//! definitions without pulling in Home's AST, type checker, or kernel codegen backends.

pub const arm64 = @import("arm64.zig");
pub const x64 = @import("x64.zig");
pub const macho = @import("macho.zig");
pub const elf = @import("elf.zig");
pub const dwarf = @import("dwarf.zig");
pub const native_target = @import("native_target.zig");
pub const NativeTarget = native_target.NativeTarget;
pub const NativeArch = native_target.NativeArch;
pub const NativeOs = native_target.NativeOs;
pub const NativeAbi = native_target.NativeAbi;
