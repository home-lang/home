//! Type relations — Phase 3 of TS_PARITY_PLAN.
//!
//! Implements the four core relations:
//!   * **identity** — `A` and `B` are the *same* type structurally.
//!   * **assignable** — `A` is assignable to `B` (`let b: B = a;`).
//!   * **subtype** — `A` is a subtype of `B` (more strict than
//!     assignable; `any` is *not* a subtype of everything).
//!   * **comparable** — used for `==` / `!=` checks.
//!
//! Phase 3 ships the structural foundation; full conformance with tsc
//! lands during Phase 6. The cache layout (§5.4) is designed for
//! Phase 5 partition-parallel checking — the per-worker L1 + shared
//! L2 split is wired here even though only a single worker drives it
//! today, so wiring the parallel checker tomorrow is a no-op for the
//! relation surface.
//!
//! Verified architectural advantage: tsgo's relation cache is
//! per-checker (Appendix D.3) — N partitions duplicate work on
//! cross-cutting type pairs. Home's two-level cache eliminates this.

const std = @import("std");
const types = @import("types.zig");
const interner = @import("interner.zig");
const string_interner = @import("string_interner");

pub const TypeId = types.TypeId;
pub const Primitive = types.Primitive;
pub const Pool = types.Pool;
pub const Interner = interner.Interner;

/// Maximum `computeAssignable` nesting before the relation engine
/// treats the in-flight comparison as related and unwinds, guarding
/// against unbounded recursion on self-referential generic aliases
/// whose instantiations intern to fresh type ids each level. Chosen to
/// comfortably exceed any realistic hand-written nesting depth while
/// staying well under the native stack budget; mirrors the spirit of
/// tsc's `recursiveTypeRelatedTo` stack-depth==100 overflow cutoff.
pub const max_relate_depth: u32 = 200;
/// Maximum structural recursion depth for `isIdenticalTo` (#921).
/// Recursive generic types (such as Zod 4 schema interfaces) can allocate fresh
/// `TypeId`s via `resolveRelationSurface` / `substituteTpDeep` at every level,
/// defeating `identity_active` unless identity also enforces a depth & nesting
/// cutoff matching `isAssignableTo`.
pub const max_identity_depth: u32 = 64;

pub const Relation = enum(u8) {
    identity,
    assignable,
    subtype,
    comparable,
    bivariant_signature,
};

pub const Result = enum(u2) {
    /// Cache miss — caller should compute.
    miss = 0,
    /// `A` and `B` are in the relation.
    yes = 1,
    /// `A` and `B` are NOT in the relation.
    no = 2,
    /// Computation in flight — cycle detection.
    pending = 3,
};

/// Pack `(relation, source, target)` into a u64 for cache keys.
fn orderTypeId(context: TypeId, item: TypeId) std.math.Order {
    return std.math.order(context, item);
}

/// Layout: `rel:8 | source:28 | target:28`.
pub fn packKey(rel: Relation, src: TypeId, tgt: TypeId) u64 {
    std.debug.assert(src < (@as(TypeId, 1) << 28) and tgt < (@as(TypeId, 1) << 28));
    return (@as(u64, @backingInt(rel)) << 56) |
        (@as(u64, src & 0x0fff_ffff) << 28) |
        @as(u64, tgt & 0x0fff_ffff);
}

/// L1 capacity — per-worker, lockless, sized to fit the hot working
/// set of a typical file's relation queries. When the table reaches
/// this size we evict the oldest half (FIFO via insertion-order ring).
pub const L1_CAPACITY: u32 = 4096;

/// L2 capacity — shared across workers, locked, sized to retain
/// cross-cutting type-pair results (e.g. interfaces consulted by
/// many partitions). Same FIFO eviction policy at the boundary.
pub const L2_CAPACITY: u32 = 16384;

/// Promote every Nth L1 insertion into L2. A small power-of-two
/// stride keeps L2 hot for cross-worker sharing without flooding
/// the locked path on every miss.
pub const L2_PROMOTION_STRIDE: u32 = 4;

/// Tiny atomic spin mutex for the L2 cache. We roll our own rather
/// than depend on a specific `std.Thread.Mutex` shape — the std API
/// is in flux on the targeted Zig version. The L2 hot path is short
/// (one map lookup or insert), so a spin lock is fine.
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

/// Per-worker L1 cache. Lockless; one of these lives inside each
/// `TwoLevelCache` and (in the eventual parallel checker) per worker.
/// Backed by an open-addressed `u64 → Result` map plus a small ring
/// buffer of recently inserted keys for FIFO eviction at the cap.
pub const L1Cache = struct {
    gpa: std.mem.Allocator,
    table: std.AutoHashMapUnmanaged(u64, Result),
    /// Ring of insertion-ordered keys; size matches `cap`. Oldest at
    /// `ring_head`; tail is `(ring_head + ring_len) % cap`.
    ring: []u64,
    ring_head: u32 = 0,
    ring_len: u32 = 0,
    cap: u32,

    pub fn init(gpa: std.mem.Allocator) !L1Cache {
        return initLazy(gpa, L1_CAPACITY);
    }

    pub fn initLazy(gpa: std.mem.Allocator, cap: u32) L1Cache {
        return .{
            .gpa = gpa,
            .table = .empty,
            .ring = &.{},
            .cap = cap,
        };
    }

    pub fn initWithCapacity(gpa: std.mem.Allocator, cap: u32) !L1Cache {
        const ring: []u64 = if (cap > 0) try gpa.alloc(u64, cap) else &.{};
        return .{
            .gpa = gpa,
            .table = .empty,
            .ring = ring,
            .cap = cap,
        };
    }

    pub fn deinit(self: *L1Cache) void {
        self.table.deinit(self.gpa);
        if (self.ring.len > 0) self.gpa.free(self.ring);
    }

    pub fn lookup(self: *const L1Cache, key: u64) Result {
        if (self.table.count() == 0) return .miss;
        return self.table.get(key) orelse .miss;
    }

    /// Insert/overwrite; evicts the oldest half on overflow.
    pub fn insert(self: *L1Cache, key: u64, r: Result) !void {
        if (self.cap == 0) return;
        // Fast path: updating an existing key never needs ring growth or eviction.
        if (self.table.getPtr(key)) |existing| {
            existing.* = r;
            return;
        }
        // Grow the ring BEFORE inserting into `self.table` so OOM leaves
        // `table` and `ring` completely synchronized!
        if (self.ring_len < self.cap and self.ring_len >= self.ring.len) {
            const initial: u32 = @min(self.cap, 256);
            const grown: u32 = if (self.ring.len == 0)
                initial
            else
                @min(self.cap, @as(u32, @intCast(self.ring.len)) *| 2);
            const new_ring = try self.gpa.alloc(u64, grown);
            if (self.ring_len > 0) {
                const old_len: u32 = @intCast(self.ring.len);
                const first = @min(self.ring_len, old_len - self.ring_head);
                @memcpy(new_ring[0..first], self.ring[self.ring_head..][0..first]);
                if (first < self.ring_len) {
                    @memcpy(new_ring[first..self.ring_len], self.ring[0 .. self.ring_len - first]);
                }
            }
            if (self.ring.len > 0) self.gpa.free(self.ring);
            self.ring = new_ring;
            self.ring_head = 0;
        }
        const entry = try self.table.getOrPut(self.gpa, key);
        entry.value_ptr.* = r;
        if (entry.found_existing) return;
        if (self.ring_len >= self.cap) {
            // Evict the oldest half of the ring in FIFO order (at least 1 for cap == 1).
            const drop = @max(@as(u32, 1), self.cap / 2);
            var i: u32 = 0;
            while (i < drop) : (i += 1) {
                const evict_key = self.ring[self.ring_head];
                _ = self.table.remove(evict_key);
                self.ring_head = (self.ring_head + 1) % self.cap;
                self.ring_len -= 1;
            }
            // FIFO churn otherwise fills the open-addressed table with
            // tombstones, making misses probe the entire backing capacity.
            // Rehash in place after the batch; no entry pointers escape here.
            self.table.rehash(std.hash_map.AutoContext(u64){});
        }
        const tail = (self.ring_head + self.ring_len) % @as(u32, @intCast(self.ring.len));
        self.ring[tail] = key;
        self.ring_len += 1;
    }

    pub fn clear(self: *L1Cache) void {
        self.table.clearRetainingCapacity();
        self.ring_head = 0;
        self.ring_len = 0;
    }

    pub fn count(self: *const L1Cache) u32 {
        return self.table.count();
    }
};

/// Shared L2 cache — locked, larger capacity. The mutex is held for
/// both lookups and inserts; lookups in the hot path should hit L1
/// and skip L2 entirely.
pub const L2Cache = struct {
    gpa: std.mem.Allocator,
    mu: SpinMutex = .{},
    has_entries: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    table: std.AutoHashMapUnmanaged(u64, Result),
    ring: []u64,
    ring_head: u32 = 0,
    ring_len: u32 = 0,
    cap: u32,

    pub fn init(gpa: std.mem.Allocator) !L2Cache {
        return initLazy(gpa, L2_CAPACITY);
    }

    pub fn initLazy(gpa: std.mem.Allocator, cap: u32) L2Cache {
        return .{
            .gpa = gpa,
            .table = .empty,
            .ring = &.{},
            .cap = cap,
        };
    }

    pub fn initWithCapacity(gpa: std.mem.Allocator, cap: u32) !L2Cache {
        const ring: []u64 = if (cap > 0) try gpa.alloc(u64, cap) else &.{};
        return .{
            .gpa = gpa,
            .table = .empty,
            .ring = ring,
            .cap = cap,
        };
    }

    pub fn deinit(self: *L2Cache) void {
        self.table.deinit(self.gpa);
        if (self.ring.len > 0) self.gpa.free(self.ring);
    }

    pub fn lookup(self: *L2Cache, key: u64) Result {
        if (!self.has_entries.load(.acquire)) return .miss;
        self.mu.lock();
        defer self.mu.unlock();
        return self.table.get(key) orelse .miss;
    }

    pub fn insert(self: *L2Cache, key: u64, r: Result) !void {
        if (self.cap == 0) return;
        self.mu.lock();
        defer self.mu.unlock();
        if (self.ring.len == 0) {
            self.ring = try self.gpa.alloc(u64, self.cap);
        }
        const entry = try self.table.getOrPut(self.gpa, key);
        entry.value_ptr.* = r;
        self.has_entries.store(true, .release);
        if (entry.found_existing) return;
        if (self.ring_len >= self.cap) {
            const drop = @max(@as(u32, 1), self.cap / 2);
            var i: u32 = 0;
            while (i < drop) : (i += 1) {
                const evict_key = self.ring[self.ring_head];
                _ = self.table.remove(evict_key);
                self.ring_head = (self.ring_head + 1) % self.cap;
                self.ring_len -= 1;
            }
            // Reclaim deletion tombstones while retaining the same entries
            // and ring order. The existing lock also covers this rehash.
            self.table.rehash(std.hash_map.AutoContext(u64){});
        }
        const tail = (self.ring_head + self.ring_len) % self.cap;
        self.ring[tail] = key;
        self.ring_len += 1;
    }

    pub fn clear(self: *L2Cache) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.table.clearRetainingCapacity();
        self.ring_head = 0;
        self.ring_len = 0;
        self.has_entries.store(false, .release);
    }

    pub fn count(self: *L2Cache) u32 {
        self.mu.lock();
        defer self.mu.unlock();
        return self.table.count();
    }
};

/// Two-level relation cache. `lookup` first probes the lockless L1;
/// on miss it falls through to the locked L2 and (on hit) repopulates
/// L1 so the next hit on this worker is lockless. `put` writes to L1
/// always and to L2 every `L2_PROMOTION_STRIDE`-th insertion to keep
/// L2 warm for cross-worker sharing without thrashing the lock.
///
/// Single-Engine usage works transparently: there's one L1 and one
/// L2, and the promotion logic is harmless under sequential access.
pub const TwoLevelCache = struct {
    l1: L1Cache,
    l2: L2Cache,
    /// Non-evictable set of in-flight `.pending` cycle markers so deep
    /// recursive type graphs can never lose an active cycle marker to L1 FIFO eviction.
    active_pending: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Pairs that hold if the comparisons around them do, in the order they
    /// were found. They stay in `active_pending`, so that a cyclic graph is
    /// walked once. TypeScript keeps the same stack as `maybeKeys`.
    provisional: std.ArrayListUnmanaged(u64) = .empty,
    /// Counts L1 inserts; promotes to L2 when `% stride == 0`.
    promotion_counter: u32 = 0,
    promotion_stride: u32 = L2_PROMOTION_STRIDE,
    enable_l2: bool = true,

    pub fn init(gpa: std.mem.Allocator) !TwoLevelCache {
        var first = try L1Cache.init(gpa);
        errdefer first.deinit();
        const second = try L2Cache.init(gpa);
        return .{ .l1 = first, .l2 = second, .enable_l2 = true };
    }

    /// Single-owner relation cache for per-file Engines: avoids allocating an
    /// unshared 128 KB L2 ring and spinlock while giving L1 generous headroom.
    pub fn initLocal(gpa: std.mem.Allocator) !TwoLevelCache {
        const first = L1Cache.initLazy(gpa, L2_CAPACITY);
        const second = L2Cache.initLazy(gpa, 0);
        return .{ .l1 = first, .l2 = second, .enable_l2 = false };
    }

    pub fn deinit(self: *TwoLevelCache) void {
        self.active_pending.deinit(self.l1.gpa);
        self.provisional.deinit(self.l1.gpa);
        self.l1.deinit();
        self.l2.deinit();
    }

    /// Probe active pending set, then L1, then L2. On L2 hit, repopulate L1
    /// (lockless after this call) so subsequent lookups on this worker stay fast.
    pub fn lookup(self: *TwoLevelCache, rel: Relation, src: TypeId, tgt: TypeId) Result {
        const key = packKey(rel, src, tgt);
        if (self.active_pending.count() > 0 and self.active_pending.contains(key)) return .pending;
        const l1_hit = self.l1.lookup(key);
        if (l1_hit != .miss) return l1_hit;
        if (!self.enable_l2) return .miss;
        const l2_hit = self.l2.lookup(key);
        if (l2_hit != .miss) {
            // Best-effort L1 backfill; allocation failure is non-fatal.
            self.l1.insert(key, l2_hit) catch {};
            return l2_hit;
        }
        return .miss;
    }

    pub fn put(self: *TwoLevelCache, rel: Relation, src: TypeId, tgt: TypeId, r: Result) !void {
        const key = packKey(rel, src, tgt);
        if (r == .pending) {
            try self.active_pending.put(self.l1.gpa, key, {});
            return;
        }
        _ = self.active_pending.remove(key);
        try self.l1.insert(key, r);
        if (!self.enable_l2) return;
        self.promotion_counter +%= 1;
        // Promote every Nth insert to L2.
        if (self.promotion_counter % self.promotion_stride == 0) {
            try self.l2.insert(key, r);
        }
    }

    /// The pair holds as long as a comparison still in progress does.
    pub fn keepProvisional(self: *TwoLevelCache, rel: Relation, src: TypeId, tgt: TypeId) !void {
        try self.provisional.append(self.l1.gpa, packKey(rel, src, tgt));
    }

    /// The comparison that started at `start` failed, and with it what the
    /// later pairs rest on.
    pub fn dropProvisional(self: *TwoLevelCache, start: usize) void {
        if (start >= self.provisional.items.len) return;
        for (self.provisional.items[start..]) |key| _ = self.active_pending.remove(key);
        self.provisional.shrinkRetainingCapacity(start);
    }

    /// The outermost comparison, which started at `start`, succeeded, so every
    /// pair that rests on it holds.
    pub fn commitProvisional(self: *TwoLevelCache, start: usize) !void {
        defer self.dropProvisional(start);
        if (start >= self.provisional.items.len) return;
        for (self.provisional.items[start..]) |key| try self.l1.insert(key, .yes);
    }

    /// Drop every finished answer, after a type it may rest on changed shape.
    /// Relations still being computed keep their cycle markers.
    pub fn forgetResults(self: *TwoLevelCache) void {
        self.dropProvisional(0);
        self.l1.table.clearRetainingCapacity();
        self.l1.ring_head = 0;
        self.l1.ring_len = 0;
        self.l2.mu.lock();
        defer self.l2.mu.unlock();
        self.l2.table.clearRetainingCapacity();
        self.l2.ring_head = 0;
        self.l2.ring_len = 0;
    }

    pub fn clear(self: *TwoLevelCache) void {
        self.active_pending.clearRetainingCapacity();
        self.provisional.clearRetainingCapacity();
        self.l1.clear();
        self.l2.clear();
        self.promotion_counter = 0;
    }

    /// Total entries across L1 and L2. Used by tests and diagnostics.
    /// Note: L1 ⊂ L2 is *not* guaranteed (entries can be evicted from
    /// either independently), so this is an upper bound on uniques.
    pub fn count(self: *TwoLevelCache) u32 {
        return self.l1.count() + self.l2.count() + self.active_pending.count();
    }
};

/// Backwards-compatible alias. The old single-level `RelationCache`
/// is now a two-level cache transparently — single-Engine consumers
/// see no behavioural change beyond cache eviction at large sizes.
pub const RelationCache = TwoLevelCache;

/// The type parameter `Awaited` infers, in every checker.
pub const awaited_parameter_name = "__home_awaited";

