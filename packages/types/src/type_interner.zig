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

    /// Hash a type for interning across all Type variants
    fn hashType(ty: *const Type) u64 {
        var hasher = std.hash.Wyhash.init(0);

        switch (ty.*) {
            .TypeVar => |tv| {
                hasher.update("TypeVar");
                hasher.update(std.mem.asBytes(&tv.id));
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
                hasher.update(std.mem.asBytes(&hashType(arr.element_type)));
            },
            .Map => |m| {
                hasher.update("Map");
                hasher.update(std.mem.asBytes(&hashType(m.key_type)));
                hasher.update(std.mem.asBytes(&hashType(m.value_type)));
            },
            .Function => |f| {
                hasher.update("Function");
                for (f.params) |p| {
                    hasher.update(std.mem.asBytes(&hashType(&p)));
                }
                hasher.update(std.mem.asBytes(&hashType(f.return_type)));
            },
            .Optional => |opt| {
                hasher.update("Optional");
                hasher.update(std.mem.asBytes(&hashType(opt)));
            },
            .Future => |fut| {
                hasher.update("Future");
                hasher.update(std.mem.asBytes(&hashType(fut)));
            },
            .Result => |res| {
                hasher.update("Result");
                hasher.update(std.mem.asBytes(&hashType(res.ok_type)));
                hasher.update(std.mem.asBytes(&hashType(res.err_type)));
            },
            .Tuple => |tup| {
                hasher.update("Tuple");
                for (tup.element_types) |et| {
                    hasher.update(std.mem.asBytes(&hashType(&et)));
                }
            },
            .Reference => |ref| {
                hasher.update("Reference");
                hasher.update(std.mem.asBytes(&hashType(ref)));
            },
            .MutableReference => |mref| {
                hasher.update("MutableReference");
                hasher.update(std.mem.asBytes(&hashType(mref)));
            },
            .Struct => |s| {
                hasher.update("Struct");
                hasher.update(s.name);
            },
            .Enum => |e| {
                hasher.update("Enum");
                hasher.update(e.name);
            },
            .Union => |u| {
                hasher.update("Union");
                hasher.update(u.name);
            },
            .Generic => |g| {
                hasher.update("Generic");
                hasher.update(g.name);
            },
            .Keyof => |k| {
                hasher.update("Keyof");
                hasher.update(std.mem.asBytes(&hashType(k)));
            },
            else => {
                hasher.update(@tagName(ty.*));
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
