//! Incremental wrapper around `ts_program.Program`.
//!
//! `query()` brings every file up to date and reports how much work that
//! took. Files whose source and options are unchanged keep their
//! compilation.
//!
//! The program owns invalidation. Its files share one string store and
//! their checked types refer to each other, so a file can only be compiled
//! by the program, and an edit retires the file together with everything
//! that imports it. This package records what the last compile saw: the
//! source hash, the revision and the imports of each file.
//!
//! Usage:
//! ```zig
//! var qp = try QueryProgram.init(gpa, &program);
//! defer qp.deinit();
//! _ = try qp.query(.{}); // first call: compiles every file
//! _ = try qp.query(.{}); // second call: zero work
//! _ = try program.updateSource("/a.ts", "let x = 2;");
//! _ = try qp.query(.{}); // re-compiles only /a.ts
//! ```

const std = @import("std");
const ts_program = @import("ts_program");
const ts_driver = @import("ts_driver");

pub const QueryError = ts_program.ProgramError;

/// Stats returned by `query()`. `compiled` is the number of files the
/// pipeline actually ran on this call; `skipped` is the number whose
/// cached compilation was reused.
pub const QueryStats = struct {
    compiled: u32,
    skipped: u32,
    revision: u32,
};

/// What the last compile of a file saw.
const Entry = struct {
    /// FNV-1a hash of the source bytes.
    source_hash: u64,
    /// The `query()` revision that compiled the file.
    last_compile_revision: u32,
    /// The files it imported.
    dependencies: std.ArrayListUnmanaged(ts_program.FileId),

    fn deinit(self: *Entry, gpa: std.mem.Allocator) void {
        self.dependencies.deinit(gpa);
    }
};

