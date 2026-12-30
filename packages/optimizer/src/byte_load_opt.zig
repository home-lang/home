const std = @import("std");

/// Endianness detected for a merged byte-load tree.
pub const Endianness = enum {
    little,
    big,
};

/// Minimal SSA-style IR node used to match and verify contiguous byte-load
/// shift-or trees before lowering to a single unaligned `u32`/`u64` load
/// (with optional `bswap` for big-endian).
pub const ExprNode = union(enum) {
    /// Load a single byte from `base_id + offset`.
    load_u8: struct {
        base_id: u32,
        offset: i64,
    },
    /// Bitwise left-shift of `operand` by a constant bit amount.
    shl_const: struct {
        operand: usize,
        shift_bits: u8,
    },
    /// Bitwise OR of two sub-expressions.
    bit_or: struct {
        lhs: usize,
        rhs: usize,
    },
    /// Trapping checked addition — MUST NOT be collapsed or reordered away.
    checked_add: struct {
        lhs: usize,
        rhs: usize,
    },
    /// Opaque side-effecting or non-byte-load node.
    opaque_val: u32,
};

/// Structured witness proving that a root node is observationally equivalent
/// to a single contiguous 4-byte (`u32`) or 8-byte (`u64`) load.
pub const MergeWitness = struct {
    root_node: usize,
    base_id: u32,
    base_offset: i64,
    width_bytes: u8, // 4 or 8
    endianness: Endianness,
    /// Node index for each byte lane (0..width_bytes), ordered by memory offset.
    lane_nodes: [8]usize,
};

const LaneContribution = struct {
    base_id: u32,
    offset: i64,
    shift_bits: u8,
    node_idx: usize,
};

/// Recursively collect pure `(load_u8 << shift)` leaves connected solely by `bit_or`.
/// Returns `false` if any node has side effects, traps (`checked_add`), invalid
/// shift widths, or exceeds 8 leaves.
fn collectLeaves(
    nodes: []const ExprNode,
    idx: usize,
    inherited_shift: u8,
    out: *[8]LaneContribution,
    count: *usize,
) bool {
    if (idx >= nodes.len) return false;
    switch (nodes[idx]) {
        .load_u8 => |l| {
            if (count.* >= 8) return false;
            if (inherited_shift > 56 or (inherited_shift % 8) != 0) return false;
            out[count.*] = .{
                .base_id = l.base_id,
                .offset = l.offset,
                .shift_bits = inherited_shift,
                .node_idx = idx,
            };
            count.* += 1;
            return true;
        },
        .shl_const => |s| {
            const total_shift: u16 = @as(u16, inherited_shift) + @as(u16, s.shift_bits);
            if (total_shift > 56) return false;
            return collectLeaves(nodes, s.operand, @intCast(total_shift), out, count);
        },
        .bit_or => |o| {
            return collectLeaves(nodes, o.lhs, inherited_shift, out, count) and
                collectLeaves(nodes, o.rhs, inherited_shift, out, count);
        },
        .checked_add, .opaque_val => return false,
    }
}

/// Attempt to recognize a contiguous 4-byte (`u32`) or 8-byte (`u64`) load tree
/// rooted at `root_idx`. Returns a verified `MergeWitness` on match, or `null`
/// if the pattern is not a sound contiguous byte-load merge.
pub fn matchByteLoadTree(nodes: []const ExprNode, root_idx: usize) ?MergeWitness {
    var leaves: [8]LaneContribution = undefined;
    var count: usize = 0;
    if (!collectLeaves(nodes, root_idx, 0, &leaves, &count)) return null;
    if (count != 4 and count != 8) return null;

    const width: usize = count;
    const base_id = leaves[0].base_id;
    var min_offset = leaves[0].offset;

    for (leaves[0..width]) |leaf| {
        if (leaf.base_id != base_id) return null;
        if (leaf.offset < min_offset) min_offset = leaf.offset;
    }

    var seen_offset: [8]bool = @splat(false);
    var lane_shift: [8]u8 = @splat(0);
    var lane_nodes: [8]usize = @splat(0);

    for (leaves[0..width]) |leaf| {
        const rel = leaf.offset - min_offset;
        if (rel < 0 or rel >= @as(i64, @intCast(width))) return null;
        const lane: usize = @intCast(rel);
        if (seen_offset[lane]) return null; // duplicate byte offset
        seen_offset[lane] = true;
        lane_shift[lane] = leaf.shift_bits;
        lane_nodes[lane] = leaf.node_idx;
    }

    var is_le = true;
    var is_be = true;
    for (0..width) |lane| {
        if (!seen_offset[lane]) return null;
        const expected_le: u8 = @intCast(lane * 8);
        const expected_be: u8 = @intCast((width - 1 - lane) * 8);
        if (lane_shift[lane] != expected_le) is_le = false;
        if (lane_shift[lane] != expected_be) is_be = false;
    }

    const endianness: Endianness = if (is_le)
        .little
    else if (is_be)
        .big
    else
        return null;

    const witness = MergeWitness{
        .root_node = root_idx,
        .base_id = base_id,
        .base_offset = min_offset,
        .width_bytes = @intCast(width),
        .endianness = endianness,
        .lane_nodes = lane_nodes,
    };

    if (!verifyWitness(nodes, witness)) return null;
    return witness;
}