/// Relation engine. Wraps the interner + cache and exposes the
/// `assignable`, `subtype`, `identity`, `comparable` queries.
pub const Engine = struct {
    gpa: std.mem.Allocator,
    interner: *Interner,
    cache: RelationCache,
    /// Exact in-flight identity pairs must survive ordinary cache eviction.
    /// A repeated pair closes a structural cycle, subject to the remaining
    /// members of the enclosing comparison still matching.
    identity_active: std.AutoHashMapUnmanaged(u64, void) = .empty,
    identity_cycle_events: u64 = 0,
    /// Type expansion belongs to the checker, which also owns callable and
    /// declaration metadata. Relations request the same cached surface used by
    /// property/indexed-access consumers rather than an erased second copy.
    type_resolver: ?struct {
        context: *anyopaque,
        resolve: *const fn (*anyopaque, TypeId) anyerror!TypeId,
    } = null,
    /// Checked-source substitution belongs to the owner of callable and
    /// declaration metadata, just like expansion of generic references.
    type_substitution: ?struct {
        context: *anyopaque,
        substitute: *const fn (*anyopaque, TypeId, []const TpPair) anyerror!TypeId,
    } = null,
    /// Declaration-owned predicates and generic parameter provenance cannot
    /// be recovered from an instantiated signature's structural payload.
    signature_metadata: ?struct {
        context: *anyopaque,
        predicate: *const fn (*anyopaque, TypeId) ?SignaturePredicate,
        callback_parameter_eligible: *const fn (*anyopaque, TypeId, usize, TypeId) bool,
        minimum_arguments: ?*const fn (*anyopaque, TypeId) ?usize = null,
        type_parameters: ?*const fn (*anyopaque, TypeId) []const TypeId = null,
        retain_transformed: ?*const fn (*anyopaque, std.mem.Allocator, TypeId, SignatureSemantics) error{OutOfMemory}!void = null,
    } = null,
    tp_definitions: std.StringHashMapUnmanaged(TypeId) = .empty,
    tp_instances: std.AutoHashMapUnmanaged(TypeId, TypeId) = .empty,
    tp_expanding: std.AutoHashMapUnmanaged(TypeId, void) = .empty,
    tp_deferral_events: u64 = 0,
    generic_instance_origins: ?*const std.AutoHashMapUnmanaged(TypeId, TypeId) = null,
    /// Base constraint of a deferred indexed access `T[K]`: the same access
    /// read on the constraint of `T`. Property lookup belongs to the
    /// checker, which supplies it. Null when no constraint is known.
    indexed_access_constraint: ?struct {
        context: *anyopaque,
        resolve: *const fn (*anyopaque, TypeId) anyerror!?TypeId,
    } = null,
    /// Writing constraint for an indexed-access target `T[K]`. TypeScript
    /// relates a source to this constraint only after the checker proves that
    /// the base object and index are no longer generic. Keeping that proof in
    /// the checker lets the relation core stay independent of declaration and
    /// mapped-type metadata.
    indexed_access_write_constraint: ?struct {
        context: *anyopaque,
        resolve: *const fn (*anyopaque, TypeId) anyerror!?TypeId,
    } = null,
    /// `this` in the members of a class or interface means the type that is
    /// related, not the declaring type: `bind` returns `member` of `container`
    /// with that `this` replaced by `receiver`, and `owns` tells whether any
    /// member of `container` mentions it. Mirrors `getTypeWithThisArgument`.
    receiver_binding: ?struct {
        context: *anyopaque,
        bind: *const fn (*anyopaque, member: TypeId, container: TypeId, receiver: TypeId) anyerror!TypeId,
        owns: *const fn (*anyopaque, container: TypeId) anyerror!bool,
    } = null,
    /// The union of an enum's member literal types for its nominal type.
    /// tsc's enum type is that union, so a `kind: MyEnum` discriminant
    /// splits into one combination per member.
    enum_member_union: ?struct {
        context: *anyopaque,
        resolve: *const fn (*anyopaque, TypeId) anyerror!?TypeId,
    } = null,
    /// Apparent prototype object type for primitive sources (`string`, `number`,
    /// `boolean`, `symbol`, `bigint`) supplied by the checker so structural
    /// assignability checks member types rather than only member names.
    primitive_apparent_type: ?struct {
        context: *anyopaque,
        resolve: *const fn (*anyopaque, TypeId) anyerror!?TypeId,
    } = null,
    /// Whether two types are the same global interface, one of them as a
    /// single library file declares it.
    same_global_interface: ?struct {
        context: *anyopaque,
        matches: *const fn (*anyopaque, TypeId, TypeId) bool,
    } = null,
    /// The global `Function` interface, supplied by the checker. A function has
    /// its members, and assigns to it whatever the parameters are.
    function_interface: ?struct {
        context: *anyopaque,
        matches: *const fn (*anyopaque, TypeId) bool,
        resolve: *const fn (*anyopaque) anyerror!?TypeId,
    } = null,
    /// When true, function-type parameters are checked
    /// contravariantly (sound — matches `strictFunctionTypes`).
    /// When false (TS default for method declarations), parameters
    /// are checked bivariantly: source `(p: T) => R` assigns to
    /// target `(p: U) => R` iff `T` and `U` are mutually assignable.
    strict_function_types: bool = false,
    /// `strictNullChecks`. When false (tsc default), `null` and
    /// `undefined` are assignable to every target except `never`.
    strict_null_checks: bool = false,
    exact_optional_property_types: bool = false,
    /// Opt-in Home sound mode (#784): forbids `readonly` -> mutable aliasing,
    /// method parameter bivariance, and mutable array covariance.
    sound_mode: bool = false,
    sound_violation: SoundViolation = .none,
    sound_violations: std.AutoHashMapUnmanaged(u64, SoundViolation) = .empty,
    /// Interfaces/classes cannot acquire an implicit dictionary indexer.
    implicit_index_excluded_types: ?*const std.AutoHashMapUnmanaged(TypeId, void) = null,
    /// Optional string-interner reference. When set, structural
    /// assignability uses property-name bytes for special-case
    /// handling (e.g. resolving numeric "0", "1", … keys via the
    /// source's number-key indexer for tuple-vs-array comparisons).
    string_interner: ?*const string_interner.Interner = null,
    cached_length_id: ?types.StringId = null,
    cached_length_interner: ?*const string_interner.Interner = null,
    /// Optional rest-signatures set. When a signature TypeId is in
    /// this set, the relation engine treats its last parameter as a
    /// rest param. When that rest param's type is a tuple (or a
    /// tuple after substitution), the engine expands its element
    /// types into positional params before comparing, which lets
    /// `(...args: [number, string]) => R` accept `(a: number, b: string) => R`
    /// (and the converse, under variance rules). Set by the checker
    /// to a reference of `Checker.rest_signatures` so the engine sees
    /// real-time updates.
    rest_signatures: ?*const std.AutoHashMapUnmanaged(TypeId, void) = null,
    /// The checker's arrays. A `ReadonlyArray<T>` is kept like an
    /// `ArrayLike<T>`, by its `length` and its index, and only this tells
    /// them apart.
    array_types: ?*const std.AutoHashMapUnmanaged(TypeId, void) = null,
    /// `ThisType<T>` markers registered by the checker. tsc declares
    /// `interface ThisType<T> {}`, so a marker imposes no structural
    /// obligation: `PropertyDescriptor & ThisType<any>` accepts exactly what
    /// `PropertyDescriptor` accepts. Set to a reference of
    /// `Checker.this_type_markers` so the engine sees real-time updates.
    this_type_markers: ?*const std.AutoHashMapUnmanaged(TypeId, TypeId) = null,
    /// Apparent uppercase `Object` instance types registered by the
    /// checker. Values inherit this surface implicitly: absent target
    /// members are supplied by Object.prototype, while explicit source
    /// members must still be compatible with the inherited declaration.
    upper_object_targets: std.AutoHashMapUnmanaged(TypeId, void) = .empty,
    /// The `PromiseLike<infer V>` that every unresolved `Awaited<T>` tests.
    awaited_pattern: TypeId = types.Primitive.none,
    /// Current nesting depth of `computeAssignable`. Recursive generic
    /// aliases such as `type Foo<T> = T | { x: Foo<T> }` can produce a
    /// fresh `TypeId` at each instantiation level, so the
    /// pending-result cycle cache (keyed on `(rel, src, tgt)`) never
    /// fires and the structural walk could recurse without bound.
    /// Mirrors tsc's `sourceStack`/`targetStack == 100 ⇒ overflow`
    /// guard (relater.go `recursiveTypeRelatedTo`): once we exceed the
    /// limit we treat the in-flight comparison as related (optimistic,
    /// same as a detected cycle) rather than overflowing the stack.
    relate_depth: u32 = 0,
    relate_cycle_events: u64 = 0,
    active_relation: Relation = .assignable,
    relation_stack_depth_overflowed: bool = false,
    source_stack: std.ArrayListUnmanaged(TypeId) = .empty,
    target_stack: std.ArrayListUnmanaged(TypeId) = .empty,
    /// Recursion identity of the generic reference a relation surface was
    /// resolved from, so `isDeeplyNestedType` still sees `Option<...>`
    /// after `resolveRelationSurface` replaced it with an object.
    surface_origins: std.AutoHashMapUnmanaged(TypeId, u64) = .empty,
    identity_depth: u32 = 0,
    identity_source_stack: std.ArrayListUnmanaged(TypeId) = .empty,
    identity_target_stack: std.ArrayListUnmanaged(TypeId) = .empty,

    pub const SoundViolation = enum {
        none,
        readonly_to_mutable,
        unsound_variance,
    };

    pub fn init(gpa: std.mem.Allocator, ti: *Interner) !Engine {
        return .{
            .gpa = gpa,
            .interner = ti,
            .cache = try RelationCache.initLocal(gpa),
        };
    }

    pub fn clearCache(self: *Engine) void {
        self.cache.clear();
        self.sound_violation = .none;
        self.sound_violations.clearRetainingCapacity();
    }

    pub fn setStrictFunctionTypes(self: *Engine, on: bool) void {
        if (self.strict_function_types == on) return;
        self.strict_function_types = on;
        self.clearCache();
    }

    pub fn setStrictNullChecks(self: *Engine, on: bool) void {
        if (self.strict_null_checks == on) return;
        self.strict_null_checks = on;
        self.clearCache();
    }

    pub fn setExactOptionalPropertyTypes(self: *Engine, on: bool) void {
        if (self.exact_optional_property_types == on) return;
        self.exact_optional_property_types = on;
        self.clearCache();
    }

    pub fn setSoundMode(self: *Engine, on: bool) void {
        const changed = self.sound_mode != on;
        self.sound_mode = on;
        if (changed) {
            self.clearCache();
        } else {
            self.sound_violation = .none;
            self.sound_violations.clearRetainingCapacity();
        }
    }

    pub fn consumeSoundViolation(self: *Engine) SoundViolation {
        const v = self.sound_violation;
        self.sound_violation = .none;
        return v;
    }

    pub fn setStringInterner(self: *Engine, si: *const string_interner.Interner) void {
        self.string_interner = si;
    }

    pub fn setRestSignatures(self: *Engine, rs: *const std.AutoHashMapUnmanaged(TypeId, void)) void {
        self.rest_signatures = rs;
    }

    pub fn setThisTypeMarkers(self: *Engine, markers: *const std.AutoHashMapUnmanaged(TypeId, TypeId)) void {
        self.this_type_markers = markers;
    }

    fn isThisTypeMarker(self: *const Engine, t: TypeId) bool {
        const markers = self.this_type_markers orelse return false;
        return markers.contains(t);
    }

    pub fn registerUpperObjectTarget(self: *Engine, t: TypeId) !void {
        try self.upper_object_targets.put(self.gpa, t, {});
    }

    pub fn clearRelationStackDepthOverflow(self: *Engine) void {
        self.relation_stack_depth_overflowed = false;
    }

    pub fn consumeRelationStackDepthOverflow(self: *Engine) bool {
        const overflowed = self.relation_stack_depth_overflowed;
        self.relation_stack_depth_overflowed = false;
        return overflowed;
    }

    /// §4.A.X TS 4.0 — when `sig`'s last param is a tuple (or a
    /// tuple-shaped object type) and the signature is marked as a
    /// rest signature, return the expanded param list (positional
    /// fixed params + tuple element types). Returns `null` if no
    /// expansion applies.
    fn expandRestTupleParams(
        self: *Engine,
        sig: TypeId,
        params: []const TypeId,
        out: *std.ArrayListUnmanaged(TypeId),
    ) anyerror!bool {
        const rs = self.rest_signatures orelse return false;
        if (!rs.contains(sig)) return false;
        if (params.len == 0) return false;
        const rest_t = params[params.len - 1];
        if (rest_t >= self.pool().typeCount()) return false;
        if (!self.pool().flagsOf(rest_t).is_object_type) return false;
        // Detect tuple shape by walking members and finding `length`
        // (number-literal-typed) + positional `"0"`, `"1"`, … by
        // name-string comparison through the string interner.
        const si = self.string_interner orelse return false;
        const members = self.interner.objectMembers(rest_t);
        var elem_count: ?usize = null;
        for (members) |m| {
            const name = si.get(m.name);
            if (std.mem.eql(u8, name, "length")) {
                const lit = self.interner.literalOfOrNull(m.type) orelse return false;
                switch (lit) {
                    .number_lit => |bits| {
                        const fv: f64 = @bitCast(bits);
                        if (fv < 0 or fv != @floor(fv) or fv > 1024) return false;
                        elem_count = @intFromFloat(fv);
                    },
                    else => return false,
                }
                break;
            }
        }
        const n = elem_count orelse return false;
        try out.appendSlice(self.gpa, params[0 .. params.len - 1]);
        var nbuf: [12]u8 = undefined;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const want = std.fmt.bufPrint(&nbuf, "{d}", .{i}) catch return false;
            var found: ?TypeId = null;
            for (members) |m| {
                const name = si.get(m.name);
                if (std.mem.eql(u8, name, want)) {
                    found = m.type;
                    break;
                }
            }
            try out.append(self.gpa, found orelse return false);
        }
        return true;
    }

    fn restArrayElementParam(self: *Engine, sig: TypeId, params: []const TypeId, index: usize, param: TypeId) TypeId {
        const rs = self.rest_signatures orelse return param;
        if (!rs.contains(sig) or params.len == 0 or index + 1 != params.len) return param;
        if (param >= self.pool().typeCount()) return param;
        const elem = self.interner.objectNumberIndex(param);
        return if (elem != Primitive.none) elem else param;
    }

    const SignatureParamPosition = struct {
        ty: TypeId,
        physical_index: usize,
    };

    fn signatureParamAtComparePosition(
        self: *Engine,
        sig: TypeId,
        params: []const TypeId,
        index: usize,
        rest_tuple_expanded: bool,
    ) ?SignatureParamPosition {
        if (index < params.len) return .{ .ty = params[index], .physical_index = index };
        if (rest_tuple_expanded or params.len == 0) return null;
        const rs = self.rest_signatures orelse return null;
        if (!rs.contains(sig)) return null;
        return .{ .ty = params[params.len - 1], .physical_index = params.len - 1 };
    }

    fn typeContainsTypeParameter(self: *Engine, t: TypeId) bool {
        var visited: [64]TypeId = undefined;
        var visited_len: usize = 0;
        return self.typeContainsTypeParameterWalk(t, &visited, &visited_len, 0);
    }

    fn typeContainsTypeParameterWalk(
        self: *Engine,
        t: TypeId,
        visited: *[64]TypeId,
        visited_len: *usize,
        depth: u8,
    ) bool {
        if (depth >= 32 or t >= self.pool().typeCount()) return false;
        const flags = self.pool().flagsOf(t);
        if (flags.is_union) {
            for (self.interner.unionMembers(t)) |member| {
                if (self.typeContainsTypeParameterWalk(member, visited, visited_len, depth + 1)) return true;
            }
            return false;
        }
        if (flags.is_intersection) {
            for (self.interner.intersectionMembers(t)) |member| {
                if (self.typeContainsTypeParameterWalk(member, visited, visited_len, depth + 1)) return true;
            }
            return false;
        }
        if (flags.is_type_parameter) return true;
        for (visited[0..visited_len.*]) |seen| {
            if (seen == t) return false;
        }
        if (visited_len.* < visited.len) {
            visited[visited_len.*] = t;
            visited_len.* += 1;
        }
        if (flags.is_object_type) {
            for (self.interner.objectMembers(t)) |member| {
                if (self.typeContainsTypeParameterWalk(member.type, visited, visited_len, depth + 1)) return true;
            }
            const str_idx = self.interner.objectStringIndex(t);
            const num_idx = self.interner.objectNumberIndex(t);
            const sym_idx = self.interner.objectSymbolIndex(t);
            return (str_idx != Primitive.none and self.typeContainsTypeParameterWalk(str_idx, visited, visited_len, depth + 1)) or
                (num_idx != Primitive.none and self.typeContainsTypeParameterWalk(num_idx, visited, visited_len, depth + 1)) or
                (sym_idx != Primitive.none and self.typeContainsTypeParameterWalk(sym_idx, visited, visited_len, depth + 1));
        }
        if (flags.is_signature) {
            for (self.interner.signatureParams(t)) |param| {
                if (self.typeContainsTypeParameterWalk(param, visited, visited_len, depth + 1)) return true;
            }
            if (self.interner.signatureReturn(t)) |ret| {
                return self.typeContainsTypeParameterWalk(ret, visited, visited_len, depth + 1);
            }
            return false;
        }
        if (flags.is_tuple) {
            const pi = self.pool().payloadOf(t);
            if (pi < self.pool().tuple_payloads.items.len) {
                const tp = self.pool().tuple_payloads.items[pi];
                const elems = self.pool().tuple_element_pool.items[tp.elements_start .. tp.elements_start + tp.elements_len];
                for (elems) |el| {
                    if (self.typeContainsTypeParameterWalk(el.type, visited, visited_len, depth + 1)) return true;
                }
            }
            return false;
        }
        if (flags.is_conditional) {
            if (self.interner.conditionalPayloadOrNull(t)) |c| {
                return self.typeContainsTypeParameterWalk(c.check_type, visited, visited_len, depth + 1) or
                    self.typeContainsTypeParameterWalk(c.extends_type, visited, visited_len, depth + 1) or
                    self.typeContainsTypeParameterWalk(c.true_branch, visited, visited_len, depth + 1) or
                    self.typeContainsTypeParameterWalk(c.false_branch, visited, visited_len, depth + 1);
            }
            return false;
        }
        if (flags.is_mapped) {
            if (self.interner.mappedPayloadOrNull(t)) |m| {
                return self.typeContainsTypeParameterWalk(m.constraint, visited, visited_len, depth + 1) or
                    self.typeContainsTypeParameterWalk(m.template, visited, visited_len, depth + 1) or
                    (m.name_type != Primitive.none and self.typeContainsTypeParameterWalk(m.name_type, visited, visited_len, depth + 1));
            }
            return false;
        }
        if (flags.is_keyof) {
            const pi = self.pool().payloadOf(t);
            if (pi < self.pool().keyof_payloads.items.len) {
                return self.typeContainsTypeParameterWalk(self.pool().keyof_payloads.items[pi].operand, visited, visited_len, depth + 1);
            }
            return false;
        }
        if (flags.is_indexed_access) {
            const pi = self.pool().payloadOf(t);
            if (pi < self.pool().indexed_access_payloads.items.len) {
                const ia = self.pool().indexed_access_payloads.items[pi];
                return self.typeContainsTypeParameterWalk(ia.object, visited, visited_len, depth + 1) or
                    self.typeContainsTypeParameterWalk(ia.index, visited, visited_len, depth + 1);
            }
            return false;
        }
        if (flags.is_template_literal) {
            for (self.interner.templateLiteralTypes(t)) |part| {
                if (self.typeContainsTypeParameterWalk(part, visited, visited_len, depth + 1)) return true;
            }
            return false;
        }
        if (flags.is_string_mapping) {
            return self.typeContainsTypeParameterWalk(self.interner.stringMappingPayload(t).inner, visited, visited_len, depth + 1);
        }
        if (flags.is_instantiation) {
            const pi = self.pool().payloadOf(t);
            if (pi < self.pool().instantiation_payloads.items.len) {
                const inst = self.pool().instantiation_payloads.items[pi];
                if (self.typeContainsTypeParameterWalk(inst.origin, visited, visited_len, depth + 1)) return true;
                const args = self.pool().type_arg_pool.items[inst.args_start .. inst.args_start + inst.args_len];
                for (args) |arg| {
                    if (self.typeContainsTypeParameterWalk(arg, visited, visited_len, depth + 1)) return true;
                }
            }
            return false;
        }
        return false;
    }

    pub fn deinit(self: *Engine) void {
        var keys = self.tp_definitions.keyIterator();
        while (keys.next()) |key| self.gpa.free(key.*);
        self.tp_definitions.deinit(self.gpa);
        self.tp_instances.deinit(self.gpa);
        self.tp_expanding.deinit(self.gpa);
        self.cache.deinit();
        self.identity_active.deinit(self.gpa);
        self.upper_object_targets.deinit(self.gpa);
        self.source_stack.deinit(self.gpa);
        self.surface_origins.deinit(self.gpa);
        self.target_stack.deinit(self.gpa);
        self.identity_source_stack.deinit(self.gpa);
        self.identity_target_stack.deinit(self.gpa);
        self.sound_violations.deinit(self.gpa);
    }

    fn pool(self: *const Engine) *const Pool {
        return &self.interner.pool;
    }

    /// True if `a` and `b` are structurally identical.
    pub fn isIdenticalTo(self: *Engine, a: TypeId, b: TypeId) anyerror!bool {
        if (a == b) return true; // interner identity short-circuit
        const raw_key = (@as(u64, a) << 32) | @as(u64, b);
        if (self.identity_active.contains(raw_key)) {
            self.identity_cycle_events +%= 1;
            return true;
        }
        if (self.identity_depth >= max_identity_depth or self.isDeeplyNestedIdentityPair(a, b)) {
            self.identity_cycle_events +%= 1;
            return true;
        }
        switch (self.cache.lookup(.identity, a, b)) {
            .yes => return true,
            .no => return false,
            .pending, .miss => {},
        }
        self.identity_depth += 1;
        defer self.identity_depth -= 1;
        const left = try self.resolveRelationSurface(a);
        const right = try self.resolveRelationSurface(b);
        if (left != a) try self.recordSurfaceOrigin(a, left);
        if (right != b) try self.recordSurfaceOrigin(b, right);
        if (left != a or right != b) {
            if (left != a) try self.recordSurfaceOrigin(a, left);
            if (right != b) try self.recordSurfaceOrigin(b, right);
            try self.identity_active.put(self.gpa, raw_key, {});
            defer _ = self.identity_active.remove(raw_key);
            try self.identity_source_stack.append(self.gpa, a);
            defer _ = self.identity_source_stack.pop();
            try self.identity_target_stack.append(self.gpa, b);
            defer _ = self.identity_target_stack.pop();
            return self.isIdenticalTo(left, right);
        }
        const outermost = self.identity_active.count() == 0;
        const cycles_before = self.identity_cycle_events;
        try self.identity_active.put(self.gpa, raw_key, {});
        defer _ = self.identity_active.remove(raw_key);
        try self.identity_source_stack.append(self.gpa, a);
        defer _ = self.identity_source_stack.pop();
        try self.identity_target_stack.append(self.gpa, b);
        defer _ = self.identity_target_stack.pop();
        const result = try self.computeIdentity(a, b);
        // A nested success may depend on an active ancestor that subsequently
        // fails. Publish cycle-dependent successes only after the enclosing
        // comparison closes; concrete mismatches and acyclic successes are
        // independent of that provisional cycle edge.
        if (outermost or !result or cycles_before == self.identity_cycle_events)
            try self.cache.put(.identity, a, b, if (result) .yes else .no);
        return result;
    }

    fn computeIdentity(self: *Engine, a: TypeId, b: TypeId) anyerror!bool {
        if (a == b) return true;
        const fa = self.pool().flagsOf(a);
        const fb = self.pool().flagsOf(b);
        // Different "kind" implies non-identical.
        const fa_bits: u32 = @bitCast(fa);
        const fb_bits: u32 = @bitCast(fb);
        if (fa_bits != fb_bits) return false;

        // Member IDs can differ for structurally identical declaration-scoped
        // signatures. Compare unions and intersections as semantic member sets.
        if (fa.is_union) return self.identityMemberSets(self.interner.unionMembers(a), self.interner.unionMembers(b));
        if (fa.is_intersection) return self.identityMemberSets(self.interner.intersectionMembers(a), self.interner.intersectionMembers(b));
        // Signatures are declaration-scoped and therefore receive distinct
        // TypeIds even when their call surfaces are identical. Conditional
        // types compare their `extends` patterns by identity, so separately
        // instantiated function patterns such as
        // `(...args: infer P) => infer R` must compare structurally.
        if (fa.is_signature and self.interner.isSignature(a) and self.interner.isSignature(b)) {
            const a_payload = self.pool().signature_payloads.items[self.pool().payloadOf(a)];
            const b_payload = self.pool().signature_payloads.items[self.pool().payloadOf(b)];
            if (a_payload.is_construct != b_payload.is_construct or
                a_payload.is_abstract_construct != b_payload.is_abstract_construct or
                a_payload.has_this_type != b_payload.has_this_type)
            {
                return false;
            }
            const a_rest = self.rest_signatures != null and self.rest_signatures.?.contains(a);
            const b_rest = self.rest_signatures != null and self.rest_signatures.?.contains(b);
            if (a_rest != b_rest) return false;

            const a_params = try self.gpa.dupe(TypeId, self.interner.signatureParams(a));
            defer self.gpa.free(a_params);
            const b_params = try self.gpa.dupe(TypeId, self.interner.signatureParams(b));
            defer self.gpa.free(b_params);
            if (a_params.len != b_params.len) return false;
            var a_min_args = a_params.len;
            var b_min_args = b_params.len;
            var a_generics: []const TypeId = self.pool().type_arg_pool.items[a_payload.type_params_start..][0..a_payload.type_params_len];
            var b_generics: []const TypeId = self.pool().type_arg_pool.items[b_payload.type_params_start..][0..b_payload.type_params_len];
            if (self.signature_metadata) |owner| {
                if (owner.minimum_arguments) |minimum| {
                    a_min_args = minimum(owner.context, a) orelse a_min_args;
                    b_min_args = minimum(owner.context, b) orelse b_min_args;
                }
                if (owner.type_parameters) |parameters| {
                    a_generics = parameters(owner.context, a);
                    b_generics = parameters(owner.context, b);
                }
            }
            if (a_min_args != b_min_args or a_generics.len != b_generics.len) return false;
            // Declaration parameter names are alpha-equivalent. Relate the
            // right signature in the left signature's parameter keyspace.
            const parameter_map = try self.gpa.alloc(TpPair, b_generics.len);
            defer self.gpa.free(parameter_map);
            for (a_generics, b_generics, parameter_map) |a_generic, b_generic, *pair| {
                pair.* = .{ .from = b_generic, .to = a_generic };
            }
            for (parameter_map) |pair| {
                const a_constraint = self.typeParameterConstraint(pair.to);
                const b_constraint = self.typeParameterConstraint(pair.from);
                if ((a_constraint == null) != (b_constraint == null)) return false;
                if (a_constraint) |constraint| {
                    if (!try self.isIdenticalTo(constraint, try self.substituteTpDeep(b_constraint.?, parameter_map))) return false;
                }
            }
            for (a_params, b_params) |a_param, b_param| {
                if (!try self.isIdenticalTo(a_param, try self.substituteTpDeep(b_param, parameter_map))) return false;
            }
            if (!try self.isIdenticalTo(a_payload.return_type, try self.substituteTpDeep(b_payload.return_type, parameter_map))) return false;
            if (a_payload.has_this_type and !try self.isIdenticalTo(a_payload.this_type, try self.substituteTpDeep(b_payload.this_type, parameter_map))) return false;
            if (self.signature_metadata) |owner| {
                const a_predicate = owner.predicate(owner.context, a);
                const b_predicate = owner.predicate(owner.context, b);
                if ((a_predicate == null) != (b_predicate == null)) return false;
                if (a_predicate) |predicate| {
                    if (predicate.param_index != b_predicate.?.param_index or predicate.is_asserts != b_predicate.?.is_asserts) return false;
                    if (!try self.isIdenticalTo(predicate.target_type, try self.substituteTpDeep(b_predicate.?.target_type, parameter_map))) return false;
                }
            }
            return true;
        }
        // Object types: structurally identical iff they have the
        // same members with the same names + types. Members are
        // stored in source declaration order (not sorted), so we
        // compare order-independently via name lookup.
        if (fa.is_object_type) {
            const raw_am = self.interner.objectMembers(a);
            const raw_bm = self.interner.objectMembers(b);
            if (raw_am.len != raw_bm.len) return false;
            var am_local: [16]types.ObjectMember = undefined;
            const am_alloc = if (raw_am.len > am_local.len) try self.gpa.alloc(types.ObjectMember, raw_am.len) else null;
            defer if (am_alloc) |owned| self.gpa.free(owned);
            const am = am_alloc orelse am_local[0..raw_am.len];
            @memcpy(am, raw_am);
            var bm_local: [16]types.ObjectMember = undefined;
            const bm_alloc = if (raw_bm.len > bm_local.len) try self.gpa.alloc(types.ObjectMember, raw_bm.len) else null;
            defer if (bm_alloc) |owned| self.gpa.free(owned);
            const bm = bm_alloc orelse bm_local[0..raw_bm.len];
            @memcpy(bm, raw_bm);
            var bm_matched_local: [16]bool = @splat(false);
            const bm_matched_alloc = if (bm.len > bm_matched_local.len) try self.gpa.alloc(bool, bm.len) else null;
            defer if (bm_matched_alloc) |owned| self.gpa.free(owned);
            const bm_matched = bm_matched_alloc orelse bm_matched_local[0..bm.len];
            @memset(bm_matched, false);
            // For large objects (>16 members), build an O(N) StringId -> unique index
            // lookup table so member identity comparison runs in O(N) instead of O(N^2).
            const MULTI_SENTINEL: usize = std.math.maxInt(usize);
            var bm_index_map: std.AutoHashMapUnmanaged(types.StringId, usize) = .empty;
            defer bm_index_map.deinit(self.gpa);
            const use_bm_map = bm.len > 16 and membersHaveOnlyNamedKeys(bm);
            if (use_bm_map) {
                try bm_index_map.ensureTotalCapacity(self.gpa, @intCast(bm.len));
                for (bm, 0..) |y, yi| {
                    const gop = bm_index_map.getOrPutAssumeCapacity(y.name);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = yi;
                    } else {
                        gop.value_ptr.* = MULTI_SENTINEL;
                    }
                }
            }
            for (am) |x| {
                var matched = false;
                if (use_bm_map) {
                    const mapped = bm_index_map.get(x.name) orelse return false;
                    if (mapped != MULTI_SENTINEL) {
                        const y = bm[mapped];
                        if (!bm_matched[mapped] and
                            memberKeysEqual(x, y) and
                            x.is_optional == y.is_optional and
                            x.is_readonly == y.is_readonly and
                            memberOriginsCompatible(x, y) and
                            try self.isIdenticalTo(x.type, y.type))
                        {
                            bm_matched[mapped] = true;
                            matched = true;
                        }
                    } else {
                        for (bm, 0..) |y, yi| {
                            if (bm_matched[yi]) continue;
                            if (!memberKeysEqual(x, y)) continue;
                            if (x.is_optional != y.is_optional) continue;
                            if (x.is_readonly != y.is_readonly) continue;
                            if (!memberOriginsCompatible(x, y)) continue;
                            if (!try self.isIdenticalTo(x.type, y.type)) continue;
                            bm_matched[yi] = true;
                            matched = true;
                            break;
                        }
                    }
                } else {
                    for (bm, 0..) |y, yi| {
                        if (bm_matched[yi]) continue;
                        if (!memberKeysEqual(x, y)) continue;
                        if (x.is_optional != y.is_optional) continue;
                        if (x.is_readonly != y.is_readonly) continue;
                        if (!memberOriginsCompatible(x, y)) continue;
                        if (!try self.isIdenticalTo(x.type, y.type)) continue;
                        bm_matched[yi] = true;
                        matched = true;
                        break;
                    }
                }
                if (!matched) return false;
            }
            const index_pairs = [_]struct { left: TypeId, right: TypeId }{
                .{ .left = self.interner.objectStringIndex(a), .right = self.interner.objectStringIndex(b) },
                .{ .left = self.interner.objectNumberIndex(a), .right = self.interner.objectNumberIndex(b) },
                .{ .left = self.interner.objectSymbolIndex(a), .right = self.interner.objectSymbolIndex(b) },
            };
            for (index_pairs) |pair| {
                if (pair.left == pair.right) continue;
                if (pair.left == Primitive.none or pair.right == Primitive.none) return false;
                if (!try self.isIdenticalTo(pair.left, pair.right)) return false;
            }
            return true;
        }
        if (fa.is_tuple) {
            const pa_idx = self.pool().payloadOf(a);
            const pb_idx = self.pool().payloadOf(b);
            if (pa_idx >= self.pool().tuple_payloads.items.len or pb_idx >= self.pool().tuple_payloads.items.len) return false;
            const pa = self.pool().tuple_payloads.items[pa_idx];
            const pb = self.pool().tuple_payloads.items[pb_idx];
            if (pa.elements_len != pb.elements_len) return false;
            const raw_ea = self.pool().tuple_element_pool.items[pa.elements_start..][0..pa.elements_len];
            const raw_eb = self.pool().tuple_element_pool.items[pb.elements_start..][0..pb.elements_len];
            var ea_local: [16]types.TupleElement = undefined;
            const ea_alloc = if (raw_ea.len > ea_local.len) try self.gpa.alloc(types.TupleElement, raw_ea.len) else null;
            defer if (ea_alloc) |owned| self.gpa.free(owned);
            const ea = ea_alloc orelse ea_local[0..raw_ea.len];
            @memcpy(ea, raw_ea);
            var eb_local: [16]types.TupleElement = undefined;
            const eb_alloc = if (raw_eb.len > eb_local.len) try self.gpa.alloc(types.TupleElement, raw_eb.len) else null;
            defer if (eb_alloc) |owned| self.gpa.free(owned);
            const eb = eb_alloc orelse eb_local[0..raw_eb.len];
            @memcpy(eb, raw_eb);
            for (ea, eb) |left_el, right_el| {
                if (left_el.is_optional != right_el.is_optional or left_el.is_rest != right_el.is_rest) return false;
                if (!try self.isIdenticalTo(left_el.type, right_el.type)) return false;
            }
            return true;
        }
        if (fa.is_conditional) {
            const ca = self.interner.conditionalPayloadOrNull(a) orelse return false;
            const cb = self.interner.conditionalPayloadOrNull(b) orelse return false;
            if (ca.is_distributive != cb.is_distributive) return false;
            if (!try self.isIdenticalTo(ca.check_type, cb.check_type)) return false;
            if (!try self.isIdenticalTo(ca.extends_type, cb.extends_type)) return false;
            if (!try self.isIdenticalTo(ca.true_branch, cb.true_branch)) return false;
            return self.isIdenticalTo(ca.false_branch, cb.false_branch);
        }
        if (fa.is_mapped) {
            const ma = self.interner.mappedPayloadOrNull(a) orelse return false;
            const mb = self.interner.mappedPayloadOrNull(b) orelse return false;
            if (ma.readonly != mb.readonly or ma.optional != mb.optional) return false;
            if (!try self.isIdenticalTo(ma.constraint, mb.constraint)) return false;
            const key_a = if (ma.key_parameter != Primitive.none) ma.key_parameter else self.mappedTemplateKeyParameter(ma.template, 0) orelse Primitive.none;
            const key_b = if (mb.key_parameter != Primitive.none) mb.key_parameter else self.mappedTemplateKeyParameter(mb.template, 0) orelse Primitive.none;
            const mapped_b_template = if (key_a != Primitive.none and key_b != Primitive.none and key_a != key_b)
                try self.substituteTpDeep(mb.template, &.{.{ .from = key_b, .to = key_a }})
            else
                mb.template;
            if (!try self.isIdenticalTo(ma.template, mapped_b_template)) return false;
            if (ma.name_type == Primitive.none or mb.name_type == Primitive.none) return ma.name_type == mb.name_type;
            const mapped_b_name = if (key_a != Primitive.none and key_b != Primitive.none and key_a != key_b)
                try self.substituteTpDeep(mb.name_type, &.{.{ .from = key_b, .to = key_a }})
            else
                mb.name_type;
            return self.isIdenticalTo(ma.name_type, mapped_b_name);
        }
        if (fa.is_indexed_access) {
            const ia = self.interner.indexedAccessPayloadOrNull(a) orelse return false;
            const ib = self.interner.indexedAccessPayloadOrNull(b) orelse return false;
            if (!try self.isIdenticalTo(ia.object, ib.object)) return false;
            return self.isIdenticalTo(ia.index, ib.index);
        }
        if (fa.is_keyof) {
            const ka = self.interner.keyofPayloadOrNull(a) orelse return false;
            const kb = self.interner.keyofPayloadOrNull(b) orelse return false;
            return self.isIdenticalTo(ka.operand, kb.operand);
        }
        if (fa.is_template_literal) {
            const ta = self.interner.templateLiteralPayloadOrNull(a) orelse return false;
            const tb = self.interner.templateLiteralPayloadOrNull(b) orelse return false;
            if (ta.texts_len != tb.texts_len or ta.types_len != tb.types_len) return false;
            const texts_a = self.pool().string_id_pool.items[ta.texts_start..][0..ta.texts_len];
            const texts_b = self.pool().string_id_pool.items[tb.texts_start..][0..tb.texts_len];
            if (!std.mem.eql(types.StringId, texts_a, texts_b)) return false;
            const raw_types_a = self.pool().type_arg_pool.items[ta.types_start..][0..ta.types_len];
            const raw_types_b = self.pool().type_arg_pool.items[tb.types_start..][0..tb.types_len];
            var ta_local: [16]TypeId = undefined;
            const ta_alloc = if (raw_types_a.len > ta_local.len) try self.gpa.alloc(TypeId, raw_types_a.len) else null;
            defer if (ta_alloc) |owned| self.gpa.free(owned);
            const types_a = ta_alloc orelse ta_local[0..raw_types_a.len];
            @memcpy(types_a, raw_types_a);
            var tb_local: [16]TypeId = undefined;
            const tb_alloc = if (raw_types_b.len > tb_local.len) try self.gpa.alloc(TypeId, raw_types_b.len) else null;
            defer if (tb_alloc) |owned| self.gpa.free(owned);
            const types_b = tb_alloc orelse tb_local[0..raw_types_b.len];
            @memcpy(types_b, raw_types_b);
            for (types_a, types_b) |la, lb| {
                if (!try self.isIdenticalTo(la, lb)) return false;
            }
            return true;
        }
        if (fa.is_string_mapping) {
            const sa = self.interner.stringMappingPayloadOrNull(a) orelse return false;
            const sb = self.interner.stringMappingPayloadOrNull(b) orelse return false;
            if (sa.kind != sb.kind) return false;
            return self.isIdenticalTo(sa.inner, sb.inner);
        }
        if (fa.is_instantiation) {
            const ia_idx = self.pool().payloadOf(a);
            const ib_idx = self.pool().payloadOf(b);
            if (ia_idx >= self.pool().instantiation_payloads.items.len or ib_idx >= self.pool().instantiation_payloads.items.len) return false;
            const ia = self.pool().instantiation_payloads.items[ia_idx];
            const ib = self.pool().instantiation_payloads.items[ib_idx];
            if (ia.args_len != ib.args_len) return false;
            if (ia.origin != ib.origin and !try self.isIdenticalTo(ia.origin, ib.origin)) return false;
            const raw_args_a = self.pool().type_arg_pool.items[ia.args_start..][0..ia.args_len];
            const raw_args_b = self.pool().type_arg_pool.items[ib.args_start..][0..ib.args_len];
            var aa_local: [16]TypeId = undefined;
            const aa_alloc = if (raw_args_a.len > aa_local.len) try self.gpa.alloc(TypeId, raw_args_a.len) else null;
            defer if (aa_alloc) |owned| self.gpa.free(owned);
            const args_a = aa_alloc orelse aa_local[0..raw_args_a.len];
            @memcpy(args_a, raw_args_a);
            var ab_local: [16]TypeId = undefined;
            const ab_alloc = if (raw_args_b.len > ab_local.len) try self.gpa.alloc(TypeId, raw_args_b.len) else null;
            defer if (ab_alloc) |owned| self.gpa.free(owned);
            const args_b = ab_alloc orelse ab_local[0..raw_args_b.len];
            @memcpy(args_b, raw_args_b);
            for (args_a, args_b) |la, lb| {
                if (!try self.isIdenticalTo(la, lb)) return false;
            }
            return true;
        }
        // Two literals with the same flags but different payloads
        // (e.g. `42` vs. `43`) — already filtered by interner identity
        // above (`a == b` check at function start), so reaching here
        // means they shared the interned id, contradicting `a != b`.
        return false;
    }

    /// Members keyed by a unique symbol match on that symbol. A rebuilt member
    /// may only carry the key's spelling, which then decides.
    fn memberKeysEqual(a: types.ObjectMember, b: types.ObjectMember) bool {
        if (a.key_type != Primitive.none and b.key_type != Primitive.none) return a.key_type == b.key_type;
        return a.name == b.name;
    }

    /// Whether a table keyed by member name finds every match in `members`.
    fn membersHaveOnlyNamedKeys(members: []const types.ObjectMember) bool {
        for (members) |member| if (member.key_type != Primitive.none) return false;
        return true;
    }

    fn identityMemberSets(self: *Engine, left: []const TypeId, right: []const TypeId) anyerror!bool {
        if (left.len != right.len) return false;
        const a = try self.gpa.dupe(TypeId, left);
        defer self.gpa.free(a);
        const b = try self.gpa.dupe(TypeId, right);
        defer self.gpa.free(b);
        const matched = try self.gpa.alloc(bool, b.len);
        defer self.gpa.free(matched);
        @memset(matched, false);
        for (a) |member| {
            var found = false;
            for (b, 0..) |candidate, index| {
                if (matched[index] or !try self.isIdenticalTo(member, candidate)) continue;
                matched[index] = true;
                found = true;
                break;
            }
            if (!found) return false;
        }
        return true;
    }

    /// True if `source` is assignable to `target`. Phase 3 implements
    /// the *fundamental* rules; conformance hardening lands in Phase 6.
    pub fn isAssignableTo(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        const prev = self.active_relation;
        self.active_relation = .assignable;
        defer self.active_relation = prev;
        return self.isRelatedTo(.assignable, source, target);
    }

    fn isRelated(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        return self.isRelatedTo(self.active_relation, source, target);
    }

    /// The `T` of an unresolved `Awaited<T>`. The checker reads `await x` of a
    /// `T` as `T`, so the two compare as one type.
    pub fn awaitedOperand(self: *Engine, t: TypeId) ?TypeId {
        if (t >= self.pool().typeCount()) return null;
        const flags = self.pool().flagsOf(t);
        if (!flags.is_conditional or flags.is_union or flags.is_intersection) return null;
        const conditional = self.interner.conditionalPayload(t);
        if (conditional.extends_type == self.awaited_pattern) return conditional.check_type;
        // Copied from another checker, whose pattern has another id.
        const names = self.string_interner orelse return null;
        if (!self.interner.isDirectTypeParameter(conditional.true_branch)) return null;
        const name = names.getOptional(self.interner.typeParameterName(conditional.true_branch) orelse return null) orelse return null;
        return if (std.mem.eql(u8, name, awaited_parameter_name)) conditional.check_type else null;
    }

    fn isRelatedTo(self: *Engine, rel: Relation, source: TypeId, target: TypeId) anyerror!bool {
        if (self.relate_depth == 0) self.sound_violation = .none;
        if (source == target) return true;
        if (self.relate_depth >= max_relate_depth) {
            self.relation_stack_depth_overflowed = true;
            self.relate_cycle_events += 1;
            return true;
        }
        const left = if (source < Primitive.first_dynamic) source else try self.resolveRelationSurface(self.awaitedOperand(source) orelse source);
        const right = if (target < Primitive.first_dynamic) target else try self.resolveRelationSurface(self.awaitedOperand(target) orelse target);
        if (left != source) try self.recordSurfaceOrigin(source, left);
        if (right != target) try self.recordSurfaceOrigin(target, right);
        if (left != source or right != target) {
            self.relate_depth += 1;
            defer self.relate_depth -= 1;
            return self.isRelatedTo(rel, left, right);
        }

        // `never` is assignable/subtype to everything (bottom type).
        if (source == Primitive.never) return true;

        // `unknown` accepts anything.
        if (target == Primitive.unknown) return true;

        // Everything relates to `any`. `any` itself is assignable to every
        // type but a subtype of none. Mirrors `isSimpleTypeRelatedTo`.
        if (Primitive.isAnyLike(target)) return true;
        if (Primitive.isAnyLike(source)) return rel == .assignable;

        // Anything assignable to `never` ⇒ source must be `never`.
        if (target == Primitive.never) return false;

        // `void` accepts undefined under some flag combos; Phase 3
        // matches the strict-mode rule: only `undefined` and `void`
        // assign to `void`.
        if (target == Primitive.void_t) {
            if (!self.strict_null_checks and (source == Primitive.null_t or source == Primitive.undefined_t)) return true;
            return source == Primitive.void_t or source == Primitive.undefined_t;
        }

        // Fast scalar primitive/non-enum-literal relation path BEFORE L1Cache:
        // avoids polluting the 16K ring buffer and running `isDeeplyNestedPair`
        // for trivial leaf checks (`"a" <: string`, `"a" <: "b"`, `number <: string`).
        const sf_fast = self.pool().flagsOf(source);
        const tf_fast = self.pool().flagsOf(target);
        const s_simple = (source < Primitive.first_dynamic) or (sf_fast.is_literal and !sf_fast.is_enum_literal and !sf_fast.is_union and !sf_fast.is_intersection);
        const t_simple = (target < Primitive.first_dynamic) or (tf_fast.is_literal and !tf_fast.is_enum_literal and !tf_fast.is_union and !tf_fast.is_intersection);
        if (s_simple and t_simple) {
            if (source == Primitive.null_t or source == Primitive.undefined_t) {
                return !self.strict_null_checks;
            }
            if (source == Primitive.unknown or source == Primitive.void_t) return false;
            if (sf_fast.is_literal) {
                if (target == Primitive.string_t) return sf_fast.is_string;
                if (target == Primitive.number_t) return sf_fast.is_number;
                if (target == Primitive.bigint_t) return sf_fast.is_bigint;
                if (target == Primitive.boolean_t) return sf_fast.is_boolean;
                if (target == Primitive.symbol_t) return sf_fast.is_unique_symbol;
                if (sf_fast.is_number and tf_fast.is_literal and tf_fast.is_number) {
                    return self.literalValuesEqual(source, target);
                }
                return false;
            }
            return false;
        }

        switch (self.cache.lookup(rel, source, target)) {
            .yes => return true,
            .no => {
                if (self.sound_mode) {
                    const key = (@as(u64, source) << 32) | @as(u64, target);
                    if (self.sound_violations.get(key)) |v| self.sound_violation = v;
                }
                return false;
            },
            .pending => {
                self.relate_cycle_events += 1;
                return true; // cycle: optimistic
            },
            .miss => {},
        }
        if (self.same_global_interface) |hook| {
            if (sf_fast.is_object_type and tf_fast.is_object_type and hook.matches(hook.context, source, target)) return true;
        }
        // Overflow guard for recursive generic aliases whose
        // per-level instantiations intern to fresh ids (so the
        // pending-cache cycle check above never triggers). Treat an
        // over-deep comparison as related — the optimistic answer that
        // tsc's `recursiveTypeRelatedTo` overflow path effectively
        // produces for assignability — instead of overflowing the
        // native stack. The limit is generous so genuine (finite)
        // deep object graphs still get a real structural answer.
        if (self.relate_depth >= max_relate_depth) {
            self.relation_stack_depth_overflowed = true;
            self.relate_cycle_events += 1;
            return true;
        }
        if (self.isDeeplyNestedPair(source, target)) {
            self.relate_cycle_events += 1;
            return true;
        }

        const outermost = self.relate_depth == 0;
        const cycles_before = self.relate_cycle_events;
        const provisional_start = self.cache.provisional.items.len;
        errdefer self.cache.dropProvisional(provisional_start);
        try self.cache.put(rel, source, target, .pending);
        errdefer _ = self.cache.active_pending.remove(packKey(rel, source, target));
        try self.source_stack.append(self.gpa, source);
        errdefer _ = self.source_stack.pop();
        try self.target_stack.append(self.gpa, target);
        errdefer _ = self.target_stack.pop();
        self.relate_depth += 1;
        const result = self.computeAssignable(source, target) catch |err| {
            self.relate_depth -= 1;
            return err;
        };
        self.relate_depth -= 1;
        _ = self.source_stack.pop();
        _ = self.target_stack.pop();
        if (!result and self.sound_mode and self.sound_violation != .none) {
            const key = (@as(u64, source) << 32) | @as(u64, target);
            try self.sound_violations.put(self.gpa, key, self.sound_violation);
        }
        try self.finishRelation(rel, source, target, result, outermost, cycles_before, provisional_start);
        return result;
    }

    fn mappedConstraintOperand(self: *Engine, mapped_t: TypeId) ?TypeId {
        const mapped = self.interner.mappedPayloadOrNull(mapped_t) orelse return null;
        if (mapped.constraint >= self.pool().typeCount()) return null;
        const kflags = self.pool().flagsOf(mapped.constraint);
        if (!kflags.is_keyof or kflags.is_union or kflags.is_intersection) return null;
        const kidx = self.pool().payloadOf(mapped.constraint);
        if (kidx >= self.pool().keyof_payloads.items.len) return null;
        return self.pool().keyof_payloads.items[kidx].operand;
    }

    fn mappedOptionality(t: types.ModifierState) i8 {
        return switch (t) {
            .remove => -1,
            .none => 0,
            .add => 1,
        };
    }

    fn combinedMappedOptionality(self: *Engine, t: TypeId, depth: u8) i8 {
        if (depth >= 16 or t >= self.pool().typeCount()) return 0;
        const flags = self.pool().flagsOf(t);
        if (flags.is_union) return 0;
        if (flags.is_intersection) {
            const members = self.interner.intersectionMembers(t);
            if (members.len == 0) return 0;
            const first = self.combinedMappedOptionality(members[0], depth + 1);
            for (members[1..]) |member| {
                if (self.combinedMappedOptionality(member, depth + 1) != first) return 0;
            }
            return first;
        }
        if (self.interner.mappedPayloadOrNull(t)) |mp| {
            const own = mappedOptionality(mp.optional);
            if (own != 0) return own;
            const operand = self.mappedConstraintOperand(t) orelse return 0;
            return self.combinedMappedOptionality(operand, depth + 1);
        }
        return 0;
    }

    fn mappedTemplateKeyParameter(self: *Engine, t: TypeId, depth: u8) ?TypeId {
        if (depth >= 16 or t >= self.pool().typeCount()) return null;
        const flags = self.pool().flagsOf(t);
        if (flags.is_union) {
            for (self.interner.unionMembers(t)) |member| {
                if (self.mappedTemplateKeyParameter(member, depth + 1)) |key| return key;
            }
            return null;
        }
        if (flags.is_intersection) {
            for (self.interner.intersectionMembers(t)) |member| {
                if (self.mappedTemplateKeyParameter(member, depth + 1)) |key| return key;
            }
            return null;
        }
        if (self.interner.indexedAccessPayloadOrNull(t)) |indexed| {
            if (self.interner.isDirectTypeParameter(indexed.index)) {
                return indexed.index;
            }
            return self.mappedTemplateKeyParameter(indexed.object, depth + 1) orelse
                self.mappedTemplateKeyParameter(indexed.index, depth + 1);
        }
        if (self.interner.conditionalPayloadOrNull(t)) |conditional| {
            return self.mappedTemplateKeyParameter(conditional.check_type, depth + 1) orelse
                self.mappedTemplateKeyParameter(conditional.extends_type, depth + 1) orelse
                self.mappedTemplateKeyParameter(conditional.true_branch, depth + 1) orelse
                self.mappedTemplateKeyParameter(conditional.false_branch, depth + 1);
        }
        return null;
    }

    fn typeReferencesTypeParameter(self: *Engine, root_t: TypeId, target_tp: TypeId) !bool {
        if (root_t < Primitive.first_dynamic or root_t >= self.pool().typeCount()) return false;
        if (!self.interner.isDirectTypeParameter(target_tp)) return false;
        if (root_t == target_tp) return true;

        var pending: std.ArrayListUnmanaged(TypeId) = .empty;
        defer pending.deinit(self.gpa);
        var visited: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
        defer visited.deinit(self.gpa);

        try pending.append(self.gpa, root_t);
        while (pending.pop()) |current| {
            if (current < Primitive.first_dynamic or current >= self.pool().typeCount()) continue;
            if (current == target_tp) return true;
            const entry = try visited.getOrPut(self.gpa, current);
            if (entry.found_existing) continue;
            if (self.interner.isDirectTypeParameter(current)) {
                if (current == target_tp) return true;
                continue;
            }
            const flags = self.pool().flagsOf(current);
            if (flags.is_union) {
                try pending.appendSlice(self.gpa, self.interner.unionMembers(current));
            } else if (flags.is_intersection) {
                try pending.appendSlice(self.gpa, self.interner.intersectionMembers(current));
            } else if (flags.is_tuple) {
                const payload = self.pool().tuple_payloads.items[self.pool().payloadOf(current)];
                for (self.pool().tuple_element_pool.items[payload.elements_start..][0..payload.elements_len]) |elem| {
                    try pending.append(self.gpa, elem.type);
                }
            } else if (flags.is_instantiation) {
                const instantiation = self.pool().instantiation_payloads.items[self.pool().payloadOf(current)];
                try pending.appendSlice(
                    self.gpa,
                    self.pool().type_arg_pool.items[instantiation.args_start..][0..instantiation.args_len],
                );
            } else if (flags.is_object_type) {
                for (self.interner.objectMembers(current)) |member| {
                    try pending.append(self.gpa, member.type);
                    if (member.write_type) |write_type| try pending.append(self.gpa, write_type);
                }
                try pending.appendSlice(self.gpa, &.{
                    self.interner.objectStringIndex(current),
                    self.interner.objectNumberIndex(current),
                    self.interner.objectSymbolIndex(current),
                });
            } else if (self.interner.isSignature(current)) {
                try pending.appendSlice(self.gpa, self.interner.signatureParams(current));
                if (self.interner.signatureReturn(current)) |result| try pending.append(self.gpa, result);
            } else if (flags.is_keyof) {
                const index = self.pool().payloadOf(current);
                if (index < self.pool().keyof_payloads.items.len)
                    try pending.append(self.gpa, self.pool().keyof_payloads.items[index].operand);
            } else if (flags.is_indexed_access) {
                const index = self.pool().payloadOf(current);
                if (index < self.pool().indexed_access_payloads.items.len) {
                    const access = self.pool().indexed_access_payloads.items[index];
                    try pending.appendSlice(self.gpa, &.{ access.object, access.index });
                }
            } else if (flags.is_conditional) {
                const conditional = self.interner.conditionalPayload(current);
                try pending.appendSlice(self.gpa, &.{ conditional.check_type, conditional.extends_type, conditional.true_branch, conditional.false_branch });
            } else if (flags.is_mapped) {
                const mapped = self.interner.mappedPayload(current);
                try pending.appendSlice(self.gpa, &.{ mapped.constraint, mapped.template });
                if (mapped.name_type != Primitive.none) try pending.append(self.gpa, mapped.name_type);
            } else if (flags.is_template_literal) {
                try pending.appendSlice(self.gpa, self.interner.templateLiteralTypes(current));
            } else if (flags.is_string_mapping) {
                try pending.append(self.gpa, self.interner.stringMappingPayload(current).inner);
            }
        }
        return false;
    }

    fn conditionalIsDistributionDependent(self: *Engine, c: types.ConditionalPayload) !bool {
        if (!c.is_distributive or !self.interner.isDirectTypeParameter(c.check_type)) return false;
        return (try self.typeReferencesTypeParameter(c.true_branch, c.check_type)) or
            (try self.typeReferencesTypeParameter(c.false_branch, c.check_type));
    }

    fn mappedTemplateNonNullableBase(self: *Engine, t: TypeId) ?TypeId {
        if (t >= self.pool().typeCount() or !self.pool().flagsOf(t).is_intersection) return null;
        var base = Primitive.none;
        var saw_empty_object = false;
        for (self.interner.intersectionMembers(t)) |member| {
            if (member < self.pool().typeCount() and self.pool().flagsOf(member).is_object_type and
                self.interner.objectMembers(member).len == 0 and
                self.interner.objectStringIndex(member) == Primitive.none and
                self.interner.objectNumberIndex(member) == Primitive.none and
                self.interner.objectSymbolIndex(member) == Primitive.none)
            {
                saw_empty_object = true;
            } else if (base == Primitive.none) {
                base = member;
            } else {
                return null;
            }
        }
        return if (saw_empty_object and base != Primitive.none) base else null;
    }

    /// Mapped types with an `as` clause relate when both give a key the same
    /// name and every target key is a source key.
    fn renamedMappedTypesAssignable(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        const from = self.interner.mappedPayload(source);
        const to = self.interner.mappedPayload(target);
        if (from.name_type == Primitive.none or to.name_type == Primitive.none) return false;
        if (self.combinedMappedOptionality(source, 0) > self.combinedMappedOptionality(target, 0)) return false;
        if (!try self.isRelated(to.constraint, from.constraint)) return false;
        const rename = [_]TpPair{.{ .from = from.key_parameter, .to = to.key_parameter }};
        if (!try self.isIdenticalTo(try self.substituteTpDeep(from.name_type, &rename), to.name_type)) return false;
        return self.isRelated(try self.substituteTpDeep(from.template, &rename), to.template);
    }

    fn mappedTypesAssignable(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        const source_mapped = self.interner.mappedPayloadOrNull(source) orelse return false;
        const target_mapped = self.interner.mappedPayloadOrNull(target) orelse return false;
        if (self.combinedMappedOptionality(source, 0) > self.combinedMappedOptionality(target, 0)) return false;
        if (!try self.isRelated(target_mapped.constraint, source_mapped.constraint)) return false;

        var source_template = source_mapped.template;
        const source_key = self.mappedTemplateKeyParameter(source_template, 0);
        const target_key = self.mappedTemplateKeyParameter(target_mapped.template, 0);
        if (source_key != null and target_key != null and source_key.? != target_key.?) {
            source_template = try self.substituteTpDeep(source_template, &.{.{
                .from = source_key.?,
                .to = target_key.?,
            }});
        }
        if (self.mappedTemplateNonNullableBase(target_mapped.template)) |target_base| {
            if (source_template == target_base and self.mappedTemplateNonNullableBase(source_template) == null) {
                return false;
            }
        }
        return try self.isRelated(source_template, target_mapped.template);
    }

    fn isEmptyObjectType(self: *Engine, t: TypeId) bool {
        if (t >= self.pool().typeCount()) return false;
        const flags = self.pool().flagsOf(t);
        if (!flags.is_object_type or flags.is_union or flags.is_intersection) return false;
        return self.interner.objectMembers(t).len == 0 and
            self.interner.objectStringIndex(t) == Primitive.none and
            self.interner.objectNumberIndex(t) == Primitive.none and
            self.interner.objectSymbolIndex(t) == Primitive.none;
    }

    fn typeParameterAssignableToPlainHomomorphicMappedTarget(self: *Engine, source: TypeId, target: TypeId) bool {
        if (!self.interner.isDirectTypeParameter(source)) return false;
        const mapped = self.interner.mappedPayloadOrNull(target) orelse return false;
        if (mapped.optional == .remove) return false;
        const keyof_payload = self.interner.keyofPayloadOrNull(mapped.constraint) orelse return false;
        if (keyof_payload.operand != source) return false;
        const indexed = self.interner.indexedAccessPayloadOrNull(mapped.template) orelse return false;
        if (indexed.object != source) return false;
        return self.interner.isDirectTypeParameter(indexed.index);
    }

    fn finishRelation(
        self: *Engine,
        rel: Relation,
        source: TypeId,
        target: TypeId,
        result: bool,
        outermost: bool,
        cycles_before: u64,
        provisional_start: usize,
    ) !void {
        if (!result) {
            self.cache.dropProvisional(provisional_start);
            return self.cache.put(rel, source, target, .no);
        }
        if (outermost) {
            try self.cache.commitProvisional(provisional_start);
            return self.cache.put(rel, source, target, .yes);
        }
        if (cycles_before == self.relate_cycle_events) return self.cache.put(rel, source, target, .yes);
        try self.cache.keepProvisional(rel, source, target);
    }

    fn isDeeplyNestedPair(self: *Engine, source: TypeId, target: TypeId) bool {
        return self.isDeeplyNestedType(source, self.source_stack.items, 3) and
            self.isDeeplyNestedType(target, self.target_stack.items, 3);
    }

    fn isDeeplyNestedIdentityPair(self: *Engine, a: TypeId, b: TypeId) bool {
        return self.isDeeplyNestedType(a, self.identity_source_stack.items, 3) and
            self.isDeeplyNestedType(b, self.identity_target_stack.items, 3);
    }

    fn isDeeplyNestedType(self: *Engine, t: TypeId, stack: []const TypeId, max_depth: usize) bool {
        if (max_depth == 0) return true;
        if (stack.len + 1 < max_depth) return false;
        const identity = self.recursionIdentity(t) orelse return false;
        var count: usize = 1;
        for (stack) |entry| {
            if (!self.recursionIdentitiesMatch(entry, identity)) continue;
            count += 1;
            if (count >= max_depth) return true;
        }
        return false;
    }

    const RecursionIdentity = u64;

    /// tsc's `isDeeplyNestedType(type, stack, 2)` for inference: an enclosing
    /// type on `stack` shares the recursion identity and does not have a
    /// higher id. Higher ids mark newer instantiations made by the recursion,
    /// and an equal id is the same type reached again while the other side
    /// grows. A nested reference written in source was interned before its
    /// container, so it does not count.
    pub fn repeatsEnclosingIdentity(self: *Engine, t: TypeId, stack: []const TypeId) bool {
        // A type without a shared identity is its own identity.
        const identity = self.recursionIdentity(t) orelse
            return std.mem.indexOfScalar(TypeId, stack, t) != null;
        for (stack) |entry| {
            if (entry <= t and self.recursionIdentitiesMatch(entry, identity)) return true;
        }
        return false;
    }

    fn recordSurfaceOrigin(self: *Engine, reference: TypeId, surface: TypeId) !void {
        if (reference >= self.pool().typeCount() or surface < Primitive.first_dynamic) return;
        const flags = self.pool().flagsOf(reference);
        if (!flags.is_instantiation or flags.is_union or flags.is_intersection) return;
        const identity = self.recursionIdentity(reference) orelse return;
        // For `this`, an instance also has a definition of its own, newer than
        // that of the declaration it instantiates. The declaration is what
        // repeats when an instance leads to a deeper one.
        if (self.recursionIdentity(surface)) |known| {
            if (known & 1 == 1 and known <= identity) return;
        }
        try self.surface_origins.put(self.gpa, surface, identity);
    }

    fn recursionIdentity(self: *Engine, t: TypeId) ?RecursionIdentity {
        if (t < Primitive.first_dynamic or t >= self.pool().typeCount()) return null;
        if (self.surface_origins.get(t)) |identity| return identity;
        if (self.generic_instance_origins) |origins| {
            if (origins.get(t)) |origin| return (@as(u64, origin) << 1) | 1;
        }
        const flags = self.pool().flagsOf(t);
        // An unresolved reference such as `Option<[T, ...U]>` recurses
        // through its generic definition, exactly like a resolved instance
        // recorded in `generic_instance_origins`.
        if (flags.is_instantiation and !flags.is_union and !flags.is_intersection) {
            const payload = self.pool().payloadOf(t);
            if (payload < self.pool().instantiation_payloads.items.len)
                return (@as(u64, self.pool().instantiation_payloads.items[payload].origin) << 1) | 1;
        }
        if (flags.is_union) {
            for (self.interner.unionMembers(t)) |member| {
                if (self.recursionIdentity(member)) |identity| return identity;
            }
            return null;
        }
        if (flags.is_intersection) {
            for (self.interner.intersectionMembers(t)) |member| {
                if (self.recursionIdentity(member)) |identity| return identity;
            }
            return null;
        }
        if (!flags.is_object_type) return null;
        const symbol = self.interner.typeSymbol(t);
        if (symbol != 0) return @as(u64, symbol) << 1;
        return null;
    }

    fn recursionIdentitiesMatch(self: *Engine, t: TypeId, identity: RecursionIdentity) bool {
        const other = self.recursionIdentity(t) orelse return false;
        return other == identity;
    }

    fn computeAssignable(self: *Engine, source: TypeId, target: TypeId) !bool {
        const sf = self.pool().flagsOf(source);
        const tf = self.pool().flagsOf(target);

        // Union on the source: every member must assign to target.
        if (sf.is_union) {
            const members = self.interner.unionMembers(source);
            var local: [32]TypeId = undefined;
            const allocated = if (members.len > local.len) try self.interner.gpa.alloc(TypeId, members.len) else null;
            defer if (allocated) |owned| self.interner.gpa.free(owned);
            const snapshot = allocated orelse local[0..members.len];
            @memcpy(snapshot, members);
            for (snapshot) |m| {
                if (!try self.isRelated(m, target)) return false;
            }
            return true;
        }
        // A deferred `T[K]` source relates through its base constraint, as
        // in TypeScript's `structuredTypeRelatedTo` for a type-variable
        // source. It runs before the union-target split because the
        // constraint may itself be a union that no single member accepts.
        // An indexed-access target is left to the rules below: relating the
        // two component-wise would inherit this engine's lenient
        // type-parameter targets and accept `Partial<T>[K]` as `T[K]`.
        const source_is_direct_ia = self.interner.indexedAccessPayloadOrNull(source) != null;
        const target_is_direct_ia = self.interner.indexedAccessPayloadOrNull(target) != null;
        if (source_is_direct_ia and !target_is_direct_ia) {
            if (self.indexed_access_constraint) |hook| {
                if (try hook.resolve(hook.context, source)) |constraint| {
                    if (constraint != source and try self.isRelated(constraint, target)) return true;
                }
            }
        }
        // A source relates to an indexed-access target through the target's
        // base constraint *for writing*. Unlike the source-side constraint
        // above, this is intentionally unavailable for a still-generic base:
        // accepting `number` for `T[P]` would be unsound because an eventual
        // instantiation can narrow that property. Mirrors TypeScript's
        // indexed-target branch in `structuredTypeRelatedTo`.
        if (target_is_direct_ia) {
            if (self.indexed_access_write_constraint) |hook| {
                if (try hook.resolve(hook.context, target)) |constraint| {
                    if (constraint != target and try self.isRelated(source, constraint)) return true;
                }
            }
        }
        // `Wide[K]` relates to `Narrow[K]` when `Wide` relates to `Narrow`, as
        // for the event maps of `HTMLElement` and its base interfaces.
        if (sf.is_indexed_access and tf.is_indexed_access) related: {
            const from = self.interner.indexedAccessPayloadOrNull(source) orelse break :related;
            const to = self.interner.indexedAccessPayloadOrNull(target) orelse break :related;
            if (from.index != to.index) break :related;
            const from_object = try self.resolveRelationSurface(from.object);
            const to_object = try self.resolveRelationSurface(to.object);
            if (self.hasOnlyClosedMembers(from_object) and self.hasOnlyClosedMembers(to_object) and
                try self.isAssignableTo(from_object, to_object)) return true;
        }
        // Union on the target: source must assign to *some* member.
        if (tf.is_union) {
            if (source == Primitive.boolean_t and self.unionContainsBooleanLiterals(target)) return true;
            if (source == Primitive.unknown and try self.unionCoversUnknown(target)) return true;
            const members = self.interner.unionMembers(target);
            // `internUnion` sorts constituent `TypeId`s ascending, so an exact
            // member match succeeds in O(log N) with zero allocations.
            if (std.sort.binarySearch(TypeId, members, source, orderTypeId) != null) return true;
            var local: [32]TypeId = undefined;
            const allocated = if (members.len > local.len) try self.interner.gpa.alloc(TypeId, members.len) else null;
            defer if (allocated) |owned| self.interner.gpa.free(owned);
            const snapshot = allocated orelse local[0..members.len];
            @memcpy(snapshot, members);
            for (snapshot) |m| {
                if (sf.is_type_parameter and
                    m < self.pool().typeCount() and
                    self.pool().flagsOf(m).is_type_parameter and
                    source != m and
                    !try self.typeParameterConstraintReaches(source, m))
                {
                    continue;
                }
                if (try self.isRelated(source, m)) return true;
            }
            // `keyof T` is always a `string | number | symbol`.
            if (sf.is_keyof and !sf.is_union and !sf.is_intersection) {
                var domains: u3 = 0;
                for (snapshot) |m| {
                    if (m == Primitive.string_t) domains |= 1;
                    if (m == Primitive.number_t) domains |= 2;
                    if (m == Primitive.symbol_t) domains |= 4;
                }
                if (domains == 7) return true;
            }
            // A type parameter relates to the whole union through its
            // constraint (`T extends "a" | "b"` to `"a" | "b"`), which no
            // single member accepts on its own.
            if (sf.is_type_parameter) {
                if (self.typeParameterConstraint(source)) |constraint| {
                    if (constraint == target) return true;
                    if (constraint != source and try self.isRelated(constraint, target)) return true;
                }
            }
            // Discriminated-union fallback: if S is an object (or
            // intersection of objects) and T is a union with a common
            // discriminant property, S may still be related to T even
            // though no single constituent accepts S, provided that for
            // every combination of S's discriminant values there is a
            // matching constituent whose non-discriminant properties S
            // also satisfies. Mirrors tsc's `typeRelatedToDiscriminatedType`
            // (relater.go). Only the object/intersection source case
            // enters this path — primitives, type parameters, etc. fall
            // through to the plain rejection below.
            if (sf.is_object_type or sf.is_intersection) {
                if (try self.typeRelatedToDiscriminatedType(source, target)) return true;
            }
            // TypeScript does not stop here for an instantiable source. A
            // deferred conditional still relates through its branches below,
            // whose union no single target member may accept on its own.
            if (!sf.is_conditional) return false;
        }
        // Union headers also contain their members' flags. After the
        // target-union alternatives fail, a conditional source must relate
        // its branches to the whole union, not read a union payload as a
        // conditional payload.
        if (sf.is_conditional and tf.is_conditional and !tf.is_union) {
            const source_conditional = self.interner.conditionalPayload(source);
            const target_conditional = self.interner.conditionalPayload(target);
            if (source_conditional.is_distributive == target_conditional.is_distributive and
                try self.conditionalCheckTypesRelated(source_conditional.check_type, target_conditional.check_type) and
                try self.isIdenticalTo(source_conditional.extends_type, target_conditional.extends_type))
            {
                if (!try self.isRelated(source_conditional.true_branch, target_conditional.true_branch)) return false;
                return self.isRelated(source_conditional.false_branch, target_conditional.false_branch);
            }
        }
        if (self.interner.conditionalPayloadOrNull(target)) |conditional| {
            // Mirror TypeScript's `structuredTypeRelatedTo` (`relater.go:3583`):
            // branch-wise target assignability is unsound when the conditional
            // is distribution-dependent (references its check type parameter in
            // either branch) (#997).
            if (try self.conditionalIsDistributionDependent(conditional)) return false;
            if (!try self.isRelated(source, conditional.true_branch)) return false;
            return self.isRelated(source, conditional.false_branch);
        }
        if (sf.is_conditional) {
            const conditional = self.interner.conditionalPayload(source);
            if (!try self.isRelated(conditional.true_branch, target)) return false;
            return self.isRelated(conditional.false_branch, target);
        }
        if (self.upper_object_targets.contains(target)) {
            return try self.computeUpperObjectAssignable(source, target);
        }

        // Weak-type / common-property rule (TS2559). When the target is
        // a weak type (all members optional, no signatures/index infos —
        // or an intersection of such) and the source object/intersection
        // shares no property name with it, the relation fails even though
        // the all-optional target would otherwise accept it vacuously.
        // Source and target unions are handled above, so by here neither
        // is a union. Mirrors tsc's `isPerformingCommonPropertyChecks`.
        // Numeric-enum nominal intersections (`number & { __enum:E }`) are
        // excluded via the `isWeakType` signature/property gates below.
        if ((sf.is_object_type or sf.is_intersection) and self.weakTypeNoCommonProperties(source, target)) {
            return false;
        }

        // A numeric enum-member literal is assignable to its *own*
        // enum's nominal type (`E1.X` → `E1`), but not to a foreign
        // enum's nominal (`E2.X` → `E1` fails). The whole-enum nominal
        // brands the owning enum name in its `__enum:` member, which we
        // match against the literal's recorded enum identity.
        if (tf.is_intersection and sf.is_enum_literal and self.isNumericEnumNominal(target)) {
            if (self.string_interner) |si| {
                if (self.interner.enumLiteralInfo(source)) |info| {
                    if (self.numericEnumNominalName(target)) |target_enum| {
                        const src_enum = si.getOptional(info.enum_name) orelse "";
                        // The whole-enum nominal brand is scope-qualified
                        // (`__enum:<scopeId>:E1`) while the enum-member
                        // literal records the bare enum name (`E1`).
                        // Compare the bare names (after the last `:`) so a
                        // member literal still matches its own enum's
                        // nominal. Mirrors `bestCommonTypeOfTuple.ts`.
                        if (std.mem.eql(u8, bareEnumName(target_enum), bareEnumName(src_enum))) return true;
                    }
                }
            }
            return false;
        }

        // Whole numeric enum nominals can carry either a bare brand
        // (`__enum:E`) or a scope-qualified brand (`__enum:<scope>:E`)
        // depending on whether the type came from widening an enum
        // member or from a declaration-scoped type reference. They
        // still denote the same enum for assignability purposes.
        if (sf.is_intersection and tf.is_intersection and
            self.isNumericEnumNominal(source) and self.isNumericEnumNominal(target))
        {
            if (self.numericEnumNominalName(source)) |source_enum| {
                if (self.numericEnumNominalName(target)) |target_enum| {
                    if (std.mem.eql(u8, bareEnumName(source_enum), bareEnumName(target_enum))) return true;
                }
            }
        }

        // Numeric enum types are represented as branded
        // intersections (`number & { __enum:E: never }`), while TS
        // still allows plain numbers to flow into numeric enum
        // variables for historical compatibility (assignable only).
        if (self.active_relation == .assignable and tf.is_intersection and self.isNumericEnumNominal(target) and self.isNumberLikeForEnumAssign(source)) return true;

        // Intersection on the target: source must assign to *every*
        // member.
        if (tf.is_intersection) {
            const members = self.interner.intersectionMembers(target);
            var local_snap: [8]TypeId = undefined;
            const alloc_snap = if (members.len > local_snap.len) try self.interner.gpa.alloc(TypeId, members.len) else null;
            defer if (alloc_snap) |owned| self.interner.gpa.free(owned);
            const snapshot = alloc_snap orelse local_snap[0..members.len];
            @memcpy(snapshot, members);
            for (snapshot) |m| {
                // An empty `ThisType<T>` marker carries the contextual `this`
                // and never constrains the value itself.
                if (self.isThisTypeMarker(m)) continue;
                if (!try self.isRelated(source, m)) return false;
            }
            return true;
        }
        // Object intersections accumulate members from each constituent.
        // This matters for generic object spreads such as
        // `{ ...t, ...u, id: "id" }`, whose instantiated return type is
        // `T & U & { id: string }`.
        if (sf.is_intersection and tf.is_object_type) {
            // `T & { [P in K]: V }` has the index signature that its mapped
            // part has; there are no members to accumulate from it.
            const count = self.interner.intersectionMembers(source).len;
            for (0..count) |index| {
                const member = self.interner.intersectionMembers(source)[index];
                if (self.interner.mappedPayloadOrNull(member) != null and try self.isRelated(member, target)) return true;
            }
            return self.computeIntersectionObjectAssignable(source, target);
        }
        // Non-object intersection fallback: source assigns to target if
        // any constituent member does.
        if (sf.is_intersection) {
            const members = self.interner.intersectionMembers(source);
            var local_snap: [8]TypeId = undefined;
            const alloc_snap = if (members.len > local_snap.len) try self.interner.gpa.alloc(TypeId, members.len) else null;
            defer if (alloc_snap) |owned| self.interner.gpa.free(owned);
            const snapshot = alloc_snap orelse local_snap[0..members.len];
            @memcpy(snapshot, members);
            for (snapshot) |m| {
                if (try self.isRelated(m, target)) return true;
            }
            return false;
        }

        // Enum-member literals (`Choice.Yes`). Mirrors tsc's relater
        // rules (`isRelatedToWorker`):
        //   * identical enum literals collapse to one `TypeId`, so the
        //     `source == target` short-circuit at the top already
        //     accepts member↔same-member.
        //   * an enum literal IS assignable to its base primitive
        //     (`number`/`string`) — handled by the literal-reduction
        //     block below since enum literals carry `is_number`/`is_string`.
        //   * a *bare* literal (non-enum) IS assignable to an enum-literal
        //     target with a matching value (so `0`/`"UP"` flow into a
        //     `Choice.Yes` slot), but broad `number`, a *different* enum
        //     literal, or a value mismatch is rejected.
        //   * an enum literal is assignable to a bare literal target with
        //     the same value (tsc 222/228).
        if (tf.is_enum_literal) {
            // Target is an enum literal. Already handled `source == target`.
            if (sf.is_enum_literal) {
                // Different enum literal: accept only when the owning
                // enum matches *and* values match (covers merged-enum /
                // re-interned cases that didn't unify to one id).
                return self.enumLiteralsRelated(source, target);
            }
            // Bare literal source into an enum-literal target: tsc accepts a
            // number whose value matches, but no string and not broad `number`.
            if (sf.is_literal and sf.is_number and self.literalValuesEqual(source, target)) return true;
            return false;
        }
        if (sf.is_enum_literal and tf.is_literal and !tf.is_enum_literal) {
            // Enum literal into a bare literal target: same value only.
            return self.literalValuesEqual(source, target);
        }

        // Literal types reduce to their primitive when target is the
        // primitive. `42` is assignable to `number`, but `number` is
        // *not* assignable to `42`.
        if (sf.is_literal) {
            if (sf.is_string and target == Primitive.string_t) return true;
            if (sf.is_number and target == Primitive.number_t) return true;
            if (sf.is_bigint and target == Primitive.bigint_t) return true;
            if (sf.is_boolean and target == Primitive.boolean_t) return true;
            if (sf.is_unique_symbol and target == Primitive.symbol_t) return true;
        }
        if ((sf.is_template_literal or sf.is_string_mapping) and target == Primitive.string_t) return true;
        if (tf.is_template_literal or tf.is_string_mapping) return false;

        if (self.typeParameterAssignableToPlainHomomorphicMappedTarget(source, target)) return true;

        if (sf.is_mapped and tf.is_mapped) {
            if (self.interner.mappedPayload(source).name_type != Primitive.none or
                self.interner.mappedPayload(target).name_type != Primitive.none) return self.renamedMappedTypesAssignable(source, target);
            return try self.mappedTypesAssignable(source, target);
        }
        if (sf.is_mapped and !sf.is_union and tf.is_object_type and !tf.is_union and !tf.is_intersection) {
            // Every value of `{ [P in K]: V }` is a `V`, whatever `K` is.
            const target_index = self.interner.objectStringIndex(target);
            if (target_index != Primitive.none and self.interner.objectMembers(target).len == 0 and
                self.interner.objectSymbolIndex(target) == Primitive.none and
                self.interner.isDirectTypeParameter(self.interner.mappedPayload(source).constraint))
                return self.isRelated(self.interner.mappedPayload(source).template, target_index);
        }
        if (tf.is_mapped and self.isEmptyObjectType(source)) {
            return self.interner.mappedPayload(target).optional == .add;
        }

        // `null` and `undefined` assign to themselves only under
        // `strictNullChecks`. Without it, tsc treats both as
        // assignable to every target except `never` (handled above).
        if (source == Primitive.null_t or source == Primitive.undefined_t) {
            return !self.strict_null_checks;
        }

        // Declared type parameters are universal variables. Inference and
        // alpha-renaming are performed by the owning signature mapper before
        // this relation; an arbitrary value cannot satisfy an unrelated T.
        if (self.interner.isDirectTypeParameter(target)) {
            return try self.typeParameterConstraintReaches(source, target);
        }

        // Non-strict mode keeps TS's historical permissiveness for
        // unconstrained generics flowing into all-optional object
        // shapes. Under strict/null-aware checking, upstream
        // conformance expects `T` to be rejected without an explicit
        // constraint.
        if (self.active_relation == .assignable and !self.strict_null_checks and sf.is_type_parameter and tf.is_object_type and
            self.typeParameterConstraint(source) == null)
        {
            if (self.interner.objectStringIndex(target) != Primitive.none) return false;
            if (self.interner.objectNumberIndex(target) != Primitive.none) return false;
            for (self.interner.objectMembers(target)) |tm| {
                if (!tm.is_optional) return false;
            }
            return true;
        }

        // Lowercase `object` accepts non-primitive object-like values
        // while still rejecting primitive values such as `string` and
        // `number`. A bare type parameter is accepted only when its
        // constraint is itself assignable to `object` (e.g.
        // `T extends object`, `T extends {a:number}`); an unconstrained
        // `T` is rejected — upstream conformance flags
        // `let o: object = t` as TS2322 with a related "might need
        // `extends object` constraint" note (see nonPrimitiveInGeneric
        // / nonPrimitiveAndTypeVariables).
        if (target == Primitive.object_t) {
            if (sf.is_type_parameter) {
                const constraint = self.typeParameterConstraint(source) orelse return false;
                if (constraint == Primitive.object_t) return true;
                if (constraint == source) return false;
                return self.isRelated(constraint, Primitive.object_t) catch false;
            }
            return sf.is_object or
                sf.is_object_type or
                sf.is_signature or
                sf.is_tuple or
                sf.is_mapped or
                sf.is_intersection;
        }

        // The empty object type (`{}` / uppercase `Object` in our
        // current lib approximation) accepts every non-nullish value,
        // including primitives. Lowercase `object` remains the
        // primitive `object_t` sentinel and is intentionally stricter.
        if (self.isEmptyObjectType(target) and
            self.interner.objectMembers(target).len == 0 and
            self.interner.objectStringIndex(target) == Primitive.none and
            self.interner.objectNumberIndex(target) == Primitive.none and
            self.interner.objectSymbolIndex(target) == Primitive.none)
        {
            if (sf.is_type_parameter) {
                const constraint = self.typeParameterConstraint(source) orelse return false;
                if (constraint == source) return false;
                return self.isRelated(constraint, target) catch false;
            }
            return source != Primitive.null_t and
                source != Primitive.undefined_t and
                source != Primitive.void_t and
                source != Primitive.unknown;
        }

        if (tf.is_object_type and try self.primitiveApparentAssignableToObject(source, target)) return true;

        // Object types: structural subtyping. Source must have all
        // properties target requires, and each shared property type
        // must be assignable in the same direction (depth-checked).
        if (tf.is_object_type and self.isFunctionInterface(target) and
            (self.isFunctionInterface(source) or self.sourceHasCallOrConstructSignature(source))) return true;
        if (sf.is_signature and tf.is_object_type) {
            return self.computeSignatureAssignableToCallableObject(source, target);
        }
        if (sf.is_object_type and tf.is_signature) {
            return self.computeCallableObjectAssignableToSignature(source, target);
        }
        if (sf.is_object_type and tf.is_object_type) {
            return self.computeObjectAssignable(source, target);
        }

        // Signatures: contravariant parameters, covariant return.
        if (sf.is_signature and tf.is_signature) {
            return self.computeSignatureAssignable(source, target);
        }

        // Source type-parameter against a non-type-parameter target:
        // a type parameter is assignable to `T` when its constraint is
        // assignable to `T` (tsc's `getConstraintOfType` on the source).
        // This is the polymorphic-`this` case — inside `class A2`, the
        // `this` type is a type parameter constrained to `A2`, so
        // `let a: A2 = this;` must NOT report TS2322. The earlier
        // `tf.is_type_parameter => return true` short-circuit handles a
        // type-parameter *target*; this handles a type-parameter *source*
        // flowing into the concrete class/object it is constrained to.
        // Guarded to a non-self constraint so unconstrained `T` (whose
        // constraint resolves to `unknown`/none) still fails against a
        // concrete target.
        if (sf.is_type_parameter and !tf.is_type_parameter) {
            if (self.typeParameterConstraint(source)) |constraint| {
                if (constraint != source and constraint != target) {
                    // `this` in the constraint's members is this parameter:
                    // inside `class A { on(): this }`, `this.on` returns `this`.
                    if (tf.is_object_type) if (self.receiver_binding) |hook| {
                        const apparent = try self.resolveRelationSurface(constraint);
                        if (self.isPlainObjectType(apparent) and try hook.owns(hook.context, apparent))
                            return self.computeObjectAssignableAs(apparent, target, source);
                    };
                    return self.isRelated(constraint, target) catch false;
                }
                if (constraint == target) return true;
            }
        }

        // Primitive-vs-primitive: only identity matches at this layer.
        return false;
    }

    /// A declared object whose members are not themselves type parameters,
    /// which this engine accepts too readily as targets.
    fn hasOnlyClosedMembers(self: *Engine, t: TypeId) bool {
        if (t >= self.pool().typeCount()) return false;
        const flags = self.pool().flagsOf(t);
        if (!flags.is_object_type or flags.is_mapped or flags.is_union or flags.is_intersection) return false;
        for (self.interner.objectMembers(t)) |member| {
            if (member.type >= self.pool().typeCount() or self.pool().flagsOf(member.type).is_type_parameter) return false;
        }
        return true;
    }

    fn isPlainObjectType(self: *Engine, t: TypeId) bool {
        if (t >= self.pool().typeCount()) return false;
        const flags = self.pool().flagsOf(t);
        return flags.is_object_type and !flags.is_union and !flags.is_intersection and !flags.is_signature;
    }

    fn conditionalCheckTypesRelated(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        if (source == target) return true;
        if (try self.isRelated(source, target)) return true;
        return self.isRelated(target, source);
    }

    fn unionCoversUnknown(self: *Engine, t: TypeId) !bool {
        if (!self.strict_null_checks or
            t >= self.pool().typeCount() or
            !self.pool().flagsOf(t).is_union)
        {
            return false;
        }
        const members = self.interner.unionMembers(t);
        if (members.len < 3) return false;
        var has_empty_object = false;
        var has_null = false;
        var has_undefined = false;
        for (members) |member| {
            if (member == Primitive.null_t) {
                has_null = true;
            } else if (member == Primitive.undefined_t) {
                has_undefined = true;
            } else if (self.isEmptyObjectType(member)) {
                has_empty_object = true;
            }
        }
        return has_empty_object and has_null and has_undefined;
    }

    fn computeUpperObjectAssignable(self: *Engine, source: TypeId, target: TypeId) !bool {
        if (source == Primitive.never) return true;
        if (Primitive.isAnyLike(source)) return self.active_relation == .assignable;
        if (source == Primitive.unknown) return false;
        if (source == Primitive.null_t or source == Primitive.undefined_t or source == Primitive.void_t) {
            return !self.strict_null_checks;
        }
        if (source == Primitive.object_t or
            source == Primitive.string_t or
            source == Primitive.number_t or
            source == Primitive.boolean_t or
            source == Primitive.bigint_t or
            source == Primitive.symbol_t)
        {
            return true;
        }
        if (source >= self.pool().typeCount() or target >= self.pool().typeCount()) return false;
        const sf = self.pool().flagsOf(source);
        if (sf.is_string or sf.is_number or sf.is_boolean or sf.is_bigint or sf.is_symbol or sf.is_enum_literal) {
            return true;
        }
        if (self.isNumericEnumNominal(source)) return true;
        if (sf.is_type_parameter) {
            const constraint = self.typeParameterConstraint(source) orelse return false;
            if (constraint == source) return false;
            return self.isRelated(constraint, target);
        }
        if (sf.is_intersection) {
            const members = self.interner.intersectionMembers(source);
            const snapshot = try self.interner.gpa.dupe(TypeId, members);
            defer self.interner.gpa.free(snapshot);
            for (snapshot) |member| {
                if (!try self.computeUpperObjectAssignable(member, target)) return false;
            }
            return true;
        }
        if (sf.is_signature) return true;
        if (!sf.is_object_type) return false;

        const raw_target_members = self.interner.objectMembers(target);
        var tm_local: [16]types.ObjectMember = undefined;
        const tm_alloc = if (raw_target_members.len > tm_local.len) try self.gpa.alloc(types.ObjectMember, raw_target_members.len) else null;
        defer if (tm_alloc) |owned| self.gpa.free(owned);
        const target_members = tm_alloc orelse tm_local[0..raw_target_members.len];
        @memcpy(target_members, raw_target_members);

        for (target_members) |target_member| {
            const source_member_t = self.interner.objectMember(source, target_member.name) orelse continue;
            if (!try self.isRelated(source_member_t, target_member.type)) return false;
        }

        const target_string = self.interner.objectStringIndex(target);
        const target_number = self.interner.objectNumberIndex(target);
        if (target_string != Primitive.none or target_number != Primitive.none) {
            const raw_source_members = self.interner.objectMembers(source);
            var sm_local: [16]types.ObjectMember = undefined;
            const sm_alloc = if (raw_source_members.len > sm_local.len) try self.gpa.alloc(types.ObjectMember, raw_source_members.len) else null;
            defer if (sm_alloc) |owned| self.gpa.free(owned);
            const source_members = sm_alloc orelse sm_local[0..raw_source_members.len];
            @memcpy(source_members, raw_source_members);

            if (target_string != Primitive.none) {
                for (source_members) |source_member| {
                    if (!try self.isRelated(source_member.type, target_string)) return false;
                }
                const source_string = self.interner.objectStringIndex(source);
                if (source_string != Primitive.none and !try self.isRelated(source_string, target_string)) return false;
                const source_number = self.interner.objectNumberIndex(source);
                if (source_number != Primitive.none and !try self.isRelated(source_number, target_string)) return false;
            }

            if (target_number != Primitive.none) {
                if (self.string_interner) |si| {
                    for (source_members) |source_member| {
                        const name = si.getOptional(source_member.name) orelse continue;
                        if (!isNumericName(name)) continue;
                        if (!try self.isRelated(source_member.type, target_number)) return false;
                    }
                }
                const source_number = self.interner.objectNumberIndex(source);
                if (source_number != Primitive.none and !try self.isRelated(source_number, target_number)) return false;
            }
        }
        return true;
    }

    fn isNumberLikeForEnumAssign(self: *Engine, source: TypeId) bool {
        if (source == Primitive.number_t) return true;
        const sf = self.pool().flagsOf(source);
        // A bare numeric literal flows into a numeric enum for the
        // historical bit-flag rule, but an *enum* literal must not —
        // `E2.X` is not assignable to `E1` just because both are
        // number-backed. Foreign enum literals are routed through the
        // strict enum-relatedness check instead. Mirrors tsc's
        // `s&TypeFlagsEnumLiteral == 0` guard on the number-literal rule.
        if (sf.is_enum_literal) return false;
        if (sf.is_literal and sf.is_number) return true;
        return false;
    }

    /// Compare the underlying literal values of two literal types,
    /// ignoring any enum branding. Used so a bare `0` and `Choice.Yes`
    /// (value 0), or a `Choice.Yes`/`Choice.No` swap, relate strictly
    /// by value. Both ids must be literal types.
    fn literalValuesEqual(self: *Engine, a: TypeId, b: TypeId) bool {
        const la = self.interner.literalOfOrNull(a) orelse return false;
        const lb = self.interner.literalOfOrNull(b) orelse return false;
        if (@as(types.LiteralTag, la) != @as(types.LiteralTag, lb)) return false;
        return switch (la) {
            .string_lit => |sid| sid == lb.string_lit,
            .number_lit => |bits| bits == lb.number_lit,
            .bigint_lit => |sid| sid == lb.bigint_lit,
            .boolean_lit => |v| v == lb.boolean_lit,
            .symbol_lit => |identity| identity.name == lb.symbol_lit.name and identity.declaration == lb.symbol_lit.declaration,
        };
    }

    /// Two distinct enum-literal types relate only when they name the
    /// same owning enum and carry the same value — i.e. they are the
    /// same member that, for some reason (merged decls, re-intern), did
    /// not collapse to a single `TypeId`. A member of one enum is never
    /// assignable to a member of another, nor to a sibling member.
    /// Mirrors tsc's `isEnumTypeRelatedTo` + value check (relater 247).
    fn enumLiteralsRelated(self: *Engine, source: TypeId, target: TypeId) bool {
        const si = self.interner.enumLiteralInfo(source) orelse return false;
        const ti_info = self.interner.enumLiteralInfo(target) orelse return false;
        if (si.enum_name != ti_info.enum_name) return false;
        return self.literalValuesEqual(source, target);
    }

    fn isNumericEnumNominal(self: *Engine, t: TypeId) bool {
        const si = self.string_interner orelse return false;
        if (t >= self.pool().typeCount()) return false;
        const flags = self.pool().flagsOf(t);
        if (!flags.is_intersection) return false;
        var saw_number = false;
        var saw_enum_brand = false;
        for (self.interner.intersectionMembers(t)) |member| {
            if (member == Primitive.number_t) {
                saw_number = true;
                continue;
            }
            if (member >= self.pool().typeCount()) continue;
            const mf = self.pool().flagsOf(member);
            if (!mf.is_object_type) continue;
            for (self.interner.objectMembers(member)) |om| {
                const name = si.getOptional(om.name) orelse continue;
                if (std.mem.startsWith(u8, name, "__enum:")) {
                    saw_enum_brand = true;
                    break;
                }
            }
        }
        return saw_number and saw_enum_brand;
    }

    /// Extract the owning enum's name (as a string slice) from a
    /// numeric enum nominal intersection's `__enum:NAME` brand member,
    /// or null when `t` is not such a nominal. Used to match an
    /// enum-member literal against its own enum's nominal type.
    /// The bare enum name, stripping any `<scopeId>:` qualifier prefix
    /// that the nominal brand carries but the member-literal record does
    /// not (`26:E1` -> `E1`, `E1` -> `E1`).
    fn bareEnumName(name: []const u8) []const u8 {
        if (std.mem.lastIndexOfScalar(u8, name, ':')) |idx| return name[idx + 1 ..];
        return name;
    }

    fn numericEnumNominalName(self: *Engine, t: TypeId) ?[]const u8 {
        const si = self.string_interner orelse return null;
        if (t >= self.pool().typeCount()) return null;
        if (!self.pool().flagsOf(t).is_intersection) return null;
        for (self.interner.intersectionMembers(t)) |member| {
            if (member >= self.pool().typeCount()) continue;
            if (!self.pool().flagsOf(member).is_object_type) continue;
            for (self.interner.objectMembers(member)) |om| {
                const name = si.getOptional(om.name) orelse continue;
                if (std.mem.startsWith(u8, name, "__enum:")) {
                    return name["__enum:".len..];
                }
            }
        }
        return null;
    }

    /// Mirrors tsc's `isWeakType`: an object type is "weak" when it has
    /// at least one property, every property is optional, and it has no
    /// index/call/construct signatures. An intersection is weak when
    /// every constituent is itself weak. Weak targets feed the
    /// common-property check that surfaces TS2559 — see
    /// `weakTypeNoCommonProperties` and the upstream relater's
    /// `isPerformingCommonPropertyChecks` block.
    pub fn isWeakType(self: *Engine, t: TypeId) bool {
        if (t < Primitive.first_dynamic or t >= self.pool().typeCount()) return false;
        const flags = self.pool().flagsOf(t);
        if (flags.is_intersection) {
            const members = self.interner.intersectionMembers(t);
            if (members.len == 0) return false;
            for (members) |m| {
                if (!self.isWeakType(m)) return false;
            }
            return true;
        }
        if (!flags.is_object_type) return false;
        if (self.interner.objectStringIndex(t) != Primitive.none) return false;
        if (self.interner.objectNumberIndex(t) != Primitive.none) return false;
        if (self.interner.objectSymbolIndex(t) != Primitive.none) return false;
        const members = self.interner.objectMembers(t);
        if (members.len == 0) return false;
        for (members) |m| {
            if (self.isCallOrConstructMember(m.name)) return false;
            if (!m.is_optional) return false;
        }
        return true;
    }

    /// True when a member's name is a synthetic call (`__call`) or
    /// construct (`__construct`) signature slot. Compares by the
    /// interned bytes so it works against the read-only interner.
    fn isCallOrConstructMember(self: *Engine, name: types.StringId) bool {
        const si = self.string_interner orelse return false;
        const bytes = si.getOptional(name) orelse return false;
        return std.mem.eql(u8, bytes, "__call") or std.mem.eql(u8, bytes, "__construct");
    }

    /// True if `t` (object or intersection of objects) declares a named
    /// property `name` in any constituent. Used to detect common
    /// properties between a source and a weak target.
    fn objectOrIntersectionHasMemberNamed(self: *Engine, t: TypeId, name: types.StringId) bool {
        if (t < Primitive.first_dynamic or t >= self.pool().typeCount()) return false;
        const flags = self.pool().flagsOf(t);
        if (flags.is_intersection) {
            for (self.interner.intersectionMembers(t)) |m| {
                if (self.objectOrIntersectionHasMemberNamed(m, name)) return true;
            }
            return false;
        }
        if (!flags.is_object_type) return false;
        for (self.interner.objectMembers(t)) |m| {
            if (m.name == name) return true;
        }
        return false;
    }

    /// Counts the source's named properties and how many of them appear
    /// in `target`. Mirrors tsc's `hasCommonProperties`: the weak-type
    /// error fires only when the source has at least one property and
    /// none of them appear anywhere in the (weak) target.
    fn collectSourcePropertyOverlap(
        self: *Engine,
        source: TypeId,
        target: TypeId,
        had_props: *bool,
        had_common: *bool,
    ) void {
        if (source < Primitive.first_dynamic or source >= self.pool().typeCount()) return;
        const flags = self.pool().flagsOf(source);
        if (flags.is_intersection) {
            for (self.interner.intersectionMembers(source)) |m| {
                self.collectSourcePropertyOverlap(m, target, had_props, had_common);
            }
            return;
        }
        if (!flags.is_object_type) return;
        for (self.interner.objectMembers(source)) |m| {
            // Skip synthetic call/construct members — they are not
            // "common properties" in tsc's name-overlap sense.
            if (self.isCallOrConstructMember(m.name)) continue;
            had_props.* = true;
            if (self.objectOrIntersectionHasMemberNamed(target, m.name)) had_common.* = true;
        }
    }

    fn sourceHasCallOrConstructSignature(self: *Engine, source: TypeId) bool {
        if (source < Primitive.first_dynamic or source >= self.pool().typeCount()) return false;
        const flags = self.pool().flagsOf(source);
        if (flags.is_signature) return true;
        if (flags.is_intersection) {
            for (self.interner.intersectionMembers(source)) |member| {
                if (self.sourceHasCallOrConstructSignature(member)) return true;
            }
            return false;
        }
        if (!flags.is_object_type) return false;
        for (self.interner.objectMembers(source)) |member| {
            if (self.isCallOrConstructMember(member.name) and self.interner.isSignature(member.type)) return true;
        }
        return false;
    }

    /// tsc's weak-type / common-property rule (TS2559): when the target
    /// is a weak type and the source (an object/intersection with at
    /// least one property or a call/construct signature) shares NO
    /// property name with it, the relation fails. This is checked
    /// independently of the structural relation — an all-optional
    /// target would otherwise accept the source vacuously. See relater.go's
    /// `isPerformingCommonPropertyChecks`/`hasCommonProperties`.
    /// `weakTypeNoCommonProperties` for a primitive source, through the
    /// members of its apparent wrapper type.
    pub fn primitiveSharesNoWeakProperty(self: *Engine, source: TypeId, target: TypeId) bool {
        const hook = self.primitive_apparent_type orelse return false;
        const apparent = (hook.resolve(hook.context, source) catch return false) orelse return false;
        if (apparent == source) return false;
        return self.weakTypeNoCommonProperties(apparent, target);
    }

    pub fn weakTypeNoCommonProperties(self: *Engine, source: TypeId, target: TypeId) bool {
        if (source < Primitive.first_dynamic or source >= self.pool().typeCount()) return false;
        if (target < Primitive.first_dynamic or target >= self.pool().typeCount()) return false;
        const sf = self.pool().flagsOf(source);
        // Object/intersection sources qualify when they carry
        // properties, and callable/constructable signature sources
        // qualify through the same common-property check.
        if (!sf.is_object_type and !sf.is_intersection and !sf.is_signature) return false;
        if (!self.isWeakType(target)) return false;
        var had_props = false;
        var had_common = false;
        self.collectSourcePropertyOverlap(source, target, &had_props, &had_common);
        const had_signature = self.sourceHasCallOrConstructSignature(source);
        return (had_props or had_signature) and !had_common;
    }

    /// Whether an indexed target leaves `length` out or only reads it.
    fn lengthIsReadonly(self: *Engine, target: TypeId) bool {
        const names = self.string_interner orelse return false;
        for (self.interner.objectMembers(target)) |member| {
            const name = names.getOptional(member.name) orelse continue;
            if (std.mem.eql(u8, name, "length")) return member.is_readonly;
        }
        return true;
    }

    fn primitiveApparentAssignableToObject(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        if (self.interner.objectStringIndex(target) != Primitive.none) return false;
        if (self.interner.objectSymbolIndex(target) != Primitive.none) return false;
        const sf = self.pool().flagsOf(source);
        if (sf.is_union or sf.is_intersection) return false;
        const is_string = source == Primitive.string_t or
            (sf.is_literal and sf.is_string) or
            sf.is_template_literal or
            sf.is_string_mapping;
        const is_number = source == Primitive.number_t or (sf.is_literal and sf.is_number);
        const is_boolean = source == Primitive.boolean_t or
            source == Primitive.true_lit or
            source == Primitive.false_lit;
        const is_symbol = source == Primitive.symbol_t or sf.is_unique_symbol;
        const is_bigint = source == Primitive.bigint_t or (sf.is_literal and sf.is_bigint);
        if (!is_string and !is_number and !is_boolean and !is_symbol and !is_bigint) return false;
        // Of the wrappers only `String` declares an index: `[index: number]: string`.
        const element = self.interner.objectNumberIndex(target);
        if (element != Primitive.none) {
            // Home keeps only `length` and the index of an array and of
            // `IArguments`, whose other members a string lacks. `ArrayLike`
            // has no others, and its index is readonly.
            if (!is_string or self.interner.objectIsArrayType(target) or !self.lengthIsReadonly(target)) return false;
            if (self.array_types) |arrays| if (arrays.contains(target)) return false;
            if (!try self.isAssignableTo(Primitive.string_t, element)) return false;
        }

        // When the checker supplies the apparent prototype object type, relate
        // structurally so both member presence AND member types are verified
        // (e.g. rejecting `const x: { length: boolean } = "hello"`).
        if (self.primitive_apparent_type) |hook| {
            if (try hook.resolve(hook.context, source)) |apparent| {
                if (apparent != Primitive.none and apparent < self.pool().typeCount() and
                    self.pool().flagsOf(apparent).is_object_type)
                {
                    return self.computeObjectAssignable(apparent, target);
                }
            }
        }

        // Standalone-engine fallback (no checker wired): verify member presence
        // AND structural compatibility of member types.
        const members = try self.gpa.dupe(types.ObjectMember, self.interner.objectMembers(target));
        defer self.gpa.free(members);
        // A target with only optional members still needs one in common.
        var related = members.len == 0;
        for (members) |member| {
            if (member.is_optional) {
                related = related or self.primitiveApparentHasMember(member.name, is_string, is_number, is_symbol);
                continue;
            }
            related = true;
            if (!self.primitiveApparentHasMember(member.name, is_string, is_number, is_symbol)) return false;
            if (!try self.primitiveApparentMemberTypeCompatible(member, is_string, is_number, is_boolean, is_symbol, is_bigint)) return false;
        }
        return related;
    }

    fn primitiveApparentMemberTypeCompatible(
        self: *Engine,
        member: types.ObjectMember,
        is_string: bool,
        is_number: bool,
        is_boolean: bool,
        is_symbol: bool,
        is_bigint: bool,
    ) anyerror!bool {
        const si = self.string_interner orelse return false;
        const name = si.getOptional(member.name) orelse return false;
        if (is_string and std.mem.eql(u8, name, "length")) {
            return self.isRelated(Primitive.number_t, member.type);
        }
        if (is_symbol and std.mem.eql(u8, name, "Symbol.toStringTag")) {
            return self.isRelated(Primitive.string_t, member.type);
        }
        // All other whitelisted primitive prototype members are methods; a
        // non-signature target type (other than any/unknown/object) cannot
        // match a function member.
        if ((self.active_relation == .assignable and Primitive.isAnyLike(member.type)) or member.type == Primitive.unknown or member.type == Primitive.object_t) {
            return true;
        }
        if (!self.interner.isSignature(member.type)) return false;
        const expected_ret: TypeId = if (std.mem.eql(u8, name, "valueOf")) blk: {
            if (is_string) break :blk Primitive.string_t;
            if (is_number) break :blk Primitive.number_t;
            if (is_boolean) break :blk Primitive.boolean_t;
            if (is_symbol) break :blk Primitive.symbol_t;
            if (is_bigint) break :blk Primitive.bigint_t;
            break :blk Primitive.object_t;
        } else if (std.mem.eql(u8, name, "hasOwnProperty") or
            std.mem.eql(u8, name, "propertyIsEnumerable") or
            std.mem.eql(u8, name, "startsWith") or
            std.mem.eql(u8, name, "endsWith") or
            std.mem.eql(u8, name, "includes"))
            Primitive.boolean_t
        else if (std.mem.eql(u8, name, "charCodeAt") or
            std.mem.eql(u8, name, "indexOf") or
            std.mem.eql(u8, name, "lastIndexOf") or
            std.mem.eql(u8, name, "search") or
            std.mem.eql(u8, name, "localeCompare"))
            Primitive.number_t
        else if (std.mem.eql(u8, name, "toString") or
            std.mem.eql(u8, name, "toLocaleString") or
            std.mem.eql(u8, name, "toFixed") or
            std.mem.eql(u8, name, "toExponential") or
            std.mem.eql(u8, name, "toPrecision") or
            std.mem.eql(u8, name, "charAt") or
            std.mem.eql(u8, name, "toUpperCase") or
            std.mem.eql(u8, name, "toLowerCase") or
            std.mem.eql(u8, name, "toLocaleUpperCase") or
            std.mem.eql(u8, name, "toLocaleLowerCase") or
            std.mem.eql(u8, name, "slice") or
            std.mem.eql(u8, name, "substring") or
            std.mem.eql(u8, name, "substr") or
            std.mem.eql(u8, name, "trim") or
            std.mem.eql(u8, name, "trimStart") or
            std.mem.eql(u8, name, "trimEnd") or
            std.mem.eql(u8, name, "trimLeft") or
            std.mem.eql(u8, name, "trimRight") or
            std.mem.eql(u8, name, "concat") or
            std.mem.eql(u8, name, "repeat") or
            std.mem.eql(u8, name, "replace") or
            std.mem.eql(u8, name, "replaceAll") or
            std.mem.eql(u8, name, "padStart") or
            std.mem.eql(u8, name, "padEnd") or
            std.mem.eql(u8, name, "normalize"))
            Primitive.string_t
        else
            Primitive.any;
        const target_ret = self.interner.signatureReturn(member.type) orelse Primitive.void_t;
        if ((self.active_relation == .subtype or target_ret != Primitive.void_t) and !try self.isRelated(expected_ret, target_ret)) {
            return false;
        }
        return true;
    }

    fn primitiveApparentHasMember(self: *Engine, name_id: string_interner.StringId, is_string: bool, is_number: bool, is_symbol: bool) bool {
        const si = self.string_interner orelse return false;
        const name = si.getOptional(name_id) orelse return false;
        if (std.mem.eql(u8, name, "toString") or
            std.mem.eql(u8, name, "valueOf") or
            std.mem.eql(u8, name, "hasOwnProperty") or
            std.mem.eql(u8, name, "propertyIsEnumerable"))
        {
            return true;
        }
        if (is_string and (std.mem.eql(u8, name, "length") or
            std.mem.eql(u8, name, "charAt") or
            std.mem.eql(u8, name, "charCodeAt") or
            std.mem.eql(u8, name, "toUpperCase") or
            std.mem.eql(u8, name, "toLowerCase") or
            std.mem.eql(u8, name, "toLocaleUpperCase") or
            std.mem.eql(u8, name, "toLocaleLowerCase") or
            std.mem.eql(u8, name, "startsWith") or
            std.mem.eql(u8, name, "endsWith") or
            std.mem.eql(u8, name, "includes") or
            std.mem.eql(u8, name, "split") or
            std.mem.eql(u8, name, "indexOf") or
            std.mem.eql(u8, name, "slice") or
            std.mem.eql(u8, name, "substring") or
            std.mem.eql(u8, name, "trim") or
            std.mem.eql(u8, name, "concat") or
            std.mem.eql(u8, name, "repeat") or
            // Members added to `lib.stringProto`. The wrapper `String`
            // type reuses the same proto object, so any string member we
            // expose must be acknowledged here or `var x: String = s`
            // wrongly trips TS2322. Keep in sync with `lib.zig:stringProto`.
            std.mem.eql(u8, name, "replace") or
            std.mem.eql(u8, name, "replaceAll") or
            std.mem.eql(u8, name, "match") or
            std.mem.eql(u8, name, "matchAll") or
            std.mem.eql(u8, name, "search") or
            std.mem.eql(u8, name, "padStart") or
            std.mem.eql(u8, name, "padEnd") or
            std.mem.eql(u8, name, "trimStart") or
            std.mem.eql(u8, name, "trimEnd") or
            std.mem.eql(u8, name, "at") or
            std.mem.eql(u8, name, "codePointAt") or
            std.mem.eql(u8, name, "normalize") or
            std.mem.eql(u8, name, "localeCompare") or
            std.mem.eql(u8, name, "lastIndexOf") or
            std.mem.eql(u8, name, "substr") or
            // `lib.es2015.core.d.ts` HTML methods and the `lib.es2019`
            // `trimLeft` / `trimRight` aliases (#1001).
            std.mem.eql(u8, name, "anchor") or
            std.mem.eql(u8, name, "big") or
            std.mem.eql(u8, name, "blink") or
            std.mem.eql(u8, name, "bold") or
            std.mem.eql(u8, name, "fixed") or
            std.mem.eql(u8, name, "fontcolor") or
            std.mem.eql(u8, name, "fontsize") or
            std.mem.eql(u8, name, "italics") or
            std.mem.eql(u8, name, "link") or
            std.mem.eql(u8, name, "small") or
            std.mem.eql(u8, name, "strike") or
            std.mem.eql(u8, name, "sub") or
            std.mem.eql(u8, name, "sup") or
            std.mem.eql(u8, name, "trimLeft") or
            std.mem.eql(u8, name, "trimRight") or
            std.mem.eql(u8, name, "Symbol.iterator")))
        {
            return true;
        }
        // `Symbol`'s `lib.es2015.symbol.wellknown` members (#995).
        if (is_symbol and (std.mem.eql(u8, name, "Symbol.toPrimitive") or
            std.mem.eql(u8, name, "Symbol.toStringTag")))
        {
            return true;
        }
        if (is_number and (std.mem.eql(u8, name, "toFixed") or
            std.mem.eql(u8, name, "toExponential") or
            std.mem.eql(u8, name, "toPrecision") or
            std.mem.eql(u8, name, "toLocaleString")))
        {
            return true;
        }
        return false;
    }

    fn unionContainsBooleanLiterals(self: *const Engine, t: TypeId) bool {
        if (t >= self.interner.pool.typeCount()) return false;
        if (!self.interner.pool.flagsOf(t).is_union) return false;
        var saw_true = false;
        var saw_false = false;
        for (self.interner.unionMembers(t)) |member| {
            if (member == Primitive.true_lit) saw_true = true;
            if (member == Primitive.false_lit) saw_false = true;
        }
        return saw_true and saw_false;
    }

    /// Positional type-parameter rewrite entry: `from` (a target
    /// type-parameter id) is treated as `to` (the source's tp at the
    /// matching position) for the remainder of a signature comparison.
    pub const TpPair = struct { from: TypeId, to: TypeId };

    /// Apply a tiny positional tp-map at the surface level. The map
    /// is short (one entry per generic position), so a linear scan handles
    /// surface identities. Structural substitution below applies the same
    /// simultaneous map through owned type graphs.
    fn substituteTp(t: TypeId, map: []const TpPair) TypeId {
        for (map) |pair| {
            if (pair.from == t) return pair.to;
        }
        return t;
    }

    /// Substitute declaration-parameter identities in a checked type graph.
    pub fn substituteTypeParameters(self: *Engine, t: TypeId, map: []const TpPair) anyerror!TypeId {
        return self.substituteTpDeep(t, map);
    }

    fn substituteTpDeep(self: *Engine, t: TypeId, map: []const TpPair) anyerror!TypeId {
        if (map.len == 0) return t;
        if (mappedTp(t, map)) |replacement| return replacement;
        if (t < Primitive.first_dynamic) return t;
        if (self.type_substitution) |owner| return owner.substitute(owner.context, t, map);
        var walk: TpWalk = .{ .engine = self };
        defer walk.deinit();
        var memo: std.AutoHashMapUnmanaged(TypeId, TypeId) = .empty;
        defer memo.deinit(self.gpa);
        return walk.rewrite(t, map, 0, &memo);
    }

    const TpWalk = struct {
        engine: *Engine,
        active: std.AutoHashMapUnmanaged(TypeId, usize) = .empty,
        scopes: std.ArrayListUnmanaged([]const TypeId) = .empty,
        deferrals: u64 = 0,

        fn deinit(self: *TpWalk) void {
            self.engine.tp_deferral_events +%= self.deferrals;
            self.active.deinit(self.engine.gpa);
            self.scopes.deinit(self.engine.gpa);
        }

        fn rewrite(self: *TpWalk, t: TypeId, map: []const TpPair, depth: u16, memo: *std.AutoHashMapUnmanaged(TypeId, TypeId)) anyerror!TypeId {
            // A positional mapper is simultaneous, not a transitive rewrite.
            if (mappedTp(t, map)) |replacement| return replacement;
            const engine = self.engine;
            if (t < Primitive.first_dynamic or t >= engine.pool().typeCount()) return t;
            if (self.active.get(t)) |floor| {
                if (try engine.tpReference(t, map, self.scopes.items[floor..])) |reference| return reference;
                self.deferrals +%= 1;
                return t;
            }
            if (depth > 64) {
                self.deferrals +%= 1;
                return t;
            }
            if (memo.get(t)) |cached| return cached;
            try self.active.put(engine.gpa, t, self.scopes.items.len);
            defer _ = self.active.remove(t);
            const before = self.deferrals;
            const result = try engine.substituteTpDeepLimit(t, map, depth, self, memo);
            if (before == self.deferrals) try memo.put(engine.gpa, t, result);
            return result;
        }
    };

    fn tpReference(self: *Engine, body: TypeId, map: []const TpPair, scopes: []const []const TypeId) anyerror!?TypeId {
        var parameters: std.ArrayListUnmanaged(TypeId) = .empty;
        defer parameters.deinit(self.gpa);
        for (map) |pair| {
            var bound = false;
            for (scopes) |scope| {
                if (std.mem.indexOfScalar(TypeId, scope, pair.from) != null) {
                    bound = true;
                    break;
                }
            }
            if (bound or std.mem.indexOfScalar(TypeId, parameters.items, pair.from) != null) continue;
            if (pair.from >= self.pool().typeCount()) return null;
            const flags = self.pool().flagsOf(pair.from);
            if (!flags.is_type_parameter or flags.is_union or flags.is_intersection) return null;
            try parameters.append(self.gpa, pair.from);
        }
        std.mem.sort(TypeId, parameters.items, {}, std.sort.asc(TypeId));
        const key = try self.gpa.alloc(u8, (parameters.items.len + 1) * 4);
        var owned = false;
        defer if (!owned) self.gpa.free(key);
        std.mem.writeInt(TypeId, key[0..4], body, .little);
        for (parameters.items, 0..) |parameter, index| std.mem.writeInt(TypeId, key[(index + 1) * 4 ..][0..4], parameter, .little);
        const definition = if (self.tp_definitions.get(key)) |cached| cached else blk: {
            const reserved = try self.interner.reserveGenericDefinition();
            try self.interner.completeGenericDefinition(reserved, parameters.items, body);
            try self.tp_definitions.put(self.gpa, key, reserved);
            owned = true;
            break :blk reserved;
        };
        const arguments = try self.gpa.alloc(TypeId, parameters.items.len);
        defer self.gpa.free(arguments);
        for (parameters.items, arguments) |parameter, *argument| argument.* = mappedTp(parameter, map).?;
        return try self.interner.internInstantiation(definition, arguments);
    }

    fn substituteTpDeepLimit(self: *Engine, t: TypeId, map: []const TpPair, depth: u16, walk: *TpWalk, memo: *std.AutoHashMapUnmanaged(TypeId, TypeId)) anyerror!TypeId {
        const flags = self.interner.pool.flagsOf(t);
        const payload_idx = self.interner.pool.payloadOf(t);
        if (flags.is_union) {
            if (payload_idx >= self.interner.pool.union_payloads.items.len) return t;
            const source_members = self.interner.unionMembers(t);
            const snapshot = try self.interner.gpa.dupe(TypeId, source_members);
            defer self.interner.gpa.free(snapshot);
            var members: std.ArrayListUnmanaged(TypeId) = .empty;
            defer members.deinit(self.interner.gpa);
            for (snapshot) |m| {
                const subbed = try walk.rewrite(m, map, depth + 1, memo);
                try members.append(self.interner.gpa, if (subbed < self.interner.pool.typeCount()) subbed else Primitive.unknown);
            }
            return self.interner.internUnion(members.items);
        }
        if (flags.is_intersection) {
            if (payload_idx >= self.interner.pool.intersection_payloads.items.len) return t;
            const source_members = self.interner.intersectionMembers(t);
            const snapshot = try self.interner.gpa.dupe(TypeId, source_members);
            defer self.interner.gpa.free(snapshot);
            var members: std.ArrayListUnmanaged(TypeId) = .empty;
            defer members.deinit(self.interner.gpa);
            for (snapshot) |m| {
                const subbed = try walk.rewrite(m, map, depth + 1, memo);
                try members.append(self.interner.gpa, if (subbed < self.interner.pool.typeCount()) subbed else Primitive.unknown);
            }
            return self.interner.internIntersection(members.items);
        }
        if (flags.is_instantiation) {
            const reference = self.interner.pool.instantiation_payloads.items[payload_idx];
            const args = try self.gpa.dupe(TypeId, self.interner.pool.type_arg_pool.items[reference.args_start..][0..reference.args_len]);
            defer self.gpa.free(args);
            for (args) |*argument| argument.* = try walk.rewrite(argument.*, map, depth + 1, memo);
            return self.interner.internInstantiation(reference.origin, args);
        }
        if (flags.is_tuple) {
            const tuple = self.interner.pool.tuple_payloads.items[payload_idx];
            const elements = try self.gpa.dupe(types.TupleElement, self.interner.pool.tuple_element_pool.items[tuple.elements_start..][0..tuple.elements_len]);
            defer self.gpa.free(elements);
            for (elements) |*element| element.type = try walk.rewrite(element.type, map, depth + 1, memo);
            return self.interner.internTupleType(elements);
        }
        if (flags.is_string_mapping) {
            const mapping = self.interner.stringMappingPayload(t);
            return self.interner.internStringMapping(mapping.kind, try walk.rewrite(mapping.inner, map, depth + 1, memo));
        }
        if (flags.is_template_literal) {
            if (payload_idx >= self.interner.pool.template_literal_payloads.items.len) return t;
            const texts = try self.gpa.dupe(types.StringId, self.interner.templateLiteralTexts(t));
            defer self.gpa.free(texts);
            const source_parts = self.interner.templateLiteralTypes(t);
            const snapshot = try self.interner.gpa.dupe(TypeId, source_parts);
            defer self.interner.gpa.free(snapshot);
            var parts: std.ArrayListUnmanaged(TypeId) = .empty;
            defer parts.deinit(self.interner.gpa);
            var changed = false;
            for (snapshot) |part| {
                const subbed = self.validOrUnknown(try walk.rewrite(part, map, depth + 1, memo));
                if (subbed != part) changed = true;
                try parts.append(self.interner.gpa, subbed);
            }
            if (!changed) return t;
            return self.interner.internTemplateLiteral(texts, parts.items);
        }
        if (flags.is_keyof) {
            if (payload_idx >= self.interner.pool.keyof_payloads.items.len) return t;
            const operand = self.interner.pool.keyof_payloads.items[payload_idx].operand;
            const subbed = self.validOrUnknown(try walk.rewrite(operand, map, depth + 1, memo));
            if (subbed == operand) return t;
            return self.interner.internKeyof(subbed);
        }
        if (flags.is_indexed_access) {
            if (payload_idx >= self.interner.pool.indexed_access_payloads.items.len) return t;
            const indexed = self.interner.pool.indexed_access_payloads.items[payload_idx];
            const object = self.validOrUnknown(try walk.rewrite(indexed.object, map, depth + 1, memo));
            const index = self.validOrUnknown(try walk.rewrite(indexed.index, map, depth + 1, memo));
            if (object == indexed.object and index == indexed.index) return t;
            return self.interner.internIndexedAccess(object, index);
        }
        if (flags.is_conditional) {
            if (payload_idx >= self.interner.pool.conditional_payloads.items.len) return t;
            const conditional = self.interner.pool.conditional_payloads.items[payload_idx];
            const check = self.validOrUnknown(try walk.rewrite(conditional.check_type, map, depth + 1, memo));
            const extends_t = self.validOrUnknown(try walk.rewrite(conditional.extends_type, map, depth + 1, memo));
            const true_branch = self.validOrUnknown(try walk.rewrite(conditional.true_branch, map, depth + 1, memo));
            const false_branch = self.validOrUnknown(try walk.rewrite(conditional.false_branch, map, depth + 1, memo));
            if (check == conditional.check_type and
                extends_t == conditional.extends_type and
                true_branch == conditional.true_branch and
                false_branch == conditional.false_branch)
            {
                return t;
            }
            return self.interner.internConditionalWithDistribution(
                check,
                extends_t,
                true_branch,
                false_branch,
                conditional.is_distributive,
            );
        }
        if (flags.is_mapped) {
            const mapped = self.interner.mappedPayload(t);
            const constraint = self.validOrUnknown(try walk.rewrite(mapped.constraint, map, depth + 1, memo));
            const template = self.validOrUnknown(try walk.rewrite(mapped.template, map, depth + 1, memo));
            const key = try walk.rewrite(mapped.key_parameter, map, depth + 1, memo);
            const name = if (mapped.name_type == Primitive.none)
                Primitive.none
            else
                self.validOrUnknown(try walk.rewrite(mapped.name_type, map, depth + 1, memo));
            if (constraint == mapped.constraint and template == mapped.template and key == mapped.key_parameter and name == mapped.name_type) return t;
            return self.interner.internMappedPayload(.{
                .constraint = constraint,
                .template = template,
                .key_parameter = key,
                .name_type = name,
                .readonly = mapped.readonly,
                .optional = mapped.optional,
            });
        }
        if (flags.is_object_type) {
            if (payload_idx >= self.interner.pool.object_type_payloads.items.len) return t;
            const source_members = self.interner.objectMembers(t);
            const snapshot = try self.interner.gpa.dupe(types.ObjectMember, source_members);
            defer self.interner.gpa.free(snapshot);
            var members: std.ArrayListUnmanaged(types.ObjectMember) = .empty;
            defer members.deinit(self.interner.gpa);
            for (snapshot) |m| {
                const member_t = try walk.rewrite(m.type, map, depth + 1, memo);
                var mapped = m;
                mapped.type = self.validOrUnknown(member_t);
                if (m.key_type != Primitive.none) {
                    mapped.key_type = self.validOrUnknown(try walk.rewrite(m.key_type, map, depth + 1, memo));
                }
                if (m.write_type) |wt| {
                    mapped.write_type = self.validOrUnknown(try walk.rewrite(wt, map, depth + 1, memo));
                }
                try members.append(self.interner.gpa, mapped);
            }
            const str_idx = self.interner.objectStringIndex(t);
            const num_idx = self.interner.objectNumberIndex(t);
            const sym_idx = self.interner.objectSymbolIndex(t);
            const new_str = if (str_idx != Primitive.none) self.validOrUnknown(try walk.rewrite(str_idx, map, depth + 1, memo)) else Primitive.none;
            const new_num = if (num_idx != Primitive.none) self.validOrUnknown(try walk.rewrite(num_idx, map, depth + 1, memo)) else Primitive.none;
            const new_sym = if (sym_idx != Primitive.none) self.validOrUnknown(try walk.rewrite(sym_idx, map, depth + 1, memo)) else Primitive.none;
            const result = try self.interner.internObjectTypeWithIndexAndSymbol(members.items, new_str, new_num, new_sym);
            const symbol = self.interner.typeSymbol(t);
            if (symbol != 0) self.interner.setTypeSymbol(result, symbol);
            return result;
        }
        if (flags.is_signature) {
            if (payload_idx >= self.interner.pool.signature_payloads.items.len) return t;
            const payload = self.interner.pool.signature_payloads.items[payload_idx];
            const originals = try self.gpa.dupe(TypeId, self.interner.signatureParams(t));
            defer self.gpa.free(originals);
            var inherited: SignatureSemantics = .{ .has_rest_parameter = self.rest_signatures != null and self.rest_signatures.?.contains(t) };
            var binders: []const TypeId = self.interner.pool.type_arg_pool.items[payload.type_params_start..][0..payload.type_params_len];
            if (self.signature_metadata) |owner| {
                inherited.predicate = owner.predicate(owner.context, t);
                if (owner.minimum_arguments) |minimum| inherited.minimum_arguments = minimum(owner.context, t);
                if (owner.type_parameters) |parameters| {
                    const declared = parameters(owner.context, t);
                    if (declared.len != 0) binders = declared;
                }
            }
            const source_binders = try self.gpa.dupe(TypeId, binders);
            defer self.gpa.free(source_binders);
            var bound: std.ArrayListUnmanaged(TypeId) = .empty;
            defer bound.deinit(self.gpa);
            for (source_binders) |parameter| {
                if (mappedTp(parameter, map)) |argument| {
                    if (argument != parameter) continue;
                }
                try bound.append(self.gpa, parameter);
            }
            try walk.scopes.append(self.gpa, bound.items);
            defer _ = walk.scopes.pop();
            var local: std.ArrayListUnmanaged(TpPair) = .empty;
            defer local.deinit(self.gpa);
            try local.appendSlice(self.gpa, map);
            var local_memo: std.AutoHashMapUnmanaged(TypeId, TypeId) = .empty;
            defer local_memo.deinit(self.gpa);
            var preserved: std.ArrayListUnmanaged(TypeId) = .empty;
            defer preserved.deinit(self.gpa);
            var changed_binders = false;
            for (bound.items) |parameter| {
                if (parameter >= self.pool().typeCount() or !self.pool().flagsOf(parameter).is_type_parameter) {
                    try preserved.append(self.gpa, parameter);
                    continue;
                }
                const source = self.pool().type_parameter_payloads.items[self.pool().payloadOf(parameter)];
                const constraint = try walk.rewrite(source.constraint, local.items, depth + 1, &local_memo);
                const default = try walk.rewrite(source.default, local.items, depth + 1, &local_memo);
                const next = if (constraint == source.constraint and default == source.default) parameter else try self.interner.internFreshTypeParameterWithFlags(source.name, constraint, default, source.variance, source.is_const);
                try preserved.append(self.gpa, next);
                if (next != parameter) {
                    var replaced = false;
                    for (local.items) |*pair| {
                        if (pair.from == parameter) {
                            pair.to = next;
                            replaced = true;
                            break;
                        }
                    }
                    if (!replaced) try local.append(self.gpa, .{ .from = parameter, .to = next });
                    const symbol = self.interner.typeSymbol(parameter);
                    if (symbol != 0) self.interner.setTypeSymbol(next, symbol);
                    changed_binders = true;
                    local_memo.clearRetainingCapacity();
                }
            }
            const effective = if (changed_binders) local.items else map;
            const effective_memo = if (changed_binders) &local_memo else memo;
            const params = try self.gpa.alloc(TypeId, originals.len);
            defer self.gpa.free(params);
            for (originals, params) |original, *parameter| parameter.* = self.validOrUnknown(try walk.rewrite(original, effective, depth + 1, effective_memo));
            const ret = self.validOrUnknown(try walk.rewrite(payload.return_type, effective, depth + 1, effective_memo));
            const receiver = if (payload.has_this_type) self.validOrUnknown(try walk.rewrite(payload.this_type, effective, depth + 1, effective_memo)) else Primitive.none;
            const original_predicate = inherited.predicate;
            if (inherited.predicate) |*predicate| {
                predicate.target_type = self.validOrUnknown(try walk.rewrite(predicate.target_type, effective, depth + 1, effective_memo));
            }
            if (std.mem.eql(TypeId, params, originals) and ret == payload.return_type and receiver == payload.this_type and
                std.mem.eql(TypeId, preserved.items, source_binders) and std.meta.eql(original_predicate, inherited.predicate)) return t;
            const result = try self.interner.internSignatureWithThisType(params, ret, payload.is_construct, payload.is_abstract_construct, receiver);
            const metadata = &self.interner.pool.signature_payloads.items[self.interner.pool.payloadOf(result)];
            metadata.has_literal_types = payload.has_literal_types;
            metadata.is_method = payload.is_method;
            metadata.has_parameter_declaration_origin = payload.has_parameter_declaration_origin;
            if (preserved.items.len != 0) {
                const start: u32 = @intCast(self.interner.pool.type_arg_pool.items.len);
                try self.interner.reserveLent(.type_arg_pool, preserved.items.len);
                self.interner.pool.type_arg_pool.appendSliceAssumeCapacity(preserved.items);
                const destination = &self.interner.pool.signature_payloads.items[self.interner.pool.payloadOf(result)];
                destination.type_params_start = start;
                destination.type_params_len = @intCast(preserved.items.len);
            }
            if (self.signature_metadata) |owner| {
                if (owner.retain_transformed) |retain| {
                    inherited.type_parameters = preserved.items;
                    try retain(owner.context, self.gpa, result, inherited);
                }
            }
            return result;
        }
        return t;
    }

    fn validOrUnknown(self: *Engine, t: TypeId) TypeId {
        return if (t < self.interner.pool.typeCount()) t else Primitive.unknown;
    }

    fn signatureTypeParameters(self: *Engine, signature: TypeId) []const TypeId {
        if (self.signature_metadata) |owner| {
            if (owner.type_parameters) |parameters| {
                const declared = parameters(owner.context, signature);
                if (declared.len != 0) return declared;
            }
        }
        if (!self.interner.isSignature(signature)) return &.{};
        const payload = self.pool().signature_payloads.items[self.pool().payloadOf(signature)];
        return self.pool().type_arg_pool.items[payload.type_params_start..][0..payload.type_params_len];
    }

    fn typeParameterConstraint(self: *Engine, t: TypeId) ?TypeId {
        return self.interner.typeParameterConstraint(t);
    }

    fn typeParameterConstraintReaches(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        const constraint = self.typeParameterConstraint(source) orelse return false;
        if (constraint == source) return false;
        // A source constraint can be an intersection, union or another
        // parameter. Use the ordinary relation and its cycle handling so
        // S extends T & { x: number } retains the proof that S satisfies T.
        return self.isRelated(constraint, target);
    }

    /// The `T` of an optional parameter's type, `T | undefined`.
    fn optionalTypeParameter(self: *Engine, t: TypeId) ?TypeId {
        if (t < Primitive.first_dynamic or t >= self.pool().typeCount() or !self.pool().flagsOf(t).is_union) return null;
        var parameter: ?TypeId = null;
        for (self.interner.unionMembers(t)) |member| {
            if (member == Primitive.undefined_t) continue;
            if (parameter != null or !self.interner.isDirectTypeParameter(member)) return null;
            parameter = member;
        }
        return parameter;
    }

    fn mappedTp(t: TypeId, map: []const TpPair) ?TypeId {
        for (map) |pair| {
            if (pair.from == t) return pair.to;
        }
        return null;
    }

    /// Function-signature assignability:
    ///
    ///   source: (P1', P2') => R'
    ///   target: (P1, P2) => R
    ///
    /// Source assigns to target iff:
    ///   * source has at most as many params as target (extras on
    ///     source would mean it expects more than callers supply),
    ///   * each `target.params[i]` is assignable to `source.params[i]`
    ///     (CONTRAVARIANT — caller passes in the target's input type),
    ///   * source return is assignable to target return (COVARIANT).
    ///
    /// `any` on either side flows in both directions per tsc.
    ///
    /// Generic signatures relate owned binders through their roles in the
    /// call surface. The inferred substitution is retained while comparing
    /// parameters, constraints and returns, including nested callbacks.
    fn computeSignatureAssignable(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        return self.computeSignatureAssignableWithMode(source, target, .{});
    }

    /// Semantic facts that are not encoded by a signature's structural shape.
    /// Owners copy parameter storage before retaining a transformed signature.
    pub const SignatureSemantics = struct {
        minimum_arguments: ?usize = null,
        type_parameters: []const TypeId = &.{},
        has_rest_parameter: bool = false,
        predicate: ?SignaturePredicate = null,
    };

    pub const SignaturePredicate = struct {
        param_index: u16,
        target_type: TypeId,
        is_asserts: bool,
    };

    const SignatureMode = struct {
        strict_params: bool = false,
        bivariant_params: bool = false,
        callback: enum { none, strict, bivariant } = .none,
    };

    const BinderShape = enum { binder, parameter, union_type, intersection, signature, object, tuple, reference, other };

    fn signatureBinderShape(self: *Engine, t: TypeId, binders: []const TypeId) BinderShape {
        if (std.mem.indexOfScalar(TypeId, binders, t) != null) return .binder;
        if (t >= self.pool().typeCount()) return .other;
        const flags = self.pool().flagsOf(t);
        if (flags.is_union) return .union_type;
        if (flags.is_intersection) return .intersection;
        if (flags.is_instantiation) return .reference;
        if (flags.is_tuple) return .tuple;
        if (self.interner.isSignature(t)) return .signature;
        if (flags.is_object_type) return .object;
        if (flags.is_type_parameter) return .parameter;
        return .other;
    }

    /// Infer owned binder correspondence from the call surface, not names or
    /// declaration order: `<T,U>(T,U)=>T` and `<A,B>(B,A)=>B` have the same roles.
    /// This finite walk only reads existing types. In particular it never
    /// expands recursive declarations or interns binders while slices are live.
    fn inferSignatureBinderPairs(
        self: *Engine,
        source: TypeId,
        target: TypeId,
        source_binders: []const TypeId,
        target_binders: []const TypeId,
        map: []TpPair,
        map_len: *usize,
    ) !bool {
        if (source_binders.len == 1 and target_binders.len == 1) {
            std.debug.assert(map_len.* < map.len);
            map[map_len.*] = .{ .from = target_binders[0], .to = source_binders[0] };
            map_len.* += 1;
            return true;
        }
        const Pair = struct { source: TypeId, target: TypeId };
        var work: std.ArrayListUnmanaged(Pair) = .empty;
        defer work.deinit(self.gpa);
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer seen.deinit(self.gpa);
        try work.append(self.gpa, .{ .source = source, .target = target });
        while (work.pop()) |pair| {
            if (pair.source >= self.pool().typeCount() or pair.target >= self.pool().typeCount()) continue;
            const source_owned = std.mem.indexOfScalar(TypeId, source_binders, pair.source) != null;
            const target_owned = std.mem.indexOfScalar(TypeId, target_binders, pair.target) != null;
            if (source_owned or target_owned) {
                if (!source_owned or !target_owned) continue;
                if (mappedTp(pair.target, map[0..map_len.*])) |existing| {
                    if (existing != pair.source) return false;
                    continue;
                }
                for (map[0..map_len.*]) |entry| if (entry.to == pair.source) return false;
                std.debug.assert(map_len.* < map.len);
                map[map_len.*] = .{ .from = pair.target, .to = pair.source };
                map_len.* += 1;
                continue;
            }
            if (pair.source == pair.target) continue;
            const visited = try seen.getOrPut(self.gpa, (@as(u64, pair.source) << 32) | pair.target);
            if (visited.found_existing) continue;
            const shape = self.signatureBinderShape(pair.source, source_binders);
            if (shape != self.signatureBinderShape(pair.target, target_binders)) continue;
            switch (shape) {
                .union_type, .intersection => {
                    const sources = if (shape == .union_type) self.interner.unionMembers(pair.source) else self.interner.intersectionMembers(pair.source);
                    const targets = if (shape == .union_type) self.interner.unionMembers(pair.target) else self.interner.intersectionMembers(pair.target);
                    for (sources) |member| {
                        var candidate: ?TypeId = null;
                        for (targets) |other| if (other == member) {
                            candidate = other;
                            break;
                        };
                        if (candidate == null) {
                            const member_shape = self.signatureBinderShape(member, source_binders);
                            var matches: usize = 0;
                            for (targets) |other| if (self.signatureBinderShape(other, target_binders) == member_shape) {
                                candidate = other;
                                matches += 1;
                            };
                            // An unordered union cannot choose between several
                            // binders with the same role. Other uses can do so.
                            if (matches != 1) continue;
                        }
                        try work.append(self.gpa, .{ .source = member, .target = candidate.? });
                    }
                },
                .signature => {
                    const sources = self.interner.signatureParams(pair.source);
                    const targets = self.interner.signatureParams(pair.target);
                    const count = @min(sources.len, targets.len);
                    for (sources[0..count], targets[0..count]) |a, b| try work.append(self.gpa, .{ .source = a, .target = b });
                    if (self.interner.signatureReturn(pair.source)) |a| {
                        if (self.interner.signatureReturn(pair.target)) |b| try work.append(self.gpa, .{ .source = a, .target = b });
                    }
                },
                .object => {
                    for (self.interner.objectMembers(pair.source)) |member| {
                        if (self.interner.objectMember(pair.target, member.name)) |other| try work.append(self.gpa, .{ .source = member.type, .target = other });
                    }
                    const sources = [_]TypeId{ self.interner.objectStringIndex(pair.source), self.interner.objectNumberIndex(pair.source), self.interner.objectSymbolIndex(pair.source) };
                    const targets = [_]TypeId{ self.interner.objectStringIndex(pair.target), self.interner.objectNumberIndex(pair.target), self.interner.objectSymbolIndex(pair.target) };
                    for (sources, targets) |a, b| {
                        if (a != Primitive.none and b != Primitive.none) try work.append(self.gpa, .{ .source = a, .target = b });
                    }
                },
                .tuple => {
                    const a = self.pool().tuple_payloads.items[self.pool().payloadOf(pair.source)];
                    const b = self.pool().tuple_payloads.items[self.pool().payloadOf(pair.target)];
                    const sources = self.pool().tuple_element_pool.items[a.elements_start..][0..a.elements_len];
                    const targets = self.pool().tuple_element_pool.items[b.elements_start..][0..b.elements_len];
                    const count = @min(sources.len, targets.len);
                    for (sources[0..count], targets[0..count]) |left, right| try work.append(self.gpa, .{ .source = left.type, .target = right.type });
                },
                .reference => {
                    const a = self.pool().instantiation_payloads.items[self.pool().payloadOf(pair.source)];
                    const b = self.pool().instantiation_payloads.items[self.pool().payloadOf(pair.target)];
                    if (a.origin != b.origin or a.args_len != b.args_len) continue;
                    const sources = self.pool().type_arg_pool.items[a.args_start..][0..a.args_len];
                    const targets = self.pool().type_arg_pool.items[b.args_start..][0..b.args_len];
                    for (sources, targets) |left, right| try work.append(self.gpa, .{ .source = left, .target = right });
                },
                else => {},
            }
        }
        // Unused binders have no observed role. Match the remaining ones in
        // declaration order without displacing any correspondence above.
        for (target_binders) |parameter| {
            if (mappedTp(parameter, map[0..map_len.*]) != null) continue;
            for (source_binders) |other| {
                var used = false;
                for (map[0..map_len.*]) |entry| if (entry.to == other) {
                    used = true;
                    break;
                };
                if (used) continue;
                std.debug.assert(map_len.* < map.len);
                map[map_len.*] = .{ .from = parameter, .to = other };
                map_len.* += 1;
                break;
            }
        }
        return true;
    }

    /// Return target-to-source binder correspondence for a pair of generic
    /// signatures. The caller owns the returned slice through `allocator`.
    /// Checker alpha relations and structural relations share this inference.
    pub fn inferSignatureTypeParameterPairs(
        self: *Engine,
        allocator: std.mem.Allocator,
        source: TypeId,
        target: TypeId,
        source_type_parameters: []const TypeId,
        target_type_parameters: []const TypeId,
    ) error{OutOfMemory}!?[]TpPair {
        if (source >= self.pool().typeCount() or target >= self.pool().typeCount()) return null;
        if (!self.interner.isSignature(source) or !self.interner.isSignature(target)) return null;
        const source_binders = try allocator.dupe(TypeId, source_type_parameters);
        defer allocator.free(source_binders);
        const target_binders = try allocator.dupe(TypeId, target_type_parameters);
        defer allocator.free(target_binders);
        if (source_binders.len == 0 or source_binders.len != target_binders.len) return null;
        const pairs = try allocator.alloc(TpPair, source_binders.len);
        errdefer allocator.free(pairs);
        var count: usize = 0;
        if (!try self.inferSignatureBinderPairs(source, target, source_binders, target_binders, pairs, &count)) {
            allocator.free(pairs);
            return null;
        }
        std.debug.assert(count == pairs.len);
        return pairs;
    }

    fn computeSignatureAssignableWithMode(
        self: *Engine,
        source: TypeId,
        target: TypeId,
        mode: SignatureMode,
    ) anyerror!bool {
        if (source == target) return true;
        const source_payload = self.interner.pool.signature_payloads.items[self.interner.pool.payloadOf(source)];
        const target_payload = self.interner.pool.signature_payloads.items[self.interner.pool.payloadOf(target)];
        const strict_variance = mode.callback == .none and !mode.bivariant_params and
            (mode.strict_params or (self.strict_function_types and (self.sound_mode or !target_payload.is_method)));
        const raw_source_binders = self.signatureTypeParameters(source);
        var sb_local: [8]TypeId = undefined;
        const sb_alloc = if (raw_source_binders.len > sb_local.len) try self.gpa.alloc(TypeId, raw_source_binders.len) else null;
        defer if (sb_alloc) |owned| self.gpa.free(owned);
        const source_binders = sb_alloc orelse sb_local[0..raw_source_binders.len];
        @memcpy(source_binders, raw_source_binders);

        const raw_target_binders = self.signatureTypeParameters(target);
        var tb_local: [8]TypeId = undefined;
        const tb_alloc = if (raw_target_binders.len > tb_local.len) try self.gpa.alloc(TypeId, raw_target_binders.len) else null;
        defer if (tb_alloc) |owned| self.gpa.free(owned);
        const target_binders = tb_alloc orelse tb_local[0..raw_target_binders.len];
        @memcpy(target_binders, raw_target_binders);
        const has_binder_provider = self.signature_metadata != null and self.signature_metadata.?.type_parameters != null;
        const source_binders_known = has_binder_provider or source_payload.type_params_len != 0;
        const target_binders_known = has_binder_provider or target_payload.type_params_len != 0;
        if (source_payload.is_construct and target_payload.is_construct and
            source_payload.is_abstract_construct and !target_payload.is_abstract_construct)
        {
            return false;
        }
        if (source_payload.has_this_type and source_payload.this_type != Primitive.void_t and
            target_payload.has_this_type)
        {
            const covariant_this = !strict_variance and
                try self.isRelated(source_payload.this_type, target_payload.this_type);
            if (!covariant_this and
                !try self.isRelated(target_payload.this_type, source_payload.this_type)) return false;
        }

        const raw_sp = self.interner.signatureParams(source);
        var sp_local: [16]TypeId = undefined;
        const sp_alloc = if (raw_sp.len > sp_local.len) try self.gpa.alloc(TypeId, raw_sp.len) else null;
        defer if (sp_alloc) |owned| self.gpa.free(owned);
        const sp_raw = sp_alloc orelse sp_local[0..raw_sp.len];
        @memcpy(sp_raw, raw_sp);

        const raw_tp = self.interner.signatureParams(target);
        var tp_local: [16]TypeId = undefined;
        const tp_alloc = if (raw_tp.len > tp_local.len) try self.gpa.alloc(TypeId, raw_tp.len) else null;
        defer if (tp_alloc) |owned| self.gpa.free(owned);
        const tp_raw = tp_alloc orelse tp_local[0..raw_tp.len];
        @memcpy(tp_raw, raw_tp);
        // §4.A.X TS 4.0 — when either signature is a rest signature
        // whose rest type is a known tuple, expand the tuple into
        // positional params so a variadic `(...args: [number, string]) => R`
        // matches a regular `(a: number, b: string) => R` (and vice
        // versa, under variance rules).
        var sp_expanded: std.ArrayListUnmanaged(TypeId) = .empty;
        defer sp_expanded.deinit(self.gpa);
        var tp_expanded: std.ArrayListUnmanaged(TypeId) = .empty;
        defer tp_expanded.deinit(self.gpa);
        const source_rest_tuple_expanded = try self.expandRestTupleParams(source, sp_raw, &sp_expanded);
        const target_rest_tuple_expanded = try self.expandRestTupleParams(target, tp_raw, &tp_expanded);
        const sp: []const TypeId = if (source_rest_tuple_expanded) sp_expanded.items else sp_raw;
        const tp: []const TypeId = if (target_rest_tuple_expanded) tp_expanded.items else tp_raw;
        var source_required: usize = sp.len;
        // A trailing rest parameter (`...args: T[]`) accepts zero
        // arguments, so it never contributes to the source's minimum
        // arity. Drop it before counting trailing optional/undefined-y
        // params — otherwise a variadic source like `(...args: any[]) =>
        // R` (the synthetic call signature of the global `Function`
        // type) would spuriously require one argument and fail against a
        // zero-parameter target like `() => void`. The tuple-rest path
        // already expands its params positionally, so only the
        // unexpanded array-rest case needs this adjustment.
        if (!source_rest_tuple_expanded and source_required > 0 and
            self.rest_signatures != null and self.rest_signatures.?.contains(source))
        {
            source_required -= 1;
        }
        while (source_required > 0) {
            if (!self.typeIncludesUndefined(sp[source_required - 1]) and
                !self.typeIncludesVoid(sp[source_required - 1])) break;
            source_required -= 1;
        }
        // `forEach(cb, thisArg?: any)`: `any` alone does not say that the
        // argument may be left out.
        if (self.signature_metadata) |owner| if (owner.minimum_arguments) |minimum| {
            if (minimum(owner.context, source)) |declared| source_required = @min(source_required, declared);
        };
        // An unexpanded array rest on the target gives it an unbounded
        // effective parameter count. This is tsc's
        // `hasEffectiveRestParameter(target)` arity guard: a fixed source
        // such as `(x: object, i: number) => object` is assignable to
        // `(...args: any[]) => any` even though the target has only one
        // physical parameter node.
        const target_has_unbounded_rest = !target_rest_tuple_expanded and
            self.rest_signatures != null and self.rest_signatures.?.contains(target);
        if (!target_has_unbounded_rest and source_required > tp.len) return false;

        // Small call surfaces remain allocation-free. Larger ones retain all
        // binder correspondences instead of silently truncating at 16.
        const map_capacity = @max(16, @max(@max(sp.len, tp.len), @max(source_binders.len, target_binders.len)));
        var tp_map_stack: [16]TpPair = undefined;
        const tp_map_heap: ?[]TpPair = if (map_capacity > tp_map_stack.len) try self.gpa.alloc(TpPair, map_capacity) else null;
        defer if (tp_map_heap) |owned| self.gpa.free(owned);
        const tp_map_buf: []TpPair = tp_map_heap orelse &tp_map_stack;
        var tp_map_len: usize = 0;
        var source_context_stack: [16]TpPair = undefined;
        const source_context_heap: ?[]TpPair = if (map_capacity > source_context_stack.len) try self.gpa.alloc(TpPair, map_capacity) else null;
        defer if (source_context_heap) |owned| self.gpa.free(owned);
        const source_context_buf: []TpPair = source_context_heap orelse &source_context_stack;
        var source_context_len: usize = 0;

        const owned_binders_aligned = source_binders.len != 0 and source_binders.len == target_binders.len;
        if (owned_binders_aligned) {
            if (!try self.inferSignatureBinderPairs(source, target, source_binders, target_binders, tp_map_buf, &tp_map_len)) return false;
            for (tp_map_buf[0..tp_map_len]) |pair| {
                const source_constraint = self.typeParameterConstraint(pair.to) orelse continue;
                const target_constraint = self.typeParameterConstraint(pair.from) orelse Primitive.unknown;
                const mapped_constraint = try self.substituteTpDeep(target_constraint, tp_map_buf[0..tp_map_len]);
                if (!try self.isRelated(mapped_constraint, source_constraint)) return false;
            }
        }

        const compare_len = @max(sp.len, tp.len);
        var i: usize = 0;
        while (i < compare_len) : (i += 1) {
            const s_pos = self.signatureParamAtComparePosition(source, sp, i, source_rest_tuple_expanded) orelse continue;
            const t_pos = self.signatureParamAtComparePosition(target, tp, i, target_rest_tuple_expanded) orelse continue;
            // A malformed signature can carry an out-of-range parameter
            // TypeId (e.g. a partially-lowered nested generic construct
            // signature); recover to `unknown` rather than indexing the
            // type pool out of bounds, matching `substituteTpDeep`'s
            // `validOrUnknown` idiom above.
            const s_param = self.validOrUnknown(s_pos.ty);
            const t_param = self.validOrUnknown(t_pos.ty);
            const sf = self.pool().flagsOf(s_param);
            const tf = self.pool().flagsOf(t_param);
            // Contextually instantiate a generic source callback
            // against a concrete target callback. Repeated source type
            // params must see the same target type; `g<T>(T, T)` fits
            // `(number, number) => V` but not `(number, string) => V`.
            const source_owned_parameter = !source_binders_known or std.mem.indexOfScalar(TypeId, source_binders, s_param) != null;
            const target_owned_parameter = !target_binders_known or std.mem.indexOfScalar(TypeId, target_binders, t_param) != null;
            if (self.interner.isDirectTypeParameter(s_param) and !self.interner.isDirectTypeParameter(t_param) and source_owned_parameter) {
                if (mappedTp(s_param, source_context_buf[0..source_context_len])) |existing| {
                    if (existing != t_param) return false;
                } else {
                    std.debug.assert(source_context_len < source_context_buf.len);
                    source_context_buf[source_context_len] = .{ .from = s_param, .to = t_param };
                    source_context_len += 1;
                }
            } else if (self.optionalTypeParameter(s_param)) |parameter| {
                // `Boolean` as a callback: `<T>(value?: T) => boolean`.
                if (std.mem.indexOfScalar(TypeId, source_binders, parameter) != null and !self.interner.isDirectTypeParameter(t_param) and
                    mappedTp(parameter, source_context_buf[0..source_context_len]) == null)
                {
                    std.debug.assert(source_context_len < source_context_buf.len);
                    source_context_buf[source_context_len] = .{ .from = parameter, .to = t_param };
                    source_context_len += 1;
                }
            }
            const s_param_ctx = try self.substituteTpDeep(s_param, source_context_buf[0..source_context_len]);
            // Both sides are type-parameters at the same position —
            // unify them as the same tp for the rest of the
            // comparison and skip the assignability check (the
            // caller can pass anything for `T`/`U`, so the param-type
            // constraint is the type-parameter itself).
            if (self.interner.isDirectTypeParameter(s_param) and self.interner.isDirectTypeParameter(t_param) and
                source_owned_parameter and target_owned_parameter)
            {
                if (mappedTp(t_param, tp_map_buf[0..tp_map_len])) |existing| {
                    if (existing != s_param) return false;
                } else {
                    std.debug.assert(tp_map_len < tp_map_buf.len);
                    tp_map_buf[tp_map_len] = .{ .from = t_param, .to = s_param };
                    tp_map_len += 1;
                }
                const s_constraint = self.typeParameterConstraint(s_param);
                const t_constraint_raw = self.typeParameterConstraint(t_param);
                if (!owned_binders_aligned and s_constraint != null) {
                    const t_constraint = try self.substituteTpDeep(t_constraint_raw orelse Primitive.unknown, tp_map_buf[0..tp_map_len]);
                    if (!try self.isRelated(t_constraint, s_constraint.?)) return false;
                }
                continue;
            }
            const t_param_ctx_raw = try self.substituteTpDeep(t_param, tp_map_buf[0..tp_map_len]);
            const s_param_cmp = if (!source_rest_tuple_expanded)
                self.restArrayElementParam(source, sp, s_pos.physical_index, s_param_ctx)
            else
                s_param_ctx;
            const t_param_cmp = if (!target_rest_tuple_expanded)
                self.restArrayElementParam(target, tp, t_pos.physical_index, t_param_ctx_raw)
            else
                t_param_ctx_raw;
            // Strict mode: target's param must be assignable to
            // source's (contravariant). Non-strict: bivariant —
            // accept either direction.
            // A callback parameter is an output position of its containing
            // signature. Relate its signature in the opposite direction and
            // compare its parameters contravariantly, even for methods whose
            // ordinary parameters are bivariant. The mode stops this rule at
            // the next callback boundary and keeps the full arity/return check.
            const source_callback = if (mode.callback == .none) self.singleCallbackSignature(s_param_cmp) else null;
            const target_callback = if (mode.callback == .none) self.singleCallbackSignature(t_param_cmp) else null;
            const callback_eligible = if (self.signature_metadata) |owner|
                source_callback != null and target_callback != null and
                    owner.callback_parameter_eligible(owner.context, source, s_pos.physical_index, source_callback.?.signature) and
                    owner.callback_parameter_eligible(owner.context, target, t_pos.physical_index, target_callback.?.signature)
            else
                source_callback != null and target_callback != null;
            if (callback_eligible and source_callback.?.nullish == target_callback.?.nullish and
                !sf.is_type_parameter and !tf.is_type_parameter)
            {
                if (!try self.computeSignatureAssignableWithMode(target_callback.?.signature, source_callback.?.signature, .{
                    .callback = if (strict_variance) .strict else .bivariant,
                })) return false;
            } else if (mode.callback != .none or strict_variance) {
                if (!try self.isRelated(t_param_cmp, s_param_cmp)) return false;
            } else {
                const ct = try self.isRelated(t_param_cmp, s_param_cmp);
                const co = try self.isRelated(s_param_cmp, t_param_cmp);
                if (!ct and !co) return false;
            }
        }
        const s_ret_raw = self.interner.signatureReturn(source) orelse return true;
        const s_ret = try self.substituteTpDeep(s_ret_raw, source_context_buf[0..source_context_len]);
        const t_ret_raw = self.interner.signatureReturn(target) orelse return true;
        if (self.active_relation == .assignable and t_ret_raw == Primitive.void_t) return true;
        if (self.signature_metadata) |owner| {
            if (owner.predicate(owner.context, target)) |target_predicate| {
                const source_predicate = owner.predicate(owner.context, source) orelse return false;
                if (source_predicate.param_index != target_predicate.param_index or
                    source_predicate.is_asserts != target_predicate.is_asserts) return false;
                if (source_predicate.target_type != target_predicate.target_type) {
                    if (source_predicate.target_type == Primitive.none or target_predicate.target_type == Primitive.none) return false;
                    const source_target = try self.substituteTpDeep(source_predicate.target_type, source_context_buf[0..source_context_len]);
                    const target_target = try self.substituteTpDeep(target_predicate.target_type, tp_map_buf[0..tp_map_len]);
                    if (!try self.isRelated(source_target, target_target)) return false;
                }
            }
        }
        // Substitute target type-parameters with their source
        // counterparts so `<T>(x: T) => T` matches `<U>(x: U) => U`
        // even though `T` and `U` intern to distinct ids.
        const t_ret = try self.substituteTpDeep(t_ret_raw, tp_map_buf[0..tp_map_len]);
        if (mode.callback == .bivariant and try self.isRelated(t_ret, s_ret)) return true;
        return self.isRelated(s_ret, t_ret);
    }

    const CallbackSignature = struct { signature: TypeId, nullish: u2 = 0 };

    fn singleCallbackSignature(self: *Engine, t: TypeId) ?CallbackSignature {
        if (t >= self.pool().typeCount()) return null;
        if (self.pool().flagsOf(t).is_union) {
            var result: ?CallbackSignature = null;
            var nullish: u2 = 0;
            for (self.interner.unionMembers(t)) |member| {
                if (member == Primitive.null_t) {
                    nullish |= 1;
                } else if (member == Primitive.undefined_t) {
                    nullish |= 2;
                } else {
                    if (result != null) return null;
                    result = self.singleCallbackSignature(member) orelse return null;
                }
            }
            if (result) |*callback| callback.nullish |= nullish;
            return result;
        }
        if (self.interner.isSignature(t)) {
            return if (self.interner.pool.signature_payloads.items[self.pool().payloadOf(t)].is_construct) null else .{ .signature = t };
        }
        if (!self.pool().flagsOf(t).is_object_type) return null;
        const si = self.string_interner orelse return null;
        var signature: ?TypeId = null;
        for (self.interner.objectMembers(t)) |member| {
            const name = si.getOptional(member.name) orelse return null;
            if (!std.mem.eql(u8, name, "__call")) return null;
            if (signature != null or !self.interner.isSignature(member.type)) return null;
            signature = member.type;
        }
        if (self.interner.objectStringIndex(t) != Primitive.none or
            self.interner.objectNumberIndex(t) != Primitive.none or
            self.interner.objectSymbolIndex(t) != Primitive.none) return null;
        return if (signature) |sig| .{ .signature = sig } else null;
    }

    /// Collect the property names + types that `source` exposes as an
    /// object. For an intersection source we merge members from every
    /// object constituent (later constituents win on name collision,
    /// matching tsc's `getPropertiesOfType` last-wins for intersections
    /// well enough for discriminant matching). Returns owned slices the
    /// caller must free.
    const SourceProp = struct { name: types.StringId, type: TypeId };

    fn collectSourceProps(self: *Engine, source: TypeId) anyerror![]SourceProp {
        var list: std.ArrayListUnmanaged(SourceProp) = .empty;
        errdefer list.deinit(self.gpa);
        const sf = self.pool().flagsOf(source);
        if (sf.is_object_type) {
            for (self.interner.objectMembers(source)) |m| {
                try list.append(self.gpa, .{ .name = m.name, .type = m.type });
            }
        } else if (sf.is_intersection) {
            for (self.interner.intersectionMembers(source)) |member_t| {
                if (member_t >= self.pool().typeCount()) continue;
                if (!self.pool().flagsOf(member_t).is_object_type) continue;
                for (self.interner.objectMembers(member_t)) |m| {
                    var replaced = false;
                    for (list.items) |*existing| {
                        if (existing.name == m.name) {
                            existing.type = m.type;
                            replaced = true;
                            break;
                        }
                    }
                    if (!replaced) try list.append(self.gpa, .{ .name = m.name, .type = m.type });
                }
            }
        }
        return list.toOwnedSlice(self.gpa);
    }

    /// True when `name` is a discriminant property of the union `target`:
    /// every constituent that is an object type declares `name`, the
    /// per-constituent types are not all identical (non-uniform), and
    /// each is a unit/literal type (literal, enum literal, or the
    /// `null`/`undefined`/`true`/`false`/`void` unit primitives).
    /// Mirrors tsc's `isDiscriminantProperty` /
    /// `CheckFlagsNonUniformAndLiteral` gate (relater.go:1085).
    fn isPlainFlattenableObject(self: *Engine, t: TypeId) bool {
        if (t >= self.pool().typeCount()) return false;
        const flags = self.pool().flagsOf(t);
        if (!flags.is_object_type or flags.is_union or flags.is_intersection or flags.is_signature or flags.is_mapped) return false;
        return self.interner.objectStringIndex(t) == Primitive.none and
            self.interner.objectNumberIndex(t) == Primitive.none and
            self.interner.objectSymbolIndex(t) == Primitive.none;
    }

    /// tsc's getIntersectionType distributes `A & (B | C)` into
    /// `(A & B) | (A & C)`, so a discriminated target such as
    /// `{ kind: E.A } | ({ kind: E.B } & ({ id?: undefined } | { id: number }))`
    /// exposes `kind` and `id` on every constituent. Flatten such
    /// constituents into single object types; give up (null) on anything
    /// that is not a plain property bag.
    fn distributeDiscriminatedTargetIntersections(self: *Engine, target: TypeId) anyerror!?TypeId {
        if (target >= self.pool().typeCount() or !self.pool().flagsOf(target).is_union) return null;
        const target_members = try self.gpa.dupe(TypeId, self.interner.unionMembers(target));
        defer self.gpa.free(target_members);
        var saw_intersection = false;
        for (target_members) |member| {
            if (member < self.pool().typeCount() and self.pool().flagsOf(member).is_intersection) saw_intersection = true;
        }
        if (!saw_intersection) return null;

        var out: std.ArrayListUnmanaged(TypeId) = .empty;
        defer out.deinit(self.gpa);
        for (target_members) |member| {
            if (member >= self.pool().typeCount()) return null;
            if (!self.pool().flagsOf(member).is_intersection) {
                try out.append(self.gpa, member);
                continue;
            }
            const parts = try self.gpa.dupe(TypeId, self.interner.intersectionMembers(member));
            defer self.gpa.free(parts);
            // Each part contributes a list of alternatives. Snapshot union
            // slices before interning intersections in the cartesian loop can
            // relocate `member_pool`.
            var alternatives = try self.gpa.alloc([]const TypeId, parts.len);
            defer self.gpa.free(alternatives);
            var owned_alternatives = try self.gpa.alloc(?[]TypeId, parts.len);
            defer {
                for (owned_alternatives) |maybe_owned| if (maybe_owned) |slice| self.gpa.free(slice);
                self.gpa.free(owned_alternatives);
            }
            @memset(owned_alternatives, null);
            var product: usize = 1;
            for (parts, 0..) |part, i| {
                if (part >= self.pool().typeCount()) return null;
                if (self.pool().flagsOf(part).is_union) {
                    const options = self.interner.unionMembers(part);
                    for (options) |option| if (!self.isPlainFlattenableObject(option)) return null;
                    const copied = try self.gpa.dupe(TypeId, options);
                    owned_alternatives[i] = copied;
                    alternatives[i] = copied;
                } else {
                    if (!self.isPlainFlattenableObject(part)) return null;
                    alternatives[i] = parts[i .. i + 1];
                }
                product *= alternatives[i].len;
                if (product > 25) return null;
            }
            var combination: usize = 0;
            while (combination < product) : (combination += 1) {
                var merged: std.ArrayListUnmanaged(types.ObjectMember) = .empty;
                defer merged.deinit(self.gpa);
                var rest = combination;
                for (alternatives) |options| {
                    const chosen = options[rest % options.len];
                    rest /= options.len;
                    const raw_props = self.interner.objectMembers(chosen);
                    var props_local: [16]types.ObjectMember = undefined;
                    const props_alloc = if (raw_props.len > props_local.len) try self.gpa.alloc(types.ObjectMember, raw_props.len) else null;
                    defer if (props_alloc) |owned| self.gpa.free(owned);
                    const props = props_alloc orelse props_local[0..raw_props.len];
                    @memcpy(props, raw_props);
                    for (props) |property| {
                        var found = false;
                        for (merged.items) |*existing| {
                            if (!memberKeysEqual(existing.*, property)) continue;
                            found = true;
                            existing.type = self.interner.internIntersection(&.{ existing.type, property.type }) catch return error.OutOfMemory;
                            existing.is_optional = existing.is_optional and property.is_optional;
                            existing.is_readonly = existing.is_readonly or property.is_readonly;
                            break;
                        }
                        if (!found) try merged.append(self.gpa, property);
                    }
                }
                try out.append(self.gpa, self.interner.internObjectType(merged.items) catch return error.OutOfMemory);
            }
        }
        return self.interner.internUnion(out.items) catch return error.OutOfMemory;
    }

    fn isDiscriminantProperty(self: *Engine, target_union: TypeId, name: types.StringId) bool {
        const members = self.interner.unionMembers(target_union);
        var first_type: TypeId = Primitive.none;
        var saw_any = false;
        var non_uniform = false;
        var has_literal = false;
        for (members) |constituent| {
            if (constituent >= self.pool().typeCount()) return false;
            const cf = self.pool().flagsOf(constituent);
            if (!cf.is_object_type) return false;
            const pt = self.interner.objectMember(constituent, name) orelse return false;
            // tsc's `CheckFlagsHasLiteralType` is OR'd across the
            // constituents' property types: it is enough that ONE
            // constituent contributes a unit/literal type. A
            // non-literal constituent (e.g. `value: number` alongside
            // `value: undefined`) does not disqualify the property —
            // mirrors `{ value: number } | { value: undefined }` in the
            // GH58603 `Foo` discriminated union.
            if (self.typeContainsUnit(pt)) has_literal = true;
            if (!saw_any) {
                first_type = pt;
                saw_any = true;
            } else if (pt != first_type) {
                non_uniform = true;
            }
        }
        return saw_any and non_uniform and has_literal;
    }

    /// True when `t` is a unit type, or a union with at least one unit
    /// member. Mirrors the per-constituent `isLiteralType` test tsc
    /// applies when computing `CheckFlagsHasLiteralType` for a synthetic
    /// union property.
    fn typeContainsUnit(self: *Engine, t: TypeId) bool {
        if (self.isUnitType(t)) return true;
        if (t < self.pool().typeCount() and self.pool().flagsOf(t).is_union) {
            for (self.interner.unionMembers(t)) |m| {
                if (self.isUnitType(m)) return true;
            }
        }
        return false;
    }

    /// A "unit" type in tsc's sense: a single concrete value type. We
    /// accept literal/enum-literal types plus the unit primitives that
    /// participate in discriminants (`true`, `false`, `null`,
    /// `undefined`, `void`). Bare `boolean`/`string`/`number` are NOT
    /// unit types.
    fn isUnitType(self: *Engine, t: TypeId) bool {
        if (t == Primitive.true_lit or t == Primitive.false_lit or
            t == Primitive.null_t or t == Primitive.undefined_t or
            t == Primitive.void_t) return true;
        if (t >= self.pool().typeCount()) return false;
        const f = self.pool().flagsOf(t);
        return f.is_literal or f.is_enum_literal;
    }

    /// Distribute a type over its union members for the discriminant
    /// cartesian product. A non-union type distributes to a single
    /// element. Returns an owned slice.
    fn distributeType(self: *Engine, t: TypeId) anyerror![]TypeId {
        // `boolean` is the union `true | false` in tsc; distribute it so
        // a `done: boolean` source discriminant matches `true`/`false`
        // constituents (IteratorResult pattern).
        if (t == Primitive.boolean_t) {
            const pair = try self.gpa.alloc(TypeId, 2);
            pair[0] = Primitive.true_lit;
            pair[1] = Primitive.false_lit;
            return pair;
        }
        if (t < self.pool().typeCount() and self.pool().flagsOf(t).is_union) {
            return self.gpa.dupe(TypeId, self.interner.unionMembers(t));
        }
        if (self.enum_member_union) |hook| {
            if (try hook.resolve(hook.context, t)) |members| {
                if (members < self.pool().typeCount() and self.pool().flagsOf(members).is_union)
                    return self.gpa.dupe(TypeId, self.interner.unionMembers(members));
            }
        }
        const one = try self.gpa.alloc(TypeId, 1);
        one[0] = t;
        return one;
    }

    /// Port of tsc's `typeRelatedToDiscriminatedType` (relater.go:3962).
    /// Source is an object/intersection, target is a union. Returns true
    /// when, for every combination of source's discriminant property
    /// values, there is a matching target constituent, and the
    /// non-discriminant properties of every matched constituent are
    /// satisfied by source.
    fn typeRelatedToDiscriminatedType(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        if (try self.distributeDiscriminatedTargetIntersections(target)) |normalized| {
            if (normalized != target and normalized < self.pool().typeCount() and self.pool().flagsOf(normalized).is_union)
                return self.typeRelatedToDiscriminatedType(source, normalized);
        }
        const source_props = try self.collectSourceProps(source);
        defer self.gpa.free(source_props);
        if (source_props.len == 0) return false;

        // 1. Filter to source props that are discriminants of target.
        var disc: std.ArrayListUnmanaged(SourceProp) = .empty;
        defer disc.deinit(self.gpa);
        for (source_props) |sp| {
            if (self.isDiscriminantProperty(target, sp.name)) {
                try disc.append(self.gpa, sp);
            }
        }
        if (disc.items.len == 0) return false;

        // 2. Compute discriminant value sets + combination count (cap 25).
        var num_combinations: usize = 1;
        var disc_types = try self.gpa.alloc([]TypeId, disc.items.len);
        var built: usize = 0;
        defer {
            var i: usize = 0;
            while (i < built) : (i += 1) self.gpa.free(disc_types[i]);
            self.gpa.free(disc_types);
        }
        for (disc.items, 0..) |sp, i| {
            const dist = try self.distributeType(sp.type);
            disc_types[i] = dist;
            built += 1;
            if (dist.len == 0) return false;
            num_combinations *= dist.len;
            if (num_combinations > 25) return false;
        }

        const target_members = self.interner.unionMembers(target);
        const target_snapshot = try self.gpa.dupe(TypeId, target_members);
        defer self.gpa.free(target_snapshot);

        // 3. Build the cartesian product; for each combination find at
        //    least one matching target constituent. Track all matches.
        var matching: std.ArrayListUnmanaged(TypeId) = .empty;
        defer matching.deinit(self.gpa);

        var combination = try self.gpa.alloc(TypeId, disc.items.len);
        defer self.gpa.free(combination);

        var c: usize = 0;
        while (c < num_combinations) : (c += 1) {
            // Decode combination index into per-discriminant choices.
            var n = c;
            var j: usize = disc.items.len;
            while (j > 0) {
                j -= 1;
                const len = disc_types[j].len;
                combination[j] = disc_types[j][n % len];
                n /= len;
            }
            var has_match = false;
            for (target_snapshot) |t| {
                if (t >= self.pool().typeCount()) continue;
                if (!self.pool().flagsOf(t).is_object_type) continue;
                var all_disc_ok = true;
                for (disc.items, 0..) |sp, i| {
                    const tpi = self.interner.objectMemberInfo(t, sp.name) orelse {
                        all_disc_ok = false;
                        break;
                    };
                    // Compare the chosen combination value (a unit type)
                    // to the target's discriminant property type. An
                    // optional target discriminant accepts `undefined`
                    // (its declared type implicitly includes it under
                    // strictNullChecks) — mirrors tsc matching the
                    // `undefined` combination of `{ color?: 'yellow' }`.
                    const tp = try self.effectiveOptionalMemberType(tpi);
                    if (!try self.isRelated(combination[i], tp)) {
                        all_disc_ok = false;
                        break;
                    }
                }
                if (all_disc_ok) {
                    var already = false;
                    for (matching.items) |existing| {
                        if (existing == t) {
                            already = true;
                            break;
                        }
                    }
                    if (!already) try matching.append(self.gpa, t);
                    has_match = true;
                }
            }
            if (!has_match) return false;
        }

        // 4. For every matched constituent, the non-discriminant
        //    properties must relate (source ⊑ constituent, skipping the
        //    discriminant props which were handled per-combination).
        for (matching.items) |t| {
            if (!try self.nonDiscriminantPropertiesRelated(source, t, disc.items)) return false;
        }
        return true;
    }

    /// Check that source satisfies all of target constituent `t`'s
    /// properties except the discriminant ones (which were validated
    /// per-combination). Excess source props are fine.
    fn nonDiscriminantPropertiesRelated(
        self: *Engine,
        source: TypeId,
        t: TypeId,
        disc: []const SourceProp,
    ) anyerror!bool {
        const source_props = try self.collectSourceProps(source);
        defer self.gpa.free(source_props);
        const target_members = try self.gpa.dupe(types.ObjectMember, self.interner.objectMembers(t));
        defer self.gpa.free(target_members);
        for (target_members) |tm| {
            var is_disc = false;
            for (disc) |d| {
                if (d.name == tm.name) {
                    is_disc = true;
                    break;
                }
            }
            if (is_disc) continue;
            // Find source property of the same name.
            var found_type: ?TypeId = null;
            for (source_props) |sp| {
                if (sp.name == tm.name) {
                    found_type = sp.type;
                    break;
                }
            }
            if (found_type) |st| {
                const effective_target = try self.effectiveOptionalMemberType(tm);
                if (!try self.isRelated(st, effective_target)) return false;
            } else {
                // Missing on source: fine only if optional.
                if (!tm.is_optional) return false;
            }
        }
        return true;
    }

    /// A type whose members are compared, and what `this` means in them.
    const Receiver = struct { container: TypeId, this_type: TypeId };

    fn bindReceiver(self: *Engine, member: TypeId, receiver: Receiver) anyerror!TypeId {
        const hook = self.receiver_binding orelse return member;
        return hook.bind(hook.context, member, receiver.container, receiver.this_type);
    }

    /// Structural object-type assignability per TypeScript's
    /// "duck typing" rule:
    ///
    ///   For every required property `p: T` on `target`, `source`
    ///   must declare `p: S` such that `S` is assignable to `T`.
    ///   Optional `target` properties may be missing on `source`.
    ///   Excess `source` properties are allowed (object-literal
    ///   "fresh"-type checks happen at the call-site, not here).
    ///   Method-vs-property mismatch is not yet enforced (Phase 6).
    fn computeObjectAssignable(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        return self.computeObjectAssignableAs(source, target, source);
    }

    /// `source_this` is what `this` means in the source members. It differs
    /// from `source` when a type parameter relates through its constraint.
    fn computeObjectAssignableAs(self: *Engine, source: TypeId, target: TypeId, source_this: TypeId) anyerror!bool {
        // Recursive relation checks may intern optional unions and grow the
        // type pool. Own both member lists before that can invalidate the
        // interner-backed slices used throughout this function.
        const raw_target_members = self.interner.objectMembers(target);
        var target_local: [48]types.ObjectMember = undefined;
        const target_alloc = if (raw_target_members.len > target_local.len) try self.gpa.alloc(types.ObjectMember, raw_target_members.len) else null;
        defer if (target_alloc) |owned| self.gpa.free(owned);
        const target_members = target_alloc orelse target_local[0..raw_target_members.len];
        @memcpy(target_members, raw_target_members);

        const raw_source_members = self.interner.objectMembers(source);
        var source_local: [48]types.ObjectMember = undefined;
        const source_alloc = if (raw_source_members.len > source_local.len) try self.gpa.alloc(types.ObjectMember, raw_source_members.len) else null;
        defer if (source_alloc) |owned| self.gpa.free(owned);
        const source_members = source_alloc orelse source_local[0..raw_source_members.len];
        @memcpy(source_members, raw_source_members);
        const target_str_idx = self.interner.objectStringIndex(target);
        const target_num_idx = self.interner.objectNumberIndex(target);
        const target_sym_idx = self.interner.objectSymbolIndex(target);
        const source_str_idx = self.interner.objectStringIndex(source);
        const source_num_idx = self.interner.objectNumberIndex(source);
        const source_sym_idx = self.interner.objectSymbolIndex(source);
        if (source_num_idx != Primitive.none and
            self.fixedTupleLength(target) != null and
            self.fixedTupleLength(source) == null and
            self.targetHasRequiredNumericMembers(target))
        {
            return false;
        }
        if (target_members.len > 0 and source_members.len > 0 and
            target_str_idx == Primitive.none and
            target_num_idx == Primitive.none and
            target_sym_idx == Primitive.none)
        {
            var target_has_required = false;
            var has_common_member = false;
            for (target_members) |tm| {
                if (!tm.is_optional) {
                    target_has_required = true;
                    break;
                }
                if (!has_common_member) {
                    for (source_members) |sm| {
                        if (memberKeysEqual(sm, tm)) {
                            has_common_member = true;
                            break;
                        }
                    }
                }
            }
            if (!target_has_required and !has_common_member) return false;
        }
        // Explicit index signatures remain covariant when null checking is
        // disabled. Nullability only changes the effective member types; it
        // does not make `B[]` assignable to `A[]` when B is unrelated to A.
        if (!self.strict_null_checks) {
            if (target_str_idx != Primitive.none and source_str_idx != Primitive.none and
                !try self.isRelated(source_str_idx, target_str_idx))
            {
                return false;
            }
            const source_num_idx_alt = if (source_num_idx != Primitive.none) source_num_idx else source_str_idx;
            if (target_num_idx != Primitive.none and source_num_idx_alt != Primitive.none and
                !try self.isRelated(source_num_idx_alt, target_num_idx))
            {
                return false;
            }
            if (target_sym_idx != Primitive.none and source_sym_idx != Primitive.none and
                !try self.isRelated(source_sym_idx, target_sym_idx))
            {
                return false;
            }
        }
        if (self.strict_null_checks) {
            const source_members_for_index = source_members;
            const target_has_any_string_index = self.active_relation == .assignable and Primitive.isAnyLike(target_str_idx);
            if (target_str_idx != Primitive.none and !target_has_any_string_index) {
                // Prefer a structural indexer; otherwise — but only
                // when the source actually has named members — every
                // named property must be assignable to the target's
                // index value type. Without this fallback, object
                // literals like `{ y: '' }` were wrongly rejected
                // against `{ [x: string]: string }` because the
                // literal doesn't carry an explicit string indexer
                // of its own. A source with NO members (eg another
                // indexer-only type like `{ [i: number]: T }`) still
                // can't satisfy a string indexer — keep the original
                // rejection path so `indexSignatureTypeInference.ts`
                // continues to flag `stringMapToArray(numberMap)`.
                // Pins `multipleStringIndexers.ts(18,5)`.
                if (source_str_idx != Primitive.none) {
                    if (!try self.isRelated(source_str_idx, target_str_idx)) return false;
                } else if (self.implicit_index_excluded_types != null and self.implicit_index_excluded_types.?.contains(source)) {
                    return false;
                } else if (source_num_idx != Primitive.none) {
                    return false;
                } else if (source_members_for_index.len == 0) {
                    return false;
                } else {
                    for (source_members_for_index) |sm| {
                        if (self.string_interner) |sint| {
                            if (sint.getOptional(sm.name)) |name_bytes| {
                                if (std.mem.startsWith(u8, name_bytes, "Symbol.") or
                                    std.mem.startsWith(u8, name_bytes, "[computed:"))
                                {
                                    continue;
                                }
                            }
                        }
                        // An optional property may be missing, which a
                        // dictionary allows, even when its type spells out
                        // `undefined` (`{ ...(on && { a: 'x' }) }`).
                        const present_t = if (sm.is_optional and sm.type != Primitive.undefined_t)
                            try self.withoutUndefined(sm.type)
                        else
                            sm.type;
                        if (!try self.isRelated(present_t, target_str_idx)) return false;
                    }
                }
            }
            if (target_num_idx != Primitive.none and
                !(target_has_any_string_index and Primitive.isAnyLike(target_num_idx)))
            {
                // Number indexers accept either a matching source
                // indexer, the source's string indexer (numeric keys
                // collapse to strings at runtime), or every
                // numeric-named source property when the source is
                // a literal-shaped object with members.
                // Pins `multipleNumericIndexers.ts(18,5)`.
                const source_idx_alt = if (source_num_idx != Primitive.none) source_num_idx else source_str_idx;
                if (source_idx_alt != Primitive.none) {
                    if (!try self.isRelated(source_idx_alt, target_num_idx)) return false;
                } else if (source_members_for_index.len == 0) {
                    return false;
                } else if (self.string_interner) |sint| {
                    var saw_numeric_member = false;
                    for (source_members_for_index) |sm| {
                        const name_bytes = sint.getOptional(sm.name) orelse continue;
                        if (!isNumericName(name_bytes)) continue;
                        saw_numeric_member = true;
                        // A numeric-named optional property contributes its
                        // implicit `| undefined` to the number-index check
                        // under strictNullChecks: `{ 1?: string }` is NOT
                        // assignable to `{ [key: number]: string }` because
                        // `obj[1]` may be `undefined`. (The string-index
                        // loop above intentionally keeps the bare declared
                        // type — tsc exempts optional properties' implicit
                        // undefined for string/dictionary indexers.) Mirrors
                        // `optionalPropertyAssignableToStringIndexSignature.ts`.
                        const sm_eff = try self.effectiveOptionalMemberType(sm);
                        if (!try self.isRelated(sm_eff, target_num_idx)) return false;
                    }
                    // A source that satisfies the string indexer has an
                    // implicit index signature, which covers no such member.
                    if (!saw_numeric_member and (target_str_idx == Primitive.none or target_has_any_string_index)) return false;
                }
            }
            if (target_sym_idx != Primitive.none) {
                if (source_sym_idx != Primitive.none) {
                    if (!try self.isRelated(source_sym_idx, target_sym_idx)) return false;
                } else if (self.string_interner) |sint| {
                    var saw_symbol_member = false;
                    for (source_members_for_index) |sm| {
                        const name_bytes = sint.getOptional(sm.name) orelse continue;
                        if (!std.mem.startsWith(u8, name_bytes, "Symbol.") and
                            !std.mem.startsWith(u8, name_bytes, "[computed:")) continue;
                        saw_symbol_member = true;
                        if (!try self.isRelated(sm.type, target_sym_idx)) return false;
                    }
                    if (!saw_symbol_member and (target_str_idx == Primitive.none or target_has_any_string_index)) return false;
                } else {
                    return false;
                }
            }
        }
        // In Home sound mode (#784), mutable arrays (`T[]`) are invariant in
        // their element type; `readonly T[]` targets remain covariant.
        if (self.sound_mode and
            source_num_idx != Primitive.none and
            target_num_idx != Primitive.none and
            self.interner.objectIsArrayType(source) and
            self.interner.objectIsArrayType(target) and
            !self.objectLengthIsReadonly(target) and
            !try self.isRelated(target_num_idx, source_num_idx))
        {
            self.sound_violation = .unsound_variance;
            return false;
        }
        // Build an O(|source|) name -> index map for large objects so
        // checking |target| members against |source| runs in O(|source| + |target|)
        // rather than O(|source| * |target|). Duplicate keys fall back to scanning.
        const MULTI_MEMBER: usize = std.math.maxInt(usize);
        var src_member_map: std.AutoHashMapUnmanaged(types.StringId, usize) = .empty;
        defer src_member_map.deinit(self.gpa);
        const use_src_map = source_members.len > 16 and target_members.len > 4 and membersHaveOnlyNamedKeys(source_members);
        if (use_src_map) {
            try src_member_map.ensureTotalCapacity(self.gpa, @intCast(source_members.len));
            for (source_members, 0..) |sm, si| {
                const gop = src_member_map.getOrPutAssumeCapacity(sm.name);
                if (!gop.found_existing) {
                    gop.value_ptr.* = si;
                } else {
                    gop.value_ptr.* = MULTI_MEMBER;
                }
            }
        }
        for (target_members) |tm| {
            const source_receiver: Receiver = .{ .container = source, .this_type = source_this };
            const target_receiver: Receiver = .{ .container = target, .this_type = target };
            const candidates = if (use_src_map) blk: {
                const mapped = src_member_map.get(tm.name) orelse break :blk source_members[0..0];
                break :blk if (mapped == MULTI_MEMBER) source_members else source_members[mapped .. mapped + 1];
            } else source_members;
            switch (try self.matchSourceMemberToTargetFromMembers(candidates, source_receiver, tm, target_receiver)) {
                .matched_ok => continue,
                .matched_incompatible => return false,
                .not_found => {},
            }
            // No same-named member on source. For purely numeric
            // property names ("0", "1", …) fall back to source's
            // number-key indexer when wired. This is what makes
            // array-literal → tuple assignability work — the literal
            // lowers to `Array<T>`-shape (only `length` + indexer)
            // while the tuple target carries positional "0", "1", …
            // members.
            if (tm.is_optional) continue;
            if (self.function_interface) |hook| {
                if (!self.isCallOrConstructMember(tm.name) and self.sourceHasCallOrConstructSignature(source)) {
                    if (try hook.resolve(hook.context)) |function_t| {
                        if (function_t != source and try self.functionMemberAssignable(function_t, tm, target)) continue;
                    }
                }
            }
            if (source_num_idx != Primitive.none and self.string_interner != null) {
                if (self.string_interner.?.getOptional(tm.name)) |name_bytes| if (isNumericName(name_bytes)) {
                    if (!try self.isRelated(source_num_idx, tm.type)) return false;
                    continue;
                };
            }
            return false;
        }
        return true;
    }

    fn sourceObjectHasMemberNamed(self: *Engine, source: TypeId, name: types.StringId) bool {
        return sourceObjectMembersHaveName(self.interner.objectMembers(source), name);
    }

    fn sourceObjectMembersHaveName(source_members: []const types.ObjectMember, name: types.StringId) bool {
        for (source_members) |sm| if (sm.name == name) return true;
        return false;
    }

    fn lengthStringId(self: *Engine) ?types.StringId {
        const si = self.string_interner orelse return null;
        if (self.cached_length_interner != si) {
            self.cached_length_interner = si;
            self.cached_length_id = si.lookup("length");
        } else if (self.cached_length_id == null) {
            self.cached_length_id = si.lookup("length");
        }
        return self.cached_length_id;
    }

    fn fixedTupleLength(self: *Engine, t: TypeId) ?u64 {
        if (t >= self.pool().typeCount()) return null;
        if (!self.pool().flagsOf(t).is_object_type) return null;
        const length_id = self.lengthStringId() orelse return null;
        for (self.interner.objectMembers(t)) |m| {
            if (m.name != length_id) continue;
            const lit = self.interner.literalOfOrNull(m.type) orelse return null;
            return switch (lit) {
                .number_lit => |bits| blk: {
                    const fv: f64 = @bitCast(bits);
                    if (fv < 0 or fv != @floor(fv) or fv > 1024) break :blk null;
                    break :blk @intFromFloat(fv);
                },
                else => null,
            };
        }
        return null;
    }

    fn targetHasRequiredNumericMembers(self: *Engine, target: TypeId) bool {
        const si = self.string_interner orelse return false;
        for (self.interner.objectMembers(target)) |tm| {
            if (tm.is_optional) continue;
            const name = si.getOptional(tm.name) orelse continue;
            if (isNumericName(name)) return true;
        }
        return false;
    }

    fn computeIntersectionObjectAssignable(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        const raw_source_members = self.interner.intersectionMembers(source);
        var source_local: [8]TypeId = undefined;
        const source_alloc = if (raw_source_members.len > source_local.len) try self.gpa.alloc(TypeId, raw_source_members.len) else null;
        defer if (source_alloc) |owned| self.gpa.free(owned);
        const source_members = source_alloc orelse source_local[0..raw_source_members.len];
        @memcpy(source_members, raw_source_members);

        const raw_target_members = self.interner.objectMembers(target);
        var target_local: [16]types.ObjectMember = undefined;
        const target_alloc = if (raw_target_members.len > target_local.len) try self.gpa.alloc(types.ObjectMember, raw_target_members.len) else null;
        defer if (target_alloc) |owned| self.gpa.free(owned);
        const target_members = target_alloc orelse target_local[0..raw_target_members.len];
        @memcpy(target_members, raw_target_members);
        if (self.strict_null_checks) {
            const target_str_idx = self.interner.objectStringIndex(target);
            const target_has_any_string_index = Primitive.isAnyLike(target_str_idx);
            if (target_str_idx != Primitive.none and
                !target_has_any_string_index and
                !try self.intersectionObjectAssignableToStringIndex(source, target_str_idx))
            {
                return false;
            }
            const target_num_idx = self.interner.objectNumberIndex(target);
            if (target_num_idx != Primitive.none and
                !(target_has_any_string_index and Primitive.isAnyLike(target_num_idx)) and
                !try self.intersectionObjectAssignableToNumberIndex(source, target_num_idx))
            {
                return false;
            }
            const target_sym_idx = self.interner.objectSymbolIndex(target);
            if (target_sym_idx != Primitive.none and
                !try self.intersectionObjectAssignableToSymbolIndex(source, target_sym_idx))
            {
                return false;
            }
        }
        // Hoist `resolveRelationSurface` out of the `for (target_members)` loop so each
        // intersection constituent is resolved once instead of `|target_members|` times.
        var resolved_local: [8]TypeId = undefined;
        const resolved_alloc = if (source_members.len > resolved_local.len) try self.gpa.alloc(TypeId, source_members.len) else null;
        defer if (resolved_alloc) |owned| self.gpa.free(owned);
        const resolved_sources = resolved_alloc orelse resolved_local[0..source_members.len];
        for (source_members, 0..) |raw_member_t, si| {
            resolved_sources[si] = try self.resolveRelationSurface(raw_member_t);
        }

        for (target_members) |tm| {
            var found = false;
            for (resolved_sources) |member_t| {
                if (member_t >= self.interner.pool.typeCount()) continue;
                const mf = self.pool().flagsOf(member_t);
                if (mf.is_intersection) {
                    if (try self.computeIntersectionObjectMemberAssignable(member_t, source, tm, target)) {
                        found = true;
                        break;
                    }
                    continue;
                }
                if (!mf.is_object_type) continue;
                if (try self.someSourceMemberAssignableToTarget(member_t, source, tm, target)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                // Each constituent alone may fail where their combined
                // property (`string & number`, i.e. `never`) relates.
                if (try self.intersectionCombinedMemberAssignable(resolved_sources, tm)) continue;
                if (try self.intersectionObjectHasMemberNamed(source, tm.name)) return false;
                if (!tm.is_optional) return false;
            }
        }
        return true;
    }

    fn intersectionCombinedMemberAssignable(self: *Engine, source_members: []const TypeId, tm: types.ObjectMember) anyerror!bool {
        if (self.interner.isSignature(tm.type)) return false;
        var parts: std.ArrayListUnmanaged(TypeId) = .empty;
        defer parts.deinit(self.gpa);
        for (source_members) |raw_member_t| {
            const member_t = try self.resolveRelationSurface(raw_member_t);
            if (member_t >= self.interner.pool.typeCount()) continue;
            const mf = self.pool().flagsOf(member_t);
            if (!mf.is_object_type or mf.is_union or mf.is_intersection) continue;
            const info = self.interner.objectMemberInfo(member_t, tm.name) orelse continue;
            if (info.is_optional and !tm.is_optional) return false;
            try parts.append(self.gpa, info.type);
        }
        if (parts.items.len < 2) return false;
        // Disjoint primitive property types intersect to `never`.
        var base: ?u8 = null;
        for (parts.items) |part| {
            const part_base = self.primitiveIntersectionBase(part) orelse {
                base = null;
                break;
            };
            if (base) |known| {
                if (known != part_base) return true;
            } else base = part_base;
        }
        const combined = self.interner.internIntersection(parts.items) catch return error.OutOfMemory;
        return self.isRelated(combined, tm.type);
    }

    fn primitiveIntersectionBase(self: *Engine, t: TypeId) ?u8 {
        switch (t) {
            Primitive.string_t => return 1,
            Primitive.number_t => return 2,
            Primitive.boolean_t, Primitive.true_lit, Primitive.false_lit => return 3,
            Primitive.bigint_t => return 4,
            Primitive.symbol_t => return 5,
            else => {},
        }
        if (t >= self.pool().typeCount()) return null;
        const flags = self.pool().flagsOf(t);
        if (!flags.is_literal or flags.is_union or flags.is_intersection or flags.is_enum_literal) return null;
        if (flags.is_string) return 1;
        if (flags.is_number) return 2;
        if (flags.is_boolean) return 3;
        if (flags.is_bigint) return 4;
        return null;
    }

    pub fn resolveRelationSurface(self: *Engine, t: TypeId) anyerror!TypeId {
        if (self.type_resolver) |resolver| {
            const resolved = try resolver.resolve(resolver.context, t);
            if (resolved != t) return resolved;
        }
        if (t >= self.pool().typeCount()) return t;
        const flags = self.pool().flagsOf(t);
        if (flags.is_union or flags.is_intersection or !flags.is_instantiation) return t;
        if (self.tp_instances.get(t)) |cached| return cached;
        if (self.tp_expanding.contains(t)) return t;
        const reference = self.pool().instantiation_payloads.items[self.pool().payloadOf(t)];
        const definition = self.interner.genericDefinition(reference.origin) orelse return t;
        if (definition.body == Primitive.none or definition.parameters_len != reference.args_len) return t;
        const map = try self.gpa.alloc(TpPair, reference.args_len);
        defer self.gpa.free(map);
        const parameters = self.pool().type_arg_pool.items[definition.parameters_start..][0..definition.parameters_len];
        const args = self.pool().type_arg_pool.items[reference.args_start..][0..reference.args_len];
        for (parameters, args, map) |parameter, argument, *pair| pair.* = .{ .from = parameter, .to = argument };
        try self.tp_expanding.put(self.gpa, t, {});
        defer _ = self.tp_expanding.remove(t);
        const before = self.tp_deferral_events;
        const substituted = try self.substituteTpDeep(definition.body, map);
        const result = try self.resolveRelationSurface(substituted);
        if (result != t and before == self.tp_deferral_events) try self.tp_instances.put(self.gpa, t, result);
        return result;
    }

    fn intersectionObjectAssignableToStringIndex(
        self: *Engine,
        source: TypeId,
        target_idx: TypeId,
    ) anyerror!bool {
        var flat_members: std.ArrayListUnmanaged(types.ObjectMember) = .empty;
        defer flat_members.deinit(self.gpa);
        var saw_contributing_member = try self.collectIntersectionStringIndexContributors(source, target_idx, &flat_members);
        var seen_names: std.AutoHashMapUnmanaged(types.StringId, void) = .empty;
        defer seen_names.deinit(self.gpa);
        for (flat_members.items) |member| {
            const gop = try seen_names.getOrPut(self.gpa, member.name);
            if (gop.found_existing) continue;
            saw_contributing_member = true;
            var same_name_types: std.ArrayListUnmanaged(TypeId) = .empty;
            defer same_name_types.deinit(self.gpa);
            for (flat_members.items) |candidate| {
                if (candidate.name != member.name) continue;
                try same_name_types.append(self.gpa, candidate.type);
            }
            const apparent_member_t = if (same_name_types.items.len == 1)
                same_name_types.items[0]
            else
                self.interner.internIntersection(same_name_types.items) catch return error.OutOfMemory;
            if (!try self.isRelated(apparent_member_t, target_idx)) return false;
        }
        return saw_contributing_member;
    }

    fn collectIntersectionStringIndexContributors(
        self: *Engine,
        source: TypeId,
        target_idx: TypeId,
        flat_members: *std.ArrayListUnmanaged(types.ObjectMember),
    ) anyerror!bool {
        var saw_contributing_member = false;
        const members = try self.gpa.dupe(TypeId, self.interner.intersectionMembers(source));
        defer self.gpa.free(members);
        for (members) |raw_member_t| {
            const member_t = try self.resolveRelationSurface(raw_member_t);
            if (member_t >= self.interner.pool.typeCount()) continue;
            const mf = self.pool().flagsOf(member_t);
            if (mf.is_intersection) {
                if (try self.collectIntersectionStringIndexContributors(member_t, target_idx, flat_members)) {
                    saw_contributing_member = true;
                }
                continue;
            }
            if (!mf.is_object_type) continue;
            const source_str_idx = self.interner.objectStringIndex(member_t);
            if (source_str_idx != Primitive.none) {
                saw_contributing_member = true;
                if (!try self.isRelated(source_str_idx, target_idx)) return false;
                continue;
            }
            const object_members = self.interner.objectMembers(member_t);
            if (object_members.len > 0) saw_contributing_member = true;
            try flat_members.appendSlice(self.gpa, object_members);
        }
        return saw_contributing_member;
    }

    fn intersectionObjectAssignableToNumberIndex(
        self: *Engine,
        source: TypeId,
        target_idx: TypeId,
    ) anyerror!bool {
        var saw_contributor = false;
        const members = try self.gpa.dupe(TypeId, self.interner.intersectionMembers(source));
        defer self.gpa.free(members);
        for (members) |raw_member_t| {
            const member_t = try self.resolveRelationSurface(raw_member_t);
            if (member_t >= self.interner.pool.typeCount()) continue;
            const mf = self.pool().flagsOf(member_t);
            if (mf.is_intersection) {
                if (!try self.intersectionObjectAssignableToNumberIndex(member_t, target_idx)) return false;
                saw_contributor = true;
                continue;
            }
            if (!mf.is_object_type) continue;
            const source_num_idx = self.interner.objectNumberIndex(member_t);
            const source_str_idx = self.interner.objectStringIndex(member_t);
            const source_idx_alt = if (source_num_idx != Primitive.none) source_num_idx else source_str_idx;
            if (source_idx_alt != Primitive.none) {
                saw_contributor = true;
                if (!try self.isRelated(source_idx_alt, target_idx)) return false;
                continue;
            }
            const si = self.string_interner orelse continue;
            const raw_obj_members = self.interner.objectMembers(member_t);
            var obj_local: [16]types.ObjectMember = undefined;
            const obj_alloc = if (raw_obj_members.len > obj_local.len) try self.gpa.alloc(types.ObjectMember, raw_obj_members.len) else null;
            defer if (obj_alloc) |owned| self.gpa.free(owned);
            const obj_members = obj_alloc orelse obj_local[0..raw_obj_members.len];
            @memcpy(obj_members, raw_obj_members);
            for (obj_members) |sm| {
                const name_bytes = si.getOptional(sm.name) orelse continue;
                if (!isNumericName(name_bytes)) continue;
                saw_contributor = true;
                const sm_eff = try self.effectiveOptionalMemberType(sm);
                if (!try self.isRelated(sm_eff, target_idx)) return false;
            }
        }
        return saw_contributor;
    }

    fn intersectionObjectAssignableToSymbolIndex(
        self: *Engine,
        source: TypeId,
        target_idx: TypeId,
    ) anyerror!bool {
        var saw_symbol_index = false;
        const members = try self.gpa.dupe(TypeId, self.interner.intersectionMembers(source));
        defer self.gpa.free(members);
        for (members) |raw_member_t| {
            const member_t = try self.resolveRelationSurface(raw_member_t);
            if (member_t >= self.interner.pool.typeCount()) continue;
            const mf = self.pool().flagsOf(member_t);
            if (mf.is_intersection) {
                if (!try self.intersectionObjectAssignableToSymbolIndex(member_t, target_idx)) return false;
                continue;
            }
            if (!mf.is_object_type) continue;
            const source_sym_idx = self.interner.objectSymbolIndex(member_t);
            if (source_sym_idx == Primitive.none) continue;
            saw_symbol_index = true;
            if (!try self.isRelated(source_sym_idx, target_idx)) return false;
        }
        return saw_symbol_index;
    }

    fn intersectionObjectHasMemberNamed(self: *Engine, source: TypeId, name: types.StringId) anyerror!bool {
        const members = try self.gpa.dupe(TypeId, self.interner.intersectionMembers(source));
        defer self.gpa.free(members);
        for (members) |raw_member_t| {
            const member_t = try self.resolveRelationSurface(raw_member_t);
            if (member_t >= self.interner.pool.typeCount()) continue;
            const mf = self.pool().flagsOf(member_t);
            if (mf.is_intersection) {
                if (try self.intersectionObjectHasMemberNamed(member_t, name)) return true;
                continue;
            }
            if (!mf.is_object_type) continue;
            if (self.sourceObjectHasMemberNamed(member_t, name)) return true;
        }
        return false;
    }

    fn computeIntersectionObjectMemberAssignable(
        self: *Engine,
        source: TypeId,
        source_this: TypeId,
        target_member: types.ObjectMember,
        target: TypeId,
    ) anyerror!bool {
        const members = try self.gpa.dupe(TypeId, self.interner.intersectionMembers(source));
        defer self.gpa.free(members);
        for (members) |raw_member_t| {
            const member_t = try self.resolveRelationSurface(raw_member_t);
            if (member_t >= self.interner.pool.typeCount()) continue;
            const mf = self.pool().flagsOf(member_t);
            if (mf.is_intersection) {
                if (try self.computeIntersectionObjectMemberAssignable(member_t, source_this, target_member, target)) return true;
                continue;
            }
            if (!mf.is_object_type) continue;
            if (try self.someSourceMemberAssignableToTarget(member_t, source_this, target_member, target)) return true;
        }
        return false;
    }

    fn computeSignatureAssignableToCallableObject(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        var saw_signature_member = false;
        var signature_member_count: usize = 0;
        const target_members = try self.gpa.dupe(types.ObjectMember, self.interner.objectMembers(target));
        defer self.gpa.free(target_members);
        const has_synthetic_call = self.objectMembersHaveSyntheticSignature(target_members);
        const surface: ?TypeId = if (self.function_interface) |hook| try hook.resolve(hook.context) else null;
        if (surface != null) {
            if (self.weakTypeNoCommonProperties(source, target)) return false;
            // A function has no implicit index signature.
            for ([_]TypeId{ self.interner.objectStringIndex(target), self.interner.objectNumberIndex(target), self.interner.objectSymbolIndex(target) }) |index| {
                if (index != Primitive.none and !Primitive.isAnyLike(index)) return false;
            }
        }
        for (target_members) |tm| {
            if (tm.type >= self.interner.pool.typeCount()) continue;
            if (self.interner.isSignature(tm.type)) signature_member_count += 1;
        }
        for (target_members) |tm| {
            if (tm.type >= self.interner.pool.typeCount()) return false;
            if (surface) |function_t| if (!self.isCallOrConstructMember(tm.name)) {
                if (!try self.functionMemberAssignable(function_t, tm, target)) return false;
                continue;
            };
            if (self.interner.isSignature(tm.type)) {
                if (has_synthetic_call and
                    !self.isCallOrConstructMember(tm.name) and
                    self.isFunctionPrototypeSignatureName(tm.name))
                {
                    continue;
                }
                saw_signature_member = true;
                const ok = if (signature_member_count > 1)
                    try self.computeSignatureAssignableWithMode(
                        try self.eraseSignatureTypeParameters(source),
                        try self.eraseSignatureTypeParameters(tm.type),
                        .{ .strict_params = true },
                    )
                else
                    try self.isRelated(source, tm.type);
                if (!ok) return false;
                continue;
            }
            if (!tm.is_optional) return false;
        }
        return saw_signature_member or surface != null;
    }

    fn isFunctionInterface(self: *Engine, t: TypeId) bool {
        const hook = self.function_interface orelse return false;
        return t >= Primitive.first_dynamic and t < self.pool().typeCount() and hook.matches(hook.context, t);
    }

    /// Whether a function satisfies `target_member` through the `Function`
    /// interface, as `{ name: string }` accepts any function.
    fn functionMemberAssignable(self: *Engine, function_t: TypeId, target_member: types.ObjectMember, target: TypeId) anyerror!bool {
        const members = try self.gpa.dupe(types.ObjectMember, self.interner.objectMembers(function_t));
        defer self.gpa.free(members);
        return switch (try self.matchSourceMemberToTargetFromMembers(
            members,
            .{ .container = function_t, .this_type = function_t },
            target_member,
            .{ .container = target, .this_type = target },
        )) {
            .matched_ok => true,
            .matched_incompatible => false,
            .not_found => target_member.is_optional,
        };
    }

    fn objectMembersHaveSyntheticSignature(self: *Engine, members: []const types.ObjectMember) bool {
        for (members) |m| {
            if (!self.isCallOrConstructMember(m.name)) continue;
            if (m.type >= self.interner.pool.typeCount()) continue;
            if (self.pool().flagsOf(m.type).is_signature) return true;
        }
        return false;
    }

    fn isFunctionPrototypeSignatureName(self: *Engine, name: types.StringId) bool {
        const si = self.string_interner orelse return false;
        const bytes = si.getOptional(name) orelse return false;
        return std.mem.eql(u8, bytes, "call") or
            std.mem.eql(u8, bytes, "apply") or
            std.mem.eql(u8, bytes, "bind");
    }

    fn computeCallableObjectAssignableToSignature(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        const source_members = try self.gpa.dupe(types.ObjectMember, self.interner.objectMembers(source));
        defer self.gpa.free(source_members);
        const target_payload_idx = self.pool().payloadOf(target);
        if (target_payload_idx >= self.interner.pool.signature_payloads.items.len) return false;
        const target_is_construct = self.interner.pool.signature_payloads.items[target_payload_idx].is_construct;
        const expected_name = if (target_is_construct) "__construct" else "__call";
        const si = self.string_interner orelse return false;
        var overload_count: usize = 0;
        for (source_members) |sm| {
            const member_name = si.getOptional(sm.name) orelse continue;
            if (!std.mem.eql(u8, member_name, expected_name)) continue;
            if (sm.type < self.interner.pool.typeCount() and self.pool().flagsOf(sm.type).is_signature) overload_count += 1;
        }
        // tsc's signaturesRelatedTo compares overload sets with generics
        // erased (`signatureRelatedTo(s, t, /*erase*/ true)`): only a
        // one-to-one pair keeps its type parameters.
        const erased_target = if (overload_count > 1) try self.eraseSignatureTypeParameters(target) else target;
        for (source_members) |sm| {
            const member_name = si.getOptional(sm.name) orelse continue;
            if (!std.mem.eql(u8, member_name, expected_name)) continue;
            if (sm.type >= self.interner.pool.typeCount()) continue;
            const sf = self.pool().flagsOf(sm.type);
            if (!sf.is_signature) continue;
            if (overload_count > 1) {
                if (try self.isRelated(try self.eraseSignatureTypeParameters(sm.type), erased_target)) return true;
            } else if (try self.isRelated(sm.type, target)) return true;
        }
        return false;
    }

    /// tsc's getErasedSignature: every type parameter of the signature
    /// becomes `any`.
    pub fn eraseSignatureTypeParameters(self: *Engine, signature: TypeId) anyerror!TypeId {
        const binders = self.signatureTypeParameters(signature);
        if (binders.len == 0) return signature;
        var stack_pairs: [16]TpPair = undefined;
        const heap_pairs = if (binders.len > stack_pairs.len) try self.gpa.alloc(TpPair, binders.len) else null;
        defer if (heap_pairs) |owned| self.gpa.free(owned);
        const pairs = heap_pairs orelse stack_pairs[0..binders.len];
        for (binders, 0..) |binder, i| pairs[i] = .{ .from = binder, .to = Primitive.any };
        return self.substituteTpDeep(signature, pairs);
    }

    fn withoutUndefined(self: *Engine, t: TypeId) !TypeId {
        if (t >= self.pool().typeCount() or !self.pool().flagsOf(t).is_union) return t;
        const members = try self.interner.gpa.dupe(TypeId, self.interner.unionMembers(t));
        defer self.interner.gpa.free(members);
        var kept: usize = 0;
        for (members) |member| {
            if (member == Primitive.undefined_t) continue;
            members[kept] = member;
            kept += 1;
        }
        return if (kept == members.len) t else try self.interner.internUnion(members[0..kept]);
    }

    /// A trailing parameter that accepts `void`, such as the `value` of a
    /// `Promise<void>`'s `resolve`, may be left out.
    fn typeIncludesVoid(self: *Engine, t: TypeId) bool {
        if (t == Primitive.void_t) return true;
        if (t >= self.interner.pool.typeCount() or !self.interner.pool.flagsOf(t).is_union) return false;
        for (self.interner.unionMembers(t)) |member| if (self.typeIncludesVoid(member)) return true;
        return false;
    }

    fn typeIncludesUndefined(self: *Engine, t: TypeId) bool {
        if (t == Primitive.undefined_t) return true;
        if (t < Primitive.first_dynamic or t >= self.pool().typeCount()) return false;
        const flags = self.pool().flagsOf(t);
        if (!flags.is_union) return false;
        for (self.interner.unionMembers(t)) |m| {
            if (m == Primitive.undefined_t) return true;
        }
        return false;
    }

    fn someSourceMemberAssignableToTarget(
        self: *Engine,
        source: TypeId,
        source_this: TypeId,
        target_member: types.ObjectMember,
        target: TypeId,
    ) anyerror!bool {
        const source_members = try self.gpa.dupe(types.ObjectMember, self.interner.objectMembers(source));
        defer self.gpa.free(source_members);
        return (try self.matchSourceMemberToTargetFromMembers(
            source_members,
            .{ .container = source, .this_type = source_this },
            target_member,
            .{ .container = target, .this_type = target },
        )) == .matched_ok;
    }

    /// Relate one declared member using the same optionality, provenance and
    /// target method variance as the complete object relation.
    pub fn isMemberAssignableTo(self: *Engine, source: types.ObjectMember, target: types.ObjectMember) anyerror!bool {
        const prev = self.active_relation;
        self.active_relation = .assignable;
        defer self.active_relation = prev;
        return (try self.matchSourceMemberToTargetFromMembers(&.{source}, null, target, null)) == .matched_ok;
    }

    fn objectLengthIsReadonly(self: *const Engine, t: TypeId) bool {
        const si = self.string_interner orelse return false;
        for (self.interner.objectMembers(t)) |m| {
            const name = si.getOptional(m.name) orelse continue;
            if (std.mem.eql(u8, name, "length")) return m.is_readonly;
        }
        return false;
    }

    const MemberMatchResult = enum {
        matched_ok,
        matched_incompatible,
        not_found,
    };

    fn matchSourceMemberToTargetFromMembers(
        self: *Engine,
        source_members: []const types.ObjectMember,
        source_receiver: ?Receiver,
        declared_target: types.ObjectMember,
        target_receiver: ?Receiver,
    ) anyerror!MemberMatchResult {
        var target_member = declared_target;
        var effective_target: ?TypeId = null;
        var saw_name = false;
        var overloads: usize = 0;
        for (source_members) |declared_source| {
            var sm = declared_source;
            if (!memberKeysEqual(sm, target_member)) continue;
            saw_name = true;
            if (self.interner.isSignature(sm.type)) overloads += 1;
            if (!memberOriginsCompatible(sm, target_member)) return .matched_incompatible;
            if (!target_member.is_optional and sm.is_optional) return .matched_incompatible;
            // readonly on target is fine even if source is mutable
            // (covariant). Mutable on target with readonly source is
            // allowed in default TS mode, and rejected with HM9003 in sound mode (#784).
            if (self.sound_mode and sm.is_readonly and !target_member.is_readonly and !target_member.is_method) {
                self.sound_violation = .readonly_to_mutable;
                return .matched_incompatible;
            }
            // An inherited method is the same declaration on both sides.
            // Methods relate bivariantly, so `this` cannot tell them apart.
            if (sm.type == declared_target.type and target_member.is_method) return .matched_ok;
            if (target_receiver) |receiver| target_member.type = try self.bindReceiver(declared_target.type, receiver);
            if (source_receiver) |receiver| sm.type = try self.bindReceiver(sm.type, receiver);
            if (sm.type == target_member.type) return .matched_ok;
            if (target_member.is_method and
                self.interner.isSignature(sm.type) and
                self.interner.isSignature(target_member.type))
            {
                if (self.sound_mode) {
                    if (try self.computeSignatureAssignableWithMode(sm.type, target_member.type, .{ .strict_params = true })) return .matched_ok;
                    if (try self.computeSignatureAssignableWithMode(sm.type, target_member.type, .{ .bivariant_params = true })) {
                        self.sound_violation = .unsound_variance;
                    }
                    continue;
                }
                if (try self.methodSignatureAssignable(sm.type, target_member.type)) return .matched_ok;
                continue;
            }
            if (target_member.is_method and !self.sound_mode and
                try self.methodOverloadsAssignable(sm.type, target_member.type)) return .matched_ok;
            const eff = effective_target orelse blk: {
                const computed = try self.effectiveOptionalMemberType(target_member);
                effective_target = computed;
                break :blk computed;
            };
            if (try self.isRelated(sm.type, eff)) return .matched_ok;
        }
        if (overloads > 1 and try self.overloadedMembersAssignable(source_members, target_member)) return .matched_ok;
        return if (saw_name) .matched_incompatible else .not_found;
    }

    /// Methods compare their parameters in either direction.
    fn methodSignatureAssignable(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        if (self.active_relation == .subtype)
            return self.computeSignatureAssignableWithMode(source, target, .{ .bivariant_params = true });
        switch (self.cache.lookup(.bivariant_signature, source, target)) {
            .yes => return true,
            .pending => {
                self.relate_cycle_events += 1;
                return true;
            },
            .no => return false,
            .miss => {},
        }
        const outermost = self.relate_depth == 0;
        const cycles_before = self.relate_cycle_events;
        const provisional_start = self.cache.provisional.items.len;
        errdefer self.cache.dropProvisional(provisional_start);
        try self.cache.put(.bivariant_signature, source, target, .pending);
        errdefer _ = self.cache.active_pending.remove(packKey(.bivariant_signature, source, target));
        const ok = try self.computeSignatureAssignableWithMode(source, target, .{ .bivariant_params = true });
        try self.finishRelation(.bivariant_signature, source, target, ok, outermost, cycles_before, provisional_start);
        return ok;
    }

    /// The overloads of an inherited method are held together as an
    /// intersection of signatures. Every signature of the target needs one
    /// overload of the source that satisfies it.
    fn methodOverloadsAssignable(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        const source_overloaded = self.isOverloadIntersection(source);
        const target_overloaded = self.isOverloadIntersection(target);
        if (!source_overloaded and !target_overloaded) return false;
        if (!source_overloaded and !self.interner.isSignature(source)) return false;
        if (!target_overloaded and !self.interner.isSignature(target)) return false;
        const sources = try self.gpa.dupe(TypeId, if (source_overloaded) self.interner.intersectionMembers(source) else &.{source});
        defer self.gpa.free(sources);
        const targets = try self.gpa.dupe(TypeId, if (target_overloaded) self.interner.intersectionMembers(target) else &.{target});
        defer self.gpa.free(targets);
        for (targets) |wanted| {
            for (sources) |overload| {
                if (overload == wanted or try self.methodSignatureAssignable(overload, wanted)) break;
            } else return false;
        }
        return true;
    }

    fn isOverloadIntersection(self: *Engine, t: TypeId) bool {
        if (t < Primitive.first_dynamic or t >= self.pool().typeCount()) return false;
        if (!self.pool().flagsOf(t).is_intersection) return false;
        const members = self.interner.intersectionMembers(t);
        for (members) |member| if (!self.interner.isSignature(member)) return false;
        return members.len != 0;
    }

    /// A declaration keeps each overload of a method as its own member, while
    /// a type read from it, such as `Element["scroll"]`, holds them together.
    /// Every signature of the target needs one overload that satisfies it.
    fn overloadedMembersAssignable(self: *Engine, source_members: []const types.ObjectMember, target_member: types.ObjectMember) anyerror!bool {
        if (self.sound_mode or target_member.type >= self.pool().typeCount()) return false;
        const flags = self.pool().flagsOf(target_member.type);
        if (!flags.is_object_type or flags.is_union or flags.is_intersection) return false;
        const target_signatures = try self.gpa.dupe(types.ObjectMember, self.interner.objectMembers(target_member.type));
        defer self.gpa.free(target_signatures);
        if (target_signatures.len == 0) return false;
        for (target_signatures) |signature| {
            if (!self.isCallOrConstructMember(signature.name) or !self.interner.isSignature(signature.type)) return false;
            const target = try self.eraseSignatureTypeParameters(signature.type);
            for (source_members) |sm| {
                if (sm.name != target_member.name or !self.interner.isSignature(sm.type)) continue;
                const source = try self.eraseSignatureTypeParameters(sm.type);
                if (source == target) break;
                const mode: SignatureMode = if (sm.is_method) .{ .bivariant_params = true } else .{ .strict_params = true };
                if (try self.computeSignatureAssignableWithMode(source, target, mode)) break;
            } else return false;
        }
        return true;
    }

    fn memberOriginsCompatible(left: types.ObjectMember, right: types.ObjectMember) bool {
        // Local declarations retain their checker-owned HIR/heritage checks.
        // Imported origins must survive nested relations and substitutions,
        // where the outer object need not itself be a named class instance.
        if (left.declaration_origin == 0 and right.declaration_origin == 0) return true;
        return left.declaration_origin == right.declaration_origin and left.visibility == right.visibility;
    }

    /// Effective type of a (possibly optional) object property for
    /// assignability. Mirrors tsc: an optional property's declared
    /// type already includes `undefined` under strictNullChecks (it is
    /// added at declaration time by `addOptionalityEx`), so a source
    /// value of `undefined` satisfies an optional target property. We
    /// fold that in lazily here — appending `undefined` to the target
    /// member's declared type when the member is optional and
    /// strictNullChecks is on and exact optional writes are disabled.
    /// Exact mode retains the declared type. Without strictNullChecks `undefined` is
    /// already assignable to everything, so the augmentation is a no-op.
    fn effectiveOptionalMemberType(self: *Engine, member: types.ObjectMember) anyerror!TypeId {
        if (!member.is_optional or !self.strict_null_checks or self.exact_optional_property_types) return member.type;
        if (member.type == Primitive.undefined_t) return member.type;
        if (self.pool().flagsOf(member.type).is_union) {
            for (self.interner.unionMembers(member.type)) |m| {
                if (m == Primitive.undefined_t) return member.type;
            }
        }
        return try self.interner.internUnion(&.{ member.type, Primitive.undefined_t });
    }

    /// True iff every byte of `s` is an ASCII digit (0-9). Mirrors
    /// the TS rule that `"12"` is a numeric property name but
    /// `"12abc"` is not.
    pub fn isNumericName(s: []const u8) bool {
        if (s.len == 0) return false;
        for (s) |c| {
            if (c < '0' or c > '9') return false;
        }
        return true;
    }

    /// Subtype is stricter than assignable: `any` is *not* a subtype of
    /// arbitrary types (recursively across nested positions), and
    /// assignability-only relaxations (such as plain `number` into a numeric
    /// enum or `() => T` into `() => void`) are disabled. Used by overload
    /// selection.
    pub fn isSubtypeOf(self: *Engine, source: TypeId, target: TypeId) anyerror!bool {
        const prev = self.active_relation;
        self.active_relation = .subtype;
        defer self.active_relation = prev;
        return self.isRelatedTo(.subtype, source, target);
    }

    /// Comparable: used for `==` / `!=`. `A` is comparable to `B` if
    /// `A` is assignable to `B` *or* `B` is assignable to `A`.
    pub fn isComparableTo(self: *Engine, a: TypeId, b: TypeId) !bool {
        if (a == b) return true;
        if (Primitive.isAnyLike(a) or Primitive.isAnyLike(b)) return true;
        if (try self.isAssignableTo(a, b)) return true;
        return try self.isAssignableTo(b, a);
    }
};