pub const QueryProgram = struct {
    gpa: std.mem.Allocator,
    program: *ts_program.Program,
    /// Per-file last-known-good cache. Keyed by FileId.
    entries: std.AutoHashMapUnmanaged(ts_program.FileId, Entry),
    /// Bumped on every `query()` call so callers can correlate stats
    /// across runs.
    revision: u32,
    /// Preserved from the most recent `query()` call so `recompileIfChanged`
    /// does not discard caller compiler options (e.g. strict/target/JSX).
    last_options: ts_driver.CompileOptions = .{},
    last_options_hash: ?u64 = null,

    pub fn init(gpa: std.mem.Allocator, program: *ts_program.Program) QueryProgram {
        return .{
            .gpa = gpa,
            .program = program,
            .entries = .empty,
            .revision = 0,
            .last_options = .{},
            .last_options_hash = null,
        };
    }

    fn hashAny(hasher: *std.hash.Wyhash, value: anytype) void {
        const ValT = @TypeOf(value);
        switch (@typeInfo(ValT)) {
            .void, .null, .@"fn", .type, .comptime_int, .comptime_float => {},
            .bool => hasher.update(&.{@intFromBool(value)}),
            .int => hasher.update(std.mem.asBytes(&value)),
            .float => hasher.update(std.mem.asBytes(&value)),
            .@"enum" => {
                const tag = @backingInt(value);
                hasher.update(std.mem.asBytes(&tag));
            },
            .optional => {
                if (value) |inner| {
                    hasher.update(&.{1});
                    hashAny(hasher, inner);
                } else {
                    hasher.update(&.{0});
                }
            },
            .@"struct" => |s| {
                inline for (s.field_names) |name| {
                    hashAny(hasher, @field(value, name));
                }
            },
            .@"union" => |u| {
                if (u.tag_type != null) {
                    const tag = std.meta.activeTag(value);
                    hashAny(hasher, tag);
                    switch (value) {
                        inline else => |payload| hashAny(hasher, payload),
                    }
                }
            },
            .array => {
                for (value) |item| hashAny(hasher, item);
            },
            .pointer => |p| {
                if (p.size == .slice) {
                    const len = value.len;
                    hasher.update(std.mem.asBytes(&len));
                    if (p.child == u8) {
                        hasher.update(value);
                    } else {
                        for (value) |item| hashAny(hasher, item);
                    }
                } else if (p.size == .one) {
                    const addr = @intFromPtr(value);
                    hasher.update(std.mem.asBytes(&addr));
                }
            },
            else => {},
        }
    }

    fn hashCompileOptions(options: ts_driver.CompileOptions) u64 {
        var hasher = std.hash.Wyhash.init(0x517cc1b727220a95);
        hashAny(&hasher, options);
        return hasher.final();
    }

    pub fn deinit(self: *QueryProgram) void {
        var it = self.entries.iterator();
        while (it.next()) |e| e.value_ptr.deinit(self.gpa);
        self.entries.deinit(self.gpa);
    }

    /// Bring every file up to date. A file is compiled when it has no
    /// checked compilation, when its source no longer hashes to what the
    /// last compile saw, or when it imports such a file. New `options`
    /// recompile everything.
    pub fn query(self: *QueryProgram, options: ts_driver.CompileOptions) QueryError!QueryStats {
        const opts_hash = hashCompileOptions(options);
        const options_changed = if (self.last_options_hash) |previous| previous != opts_hash else false;

        // `updateSource` retires a file and its importers. Route sources
        // that were replaced on the file itself through it as well.
        for (self.program.files.items) |f| {
            if (!isCompiled(f)) continue;
            const entry = self.entries.get(f.id) orelse continue;
            if (entry.source_hash != hashSource(f.source)) _ = try self.program.updateSource(f.path, f.source);
        }

        self.last_options = options;
        self.last_options_hash = opts_hash;
        self.revision += 1;

        var stale: std.ArrayListUnmanaged(ts_program.FileId) = .empty;
        defer stale.deinit(self.gpa);
        var skipped: u32 = 0;
        for (self.program.files.items) |f| {
            if (!f.present or f.redirect_target != null) continue;
            if (options_changed or !isCompiled(f)) {
                try stale.append(self.gpa, f.id);
            } else {
                skipped += 1;
            }
        }

        if (options_changed) {
            try self.program.recompileAll(options);
        } else if (stale.items.len > 0) {
            try self.program.compileAll(options);
        }
        for (stale.items) |id| try self.recordCompile(id);

        return .{
            .compiled = @intCast(stale.items.len),
            .skipped = skipped,
            .revision = self.revision,
        };
    }

    fn isCompiled(f: *const ts_program.File) bool {
        const c = f.compilation orelse return false;
        return c.check_state != .bound;
    }

    fn recordCompile(self: *QueryProgram, id: ts_program.FileId) QueryError!void {
        const f = self.program.fileById(id);
        const slot = try self.entries.getOrPut(self.gpa, id);
        if (!slot.found_existing) slot.value_ptr.dependencies = .empty;
        slot.value_ptr.source_hash = hashSource(f.source);
        slot.value_ptr.last_compile_revision = self.revision;
        slot.value_ptr.dependencies.clearRetainingCapacity();
        try slot.value_ptr.dependencies.appendSlice(self.gpa, f.imports.items);
    }

    /// Give `path` new content and recompile what depends on it, with the
    /// options of the last `query()`. Returns false, and does no work, when
    /// the content is what the last compile saw. Returns `error.NotFound`
    /// when the program has no such file.
    pub fn recompileIfChanged(
        self: *QueryProgram,
        path: []const u8,
        new_content: []const u8,
    ) QueryError!bool {
        const id = self.program.lookupPath(path) orelse return error.NotFound;
        if (self.entries.get(id)) |entry| {
            if (entry.source_hash == hashSource(new_content) and isCompiled(self.program.fileById(id))) return false;
        }
        _ = try self.program.updateSource(path, new_content);
        _ = try self.query(self.last_options);
        return true;
    }

    /// Inspect: the cached dependency set for `id` from its last
    /// compile, or `null` if we've never compiled it.
    pub fn cachedDependencies(self: *const QueryProgram, id: ts_program.FileId) ?[]const ts_program.FileId {
        const e = self.entries.getPtr(id) orelse return null;
        return e.dependencies.items;
    }

    /// Inspect: was this file compiled (or skipped) on the most
    /// recent `query()` call?
    pub fn lastCompileRevision(self: *const QueryProgram, id: ts_program.FileId) ?u32 {
        const e = self.entries.get(id) orelse return null;
        return e.last_compile_revision;
    }
};

