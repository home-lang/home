//! Type interner — Phase 3 / Phase 5 of TS_PARITY_PLAN.
//!
//! Wraps the SoA `Pool` with structural-equality interning for immutable
//! type keys. Objects, callable signatures, and declaration-scoped type
//! parameters retain distinct identities. TypeIds key the relation cache;
//! different identities can still be structurally compatible.
//!
//! Phase 5.A.7 introduces 64-shard lock striping for the dedup
//! tables. Each shard owns its own `TypeKey → TypeId` map, key arena,
//! and atomic-based RwLock; shard selection is `Wyhash(key) & 0x3F`.
//! The shared `Pool` backing storage stays single — payload appends
//! are serialized through `pool_mu`, but reads remain lock-free
//! once a writer publishes a header (we pre-reserve generous Pool
//! capacities at init so reads never observe a half-published append).
//! `TypeId` itself stays a flat 32-bit index — sharding is purely an
//! internal dedup-table partitioning, so `Primitive.*` constants
//! retain their numeric ids and every existing `pool.headers.items[id]`
//! call site keeps working unchanged.
//!
//! Equal TypeIds provide a constant-time identity check. Distinct types
//! require the relation engine to determine structural compatibility.

const std = @import("std");
const hir = @import("hir");
const types = @import("types.zig");

pub const TypeId = types.TypeId;
pub const StringId = types.StringId;
pub const Pool = types.Pool;
pub const Primitive = types.Primitive;

/// Number of dedup-table shards. 64 keeps single-shard contention near
/// zero even with 16+ checker workers and matches the string interner
/// (`packages/string_interner`) for cache-line and analysis simplicity.
pub const N_SHARDS: u32 = 64;
const SHARD_MASK: u32 = N_SHARDS - 1; // 0x3F

/// Pre-reserved Pool header capacity. Picked to comfortably cover any
/// realistic TS program (Prisma generated `client.d.ts` is ~ 200 K
/// types; VS Code's full `tsc` is ~ 600 K). With this many slots
/// reserved up front, `headers.append` never reallocates during
/// checking, so concurrent readers of `pool.headers.items[id]` never
/// observe a torn slice header. If we ever exceed this, growth still
/// works correctly under `pool_mu`, just with a one-shot reallocation.
pub const POOL_INITIAL_CAPACITY: u32 = 1 << 20; // 1 Mi types

