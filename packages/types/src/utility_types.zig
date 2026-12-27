// Utility Types for Home Type System
//
// Built-in utility type implementations similar to TypeScript.
// Partial, Required, Pick, Omit, Readonly, Record, etc.

const std = @import("std");
const Type = @import("type_system.zig").Type;

/// Built-in utility type implementations
pub const UtilityTypes = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) UtilityTypes {
        return .{ .allocator = allocator };
    }

    fn formatKeyedName(self: *UtilityTypes, prefix: []const u8, base: []const u8, keys: []const []const u8) ![]u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(self.allocator);
        try buf.appendSlice(self.allocator, prefix);
        try buf.append(self.allocator, '<');
        try buf.appendSlice(self.allocator, base);
        for (keys) |k| {
            try buf.appendSlice(self.allocator, ", ");
            try buf.appendSlice(self.allocator, k);
        }
        try buf.append(self.allocator, '>');
        return buf.toOwnedSlice(self.allocator);
    }

    /// Partial<T> - Make all properties optional
    pub fn partial(self: *UtilityTypes, ty: *const Type) !*Type {
        if (std.meta.activeTag(ty.*) != .Struct) return error.PartialRequiresStruct;

        const source = ty.Struct;
        var new_fields = std.ArrayList(Type.StructType.Field).empty;
        errdefer {
            for (new_fields.items) |f| {
                if (f.type == .Optional) self.allocator.destroy(@constCast(f.type.Optional));
            }
            new_fields.deinit(self.allocator);
        }

        for (source.fields) |field| {
            const inner_ptr = try self.allocator.create(Type);
            errdefer self.allocator.destroy(inner_ptr);
            inner_ptr.* = field.type;
            try new_fields.append(self.allocator, .{
                .name = field.name,
                .type = Type{ .Optional = inner_ptr },
                .readonly = field.readonly,
            });
        }

        const name = try std.fmt.allocPrint(self.allocator, "Partial<{s}>", .{source.name});
        errdefer self.allocator.free(name);
        const owned_fields = try new_fields.toOwnedSlice(self.allocator);
        errdefer {
            for (owned_fields) |f| {
                if (f.type == .Optional) self.allocator.destroy(@constCast(f.type.Optional));
            }
            self.allocator.free(owned_fields);
        }

        const result = try self.allocator.create(Type);
        result.* = Type{
            .Struct = .{
                .name = name,
                .fields = owned_fields,
            },
        };
        return result;
    }

    /// Required<T> - Make all properties required (remove optionality)
    pub fn required(self: *UtilityTypes, ty: *const Type) !*Type {
        if (std.meta.activeTag(ty.*) != .Struct) return error.RequiredRequiresStruct;

        const source = ty.Struct;
        var new_fields = std.ArrayList(Type.StructType.Field).empty;
        defer new_fields.deinit(self.allocator);

        for (source.fields) |field| {
            const unwrapped = if (std.meta.activeTag(field.type) == .Optional)
                field.type.Optional.*
            else
                field.type;

            try new_fields.append(self.allocator, .{
                .name = field.name,
                .type = unwrapped,
                .readonly = field.readonly,
            });
        }

        const name = try std.fmt.allocPrint(self.allocator, "Required<{s}>", .{source.name});
        errdefer self.allocator.free(name);
        const owned_fields = try new_fields.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned_fields);

        const result = try self.allocator.create(Type);
        result.* = Type{
            .Struct = .{
                .name = name,
                .fields = owned_fields,
            },
        };
        return result;
    }

    /// Pick<T, K> - Select only specified keys from T
    pub fn pick(self: *UtilityTypes, ty: *const Type, keys: []const []const u8) !*Type {
        if (std.meta.activeTag(ty.*) != .Struct) return error.PickRequiresStruct;

        const source = ty.Struct;
        var new_fields = std.ArrayList(Type.StructType.Field).empty;
        defer new_fields.deinit(self.allocator);

        for (source.fields) |field| {
            for (keys) |key| {
                if (std.mem.eql(u8, field.name, key)) {
                    try new_fields.append(self.allocator, field);
                    break;
                }
            }
        }

        const name = try self.formatKeyedName("Pick", source.name, keys);
        errdefer self.allocator.free(name);
        const owned_fields = try new_fields.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned_fields);

        const result = try self.allocator.create(Type);
        result.* = Type{
            .Struct = .{
                .name = name,
                .fields = owned_fields,
            },
        };
        return result;
    }

    /// Omit<T, K> - Remove specified keys from T
    pub fn omit(self: *UtilityTypes, ty: *const Type, keys: []const []const u8) !*Type {
        if (std.meta.activeTag(ty.*) != .Struct) return error.OmitRequiresStruct;

        const source = ty.Struct;
        var new_fields = std.ArrayList(Type.StructType.Field).empty;
        defer new_fields.deinit(self.allocator);

        outer: for (source.fields) |field| {
            for (keys) |key| {
                if (std.mem.eql(u8, field.name, key)) {
                    continue :outer;
                }
            }
            try new_fields.append(self.allocator, field);
        }

        const name = try self.formatKeyedName("Omit", source.name, keys);
        errdefer self.allocator.free(name);
        const owned_fields = try new_fields.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned_fields);

        const result = try self.allocator.create(Type);
        result.* = Type{
            .Struct = .{
                .name = name,
                .fields = owned_fields,
            },
        };
        return result;
    }

    /// Readonly<T> - Make all properties readonly.
    pub fn readonly(self: *UtilityTypes, ty: *const Type) !*Type {
        if (std.meta.activeTag(ty.*) != .Struct) {
            return @constCast(ty);
        }

        const original = ty.Struct;
        const new_fields = try self.allocator.alloc(Type.StructType.Field, original.fields.len);
        errdefer self.allocator.free(new_fields);
        for (original.fields, 0..) |field, i| {
            new_fields[i] = .{
                .name = field.name,
                .type = field.type,
                .readonly = true,
            };
        }

        const name = try std.fmt.allocPrint(self.allocator, "Readonly<{s}>", .{original.name});
        errdefer self.allocator.free(name);

        const result = try self.allocator.create(Type);
        result.* = Type{
            .Struct = .{
                .name = name,
                .fields = new_fields,
            },
        };
        return result;
    }

    /// Record<K, V> - Create object type with keys K and values V
    pub fn record(self: *UtilityTypes, key_type: *const Type, value_type: *const Type) !*Type {
        const result = try self.allocator.create(Type);
        result.* = Type{
            .Map = .{
                .key_type = key_type,
                .value_type = value_type,
            },
        };
        return result;
    }

    /// Exclude<T, U> - Remove types from T that are assignable to U
    pub fn exclude(self: *UtilityTypes, ty: *const Type, excluded: *const Type, checker: anytype) !*Type {
        if (std.meta.activeTag(ty.*) != .Union) {
            if (checker.isSubtype(ty, excluded)) {
                const result = try self.allocator.create(Type);
                result.* = Type.Never;
                return result;
            }
            return @constCast(ty);
        }

        var remaining = std.ArrayList(Type.UnionType.Variant).empty;
        defer remaining.deinit(self.allocator);

        for (ty.Union.variants) |*variant| {
            if (variant.data_type) |*data| {
                if (!checker.isSubtype(data, excluded)) {
                    try remaining.append(self.allocator, variant.*);
                }
            } else {
                try remaining.append(self.allocator, variant.*);
            }
        }

        if (remaining.items.len == 0) {
            const result = try self.allocator.create(Type);
            result.* = Type.Never;
            return result;
        }

        const owned_variants = try remaining.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned_variants);
        const result = try self.allocator.create(Type);
        result.* = Type{
            .Union = .{
                .name = ty.Union.name,
                .variants = owned_variants,
            },
        };
        return result;
    }

    /// Extract<T, U> - Keep only types from T that are assignable to U
    pub fn extract(self: *UtilityTypes, ty: *const Type, extracted: *const Type, checker: anytype) !*Type {
        if (std.meta.activeTag(ty.*) != .Union) {
            if (checker.isSubtype(ty, extracted)) {
                return @constCast(ty);
            }
            const result = try self.allocator.create(Type);
            result.* = Type.Never;
            return result;
        }

        var kept = std.ArrayList(Type.UnionType.Variant).empty;
        defer kept.deinit(self.allocator);

        for (ty.Union.variants) |*variant| {
            if (variant.data_type) |*data| {
                if (checker.isSubtype(data, extracted)) {
                    try kept.append(self.allocator, variant.*);
                }
            }
        }

        if (kept.items.len == 0) {
            const result = try self.allocator.create(Type);
            result.* = Type.Never;
            return result;
        }

        const owned_variants = try kept.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned_variants);
        const result = try self.allocator.create(Type);
        result.* = Type{
            .Union = .{
                .name = ty.Union.name,
                .variants = owned_variants,
            },
        };
        return result;
    }

    /// NonNullable<T> - Remove null and undefined from T
    pub fn nonNullable(self: *UtilityTypes, ty: *const Type) !*Type {
        if (std.meta.activeTag(ty.*) == .Optional) {
            return @constCast(ty.Optional);
        }
        _ = self;
        return @constCast(ty);
    }

    /// ReturnType<T> - Extract return type of function type
    pub fn returnType(self: *UtilityTypes, ty: *const Type) !*Type {
        if (std.meta.activeTag(ty.*) != .Function) return error.ReturnTypeRequiresFunction;
        _ = self;
        return @constCast(ty.Function.return_type);
    }

    /// Parameters<T> - Extract parameter types as tuple
    pub fn parameters(self: *UtilityTypes, ty: *const Type) !*Type {
        if (std.meta.activeTag(ty.*) != .Function) return error.ParametersRequiresFunction;

        const result = try self.allocator.create(Type);
        result.* = Type{
            .Tuple = .{
                .element_types = ty.Function.params,
            },
        };
        return result;
    }

    /// Awaited<T> - Recursively unwrap Future<T> (with cycle depth cap)
    pub fn awaited(self: *UtilityTypes, ty: *const Type) !*Type {
        _ = self;
        var current: *const Type = ty;
        var depth: usize = 0;
        while (depth < 32 and std.meta.activeTag(current.*) == .Future) : (depth += 1) {
            current = current.Future;
        }
        return @constCast(current);
    }
};