// =============================================================================
// Tests
// =============================================================================

const T = std.testing;

test "RelationCache: tentative pairs hold until the comparison around them ends" {
    var cache = try RelationCache.initLocal(T.allocator);
    defer cache.deinit();
    const outer = cache.provisional.items.len;
    try cache.put(.assignable, 100, 200, .pending);
    try cache.put(.assignable, 101, 201, .pending);
    try cache.keepProvisional(.assignable, 101, 201);
    try T.expectEqual(Result.pending, cache.lookup(.assignable, 101, 201));

    // A failed inner comparison takes only what was found inside it along.
    const inner = cache.provisional.items.len;
    try cache.put(.assignable, 102, 202, .pending);
    try cache.keepProvisional(.assignable, 102, 202);
    cache.dropProvisional(inner);
    try T.expectEqual(Result.miss, cache.lookup(.assignable, 102, 202));
    try T.expectEqual(Result.pending, cache.lookup(.assignable, 101, 201));

    try cache.commitProvisional(outer);
    try T.expectEqual(Result.yes, cache.lookup(.assignable, 101, 201));
    try T.expectEqual(Result.pending, cache.lookup(.assignable, 100, 200));

    // A changed type drops the tentative pairs with the finished ones.
    try cache.put(.assignable, 103, 203, .pending);
    try cache.keepProvisional(.assignable, 103, 203);
    cache.forgetResults();
    try T.expectEqual(Result.miss, cache.lookup(.assignable, 103, 203));
    try T.expectEqual(Result.miss, cache.lookup(.assignable, 101, 201));
}

