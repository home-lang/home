// Ported from bun/src/jsc/CachedBytecode.zig (upstream SHA fd0b6f1a271fca0b8124b69f230b100f4d636af6).
// MIT — see ../cli/LICENSE.bun.md.
//
// Provides both JSC cached-bytecode FFI bindings (`CachedBytecode`) and Home's
// standalone executable bytecode section format (`HOMEBC01`, #793).

const std = @import("std");

const String = @import("home").String;
const Format = enum { esm, cjs, iife };

/// Standalone `--compile --bytecode` section header magic & version (#793).
pub const section_magic = "HOMEBC01";
pub const section_version: u32 = 1;
pub const section_header_size: usize = 8 + 4 + 32 + 8; // magic + version + sha256 + payload_len

pub const SectionError = error{
    InvalidHeader,
    UnsupportedVersion,
    TruncatedPayload,
    ChecksumMismatch,
};

/// Encode pre-compiled payload bytes into a verified `HOMEBC01` bytecode section.
pub fn encodeSection(allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    var out = try allocator.alloc(u8, section_header_size + payload.len);
    @memcpy(out[0..8], section_magic);
    std.mem.writeInt(u32, out[8..12], section_version, .little);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload, &digest, .{});
    @memcpy(out[12..44], &digest);
    std.mem.writeInt(u64, out[44..52], @intCast(payload.len), .little);
    @memcpy(out[section_header_size..], payload);
    return out;
}

/// Validate a `HOMEBC01` bytecode section header and SHA-256 integrity, returning the payload slice.
pub fn decodeSection(bytes: []const u8) SectionError![]const u8 {
    if (bytes.len < section_header_size) return error.InvalidHeader;
    if (!std.mem.eql(u8, bytes[0..8], section_magic)) return error.InvalidHeader;
    const version = std.mem.readInt(u32, bytes[8..12], .little);
    if (version != section_version) return error.UnsupportedVersion;
    const payload_len: usize = @intCast(std.mem.readInt(u64, bytes[44..52], .little));
    if (bytes.len != section_header_size + payload_len) return error.TruncatedPayload;
    const payload = bytes[section_header_size..];
    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload, &actual, .{});
    if (!std.mem.eql(u8, &actual, bytes[12..44])) return error.ChecksumMismatch;
    return payload;
}

pub const CachedBytecode = opaque {
    extern fn generateCachedModuleByteCodeFromSourceCode(sourceProviderURL: *String, input_code: [*]const u8, inputSourceCodeSize: usize, outputByteCode: *?[*]u8, outputByteCodeSize: *usize, cached_bytecode: *?*CachedBytecode) bool;
    extern fn generateCachedCommonJSProgramByteCodeFromSourceCode(sourceProviderURL: *String, input_code: [*]const u8, inputSourceCodeSize: usize, outputByteCode: *?[*]u8, outputByteCodeSize: *usize, cached_bytecode: *?*CachedBytecode) bool;

    pub fn generateForESM(sourceProviderURL: *String, input: []const u8) ?struct { []const u8, *CachedBytecode } {
        var this: ?*CachedBytecode = null;

        var input_code_size: usize = 0;
        var input_code_ptr: ?[*]u8 = null;
        if (generateCachedModuleByteCodeFromSourceCode(sourceProviderURL, input.ptr, input.len, &input_code_ptr, &input_code_size, &this)) {
            return .{ input_code_ptr.?[0..input_code_size], this.? };
        }

        return null;
    }

    pub fn generateForCJS(sourceProviderURL: *String, input: []const u8) ?struct { []const u8, *CachedBytecode } {
        var this: ?*CachedBytecode = null;
        var input_code_size: usize = 0;
        var input_code_ptr: ?[*]u8 = null;
        if (generateCachedCommonJSProgramByteCodeFromSourceCode(sourceProviderURL, input.ptr, input.len, &input_code_ptr, &input_code_size, &this)) {
            return .{ input_code_ptr.?[0..input_code_size], this.? };
        }

        return null;
    }

    extern "c" fn CachedBytecode__deref(this: *CachedBytecode) void;
    pub fn deref(this: *CachedBytecode) void {
        return CachedBytecode__deref(this);
    }

    pub fn generate(format: anytype, input: []const u8, source_provider_url: *String) ?struct { []const u8, *CachedBytecode } {
        return switch (format) {
            .esm => generateForESM(source_provider_url, input),
            .cjs => generateForCJS(source_provider_url, input),
            else => null,
        };
    }

    pub const VTable = &std.mem.Allocator.VTable{
        .alloc = struct {
            pub fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
                _ = ctx;
                _ = len;
                _ = alignment;
                _ = ret_addr;
                @panic("Unexpectedly called CachedBytecode.alloc");
            }
        }.alloc,
        .free = struct {
            pub fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
                _ = buf;
                _ = alignment;
                _ = ret_addr;
                CachedBytecode__deref(@ptrCast(ctx));
            }
        }.free,
        .resize = &std.mem.Allocator.noResize,
        .remap = &std.mem.Allocator.noRemap,
    };

    pub fn allocator(this: *CachedBytecode) std.mem.Allocator {
        return .{
            .ptr = this,
            .vtable = VTable,
        };
    }

    pub fn isInstance(allocator_: std.mem.Allocator) bool {
        return allocator_.vtable == VTable;
    }
};

test "CachedBytecode is an opaque pointer-only type" {
    try std.testing.expect(@sizeOf(*CachedBytecode) == @sizeOf(usize));
}

test "Format enum tags" {
    try std.testing.expectEqual(@as(Format, .esm), Format.esm);
    try std.testing.expectEqual(@as(Format, .cjs), Format.cjs);
    try std.testing.expectEqual(@as(Format, .iife), Format.iife);
}

test "String stub is opaque pointer-sized" {
    try std.testing.expect(@sizeOf(*String) == @sizeOf(usize));
}
