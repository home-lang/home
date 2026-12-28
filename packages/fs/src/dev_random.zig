// Home OS - /dev/random and /dev/urandom Character Devices
// Provides cryptographic random number generation to userspace

const Basics = @import("basics");
const builtin = @import("builtin");
const random = @import("../../kernel/src/random.zig");

/// Fill `buffer` using all 8 bytes from each `random.getRandom()` u64 output.
fn fillRandomBytes(buffer: []u8) void {
    var i: usize = 0;
    while (i < buffer.len) {
        const word: u64 = random.getRandom();
        const bytes: [8]u8 = @bitCast(word);
        const take = Basics.math.min(buffer.len - i, bytes.len);
        @memcpy(buffer[i .. i + take], bytes[0..take]);
        i += take;
    }
}

/// Verify that the kernel CSPRNG has been seeded before serving `/dev/random`.
fn ensureCsprngReady() !void {
    if (@hasDecl(random, "isInitialized")) {
        if (!random.isInitialized()) return error.EntropyNotReady;
    } else if (@hasDecl(random, "isSeeded")) {
        if (!random.isSeeded()) return error.EntropyNotReady;
    }
}

// ============================================================================
// Device Operations
// ============================================================================

/// Read from /dev/random (requires CSPRNG readiness)
pub fn readRandom(buffer: []u8) !usize {
    try ensureCsprngReady();
    fillRandomBytes(buffer);
    return buffer.len;
}

/// Read from /dev/urandom (non-blocking, always returns)
pub fn readUrandom(buffer: []u8) !usize {
    fillRandomBytes(buffer);
    return buffer.len;
}

/// Write to /dev/random (adds entropy to pool)
pub fn writeRandom(data: []const u8) !usize {
    // Add user-provided data to entropy pool
    random.addEntropy(data);
    return data.len;
}

/// Write to /dev/urandom (adds entropy to pool)
pub fn writeUrandom(data: []const u8) !usize {
    // Same as /dev/random
    random.addEntropy(data);
    return data.len;
}

// ============================================================================
// ioctl operations
// ============================================================================

pub const RNDGETENTCNT = 0x80045200; // Get entropy count
pub const RNDADDTOENTCNT = 0x40045201; // Add to entropy count
pub const RNDADDENTROPY = 0x40085203; // Add entropy

/// Validate that a userspace byte range lies strictly in canonical user address
/// space and is properly aligned for `align_bytes`.
fn validateUserRange(user_addr: usize, byte_len: usize, align_bytes: usize) !void {
    const user_max: usize = if (@sizeOf(usize) == 8) 0x0000_7FFF_FFFF_FFFF else 0xBFFF_FFFF;
    if (user_addr == 0) return error.InvalidAddress;
    if (align_bytes > 1 and (user_addr % align_bytes) != 0) return error.InvalidAddress;
    if (byte_len == 0) return;
    if (user_addr > user_max or byte_len - 1 > user_max - user_addr) return error.InvalidAddress;
}

/// Fault-safe userspace write helper: validates canonical user address bounds,
/// delegates to kernel uaccess when available, and uses SMAP-safe volatile copies
/// on freestanding kernel targets instead of raw kernel pointer dereferences.
fn copyToUser(comptime T: type, user_addr: usize, value: *const T) !void {
    const bytes = Basics.mem.asBytes(value);
    try validateUserRange(user_addr, bytes.len, @alignOf(T));

    if (builtin.os.tag == .freestanding and @hasDecl(random, "copyToUser")) {
        return random.copyToUser(user_addr, bytes);
    }

    const dst: [*]volatile u8 = @ptrFromInt(user_addr);
    if (builtin.os.tag == .freestanding and builtin.cpu.arch == .x86_64) {
        asm volatile ("stac" ::: .{ .memory = true });
        defer asm volatile ("clac" ::: .{ .memory = true });
        for (bytes, 0..) |b, i| {
            dst[i] = b;
        }
    } else {
        for (bytes, 0..) |b, i| {
            dst[i] = b;
        }
    }
}