test "Engine: unique symbols are nominal values of broad symbol" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const well_known = try ti.internUniqueSymbol(.{ .name = 11 });
    const same = try ti.internUniqueSymbol(.{ .name = 11 });
    const other = try ti.internUniqueSymbol(.{ .name = 12 });
    const declared = try ti.internUniqueSymbol(.{ .name = 11, .declaration = 88 });
    try T.expectEqual(well_known, same);
    try T.expect(try e.isAssignableTo(well_known, Primitive.symbol_t));
    try T.expect(!try e.isAssignableTo(Primitive.symbol_t, well_known));
    try T.expect(!try e.isAssignableTo(other, well_known));
    try T.expect(!try e.isAssignableTo(declared, well_known));
    const keys = try ti.internUnion(&.{ Primitive.number_t, well_known });
    try T.expect(try e.isAssignableTo(well_known, keys));
    try T.expect(!try e.isAssignableTo(other, keys));
}

test "Engine: identity short-circuits via interned ids" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    try T.expect(try e.isIdenticalTo(Primitive.string_t, Primitive.string_t));
    try T.expect(!try e.isIdenticalTo(Primitive.string_t, Primitive.number_t));
}

test "Engine: any flows in both directions" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    try T.expect(try e.isAssignableTo(Primitive.any, Primitive.string_t));
    try T.expect(try e.isAssignableTo(Primitive.string_t, Primitive.any));
}

