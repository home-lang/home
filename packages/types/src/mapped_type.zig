// Mapped Types for Home Type System
//
// Mapped type: { [K in keyof T]: V }
// Transforms each property of a type according to a mapping function.

const std = @import("std");
const Type = @import("type_system.zig").Type;

/// Mapped type: { [K in keyof T]: V }
/// Transforms each property of a type according to a mapping function.
pub const MappedType = struct {
    /// Source type to map over
    source_type: *const Type,
    /// Key variable name (e.g., "K" in [K in keyof T])
    key_var: []const u8,
    /// Value type expression (may reference key_var via a Type.Generic
    /// placeholder whose name matches `key_var` — that placeholder is
    /// substituted with the literal key during apply()).
    value_type: *const Type,
    /// Optional modifiers
    modifiers: Modifiers = .{},

    pub const Modifiers = struct {
        /// Add/remove readonly modifier
        readonly: ?Modifier = null,
        /// Add/remove optional modifier
        optional: ?Modifier = null,

        pub const Modifier = enum {
            add, // +readonly or +?
            remove, // -readonly or -?
        };
    };

    pub fn init(source: *const Type, key_var: []const u8, value: *const Type) MappedType {
        return .{
            .source_type = source,
            .key_var = key_var,
            .value_type = value,
        };
    }

    /// Apply the mapping to produce a new type. Substitutes occurrences of
    /// the key variable inside `value_type` with the current field's name as
    /// a string-literal type, then assembles a new struct.
    pub fn apply(self: *const MappedType, allocator: std.mem.Allocator) !*Type {
        if (std.meta.activeTag(self.source_type.*) != .Struct) {
            return error.MappedTypeRequiresStruct;
        }

        const source_struct = self.source_type.Struct;
        var new_fields = std.ArrayList(Type.StructType.Field).empty;
        defer new_fields.deinit(allocator);

        for (source_struct.fields) |field| {
            var field_type = substituteKeyVar(self.value_type, self.key_var, field.name);

            if (self.modifiers.optional) |opt_mod| {
                switch (opt_mod) {
                    .add => {
                        if (field_type != .Optional) {
                            const inner = try allocator.create(Type);
                            errdefer allocator.destroy(inner);
                            inner.* = field_type;
                            field_type = Type{ .Optional = inner };
                        }
                    },
                    .remove => {
                        if (field_type == .Optional) {
                            field_type = field_type.Optional.*;
                        }
                    },
                }
            }

            const is_readonly = if (self.modifiers.readonly) |ro_mod|
                ro_mod == .add
            else
                field.readonly;

            try new_fields.append(allocator, .{
                .name = field.name,
                .type = field_type,
                .readonly = is_readonly,
            });
        }

        const owned_fields = try new_fields.toOwnedSlice(allocator);
        errdefer allocator.free(owned_fields);
        const result = try allocator.create(Type);
        result.* = Type{
            .Struct = .{
                .name = source_struct.name,
                .fields = owned_fields,
            },
        };
        return result;
    }
};

/// Substitute uses of `key_var` (as a Generic-named placeholder) inside `ty`
/// with a string-literal type carrying `key_value`, returning `Type` by value
/// without leaking throwaway heap allocations.
fn substituteKeyVar(
    ty: *const Type,
    key_var: []const u8,
    key_value: []const u8,
) Type {
    return switch (ty.*) {
        .Generic => |g| if (std.mem.eql(u8, g.name, key_var))
            Type{ .Literal = .{ .string = key_value } }
        else
            ty.*,
        else => ty.*,
    };
}

// ============================================================================
// Tests
// ============================================================================

test "mapped type - init" {
    const allocator = std.testing.allocator;

    const source = try allocator.create(Type);
    defer allocator.destroy(source);
    source.* = Type{ .Struct = .{ .name = "Test", .fields = &.{} } };

    const value = try allocator.create(Type);
    defer allocator.destroy(value);
    value.* = Type.Bool;

    const mapped = MappedType.init(source, "K", value);
    try std.testing.expectEqualStrings("K", mapped.key_var);
}