/// Minimal atomics-based RwLock — same shape as the one in
/// `string_interner`, kept local so the two interners can evolve
/// independently. Reader-preferred; under contention readers spin
/// briefly, writers wait for active readers to drain. Adequate for
/// the per-shard hot path (one map lookup or one append).
pub const RwLock = struct {
    state: std.atomic.Value(u32),

    const WRITER_BIT: u32 = 1 << 31;

    pub fn init() RwLock {
        return .{ .state = std.atomic.Value(u32).init(0) };
    }

    pub fn lockShared(self: *RwLock) void {
        while (true) {
            const s = self.state.load(.acquire);
            if ((s & WRITER_BIT) == 0) {
                if (self.state.cmpxchgWeak(s, s + 1, .acquire, .monotonic) == null) {
                    return;
                }
            }
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlockShared(self: *RwLock) void {
        _ = self.state.fetchSub(1, .release);
    }

    pub fn lock(self: *RwLock) void {
        // Acquire the writer bit (excludes other writers).
        while (true) {
            const s = self.state.load(.acquire);
            if ((s & WRITER_BIT) == 0) {
                if (self.state.cmpxchgWeak(s, s | WRITER_BIT, .acquire, .monotonic) == null) {
                    break;
                }
            }
            std.atomic.spinLoopHint();
        }
        // Wait for any active readers to drain.
        while ((self.state.load(.acquire) & ~WRITER_BIT) != 0) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *RwLock) void {
        _ = self.state.fetchAnd(~WRITER_BIT, .release);
    }
};

/// Structural key. The interner hashes + compares these to dedup.
///
/// Numeric / bool literals carry their full value so `42` ≠ `43`,
/// `true` ≠ `false`. Compound types (union, intersection, …) carry
/// pre-computed `TypeId` lists, which lets the interner key on
/// `(kind_tag, sorted_member_ids)` rather than re-walking the
/// nested structure.
pub const TypeKey = union(Kind) {
    string_lit: StringId,
    number_lit: u64,
    bigint_lit: StringId,
    boolean_lit: bool,
    symbol_lit: types.UniqueSymbolIdentity,
    /// Enum-member literal (`Choice.Yes`). Keyed on the owning
    /// enum + member names *and* the underlying value so that two
    /// distinct members collapse only when they truly name the same
    /// member, and never collide with the bare literal sharing the
    /// value. `value` is the regular `LiteralData` written into the
    /// literal payload column. Mirrors tsc's `enumLiteralTypes`
    /// keyed by `(enumSymbol, value)`.
    enum_lit: struct {
        enum_name: StringId,
        member_name: StringId,
        value: types.LiteralData,
    },
    /// Union members are canonical; an alias declaration is part of the key
    /// so a named union cannot rename an unrelated structural union.
    union_t: struct {
        members: []const TypeId,
        alias: ?types.UnionAliasIdentity = null,
    },
    intersection: []const TypeId,
    conditional: types.ConditionalPayload,
    mapped: types.MappedPayload,
    indexed_access: types.IndexedAccessPayload,
    keyof: TypeId,
    template_literal: struct {
        texts: []const StringId,
        types: []const TypeId,
    },
    string_mapping: types.StringMappingPayload,
    tuple: []const types.TupleElement,
    type_parameter: types.TypeParameterPayload,
    instantiation: struct {
        origin: TypeId,
        args: []const TypeId,
    },

    pub const Kind = enum(u8) {
        string_lit,
        number_lit,
        bigint_lit,
        boolean_lit,
        symbol_lit,
        enum_lit,
        union_t,
        intersection,
        conditional,
        mapped,
        indexed_access,
        keyof,
        template_literal,
        string_mapping,
        tuple,
        type_parameter,
        instantiation,
    };

    inline fn mix64(z_in: u64) u64 {
        var z = z_in +% 0x9e3779b97f4a7c15;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    pub fn hash(self: TypeKey) u64 {
        const tag: u64 = @backingInt(@as(Kind, self));
        switch (self) {
            .string_lit => |id| return mix64((tag << 56) ^ @as(u64, id)),
            .number_lit => |bits| return mix64((tag << 56) ^ bits),
            .bigint_lit => |id| return mix64((tag << 56) ^ @as(u64, id)),
            .boolean_lit => |b| return mix64((tag << 56) ^ @as(u64, @intFromBool(b))),
            .keyof => |op| return mix64((tag << 56) ^ @as(u64, op)),
            .union_t => |u| {
                if (u.alias == null and u.members.len == 2) {
                    return mix64((tag << 56) ^ (@as(u64, u.members[0]) << 32) ^ @as(u64, u.members[1]));
                }
            },
            .intersection => |members| {
                if (members.len == 2) {
                    return mix64((tag << 56) ^ (@as(u64, members[0]) << 32) ^ @as(u64, members[1]));
                }
            },
            .indexed_access => |ia| return mix64((tag << 56) ^ (@as(u64, ia.object) << 32) ^ @as(u64, ia.index)),
            .conditional => |c| return mix64(
                mix64((tag << 56) ^ (@as(u64, c.check_type) << 32) ^ @as(u64, c.extends_type)) ^
                    ((@as(u64, c.true_branch) << 32) ^ @as(u64, c.false_branch)) ^
                    (@as(u64, @intFromBool(c.is_distributive)) << 63),
            ),
            .mapped => |m| return mix64(
                mix64((tag << 56) ^
                    (@as(u64, m.constraint) << 32) ^
                    @as(u64, m.template)) ^
                    @as(u64, m.key_parameter) ^
                    (@as(u64, @backingInt(m.readonly)) << 48) ^
                    (@as(u64, @backingInt(m.optional)) << 50),
            ),
            .string_mapping => |sm| return mix64((tag << 56) ^ (@as(u64, @backingInt(sm.kind)) << 48) ^ @as(u64, sm.inner)),
            .instantiation => |inst| {
                if (inst.args.len == 1) {
                    return mix64((tag << 56) ^ (@as(u64, inst.origin) << 32) ^ @as(u64, inst.args[0]));
                } else if (inst.args.len == 2) {
                    return mix64(
                        mix64((tag << 56) ^ @as(u64, inst.origin)) ^
                            ((@as(u64, inst.args[0]) << 32) ^ @as(u64, inst.args[1])),
                    );
                }
            },
            else => {},
        }
        var hasher = std.hash.Wyhash.init(0xC73C73C73C73C73C);
        hasher.update(&[_]u8{@backingInt(@as(Kind, self))});
        switch (self) {
            .string_lit => |id| hasher.update(std.mem.asBytes(&id)),
            .number_lit => |bits| hasher.update(std.mem.asBytes(&bits)),
            .bigint_lit => |id| hasher.update(std.mem.asBytes(&id)),
            .boolean_lit => |b| hasher.update(std.mem.asBytes(&b)),
            .symbol_lit => |identity| {
                hasher.update(std.mem.asBytes(&identity.name));
                hasher.update(std.mem.asBytes(&identity.declaration));
            },
            .enum_lit => |e| {
                hasher.update(std.mem.asBytes(&e.enum_name));
                hasher.update(std.mem.asBytes(&e.member_name));
                hasher.update(&[_]u8{@backingInt(@as(types.LiteralTag, e.value))});
                switch (e.value) {
                    .string_lit => |sid| hasher.update(std.mem.asBytes(&sid)),
                    .number_lit => |bits| hasher.update(std.mem.asBytes(&bits)),
                    .bigint_lit => |sid| hasher.update(std.mem.asBytes(&sid)),
                    .boolean_lit => |b| hasher.update(std.mem.asBytes(&b)),
                    .symbol_lit => |identity| {
                        hasher.update(std.mem.asBytes(&identity.name));
                        hasher.update(std.mem.asBytes(&identity.declaration));
                    },
                }
            },
            .union_t => |u| {
                for (u.members) |m| hasher.update(std.mem.asBytes(&m));
                if (u.alias) |alias| {
                    hasher.update(&[_]u8{1});
                    hasher.update(std.mem.asBytes(&alias.name));
                    hasher.update(std.mem.asBytes(&alias.declaration));
                    hasher.update(std.mem.asBytes(&alias.origin));
                } else hasher.update(&[_]u8{0});
            },
            .intersection => |members| {
                for (members) |m| hasher.update(std.mem.asBytes(&m));
            },
            .conditional => |c| {
                hasher.update(std.mem.asBytes(&c.check_type));
                hasher.update(std.mem.asBytes(&c.extends_type));
                hasher.update(std.mem.asBytes(&c.true_branch));
                hasher.update(std.mem.asBytes(&c.false_branch));
                hasher.update(&[_]u8{@intFromBool(c.is_distributive)});
            },
            .mapped => |m| {
                hasher.update(std.mem.asBytes(&m.constraint));
                hasher.update(std.mem.asBytes(&m.template));
                hasher.update(std.mem.asBytes(&m.key_parameter));
                hasher.update(std.mem.asBytes(&@backingInt(m.readonly)));
                hasher.update(std.mem.asBytes(&@backingInt(m.optional)));
            },
            .indexed_access => |ia| {
                hasher.update(std.mem.asBytes(&ia.object));
                hasher.update(std.mem.asBytes(&ia.index));
            },
            .keyof => |op| hasher.update(std.mem.asBytes(&op)),
            .template_literal => |tl| {
                for (tl.texts) |text| hasher.update(std.mem.asBytes(&text));
                hasher.update(&[_]u8{0xff});
                for (tl.types) |t| hasher.update(std.mem.asBytes(&t));
            },
            .string_mapping => |sm| {
                hasher.update(&[_]u8{@backingInt(sm.kind)});
                hasher.update(std.mem.asBytes(&sm.inner));
            },
            .tuple => |elems| {
                for (elems) |e| {
                    hasher.update(std.mem.asBytes(&e.type));
                    const flags: u8 = (@as(u8, @intFromBool(e.is_optional)) << 0) |
                        (@as(u8, @intFromBool(e.is_rest)) << 1);
                    hasher.update(&[_]u8{flags});
                }
            },
            .type_parameter => |tp| {
                hasher.update(std.mem.asBytes(&tp.name));
                hasher.update(std.mem.asBytes(&tp.constraint));
                hasher.update(std.mem.asBytes(&tp.default));
                hasher.update(&[_]u8{@backingInt(tp.variance)});
                hasher.update(&[_]u8{@intFromBool(tp.is_const)});
            },
            .instantiation => |inst| {
                hasher.update(std.mem.asBytes(&inst.origin));
                for (inst.args) |a| hasher.update(std.mem.asBytes(&a));
            },
        }
        return hasher.final();
    }

    pub fn eql(self: TypeKey, other: TypeKey) bool {
        if (@as(Kind, self) != @as(Kind, other)) return false;
        return switch (self) {
            .string_lit => |a| a == other.string_lit,
            .number_lit => |a| a == other.number_lit,
            .bigint_lit => |a| a == other.bigint_lit,
            .boolean_lit => |a| a == other.boolean_lit,
            .symbol_lit => |a| a.name == other.symbol_lit.name and a.declaration == other.symbol_lit.declaration,
            .enum_lit => |a| blk: {
                const b = other.enum_lit;
                if (a.enum_name != b.enum_name or a.member_name != b.member_name) break :blk false;
                if (@as(types.LiteralTag, a.value) != @as(types.LiteralTag, b.value)) break :blk false;
                break :blk switch (a.value) {
                    .string_lit => |sid| sid == b.value.string_lit,
                    .number_lit => |bits| bits == b.value.number_lit,
                    .bigint_lit => |sid| sid == b.value.bigint_lit,
                    .boolean_lit => |bv| bv == b.value.boolean_lit,
                    .symbol_lit => |identity| identity.name == b.value.symbol_lit.name and identity.declaration == b.value.symbol_lit.declaration,
                };
            },
            .union_t => |a| blk: {
                const b = other.union_t;
                if (!std.mem.eql(TypeId, a.members, b.members)) break :blk false;
                if (a.alias) |alias| {
                    const other_alias = b.alias orelse break :blk false;
                    break :blk alias.name == other_alias.name and alias.declaration == other_alias.declaration and alias.origin == other_alias.origin;
                }
                break :blk b.alias == null;
            },
            .intersection => |a| std.mem.eql(TypeId, a, other.intersection),
            .conditional => |a| {
                const b = other.conditional;
                return a.check_type == b.check_type and
                    a.extends_type == b.extends_type and
                    a.true_branch == b.true_branch and
                    a.false_branch == b.false_branch and
                    a.is_distributive == b.is_distributive;
            },
            .mapped => |a| {
                const b = other.mapped;
                return a.constraint == b.constraint and
                    a.template == b.template and
                    a.key_parameter == b.key_parameter and
                    a.readonly == b.readonly and
                    a.optional == b.optional;
            },
            .indexed_access => |a| {
                return a.object == other.indexed_access.object and
                    a.index == other.indexed_access.index;
            },
            .keyof => |a| a == other.keyof,
            .template_literal => |a| {
                const b = other.template_literal;
                return std.mem.eql(StringId, a.texts, b.texts) and
                    std.mem.eql(TypeId, a.types, b.types);
            },
            .string_mapping => |a| {
                const b = other.string_mapping;
                return a.kind == b.kind and a.inner == b.inner;
            },
            .tuple => |a| {
                const b = other.tuple;
                if (a.len != b.len) return false;
                for (a, b) |ea, eb| {
                    if (ea.type != eb.type or ea.is_optional != eb.is_optional or ea.is_rest != eb.is_rest) {
                        return false;
                    }
                }
                return true;
            },
            .type_parameter => |a| {
                const b = other.type_parameter;
                return a.name == b.name and
                    a.constraint == b.constraint and
                    a.default == b.default and
                    a.variance == b.variance and
                    a.is_const == b.is_const;
            },
            .instantiation => |a| {
                const b = other.instantiation;
                return a.origin == b.origin and std.mem.eql(TypeId, a.args, b.args);
            },
        };
    }
};

const KeyHashCtx = struct {
    pub fn hash(_: KeyHashCtx, k: TypeKey) u64 {
        return k.hash();
    }
    pub fn eql(_: KeyHashCtx, a: TypeKey, b: TypeKey) bool {
        return a.eql(b);
    }
};

const PrehashedTypeKey = struct {
    key: TypeKey,
    hash: u64,
};

const PrehashedTypeKeyContext = struct {
    pub fn hash(_: @This(), probe: PrehashedTypeKey) u64 {
        return probe.hash;
    }

    pub fn eql(_: @This(), probe: PrehashedTypeKey, stored: TypeKey) bool {
        return probe.key.eql(stored);
    }
};

fn shardIndexFor(key_hash: u64) u32 {
    return @as(u32, @truncate(key_hash)) & SHARD_MASK;
}

/// Per-shard dedup state. Each shard owns its own hash table + key
/// arena, guarded by an RwLock. Shard selection is `wyhash(key) & 63`.
const Shard = struct {
    mu: RwLock align(64) = RwLock.init(),
    /// `TypeKey` → `TypeId`. Keys store *owned* slices when the key is
    /// list-shaped (union/intersection/tuple/instantiation); the
    /// per-shard arena owns those slices.
    table: std.HashMapUnmanaged(TypeKey, TypeId, KeyHashCtx, std.hash_map.default_max_load_percentage) = .empty,
    /// Arena backing key-owned slices that hash into this shard.
    key_arena: std.heap.ArenaAllocator,

    fn init(gpa: std.mem.Allocator) Shard {
        return .{
            .key_arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    fn deinit(self: *Shard, gpa: std.mem.Allocator) void {
        self.table.deinit(gpa);
        self.key_arena.deinit();
    }
};

/// Tiny atomic spin mutex — std.Thread.Mutex isn't available on the
/// Zig version we target, and the L2 cache in `relation.zig` already
/// uses the same pattern. The pool write path is short (a few
/// `ArrayList.append` calls) so spinning is fine.
pub const SpinMutex = struct {
    state: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn lock(self: *SpinMutex) void {
        while (self.state.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *SpinMutex) void {
        self.state.store(false, .release);
    }
};

pub const Interner = struct {
    gpa: std.mem.Allocator,
    pool: Pool,
    /// 64 dedup shards, addressed by `wyhash(TypeKey) & 0x3F`.
    shards: [N_SHARDS]Shard,
    /// True when this interner is exclusively owned by a single-threaded
    /// compilation (`initExclusive`): uses shard 0 directly with no atomic
    /// lock/unlock overhead and skips initializing shards 1..63.
    exclusive: bool = false,
    /// Single mutex serializing writes to `pool` (header + payload
    /// appends). Reads of `pool.headers.items[id]` etc. are lock-free
    /// because `Pool.init` pre-reserves enough capacity that growth
    /// never reallocates during normal operation.
    pool_mu: SpinMutex = .{},

    /// `TypeId` → enum-member identity for enum-literal types
    /// (`Choice.Yes`). Populated only when an enum member is accessed,
    /// so it stays small. Written under `pool_mu` alongside the header
    /// append; readers consult it lock-free after the writer has
    /// published the entry (the `is_enum_literal` header flag gates
    /// every lookup).
    enum_literal_info: std.AutoHashMapUnmanaged(TypeId, types.EnumLiteralInfo) = .empty,
    /// Deduplication caches for `Array<T>` and `ReadonlyArray<T>` keyed by element `TypeId`.
    array_cache: std.AutoHashMapUnmanaged(TypeId, TypeId) = .empty,
    readonly_array_cache: std.AutoHashMapUnmanaged(TypeId, TypeId) = .empty,
    /// Named union origins are sparse. The TypeKey carries this identity for
    /// deduplication; this reverse map lets transfer preserve it by TypeId.
    /// Checker reads use `unionAliasInfo` because writers may rehash the map.
    union_alias_info: std.AutoHashMapUnmanaged(TypeId, types.UnionAliasIdentity) = .empty,
    /// Buffers that `reserveLent` has replaced.
    outgrown: std.ArrayListUnmanaged(struct { bytes: []u8, alignment: std.mem.Alignment }) = .empty,

    /// Make room in a pool whose slices are lent out, as by `unionMembers`.
    /// Callers walk such a slice while relating or resolving types, which can
    /// add types, so a buffer that has to move is kept until `deinit`. Growing
    /// by doubling keeps those below the size of the pool itself.
    pub fn reserveLent(self: *Interner, comptime column: std.meta.FieldEnum(Pool), additional: usize) error{OutOfMemory}!void {
        const list = &@field(self.pool, @tagName(column));
        const needed = list.items.len + additional;
        if (needed <= list.capacity) return;
        const capacity = @max(needed, list.capacity * 2);
        const old = list.allocatedSlice();
        if (self.gpa.resize(old, capacity)) {
            list.capacity = capacity;
            return;
        }
        const Element = std.meta.Elem(@TypeOf(list.items));
        try self.outgrown.ensureUnusedCapacity(self.gpa, 1);
        const grown = try self.gpa.alloc(Element, capacity);
        @memcpy(grown[0..list.items.len], list.items);
        if (old.len != 0) self.outgrown.appendAssumeCapacity(.{ .bytes = std.mem.sliceAsBytes(old), .alignment = .of(Element) });
        list.items.ptr = grown.ptr;
        list.capacity = capacity;
    }

    inline fn lockPool(self: *Interner) void {
        if (!self.exclusive) self.pool_mu.lock();
    }

    inline fn unlockPool(self: *Interner) void {
        if (!self.exclusive) self.pool_mu.unlock();
    }

    pub fn init(gpa: std.mem.Allocator) !Interner {
        return initWithHeaderCapacity(gpa, POOL_INITIAL_CAPACITY, false);
    }

    /// Demand-sized storage for an exclusively owned compilation. The caller
    /// must serialize mutation; completed source owners may then be shared read-only.
    /// Unlike the shared-reader mode, preparing many files does not reserve a
    /// million headers for each file before any types have been checked.
    pub fn initExclusive(gpa: std.mem.Allocator) !Interner {
        return initWithHeaderCapacity(gpa, types.Primitive.first_dynamic, true);
    }

    fn initWithHeaderCapacity(gpa: std.mem.Allocator, capacity: u32, exclusive: bool) !Interner {
        var self: Interner = .{
            .gpa = gpa,
            .pool = try Pool.init(gpa),
            .shards = undefined,
            .exclusive = exclusive,
        };
        errdefer self.pool.deinit();
        // Shared-reader callers reserve generous capacity across headers and
        // all payload/element columns; exclusively owned compilations start
        // with primitives and grow on demand.
        if (exclusive) {
            try self.pool.headers.ensureTotalCapacity(gpa, capacity);
        } else {
            try self.pool.reserveSharedCapacity(gpa, capacity);
        }
        const shard_count: u32 = if (exclusive) 1 else N_SHARDS;
        var i: u32 = 0;
        while (i < shard_count) : (i += 1) {
            self.shards[i] = Shard.init(gpa);
        }
        return self;
    }

    pub fn deinit(self: *Interner) void {
        const shard_count: u32 = if (self.exclusive) 1 else N_SHARDS;
        var i: u32 = 0;
        while (i < shard_count) : (i += 1) {
            self.shards[i].deinit(self.gpa);
        }
        self.enum_literal_info.deinit(self.gpa);
        self.array_cache.deinit(self.gpa);
        self.readonly_array_cache.deinit(self.gpa);
        self.union_alias_info.deinit(self.gpa);
        for (self.outgrown.items) |buffer| self.gpa.rawFree(buffer.bytes, buffer.alignment, @returnAddress());
        self.outgrown.deinit(self.gpa);
        self.pool.deinit();
    }

    /// Intern a string literal type. Returns a stable `TypeId`.
    pub fn internStringLiteral(self: *Interner, value: StringId) !TypeId {
        const key: TypeKey = .{ .string_lit = value };
        return try self.internKey(key, .{ .is_string = true, .is_literal = true });
    }

    pub fn internNumberLiteral(self: *Interner, value: f64) !TypeId {
        // TypeScript keeps number literal types in a Map, whose
        // SameValueZero keys make `-0` the `0` literal and collapse all NaNs.
        const canonical: f64 = if (std.math.isNan(value))
            std.math.nan(f64)
        else if (value == 0)
            0
        else
            value;
        const bits: u64 = @bitCast(canonical);
        const key: TypeKey = .{ .number_lit = bits };
        return try self.internKey(key, .{ .is_number = true, .is_literal = true });
    }

    pub fn internBigIntLiteral(self: *Interner, digits: StringId) !TypeId {
        const key: TypeKey = .{ .bigint_lit = digits };
        return try self.internKey(key, .{ .is_bigint = true, .is_literal = true });
    }

    pub fn internBooleanLiteral(_: *Interner, value: bool) TypeId {
        // Reuse the pre-interned primitives.
        return if (value) Primitive.true_lit else Primitive.false_lit;
    }

    /// Intern a nominal symbol by its well-known name or source declaration.
    pub fn internUniqueSymbol(self: *Interner, identity: types.UniqueSymbolIdentity) !TypeId {
        return self.internKey(.{ .symbol_lit = identity }, .{
            .is_symbol = true,
            .is_literal = true,
            .is_unique_symbol = true,
        });
    }

    /// Intern an enum-member literal type (`Choice.Yes`). The result is
    /// a fresh unit type carrying both the literal value (number or
    /// string) and the owning enum/member identity, so it is distinct
    /// from the bare literal sharing its value and from another enum's
    /// member with the same value. Mirrors tsc's `getEnumLiteralType`,
    /// which keys a fresh `EnumLiteral | (String|Number)Literal` type
    /// on `(enumSymbol, value)`. Two accesses of the same member return
    /// the same `TypeId`.
    pub fn internEnumNumberLiteral(self: *Interner, value: f64, enum_name: StringId, member_name: StringId) !TypeId {
        const canonical: f64 = if (value == 0) 0 else if (std.math.isNan(value)) std.math.nan(f64) else value;
        const bits: u64 = @bitCast(canonical);
        const key: TypeKey = .{
            .enum_lit = .{
                .enum_name = enum_name,
                // A computed member has no known value, so all of an enum's share one type.
                .member_name = if (std.math.isNan(value)) enum_name else member_name,
                .value = .{ .number_lit = bits },
            },
        };
        return try self.internKey(key, .{ .is_number = true, .is_literal = true, .is_enum_literal = true });
    }

    pub fn internEnumStringLiteral(self: *Interner, value: StringId, enum_name: StringId, member_name: StringId) !TypeId {
        const key: TypeKey = .{ .enum_lit = .{
            .enum_name = enum_name,
            .member_name = member_name,
            .value = .{ .string_lit = value },
        } };
        return try self.internKey(key, .{ .is_string = true, .is_literal = true, .is_enum_literal = true });
    }

    /// Enum/member identity for an enum-literal type, or null when `id`
    /// is not an enum-literal. Gated by the `is_enum_literal` flag so
    /// the side-table lookup only fires for genuine enum literals.
    pub fn enumLiteralInfo(self: *const Interner, id: TypeId) ?types.EnumLiteralInfo {
        if (id >= self.pool.typeCount()) return null;
        if (!self.pool.flagsOf(id).is_enum_literal) return null;
        if (!self.exclusive) @constCast(&self.pool_mu).lock();
        defer if (!self.exclusive) @constCast(&self.pool_mu).unlock();
        return self.enum_literal_info.get(id);
    }

    pub fn isEnumLiteral(self: *const Interner, id: TypeId) bool {
        if (id >= self.pool.typeCount()) return false;
        return self.pool.flagsOf(id).is_enum_literal;
    }

    /// Flatten, sort and deduplicate a copy of `members`. Caller storage
    /// remains unchanged. Single-member unions collapse to that member.
    pub fn internUnion(self: *Interner, members: []const TypeId) !TypeId {
        if (members.len == 0) return Primitive.never;
        if (members.len == 1) return members[0];
        if (members.len == 2) {
            const a = members[0];
            const b = members[1];
            if (a == b) return a;
            // `never` has no values to add to a union.
            if (a == Primitive.never) return b;
            if (b == Primitive.never) return a;
            const fa = self.pool.flagsOf(a);
            const fb = self.pool.flagsOf(b);
            if (!fa.is_union and !fb.is_union) {
                if (a == Primitive.boolean_t and (b == Primitive.true_lit or b == Primitive.false_lit)) return Primitive.boolean_t;
                if (b == Primitive.boolean_t and (a == Primitive.true_lit or a == Primitive.false_lit)) return Primitive.boolean_t;
                const pair = if (a < b) [2]TypeId{ a, b } else [2]TypeId{ b, a };
                const fa_bits: u32 = @bitCast(fa);
                const fb_bits: u32 = @bitCast(fb);
                var flags: types.TypeFlags = @bitCast(fa_bits | fb_bits);
                flags.is_union = true;
                return try self.internKeyWithSlice(.union_t, &pair, flags, null);
            }
        }

        // Nested unions are already flat. Count the complete normalization
        // workspace before copying so short probes need no heap allocation.
        var flattened_len: usize = 0;
        for (members) |m| {
            const count = if (self.pool.flagsOf(m).is_union) self.unionMembers(m).len else 1;
            flattened_len = std.math.add(usize, flattened_len, count) catch return error.OutOfMemory;
        }
        if (flattened_len == 0) return Primitive.never;
        var local: [32]TypeId = undefined;
        const allocated = if (flattened_len > local.len) try self.gpa.alloc(TypeId, flattened_len) else null;
        defer if (allocated) |owned| self.gpa.free(owned);
        const scratch = allocated orelse local[0..flattened_len];
        var offset: usize = 0;
        for (members) |m| {
            if (self.pool.flagsOf(m).is_union) {
                const nested = self.unionMembers(m);
                @memcpy(scratch[offset..][0..nested.len], nested);
                offset += nested.len;
            } else if (m != Primitive.never) {
                scratch[offset] = m;
                offset += 1;
            }
        }
        if (offset == 0) return Primitive.never;
        const present = scratch[0..offset];
        var has_boolean = false;
        for (present) |member| {
            if (member == Primitive.boolean_t) {
                has_boolean = true;
                break;
            }
        }
        var active = present;
        if (has_boolean) {
            // A broad boolean absorbs either literal. Keep a union of only
            // `true` and `false` here: its literal constituents are needed
            // by contextual checks such as JSX discriminant props (#1025).
            // Canonicalize in-place without extra allocation.
            var retained: usize = 0;
            for (present) |member| {
                if (member == Primitive.boolean_t or member == Primitive.true_lit or member == Primitive.false_lit) continue;
                scratch[retained] = member;
                retained += 1;
            }
            scratch[retained] = Primitive.boolean_t;
            active = scratch[0 .. retained + 1];
        }
        if (active.len == 1) return active[0];
        std.mem.sort(TypeId, active, {}, std.sort.asc(TypeId));
        var write: usize = 1;
        var i: usize = 1;
        while (i < active.len) : (i += 1) {
            if (active[i] != active[i - 1]) {
                active[write] = active[i];
                write += 1;
            }
        }
        const canonical = active[0..write];
        if (canonical.len == 1) return canonical[0];

        // Compute the union's flags: OR of constituent flags but
        // mark `is_union`.
        var flags: types.TypeFlags = .{ .is_union = true };
        for (canonical) |m| {
            const mf = self.pool.flagsOf(m);
            const a: u32 = @bitCast(flags);
            const b: u32 = @bitCast(mf);
            flags = @bitCast(a | b);
        }
        flags.is_union = true;
        return try self.internKeyWithSlice(.union_t, canonical, flags, null);
    }

    /// Give an explicitly declared union its alias-symbol identity while
    /// preserving the same constituent types for relation checks.
    pub fn internAliasedUnion(self: *Interner, union_t: TypeId, alias: types.UnionAliasIdentity) !TypeId {
        std.debug.assert(alias.declaration != hir.none_node_id or alias.origin != 0);
        if (union_t >= self.pool.typeCount() or !self.pool.flagsOf(union_t).is_union) return union_t;
        return self.internKeyWithSlice(.union_t, self.unionMembers(union_t), self.pool.flagsOf(union_t), alias);
    }

    /// A copied identity is safe after the lock is released. Hash-map storage
    /// can move when another checker interns a different named union.
    pub fn unionAliasInfo(self: *Interner, id: TypeId) ?types.UnionAliasIdentity {
        self.lockPool();
        defer self.unlockPool();
        return self.union_alias_info.get(id);
    }

    /// Whether an enclosing intersection absorbs this one's members. One that
    /// contains a union distributes over it instead, and keeps its grouping.
    fn isFlattenableIntersection(self: *const Interner, id: TypeId) bool {
        const flags = self.pool.flagsOf(id);
        if (!flags.is_intersection or flags.is_union) return false;
        for (self.intersectionMembers(id)) |member| {
            const mf = self.pool.flagsOf(member);
            if (mf.is_union or mf.is_intersection) return false;
        }
        return true;
    }

    /// Intern an intersection. Nested intersections without a union are
    /// flattened and single-member intersections collapse.
    pub fn internIntersection(self: *Interner, members: []const TypeId) !TypeId {
        if (members.len == 0) return Primitive.unknown;
        if (members.len == 1) return members[0];
        var flattened_len: usize = 0;
        for (members) |m| {
            const count = if (self.isFlattenableIntersection(m)) self.intersectionMembers(m).len else 1;
            flattened_len = std.math.add(usize, flattened_len, count) catch return error.OutOfMemory;
        }
        if (flattened_len == 0) return Primitive.unknown;
        var local: [32]TypeId = undefined;
        const allocated = if (flattened_len > local.len) try self.gpa.alloc(TypeId, flattened_len) else null;
        defer if (allocated) |owned| self.gpa.free(owned);
        const scratch = allocated orelse local[0..flattened_len];
        var offset: usize = 0;
        for (members) |m| {
            if (self.isFlattenableIntersection(m)) {
                const nested = self.intersectionMembers(m);
                @memcpy(scratch[offset..][0..nested.len], nested);
                offset += nested.len;
            } else {
                scratch[offset] = m;
                offset += 1;
            }
        }
        if (scratch.len == 1) return scratch[0];
        std.mem.sort(TypeId, scratch, {}, std.sort.asc(TypeId));
        var write: usize = 1;
        var i: usize = 1;
        while (i < scratch.len) : (i += 1) {
            if (scratch[i] != scratch[i - 1]) {
                scratch[write] = scratch[i];
                write += 1;
            }
        }
        const canonical = scratch[0..write];
        if (canonical.len == 1) return canonical[0];

        return try self.internKeyWithSlice(.intersection, canonical, .{ .is_intersection = true }, null);
    }

    pub fn internKeyof(self: *Interner, operand: TypeId) !TypeId {
        const key: TypeKey = .{ .keyof = operand };
        return try self.internKey(key, .{ .is_keyof = true });
    }

    pub fn internTupleType(self: *Interner, elements: []const types.TupleElement) !TypeId {
        return self.internOwnedGraphKey(.{ .tuple = elements }, .{ .is_tuple = true });
    }

    pub fn internInstantiation(self: *Interner, origin: TypeId, args: []const TypeId) !TypeId {
        return self.internOwnedGraphKey(.{ .instantiation = .{ .origin = origin, .args = args } }, .{ .is_instantiation = true });
    }

    /// Reserve a declaration identity before constructing its symbolic body.
    /// Recursive references may point at it during construction, but callers
    /// must complete the definition before exposing the graph to consumers.
    /// Unlike structural keys, separate declarations must never deduplicate.
    pub fn reserveGenericDefinition(self: *Interner) !TypeId {
        self.lockPool();
        defer self.unlockPool();
        try self.pool.generic_definition_payloads.ensureUnusedCapacity(self.gpa, 1);
        try self.pool.headers.ensureUnusedCapacity(self.gpa, 1);
        const payload: u32 = @intCast(self.pool.generic_definition_payloads.items.len);
        const id = self.pool.typeCount();
        self.pool.generic_definition_payloads.appendAssumeCapacity(.{ .parameters_start = 0, .parameters_len = 0, .body = Primitive.none });
        self.pool.headers.appendAssumeCapacity(.{ .flags = .{ .is_generic_definition = true }, .symbol = 0, .payload = payload });
        return id;
    }

    /// Retire an unpublished reservation after its construction fails. IDs
    /// already allocated during recursive lowering cannot be removed from the
    /// pool: other payloads may refer to them. Leave a complete, inert unknown
    /// body instead, while the caller removes failed declaration caches.
    /// This cleanup allocates nothing and can also run after allocation errors.
    pub fn abandonGenericDefinition(self: *Interner, definition: TypeId) void {
        self.lockPool();
        defer self.unlockPool();
        const current = self.genericDefinition(definition) orelse unreachable;
        if (current.body != Primitive.none) return;
        self.pool.generic_definition_payloads.items[self.pool.payloadOf(definition)].body = Primitive.unknown;
    }

    /// With exclusive ownership of the unpublished definition, complete once,
    /// publishing parameters and body together after allocation
    /// succeeds. Parameters are identities, not names, and the pool owns them.
    pub fn completeGenericDefinition(self: *Interner, definition: TypeId, parameters: []const TypeId, body: TypeId) error{ OutOfMemory, InvalidTypeGraph }!void {
        // The caller may borrow a slice from this pool. Snapshot it before a
        // reserve can relocate type_arg_pool; a failed allocation publishes no
        // parameter slice and leaves the definition safely retryable.
        const owned = try self.gpa.dupe(TypeId, parameters);
        defer self.gpa.free(owned);
        self.lockPool();
        defer self.unlockPool();
        const current = self.genericDefinition(definition) orelse return error.InvalidTypeGraph;
        if (current.body != Primitive.none or body == Primitive.none or body >= self.pool.typeCount()) return error.InvalidTypeGraph;
        for (owned, 0..) |parameter, i| {
            if (parameter >= self.pool.typeCount()) return error.InvalidTypeGraph;
            const flags = self.pool.flagsOf(parameter);
            if (!flags.is_type_parameter or flags.is_union or flags.is_intersection) return error.InvalidTypeGraph;
            if (std.mem.indexOfScalar(TypeId, owned[0..i], parameter) != null) return error.InvalidTypeGraph;
        }
        try self.reserveLent(.type_arg_pool, owned.len);
        const start: u32 = @intCast(self.pool.type_arg_pool.items.len);
        self.pool.type_arg_pool.appendSliceAssumeCapacity(owned);
        self.pool.generic_definition_payloads.items[self.pool.payloadOf(definition)] = .{
            .parameters_start = if (owned.len == 0) 0 else start,
            .parameters_len = @intCast(owned.len),
            .body = body,
            .name = current.name,
        };
    }

    pub fn setGenericDefinitionName(self: *Interner, definition: TypeId, name: types.StringId) void {
        self.lockPool();
        defer self.unlockPool();
        std.debug.assert(self.genericDefinition(definition) != null);
        self.pool.generic_definition_payloads.items[self.pool.payloadOf(definition)].name = name;
    }

    pub fn genericDefinition(self: *const Interner, id: TypeId) ?types.GenericDefinitionPayload {
        if (id >= self.pool.typeCount()) return null;
        const flags = self.pool.flagsOf(id);
        if (!flags.is_generic_definition or flags.is_union or flags.is_intersection) return null;
        const index = self.pool.payloadOf(id);
        if (index == 0 or index >= self.pool.generic_definition_payloads.items.len) return null;
        return self.pool.generic_definition_payloads.items[index];
    }

    // These variable-length keys must own their slices just like unions,
    // signatures, and template literals; callers may release their buffers.
    fn internOwnedGraphKey(self: *Interner, key: TypeKey, flags: types.TypeFlags) !TypeId {
        const h = key.hash();
        const probe: PrehashedTypeKey = .{ .key = key, .hash = h };
        if (self.exclusive) {
            const shard = &self.shards[0];
            if (shard.table.getAdapted(probe, PrehashedTypeKeyContext{})) |id| return id;
            const allocator = shard.key_arena.allocator();
            const owned: TypeKey = switch (key) {
                .tuple => |elements| .{ .tuple = try allocator.dupe(types.TupleElement, elements) },
                .instantiation => |value| .{ .instantiation = .{ .origin = value.origin, .args = try allocator.dupe(TypeId, value.args) } },
                else => unreachable,
            };
            return self.publishKeyLocked(shard, owned, flags, h);
        }
        const shard = &self.shards[shardIndexFor(h)];
        shard.mu.lockShared();
        if (shard.table.getAdapted(probe, PrehashedTypeKeyContext{})) |id| {
            shard.mu.unlockShared();
            return id;
        }
        shard.mu.unlockShared();
        shard.mu.lock();
        defer shard.mu.unlock();
        if (shard.table.getAdapted(probe, PrehashedTypeKeyContext{})) |id| return id;
        const allocator = shard.key_arena.allocator();
        const owned: TypeKey = switch (key) {
            .tuple => |elements| .{ .tuple = try allocator.dupe(types.TupleElement, elements) },
            .instantiation => |value| .{ .instantiation = .{ .origin = value.origin, .args = try allocator.dupe(TypeId, value.args) } },
            else => unreachable,
        };
        return self.publishKeyLocked(shard, owned, flags, h);
    }

    pub fn internTemplateLiteral(self: *Interner, texts: []const StringId, type_parts: []const TypeId) !TypeId {
        // Probe with the caller's slices first; on a hit no allocation
        // is needed. On a miss we dupe into the chosen shard arena
        // before publishing so the table key has stable storage.
        const probe: TypeKey = .{ .template_literal = .{ .texts = texts, .types = type_parts } };
        const h = probe.hash();
        const prehashed: PrehashedTypeKey = .{ .key = probe, .hash = h };
        if (self.exclusive) {
            const shard = &self.shards[0];
            if (shard.table.getAdapted(prehashed, PrehashedTypeKeyContext{})) |found| return found;
            const ka = shard.key_arena.allocator();
            const owned_texts = try ka.dupe(StringId, texts);
            const owned_types = try ka.dupe(TypeId, type_parts);
            const owned_key: TypeKey = .{ .template_literal = .{ .texts = owned_texts, .types = owned_types } };
            return try self.publishKeyLocked(shard, owned_key, .{ .is_string = true, .is_template_literal = true }, h);
        }
        const shard_idx = shardIndexFor(h);
        const shard = &self.shards[shard_idx];

        shard.mu.lockShared();
        if (shard.table.getAdapted(prehashed, PrehashedTypeKeyContext{})) |found| {
            shard.mu.unlockShared();
            return found;
        }
        shard.mu.unlockShared();

        shard.mu.lock();
        defer shard.mu.unlock();
        if (shard.table.getAdapted(prehashed, PrehashedTypeKeyContext{})) |found| return found;

        const ka = shard.key_arena.allocator();
        const owned_texts = try ka.dupe(StringId, texts);
        const owned_types = try ka.dupe(TypeId, type_parts);
        const owned_key: TypeKey = .{ .template_literal = .{ .texts = owned_texts, .types = owned_types } };
        return try self.publishKeyLocked(shard, owned_key, .{ .is_string = true, .is_template_literal = true }, h);
    }

    pub fn internStringMapping(self: *Interner, kind: types.StringMappingKind, inner: TypeId) !TypeId {
        const payload: types.StringMappingPayload = .{ .kind = kind, .inner = inner };
        const key: TypeKey = .{ .string_mapping = payload };
        return try self.internKey(key, .{ .is_string = true, .is_string_mapping = true });
    }

    pub fn internIndexedAccess(self: *Interner, object: TypeId, index: TypeId) !TypeId {
        const key: TypeKey = .{ .indexed_access = .{ .object = object, .index = index } };
        return try self.internKey(key, .{ .is_indexed_access = true });
    }

    pub fn internConditional(
        self: *Interner,
        check: TypeId,
        extends_t: TypeId,
        true_branch: TypeId,
        false_branch: TypeId,
    ) !TypeId {
        return try self.internConditionalWithDistribution(check, extends_t, true_branch, false_branch, true);
    }

    pub fn internConditionalWithDistribution(
        self: *Interner,
        check: TypeId,
        extends_t: TypeId,
        true_branch: TypeId,
        false_branch: TypeId,
        is_distributive: bool,
    ) !TypeId {
        const payload: types.ConditionalPayload = .{
            .check_type = check,
            .extends_type = extends_t,
            .true_branch = true_branch,
            .false_branch = false_branch,
            .is_distributive = is_distributive,
        };
        const key: TypeKey = .{ .conditional = payload };
        return try self.internKey(key, .{ .is_conditional = true });
    }

    pub fn internMapped(
        self: *Interner,
        constraint: TypeId,
        template: TypeId,
        readonly: types.ModifierState,
        optional: types.ModifierState,
    ) !TypeId {
        return self.internMappedWithParameter(
            constraint,
            template,
            types.Primitive.none,
            readonly,
            optional,
        );
    }

    pub fn internMappedWithParameter(
        self: *Interner,
        constraint: TypeId,
        template: TypeId,
        key_parameter: TypeId,
        readonly: types.ModifierState,
        optional: types.ModifierState,
    ) !TypeId {
        return self.internMappedPayload(.{
            .constraint = constraint,
            .template = template,
            .key_parameter = key_parameter,
            .readonly = readonly,
            .optional = optional,
        });
    }

    pub fn internMappedPayload(self: *Interner, payload: types.MappedPayload) !TypeId {
        const key: TypeKey = .{ .mapped = payload };
        return try self.internKey(key, .{ .is_mapped = true });
    }

    pub fn internTypeParameter(self: *Interner, name: StringId, constraint: TypeId, default: TypeId) !TypeId {
        return self.internTypeParameterWithVariance(name, constraint, default, .bivariant);
    }

    /// Like `internTypeParameter` but lets the caller pass an explicit
    /// declaration-site variance (`in` / `out`). Variance participates
    /// in the interner key, so `T` and `in T` produce distinct ids.
    pub fn internTypeParameterWithVariance(
        self: *Interner,
        name: StringId,
        constraint: TypeId,
        default: TypeId,
        variance: types.Variance,
    ) !TypeId {
        return self.internTypeParameterWithFlags(name, constraint, default, variance, false);
    }

    /// Full type-parameter interning entry point. `is_const` is part
    /// of the structural key because it changes call-site inference.
    pub fn internTypeParameterWithFlags(
        self: *Interner,
        name: StringId,
        constraint: TypeId,
        default: TypeId,
        variance: types.Variance,
        is_const: bool,
    ) !TypeId {
        const payload: types.TypeParameterPayload = .{
            .name = name,
            .constraint = constraint,
            .default = default,
            .variance = variance,
            .is_const = is_const,
        };
        const key: TypeKey = .{ .type_parameter = payload };
        return try self.internKey(key, .{ .is_type_parameter = true });
    }

    /// Create a declaration-scoped type parameter without structural
    /// deduplication. Type parameters are alpha-equivalent in some
    /// relation checks, but distinct declarations that share a name
    /// must not collapse: `interface I<T> { m<T>(x: T): T }` has two
    /// different `T` slots.
    pub fn internFreshTypeParameterWithVariance(
        self: *Interner,
        name: StringId,
        constraint: TypeId,
        default: TypeId,
        variance: types.Variance,
    ) !TypeId {
        return self.internFreshTypeParameterWithFlags(name, constraint, default, variance, false);
    }

    pub fn internFreshTypeParameterWithFlags(
        self: *Interner,
        name: StringId,
        constraint: TypeId,
        default: TypeId,
        variance: types.Variance,
        is_const: bool,
    ) !TypeId {
        self.lockPool();
        defer self.unlockPool();

        try self.pool.type_parameter_payloads.ensureUnusedCapacity(self.gpa, 1);
        try self.pool.headers.ensureUnusedCapacity(self.gpa, 1);
        const payload_idx: u32 = @intCast(self.pool.type_parameter_payloads.items.len);
        self.pool.type_parameter_payloads.appendAssumeCapacity(.{
            .name = name,
            .constraint = constraint,
            .default = default,
            .variance = variance,
            .is_const = is_const,
        });
        const id: TypeId = @intCast(self.pool.headers.items.len);
        self.pool.headers.appendAssumeCapacity(.{
            .flags = .{ .is_type_parameter = true },
            .symbol = 0,
            .payload = payload_idx,
        });
        return id;
    }

    /// Look up the declaration-site variance of a type-parameter type.
    /// Returns `.bivariant` for non-type-parameter ids (caller filters).
    pub fn typeParameterVariance(self: *const Interner, id: TypeId) types.Variance {
        if (!self.isDirectTypeParameter(id)) return .bivariant;
        const payload_idx = self.pool.payloadOf(id);
        if (payload_idx >= self.pool.type_parameter_payloads.items.len) return .bivariant;
        const payload = self.pool.type_parameter_payloads.items[payload_idx];
        return payload.variance;
    }

    /// Look up whether a type parameter was declared with `const`.
    pub fn typeParameterIsConst(self: *const Interner, id: TypeId) bool {
        if (!self.isDirectTypeParameter(id)) return false;
        const payload_idx = self.pool.payloadOf(id);
        if (payload_idx >= self.pool.type_parameter_payloads.items.len) return false;
        const payload = self.pool.type_parameter_payloads.items[payload_idx];
        return payload.is_const;
    }

    /// Distinguish a type-parameter payload from a compound that carries its flags.
    pub fn isDirectTypeParameter(self: *const Interner, id: TypeId) bool {
        if (id >= self.pool.typeCount()) return false;
        const flags = self.pool.flagsOf(id);
        // Unions OR their constituent flags. Their payload indexes the union
        // pool, not the type-parameter pool, even when a member is generic.
        return flags.is_type_parameter and !flags.is_union and !flags.is_intersection;
    }

    /// Look up the name (StringId) of a type-parameter type.
    pub fn typeParameterName(self: *const Interner, id: TypeId) ?StringId {
        if (!self.isDirectTypeParameter(id)) return null;
        const payload_idx = self.pool.payloadOf(id);
        if (payload_idx >= self.pool.type_parameter_payloads.items.len) return null;
        const payload = self.pool.type_parameter_payloads.items[payload_idx];
        return payload.name;
    }

    /// Look up the constraint TypeId of a type parameter, if one was
    /// declared. Returns null for non-type-parameter ids and for
    /// parameters with no constraint or a trivial unknown/none
    /// placeholder. Mirrors `Checker.typeParameterConstraint` so the
    /// relation engine can consult the constraint without reaching
    /// into the checker.
    pub fn typeParameterConstraint(self: *const Interner, id: TypeId) ?TypeId {
        if (!self.isDirectTypeParameter(id)) return null;
        const payload_idx = self.pool.payloadOf(id);
        if (payload_idx >= self.pool.type_parameter_payloads.items.len) return null;
        const tp = self.pool.type_parameter_payloads.items[payload_idx];
        if (tp.constraint == types.Primitive.none or tp.constraint == types.Primitive.unknown) return null;
        return tp.constraint;
    }

    /// Create a distinct function signature: `(p1: T1, p2: T2) => R`.
    /// Parameter storage is copied. Signatures carry separately attached
    /// semantic metadata and must not be deduplicated by erased shape.
    pub fn internSignature(self: *Interner, param_types: []const TypeId, return_type: TypeId, is_construct: bool) !TypeId {
        return try self.internSignatureWithAbstract(param_types, return_type, is_construct, false);
    }

    pub fn internSignatureWithAbstract(
        self: *Interner,
        param_types: []const TypeId,
        return_type: TypeId,
        is_construct: bool,
        is_abstract_construct: bool,
    ) !TypeId {
        return try self.internSignatureWithThisType(
            param_types,
            return_type,
            is_construct,
            is_abstract_construct,
            types.Primitive.none,
        );
    }

    pub fn internSignatureWithThisType(
        self: *Interner,
        param_types: []const TypeId,
        return_type: TypeId,
        is_construct: bool,
        is_abstract_construct: bool,
        this_type: TypeId,
    ) !TypeId {
        // Signatures, like declaration-scoped objects, have identity beyond
        // their erased parameter/return shape. Predicates, rest/optional
        // parameters, generics and source provenance are attached by the
        // checker after creation. Sharing a TypeId here lets one callable's
        // metadata change another's behavior. Structural compatibility is
        // the relation engine's job, not proof that these owners are equal.
        self.lockPool();
        defer self.unlockPool();
        // Rebuilding a signature often borrows signatureParams from this
        // very column. Preserve its offset before reserve can relocate it.
        const borrowed_offset: ?usize = blk: {
            const existing = self.pool.type_arg_pool.items;
            if (param_types.len == 0 or param_types.len > existing.len) break :blk null;
            const first = @intFromPtr(existing.ptr);
            const input = @intFromPtr(param_types.ptr);
            if (input < first) break :blk null;
            const bytes = input - first;
            if (bytes % @sizeOf(TypeId) != 0) break :blk null;
            const offset = bytes / @sizeOf(TypeId);
            break :blk if (offset <= existing.len - param_types.len) offset else null;
        };
        // Reserve every column before publishing any lengths. Failed
        // allocation may retain capacity but cannot expose a partial type.
        try self.reserveLent(.type_arg_pool, param_types.len);
        try self.pool.signature_payloads.ensureUnusedCapacity(self.gpa, 1);
        try self.pool.headers.ensureUnusedCapacity(self.gpa, 1);
        const start: u32 = @intCast(self.pool.type_arg_pool.items.len);
        const payload: u32 = @intCast(self.pool.signature_payloads.items.len);
        const id: TypeId = @intCast(self.pool.headers.items.len);
        const parameters = if (borrowed_offset) |offset|
            self.pool.type_arg_pool.items[offset..][0..param_types.len]
        else
            param_types;
        self.pool.type_arg_pool.appendSliceAssumeCapacity(parameters);
        self.pool.signature_payloads.appendAssumeCapacity(.{
            .type_params_start = 0,
            .type_params_len = 0,
            .params_start = start,
            .params_len = @intCast(param_types.len),
            .return_type = return_type,
            .is_construct = is_construct,
            .is_abstract_construct = is_abstract_construct and is_construct,
            .has_this_type = this_type != types.Primitive.none,
            .this_type = this_type,
        });
        self.pool.headers.appendAssumeCapacity(.{ .flags = .{ .is_signature = true }, .symbol = 0, .payload = payload });
        return id;
    }

    /// Look up the return type of a signature TypeId. Returns null
    /// if the id isn't a signature.
    pub fn signatureReturn(self: *const Interner, id: TypeId) ?TypeId {
        if (!self.isSignature(id)) return null;
        const payload = self.pool.signature_payloads.items[self.pool.payloadOf(id)];
        return payload.return_type;
    }

    /// Look up the parameter type ids of a signature.
    pub fn signatureParams(self: *const Interner, id: TypeId) []const TypeId {
        if (!self.isSignature(id)) return &.{};
        const payload = self.pool.signature_payloads.items[self.pool.payloadOf(id)];
        return self.pool.type_arg_pool.items[payload.params_start .. payload.params_start + payload.params_len];
    }

    /// True only for a standalone signature payload. Union/intersection
    /// types fold member flags for fast broad-category checks, so their
    /// headers may carry `is_signature` even though their payload column is
    /// not `signature_payloads`.
    pub fn isSignature(self: *const Interner, id: TypeId) bool {
        if (id >= self.pool.headers.items.len) return false;
        const flags = self.pool.flagsOf(id);
        if (!flags.is_signature) return false;
        if (flags.is_union or flags.is_intersection) return false;
        return self.pool.payloadOf(id) < self.pool.signature_payloads.items.len;
    }

    /// Intern an object type with the given members. Members must
    /// be sorted by `name` for canonicalization (we sort in place
    /// on a duped copy). The resulting TypeId can be queried via
    /// `objectMember(id, name)` to get a property's type.
    pub fn internObjectType(self: *Interner, members: []const types.ObjectMember) !TypeId {
        return self.internObjectTypeWithIndex(members, types.Primitive.none, types.Primitive.none);
    }

    /// Give one alias instantiation its own object identity while retaining
    /// the complete structural payload of a previously materialized object.
    /// Distinct generic arguments may reduce to the same object TypeId, but
    /// the caller still needs separate ownership of alias arguments.
    pub fn cloneObjectType(self: *Interner, source: TypeId) error{OutOfMemory}!TypeId {
        self.lockPool();
        defer self.unlockPool();
        std.debug.assert(source < self.pool.headers.items.len);
        const header = self.pool.headers.items[source];
        std.debug.assert(header.flags.is_object_type and !header.flags.is_union and !header.flags.is_intersection);
        std.debug.assert(header.payload < self.pool.object_type_payloads.items.len);
        var payload = self.pool.object_type_payloads.items[header.payload];
        const source_members = self.pool.object_member_pool.items[payload.members_start..][0..payload.members_len];
        const members = try self.gpa.dupe(types.ObjectMember, source_members);
        defer self.gpa.free(members);
        try self.pool.object_type_payloads.ensureUnusedCapacity(self.gpa, 1);
        try self.pool.headers.ensureUnusedCapacity(self.gpa, 1);
        payload.members_start = @intCast(self.pool.object_member_pool.items.len);
        try self.reserveLent(.object_member_pool, members.len);
        self.pool.object_member_pool.appendSliceAssumeCapacity(members);
        const payload_idx: u32 = @intCast(self.pool.object_type_payloads.items.len);
        self.pool.object_type_payloads.appendAssumeCapacity(payload);
        const clone: TypeId = @intCast(self.pool.headers.items.len);
        var cloned_header = header;
        cloned_header.payload = payload_idx;
        self.pool.headers.appendAssumeCapacity(cloned_header);
        return clone;
    }

    fn objectMembersBorrowedFromPool(self: *const Interner, members: []const types.ObjectMember) bool {
        if (members.len == 0 or self.pool.object_member_pool.items.len == 0) return false;
        const pool_start = @intFromPtr(self.pool.object_member_pool.items.ptr);
        const pool_end = pool_start + self.pool.object_member_pool.items.len * @sizeOf(types.ObjectMember);
        const member_address = @intFromPtr(members.ptr);
        return member_address >= pool_start and member_address < pool_end;
    }

    /// Complete a fresh, unpublished empty object. Reserving object identities
    /// before filling their members permits cyclic module namespace graphs.
    /// The caller must own the object exclusively until the graph is complete.
    pub fn completeFreshObjectType(self: *Interner, id: TypeId, members: []const types.ObjectMember) !void {
        return self.completeFreshObjectTypeWithIndex(
            id,
            members,
            types.Primitive.none,
            types.Primitive.none,
            types.Primitive.none,
        );
    }

    /// Complete a reserved object while retaining open index signatures.
    /// This lets partially known cyclic namespace graphs preserve exact known
    /// exports without claiming that enumeration was exhaustive.
    pub fn completeFreshObjectTypeWithIndex(
        self: *Interner,
        id: TypeId,
        members: []const types.ObjectMember,
        string_index_type: TypeId,
        number_index_type: TypeId,
        symbol_index_type: TypeId,
    ) !void {
        std.debug.assert(self.pool.object_type_payloads.items[self.pool.payloadOf(id)].members_len == 0);
        return self.replaceObjectShape(id, members, string_index_type, number_index_type, symbol_index_type);
    }

    /// Give an object type its final members while every reference to it
    /// stays valid. Only for a declaration published before its bases were
    /// complete; relations already computed from the old shape are stale.
    pub fn replaceObjectShape(
        self: *Interner,
        id: TypeId,
        members: []const types.ObjectMember,
        string_index_type: TypeId,
        number_index_type: TypeId,
        symbol_index_type: TypeId,
    ) !void {
        self.lockPool();
        defer self.unlockPool();
        std.debug.assert(self.pool.flagsOf(id).is_object_type);
        const index = self.pool.payloadOf(id);
        const borrowed = self.objectMembersBorrowedFromPool(members);
        const stable_members = if (borrowed) try self.gpa.dupe(types.ObjectMember, members) else members;
        defer if (borrowed) self.gpa.free(stable_members);
        const start: u32 = @intCast(self.pool.object_member_pool.items.len);
        try self.reserveLent(.object_member_pool, stable_members.len);
        self.pool.object_member_pool.appendSliceAssumeCapacity(stable_members);
        self.pool.object_type_payloads.items[index].members_start = start;
        self.pool.object_type_payloads.items[index].members_len = @intCast(stable_members.len);
        self.pool.object_type_payloads.items[index].string_index_type = string_index_type;
        self.pool.object_type_payloads.items[index].number_index_type = number_index_type;
        self.pool.object_type_payloads.items[index].symbol_index_type = symbol_index_type;
    }

    /// Like `internObjectType` but also wires `string`-key and
    /// `number`-key index signatures (use `Primitive.none` to skip
    /// either). Index types accessed via `member_access` /
    /// `element_access` when the named-property lookup misses.
    pub fn internObjectTypeWithIndex(
        self: *Interner,
        members: []const types.ObjectMember,
        string_index_type: TypeId,
        number_index_type: TypeId,
    ) !TypeId {
        return self.internObjectTypeWithIndexAndSymbol(members, string_index_type, number_index_type, types.Primitive.none);
    }

    pub fn internObjectTypeWithIndexAndSymbol(
        self: *Interner,
        members: []const types.ObjectMember,
        string_index_type: TypeId,
        number_index_type: TypeId,
        symbol_index_type: TypeId,
    ) !TypeId {
        return self.internObjectTypeWithIndexAndSymbolOrigin(members, string_index_type, number_index_type, symbol_index_type, false);
    }

    fn internObjectTypeWithIndexAndSymbolOrigin(
        self: *Interner,
        members: []const types.ObjectMember,
        string_index_type: TypeId,
        number_index_type: TypeId,
        symbol_index_type: TypeId,
        is_array_origin: bool,
    ) !TypeId {
        // Object types bypass dedup (every declaration site gets a
        // distinct id), so we just need to serialize the Pool append.
        // Preserve insertion order so diagnostic prose renders members
        // in the user's declaration order (`{ a: string; b: number; }`)
        // rather than sorted-by-StringId order — matches tsc's
        // `.errors.txt` baselines for TS2322/TS2353 messages on
        // anonymous object types. Identity comparison in `relation.zig`
        // tolerates unsorted members via name-based lookup.

        self.lockPool();
        defer self.unlockPool();

        // A caller can intern a copy of an existing object's members. Snapshot
        // such a borrowed slice before reserve relocates the owning pool.
        const borrowed = self.objectMembersBorrowedFromPool(members);
        const stable_members = if (borrowed) try self.gpa.dupe(types.ObjectMember, members) else members;
        defer if (borrowed) self.gpa.free(stable_members);
        try self.reserveLent(.object_member_pool, stable_members.len);
        try self.pool.object_type_payloads.ensureUnusedCapacity(self.gpa, 1);
        try self.pool.headers.ensureUnusedCapacity(self.gpa, 1);
        const member_start: u32 = @intCast(self.pool.object_member_pool.items.len);
        self.pool.object_member_pool.appendSliceAssumeCapacity(stable_members);
        const payload_idx: u32 = @intCast(self.pool.object_type_payloads.items.len);
        self.pool.object_type_payloads.appendAssumeCapacity(.{
            .members_start = member_start,
            .members_len = @intCast(stable_members.len),
            .is_array_origin = is_array_origin,
            .call_sig = 0,
            .construct_sig = 0,
            .string_index_type = string_index_type,
            .number_index_type = number_index_type,
            .symbol_index_type = symbol_index_type,
        });
        const id: TypeId = @intCast(self.pool.headers.items.len);
        self.pool.headers.appendAssumeCapacity(.{
            .flags = .{ .is_object_type = true, .is_object = true },
            .symbol = 0,
            .payload = payload_idx,
        });
        return id;
    }

    /// Build the standard `Array<T>` shape: an object type with a
    /// `length: number` member and a `[i: number]: T` indexer. The
    /// `string_interner` argument is needed to intern the `length`
    /// property name. Subsequent `arr[0]` / `arr.length` accesses
    /// resolve through the existing object-type machinery.
    pub fn internArrayType(
        self: *Interner,
        sint: anytype,
        element: TypeId,
    ) !TypeId {
        const length_id = try sint.intern("length");
        const members = [_]types.ObjectMember{.{
            .name = length_id,
            .type = types.Primitive.number_t,
            .is_optional = false,
            .is_readonly = false,
            .is_method = false,
        }};
        {
            self.lockPool();
            defer self.unlockPool();
            if (self.array_cache.get(element)) |cached| return cached;
        }
        const created = try self.internObjectTypeWithIndexAndSymbolOrigin(&members, types.Primitive.none, element, types.Primitive.none, true);
        {
            self.lockPool();
            defer self.unlockPool();
            const gop = try self.array_cache.getOrPut(self.gpa, element);
            if (gop.found_existing) return gop.value_ptr.*;
            gop.value_ptr.* = created;
        }
        return created;
    }

    pub fn internReadonlyArrayType(
        self: *Interner,
        sint: anytype,
        element: TypeId,
    ) !TypeId {
        {
            self.lockPool();
            defer self.unlockPool();
            if (self.readonly_array_cache.get(element)) |cached| return cached;
        }
        const length_id = try sint.intern("length");
        const members = [_]types.ObjectMember{.{
            .name = length_id,
            .type = types.Primitive.number_t,
            .is_optional = false,
            .is_readonly = true,
            .is_method = false,
        }};
        const created = try self.internObjectTypeWithIndexAndSymbolOrigin(&members, types.Primitive.none, element, types.Primitive.none, true);
        {
            self.lockPool();
            defer self.unlockPool();
            const gop = try self.readonly_array_cache.getOrPut(self.gpa, element);
            if (gop.found_existing) return gop.value_ptr.*;
            gop.value_ptr.* = created;
        }
        return created;
    }

    pub fn objectIsArrayType(self: *const Interner, id: TypeId) bool {
        if (id >= self.pool.typeCount()) return false;
        const flags = self.pool.flagsOf(id);
        if (!flags.is_object_type or flags.is_union or flags.is_intersection) return false;
        const payload = self.pool.payloadOf(id);
        return payload < self.pool.object_type_payloads.items.len and
            self.pool.object_type_payloads.items[payload].is_array_origin;
    }

    /// Look up the string-key index signature's value type, if
    /// present. Returns `Primitive.none` when this object type has
    /// no string indexer.
    pub fn objectStringIndex(self: *const Interner, id: TypeId) TypeId {
        const flags = self.pool.flagsOf(id);
        // Compound headers carry constituent flags, but their payload is in a
        // different column. Their surface must be resolved by the checker.
        if (!flags.is_object_type or flags.is_union or flags.is_intersection) return types.Primitive.none;
        const payload_idx = self.pool.payloadOf(id);
        if (payload_idx >= self.pool.object_type_payloads.items.len) return types.Primitive.none;
        const payload = self.pool.object_type_payloads.items[payload_idx];
        return payload.string_index_type;
    }

    /// Look up the number-key index signature's value type, if
    /// present.
    pub fn objectNumberIndex(self: *const Interner, id: TypeId) TypeId {
        const flags = self.pool.flagsOf(id);
        // Compound headers carry constituent flags, but their payload is in a
        // different column. Their surface must be resolved by the checker.
        if (!flags.is_object_type or flags.is_union or flags.is_intersection) return types.Primitive.none;
        const payload_idx = self.pool.payloadOf(id);
        if (payload_idx >= self.pool.object_type_payloads.items.len) return types.Primitive.none;
        const payload = self.pool.object_type_payloads.items[payload_idx];
        return payload.number_index_type;
    }

    pub fn objectSymbolIndex(self: *const Interner, id: TypeId) TypeId {
        const flags = self.pool.flagsOf(id);
        // Compound headers carry constituent flags, but their payload is in a
        // different column. Their surface must be resolved by the checker.
        if (!flags.is_object_type or flags.is_union or flags.is_intersection) return types.Primitive.none;
        const payload_idx = self.pool.payloadOf(id);
        if (payload_idx >= self.pool.object_type_payloads.items.len) return types.Primitive.none;
        const payload = self.pool.object_type_payloads.items[payload_idx];
        return payload.symbol_index_type;
    }

    /// Lookup a property by name on an object type. Returns its
    /// type id, or `null` if the type isn't an object or the
    /// property doesn't exist.
    pub fn objectMember(self: *const Interner, id: TypeId, name: StringId) ?TypeId {
        for (self.objectMembers(id)) |m| {
            if (m.name == name) return m.type;
        }
        return null;
    }

    /// Full-info lookup for a property — returns the ObjectMember
    /// record, or `null` if the type isn't an object or the
    /// property doesn't exist.
    pub fn objectMemberInfo(self: *const Interner, id: TypeId, name: StringId) ?types.ObjectMember {
        for (self.objectMembers(id)) |m| {
            if (m.name == name) return m;
        }
        return null;
    }

    /// Slice of all members of an object type. Returns an empty
    /// slice if `id` isn't an object type.
    pub fn objectMembers(self: *const Interner, id: TypeId) []const types.ObjectMember {
        const flags = self.pool.flagsOf(id);
        // Compound headers carry constituent flags, but their payload is in a
        // different column. Their surface must be resolved by the checker.
        if (!flags.is_object_type or flags.is_union or flags.is_intersection) return &.{};
        const payload_idx = self.pool.payloadOf(id);
        if (payload_idx >= self.pool.object_type_payloads.items.len) return &.{};
        const payload = self.pool.object_type_payloads.items[payload_idx];
        const members = self.pool.object_member_pool.items;
        const start: usize = payload.members_start;
        const len: usize = payload.members_len;
        if (start > members.len) return &.{};
        if (len > members.len - start) return &.{};
        return members[start .. start + len];
    }

    /// Sharded intern entry point. Hashes the key once, picks the
    /// owning shard, takes the read lock for an optimistic dedup
    /// probe, and falls through to the write lock + Pool append on a
    /// miss. For keys whose payload contains caller-owned slices
    /// (union, intersection, template_literal), prefer the
    /// dedicated `internUnion` / `internIntersection` /
    /// `internTemplateLiteral` entry points which
    /// dupe the slice into the shard arena before publishing.
    fn internKey(self: *Interner, key: TypeKey, flags: types.TypeFlags) !TypeId {
        const h = key.hash();
        const probe: PrehashedTypeKey = .{ .key = key, .hash = h };
        if (self.exclusive) {
            const shard = &self.shards[0];
            if (shard.table.getAdapted(probe, PrehashedTypeKeyContext{})) |found| return found;
            return try self.publishKeyLocked(shard, key, flags, h);
        }
        const shard_idx = shardIndexFor(h);
        const shard = &self.shards[shard_idx];

        // Read fast path.
        shard.mu.lockShared();
        if (shard.table.getAdapted(probe, PrehashedTypeKeyContext{})) |found| {
            shard.mu.unlockShared();
            return found;
        }
        shard.mu.unlockShared();

        // Write path: take exclusive lock, double-check, then publish.
        shard.mu.lock();
        defer shard.mu.unlock();
        if (shard.table.getAdapted(probe, PrehashedTypeKeyContext{})) |found| return found;
        return try self.publishKeyLocked(shard, key, flags, h);
    }

    /// Sharded intern for keys whose `key` field is a canonical slice
    /// computed by the caller (e.g. sorted+deduped union members).
    /// The slice is in temporary storage; we dupe it into the chosen
    /// shard's arena under the write lock so the table entry holds a
    /// stable, shard-owned pointer.
    fn internKeyWithSlice(
        self: *Interner,
        comptime tag: TypeKey.Kind,
        canonical: []const TypeId,
        flags: types.TypeFlags,
        alias: ?types.UnionAliasIdentity,
    ) !TypeId {
        const probe: TypeKey = switch (tag) {
            .union_t => .{ .union_t = .{ .members = canonical, .alias = alias } },
            .intersection => .{ .intersection = canonical },
            else => @compileError("internKeyWithSlice: unsupported tag"),
        };
        const h = probe.hash();
        const prehashed: PrehashedTypeKey = .{ .key = probe, .hash = h };
        if (self.exclusive) {
            const shard = &self.shards[0];
            if (shard.table.getAdapted(prehashed, PrehashedTypeKeyContext{})) |found| return found;
            const owned = try shard.key_arena.allocator().dupe(TypeId, canonical);
            const owned_key: TypeKey = switch (tag) {
                .union_t => .{ .union_t = .{ .members = owned, .alias = alias } },
                .intersection => .{ .intersection = owned },
                else => unreachable,
            };
            return try self.publishKeyLocked(shard, owned_key, flags, h);
        }
        const shard_idx = shardIndexFor(h);
        const shard = &self.shards[shard_idx];

        // Read fast path with the temporary slice. `KeyHashCtx.eql`
        // does a content compare, so the lookup is correct even
        // though the slice pointer doesn't match the shard-arena slice.
        shard.mu.lockShared();
        if (shard.table.getAdapted(prehashed, PrehashedTypeKeyContext{})) |found| {
            shard.mu.unlockShared();
            return found;
        }
        shard.mu.unlockShared();

        shard.mu.lock();
        defer shard.mu.unlock();
        if (shard.table.getAdapted(prehashed, PrehashedTypeKeyContext{})) |found| return found;

        // Dupe the canonical slice into the shard arena so the table
        // key holds stable storage.
        const owned = try shard.key_arena.allocator().dupe(TypeId, canonical);
        const owned_key: TypeKey = switch (tag) {
            .union_t => .{ .union_t = .{ .members = owned, .alias = alias } },
            .intersection => .{ .intersection = owned },
            else => unreachable,
        };
        return try self.publishKeyLocked(shard, owned_key, flags, h);
    }

    /// Allocate the side payload + header for a freshly-keyed type.
    /// Caller must hold `shard.mu` exclusive AND have already
    /// double-checked that the key is absent from `shard.table`. We
    /// acquire `pool_mu` internally to serialize Pool growth.
    fn publishKeyLocked(
        self: *Interner,
        shard: *Shard,
        key: TypeKey,
        flags: types.TypeFlags,
        hash: u64,
    ) !TypeId {
        try shard.table.ensureUnusedCapacity(self.gpa, 1);
        self.lockPool();
        defer self.unlockPool();
        if (key == .enum_lit) {
            // Reserve before publishing the header so an OOM cannot leave an
            // enum-literal TypeId in `pool.headers` without its metadata.
            try self.enum_literal_info.ensureUnusedCapacity(self.gpa, 1);
        }
        if (key == .union_t) {
            if (key.union_t.alias != null) {
                // Reserve before publishing the header: an OOM here must not
                // leave a visible TypeId without its declaration identity.
                try self.union_alias_info.ensureUnusedCapacity(self.gpa, 1);
            }
        }

        try self.pool.headers.ensureUnusedCapacity(self.gpa, 1);
        const payload_idx: u32 = switch (key) {
            .string_lit => |sid| blk: {
                try self.pool.literal_payloads.ensureUnusedCapacity(self.gpa, 1);
                const idx: u32 = @intCast(self.pool.literal_payloads.items.len);
                self.pool.literal_payloads.appendAssumeCapacity(.{ .string_lit = sid });
                break :blk idx;
            },
            .number_lit => |bits| blk: {
                try self.pool.literal_payloads.ensureUnusedCapacity(self.gpa, 1);
                const idx: u32 = @intCast(self.pool.literal_payloads.items.len);
                self.pool.literal_payloads.appendAssumeCapacity(.{ .number_lit = bits });
                break :blk idx;
            },
            .bigint_lit => |sid| blk: {
                try self.pool.literal_payloads.ensureUnusedCapacity(self.gpa, 1);
                const idx: u32 = @intCast(self.pool.literal_payloads.items.len);
                self.pool.literal_payloads.appendAssumeCapacity(.{ .bigint_lit = sid });
                break :blk idx;
            },
            .boolean_lit => |b| blk: {
                try self.pool.literal_payloads.ensureUnusedCapacity(self.gpa, 1);
                const idx: u32 = @intCast(self.pool.literal_payloads.items.len);
                self.pool.literal_payloads.appendAssumeCapacity(.{ .boolean_lit = b });
                break :blk idx;
            },
            .symbol_lit => |identity| blk: {
                try self.pool.literal_payloads.ensureUnusedCapacity(self.gpa, 1);
                const idx: u32 = @intCast(self.pool.literal_payloads.items.len);
                self.pool.literal_payloads.appendAssumeCapacity(.{ .symbol_lit = identity });
                break :blk idx;
            },
            .enum_lit => |e| blk: {
                // The literal *value* shares the regular literal payload
                // column, so `literalOf` resolves it transparently. The
                // enum/member identity is recorded in the side-table once
                // the header id is known (below).
                try self.pool.literal_payloads.ensureUnusedCapacity(self.gpa, 1);
                const idx: u32 = @intCast(self.pool.literal_payloads.items.len);
                self.pool.literal_payloads.appendAssumeCapacity(e.value);
                break :blk idx;
            },
            .union_t => |u| blk: {
                try self.pool.union_payloads.ensureUnusedCapacity(self.gpa, 1);
                const start: u32 = @intCast(self.pool.member_pool.items.len);
                try self.reserveLent(.member_pool, u.members.len);
                self.pool.member_pool.appendSliceAssumeCapacity(u.members);
                const idx: u32 = @intCast(self.pool.union_payloads.items.len);
                self.pool.union_payloads.appendAssumeCapacity(.{
                    .members_start = start,
                    .members_len = @intCast(u.members.len),
                });
                break :blk idx;
            },
            .intersection => |members| blk: {
                try self.pool.intersection_payloads.ensureUnusedCapacity(self.gpa, 1);
                const start: u32 = @intCast(self.pool.member_pool.items.len);
                try self.reserveLent(.member_pool, members.len);
                self.pool.member_pool.appendSliceAssumeCapacity(members);
                const idx: u32 = @intCast(self.pool.intersection_payloads.items.len);
                self.pool.intersection_payloads.appendAssumeCapacity(.{
                    .members_start = start,
                    .members_len = @intCast(members.len),
                });
                break :blk idx;
            },
            .conditional => |c| blk: {
                try self.pool.conditional_payloads.ensureUnusedCapacity(self.gpa, 1);
                const idx: u32 = @intCast(self.pool.conditional_payloads.items.len);
                self.pool.conditional_payloads.appendAssumeCapacity(c);
                break :blk idx;
            },
            .mapped => |m| blk: {
                try self.pool.mapped_payloads.ensureUnusedCapacity(self.gpa, 1);
                const idx: u32 = @intCast(self.pool.mapped_payloads.items.len);
                self.pool.mapped_payloads.appendAssumeCapacity(m);
                break :blk idx;
            },
            .indexed_access => |ia| blk: {
                try self.pool.indexed_access_payloads.ensureUnusedCapacity(self.gpa, 1);
                const idx: u32 = @intCast(self.pool.indexed_access_payloads.items.len);
                self.pool.indexed_access_payloads.appendAssumeCapacity(ia);
                break :blk idx;
            },
            .keyof => |op| blk: {
                try self.pool.keyof_payloads.ensureUnusedCapacity(self.gpa, 1);
                const idx: u32 = @intCast(self.pool.keyof_payloads.items.len);
                self.pool.keyof_payloads.appendAssumeCapacity(.{ .operand = op });
                break :blk idx;
            },
            .template_literal => |tl| blk: {
                try self.pool.template_literal_payloads.ensureUnusedCapacity(self.gpa, 1);
                const texts_start: u32 = @intCast(self.pool.string_id_pool.items.len);
                try self.reserveLent(.string_id_pool, tl.texts.len);
                self.pool.string_id_pool.appendSliceAssumeCapacity(tl.texts);
                const types_start: u32 = @intCast(self.pool.type_arg_pool.items.len);
                try self.reserveLent(.type_arg_pool, tl.types.len);
                self.pool.type_arg_pool.appendSliceAssumeCapacity(tl.types);
                const idx: u32 = @intCast(self.pool.template_literal_payloads.items.len);
                self.pool.template_literal_payloads.appendAssumeCapacity(.{
                    .texts_start = texts_start,
                    .texts_len = @intCast(tl.texts.len),
                    .types_start = types_start,
                    .types_len = @intCast(tl.types.len),
                });
                break :blk idx;
            },
            .string_mapping => |sm| blk: {
                try self.pool.string_mapping_payloads.ensureUnusedCapacity(self.gpa, 1);
                const idx: u32 = @intCast(self.pool.string_mapping_payloads.items.len);
                self.pool.string_mapping_payloads.appendAssumeCapacity(sm);
                break :blk idx;
            },
            .tuple => |elems| blk: {
                try self.pool.tuple_payloads.ensureUnusedCapacity(self.gpa, 1);
                const start: u32 = @intCast(self.pool.tuple_element_pool.items.len);
                try self.reserveLent(.tuple_element_pool, elems.len);
                self.pool.tuple_element_pool.appendSliceAssumeCapacity(elems);
                const idx: u32 = @intCast(self.pool.tuple_payloads.items.len);
                self.pool.tuple_payloads.appendAssumeCapacity(.{
                    .elements_start = start,
                    .elements_len = @intCast(elems.len),
                });
                break :blk idx;
            },
            .type_parameter => |tp| blk: {
                try self.pool.type_parameter_payloads.ensureUnusedCapacity(self.gpa, 1);
                const idx: u32 = @intCast(self.pool.type_parameter_payloads.items.len);
                self.pool.type_parameter_payloads.appendAssumeCapacity(tp);
                break :blk idx;
            },
            .instantiation => |inst| blk: {
                try self.pool.instantiation_payloads.ensureUnusedCapacity(self.gpa, 1);
                const start: u32 = @intCast(self.pool.type_arg_pool.items.len);
                try self.reserveLent(.type_arg_pool, inst.args.len);
                self.pool.type_arg_pool.appendSliceAssumeCapacity(inst.args);
                const idx: u32 = @intCast(self.pool.instantiation_payloads.items.len);
                self.pool.instantiation_payloads.appendAssumeCapacity(.{
                    .origin = inst.origin,
                    .args_start = start,
                    .args_len = @intCast(inst.args.len),
                });
                break :blk idx;
            },
        };
        const id: TypeId = @intCast(self.pool.headers.items.len);
        self.pool.headers.appendAssumeCapacity(.{
            .flags = flags,
            .symbol = 0,
            .payload = payload_idx,
        });
        if (key == .enum_lit) {
            self.enum_literal_info.putAssumeCapacity(id, .{
                .enum_name = key.enum_lit.enum_name,
                .member_name = key.enum_lit.member_name,
            });
        }
        if (key == .union_t) {
            if (key.union_t.alias) |identity| self.union_alias_info.putAssumeCapacity(id, identity);
        }
        const probe: PrehashedTypeKey = .{ .key = key, .hash = hash };
        const entry = shard.table.getOrPutAssumeCapacityAdapted(probe, PrehashedTypeKeyContext{});
        std.debug.assert(!entry.found_existing);
        entry.key_ptr.* = key;
        entry.value_ptr.* = id;
        return id;
    }

    // Direct accessors that callers can use without recomputing the key.
    pub fn unionMembers(self: *const Interner, id: TypeId) []const TypeId {
        const flags = self.pool.flagsOf(id);
        std.debug.assert(flags.is_union);
        const p = self.pool.union_payloads.items[self.pool.payloadOf(id)];
        return self.pool.member_pool.items[p.members_start .. p.members_start + p.members_len];
    }

    pub fn intersectionMembers(self: *const Interner, id: TypeId) []const TypeId {
        const flags = self.pool.flagsOf(id);
        std.debug.assert(flags.is_intersection);
        // A union header wears the OR of its members' flags (see
        // `internUnion`), so a union CONTAINING an intersection member is
        // flagged `is_intersection` while its payload indexes
        // `union_payloads`. Reading `intersection_payloads` with that
        // index is out-of-bounds (TypeGuardWithEnumUnion under exact
        // mode) or silent garbage. Such an id is a union, not an
        // intersection — it has no intersection members of its own.
        if (flags.is_union) return &.{};
        const pi = self.pool.payloadOf(id);
        if (pi >= self.pool.intersection_payloads.items.len) return &.{};
        const p = self.pool.intersection_payloads.items[pi];
        return self.pool.member_pool.items[p.members_start .. p.members_start + p.members_len];
    }

    pub fn literalOf(self: *const Interner, id: TypeId) types.LiteralData {
        if (id == Primitive.true_lit) return .{ .boolean_lit = true };
        if (id == Primitive.false_lit) return .{ .boolean_lit = false };
        const flags = self.pool.flagsOf(id);
        std.debug.assert(flags.is_literal and !flags.is_union and !flags.is_intersection);
        return self.pool.literal_payloads.items[self.pool.payloadOf(id)];
    }

    /// Bounds-checked variant for callers that receive arbitrary type ids
    /// (e.g. assignment sources funneled into suggestion heuristics). A union
    /// or intersection aggregates constituent flags (`is_literal` may be set)
    /// while owning a union/intersection payload, so exclude compound types!
    pub fn literalOfOrNull(self: *const Interner, id: TypeId) ?types.LiteralData {
        if (id == Primitive.true_lit) return .{ .boolean_lit = true };
        if (id == Primitive.false_lit) return .{ .boolean_lit = false };
        if (id >= self.pool.typeCount()) return null;
        const flags = self.pool.flagsOf(id);
        if (!flags.is_literal or flags.is_union or flags.is_intersection) return null;
        const idx: usize = self.pool.payloadOf(id);
        if (idx >= self.pool.literal_payloads.items.len) return null;
        return self.pool.literal_payloads.items[idx];
    }

    pub fn conditionalPayload(self: *const Interner, id: TypeId) types.ConditionalPayload {
        const flags = self.pool.flagsOf(id);
        std.debug.assert(flags.is_conditional and !flags.is_union and !flags.is_intersection);
        return self.pool.conditional_payloads.items[self.pool.payloadOf(id)];
    }

    pub fn conditionalPayloadOrNull(self: *const Interner, id: TypeId) ?types.ConditionalPayload {
        if (id >= self.pool.typeCount()) return null;
        const flags = self.pool.flagsOf(id);
        // A union aggregates constituent flags but owns a union payload.
        if (!flags.is_conditional or flags.is_union or flags.is_intersection) return null;
        const idx: usize = self.pool.payloadOf(id);
        if (idx >= self.pool.conditional_payloads.items.len) return null;
        return self.pool.conditional_payloads.items[idx];
    }

    pub fn indexedAccessPayloadOrNull(self: *const Interner, id: TypeId) ?types.IndexedAccessPayload {
        if (id >= self.pool.typeCount()) return null;
        const flags = self.pool.flagsOf(id);
        // A union aggregates constituent flags but owns a union payload.
        if (!flags.is_indexed_access or flags.is_union or flags.is_intersection) return null;
        const idx: usize = self.pool.payloadOf(id);
        if (idx >= self.pool.indexed_access_payloads.items.len) return null;
        return self.pool.indexed_access_payloads.items[idx];
    }

    pub fn mappedPayload(self: *const Interner, id: TypeId) types.MappedPayload {
        const flags = self.pool.flagsOf(id);
        std.debug.assert(flags.is_mapped and !flags.is_union and !flags.is_intersection);
        return self.pool.mapped_payloads.items[self.pool.payloadOf(id)];
    }

    pub fn mappedPayloadOrNull(self: *const Interner, id: TypeId) ?types.MappedPayload {
        if (id >= self.pool.typeCount()) return null;
        const flags = self.pool.flagsOf(id);
        // Union flags are the OR of their constituent flags, so a union that
        // contains a mapped type also advertises `is_mapped` even though its
        // payload indexes the union table.
        if (!flags.is_mapped or flags.is_union or flags.is_intersection) return null;
        const idx: usize = self.pool.payloadOf(id);
        if (idx >= self.pool.mapped_payloads.items.len) return null;
        return self.pool.mapped_payloads.items[idx];
    }

    pub fn keyofPayloadOrNull(self: *const Interner, id: TypeId) ?types.KeyofPayload {
        if (id >= self.pool.typeCount()) return null;
        const flags = self.pool.flagsOf(id);
        if (!flags.is_keyof or flags.is_union or flags.is_intersection) return null;
        const idx: usize = self.pool.payloadOf(id);
        if (idx >= self.pool.keyof_payloads.items.len) return null;
        return self.pool.keyof_payloads.items[idx];
    }

    pub fn typeSymbol(self: *const Interner, id: TypeId) u32 {
        if (id >= self.pool.headers.items.len) return 0;
        return self.pool.headers.items[id].symbol;
    }

    pub fn setTypeSymbol(self: *Interner, id: TypeId, symbol: u32) void {
        self.lockPool();
        defer self.unlockPool();
        if (id >= self.pool.headers.items.len) return;
        self.pool.headers.items[id].symbol = symbol;
    }

    pub fn templateLiteralPayload(self: *const Interner, id: TypeId) types.TemplateLiteralPayload {
        const flags = self.pool.flagsOf(id);
        std.debug.assert(flags.is_template_literal and !flags.is_union and !flags.is_intersection);
        return self.pool.template_literal_payloads.items[self.pool.payloadOf(id)];
    }

    pub fn templateLiteralPayloadOrNull(self: *const Interner, id: TypeId) ?types.TemplateLiteralPayload {
        if (id >= self.pool.typeCount()) return null;
        const flags = self.pool.flagsOf(id);
        if (!flags.is_template_literal or flags.is_union or flags.is_intersection) return null;
        const idx: usize = self.pool.payloadOf(id);
        if (idx >= self.pool.template_literal_payloads.items.len) return null;
        return self.pool.template_literal_payloads.items[idx];
    }

    pub fn templateLiteralTexts(self: *const Interner, id: TypeId) []const StringId {
        const p = self.templateLiteralPayload(id);
        return self.pool.string_id_pool.items[p.texts_start .. p.texts_start + p.texts_len];
    }

    pub fn templateLiteralTypes(self: *const Interner, id: TypeId) []const TypeId {
        const p = self.templateLiteralPayload(id);
        return self.pool.type_arg_pool.items[p.types_start .. p.types_start + p.types_len];
    }

    pub fn stringMappingPayload(self: *const Interner, id: TypeId) types.StringMappingPayload {
        const flags = self.pool.flagsOf(id);
        std.debug.assert(flags.is_string_mapping and !flags.is_union and !flags.is_intersection);
        return self.pool.string_mapping_payloads.items[self.pool.payloadOf(id)];
    }

    pub fn stringMappingPayloadOrNull(self: *const Interner, id: TypeId) ?types.StringMappingPayload {
        if (id >= self.pool.typeCount()) return null;
        const flags = self.pool.flagsOf(id);
        if (!flags.is_string_mapping or flags.is_union or flags.is_intersection) return null;
        const idx: usize = self.pool.payloadOf(id);
        if (idx >= self.pool.string_mapping_payloads.items.len) return null;
        return self.pool.string_mapping_payloads.items[idx];
    }
};

// Note: object members are stored in declaration order (no sort) so
// diagnostic prose renders properties in the user's source order.
// Identity and assignability checks tolerate unsorted members via
// name-based lookup.

// =============================================================================
// Tests
// =============================================================================

const T = std.testing;

test "interner: unique symbols retain nominal declaration identity" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const first = try i.internUniqueSymbol(.{ .name = 71, .declaration = 9 });
    const alias = try i.internUniqueSymbol(.{ .name = 71, .declaration = 9 });
    const other = try i.internUniqueSymbol(.{ .name = 71, .declaration = 10 });
    const well_known = try i.internUniqueSymbol(.{ .name = 72 });
    try T.expectEqual(first, alias);
    try T.expect(first != other);
    try T.expect(first != well_known);
    try T.expect(i.pool.flagsOf(first).is_unique_symbol);
    try T.expectEqual(types.UniqueSymbolIdentity{ .name = 71, .declaration = 9 }, i.literalOf(first).symbol_lit);
}

test "interner: generic definitions own parameter identities and recursive reference graphs" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const parameter = try i.internFreshTypeParameterWithVariance(17, Primitive.none, Primitive.none, .covariant);
    const other_parameter = try i.internFreshTypeParameterWithVariance(17, Primitive.none, Primitive.none, .covariant);
    const definition = try i.reserveGenericDefinition();
    const other = try i.reserveGenericDefinition();
    try T.expect(definition != other);
    try T.expect(!i.pool.flagsOf(definition).is_object_type);
    try T.expectEqual(Primitive.none, i.genericDefinition(definition).?.body);
    const nested = try i.internTupleType(&.{.{ .type = parameter, .is_optional = false, .is_rest = false }});
    const reference = try i.internInstantiation(definition, &.{nested});
    const body = try i.internObjectType(&.{.{ .name = 1, .type = reference, .is_optional = true, .is_readonly = false, .is_method = false }});
    var parameters = [_]TypeId{parameter};
    try i.completeGenericDefinition(definition, &parameters, body);
    parameters[0] = other_parameter;
    const payload = i.genericDefinition(definition).?;
    try T.expectEqualSlices(TypeId, &.{parameter}, i.pool.type_arg_pool.items[payload.parameters_start..][0..payload.parameters_len]);
    try T.expectEqual(body, payload.body);
    try T.expectEqual(reference, i.objectMember(body, 1).?);
    try T.expectEqual(reference, try i.internInstantiation(definition, &.{nested}));
    try T.expect(reference != try i.internInstantiation(other, &.{nested}));
    const union_type = try i.internUnion(&.{ definition, Primitive.undefined_t });
    try T.expectEqual(null, i.genericDefinition(union_type));
    try T.expectError(error.InvalidTypeGraph, i.completeGenericDefinition(definition, &.{parameter}, body));
    try T.expectError(error.InvalidTypeGraph, i.completeGenericDefinition(other, &.{Primitive.string_t}, body));
    try T.expectError(error.InvalidTypeGraph, i.completeGenericDefinition(other, &.{ parameter, parameter }, body));
    try T.expectError(error.InvalidTypeGraph, i.completeGenericDefinition(other, &.{parameter}, Primitive.none));
    try T.expectEqual(Primitive.none, i.genericDefinition(other).?.body);
    // Borrowing from the same pool remains safe if completion grows its column.
    try i.completeGenericDefinition(other, i.pool.type_arg_pool.items[payload.parameters_start..][0..payload.parameters_len], body);
    try T.expectEqual(body, i.genericDefinition(other).?.body);
}

test "interner: generic definition publication is atomic on allocation failure" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var i = try Interner.init(allocator);
            defer i.deinit();
            const parameter = try i.internFreshTypeParameterWithVariance(1, Primitive.none, Primitive.none, .covariant);
            const count = i.pool.typeCount();
            const definitions = i.pool.generic_definition_payloads.items.len;
            const definition = i.reserveGenericDefinition() catch |err| {
                try T.expectEqual(count, i.pool.typeCount());
                try T.expectEqual(definitions, i.pool.generic_definition_payloads.items.len);
                return err;
            };
            const arguments = i.pool.type_arg_pool.items.len;
            i.completeGenericDefinition(definition, &.{parameter}, parameter) catch |err| {
                try T.expectEqual(arguments, i.pool.type_arg_pool.items.len);
                try T.expectEqualDeep(types.GenericDefinitionPayload{ .parameters_start = 0, .parameters_len = 0, .body = Primitive.none }, i.genericDefinition(definition).?);
                return err;
            };
            try T.expectEqual(parameter, i.genericDefinition(definition).?.body);
        }
    };
    try T.checkAllAllocationFailures(T.allocator, Probe.run, .{});
}

test "Interner: initialization allocation failures release the pool" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var value = try Interner.init(allocator);
            defer value.deinit();
        }
    };
    try T.checkAllAllocationFailures(T.allocator, Probe.run, .{});
}
const string_interner = @import("string_interner");