test "Engine: unmodeled is distinguishable but relates like any" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();

    try T.expect(!try e.isIdenticalTo(Primitive.unmodeled, Primitive.any));
    try T.expect(try e.isAssignableTo(Primitive.unmodeled, Primitive.string_t));
    try T.expect(try e.isAssignableTo(Primitive.string_t, Primitive.unmodeled));
    try T.expect(!try e.isSubtypeOf(Primitive.unmodeled, Primitive.string_t));
    try T.expect(try e.isSubtypeOf(Primitive.string_t, Primitive.unmodeled));
    try T.expect(try e.isComparableTo(Primitive.unmodeled, Primitive.string_t));
    try T.expect(try e.isComparableTo(Primitive.string_t, Primitive.unmodeled));
}

test "Engine: never assigns to anything" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    try T.expect(try e.isAssignableTo(Primitive.never, Primitive.string_t));
    try T.expect(try e.isAssignableTo(Primitive.never, Primitive.any));
    // Nothing but `never` assigns to `never`.
    try T.expect(!try e.isAssignableTo(Primitive.string_t, Primitive.never));
}

test "Engine: unknown is the universal sink" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    try T.expect(try e.isAssignableTo(Primitive.string_t, Primitive.unknown));
    try T.expect(try e.isAssignableTo(Primitive.number_t, Primitive.unknown));
    // `unknown` does *not* assign to `string` (without an assertion).
    try T.expect(!try e.isAssignableTo(Primitive.unknown, Primitive.string_t));
}

