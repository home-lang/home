// Type Interner for Home Type System
//
// Type interner for canonical type representation.
// Ensures each unique type is stored only once, enabling pointer equality.

const std = @import("std");
const Type = @import("type_system.zig").Type;

/// Type interner for canonical type representation
/// Ensures each unique type is stored only once, enabling pointer equality
pub const TypeInterner = struct {
    allocator: std.mem.Allocator,
    /// Interned types indexed by hash
    types: std.AutoHashMap(u64, *Type),
    /// All allocated types for cleanup
    all_types: std.ArrayListUnmanaged(*Type),

    pub fn init(allocator: std.mem.Allocator) TypeInterner {
        return .{
            .allocator = allocator,
            .types = std.AutoHashMap(u64, *Type).init(allocator),
            .all_types = .empty,
        };
    }

    pub fn deinit(self: *TypeInterner) void {
        for (self.all_types.items) |ty| {
            self.allocator.destroy(ty);
        }
        self.all_types.deinit(self.allocator);
        self.types.deinit();
    }

    /// Intern a type, returning canonical pointer.
    /// Open-addresses on hash collisions so distinct types never evict each other.
    pub fn intern(self: *TypeInterner, ty: Type) !*Type {
        var hash_val = hashType(&ty);

        while (self.types.get(hash_val)) |existing| {
            if (existing.equals(ty)) {
                return existing;
            }
            hash_val = mixHash(hash_val);
        }

        const interned = try self.allocator.create(Type);
        errdefer self.allocator.destroy(interned);
        interned.* = ty;
        try self.all_types.append(self.allocator, interned);
        errdefer _ = self.all_types.pop();
        try self.types.put(hash_val, interned);
        return interned;
    }

    fn mixHash(h: u64) u64 {
        var x = h ^ (h >> 30);
        x *%= 0xbf58476d1ce4e5b9;
        x ^= x >> 27;
        x *%= 0x94d049bb133111eb;
        return x ^ (x >> 31) ^ 0x9E3779B97F4A7C15;
    }

    /// Hash a type for interning across all Type variants with bounded recursion
    /// depth so cyclic types never stack-overflow and every variant's payload is
    /// included to avoid O(N^2) hash collisions.
    fn hashType(ty: *const Type) u64 {
        return hashTypeDepth(ty, 0);
    }

    fn hashTypeDepth(ty: *const Type, depth: usize) u64 {
        var hasher = std.hash.Wyhash.init(0);
        if (depth >= 32) {
            hasher.update("depth_cap:");
            hasher.update(@tagName(ty.*));
            return hasher.final();
        }

        switch (ty.*) {
            .TypeVar => |tv| {
                hasher.update("TypeVar");
                hasher.update(std.mem.asBytes(&tv.id));
                if (tv.name) |n| hasher.update(n);
            },
            .Int => hasher.update("Int"),
            .I8 => hasher.update("I8"),
            .I16 => hasher.update("I16"),
            .I32 => hasher.update("I32"),
            .I64 => hasher.update("I64"),
            .I128 => hasher.update("I128"),
            .U8 => hasher.update("U8"),
            .U16 => hasher.update("U16"),
            .U32 => hasher.update("U32"),
            .U64 => hasher.update("U64"),
            .U128 => hasher.update("U128"),
            .Float => hasher.update("Float"),
            .F32 => hasher.update("F32"),
            .F64 => hasher.update("F64"),
            .Bool => hasher.update("Bool"),
            .String => hasher.update("String"),
            .Void => hasher.update("Void"),
            .Never => hasher.update("Never"),
            .Unknown => hasher.update("Unknown"),
            .Array => |arr| {
                hasher.update("Array");
                const h = hashTypeDepth(arr.element_type, depth + 1);
                hasher.update(std.mem.asBytes(&h));
            },
            .Map => |m| {
                hasher.update("Map");
                const kh = hashTypeDepth(m.key_type, depth + 1);
                const vh = hashTypeDepth(m.value_type, depth + 1);
                hasher.update(std.mem.asBytes(&kh));
                hasher.update(std.mem.asBytes(&vh));
            },
            .Function => |f| {
                hasher.update("Function");
                const plen: usize = f.params.len;
                hasher.update(std.mem.asBytes(&plen));
                for (f.params) |*p| {
                    const ph = hashTypeDepth(p, depth + 1);
                    hasher.update(std.mem.asBytes(&ph));
                }
                const rh = hashTypeDepth(f.return_type, depth + 1);
                hasher.update(std.mem.asBytes(&rh));
                const flags: u8 = (@as(u8, @intFromBool(f.requires_unsafe))) |
                    (@as(u8, @intFromBool(f.is_async)) << 1);
                hasher.update(&.{flags});
                if (f.required_params) |rp| {
                    hasher.update("rp");
                    hasher.update(std.mem.asBytes(&rp));
                }
            },
            .Optional => |opt| {
                hasher.update("Optional");
                const h = hashTypeDepth(opt, depth + 1);
                hasher.update(std.mem.asBytes(&h));
            },
            .Future => |fut| {
                hasher.update("Future");
                const h = hashTypeDepth(fut, depth + 1);
                hasher.update(std.mem.asBytes(&h));
            },
            .Result => |res| {
                hasher.update("Result");
                const okh = hashTypeDepth(res.ok_type, depth + 1);
                const errh = hashTypeDepth(res.err_type, depth + 1);
                hasher.update(std.mem.asBytes(&okh));
                hasher.update(std.mem.asBytes(&errh));
            },
            .Tuple => |tup| {
                hasher.update("Tuple");
                const tlen: usize = tup.element_types.len;
                hasher.update(std.mem.asBytes(&tlen));
                for (tup.element_types) |*et| {
                    const eh = hashTypeDepth(et, depth + 1);
                    hasher.update(std.mem.asBytes(&eh));
                }
            },
            .Reference => |ref| {
                hasher.update("Reference");
                const h = hashTypeDepth(ref, depth + 1);
                hasher.update(std.mem.asBytes(&h));
            },
            .MutableReference => |mref| {
                hasher.update("MutableReference");
                const h = hashTypeDepth(mref, depth + 1);
                hasher.update(std.mem.asBytes(&h));
            },
            .Struct => |s| {
                hasher.update("Struct");
                hasher.update(s.name);
                const flen: usize = s.fields.len;
                hasher.update(std.mem.asBytes(&flen));
                for (s.fields) |*f| {
                    hasher.update(f.name);
                    hasher.update(&.{@intFromBool(f.readonly)});
                    const fh = hashTypeDepth(&f.type, depth + 1);
                    hasher.update(std.mem.asBytes(&fh));
                }
            },
            .Enum => |e| {
                hasher.update("Enum");
                hasher.update(e.name);
                const vlen: usize = e.variants.len;
                hasher.update(std.mem.asBytes(&vlen));
                for (e.variants) |*v| {
                    hasher.update(v.name);
                    if (v.data_type) |*dt| {
                        const dh = hashTypeDepth(dt, depth + 1);
                        hasher.update(std.mem.asBytes(&dh));
                    }
                }
            },
            .Union => |u| {
                hasher.update("Union");
                hasher.update(u.name);
                const vlen: usize = u.variants.len;
                hasher.update(std.mem.asBytes(&vlen));
                for (u.variants) |*v| {
                    hasher.update(v.name);
                    if (v.data_type) |*dt| {
                        const dh = hashTypeDepth(dt, depth + 1);
                        hasher.update(std.mem.asBytes(&dh));
                    }
                }
            },
            .Generic => |g| {
                hasher.update("Generic");
                hasher.update(g.name);
                for (g.bounds) |*b| {
                    const bh = hashTypeDepth(b, depth + 1);
                    hasher.update(std.mem.asBytes(&bh));
                }
            },
            .Keyof => |k| {
                hasher.update("Keyof");
                const h = hashTypeDepth(k, depth + 1);
                hasher.update(std.mem.asBytes(&h));
            },
            .Intersection => |ix| {
                hasher.update("Intersection");
                for (ix.types) |t| {
                    const th = hashTypeDepth(t, depth + 1);
                    hasher.update(std.mem.asBytes(&th));
                }
            },
            .Conditional => |c| {
                hasher.update("Conditional");
                const h1 = hashTypeDepth(c.check_type, depth + 1);
                const h2 = hashTypeDepth(c.extends_type, depth + 1);
                const h3 = hashTypeDepth(c.true_type, depth + 1);
                const h4 = hashTypeDepth(c.false_type, depth + 1);
                hasher.update(std.mem.asBytes(&h1));
                hasher.update(std.mem.asBytes(&h2));
                hasher.update(std.mem.asBytes(&h3));
                hasher.update(std.mem.asBytes(&h4));
            },
            .Mapped => |m| {
                hasher.update("Mapped");
                hasher.update(m.key_var);
                const sh = hashTypeDepth(m.source_type, depth + 1);
                const vh = hashTypeDepth(m.value_type, depth + 1);
                hasher.update(std.mem.asBytes(&sh));
                hasher.update(std.mem.asBytes(&vh));
            },
            .Typeof => |to| {
                hasher.update("Typeof");
                hasher.update(to.expression_name);
            },
            .Infer => |inf| {
                hasher.update("Infer");
                hasher.update(inf.name);
            },
            .Literal => |lit| {
                hasher.update("Literal");
                switch (lit) {
                    .string => |s| {
                        hasher.update("s");
                        hasher.update(s);
                    },
                    .integer => |n| {
                        hasher.update("i");
                        hasher.update(std.mem.asBytes(&n));
                    },
                    .float => |fl| {
                        hasher.update("f");
                        const bits: u64 = @bitCast(fl);
                        hasher.update(std.mem.asBytes(&bits));
                    },
                    .boolean => |b| {
                        hasher.update(if (b) "bt" else "bf");
                    },
                    .null_type => hasher.update("null"),
                    .undefined_type => hasher.update("undef"),
                }
            },
            .TemplateLiteral => |tl| {
                hasher.update("TemplateLiteral");
                for (tl.parts) |part| {
                    switch (part) {
                        .literal => |s| {
                            hasher.update("L");
                            hasher.update(s);
                        },
                        .type_placeholder => |pt| {
                            hasher.update("P");
                            const ph = hashTypeDepth(pt, depth + 1);
                            hasher.update(std.mem.asBytes(&ph));
                        },
                    }
                }
            },
            .Branded => |b| {
                hasher.update("Branded");
                hasher.update(b.brand);
                const bh = hashTypeDepth(b.base_type, depth + 1);
                hasher.update(std.mem.asBytes(&bh));
            },
            .IndexAccess => |ia| {
                hasher.update("IndexAccess");
                const oh = hashTypeDepth(ia.object_type, depth + 1);
                const ih = hashTypeDepth(ia.index_type, depth + 1);
                hasher.update(std.mem.asBytes(&oh));
                hasher.update(std.mem.asBytes(&ih));
            },
        }

        return hasher.final();
    }
};

// ============================================================================
// Tests
// ============================================================================

test "type interner - deduplication" {
    const allocator = std.testing.allocator;
    var interner = TypeInterner.init(allocator);
    defer interner.deinit();

    const int1 = try interner.intern(Type.Int);
    const int2 = try interner.intern(Type.Int);

    // Same type should return same pointer
    try std.testing.expectEqual(int1, int2);
}

test "type interner - different types get different pointers" {
    const allocator = std.testing.allocator;
    var interner = TypeInterner.init(allocator);
    defer interner.deinit();

    const int_type = try interner.intern(Type.Int);
    const bool_type = try interner.intern(Type.Bool);

    // Different types should have different pointers
    try std.testing.expect(int_type != bool_type);
}