/// Independent small-TCB verifier that re-checks every lane of a `MergeWitness`
/// against the original IR nodes without trusting the matcher's traversal state.
pub fn verifyWitness(nodes: []const ExprNode, w: MergeWitness) bool {
    if (w.width_bytes != 4 and w.width_bytes != 8) return false;
    if (w.root_node >= nodes.len) return false;

    const width: usize = w.width_bytes;
    for (0..width) |lane| {
        const idx = w.lane_nodes[lane];
        if (idx >= nodes.len) return false;
        switch (nodes[idx]) {
            .load_u8 => |l| {
                if (l.base_id != w.base_id) return false;
                if (l.offset != w.base_offset + @as(i64, @intCast(lane))) return false;
            },
            else => return false,
        }
    }

    // Re-evaluate both the original tree and the merged load on a canonical
    // byte pattern `0x11, 0x22, ..., 0x88` to guarantee observational equivalence.
    const test_bytes = [8]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 };
    const orig_val = evalTree(nodes, w.root_node, w.base_id, w.base_offset, &test_bytes) orelse return false;

    var merged_val: u64 = 0;
    for (0..width) |lane| {
        const shift: u6 = switch (w.endianness) {
            .little => @intCast(lane * 8),
            .big => @intCast((width - 1 - lane) * 8),
        };
        merged_val |= @as(u64, test_bytes[lane]) << shift;
    }
    return orig_val == merged_val;
}

fn evalTree(
    nodes: []const ExprNode,
    idx: usize,
    base_id: u32,
    base_offset: i64,
    bytes: *const [8]u8,
) ?u64 {
    if (idx >= nodes.len) return null;
    return switch (nodes[idx]) {
        .load_u8 => |l| {
            if (l.base_id != base_id) return null;
            const rel = l.offset - base_offset;
            if (rel < 0 or rel >= 8) return null;
            return bytes[@intCast(rel)];
        },
        .shl_const => |s| {
            if (s.shift_bits >= 64) return null;
            const v = evalTree(nodes, s.operand, base_id, base_offset, bytes) orelse return null;
            return v << @intCast(s.shift_bits);
        },
        .bit_or => |o| {
            const a = evalTree(nodes, o.lhs, base_id, base_offset, bytes) orelse return null;
            const b = evalTree(nodes, o.rhs, base_id, base_offset, bytes) orelse return null;
            return a | b;
        },
        .checked_add, .opaque_val => null,
    };
}