test "Engine: strict unknown assigns only to unknown-like unions" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    e.setStrictNullChecks(true);

    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const value_name = try sint.intern("value");
    const empty_object = try ti.internObjectType(&.{});
    const required_object = try ti.internObjectType(&.{
        .{ .name = value_name, .type = Primitive.string_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const covered = try ti.internUnion(&.{ empty_object, Primitive.null_t, Primitive.undefined_t });
    const covered_with_extra = try ti.internUnion(&.{ empty_object, required_object, Primitive.null_t, Primitive.undefined_t });
    const object_only = try ti.internUnion(&.{ required_object, Primitive.null_t, Primitive.undefined_t });

    try T.expect(try e.isAssignableTo(Primitive.unknown, covered));
    try T.expect(try e.isAssignableTo(Primitive.unknown, covered_with_extra));
    try T.expect(!try e.isAssignableTo(Primitive.unknown, object_only));
}

test "Engine: literal assigns to its primitive but not vice versa" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const n42 = try ti.internNumberLiteral(42);
    try T.expect(try e.isAssignableTo(n42, Primitive.number_t));
    try T.expect(!try e.isAssignableTo(Primitive.number_t, n42));
}

test "Engine: boolean assigns to true-or-false union" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const bool_union = try ti.internUnion(&.{ Primitive.true_lit, Primitive.false_lit });
    try T.expect(try e.isAssignableTo(Primitive.boolean_t, bool_union));
}