test "Interner: primitive ids round-trip without allocation" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    // True/false literals are pre-interned.
    try T.expectEqual(Primitive.true_lit, i.internBooleanLiteral(true));
    try T.expectEqual(Primitive.false_lit, i.internBooleanLiteral(false));
}

test "Interner: number literal type dedup" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const a = try i.internNumberLiteral(42);
    const b = try i.internNumberLiteral(42);
    const c = try i.internNumberLiteral(43);
    try T.expectEqual(a, b);
    try T.expect(a != c);
}

test "Interner: string literal type dedup" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const id_hello = try sint.intern("hello");
    const id_world = try sint.intern("world");

    const a = try i.internStringLiteral(id_hello);
    const b = try i.internStringLiteral(id_hello);
    const c = try i.internStringLiteral(id_world);
    try T.expectEqual(a, b);
    try T.expect(a != c);
    try T.expect(i.pool.flagsOf(a).is_string);
    try T.expect(i.pool.flagsOf(a).is_literal);
}

test "Interner: named unions retain declaration identity" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const a = try i.internStringLiteral(21);
    const b = try i.internStringLiteral(22);
    const bare = try i.internUnion(&.{ a, b });
    const first_identity: types.UnionAliasIdentity = .{ .name = 31, .declaration = 41 };
    const second_identity: types.UnionAliasIdentity = .{ .name = 32, .declaration = 42 };
    const first = try i.internAliasedUnion(bare, first_identity);
    const second = try i.internAliasedUnion(bare, second_identity);
    try T.expect(first != bare and second != bare and first != second);
    try T.expectEqual(first, try i.internAliasedUnion(bare, first_identity));
    try T.expectEqualDeep(first_identity, i.union_alias_info.get(first).?);
    try T.expectEqualDeep(i.unionMembers(bare), i.unionMembers(first));
    try T.expectEqualDeep(i.unionMembers(first), i.unionMembers(second));
    const imported_one = try i.internAliasedUnion(bare, .{ .name = 31, .origin = 51 });
    const imported_two = try i.internAliasedUnion(bare, .{ .name = 31, .origin = 52 });
    try T.expect(imported_one != imported_two and imported_one != first);
    try T.expectEqualDeep(i.unionMembers(bare), i.unionMembers(imported_one));
}

