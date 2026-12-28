const AddressableSize = u49;

pub const TaggedPointer = packed struct(u64) {
    _ptr: AddressableSize,
    data: Tag,

    pub const Tag = u15;

    pub inline fn init(ptr: anytype, data: Tag) TaggedPointer {
        const Ptr = @TypeOf(ptr);
        if (comptime Ptr == @TypeOf(null)) {
            return .{ ._ptr = 0, .data = data };
        }

        if (comptime @typeInfo(Ptr) != .pointer and Ptr != ?*anyopaque) {
            @compileError(@typeName(Ptr) ++ " must be a ptr, received: " ++ @tagName(@typeInfo(Ptr)));
        }

        const address = @intFromPtr(ptr);
        if (address > std.math.maxInt(AddressableSize)) {
            @panic("TaggedPointer: pointer address exceeds addressable range");
        }

        return TaggedPointer{
            ._ptr = @intCast(address),
            .data = data,
        };
    }

    pub inline fn get(this: TaggedPointer, comptime Type: type) *Type {
        return @as(*Type, @ptrFromInt(@as(usize, @intCast(this._ptr))));
    }

    pub inline fn from(val: anytype) TaggedPointer {
        const ValueType = @TypeOf(val);
        return switch (ValueType) {
            f64, i64, u64 => @bitCast(val),
            ?*anyopaque, *anyopaque => @bitCast(@intFromPtr(val)),
            else => @compileError("Unsupported type: " ++ @typeName(ValueType)),
        };
    }

    pub inline fn to(this: TaggedPointer) *anyopaque {
        const raw: u64 = @bitCast(this);
        std.debug.assert(raw != 0);
        return @ptrFromInt(raw);
    }

    pub inline fn toOpt(this: TaggedPointer) ?*anyopaque {
        const raw: u64 = @bitCast(this);
        if (raw == 0) return null;
        return @ptrFromInt(raw);
    }
};

const TypeMapT = struct {
    value: TaggedPointer.Tag,
    ty: type,
    name: [:0]const u8,
};
pub fn TypeMap(comptime Types: anytype) type {
    return [Types.len]TypeMapT;
}

pub fn TagTypeEnumWithTypeMap(comptime Types: anytype) struct {
    tag_type: type,
    ty_map: TypeMap(Types),
} {
    @setEvalBranchQuota(100000);

    var typeMap: TypeMap(Types) = undefined;
    var field_names: [Types.len][:0]const u8 = undefined;
    var field_values: [Types.len]TaggedPointer.Tag = undefined;

    @memset(&typeMap, TypeMapT{ .value = 0, .ty = void, .name = "" });

    var field_count: usize = 0;

    inline for (Types, 0..) |field, i| {
        const name = comptime @typeName(field);
        const value: TaggedPointer.Tag = brk: {
            for (field_names[0..field_count], field_values[0..field_count]) |existing_name, existing_value| {
                if (std.mem.eql(u8, existing_name, name)) break :brk existing_value;
            }

            const next_value: TaggedPointer.Tag = 1024 - field_count;
            field_names[field_count] = name;
            field_values[field_count] = next_value;
            field_count += 1;
            break :brk next_value;
        };
        typeMap[i] = .{ .value = value, .ty = field, .name = name };
    }

    return .{
        .tag_type = @Enum(TaggedPointer.Tag, .nonexhaustive, field_names[0..field_count], field_values[0..field_count]),
        .ty_map = typeMap,
    };
}