test "Engine: union — every member of source assigns" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const u = try ti.internUnion(&.{ Primitive.string_t, Primitive.number_t });
    // `string | number` does NOT assign to `string`.
    try T.expect(!try e.isAssignableTo(u, Primitive.string_t));
    // `string` DOES assign to `string | number`.
    try T.expect(try e.isAssignableTo(Primitive.string_t, u));
}

test "Engine: intersection — every member of target must accept" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const inter = try ti.internIntersection(&.{ Primitive.string_t, Primitive.number_t });
    // `string` does not satisfy `string & number` (that intersection
    // is `never` semantically; for now we just check the rule):
    try T.expect(!try e.isAssignableTo(Primitive.string_t, inter));
}

test "Engine: intersection of object types — accepts object with all required props" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const x = try sint.intern("x");
    const y = try sint.intern("y");
    // Target: `{ x: number } & { y: string }`.
    const a = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const b = try ti.internObjectType(&.{
        .{ .name = y, .type = Primitive.string_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const inter = try ti.internIntersection(&.{ a, b });
    // Source: `{ x: 1, y: "hi" }` — has both `x: number` and `y: string`.
    const src_full = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = y, .type = Primitive.string_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    try T.expect(try e.isAssignableTo(src_full, inter));
}

test "Engine: intersections with a shared instantiation ignore distinct empty objects" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    e.setStrictNullChecks(true);
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();

    const origin = try ti.internObjectType(&.{});
    const shared = try ti.internInstantiation(origin, &.{});
    const concrete = try ti.internObjectTypeWithIndex(&.{}, Primitive.unknown, Primitive.none);
    const Resolver = struct {
        symbolic: TypeId,
        concrete: TypeId,

        fn resolve(context: *anyopaque, t: TypeId) anyerror!TypeId {
            const self: *@This() = @ptrCast(@alignCast(context));
            return if (t == self.symbolic) self.concrete else t;
        }
    };
    var resolver = Resolver{ .symbolic = shared, .concrete = concrete };
    e.type_resolver = .{ .context = &resolver, .resolve = Resolver.resolve };
    const source_empty = try ti.internObjectType(&.{});
    const target_empty = try ti.internObjectType(&.{});
    const source = try ti.internIntersection(&.{ shared, source_empty });
    const target = try ti.internIntersection(&.{ shared, target_empty });
    try T.expect(try e.isAssignableTo(source, target));
    try T.expect(try e.isAssignableTo(target, source));

    const required_name = try sint.intern("required");
    const required = try ti.internObjectType(&.{.{
        .name = required_name,
        .type = Primitive.string_t,
        .is_optional = false,
        .is_readonly = false,
        .is_method = false,
    }});
    const stricter = try ti.internIntersection(&.{ shared, required });
    try T.expect(!try e.isAssignableTo(source, stricter));
}

test "Engine: equivalent deferred conditionals relate through their branches" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    e.setStrictNullChecks(true);

    const source_check = try ti.internObjectTypeWithIndex(&.{}, Primitive.unknown, Primitive.none);
    const target_check = try ti.internObjectTypeWithIndex(&.{}, Primitive.unknown, Primitive.none);
    const source = try ti.internConditionalWithDistribution(
        source_check,
        Primitive.object_t,
        Primitive.string_t,
        Primitive.number_t,
        true,
    );
    const target = try ti.internConditionalWithDistribution(
        target_check,
        Primitive.object_t,
        Primitive.string_t,
        Primitive.number_t,
        true,
    );
    try T.expect(try e.isAssignableTo(source, target));
    try T.expect(try e.isAssignableTo(target, source));

    const incompatible = try ti.internConditionalWithDistribution(
        target_check,
        Primitive.object_t,
        Primitive.string_t,
        Primitive.boolean_t,
        true,
    );
    try T.expect(!try e.isAssignableTo(source, incompatible));
}

test "Engine: deferred conditional function patterns have structural identity" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    e.setStrictNullChecks(true);

    const source_pattern = try ti.internSignature(&.{Primitive.unknown}, Primitive.unknown, false);
    const target_pattern = try ti.internSignature(&.{Primitive.unknown}, Primitive.unknown, false);
    const fixed_pattern = try ti.internSignature(&.{Primitive.unknown}, Primitive.unknown, false);
    const incompatible_pattern = try ti.internSignature(&.{Primitive.unknown}, Primitive.string_t, false);
    var rest: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest.deinit(T.allocator);
    try rest.put(T.allocator, source_pattern, {});
    try rest.put(T.allocator, target_pattern, {});
    try rest.put(T.allocator, incompatible_pattern, {});
    e.setRestSignatures(&rest);

    try T.expect(try e.isIdenticalTo(source_pattern, target_pattern));
    try T.expect(!try e.isIdenticalTo(source_pattern, fixed_pattern));
    try T.expect(!try e.isIdenticalTo(source_pattern, incompatible_pattern));

    const source = try ti.internConditionalWithDistribution(
        Primitive.unknown,
        source_pattern,
        Primitive.string_t,
        Primitive.number_t,
        false,
    );
    const target = try ti.internConditionalWithDistribution(
        Primitive.unknown,
        target_pattern,
        Primitive.string_t,
        Primitive.number_t,
        false,
    );
    try T.expect(try e.isAssignableTo(source, target));
    try T.expect(try e.isAssignableTo(target, source));

    const incompatible = try ti.internConditionalWithDistribution(
        Primitive.unknown,
        target_pattern,
        Primitive.string_t,
        Primitive.boolean_t,
        false,
    );
    try T.expect(!try e.isAssignableTo(source, incompatible));
}

test "Engine: object identity includes index signatures" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();

    const strings = try ti.internObjectTypeWithIndex(&.{}, Primitive.none, Primitive.string_t);
    const numbers = try ti.internObjectTypeWithIndex(&.{}, Primitive.none, Primitive.number_t);
    try T.expect(!try e.isIdenticalTo(strings, numbers));
}

test "Engine: recursive method identity closes cycles without caching provisional successes" {
    const Graph = struct {
        root: TypeId,
        child: TypeId,

        fn create(ti: *Interner, leaf: TypeId) !@This() {
            const root = try ti.internObjectType(&.{});
            const child = try ti.internObjectType(&.{});
            const forward = try ti.internSignature(&.{}, child, false);
            const backward = try ti.internSignature(&.{}, root, false);
            try ti.completeFreshObjectType(root, &.{ mkMember(1, forward, false), mkMember(2, leaf, false) });
            try ti.completeFreshObjectType(child, &.{mkMember(1, backward, false)});
            return .{ .root = root, .child = child };
        }
    };
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const first = try Graph.create(&ti, Primitive.number_t);
    const equivalent = try Graph.create(&ti, Primitive.number_t);
    const incompatible = try Graph.create(&ti, Primitive.string_t);

    try T.expect(try e.isIdenticalTo(first.root, equivalent.root));
    try T.expect(try e.isIdenticalTo(equivalent.child, first.child));
    try T.expect(!try e.isIdenticalTo(first.root, incompatible.root));
    // The child comparison first closes an active root edge and appears to
    // succeed, before the root's leaf mismatch is visited. It must be checked
    // afresh rather than retaining that provisional successful result.
    try T.expect(!try e.isIdenticalTo(first.child, incompatible.child));
    try T.expect(!try e.isIdenticalTo(incompatible.root, first.root));
    try T.expectEqual(@as(u32, 0), e.identity_active.count());
}

test "Engine: intersection of object types — rejects source missing a member's prop" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const x = try sint.intern("x");
    const y = try sint.intern("y");
    // Target: `{ x: number } & { y: string }`.
    const a = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const b = try ti.internObjectType(&.{
        .{ .name = y, .type = Primitive.string_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const inter = try ti.internIntersection(&.{ a, b });
    // Source: `{ x: 1 }` — missing required `y`, should fail the
    // intersection (assigns to `a` but not to `b`).
    const src_partial = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    try T.expect(!try e.isAssignableTo(src_partial, inter));
}

test "Engine: subtype — any is NOT a subtype" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    try T.expect(!try e.isSubtypeOf(Primitive.any, Primitive.string_t));
    try T.expect(try e.isSubtypeOf(Primitive.string_t, Primitive.any));
    try T.expect(try e.isSubtypeOf(Primitive.never, Primitive.string_t));
    try T.expect(try e.isSubtypeOf(Primitive.string_t, Primitive.unknown));
}

test "Engine: comparable is symmetric" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const u = try ti.internUnion(&.{ Primitive.string_t, Primitive.number_t });
    try T.expect(try e.isComparableTo(Primitive.string_t, u));
    try T.expect(try e.isComparableTo(u, Primitive.string_t));
}

test "Engine: undefined assigns to void" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    try T.expect(try e.isAssignableTo(Primitive.undefined_t, Primitive.void_t));
    try T.expect(!try e.isAssignableTo(Primitive.string_t, Primitive.void_t));
}

test "Engine: strictNullChecks toggles nullish assignability" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    try T.expect(try e.isAssignableTo(Primitive.null_t, Primitive.string_t));
    try T.expect(try e.isAssignableTo(Primitive.undefined_t, Primitive.number_t));
    try T.expect(try e.isAssignableTo(Primitive.null_t, Primitive.void_t));
    var strict_e = try Engine.init(T.allocator, &ti);
    defer strict_e.deinit();
    strict_e.setStrictNullChecks(true);
    try T.expect(!try strict_e.isAssignableTo(Primitive.null_t, Primitive.string_t));
    try T.expect(!try strict_e.isAssignableTo(Primitive.undefined_t, Primitive.number_t));
    try T.expect(try strict_e.isAssignableTo(Primitive.undefined_t, Primitive.void_t));
}

test "RelationCache: pack/unpack key" {
    const k1 = packKey(.assignable, 0xABCDE, 0x12345);
    const k2 = packKey(.assignable, 0xABCDE, 0x12345);
    const k3 = packKey(.subtype, 0xABCDE, 0x12345);
    try T.expectEqual(k1, k2);
    try T.expect(k1 != k3);
}

test "Engine: structural object assignability — exact match" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();

    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const x_id = try sint.intern("x");
    const a = try ti.internObjectType(&.{
        .{ .name = x_id, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const b = try ti.internObjectType(&.{
        .{ .name = x_id, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    try T.expect(try e.isAssignableTo(a, b));
    try T.expect(try e.isIdenticalTo(a, b));
}

test "Engine: imported nominal origins survive nested structural relations" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.string_interner = &sint;
    const key = try sint.intern("key");
    const value = try sint.intern("value");
    const first_origin = try sint.intern("first:Secret");
    const second_origin = try sint.intern("second:Secret");
    for ([_]types.MemberVisibility{ .private, .protected }) |visibility| {
        var member = mkMember(key, Primitive.string_t, false);
        member.visibility = visibility;
        member.declaration_origin = first_origin;
        const first = try ti.internObjectType(&.{ member, mkMember(value, Primitive.string_t, false) });
        const alias = try ti.internObjectType(&.{ member, mkMember(value, Primitive.string_t, false) });
        member.declaration_origin = second_origin;
        const second = try ti.internObjectType(&.{ member, mkMember(value, Primitive.string_t, false) });
        try T.expect(try e.isIdenticalTo(first, alias));
        try T.expect(try e.isAssignableTo(first, alias));
        try T.expect(!try e.isIdenticalTo(first, second));
        try T.expect(!try e.isAssignableTo(first, second));
        try T.expect(!try e.isAssignableTo(second, first));
        const surface = try ti.internObjectType(&.{mkMember(value, Primitive.string_t, false)});
        const structural = try ti.internObjectType(&.{ mkMember(key, Primitive.string_t, false), mkMember(value, Primitive.string_t, false) });
        try T.expect(try e.isAssignableTo(first, surface));
        try T.expect(!try e.isAssignableTo(structural, first));
        try T.expect(!try e.isAssignableTo(first, structural));
        const wrapped_first = try ti.internObjectType(&.{mkMember(value, first, false)});
        const wrapped_alias = try ti.internObjectType(&.{mkMember(value, alias, false)});
        const wrapped_second = try ti.internObjectType(&.{mkMember(value, second, false)});
        try T.expect(try e.isAssignableTo(wrapped_first, wrapped_alias));
        try T.expect(!try e.isAssignableTo(wrapped_first, wrapped_second));
        const first_array = try ti.internArrayType(&sint, first);
        const alias_array = try ti.internArrayType(&sint, alias);
        const second_array = try ti.internArrayType(&sint, second);
        try T.expect(try e.isAssignableTo(first_array, alias_array));
        try T.expect(!try e.isAssignableTo(first_array, second_array));
        const make_first = try ti.internSignature(&.{}, first, false);
        const make_alias = try ti.internSignature(&.{}, alias, false);
        const make_second = try ti.internSignature(&.{}, second, false);
        try T.expect(try e.isAssignableTo(make_first, make_alias));
        try T.expect(!try e.isAssignableTo(make_first, make_second));
        const use_first = try ti.internSignature(&.{first}, Primitive.void_t, false);
        const use_alias = try ti.internSignature(&.{alias}, Primitive.void_t, false);
        const use_second = try ti.internSignature(&.{second}, Primitive.void_t, false);
        try T.expect(try e.isAssignableTo(use_first, use_alias));
        try T.expect(!try e.isAssignableTo(use_first, use_second));
        const intersection = try ti.internIntersection(&.{ second, surface });
        try T.expect(!try e.isAssignableTo(intersection, first));
    }
}

test "Engine: imported nominal origins survive type parameter substitution" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const parameter = try ti.internFreshTypeParameterWithFlags(1, Primitive.unknown, Primitive.none, .invariant, false);
    var member = mkMember(2, parameter, false);
    member.visibility = .private;
    member.decl_node = 17;
    member.declaration_origin = 3;
    const original = try ti.internObjectType(&.{member});
    const mapped = try e.substituteTpDeep(original, &.{.{ .from = parameter, .to = Primitive.string_t }});
    member.type = Primitive.string_t;
    try T.expectEqualDeep(member, ti.objectMembers(mapped)[0]);
    const alias = try ti.internObjectType(&.{member});
    try T.expect(try e.isAssignableTo(mapped, alias));
    member.declaration_origin = 4;
    const other = try ti.internObjectType(&.{member});
    try T.expect(!try e.isAssignableTo(mapped, other));
}

test "Engine: graph substitution shares declaration surfaces and retains receiver types" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const parameter = try ti.internFreshTypeParameterWithFlags(1, Primitive.unknown, Primitive.none, .invariant, false);
    const callable = try ti.internSignatureWithThisType(&.{parameter}, parameter, false, false, parameter);
    ti.pool.signature_payloads.items[ti.pool.payloadOf(callable)].has_literal_types = true;
    ti.pool.signature_payloads.items[ti.pool.payloadOf(callable)].has_parameter_declaration_origin = true;
    var private = mkMember(2, callable, false);
    private.visibility = .private;
    private.declaration_origin = 3;
    private.decl_node = 17;
    const shared = try ti.internObjectType(&.{private});
    var members: [32]types.ObjectMember = undefined;
    for (&members, 0..) |*member, index| member.* = mkMember(@intCast(index + 10), shared, false);
    const root = try ti.internObjectType(&members);
    const before = ti.pool.typeCount();
    const mapped = try e.substituteTypeParameters(root, &.{.{ .from = parameter, .to = Primitive.string_t }});
    try T.expect(ti.pool.typeCount() - before <= 8);
    const first = ti.objectMembers(mapped)[0].type;
    for (ti.objectMembers(mapped)) |member| try T.expectEqual(first, member.type);
    const next = ti.objectMembers(first)[0];
    try T.expectEqual(private.declaration_origin, next.declaration_origin);
    try T.expectEqual(private.decl_node, next.decl_node);
    try T.expectEqual(private.visibility, next.visibility);
    try T.expectEqualSlices(TypeId, &.{Primitive.string_t}, ti.signatureParams(next.type));
    const signature = ti.pool.signature_payloads.items[ti.pool.payloadOf(next.type)];
    try T.expect(signature.has_this_type);
    try T.expect(signature.has_literal_types and signature.has_parameter_declaration_origin);
    try T.expectEqual(Primitive.string_t, signature.this_type);
    try T.expectEqual(Primitive.string_t, signature.return_type);
}

test "Engine: graph substitution maps tuple and reference arguments without expanding bodies" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const parameter = try ti.internFreshTypeParameterWithFlags(1, Primitive.unknown, Primitive.none, .invariant, false);
    const definition = try ti.reserveGenericDefinition();
    const body = try ti.internObjectType(&.{mkMember(2, parameter, false)});
    try ti.completeGenericDefinition(definition, &.{parameter}, body);
    const reference = try ti.internInstantiation(definition, &.{parameter});
    const tuple = try ti.internTupleType(&.{.{ .type = reference, .is_optional = true, .is_rest = false }});
    const mapped = try e.substituteTypeParameters(tuple, &.{.{ .from = parameter, .to = Primitive.string_t }});
    const payload = ti.pool.tuple_payloads.items[ti.pool.payloadOf(mapped)];
    const element = ti.pool.tuple_element_pool.items[payload.elements_start];
    try T.expect(element.is_optional and !element.is_rest);
    const next = ti.pool.instantiation_payloads.items[ti.pool.payloadOf(element.type)];
    try T.expectEqual(definition, next.origin);
    try T.expectEqualSlices(TypeId, &.{Primitive.string_t}, ti.pool.type_arg_pool.items[next.args_start..][0..next.args_len]);
    try T.expectEqual(body, ti.genericDefinition(definition).?.body);
}

test "Engine: graph substitution closes exact recursive environments" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const parameter = try ti.internFreshTypeParameterWithFlags(1, Primitive.unknown, Primitive.none, .invariant, false);
    const object = try ti.internObjectType(&.{ mkMember(2, parameter, false), mkMember(3, Primitive.none, true) });
    const payload = ti.pool.object_type_payloads.items[ti.pool.payloadOf(object)];
    ti.pool.object_member_pool.items[payload.members_start + 1].type = object;
    for ([_]TypeId{ Primitive.string_t, Primitive.number_t }) |argument| {
        const before = ti.pool.typeCount();
        const mapped = try e.substituteTypeParameters(object, &.{.{ .from = parameter, .to = argument }});
        try T.expect(ti.pool.typeCount() - before <= 8);
        try T.expectEqual(argument, ti.objectMember(mapped, 2).?);
        const reference = ti.objectMember(mapped, 3).?;
        try T.expect(ti.pool.flagsOf(reference).is_instantiation);
        const required = try ti.internObjectType(&.{mkMember(2, argument, false)});
        const incompatible = try ti.internObjectType(&.{mkMember(2, if (argument == Primitive.string_t) Primitive.number_t else Primitive.string_t, false)});
        try T.expect(try e.isAssignableTo(reference, required));
        try T.expect(!try e.isAssignableTo(reference, incompatible));
    }
}

test "Engine: graph substitution preserves recursive generic binders and their declaration origins" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const outer = try ti.internFreshTypeParameterWithFlags(1, Primitive.unknown, Primitive.none, .invariant, false);
    const local = try ti.internFreshTypeParameterWithFlags(2, outer, Primitive.none, .covariant, true);
    ti.setTypeSymbol(local, 17);
    const callable = try ti.internSignature(&.{local}, Primitive.none, false);
    const binder_start: u32 = @intCast(ti.pool.type_arg_pool.items.len);
    try ti.pool.type_arg_pool.append(T.allocator, local);
    ti.pool.signature_payloads.items[ti.pool.payloadOf(callable)].type_params_start = binder_start;
    ti.pool.signature_payloads.items[ti.pool.payloadOf(callable)].type_params_len = 1;
    const object = try ti.internObjectType(&.{ mkMember(3, outer, false), mkMember(4, callable, false) });
    ti.pool.signature_payloads.items[ti.pool.payloadOf(callable)].return_type = object;
    const mapped = try e.substituteTypeParameters(object, &.{.{ .from = outer, .to = Primitive.string_t }});
    const next_callable = ti.objectMember(mapped, 4).?;
    const next = ti.pool.signature_payloads.items[ti.pool.payloadOf(next_callable)];
    try T.expectEqual(@as(u32, 1), next.type_params_len);
    const binder = ti.pool.type_arg_pool.items[next.type_params_start];
    try T.expect(binder != local);
    try T.expectEqual(@as(u32, 17), ti.typeSymbol(binder));
    const payload = ti.pool.type_parameter_payloads.items[ti.pool.payloadOf(binder)];
    try T.expectEqual(Primitive.string_t, payload.constraint);
    try T.expectEqual(types.Variance.covariant, payload.variance);
    try T.expect(payload.is_const);
    try T.expectEqualSlices(TypeId, &.{binder}, ti.signatureParams(next_callable));
    const recursive = try e.resolveRelationSurface(next.return_type);
    const recursive_callable = ti.objectMember(recursive, 4).?;
    const recursive_signature = ti.pool.signature_payloads.items[ti.pool.payloadOf(recursive_callable)];
    try T.expectEqual(@as(u32, 1), recursive_signature.type_params_len);
    const recursive_binder = ti.pool.type_arg_pool.items[recursive_signature.type_params_start];
    try T.expect(recursive_binder != binder);
    try T.expectEqual(Primitive.string_t, ti.pool.type_parameter_payloads.items[ti.pool.payloadOf(recursive_binder)].constraint);
}

fn graphSubstitutionAllocationCase(allocator: std.mem.Allocator) !void {
    var ti = try Interner.init(allocator);
    defer ti.deinit();
    var e = try Engine.init(allocator, &ti);
    defer e.deinit();
    const parameter = try ti.internFreshTypeParameterWithFlags(1, Primitive.unknown, Primitive.none, .invariant, false);
    const object = try ti.internObjectType(&.{ mkMember(2, parameter, false), mkMember(3, Primitive.none, true) });
    const payload = ti.pool.object_type_payloads.items[ti.pool.payloadOf(object)];
    ti.pool.object_member_pool.items[payload.members_start + 1].type = object;
    const mapped = try e.substituteTypeParameters(object, &.{.{ .from = parameter, .to = Primitive.string_t }});
    try T.expectEqual(Primitive.string_t, ti.objectMember(mapped, 2).?);
    const required = try ti.internObjectType(&.{mkMember(2, Primitive.string_t, false)});
    try T.expect(try e.isAssignableTo(ti.objectMember(mapped, 3).?, required));
}

test "Engine: graph substitution allocation failures propagate and release scratch" {
    try std.testing.checkAllAllocationFailures(T.allocator, graphSubstitutionAllocationCase, .{});
}

test "Engine: graph substitution never publishes a depth-limited expansion as complete" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const parameter = try ti.internFreshTypeParameterWithFlags(1, Primitive.unknown, Primitive.none, .invariant, false);
    var body = try ti.internObjectType(&.{mkMember(2, parameter, false)});
    for (0..70) |_| body = try ti.internObjectType(&.{mkMember(3, body, false)});
    const definition = try ti.reserveGenericDefinition();
    try ti.completeGenericDefinition(definition, &.{parameter}, body);
    const reference = try ti.internInstantiation(definition, &.{Primitive.string_t});
    _ = try e.resolveRelationSurface(reference);
    try T.expect(!e.tp_instances.contains(reference));
}

test "Engine: graph substitution applies positional renaming simultaneously" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const first = try ti.internFreshTypeParameterWithFlags(1, Primitive.unknown, Primitive.none, .invariant, false);
    const second = try ti.internFreshTypeParameterWithFlags(2, Primitive.unknown, Primitive.none, .invariant, false);
    const callable = try ti.internSignature(&.{ first, second }, first, false);
    const mapped = try e.substituteTypeParameters(callable, &.{ .{ .from = first, .to = second }, .{ .from = second, .to = Primitive.string_t } });
    try T.expectEqualSlices(TypeId, &.{ second, Primitive.string_t }, ti.signatureParams(mapped));
    try T.expectEqual(second, ti.signatureReturn(mapped).?);
}

test "Engine: object primitive accepts object-like sources only" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();

    const empty_obj = try ti.internObjectType(&.{});
    try T.expect(try e.isAssignableTo(empty_obj, Primitive.object_t));
    try T.expect(!try e.isAssignableTo(Primitive.string_t, Primitive.object_t));
    try T.expect(!try e.isAssignableTo(Primitive.number_t, Primitive.object_t));
}

test "Engine: registered uppercase Object accepts boxed primitives but rejects strict nullish values" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();

    const upper_object = try ti.internObjectType(&.{});
    try e.registerUpperObjectTarget(upper_object);
    e.setStrictNullChecks(true);

    inline for (.{
        Primitive.string_t,
        Primitive.number_t,
        Primitive.boolean_t,
        Primitive.bigint_t,
        Primitive.symbol_t,
    }) |primitive| {
        try T.expect(try e.isAssignableTo(primitive, upper_object));
    }
    try T.expect(!try e.isAssignableTo(Primitive.null_t, upper_object));
    try T.expect(!try e.isAssignableTo(Primitive.undefined_t, upper_object));
    try T.expect(!try e.isAssignableTo(Primitive.string_t, Primitive.object_t));
}