/// FNV-1a 64-bit. Plenty of bits to avoid collisions on the file
/// counts we care about; ~2GB/s on modern hardware.
fn hashSource(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}

// =============================================================================
// Tests
// =============================================================================

const ts_resolver = @import("ts_resolver");
const T = std.testing;

test "QueryProgram: first call compiles every file" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var p = ts_program.Program.init(T.allocator, &resolver);
    defer p.deinit();
    _ = try p.add("/a.ts", "let x: number = 1;");
    _ = try p.add("/b.ts", "let y: string = \"hi\";");

    var qp = QueryProgram.init(T.allocator, &p);
    defer qp.deinit();

    const stats = try qp.query(.{});
    try T.expectEqual(@as(u32, 2), stats.compiled);
    try T.expectEqual(@as(u32, 0), stats.skipped);
    try T.expectEqual(@as(u32, 1), stats.revision);
    for (p.files.items) |f| try T.expect(f.compilation != null);
}

test "QueryProgram: second call with no edits skips every file" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var p = ts_program.Program.init(T.allocator, &resolver);
    defer p.deinit();
    _ = try p.add("/a.ts", "let x: number = 1;");
    _ = try p.add("/b.ts", "let y: string = \"hi\";");
    _ = try p.add("/c.ts", "let z: boolean = true;");

    var qp = QueryProgram.init(T.allocator, &p);
    defer qp.deinit();

    _ = try qp.query(.{});
    const second = try qp.query(.{});
    try T.expectEqual(@as(u32, 0), second.compiled);
    try T.expectEqual(@as(u32, 3), second.skipped);
    try T.expectEqual(@as(u32, 2), second.revision);
}

test "QueryProgram: edited file recompiles, untouched files skip" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var p = ts_program.Program.init(T.allocator, &resolver);
    defer p.deinit();
    const a = try p.add("/a.ts", "let a = 1;");
    _ = try p.add("/b.ts", "let b = 2;");
    _ = try p.add("/c.ts", "let c = 3;");

    var qp = QueryProgram.init(T.allocator, &p);
    defer qp.deinit();

    _ = try qp.query(.{});
    // Touch only /a.ts.
    _ = try p.updateSource("/a.ts", "let a = 999;");

    const stats = try qp.query(.{});
    try T.expectEqual(@as(u32, 1), stats.compiled);
    try T.expectEqual(@as(u32, 2), stats.skipped);
    try T.expect(std.mem.indexOf(u8, p.fileById(a).compilation.?.js, "999") != null);
}

test "QueryProgram: recompileIfChanged returns false when content unchanged" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var p = ts_program.Program.init(T.allocator, &resolver);
    defer p.deinit();
    _ = try p.add("/a.ts", "let x = 1;");

    var qp = QueryProgram.init(T.allocator, &p);
    defer qp.deinit();

    _ = try qp.query(.{});
    const rev_before = qp.revision;
    // Same bytes => no recompile, no revision bump.
    const changed = try qp.recompileIfChanged("/a.ts", "let x = 1;");
    try T.expect(!changed);
    try T.expectEqual(rev_before, qp.revision);
}

test "QueryProgram: recompileIfChanged returns true when content differs" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var p = ts_program.Program.init(T.allocator, &resolver);
    defer p.deinit();
    const a = try p.add("/a.ts", "let x = 1;");

    var qp = QueryProgram.init(T.allocator, &p);
    defer qp.deinit();

    _ = try qp.query(.{});
    const rev_before = qp.revision;
    const changed = try qp.recompileIfChanged("/a.ts", "let x = 42;");
    try T.expect(changed);
    try T.expect(qp.revision > rev_before);
    try T.expect(std.mem.indexOf(u8, p.fileById(a).compilation.?.js, "42") != null);
}