test "byte_load_opt: merges contiguous 4-byte LE, 8-byte LE, and 4-byte BE trees" {
    // 4-byte little-endian: b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    const nodes_le4 = [_]ExprNode{
        .{ .load_u8 = .{ .base_id = 7, .offset = 16 } }, // 0
        .{ .load_u8 = .{ .base_id = 7, .offset = 17 } }, // 1
        .{ .shl_const = .{ .operand = 1, .shift_bits = 8 } }, // 2
        .{ .bit_or = .{ .lhs = 0, .rhs = 2 } }, // 3
        .{ .load_u8 = .{ .base_id = 7, .offset = 18 } }, // 4
        .{ .shl_const = .{ .operand = 4, .shift_bits = 16 } }, // 5
        .{ .bit_or = .{ .lhs = 3, .rhs = 5 } }, // 6
        .{ .load_u8 = .{ .base_id = 7, .offset = 19 } }, // 7
        .{ .shl_const = .{ .operand = 7, .shift_bits = 24 } }, // 8
        .{ .bit_or = .{ .lhs = 6, .rhs = 8 } }, // 9
    };

    const w4 = matchByteLoadTree(&nodes_le4, 9) orelse return error.ExpectedMatch;
    try std.testing.expectEqual(@as(u8, 4), w4.width_bytes);
    try std.testing.expectEqual(Endianness.little, w4.endianness);
    try std.testing.expectEqual(@as(i64, 16), w4.base_offset);
    try std.testing.expectEqual(@as(u32, 7), w4.base_id);

    // 4-byte big-endian: (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    const nodes_be4 = [_]ExprNode{
        .{ .load_u8 = .{ .base_id = 2, .offset = 0 } }, // 0
        .{ .shl_const = .{ .operand = 0, .shift_bits = 24 } }, // 1
        .{ .load_u8 = .{ .base_id = 2, .offset = 1 } }, // 2
        .{ .shl_const = .{ .operand = 2, .shift_bits = 16 } }, // 3
        .{ .bit_or = .{ .lhs = 1, .rhs = 3 } }, // 4
        .{ .load_u8 = .{ .base_id = 2, .offset = 2 } }, // 5
        .{ .shl_const = .{ .operand = 5, .shift_bits = 8 } }, // 6
        .{ .bit_or = .{ .lhs = 4, .rhs = 6 } }, // 7
        .{ .load_u8 = .{ .base_id = 2, .offset = 3 } }, // 8
        .{ .bit_or = .{ .lhs = 7, .rhs = 8 } }, // 9
    };
    const wbe = matchByteLoadTree(&nodes_be4, 9) orelse return error.ExpectedMatch;
    try std.testing.expectEqual(Endianness.big, wbe.endianness);
    try std.testing.expectEqual(@as(u8, 4), wbe.width_bytes);

    // 8-byte little-endian
    var nodes_le8: [22]ExprNode = undefined;
    nodes_le8[0] = .{ .load_u8 = .{ .base_id = 1, .offset = 0 } };
    var acc: usize = 0;
    var next_idx: usize = 1;
    for (1..8) |lane| {
        const load_i = next_idx;
        nodes_le8[load_i] = .{ .load_u8 = .{ .base_id = 1, .offset = @intCast(lane) } };
        const shl_i = next_idx + 1;
        nodes_le8[shl_i] = .{ .shl_const = .{ .operand = load_i, .shift_bits = @intCast(lane * 8) } };
        const or_i = next_idx + 2;
        nodes_le8[or_i] = .{ .bit_or = .{ .lhs = acc, .rhs = shl_i } };
        acc = or_i;
        next_idx += 3;
    }
    const w8 = matchByteLoadTree(nodes_le8[0..next_idx], acc) orelse return error.ExpectedMatch;
    try std.testing.expectEqual(@as(u8, 8), w8.width_bytes);
    try std.testing.expectEqual(Endianness.little, w8.endianness);
}

test "byte_load_opt: rejects gaps, mismatched bases, and trapping checked_add" {
    // Gap at offset 2 (offsets 0, 1, 3, 4)
    const gap_nodes = [_]ExprNode{
        .{ .load_u8 = .{ .base_id = 1, .offset = 0 } },
        .{ .load_u8 = .{ .base_id = 1, .offset = 1 } },
        .{ .shl_const = .{ .operand = 1, .shift_bits = 8 } },
        .{ .bit_or = .{ .lhs = 0, .rhs = 2 } },
        .{ .load_u8 = .{ .base_id = 1, .offset = 3 } },
        .{ .shl_const = .{ .operand = 4, .shift_bits = 16 } },
        .{ .bit_or = .{ .lhs = 3, .rhs = 5 } },
        .{ .load_u8 = .{ .base_id = 1, .offset = 4 } },
        .{ .shl_const = .{ .operand = 7, .shift_bits = 24 } },
        .{ .bit_or = .{ .lhs = 6, .rhs = 8 } },
    };
    try std.testing.expect(matchByteLoadTree(&gap_nodes, 9) == null);

    // Trapping checked_add inside tree must never be merged
    const trap_nodes = [_]ExprNode{
        .{ .load_u8 = .{ .base_id = 1, .offset = 0 } },
        .{ .load_u8 = .{ .base_id = 1, .offset = 1 } },
        .{ .checked_add = .{ .lhs = 0, .rhs = 1 } },
        .{ .load_u8 = .{ .base_id = 1, .offset = 2 } },
        .{ .shl_const = .{ .operand = 3, .shift_bits = 16 } },
        .{ .bit_or = .{ .lhs = 2, .rhs = 4 } },
    };
    try std.testing.expect(matchByteLoadTree(&trap_nodes, 5) == null);
}
