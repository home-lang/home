const std = @import("std");
const Blake3 = std.crypto.hash.Blake3;

/// Status of an expected companion artifact (e.g. `.dSYM`, `.pdb`, `.map`, `.h`).
pub const CompanionState = enum(u8) {
    present = 1,
    explicitly_absent = 2,
};

pub const CompanionRecord = struct {
    path: []const u8,
    state: CompanionState,
    blake3: [32]u8 = @splat(0),
    size: u64 = 0,
    mode: u32 = 0,
};

/// Tamper-evident receipt binding a linked native output and every companion
/// artifact (both present and explicitly absent) to a single BLAKE3 digest.
pub const OutputReceipt = struct {
    source_cache_key: [32]u8,
    toolchain_fingerprint: [32]u8,
    primary_path: []const u8,
    primary_blake3: [32]u8,
    primary_size: u64,
    primary_mode: u32,
    companions: []const CompanionRecord,

    fn hashLenPrefixed(h: *Blake3, bytes: []const u8) void {
        var len_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_buf, bytes.len, .little);
        h.update(&len_buf);
        h.update(bytes);
    }

    /// Compute the canonical domain-separated BLAKE3 digest of this receipt.
    pub fn computeDigest(self: OutputReceipt) [32]u8 {
        var h = Blake3.init(.{});
        hashLenPrefixed(&h, "home.output_receipt.v1");
        h.update(&self.source_cache_key);
        h.update(&self.toolchain_fingerprint);
        hashLenPrefixed(&h, self.primary_path);
        h.update(&self.primary_blake3);

        var num_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &num_buf, self.primary_size, .little);
        h.update(&num_buf);
        var mode_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &mode_buf, self.primary_mode, .little);
        h.update(&mode_buf);

        std.mem.writeInt(u64, &num_buf, self.companions.len, .little);
        h.update(&num_buf);
        for (self.companions) |c| {
            const tag = [_]u8{@intFromEnum(c.state)};
            h.update(&tag);
            hashLenPrefixed(&h, c.path);
            if (c.state == .present) {
                h.update(&c.blake3);
                std.mem.writeInt(u64, &num_buf, c.size, .little);
                h.update(&num_buf);
                std.mem.writeInt(u32, &mode_buf, c.mode, .little);
                h.update(&mode_buf);
            }
        }

        var out: [32]u8 = undefined;
        h.final(&out);
        return out;
    }
};

pub const VerificationFailure = enum {
    receipt_digest_mismatch,
    primary_missing,
    primary_size_mismatch,
    primary_mode_mismatch,
    primary_digest_mismatch,
    companion_missing,
    companion_unexpectedly_present,
    companion_size_mismatch,
    companion_mode_mismatch,
    companion_digest_mismatch,
};

pub const ObservedFile = struct {
    exists: bool,
    blake3: [32]u8 = @splat(0),
    size: u64 = 0,
    mode: u32 = 0,
};

/// Sealed native link proof pairing an `OutputReceipt` with its committed digest.
pub const NativeBuildProof = struct {
    receipt: OutputReceipt,
    receipt_digest: [32]u8,

    pub fn seal(receipt: OutputReceipt) NativeBuildProof {
        return .{
            .receipt = receipt,
            .receipt_digest = receipt.computeDigest(),
        };
    }

    pub fn verifyReceiptIntegrity(self: NativeBuildProof) bool {
        const expected = self.receipt.computeDigest();
        return std.mem.eql(u8, &expected, &self.receipt_digest);
    }

    /// Verify both the sealed receipt digest and every recorded artifact against
    /// an injected file-observation callback (real disk or in-memory test oracle).
    pub fn verifyWithObserver(
        self: NativeBuildProof,
        ctx: anytype,
        comptime observeFn: fn (@TypeOf(ctx), []const u8) ObservedFile,
    ) ?VerificationFailure {
        if (!self.verifyReceiptIntegrity()) return .receipt_digest_mismatch;

        const prim = observeFn(ctx, self.receipt.primary_path);
        if (!prim.exists) return .primary_missing;
        if (prim.size != self.receipt.primary_size) return .primary_size_mismatch;
        if (prim.mode != self.receipt.primary_mode) return .primary_mode_mismatch;
        if (!std.mem.eql(u8, &prim.blake3, &self.receipt.primary_blake3)) return .primary_digest_mismatch;

        for (self.receipt.companions) |c| {
            const obs = observeFn(ctx, c.path);
            switch (c.state) {
                .explicitly_absent => {
                    if (obs.exists) return .companion_unexpectedly_present;
                },
                .present => {
                    if (!obs.exists) return .companion_missing;
                    if (obs.size != c.size) return .companion_size_mismatch;
                    if (obs.mode != c.mode) return .companion_mode_mismatch;
                    if (!std.mem.eql(u8, &obs.blake3, &c.blake3)) return .companion_digest_mismatch;
                },
            }
        }
        return null;
    }
};