test "Interner: cached aggregate normalization needs no backing allocation" {
    var backing = T.FailingAllocator.init(T.allocator, .{});
    var i = try Interner.initExclusive(backing.allocator());
    defer i.deinit();
    const inner = try i.internUnion(&.{ Primitive.number_t, Primitive.string_t });
    const union_type = try i.internUnion(&.{ inner, Primitive.undefined_t });
    const intersection = try i.internIntersection(&.{ Primitive.number_t, Primitive.string_t });
    const members = [_]TypeId{ Primitive.undefined_t, inner, Primitive.number_t };
    const original = members;
    const before = backing.allocations;
    for (0..128) |_| {
        try T.expectEqual(union_type, try i.internUnion(&members));
        try T.expectEqual(intersection, try i.internIntersection(&.{ Primitive.string_t, Primitive.number_t, Primitive.number_t }));
    }
    try T.expectEqualSlices(TypeId, &original, &members);
    std.debug.print("[cached aggregate normalization] backing_allocations={d}\n", .{backing.allocations - before});
    try T.expectEqual(before, backing.allocations);
    backing.fail_index = backing.alloc_index;
    backing.resize_fail_index = backing.resize_index;
    try T.expectEqual(union_type, try i.internUnion(&members));
    try T.expectEqual(intersection, try i.internIntersection(&.{ Primitive.string_t, Primitive.number_t }));
}