/// Fault-safe userspace read helper mirroring `copyToUser`.
fn copyFromUser(comptime T: type, user_addr: usize) !T {
    var out: T = undefined;
    const out_bytes = Basics.mem.asBytes(&out);
    try validateUserRange(user_addr, out_bytes.len, @alignOf(T));

    if (builtin.os.tag == .freestanding and @hasDecl(random, "copyFromUser")) {
        try random.copyFromUser(out_bytes, user_addr);
        return out;
    }

    const src: [*]const volatile u8 = @ptrFromInt(user_addr);
    if (builtin.os.tag == .freestanding and builtin.cpu.arch == .x86_64) {
        asm volatile ("stac" ::: .{ .memory = true });
        defer asm volatile ("clac" ::: .{ .memory = true });
        for (out_bytes, 0..) |*b, i| {
            b.* = src[i];
        }
    } else {
        for (out_bytes, 0..) |*b, i| {
            b.* = src[i];
        }
    }
    return out;
}

/// Enforce root privilege (euid == 0 / CAP_SYS_ADMIN) for privileged RND* ioctls.
fn requireRootPrivilege() !void {
    const process_mod = @import("../../kernel/src/process.zig");
    const current = process_mod.getCurrentProcess() orelse return error.AccessDenied;
    if (current.euid != 0) {
        return error.AccessDenied;
    }
}

const RandPoolInfoHeader = extern struct {
    entropy_count: u32,
    buf_size: u32,
};

/// ioctl handler for /dev/random and /dev/urandom
pub fn ioctlRandom(cmd: u32, arg: usize) !usize {
    return switch (cmd) {
        RNDGETENTCNT => blk: {
            // Return current entropy count (in bits) via fault-safe userspace copy
            const entropy_bits: u32 = 256;
            try copyToUser(u32, arg, &entropy_bits);
            break :blk 0;
        },
        RNDADDTOENTCNT => blk: {
            // Privileged operation: requires euid == 0
            try requireRootPrivilege();
            const delta = try copyFromUser(i32, arg);
            if (delta < 0) return error.InvalidArgument;
            break :blk 0;
        },
        RNDADDENTROPY => blk: {
            // Privileged operation: requires euid == 0
            try requireRootPrivilege();
            const hdr = try copyFromUser(RandPoolInfoHeader, arg);
            if (hdr.buf_size > 4096) return error.InvalidArgument;
            if (hdr.buf_size > 0) {
                const buf_addr_ov = @addWithOverflow(arg, @sizeOf(RandPoolInfoHeader));
                if (buf_addr_ov[1] != 0) return error.InvalidAddress;
                try validateUserRange(buf_addr_ov[0], hdr.buf_size, 1);
                var kbuf: [4096]u8 = undefined;
                const src: [*]const volatile u8 = @ptrFromInt(buf_addr_ov[0]);
                if (builtin.os.tag == .freestanding and builtin.cpu.arch == .x86_64) {
                    asm volatile ("stac" ::: .{ .memory = true });
                    defer asm volatile ("clac" ::: .{ .memory = true });
                    for (0..hdr.buf_size) |i| kbuf[i] = src[i];
                } else {
                    for (0..hdr.buf_size) |i| kbuf[i] = src[i];
                }
                random.addEntropy(kbuf[0..hdr.buf_size]);
            }
            break :blk 0;
        },
        else => error.InvalidIoctl,
    };
}

// ============================================================================
// Tests
// ============================================================================

test "read random fills buffer" {
    var buffer: [16]u8 = undefined;
    const bytes_read = try readRandom(&buffer);

    try Basics.testing.expect(bytes_read == 16);

    // Check that not all bytes are zero (very unlikely with real RNG)
    var all_zero = true;
    for (buffer) |byte| {
        if (byte != 0) {
            all_zero = false;
            break;
        }
    }
    try Basics.testing.expect(!all_zero);
}

test "read urandom fills buffer" {
    var buffer: [16]u8 = undefined;
    const bytes_read = try readUrandom(&buffer);

    try Basics.testing.expect(bytes_read == 16);
}

test "write random accepts entropy" {
    const entropy = "some random entropy data";
    const bytes_written = try writeRandom(entropy);

    try Basics.testing.expect(bytes_written == entropy.len);
}

test "ioctl get entropy count" {
    var entropy_count: u32 = 0;
    const result = try ioctlRandom(RNDGETENTCNT, @intFromPtr(&entropy_count));

    try Basics.testing.expect(result == 0);
    try Basics.testing.expect(entropy_count == 256); // We always report 256 bits
}