pub fn TaggedPointerUnion(comptime Types: anytype) type {
    const result = TagTypeEnumWithTypeMap(Types);

    const TagType: type = result.tag_type;

    return struct {
        pub const Tag = TagType;
        pub const TagInt = TaggedPointer.Tag;
        pub const type_map: TypeMap(Types) = result.ty_map;
        repr: TaggedPointer,

        pub const Null: @This() = .{ .repr = .{ ._ptr = 0, .data = 0 } };

        pub fn clear(this: *@This()) void {
            this.* = Null;
        }

        pub fn typeFromTag(comptime the_tag: comptime_int) type {
            for (type_map) |entry| {
                if (entry.value == the_tag) return entry.ty;
            }
            @compileError("Unknown tag: " ++ the_tag);
        }

        pub fn typeNameFromTag(the_tag: TagInt) ?[]const u8 {
            inline for (type_map) |entry| {
                if (entry.value == the_tag) return entry.name;
            }
            return null;
        }

        pub fn typeName(this: This) ?[]const u8 {
            return @tagName(this.tag());
        }

        const This = @This();
        fn tagValueForType(comptime Type: type) ?TagInt {
            @setEvalBranchQuota(10000000);

            const name = @typeName(Type);
            inline for (type_map) |entry| {
                if (entry.ty == Type) return entry.value;
            }
            inline for (type_map) |entry| {
                if (std.mem.eql(u8, entry.name, name)) return entry.value;
            }
            const base_name = bun.meta.typeBaseName(name);
            var matched: ?TagInt = null;
            inline for (type_map) |entry| {
                if (std.mem.eql(u8, bun.meta.typeBaseName(entry.name), base_name)) {
                    if (matched != null and matched.? != entry.value) {
                        @compileError("TaggedPointerUnion: ambiguous base type name '" ++ base_name ++ "' for " ++ name);
                    }
                    matched = entry.value;
                }
            }
            return matched;
        }

        pub fn assert_type(comptime Type: type) void {
            const name = comptime @typeName(Type);
            if (comptime tagValueForType(Type) == null) {
                @compileError("TaggedPointerUnion does not have " ++ name ++ ".");
            }
        }
        pub inline fn get(this: This, comptime Type: type) ?*Type {
            comptime assert_type(Type);

            return if (this.is(Type)) this.as(Type) else null;
        }

        pub inline fn tag(this: This) TagType {
            return @as(TagType, @enumFromInt(this.repr.data));
        }

        pub fn case(comptime Type: type) Tag {
            return @enumFromInt(comptime tagValueForType(Type) orelse @compileError("TaggedPointerUnion does not have " ++ @typeName(Type) ++ "."));
        }

        /// unsafely cast a tagged pointer to a specific type, without checking that it's really that type
        pub inline fn as(this: This, comptime Type: type) *Type {
            return this.repr.get(Type);
        }

        pub inline fn setUintptr(this: *This, value: AddressableSize) void {
            this.repr._ptr = value;
        }

        pub inline fn asUintptr(this: This) AddressableSize {
            return this.repr._ptr;
        }

        pub inline fn is(this: This, comptime Type: type) bool {
            comptime assert_type(Type);
            return this.repr.data == comptime tagValueForType(Type).?;
        }

        pub fn set(this: *@This(), _ptr: anytype) void {
            this.* = @This().init(_ptr);
        }

        pub inline fn isValidPtr(_ptr: ?*anyopaque) bool {
            return This.isValid(This.from(_ptr));
        }

        pub inline fn isValid(this: This) bool {
            return switch (this.repr.data) {
                @intFromEnum(
                    @field(Tag, @typeName(Types[Types.len - 1])),
                )...@intFromEnum(
                    @field(Tag, @typeName(Types[0])),
                ) => true,
                else => false,
            };
        }

        pub inline fn from(_ptr: ?*anyopaque) This {
            return This{ .repr = TaggedPointer.from(_ptr) };
        }

        pub inline fn ptr(this: This) *anyopaque {
            return this.repr.to();
        }

        pub inline fn ptrUnsafe(this: This) *anyopaque {
            @setRuntimeSafety(false);
            return this.repr.to();
        }

        pub inline fn init(_ptr: anytype) @This() {
            const tyinfo = @typeInfo(@TypeOf(_ptr));
            if (tyinfo != .pointer) @compileError("Only pass pointers to TaggedPointerUnion.init(), you gave us a: " ++ @typeName(@TypeOf(_ptr)));

            const Type = std.meta.Child(@TypeOf(_ptr));
            return initWithType(Type, _ptr);
        }

        pub inline fn initWithType(comptime Type: type, _ptr: anytype) @This() {
            const tyinfo = @typeInfo(@TypeOf(_ptr));
            if (tyinfo != .pointer) @compileError("Only pass pointers to TaggedPointerUnion.init(), you gave us a: " ++ @typeName(@TypeOf(_ptr)));
            // there will be a compiler error if the passed in type doesn't exist in the enum
            return This{ .repr = TaggedPointer.init(_ptr, comptime tagValueForType(Type) orelse @compileError("TaggedPointerUnion does not have " ++ @typeName(Type) ++ ".")) };
        }

        pub inline fn isNull(this: This) bool {
            return this.repr._ptr == 0;
        }

        pub inline fn call(this: This, comptime fn_name: []const u8, args_without_this: anytype, comptime Ret: type) Ret {
            inline for (type_map) |entry| {
                if (this.repr.data == entry.value) {
                    const pointer = this.as(entry.ty);
                    const func = &@field(entry.ty, fn_name);
                    const args = brk: {
                        var args: std.meta.ArgsTuple(@TypeOf(@field(entry.ty, fn_name))) = undefined;
                        args[0] = pointer;

                        inline for (args_without_this, 1..) |a, i| {
                            args[i] = a;
                        }

                        break :brk args;
                    };
                    return @call(.auto, func, args);
                }
            }
            @panic("Invalid tag");
        }
    };
}

const bun = @import("bun");
const std = @import("std");