test "Interner: large aggregate normalization retains caller storage across allocation failures" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var i = try Interner.initExclusive(allocator);
            defer i.deinit();
            var canonical: [257]TypeId = undefined;
            for (&canonical, 0..) |*member, index| member.* = try i.internNumberLiteral(@floatFromInt(index));
            var members = canonical;
            std.mem.reverse(TypeId, &members);
            const original = members;
            const before = i.pool.typeCount();
            const union_type = i.internUnion(&members) catch |err| {
                try T.expectEqual(before, i.pool.typeCount());
                try T.expectEqualSlices(TypeId, &original, &members);
                return err;
            };
            try T.expectEqualSlices(TypeId, &canonical, i.unionMembers(union_type));
            try T.expectEqualSlices(TypeId, &original, &members);
            const nested = try i.internUnion(&.{ union_type, canonical[0], union_type });
            try T.expectEqual(union_type, nested);
            const intersection = try i.internIntersection(&members);
            try T.expectEqualSlices(TypeId, &canonical, i.intersectionMembers(intersection));
            try T.expectEqualSlices(TypeId, &original, &members);
        }
    };
    // Whether a buffer can grow in place depends on what the system mapped next
    // to it, so on Linux the number of allocations varied between runs. Refuse
    // it: every growth is then an allocation that can fail.
    var moving = T.FailingAllocator.init(T.allocator, .{ .resize_fail_index = 0 });
    try T.checkAllAllocationFailures(moving.allocator(), Check.run, .{});
}