pub fn hashBytes(data: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Blake3.hash(data, &out, .{});
    return out;
}

test "link_proof: verifies intact receipt and catches tampering or injected companions" {
    const MockFs = struct {
        bin_bytes: []const u8,
        bin_mode: u32 = 0o755,
        hdr_bytes: []const u8,
        dsym_injected: bool = false,

        fn observe(self: *const @This(), path: []const u8) ObservedFile {
            if (std.mem.eql(u8, path, "out/app")) {
                return .{
                    .exists = true,
                    .blake3 = hashBytes(self.bin_bytes),
                    .size = self.bin_bytes.len,
                    .mode = self.bin_mode,
                };
            }
            if (std.mem.eql(u8, path, "out/app.h")) {
                return .{
                    .exists = true,
                    .blake3 = hashBytes(self.hdr_bytes),
                    .size = self.hdr_bytes.len,
                    .mode = 0o644,
                };
            }
            if (std.mem.eql(u8, path, "out/app.dSYM")) {
                return .{ .exists = self.dsym_injected };
            }
            return .{ .exists = false };
        }
    };

    var fs = MockFs{
        .bin_bytes = "ELF-mock-binary-v1",
        .hdr_bytes = "int home_main(void);",
    };

    const companions = [_]CompanionRecord{
        .{
            .path = "out/app.h",
            .state = .present,
            .blake3 = hashBytes(fs.hdr_bytes),
            .size = fs.hdr_bytes.len,
            .mode = 0o644,
        },
        .{
            .path = "out/app.dSYM",
            .state = .explicitly_absent,
        },
    };

    const receipt = OutputReceipt{
        .source_cache_key = hashBytes("src-key"),
        .toolchain_fingerprint = hashBytes("zig-0.17"),
        .primary_path = "out/app",
        .primary_blake3 = hashBytes(fs.bin_bytes),
        .primary_size = fs.bin_bytes.len,
        .primary_mode = 0o755,
        .companions = &companions,
    };
    const proof = NativeBuildProof.seal(receipt);

    // Intact artifacts pass.
    try std.testing.expect(proof.verifyWithObserver(&fs, MockFs.observe) == null);

    // Tampered binary content fails.
    fs.bin_bytes = "ELF-mock-binary-XX";
    try std.testing.expectEqual(
        VerificationFailure.primary_digest_mismatch,
        proof.verifyWithObserver(&fs, MockFs.observe).?,
    );
    fs.bin_bytes = "ELF-mock-binary-v1";

    // Mutated permissions fail.
    fs.bin_mode = 0o644;
    try std.testing.expectEqual(
        VerificationFailure.primary_mode_mismatch,
        proof.verifyWithObserver(&fs, MockFs.observe).?,
    );
    fs.bin_mode = 0o755;

    // Unexpectedly injecting an explicitly-absent companion fails.
    fs.dsym_injected = true;
    try std.testing.expectEqual(
        VerificationFailure.companion_unexpectedly_present,
        proof.verifyWithObserver(&fs, MockFs.observe).?,
    );
    fs.dsym_injected = false;

    // Mutating the receipt after sealing fails integrity check.
    var bad_proof = proof;
    bad_proof.receipt.primary_mode = 0o600;
    try std.testing.expectEqual(
        VerificationFailure.receipt_digest_mismatch,
        bad_proof.verifyWithObserver(&fs, MockFs.observe).?,
    );
}
