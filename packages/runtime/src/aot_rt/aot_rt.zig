//! Root module for Home's Zero-JIT Modular AOT Runtime (`libhome-aot-rt`, Epic #1070 / Phase 1).

pub const nanbox = @import("nanbox.zig");
pub const compiled_shape = @import("compiled_shape.zig");
pub const compiled_array = @import("compiled_array.zig");
pub const stackmap = @import("stackmap.zig");
pub const feature_mask = @import("feature_mask.zig");
pub const abi = @import("abi.zig");

pub const Value = nanbox.Value;
pub const StrCell = nanbox.StrCell;
pub const CompiledShape = compiled_shape.CompiledShape;
pub const AotObjectHeader = compiled_shape.AotObjectHeader;
pub const AotHeap = stackmap.AotHeap;
pub const AotRuntime = abi.AotRuntime;
pub const RuntimeFeatureMask = feature_mask.RuntimeFeatureMask;

comptime {
    // Ensure exported C ABI symbols are retained when built as `libhome-aot-rt.a`.
    _ = abi;
}

test {
    _ = nanbox;
    _ = compiled_shape;
    _ = compiled_array;
    _ = stackmap;
    _ = feature_mask;
    _ = abi;
    _ = @import("http_request.zig");
    _ = @import("path_posix.zig");
    _ = @import("path_win32.zig");
}