test "Interner: union sort-and-dedup canonicalization" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const ab = try i.internUnion(&.{ Primitive.string_t, Primitive.number_t });
    const ba = try i.internUnion(&.{ Primitive.number_t, Primitive.string_t });
    try T.expectEqual(ab, ba);
    try T.expect(i.pool.flagsOf(ab).is_union);

    // Single-member union collapses.
    const single = try i.internUnion(&.{Primitive.string_t});
    try T.expectEqual(Primitive.string_t, single);

    // Empty union → never.
    const empty = try i.internUnion(&.{});
    try T.expectEqual(Primitive.never, empty);
}

test "Interner: union flags fold constituent flags" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const u = try i.internUnion(&.{ Primitive.string_t, Primitive.number_t });
    const f = i.pool.flagsOf(u);
    try T.expect(f.is_union);
    try T.expect(f.is_string);
    try T.expect(f.is_number);
}

test "Interner: union flattens nested unions" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    // (string | number) | string should collapse to (string | number).
    // Without flattening, the outer union would contain two members
    // (the inner union + bare string), which leaks through to
    // diagnostic prose as `string | number | string`. Mirrors
    // upstream tsc which canonicalizes unions in flat form. Covers
    // the destructuring-default merge path in
    // `restElementWithAssignmentPattern2.ts`.
    const inner = try i.internUnion(&.{ Primitive.string_t, Primitive.number_t });
    try T.expect(i.pool.flagsOf(inner).is_union);
    const outer = try i.internUnion(&.{ inner, Primitive.string_t });
    // Should collapse to the inner union (string + number, both
    // already present after flattening + dedup).
    try T.expectEqual(inner, outer);
}