test "QueryProgram: a new initializer type in B reaches its importer A" {
    // The exported name and flags of `y` stay the same, but its type does
    // not, so A has to be checked again.
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    const a_source = "import { y } from './b'; export const z: number = y;";
    try vfs.addFile("/proj/a.ts", a_source);
    try vfs.addFile("/proj/b.ts", "export let y = 1;");
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var p = ts_program.Program.init(T.allocator, &resolver);
    defer p.deinit();
    const a_id = try p.add("/proj/a.ts", a_source);
    _ = try p.add("/proj/b.ts", "export let y = 1;");
    _ = try p.add("/proj/c.ts", "export const c = 1;");

    var qp = QueryProgram.init(T.allocator, &p);
    defer qp.deinit();

    _ = try qp.query(.{});
    try T.expect(!hasDiagnosticCode(p.fileById(a_id), 2322));

    try T.expect(try qp.recompileIfChanged("/proj/b.ts", "export let y = \"one\";"));
    try T.expectEqual(qp.revision, qp.lastCompileRevision(a_id) orelse return error.MissingEntry);
    try T.expect(hasDiagnosticCode(p.fileById(a_id), 2322));
    // C imports nothing, so it keeps its compilation.
    try T.expectEqual(@as(u32, 1), qp.lastCompileRevision(p.lookupPath("/proj/c.ts").?) orelse return error.MissingEntry);
}

fn hasDiagnosticCode(f: *const ts_program.File, code: u32) bool {
    const c = f.compilation orelse return false;
    for (c.diagnostics.items) |d| {
        if (d.code == code) return true;
    }
    return false;
}

test "QueryProgram: renaming an export of B recompiles its importer A" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/a.ts", "import { y } from './b'; export let z = y;");
    try vfs.addFile("/proj/b.ts", "export let y = 1;");
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var p = ts_program.Program.init(T.allocator, &resolver);
    defer p.deinit();
    const a_id = try p.add("/proj/a.ts", "import { y } from './b'; export let z = y;");
    const b_id = try p.add("/proj/b.ts", "export let y = 1;");

    var qp = QueryProgram.init(T.allocator, &p);
    defer qp.deinit();

    _ = try qp.query(.{});
    const a_rev_initial = qp.lastCompileRevision(a_id) orelse return error.MissingEntry;
    const b_rev_initial = qp.lastCompileRevision(b_id) orelse return error.MissingEntry;

    const changed = try qp.recompileIfChanged("/proj/b.ts", "export let q = 1;");
    try T.expect(changed);
    const a_rev = qp.lastCompileRevision(a_id) orelse return error.MissingEntry;
    const b_rev = qp.lastCompileRevision(b_id) orelse return error.MissingEntry;
    try T.expect(b_rev > b_rev_initial);
    try T.expect(a_rev > a_rev_initial);
}

test "QueryProgram: adding an export to B recompiles its importer A" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/a.ts", "import { y } from './b'; export let z = y;");
    try vfs.addFile("/proj/b.ts", "export let y = 1;");
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var p = ts_program.Program.init(T.allocator, &resolver);
    defer p.deinit();
    const a_id = try p.add("/proj/a.ts", "import { y } from './b'; export let z = y;");
    _ = try p.add("/proj/b.ts", "export let y = 1;");

    var qp = QueryProgram.init(T.allocator, &p);
    defer qp.deinit();

    _ = try qp.query(.{});
    const changed = try qp.recompileIfChanged("/proj/b.ts", "export let y = 1; export let w = 2;");
    try T.expect(changed);
    const a_rev = qp.lastCompileRevision(a_id) orelse return error.MissingEntry;
    try T.expectEqual(qp.revision, a_rev);
}

test "QueryProgram: identical updateSource value still skips on next query" {
    // updateSource clears `compilation`, so the next query *will*
    // recompile — but the cache should record the same hash and on
    // the call after that, skip again.
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var p = ts_program.Program.init(T.allocator, &resolver);
    defer p.deinit();
    _ = try p.add("/a.ts", "let x = 1;");

    var qp = QueryProgram.init(T.allocator, &p);
    defer qp.deinit();

    _ = try qp.query(.{}); // compile
    _ = try p.updateSource("/a.ts", "let x = 1;"); // same content!
    const after = try qp.query(.{});
    // Hash matches the cached entry but compilation was nulled by
    // updateSource — so we must re-run. After this call though, the
    // cache is back in sync.
    try T.expectEqual(@as(u32, 1), after.compiled);
    const final = try qp.query(.{});
    try T.expectEqual(@as(u32, 1), final.skipped);
}