test "Engine: structural object — source missing required prop fails" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const x = try sint.intern("x");
    const y = try sint.intern("y");
    const src = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const tgt = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = y, .type = Primitive.string_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    try T.expect(!try e.isAssignableTo(src, tgt));
}

test "Engine: structural object — optional target prop allowed missing" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const x = try sint.intern("x");
    const y = try sint.intern("y");
    const src = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const tgt = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = y, .type = Primitive.string_t, .is_optional = true, .is_readonly = false, .is_method = false },
    });
    try T.expect(try e.isAssignableTo(src, tgt));
}

test "Engine: structural object — optional source prop cannot satisfy required target" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const x = try sint.intern("x");
    const src = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = true, .is_readonly = false, .is_method = false },
    });
    const tgt = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    try T.expect(!try e.isAssignableTo(src, tgt));
}

test "Engine: any string index suppresses structural index requirements" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    e.setStrictNullChecks(true);
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);

    const value_name = try sint.intern("value");
    const object_t = try ti.internObjectType(&.{
        .{ .name = value_name, .type = Primitive.string_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const number_any = try ti.internObjectTypeWithIndexAndSymbol(&.{}, Primitive.none, Primitive.any, Primitive.none);
    const string_any = try ti.internObjectTypeWithIndexAndSymbol(&.{}, Primitive.any, Primitive.none, Primitive.none);
    const number_unknown = try ti.internObjectTypeWithIndexAndSymbol(&.{}, Primitive.none, Primitive.unknown, Primitive.none);
    const string_unknown = try ti.internObjectTypeWithIndexAndSymbol(&.{}, Primitive.unknown, Primitive.none, Primitive.none);
    const both_any = try ti.internObjectTypeWithIndexAndSymbol(&.{}, Primitive.any, Primitive.any, Primitive.none);
    const string_any_number_number = try ti.internObjectTypeWithIndexAndSymbol(
        &.{},
        Primitive.any,
        Primitive.number_t,
        Primitive.none,
    );

    try T.expect(try e.isAssignableTo(number_any, string_any));
    try T.expect(!try e.isAssignableTo(number_unknown, string_unknown));
    try T.expect(try e.isAssignableTo(object_t, string_any));
    try T.expect(!try e.isAssignableTo(object_t, number_any));
    try T.expect(try e.isAssignableTo(object_t, both_any));
    try T.expect(!try e.isAssignableTo(object_t, string_any_number_number));
}

test "Engine: plain array is not assignable to fixed tuple target" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);

    const length_id = try sint.intern("length");
    const zero_id = try sint.intern("0");
    const one_id = try sint.intern("1");
    const len_two = try ti.internNumberLiteral(2);
    const src = try ti.internArrayType(&sint, Primitive.string_t);
    const tgt = try ti.internObjectType(&.{
        .{ .name = length_id, .type = len_two, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = zero_id, .type = Primitive.any, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = one_id, .type = Primitive.any, .is_optional = false, .is_readonly = false, .is_method = false },
    });

    try T.expect(!try e.isAssignableTo(src, tgt));
}

test "Engine: signature is assignable to Function callable object" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);

    const any_array = try ti.internArrayType(&sint, Primitive.any);
    const source = try ti.internSignature(&.{}, Primitive.any, false);
    const function_call = try ti.internSignature(&.{any_array}, Primitive.any, false);
    const function_proto_call = try ti.internSignature(&.{ Primitive.any, any_array }, Primitive.any, false);
    const call_id = try sint.intern("__call");
    const proto_call_id = try sint.intern("call");
    const function_t = try ti.internObjectType(&.{
        .{ .name = call_id, .type = function_call, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = proto_call_id, .type = function_proto_call, .is_optional = false, .is_readonly = false, .is_method = true },
    });

    try T.expect(try e.isAssignableTo(source, function_t));
}

test "Engine: Function callable object is assignable to a zero-parameter signature target" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);

    const any_array = try ti.internArrayType(&sint, Primitive.any);
    const function_call = try ti.internSignature(&.{any_array}, Primitive.any, false);
    const function_proto_call = try ti.internSignature(&.{ Primitive.any, any_array }, Primitive.any, false);
    var rest: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest.deinit(T.allocator);
    try rest.put(T.allocator, function_call, {});
    try rest.put(T.allocator, function_proto_call, {});
    e.setRestSignatures(&rest);
    const call_id = try sint.intern("__call");
    const proto_call_id = try sint.intern("call");
    const function_t = try ti.internObjectType(&.{
        .{ .name = call_id, .type = function_call, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = proto_call_id, .type = function_proto_call, .is_optional = false, .is_readonly = false, .is_method = true },
    });
    const target = try ti.internSignature(&.{}, Primitive.void_t, false);
    try T.expect(try e.isAssignableTo(function_t, target));
    // A genuine required parameter ahead of the rest still constrains
    // arity: `(a: number, ...rest: any[]) => any` is NOT assignable to
    // `() => void` because the target supplies no `a`.
    const with_required = try ti.internSignature(&.{ Primitive.number_t, any_array }, Primitive.any, false);
    try rest.put(T.allocator, with_required, {});
    const with_required_obj = try ti.internObjectType(&.{
        .{ .name = call_id, .type = with_required, .is_optional = false, .is_readonly = false, .is_method = true },
    });
    try T.expect(!try e.isAssignableTo(with_required_obj, target));
}

test "Engine: signature-valued property does not make its object callable" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);

    const func_id = try sint.intern("func");
    const function_t = try ti.internSignature(&.{}, Primitive.void_t, false);
    const source = try ti.internObjectType(&.{
        .{ .name = func_id, .type = function_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    try T.expect(!try e.isAssignableTo(source, function_t));
}

test "Engine: structural object — weak optional target requires common source property" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const x = try sint.intern("x");
    const y = try sint.intern("y");
    const src = try ti.internObjectType(&.{
        .{ .name = y, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const tgt = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = true, .is_readonly = false, .is_method = false },
    });
    try T.expect(!try e.isAssignableTo(src, tgt));
}

test "Engine: structural object — extra source props allowed" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const x = try sint.intern("x");
    const y = try sint.intern("y");
    const src = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = y, .type = Primitive.string_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const tgt = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    try T.expect(try e.isAssignableTo(src, tgt));
}

test "Engine: structural object — depth-checked" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const x = try sint.intern("x");
    const wrap = try sint.intern("wrap");
    const inner_src = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const inner_tgt = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.string_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const src = try ti.internObjectType(&.{
        .{ .name = wrap, .type = inner_src, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const tgt = try ti.internObjectType(&.{
        .{ .name = wrap, .type = inner_tgt, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    try T.expect(!try e.isAssignableTo(src, tgt));
}

test "Engine: structural object — method signatures compare bivariantly under strictFunctionTypes" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    e.setStrictFunctionTypes(true);
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const compare = try sint.intern("compare");
    const animal_prop = try sint.intern("animal");
    const dog_prop = try sint.intern("dog");
    const animal = try ti.internObjectType(&.{
        .{ .name = animal_prop, .type = Primitive.void_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const dog = try ti.internObjectType(&.{
        .{ .name = animal_prop, .type = Primitive.void_t, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = dog_prop, .type = Primitive.void_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const animal_sig = try ti.internSignature(&.{ animal, animal }, Primitive.number_t, false);
    const dog_sig = try ti.internSignature(&.{ dog, dog }, Primitive.number_t, false);
    const src = try ti.internObjectType(&.{
        .{ .name = compare, .type = dog_sig, .is_optional = false, .is_readonly = false, .is_method = true },
    });
    const tgt = try ti.internObjectType(&.{
        .{ .name = compare, .type = animal_sig, .is_optional = false, .is_readonly = false, .is_method = true },
    });
    try T.expect(try e.isAssignableTo(src, tgt));
}

test "Engine: structural object — function properties stay strict under strictFunctionTypes" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    e.setStrictFunctionTypes(true);
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const compare = try sint.intern("compare");
    const animal_prop = try sint.intern("animal");
    const dog_prop = try sint.intern("dog");
    const animal = try ti.internObjectType(&.{
        .{ .name = animal_prop, .type = Primitive.void_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const dog = try ti.internObjectType(&.{
        .{ .name = animal_prop, .type = Primitive.void_t, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = dog_prop, .type = Primitive.void_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const animal_sig = try ti.internSignature(&.{ animal, animal }, Primitive.number_t, false);
    const dog_sig = try ti.internSignature(&.{ dog, dog }, Primitive.number_t, false);
    const src = try ti.internObjectType(&.{
        .{ .name = compare, .type = dog_sig, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const tgt = try ti.internObjectType(&.{
        .{ .name = compare, .type = animal_sig, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    try T.expect(!try e.isAssignableTo(src, tgt));
}

test "Engine: constructor signature with required parameter is not assignable to zero-arg target" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();

    const src = try ti.internSignature(&.{Primitive.number_t}, Primitive.number_t, true);
    const tgt = try ti.internSignature(&.{}, Primitive.number_t, true);
    try T.expect(!try e.isAssignableTo(src, tgt));
}

test "Engine: rest signature assignment compares array element types" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);

    const number_array = try ti.internArrayType(&sint, Primitive.number_t);
    const string_array = try ti.internArrayType(&sint, Primitive.string_t);
    const src = try ti.internSignature(&.{string_array}, Primitive.number_t, false);
    const tgt = try ti.internSignature(&.{number_array}, Primitive.number_t, false);
    var rest: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest.deinit(T.allocator);
    try rest.put(T.allocator, src, {});
    try rest.put(T.allocator, tgt, {});
    e.setRestSignatures(&rest);

    try T.expect(!try e.isAssignableTo(src, tgt));
}

test "Engine: target array rest accepts a fixed multi-parameter signature" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);

    const any_array = try ti.internArrayType(&sint, Primitive.any);
    const src = try ti.internSignature(&.{ Primitive.object_t, Primitive.number_t }, Primitive.object_t, false);
    const tgt = try ti.internSignature(&.{any_array}, Primitive.any, false);
    var rest: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest.deinit(T.allocator);
    try rest.put(T.allocator, tgt, {});
    e.setRestSignatures(&rest);

    try T.expect(try e.isAssignableTo(src, tgt));
}

test "Engine: cache populates on lookup" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    const before = e.cache.count();
    _ = try e.isAssignableTo(Primitive.string_t, Primitive.unknown);
    // unknown short-circuits before cache write.
    try T.expectEqual(before, e.cache.count());
    const u = try ti.internUnion(&.{ Primitive.string_t, Primitive.number_t });
    _ = try e.isAssignableTo(Primitive.string_t, u);
    try T.expect(e.cache.count() > before);
}

test "L1Cache: insert + lookup + FIFO eviction" {
    var l1 = try L1Cache.initWithCapacity(T.allocator, 8);
    defer l1.deinit();
    // Fill exactly to capacity.
    var i: u32 = 0;
    while (i < 8) : (i += 1) try l1.insert(@as(u64, i), .yes);
    try T.expectEqual(@as(u32, 8), l1.count());
    // The 9th insert evicts the oldest half (4 entries).
    try l1.insert(100, .no);
    try T.expectEqual(@as(u32, 5), l1.count());
    try T.expectEqual(Result.miss, l1.lookup(0));
    try T.expectEqual(Result.miss, l1.lookup(3));
    try T.expectEqual(Result.yes, l1.lookup(4));
    try T.expectEqual(Result.yes, l1.lookup(7));
    try T.expectEqual(Result.no, l1.lookup(100));
}

test "L1Cache: overwrite preserves capacity" {
    var l1 = try L1Cache.initWithCapacity(T.allocator, 4);
    defer l1.deinit();
    try l1.insert(1, .yes);
    try l1.insert(1, .no);
    try T.expectEqual(@as(u32, 1), l1.count());
    try T.expectEqual(Result.no, l1.lookup(1));
}

test "L2Cache: insert + lookup under lock" {
    var l2 = try L2Cache.initWithCapacity(T.allocator, 4);
    defer l2.deinit();
    try l2.insert(42, .yes);
    try T.expectEqual(Result.yes, l2.lookup(42));
    try T.expectEqual(Result.miss, l2.lookup(43));
}

test "relation cache churn preserves FIFO results and clears deletion tombstones" {
    inline for (.{ L1Cache, L2Cache }) |Cache| {
        const cap = 8;
        var cache = try Cache.initWithCapacity(T.allocator, cap);
        defer cache.deinit();
        try cache.table.ensureTotalCapacity(T.allocator, cap + 1);
        var failing = std.testing.FailingAllocator.init(T.allocator, .{ .fail_index = 0 });
        {
            cache.gpa = failing.allocator();
            defer cache.gpa = T.allocator;
            var first_live: u32 = 0;
            for (0..512) |i| {
                const key = packKey(.assignable, @intCast(i), @intCast(i + 1));
                const evicts = cache.count() == cap;
                try cache.insert(key, .pending);
                if (evicts) {
                    first_live += cap / 2;
                    // Maintenance must reclaim deleted slots, not merely
                    // bound the number of live entries in a fragmented map.
                    for (cache.table.metadata.?[0..cache.table.capacity()]) |slot| {
                        try T.expect(!slot.isTombstone());
                    }
                }
                try T.expectEqual(Result.pending, cache.lookup(key));
                const count = cache.count();
                const head = cache.ring_head;
                const result: Result = @fromBackingInt(@intCast(1 + i % 3));
                try cache.insert(key, result);
                try T.expectEqual(count, cache.count());
                try T.expectEqual(head, cache.ring_head);
                for (0..i + 1) |j| {
                    const expected: Result = if (j < first_live) .miss else @fromBackingInt(@intCast(1 + j % 3));
                    try T.expectEqual(expected, cache.lookup(packKey(.assignable, @intCast(j), @intCast(j + 1))));
                }
            }
            // Once capacity is reserved, churn maintenance needs no allocation.
            try T.expect(!failing.has_induced_failure);
        }
    }
}

test "TwoLevelCache: L1 hit avoids L2 entirely" {
    var c = try TwoLevelCache.init(T.allocator);
    defer c.deinit();
    try c.put(.assignable, 1, 2, .yes);
    // First insert went to L1 only (counter=1, not divisible by 4).
    try T.expectEqual(@as(u32, 1), c.l1.count());
    try T.expectEqual(@as(u32, 0), c.l2.count());
    try T.expectEqual(Result.yes, c.lookup(.assignable, 1, 2));
}

test "TwoLevelCache: L2 promotion every Nth insert" {
    var c = try TwoLevelCache.init(T.allocator);
    defer c.deinit();
    // Stride is 4 — the 4th insert (counter 4) lands in L2.
    try c.put(.assignable, 1, 2, .yes);
    try c.put(.assignable, 1, 3, .yes);
    try c.put(.assignable, 1, 4, .yes);
    try T.expectEqual(@as(u32, 0), c.l2.count());
    try c.put(.assignable, 1, 5, .yes);
    try T.expectEqual(@as(u32, 1), c.l2.count());
}

test "TwoLevelCache: L2 hit backfills L1" {
    var c = try TwoLevelCache.init(T.allocator);
    defer c.deinit();
    // Seed L2 directly to simulate cross-worker promotion.
    try c.l2.insert(packKey(.subtype, 7, 9), .yes);
    // L1 is empty.
    try T.expectEqual(@as(u32, 0), c.l1.count());
    // First lookup pulls from L2 and warms L1.
    try T.expectEqual(Result.yes, c.lookup(.subtype, 7, 9));
    try T.expectEqual(@as(u32, 1), c.l1.count());
    // Subsequent lookups are L1-only — verify by clearing L2 and re-checking.
    c.l2.table.clearRetainingCapacity();
    c.l2.ring_head = 0;
    c.l2.ring_len = 0;
    try T.expectEqual(Result.yes, c.lookup(.subtype, 7, 9));
}

test "Engine: generic identity — <T>(x: T) => T assigns to <U>(x: U) => U" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();

    const t_name = try sint.intern("T");
    const u_name = try sint.intern("U");
    const t_tp = try ti.internTypeParameter(t_name, Primitive.unknown, Primitive.none);
    const u_tp = try ti.internTypeParameter(u_name, Primitive.unknown, Primitive.none);
    // `T` and `U` intern to distinct ids (different StringId names).
    try T.expect(t_tp != u_tp);

    // Source: `<U>(x: U) => U` ; Target: `<T>(x: T) => T`.
    const src = try ti.internSignature(&.{u_tp}, u_tp, false);
    const tgt = try ti.internSignature(&.{t_tp}, t_tp, false);
    try T.expect(try e.isAssignableTo(src, tgt));
    // Symmetric: also assignable in the opposite direction.
    try T.expect(try e.isAssignableTo(tgt, src));
}

fn recordTestSignatureBinders(ti: *Interner, signature: TypeId, binders: []const TypeId) !void {
    const start = ti.pool.type_arg_pool.items.len;
    try ti.pool.type_arg_pool.appendSlice(ti.gpa, binders);
    const payload = &ti.pool.signature_payloads.items[ti.pool.payloadOf(signature)];
    payload.type_params_start = @intCast(start);
    payload.type_params_len = @intCast(binders.len);
}

fn signatureBinderAllocationCase(allocator: std.mem.Allocator) !void {
    var ti = try Interner.init(allocator);
    defer ti.deinit();
    var e = try Engine.init(allocator, &ti);
    defer e.deinit();
    const a = try ti.internFreshTypeParameterWithFlags(1, Primitive.unknown, Primitive.string_t, .invariant, false);
    const b = try ti.internFreshTypeParameterWithFlags(2, Primitive.unknown, Primitive.string_t, .invariant, false);
    const a_callback = try ti.internSignature(&.{Primitive.string_t}, a, false);
    const b_callback = try ti.internSignature(&.{Primitive.string_t}, b, false);
    const a_optional = try ti.internUnion(&.{ a_callback, Primitive.null_t, Primitive.undefined_t });
    const b_optional = try ti.internUnion(&.{ b_callback, Primitive.null_t, Primitive.undefined_t });
    const source = try ti.internSignature(&.{a_optional}, a, false);
    const target = try ti.internSignature(&.{b_optional}, b, false);
    try recordTestSignatureBinders(&ti, source, &.{a});
    try recordTestSignatureBinders(&ti, target, &.{b});
    const pairs = (try e.inferSignatureTypeParameterPairs(allocator, source, target, &.{a}, &.{b})).?;
    defer allocator.free(pairs);
    try T.expectEqual(@as(usize, 1), pairs.len);
    try T.expectEqual(b, pairs[0].from);
    try T.expectEqual(a, pairs[0].to);
    try T.expect(try e.isAssignableTo(source, target));
    try T.expect(try e.isAssignableTo(target, source));
}

test "Engine: signature binder inference releases every failed allocation" {
    try T.checkAllAllocationFailures(T.allocator, signatureBinderAllocationCase, .{});
}

test "Engine: signature binder inference retains more than sixteen roles and contextual arguments" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var source_binders: [33]TypeId = undefined;
    var target_binders: [33]TypeId = undefined;
    var target_parameters: [33]TypeId = undefined;
    for (&source_binders, &target_binders, 0..) |*source_slot, *target_slot, index| {
        source_slot.* = try ti.internFreshTypeParameterWithFlags(@intCast(index + 1), Primitive.unknown, Primitive.none, .invariant, false);
        target_slot.* = try ti.internFreshTypeParameterWithFlags(@intCast(index + 101), Primitive.unknown, Primitive.none, .invariant, false);
    }
    for (&target_parameters, 0..) |*parameter, index| parameter.* = target_binders[target_binders.len - index - 1];
    const source = try ti.internSignature(&source_binders, source_binders[source_binders.len - 1], false);
    const target = try ti.internSignature(&target_parameters, target_parameters[target_parameters.len - 1], false);
    try recordTestSignatureBinders(&ti, source, &source_binders);
    try recordTestSignatureBinders(&ti, target, &target_binders);
    try T.expect(try e.isAssignableTo(source, target));
    try T.expect(try e.isAssignableTo(target, source));

    var concrete_parameters: [33]TypeId = undefined;
    @memset(&concrete_parameters, Primitive.string_t);
    const concrete = try ti.internSignature(&concrete_parameters, Primitive.string_t, false);
    const wrong_return = try ti.internSignature(&concrete_parameters, Primitive.number_t, false);
    try T.expect(try e.isAssignableTo(source, concrete));
    try T.expect(!try e.isAssignableTo(source, wrong_return));
}

test "TwoLevelCache: pending markers are not promoted to L2" {
    var c = try TwoLevelCache.init(T.allocator);
    defer c.deinit();
    // Burn 4 pending inserts — L2 must stay empty.
    var i: u32 = 0;
    while (i < 16) : (i += 1) try c.put(.identity, i, i + 1, .pending);
    try T.expectEqual(@as(u32, 0), c.l2.count());
}

// --- Discriminated-union assignability (typeRelatedToDiscriminatedType) ---

fn mkMember(name: types.StringId, ty: TypeId, optional: bool) types.ObjectMember {
    return .{ .name = name, .type = ty, .is_optional = optional, .is_readonly = false, .is_method = false };
}

test "Engine: discriminated union — IteratorResult (Example1)" {
    // type S = { done: boolean, value: number }
    // type T = { done: true, value: number } | { done: false, value: number }
    // S is assignable to T even though neither constituent alone accepts S.
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);
    const done = try sint.intern("done");
    const value = try sint.intern("value");

    const s = try ti.internObjectType(&.{
        mkMember(done, Primitive.boolean_t, false),
        mkMember(value, Primitive.number_t, false),
    });
    const t0 = try ti.internObjectType(&.{
        mkMember(done, Primitive.true_lit, false),
        mkMember(value, Primitive.number_t, false),
    });
    const t1 = try ti.internObjectType(&.{
        mkMember(done, Primitive.false_lit, false),
        mkMember(value, Primitive.number_t, false),
    });
    const t = try ti.internUnion(&.{ t0, t1 });
    try T.expect(try e.isAssignableTo(s, t));
}

test "Engine: discriminated union — dropping constituents (Example2)" {
    // type S = { a: 0 | 2, b: 4 }
    // type T = { a: 0, b: 1|4 } | { a: 1, b: 2 } | { a: 2, b: 3|4 }
    // S relates: a=0 matches T0 (b:4 ⊑ 1|4), a=2 matches T2 (b:4 ⊑ 3|4).
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);
    const a = try sint.intern("a");
    const b = try sint.intern("b");
    const n0 = try ti.internNumberLiteral(0);
    const n1 = try ti.internNumberLiteral(1);
    const n2 = try ti.internNumberLiteral(2);
    const n3 = try ti.internNumberLiteral(3);
    const n4 = try ti.internNumberLiteral(4);

    const s = try ti.internObjectType(&.{
        mkMember(a, try ti.internUnion(&.{ n0, n2 }), false),
        mkMember(b, n4, false),
    });
    const t0 = try ti.internObjectType(&.{
        mkMember(a, n0, false),
        mkMember(b, try ti.internUnion(&.{ n1, n4 }), false),
    });
    const t1 = try ti.internObjectType(&.{
        mkMember(a, n1, false),
        mkMember(b, n2, false),
    });
    const t2 = try ti.internObjectType(&.{
        mkMember(a, n2, false),
        mkMember(b, try ti.internUnion(&.{ n3, n4 }), false),
    });
    const t = try ti.internUnion(&.{ t0, t1, t2 });
    try T.expect(try e.isAssignableTo(s, t));
}

test "Engine: discriminated union — unmatched discriminant still errors (Example3)" {
    // type S = { a: 0 | 2, b: 4 }
    // type T = { a: 0, b: 1|4 } | { a: 1, b: 2|4 } | { a: 2, b: 3 }
    // a=2 forces T2 but b:4 is NOT ⊑ 3 ⇒ S is NOT assignable.
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);
    const a = try sint.intern("a");
    const b = try sint.intern("b");
    const n0 = try ti.internNumberLiteral(0);
    const n1 = try ti.internNumberLiteral(1);
    const n2 = try ti.internNumberLiteral(2);
    const n3 = try ti.internNumberLiteral(3);
    const n4 = try ti.internNumberLiteral(4);

    const s = try ti.internObjectType(&.{
        mkMember(a, try ti.internUnion(&.{ n0, n2 }), false),
        mkMember(b, n4, false),
    });
    const t0 = try ti.internObjectType(&.{
        mkMember(a, n0, false),
        mkMember(b, try ti.internUnion(&.{ n1, n4 }), false),
    });
    const t1 = try ti.internObjectType(&.{
        mkMember(a, n1, false),
        mkMember(b, try ti.internUnion(&.{ n2, n4 }), false),
    });
    const t2 = try ti.internObjectType(&.{
        mkMember(a, n2, false),
        mkMember(b, n3, false),
    });
    const t = try ti.internUnion(&.{ t0, t1, t2 });
    try T.expect(!try e.isAssignableTo(s, t));
}

test "Engine: discriminated union — missing non-discriminant prop still errors (Example4)" {
    // type S = { a: 0 | 2, b: 4 }
    // type T = { a:0, b:1|4 } | { a:1, b:2 } | { a:2, b:3|4, c:string }
    // a=2 forces T2 but S lacks required `c` ⇒ NOT assignable.
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);
    const a = try sint.intern("a");
    const b = try sint.intern("b");
    const c = try sint.intern("c");
    const n0 = try ti.internNumberLiteral(0);
    const n1 = try ti.internNumberLiteral(1);
    const n2 = try ti.internNumberLiteral(2);
    const n3 = try ti.internNumberLiteral(3);
    const n4 = try ti.internNumberLiteral(4);

    const s = try ti.internObjectType(&.{
        mkMember(a, try ti.internUnion(&.{ n0, n2 }), false),
        mkMember(b, n4, false),
    });
    const t0 = try ti.internObjectType(&.{
        mkMember(a, n0, false),
        mkMember(b, try ti.internUnion(&.{ n1, n4 }), false),
    });
    const t1 = try ti.internObjectType(&.{
        mkMember(a, n1, false),
        mkMember(b, n2, false),
    });
    const t2 = try ti.internObjectType(&.{
        mkMember(a, n2, false),
        mkMember(b, try ti.internUnion(&.{ n3, n4 }), false),
        mkMember(c, Primitive.string_t, false),
    });
    const t = try ti.internUnion(&.{ t0, t1, t2 });
    try T.expect(!try e.isAssignableTo(s, t));
}

test "Engine: discriminated union — genuine type mismatch on non-discriminant still errors" {
    // S = { kind: "a"|"b", val: string }
    // T = { kind:"a", val:number } | { kind:"b", val:number }
    // Discriminant `kind` matches both, but `val: string` is NOT ⊑ number.
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);
    const kind = try sint.intern("kind");
    const val = try sint.intern("val");
    const lit_a = try ti.internStringLiteral(try sint.intern("a"));
    const lit_b = try ti.internStringLiteral(try sint.intern("b"));

    const s = try ti.internObjectType(&.{
        mkMember(kind, try ti.internUnion(&.{ lit_a, lit_b }), false),
        mkMember(val, Primitive.string_t, false),
    });
    const t0 = try ti.internObjectType(&.{
        mkMember(kind, lit_a, false),
        mkMember(val, Primitive.number_t, false),
    });
    const t1 = try ti.internObjectType(&.{
        mkMember(kind, lit_b, false),
        mkMember(val, Primitive.number_t, false),
    });
    const t = try ti.internUnion(&.{ t0, t1 });
    try T.expect(!try e.isAssignableTo(s, t));
}

test "Engine: non-discriminant union still rejects unrelated object" {
    // Target union with a uniform `kind` (not a discriminant) must not
    // be tricked into accepting a structurally-incompatible source.
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);
    const x = try sint.intern("x");
    const y = try sint.intern("y");

    // S = { x: number } ; T = { y: string } | { y: number }
    // No common discriminant; S has no `y` ⇒ not assignable.
    const s = try ti.internObjectType(&.{mkMember(x, Primitive.number_t, false)});
    const t0 = try ti.internObjectType(&.{mkMember(y, Primitive.string_t, false)});
    const t1 = try ti.internObjectType(&.{mkMember(y, Primitive.number_t, false)});
    const t = try ti.internUnion(&.{ t0, t1 });
    try T.expect(!try e.isAssignableTo(s, t));
}

// --- Recursive / deeply-nested structural relation (depth guard) ---

/// Build a left-nested object chain `{ x: { x: { x: ... leaf } } }`
/// of the requested depth, each level a *distinct* interned object id
/// so the relation engine must walk all the way down (no `src==tgt`
/// short-circuit collapses the recursion).
fn buildNestedChain(ti: *Interner, x: types.StringId, leaf: TypeId, depth: usize, tag: TypeId) !TypeId {
    var cur = leaf;
    var i: usize = 0;
    while (i < depth) : (i += 1) {
        // Mix in a per-level marker member so successive chains intern
        // to fresh ids rather than collapsing to one cached object.
        cur = try ti.internObjectType(&.{
            mkMember(x, cur, false),
            mkMember(tag, Primitive.number_t, false),
        });
    }
    return cur;
}

fn buildGeneratedNestedRecordLikeChain(
    ti: *Interner,
    names: []const types.StringId,
    leaf: TypeId,
    origin: u32,
) !TypeId {
    var cur = leaf;
    var i: usize = names.len;
    while (i > 0) {
        i -= 1;
        cur = try ti.internObjectType(&.{mkMember(names[i], cur, false)});
        ti.setTypeSymbol(cur, origin);
    }
    return cur;
}

fn buildGeneratedRecursiveUnionIndexerChain(
    ti: *Interner,
    leaf: TypeId,
    origin: u32,
    depth: usize,
) !TypeId {
    var cur = leaf;
    var i: usize = 0;
    while (i < depth) : (i += 1) {
        const obj = try ti.internObjectTypeWithIndex(&.{}, cur, Primitive.none);
        ti.setTypeSymbol(obj, origin);
        cur = try ti.internUnion(&.{ Primitive.string_t, obj });
    }
    return cur;
}

test "Engine: deeply-nested finite chain relates structurally (no false negative)" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);
    const x = try sint.intern("x");
    const tag = try sint.intern("tag");

    // A 40-deep chain over `number` should assign to a 40-deep chain
    // over `number` — well within the depth budget, so the engine must
    // give the real structural answer (true), not the overflow default.
    const src = try buildNestedChain(&ti, x, Primitive.number_t, 40, tag);
    const tgt = try buildNestedChain(&ti, x, Primitive.number_t, 40, tag);
    try T.expect(try e.isAssignableTo(src, tgt));
}

test "Engine: deeply-nested finite chain rejects genuine leaf mismatch" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);
    const x = try sint.intern("x");
    const tag = try sint.intern("tag");

    // Same shape, incompatible leaf (`string` source vs `number`
    // target). Within depth budget the engine must still report the
    // real mismatch (false). A short depth keeps the leaf reachable
    // before any overflow cutoff.
    const src = try buildNestedChain(&ti, x, Primitive.string_t, 20, tag);
    const tgt = try buildNestedChain(&ti, x, Primitive.number_t, 20, tag);
    try T.expect(!try e.isAssignableTo(src, tgt));
}

test "Engine: over-deep comparison unwinds via depth guard without overflow" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);
    const x = try sint.intern("x");
    const tag = try sint.intern("tag");

    // Chains far deeper than `max_relate_depth`. The engine must NOT
    // overflow the native stack; it returns the optimistic
    // (related/true) answer once the guard trips — matching tsc's
    // overflow-as-related behaviour for assignability. The key
    // assertion is that this terminates and produces a boolean at all.
    const deep = max_relate_depth + 50;
    const src = try buildNestedChain(&ti, x, Primitive.number_t, deep, tag);
    const tgt = try buildNestedChain(&ti, x, Primitive.number_t, deep, tag);
    try T.expect(try e.isAssignableTo(src, tgt));
    try T.expect(e.consumeRelationStackDepthOverflow());
    try T.expect(!e.consumeRelationStackDepthOverflow());
}

test "Engine: same-origin generated recursive chains short-circuit when deeply nested" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);

    const names = [_]types.StringId{
        try sint.intern("x"),
        try sint.intern("y"),
        try sint.intern("z"),
        try sint.intern("a"),
        try sint.intern("b"),
        try sint.intern("c"),
    };
    const origin: u32 = 4242;
    const src = try buildGeneratedNestedRecordLikeChain(&ti, &names, Primitive.number_t, origin);
    const tgt = try buildGeneratedNestedRecordLikeChain(&ti, &names, Primitive.string_t, origin);

    try T.expect(try e.isAssignableTo(src, tgt));
}

test "Engine: recursive union indexer aliases short-circuit through union identity" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    e.setStrictNullChecks(true);
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);

    const src_alias = try buildGeneratedRecursiveUnionIndexerChain(&ti, Primitive.number_t, 701, 6);
    const tgt_alias = try buildGeneratedRecursiveUnionIndexerChain(&ti, Primitive.string_t, 702, 6);

    try T.expect(try e.isAssignableTo(src_alias, tgt_alias));
}

test "Engine: over-deep identity comparison unwinds via depth guard without overflow" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);
    const x = try sint.intern("x");
    const tag = try sint.intern("tag");

    const deep = max_identity_depth + 40;
    const lhs = try buildNestedChain(&ti, x, Primitive.number_t, deep, tag);
    const rhs = try buildNestedChain(&ti, x, Primitive.string_t, deep, tag);
    try T.expect(try e.isIdenticalTo(lhs, rhs));
}

test "Engine: same-origin generated recursive chains short-circuit in identity comparison" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);

    const names = [_]types.StringId{
        try sint.intern("x"),
        try sint.intern("y"),
        try sint.intern("z"),
        try sint.intern("a"),
        try sint.intern("b"),
        try sint.intern("c"),
    };
    const origin: u32 = 4243;
    const lhs = try buildGeneratedNestedRecordLikeChain(&ti, &names, Primitive.number_t, origin);
    const rhs = try buildGeneratedNestedRecordLikeChain(&ti, &names, Primitive.string_t, origin);

    try T.expect(try e.isIdenticalTo(lhs, rhs));
}

test "Engine: sound mode rejects readonly-to-mutable aliasing (HM9003)" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);
    const x = try sint.intern("x");

    const ro_obj = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = false, .is_readonly = true, .is_method = false },
    });
    const mut_obj = try ti.internObjectType(&.{
        .{ .name = x, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });

    // Default TS mode allows readonly -> mutable.
    try T.expect(try e.isAssignableTo(ro_obj, mut_obj));

    // Sound mode rejects readonly -> mutable with .readonly_to_mutable, while still allowing mutable -> readonly.
    var e_sound = try Engine.init(T.allocator, &ti);
    defer e_sound.deinit();
    e_sound.setStringInterner(&sint);
    e_sound.setSoundMode(true);
    try T.expect(!try e_sound.isAssignableTo(ro_obj, mut_obj));
    try T.expectEqual(Engine.SoundViolation.readonly_to_mutable, e_sound.consumeSoundViolation());
    try T.expect(try e_sound.isAssignableTo(mut_obj, ro_obj));
}

test "Engine: sound mode rejects mutable array covariance and method bivariance (HM9004)" {
    var ti = try Interner.init(T.allocator);
    defer ti.deinit();
    var e = try Engine.init(T.allocator, &ti);
    defer e.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    e.setStringInterner(&sint);
    const a_name = try sint.intern("a");
    const b_name = try sint.intern("b");
    const handle_name = try sint.intern("handle");

    const base_obj = try ti.internObjectType(&.{
        .{ .name = a_name, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const sub_obj = try ti.internObjectType(&.{
        .{ .name = a_name, .type = Primitive.number_t, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = b_name, .type = Primitive.string_t, .is_optional = false, .is_readonly = false, .is_method = false },
    });

    const sub_arr = try ti.internArrayType(&sint, sub_obj);
    const base_arr = try ti.internArrayType(&sint, base_obj);
    const sub_method_sig = try ti.internSignature(&.{sub_obj}, Primitive.void_t, false);
    const base_method_sig = try ti.internSignature(&.{base_obj}, Primitive.void_t, false);
    const sub_handler = try ti.internObjectType(&.{
        .{ .name = handle_name, .type = sub_method_sig, .is_optional = false, .is_readonly = false, .is_method = true },
    });
    const base_handler = try ti.internObjectType(&.{
        .{ .name = handle_name, .type = base_method_sig, .is_optional = false, .is_readonly = false, .is_method = true },
    });

    // Default TS mode allows both mutable array covariance and method bivariance.
    try T.expect(try e.isAssignableTo(sub_arr, base_arr));
    try T.expect(try e.isAssignableTo(sub_handler, base_handler));

    // Sound mode rejects both with .unsound_variance.
    var e_sound = try Engine.init(T.allocator, &ti);
    defer e_sound.deinit();
    e_sound.setStringInterner(&sint);
    e_sound.setSoundMode(true);
    try T.expect(!try e_sound.isAssignableTo(sub_arr, base_arr));
    try T.expectEqual(Engine.SoundViolation.unsound_variance, e_sound.consumeSoundViolation());
    try T.expect(!try e_sound.isAssignableTo(sub_handler, base_handler));
    try T.expectEqual(Engine.SoundViolation.unsound_variance, e_sound.consumeSoundViolation());
}

test "L1Cache cap == 1 and TwoLevelCache non-evictable pending markers" {
    var l1 = try L1Cache.initWithCapacity(T.allocator, 1);
    defer l1.deinit();
    try l1.insert(packKey(.assignable, 1, 2), .yes);
    try l1.insert(packKey(.assignable, 3, 4), .no);
    try T.expectEqual(@as(u32, 1), l1.count());
    try T.expectEqual(Result.no, l1.lookup(packKey(.assignable, 3, 4)));

    var cache = try TwoLevelCache.init(T.allocator);
    defer cache.deinit();
    try cache.put(.assignable, 99999, 100000, .pending);
    var k: u32 = 1;
    while (k < L1_CAPACITY + 32) : (k += 1) {
        try cache.put(.assignable, k, k + 1, .yes);
    }
    // Active pending cycle marker must survive full L1 FIFO churn.
    try T.expectEqual(Result.pending, cache.lookup(.assignable, 99999, 100000));
    try cache.put(.assignable, 99999, 100000, .yes);
    try T.expectEqual(Result.yes, cache.lookup(.assignable, 99999, 100000));
}