test "Interner: union flattens multiple nested unions" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    // (string | number) | (boolean | symbol) flattens to a single
    // four-member union; sort+dedup canonicalizes the order.
    const left = try i.internUnion(&.{ Primitive.string_t, Primitive.number_t });
    const right = try i.internUnion(&.{ Primitive.boolean_t, Primitive.symbol_t });
    const flat = try i.internUnion(&.{ left, right });
    try T.expect(i.pool.flagsOf(flat).is_union);
    const members = i.unionMembers(flat);
    try T.expectEqual(@as(usize, 4), members.len);
    // Verify none of the members are themselves union types
    // (true flat form).
    for (members) |m| {
        try T.expect(!i.pool.flagsOf(m).is_union);
    }
}

test "Interner: signature identity survives equal shapes and borrowed pool growth" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const params: [260]TypeId = @splat(Primitive.number_t);
    const first = try i.internSignature(&params, Primitive.boolean_t, false);
    const second = try i.internSignature(i.signatureParams(first), Primitive.boolean_t, false);
    try T.expect(first != second);
    try T.expectEqualSlices(TypeId, &params, i.signatureParams(first));
    try T.expectEqualSlices(TypeId, &params, i.signatureParams(second));
    const function = try i.internSignatureWithThisType(&.{Primitive.unknown}, Primitive.boolean_t, false, true, Primitive.string_t);
    const constructor = try i.internSignatureWithThisType(&.{Primitive.unknown}, Primitive.boolean_t, true, true, Primitive.string_t);
    try T.expect(!i.pool.signature_payloads.items[i.pool.payloadOf(function)].is_abstract_construct);
    const construct = i.pool.signature_payloads.items[i.pool.payloadOf(constructor)];
    try T.expect(construct.is_construct and construct.is_abstract_construct and construct.has_this_type);
    try T.expectEqual(Primitive.string_t, construct.this_type);
}

test "Interner: signature allocation failure publishes no partial columns" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var i = try Interner.init(allocator);
            defer i.deinit();
            const headers = i.pool.headers.items.len;
            const signatures = i.pool.signature_payloads.items.len;
            const arguments = i.pool.type_arg_pool.items.len;
            const params: [260]TypeId = @splat(Primitive.number_t);
            _ = i.internSignature(&params, Primitive.boolean_t, false) catch |err| {
                try T.expectEqual(headers, i.pool.headers.items.len);
                try T.expectEqual(signatures, i.pool.signature_payloads.items.len);
                try T.expectEqual(arguments, i.pool.type_arg_pool.items.len);
                return err;
            };
        }
    };
    try T.checkAllAllocationFailures(T.allocator, Check.run, .{});
}

test "Interner: signature accessors ignore folded union signature flags" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const sig = try i.internSignature(&.{Primitive.number_t}, Primitive.string_t, false);
    const u = try i.internUnion(&.{ sig, Primitive.number_t });

    try T.expect(i.pool.flagsOf(u).is_signature);
    try T.expect(!i.isSignature(u));
    try T.expectEqual(@as(?TypeId, null), i.signatureReturn(u));
    try T.expectEqual(@as(usize, 0), i.signatureParams(u).len);
}

test "Interner: intersection collapses single member" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const x = try i.internIntersection(&.{Primitive.string_t});
    try T.expectEqual(Primitive.string_t, x);
    const empty = try i.internIntersection(&.{});
    try T.expectEqual(Primitive.unknown, empty);
}

test "Interner: keyof is interned structurally" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const a = try i.internKeyof(Primitive.string_t);
    const b = try i.internKeyof(Primitive.string_t);
    const c = try i.internKeyof(Primitive.number_t);
    try T.expectEqual(a, b);
    try T.expect(a != c);
    try T.expect(i.pool.flagsOf(a).is_keyof);
}

test "Interner: indexed access dedup" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const a = try i.internIndexedAccess(Primitive.string_t, Primitive.number_t);
    const b = try i.internIndexedAccess(Primitive.string_t, Primitive.number_t);
    const c = try i.internIndexedAccess(Primitive.number_t, Primitive.string_t);
    try T.expectEqual(a, b);
    try T.expect(a != c);
}

test "Interner: conditional dedup" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const a = try i.internConditional(Primitive.string_t, Primitive.string_t, Primitive.true_lit, Primitive.false_lit);
    const b = try i.internConditional(Primitive.string_t, Primitive.string_t, Primitive.true_lit, Primitive.false_lit);
    try T.expectEqual(a, b);
    try T.expect(i.pool.flagsOf(a).is_conditional);
}

test "Interner: type parameter variance — default is bivariant" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const id_t = try sint.intern("T");

    const tp = try i.internTypeParameter(id_t, types.Primitive.unknown, types.Primitive.none);
    try T.expectEqual(types.Variance.bivariant, i.typeParameterVariance(tp));
    try T.expectEqual(@as(?StringId, id_t), i.typeParameterName(tp));
}

test "Interner: type parameter variance — explicit in/out modifiers distinct ids" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const id_t = try sint.intern("T");

    const bi = try i.internTypeParameterWithVariance(id_t, types.Primitive.unknown, types.Primitive.none, .bivariant);
    const co = try i.internTypeParameterWithVariance(id_t, types.Primitive.unknown, types.Primitive.none, .covariant);
    const ct = try i.internTypeParameterWithVariance(id_t, types.Primitive.unknown, types.Primitive.none, .contravariant);
    const inv = try i.internTypeParameterWithVariance(id_t, types.Primitive.unknown, types.Primitive.none, .invariant);

    // Variance is part of the interner key — same name + constraint +
    // default but different variance must produce distinct ids.
    try T.expect(bi != co);
    try T.expect(bi != ct);
    try T.expect(bi != inv);
    try T.expect(co != ct);
    try T.expect(co != inv);
    try T.expect(ct != inv);

    try T.expectEqual(types.Variance.bivariant, i.typeParameterVariance(bi));
    try T.expectEqual(types.Variance.covariant, i.typeParameterVariance(co));
    try T.expectEqual(types.Variance.contravariant, i.typeParameterVariance(ct));
    try T.expectEqual(types.Variance.invariant, i.typeParameterVariance(inv));
}

test "Interner: type parameter variance — same variance dedups" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const id_t = try sint.intern("T");

    const a = try i.internTypeParameterWithVariance(id_t, types.Primitive.unknown, types.Primitive.none, .covariant);
    const b = try i.internTypeParameterWithVariance(id_t, types.Primitive.unknown, types.Primitive.none, .covariant);
    try T.expectEqual(a, b);
}

test "Interner: const type parameter flag participates in identity" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const id_t = try sint.intern("T");

    const normal = try i.internTypeParameterWithFlags(id_t, types.Primitive.unknown, types.Primitive.none, .bivariant, false);
    const konst = try i.internTypeParameterWithFlags(id_t, types.Primitive.unknown, types.Primitive.none, .bivariant, true);
    const konst_again = try i.internTypeParameterWithFlags(id_t, types.Primitive.unknown, types.Primitive.none, .bivariant, true);

    try T.expect(normal != konst);
    try T.expectEqual(konst, konst_again);
    try T.expect(!i.typeParameterIsConst(normal));
    try T.expect(i.typeParameterIsConst(konst));
}

test "Interner: fresh recursive objects retain reserved identities" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const a = try i.internObjectType(&.{});
    const b = try i.internObjectType(&.{});
    try i.completeFreshObjectType(a, &.{.{ .name = 1, .type = b, .is_optional = false, .is_readonly = true, .is_method = false }});
    try i.completeFreshObjectType(b, &.{.{ .name = 2, .type = a, .is_optional = false, .is_readonly = true, .is_method = false }});
    try T.expectEqual(b, i.objectMember(a, 1).?);
    try T.expectEqual(a, i.objectMember(b, 2).?);
}

test "Interner: exclusive pools grow without eagerly reserving program-sized headers" {
    var i = try Interner.initExclusive(T.allocator);
    defer i.deinit();
    try T.expect(i.pool.headers.capacity < 1024);
    const object = try i.internObjectType(&.{});
    const first = try i.internNumberLiteral(0);
    for (1..4096) |n| _ = try i.internNumberLiteral(@floatFromInt(n));
    try T.expectEqual(first, try i.internNumberLiteral(0));
    try i.completeFreshObjectType(object, &.{.{ .name = 1, .type = first, .is_optional = false, .is_readonly = true, .is_method = false }});
    try T.expectEqual(first, i.objectMember(object, 1).?);
    try T.expect(i.pool.typeCount() > 4096);
    try T.expect(i.pool.headers.capacity < POOL_INITIAL_CAPACITY);
}

test "Interner: borrowed object member copies survive owning pool relocation" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const member: types.ObjectMember = .{ .name = 1, .type = types.Primitive.string_t, .is_optional = true, .is_readonly = true, .is_method = false };
    const original = try i.internObjectType(&.{member});
    while (i.pool.object_member_pool.items.len < i.pool.object_member_pool.capacity) {
        _ = try i.internObjectType(&.{member});
    }
    const borrowed = i.objectMembers(original);
    const copied = try i.internObjectType(borrowed);
    try T.expectEqualDeep(member, i.objectMembers(copied)[0]);
    try T.expectEqualDeep(member, i.objectMembers(original)[0]);
}

test "Interner: fresh objects retain open index signatures when completed" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const object = try i.internObjectType(&.{});
    try i.completeFreshObjectTypeWithIndex(
        object,
        &.{.{ .name = 1, .type = types.Primitive.string_t, .is_optional = false, .is_readonly = true, .is_method = false }},
        types.Primitive.any,
        types.Primitive.none,
        types.Primitive.none,
    );
    try T.expectEqual(types.Primitive.string_t, i.objectMember(object, 1).?);
    try T.expectEqual(types.Primitive.any, i.objectStringIndex(object));
}

test "Interner: fresh type parameters preserve declaration identity" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const id_t = try sint.intern("T");

    const outer = try i.internFreshTypeParameterWithVariance(id_t, types.Primitive.unknown, types.Primitive.none, .bivariant);
    const inner = try i.internFreshTypeParameterWithVariance(id_t, types.Primitive.unknown, types.Primitive.none, .bivariant);

    try T.expect(outer != inner);
    try T.expectEqual(@as(?StringId, id_t), i.typeParameterName(outer));
    try T.expectEqual(@as(?StringId, id_t), i.typeParameterName(inner));
}

test "Interner: union flags do not make its payload a type parameter" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const this_name = try sint.intern("this");
    const parameter = try i.internFreshTypeParameterWithFlags(this_name, types.Primitive.number_t, types.Primitive.none, .covariant, true);
    const union_t = try i.internUnion(&.{ parameter, types.Primitive.boolean_t });

    // Both pools start at offset zero. The old flag-only check interpreted
    // this union's payload as the unrelated parameter at the same offset.
    try T.expectEqual(i.pool.payloadOf(parameter), i.pool.payloadOf(union_t));
    try T.expect(i.pool.flagsOf(union_t).is_type_parameter);
    try T.expect(i.isDirectTypeParameter(parameter));
    try T.expect(!i.isDirectTypeParameter(union_t));
    try T.expectEqual(@as(?StringId, null), i.typeParameterName(union_t));
    try T.expectEqual(@as(?TypeId, null), i.typeParameterConstraint(union_t));
    try T.expectEqual(types.Variance.covariant, i.typeParameterVariance(parameter));
    try T.expect(i.typeParameterIsConst(parameter));
    try T.expectEqual(types.Variance.bivariant, i.typeParameterVariance(union_t));
    try T.expect(!i.typeParameterIsConst(union_t));
}

test "Interner: mapped payload lookup rejects aggregate union flags" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();

    const mapped = try i.internMapped(
        types.Primitive.string_t,
        types.Primitive.number_t,
        .none,
        .none,
    );
    const union_t = try i.internUnion(&.{ mapped, types.Primitive.undefined_t });

    try T.expect(i.mappedPayloadOrNull(mapped) != null);
    try T.expect(i.pool.flagsOf(union_t).is_mapped);
    try T.expect(i.mappedPayloadOrNull(union_t) == null);
}

test "Variance: HIR bit encoding round-trip" {
    try T.expectEqual(types.Variance.bivariant, types.Variance.fromHirBits(0));
    try T.expectEqual(types.Variance.contravariant, types.Variance.fromHirBits(1));
    try T.expectEqual(types.Variance.covariant, types.Variance.fromHirBits(2));
    try T.expectEqual(types.Variance.invariant, types.Variance.fromHirBits(3));
    // Out-of-range falls back to bivariant.
    try T.expectEqual(types.Variance.bivariant, types.Variance.fromHirBits(255));
}

test "Interner: distinct keys land on multiple shards" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();

    // Intern a wide range of distinct number literals; with 64 shards
    // and a good Wyhash mix, the population should spread across
    // many shards (not all into a single one).
    var k: u32 = 0;
    while (k < 4096) : (k += 1) {
        _ = try i.internNumberLiteral(@floatFromInt(k));
    }

    var nonempty: u32 = 0;
    var s_idx: u32 = 0;
    while (s_idx < N_SHARDS) : (s_idx += 1) {
        if (i.shards[s_idx].table.count() > 0) nonempty += 1;
    }
    // 4096 keys / 64 shards = 64 expected per shard; the chance of
    // any single shard being empty is vanishingly small. Assert at
    // least 56 shards used as a generous lower bound.
    try T.expect(nonempty >= 56);
}

test "Interner: parallel intern stress — primitives + literals" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();

    const Worker = struct {
        interner: *Interner,
        thread_id: usize,

        fn run(ctx: @This()) void {
            var k: u32 = 0;
            while (k < 200) : (k += 1) {
                // Mix shared (collision-prone) and per-thread (unique)
                // keys to exercise both the hit and miss code paths.
                const shared = @as(f64, @floatFromInt(k));
                _ = ctx.interner.internNumberLiteral(shared) catch unreachable;
                const per_thread = @as(f64, @floatFromInt(ctx.thread_id * 1000 + k));
                _ = ctx.interner.internNumberLiteral(per_thread) catch unreachable;
            }
        }
    };

    var threads: [4]std.Thread = undefined;
    for (0..4) |idx| {
        threads[idx] = try std.Thread.spawn(.{}, Worker.run, .{Worker{
            .interner = &i,
            .thread_id = idx,
        }});
    }
    for (threads) |th| th.join();

    // Re-intern some shared keys serially; they must dedup back to
    // the same TypeIds the workers produced.
    const a = try i.internNumberLiteral(0);
    const b = try i.internNumberLiteral(0);
    try T.expectEqual(a, b);

    // Total number of dynamic types: 200 shared + 4 threads × 200
    // unique = 1000. Allow some slack in case the test framework
    // recycles thread IDs in unexpected ways.
    const dynamic_count = i.pool.typeCount() - Primitive.first_dynamic;
    try T.expect(dynamic_count >= 800);
    try T.expect(dynamic_count <= 1200);
}

test "Interner: compound object payloads never alias direct object storage" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const left = try i.internObjectTypeWithIndexAndSymbol(&.{.{ .name = 7, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false }}, Primitive.string_t, Primitive.number_t, Primitive.boolean_t);
    const right = try i.internObjectTypeWithIndexAndSymbol(&.{.{ .name = 8, .type = Primitive.string_t, .is_optional = false, .is_readonly = false, .is_method = false }}, Primitive.number_t, Primitive.string_t, Primitive.number_t);
    for ([_]TypeId{ try i.internUnion(&.{ left, right }), try i.internIntersection(&.{ left, right }) }) |compound| {
        try T.expect(i.pool.flagsOf(compound).is_union or i.pool.flagsOf(compound).is_intersection);
        try T.expect(i.pool.payloadOf(compound) < i.pool.object_type_payloads.items.len);
        try T.expectEqual(@as(usize, 0), i.objectMembers(compound).len);
        try T.expectEqual(Primitive.none, i.objectStringIndex(compound));
        try T.expectEqual(Primitive.none, i.objectNumberIndex(compound));
        try T.expectEqual(Primitive.none, i.objectSymbolIndex(compound));
        try T.expectEqual(@as(?TypeId, null), i.objectMember(compound, 7));
    }
    try T.expectEqual(Primitive.number_t, i.objectNumberIndex(left));
    try T.expectEqual(@as(usize, 1), i.objectMembers(left).len);
}

test "Interner: conditional metadata lookup rejects aggregate union flags" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();
    const conditional = try i.internConditional(Primitive.string_t, Primitive.string_t, Primitive.number_t, Primitive.boolean_t);
    const union_t = try i.internUnion(&.{ conditional, Primitive.undefined_t });
    const intersection = try i.internIntersection(&.{ conditional, Primitive.object_t });
    // The union's payload index is valid in both tables, so bounds checks
    // alone cannot establish which table owns this payload.
    try T.expect(i.pool.payloadOf(union_t) < i.pool.conditional_payloads.items.len);
    try T.expect(i.pool.flagsOf(union_t).is_conditional);
    try T.expect(i.conditionalPayloadOrNull(conditional) != null);
    try T.expect(i.conditionalPayloadOrNull(union_t) == null);
    try T.expect(i.conditionalPayloadOrNull(intersection) == null);
}

test "Interner: conditional is_distributive, mapped key_parameter, and union literalOfOrNull" {
    var i = try Interner.init(T.allocator);
    defer i.deinit();

    const dist = try i.internConditionalWithDistribution(Primitive.string_t, Primitive.string_t, Primitive.number_t, Primitive.boolean_t, true);
    const nondist = try i.internConditionalWithDistribution(Primitive.string_t, Primitive.string_t, Primitive.number_t, Primitive.boolean_t, false);
    try T.expect(dist != nondist);

    const kp1 = try i.internTypeParameter(10, Primitive.string_t, Primitive.none);
    const kp2 = try i.internTypeParameter(11, Primitive.string_t, Primitive.none);
    const m1 = try i.internMappedWithParameter(Primitive.string_t, Primitive.number_t, kp1, .none, .none);
    const m2 = try i.internMappedWithParameter(Primitive.string_t, Primitive.number_t, kp2, .none, .none);
    try T.expect(m1 != m2);

    const lit1 = try i.internNumberLiteral(1);
    const lit2 = try i.internNumberLiteral(2);
    const u_lits = try i.internUnion(&.{ lit1, lit2 });
    try T.expect(i.literalOfOrNull(lit1) != null);
    try T.expect(i.literalOfOrNull(u_lits) == null);
}
