//! Context-efficient developer & AI-agent CLI commands inspired by Blood (RFC 0003):
//! - `home map [PATH] [--sig] [--docs] [--deps] [--outline] [--kind=fn|type|trait|test] [--json]`
//! - `home show [--sig | --docs | --callers] [--in PATH] [--json] SYM...`
//! - `home guide [topic|list]`
//! - `SelfProfiler` (`--self-profile` / `--self-profile-json`) & opt-in local `HOME_CALLS=1` log.

const std = @import("std");
const Io = std.Io;
const ast = @import("ast");
const Lexer = @import("lexer").Lexer;
const Parser = @import("parser").Parser;

pub const SymbolKind = enum {
    fn_decl,
    test_decl,
    struct_decl,
    enum_decl,
    type_decl,
    trait_decl,
    impl_decl,

    pub fn label(self: SymbolKind) []const u8 {
        return switch (self) {
            .fn_decl => "fn",
            .test_decl => "test",
            .struct_decl => "struct",
            .enum_decl => "enum",
            .type_decl => "type",
            .trait_decl => "trait",
            .impl_decl => "impl",
        };
    }

    pub fn matchesFilter(self: SymbolKind, filter: []const u8) bool {
        if (std.mem.eql(u8, filter, "fn")) return self == .fn_decl;
        if (std.mem.eql(u8, filter, "test")) return self == .test_decl;
        if (std.mem.eql(u8, filter, "trait")) return self == .trait_decl;
        if (std.mem.eql(u8, filter, "impl")) return self == .impl_decl;
        if (std.mem.eql(u8, filter, "type")) {
            return self == .struct_decl or self == .enum_decl or self == .type_decl;
        }
        return std.mem.eql(u8, self.label(), filter);
    }
};

pub const MapEntry = struct {
    file: []const u8,
    kind: SymbolKind,
    name: []const u8,
    signature: []const u8,
    doc: ?[]const u8,
    line: usize,
    is_public: bool,
    deps: []const []const u8 = &.{},

    pub fn deinit(self: *MapEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        allocator.free(self.name);
        allocator.free(self.signature);
        if (self.doc) |d| allocator.free(d);
        for (self.deps) |dep| allocator.free(dep);
        if (self.deps.len > 0) allocator.free(self.deps);
    }
};

pub const MapOptions = struct {
    show_sig: bool = false,
    show_docs: bool = false,
    show_deps: bool = false,
    outline: bool = false,
    json: bool = false,
    kind_filter: ?[]const u8 = null,
};

fn isIgnoredDir(name: []const u8) bool {
    const ignored = [_][]const u8{
        ".git",      "node_modules", ".zig-cache", "zig-cache",
        "zig-out",   "pantry",       "dist",       "target",
        ".home-cache",
    };
    for (ignored) |ign| {
        if (std.mem.eql(u8, name, ign)) return true;
    }
    return false;
}

pub fn collectHomeFiles(
    allocator: std.mem.Allocator,
    io: Io,
    target_path: []const u8,
    out: *std.ArrayList([]u8),
) !void {
    if (std.mem.endsWith(u8, target_path, ".home") or std.mem.endsWith(u8, target_path, ".hm")) {
        try out.append(allocator, try allocator.dupe(u8, target_path));
        return;
    }
    var dir = Io.Dir.cwd().openDir(io, target_path, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => {
            try out.append(allocator, try allocator.dupe(u8, target_path));
            return;
        },
        else => return err,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (isIgnoredDir(entry.name)) continue;
            const sub = try std.fs.path.join(allocator, &.{ target_path, entry.name });
            defer allocator.free(sub);
            try collectHomeFiles(allocator, io, sub, out);
        } else if (entry.kind == .file) {
            if (std.mem.endsWith(u8, entry.name, ".home") or std.mem.endsWith(u8, entry.name, ".hm")) {
                try out.append(allocator, try std.fs.path.join(allocator, &.{ target_path, entry.name }));
            }
        }
    }
}

fn formatFnSignatureAlloc(allocator: std.mem.Allocator, f: *const ast.FnDecl) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    if (f.is_public) try buf.appendSlice(allocator, "pub ");
    if (f.is_unsafe) try buf.appendSlice(allocator, "unsafe ");
    if (f.is_extern) try buf.appendSlice(allocator, "extern ");
    if (f.is_async) try buf.appendSlice(allocator, "async ");
    try buf.appendSlice(allocator, if (f.is_test) "test " else "fn ");
    try buf.appendSlice(allocator, f.name);
    try buf.append(allocator, '(');
    for (f.params, 0..) |p, idx| {
        if (idx > 0) try buf.appendSlice(allocator, ", ");
        try buf.appendSlice(allocator, p.name);
        if (p.type_name.len > 0) {
            try buf.appendSlice(allocator, ": ");
            try buf.appendSlice(allocator, p.type_name);
        }
    }
    try buf.append(allocator, ')');
    if (f.return_type) |rt| {
        try buf.appendSlice(allocator, ": ");
        try buf.appendSlice(allocator, rt);
    }
    if (f.requires_clauses.len > 0) {
        try buf.print(allocator, " [requires:{d}]", .{f.requires_clauses.len});
    }
    if (f.ensures_clauses.len > 0) {
        try buf.print(allocator, " [ensures:{d}]", .{f.ensures_clauses.len});
    }
    return buf.toOwnedSlice(allocator);
}

fn collectCallTargets(expr: *const ast.Expr, out: *std.StringHashMap(void)) anyerror!void {
    switch (expr.*) {
        .CallExpr => |c| {
            if (c.callee.* == .Identifier) {
                try out.put(c.callee.Identifier.name, {});
            } else if (c.callee.* == .MemberExpr) {
                try out.put(c.callee.MemberExpr.member, {});
            }
            try collectCallTargets(c.callee, out);
            for (c.args) |a| try collectCallTargets(a, out);
        },
        .BinaryExpr => |b| {
            try collectCallTargets(b.left, out);
            try collectCallTargets(b.right, out);
        },
        .UnaryExpr => |u| try collectCallTargets(u.operand, out),
        .MemberExpr => |m| try collectCallTargets(m.object, out),
        .IndexExpr => |ix| {
            try collectCallTargets(ix.array, out);
            try collectCallTargets(ix.index, out);
        },
        .IfExpr => |ie| {
            try collectCallTargets(ie.condition, out);
            try collectCallTargets(ie.then_branch, out);
            try collectCallTargets(ie.else_branch, out);
        },
        else => {},
    }
}

fn collectBlockCallTargets(block: *const ast.BlockStmt, out: *std.StringHashMap(void)) anyerror!void {
    for (block.statements) |stmt| {
        switch (stmt) {
            .LetDecl => |d| if (d.value) |v| try collectCallTargets(v, out),
            .ReturnStmt => |r| if (r.value) |v| try collectCallTargets(v, out),
            .ExprStmt => |e| try collectCallTargets(e, out),
            .IfStmt => |i| {
                try collectCallTargets(i.condition, out);
                try collectBlockCallTargets(i.then_block, out);
                if (i.else_block) |eb| try collectBlockCallTargets(eb, out);
            },
            .WhileStmt => |w| {
                try collectCallTargets(w.condition, out);
                try collectBlockCallTargets(w.body, out);
            },
            .ForStmt => |f| {
                try collectCallTargets(f.iterable, out);
                try collectBlockCallTargets(f.body, out);
            },
            .BlockStmt => |b| try collectBlockCallTargets(b, out),
            else => {},
        }
    }
}

fn optionalDoc(allocator: std.mem.Allocator, decl: anytype) !?[]u8 {
    const T = @TypeOf(decl.*);
    if (comptime @hasField(T, "doc_comment")) {
        if (decl.doc_comment) |d| return try allocator.dupe(u8, d);
    }
    return null;
}

/// Extract declaration entries from one `.home` source buffer.
pub fn extractMapEntries(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    source: []const u8,
    want_deps: bool,
    out: *std.ArrayList(MapEntry),
) !void {
    var lex = Lexer.init(allocator, source);
    var tokens = try lex.tokenize();
    defer tokens.deinit(allocator);

    var parser = try Parser.init(allocator, tokens.items);
    defer parser.deinit();
    const prog = parser.parse() catch return;
    defer prog.deinit(allocator);

    for (prog.statements) |stmt| {
        switch (stmt) {
            .FnDecl => |f| {
                var dep_list: []const []const u8 = &.{};
                if (want_deps) {
                    var dep_map = std.StringHashMap(void).init(allocator);
                    defer dep_map.deinit();
                    try collectBlockCallTargets(f.body, &dep_map);
                    var deps_arr = std.ArrayList([]const u8).empty;
                    var it = dep_map.keyIterator();
                    while (it.next()) |k| {
                        try deps_arr.append(allocator, try allocator.dupe(u8, k.*));
                    }
                    dep_list = try deps_arr.toOwnedSlice(allocator);
                }
                try out.append(allocator, .{
                    .file = try allocator.dupe(u8, file_path),
                    .kind = if (f.is_test) .test_decl else .fn_decl,
                    .name = try allocator.dupe(u8, f.name),
                    .signature = try formatFnSignatureAlloc(allocator, f),
                    .doc = try optionalDoc(allocator, f),
                    .line = f.node.loc.line,
                    .is_public = f.is_public,
                    .deps = dep_list,
                });
            },
            .StructDecl => |s| {
                const sig = try std.fmt.allocPrint(allocator, "{s}struct {s} ({d} fields)", .{
                    if (s.is_public) "pub " else "",
                    s.name,
                    s.fields.len,
                });
                try out.append(allocator, .{
                    .file = try allocator.dupe(u8, file_path),
                    .kind = .struct_decl,
                    .name = try allocator.dupe(u8, s.name),
                    .signature = sig,
                    .doc = try optionalDoc(allocator, s),
                    .line = s.node.loc.line,
                    .is_public = s.is_public,
                });
            },
            .EnumDecl => |e| {
                const sig = try std.fmt.allocPrint(allocator, "{s}enum {s} ({d} variants)", .{
                    if (e.is_public) "pub " else "",
                    e.name,
                    e.variants.len,
                });
                try out.append(allocator, .{
                    .file = try allocator.dupe(u8, file_path),
                    .kind = .enum_decl,
                    .name = try allocator.dupe(u8, e.name),
                    .signature = sig,
                    .doc = try optionalDoc(allocator, e),
                    .line = e.node.loc.line,
                    .is_public = e.is_public,
                });
            },
            .TypeAliasDecl => |t| {
                const sig = try std.fmt.allocPrint(allocator, "{s}type {s} = {s}", .{
                    if (t.is_public) "pub " else "",
                    t.name,
                    t.target_type,
                });
                try out.append(allocator, .{
                    .file = try allocator.dupe(u8, file_path),
                    .kind = .type_decl,
                    .name = try allocator.dupe(u8, t.name),
                    .signature = sig,
                    .doc = try optionalDoc(allocator, t),
                    .line = t.node.loc.line,
                    .is_public = t.is_public,
                });
            },
            .TraitDecl => |tr| {
                const sig = try std.fmt.allocPrint(allocator, "{s}trait {s} ({d} methods)", .{
                    if (tr.is_public) "pub " else "",
                    tr.name,
                    tr.methods.len,
                });
                try out.append(allocator, .{
                    .file = try allocator.dupe(u8, file_path),
                    .kind = .trait_decl,
                    .name = try allocator.dupe(u8, tr.name),
                    .signature = sig,
                    .doc = try optionalDoc(allocator, tr),
                    .line = tr.node.loc.line,
                    .is_public = tr.is_public,
                });
            },
            else => {},
        }
    }
}

fn appendJsonStr(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

pub fn renderMapAlloc(
    allocator: std.mem.Allocator,
    entries: []const MapEntry,
    opts: MapOptions,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    if (opts.json) {
        try out.appendSlice(allocator, "{\"entries\":[");
        var first = true;
        for (entries) |e| {
            if (opts.kind_filter) |kf| if (!e.kind.matchesFilter(kf)) continue;
            if (!first) try out.append(allocator, ',');
            first = false;
            try out.appendSlice(allocator, "{\"file\":");
            try appendJsonStr(allocator, &out, e.file);
            try out.print(allocator, ",\"line\":{d},\"kind\":", .{e.line});
            try appendJsonStr(allocator, &out, e.kind.label());
            try out.appendSlice(allocator, ",\"name\":");
            try appendJsonStr(allocator, &out, e.name);
            try out.appendSlice(allocator, ",\"signature\":");
            try appendJsonStr(allocator, &out, e.signature);
            try out.append(allocator, '}');
        }
        try out.appendSlice(allocator, "]}\n");
        return out.toOwnedSlice(allocator);
    }

    for (entries) |e| {
        if (opts.kind_filter) |kf| if (!e.kind.matchesFilter(kf)) continue;
        if (opts.show_docs) {
            if (e.doc) |d| {
                try out.print(allocator, "/// {s}\n", .{d});
            }
        }
        if (opts.show_sig or opts.outline) {
            try out.print(allocator, "{s}:{d}  {s}\n", .{ e.file, e.line, e.signature });
        } else {
            try out.print(allocator, "{s}:{d}  {s} {s}\n", .{ e.file, e.line, e.kind.label(), e.name });
        }
        if (opts.show_deps and e.deps.len > 0) {
            try out.appendSlice(allocator, "    deps: ");
            for (e.deps, 0..) |dep, idx| {
                if (idx > 0) try out.appendSlice(allocator, ", ");
                try out.appendSlice(allocator, dep);
            }
            try out.append(allocator, '\n');
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn mapCommand(allocator: std.mem.Allocator, args: []const [:0]const u8, io: Io) !void {
    var opts = MapOptions{};
    var targets = std.ArrayList([]const u8).empty;
    defer targets.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--sig")) {
            opts.show_sig = true;
        } else if (std.mem.eql(u8, arg, "--docs")) {
            opts.show_docs = true;
        } else if (std.mem.eql(u8, arg, "--deps")) {
            opts.show_deps = true;
        } else if (std.mem.eql(u8, arg, "--outline")) {
            opts.outline = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            opts.json = true;
        } else if (std.mem.startsWith(u8, arg, "--kind=")) {
            opts.kind_filter = arg["--kind=".len..];
        } else if (std.mem.eql(u8, arg, "--kind")) {
            if (i + 1 >= args.len) return error.MissingArgument;
            i += 1;
            opts.kind_filter = args[i];
        } else {
            try targets.append(allocator, arg);
        }
    }
    if (targets.items.len == 0) try targets.append(allocator, ".");

    var files = std.ArrayList([]u8).empty;
    defer {
        for (files.items) |f| allocator.free(f);
        files.deinit(allocator);
    }
    for (targets.items) |t| try collectHomeFiles(allocator, io, t, &files);

    var entries = std.ArrayList(MapEntry).empty;
    defer {
        for (entries.items) |*e| e.deinit(allocator);
        entries.deinit(allocator);
    }

    for (files.items) |path| {
        const src = Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited) catch continue;
        defer allocator.free(src);
        try extractMapEntries(allocator, path, src, opts.show_deps, &entries);
    }

    const rendered = try renderMapAlloc(allocator, entries.items, opts);
    defer allocator.free(rendered);
    std.debug.print("{s}", .{rendered});
}

pub fn showCommand(allocator: std.mem.Allocator, args: []const [:0]const u8, io: Io) !void {
    var show_docs = false;
    var show_callers = false;
    var json_mode = false;
    var search_root: []const u8 = ".";
    var symbols = std.ArrayList([]const u8).empty;
    defer symbols.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--sig")) {
            // always printed
        } else if (std.mem.eql(u8, arg, "--docs")) {
            show_docs = true;
        } else if (std.mem.eql(u8, arg, "--callers")) {
            show_callers = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, arg, "--in")) {
            if (i + 1 >= args.len) return error.MissingArgument;
            i += 1;
            search_root = args[i];
        } else if (std.mem.startsWith(u8, arg, "--in=")) {
            search_root = arg["--in=".len..];
        } else {
            try symbols.append(allocator, arg);
        }
    }

    if (symbols.items.len == 0) {
        std.debug.print("Usage: home show [--sig] [--docs] [--callers] [--in PATH] [--json] SYMBOL...\n", .{});
        return error.MissingArgument;
    }

    var files = std.ArrayList([]u8).empty;
    defer {
        for (files.items) |f| allocator.free(f);
        files.deinit(allocator);
    }
    try collectHomeFiles(allocator, io, search_root, &files);

    var entries = std.ArrayList(MapEntry).empty;
    defer {
        for (entries.items) |*e| e.deinit(allocator);
        entries.deinit(allocator);
    }

    for (files.items) |path| {
        const src = Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited) catch continue;
        defer allocator.free(src);
        try extractMapEntries(allocator, path, src, show_callers, &entries);
    }

    var found_any = false;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);

    if (json_mode) try out.appendSlice(allocator, "{\"matches\":[");
    var first = true;

    for (symbols.items) |wanted| {
        for (entries.items) |e| {
            if (!std.mem.eql(u8, e.name, wanted)) continue;
            found_any = true;
            if (json_mode) {
                if (!first) try out.append(allocator, ',');
                first = false;
                try out.appendSlice(allocator, "{\"file\":");
                try appendJsonStr(allocator, &out, e.file);
                try out.print(allocator, ",\"line\":{d},\"name\":", .{e.line});
                try appendJsonStr(allocator, &out, e.name);
                try out.appendSlice(allocator, ",\"signature\":");
                try appendJsonStr(allocator, &out, e.signature);
                try out.append(allocator, '}');
            } else {
                if (show_docs) {
                    if (e.doc) |d| try out.print(allocator, "/// {s}\n", .{d});
                }
                try out.print(allocator, "{s}:{d}  {s}\n", .{ e.file, e.line, e.signature });
                if (show_callers) {
                    for (entries.items) |caller| {
                        for (caller.deps) |dep| {
                            if (std.mem.eql(u8, dep, wanted)) {
                                try out.print(allocator, "  caller: {s}:{d} {s}\n", .{ caller.file, caller.line, caller.name });
                                break;
                            }
                        }
                    }
                }
            }
        }
    }

    if (json_mode) try out.appendSlice(allocator, "]}\n");
    std.debug.print("{s}", .{out.items});
    if (!found_any) return error.SymbolNotFound;
}

/// Embedded offline reference guide (`home guide [topic|list]`).
pub fn guideTopicText(topic: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, topic, "list") or topic.len == 0) {
        return
            \\Home Offline Guide Topics (`home guide <topic>`):
            \\  language    Core syntax, variables, structs, enums, match, comptime
            \\  ownership   Hybrid borrowing (D001/D010), views, linear types, defer/errdefer
            \\  contracts   requires/ensures, refinement types, `home verify`, *.verdict.axioms
            \\  effects     Static capabilities (`needs`/`provide`) and package sandboxing
            \\  sound-ts    home.sound (HM9001-HM9009) and RFC 0001 machine types
            \\  testing     Unit tests, property shrinking, Tape replay tokens, deterministic sim
            \\  perf        @budget, @overflow(wrap), HOME_RT_* slab switches, --self-profile
            \\  traps       Common diagnostics, anti-gaming rules, and runtime traps
            \\
        ;
    }
    if (std.mem.eql(u8, topic, "language")) {
        return
            \\# Home Language Quick Reference
            \\- Bindings: `let x = 1` (immutable), `let mut y = 2` (mutable), `const K = 10`
            \\- Functions: `fn add(a: i32, b: i32): i32 { return a + b }`
            \\- Null safety & errors: `?.`, `?:`, `??`, `Result<T, E>` with `?`, `defer`, `errdefer`
            \\- Data: `struct`, `enum`, `trait`, `impl`, `match`, `comptime`, `type P = u64 where self <= 100`
            \\- Inspection: `home map <dir> --sig`, `home show --callers <sym>`, `home lint --dead <file>`
            \\
        ;
    }
    if (std.mem.eql(u8, topic, "ownership")) {
        return
            \\# Home Ownership & Resource Safety (D001 / D010 / RFC 0003)
            \\- Parameters borrow by default (`T`), mutably borrow with `mut T`, and take ownership with `own T`.
            \\- `defer` runs on every scope exit; `errdefer` runs only on error/`?` unwind (infallible).
            \\- `linear struct` values must be consumed exactly once along every exit path.
            \\- Allocator debug switches: `HOME_RT_SCRUB=1` (0xDD poison), `HOME_RT_NOCACHE=1`, `HOME_RT_GUARD=1`.
            \\
        ;
    }
    if (std.mem.eql(u8, topic, "contracts")) {
        return
            \\# Home Contracts & Verification (RFC 0002)
            \\- Preconditions & postconditions: `requires index < items.len`, `ensures |result| result >= 0`.
            \\- Refinement types: `type Percent = u64 where self <= 100`.
            \\- Static verification: `home verify [--only <prefix>] [--format=json] [--emit-axioms] <path>`.
            \\- Open obligations emit `HM9101` (ensures), `HM9102` (callee requires), `HM9103` (bounds),
            \\  `HM9104` (div non-zero), `HM9105` (overflow).
            \\- Never weaken `ensures`, strengthen public `requires`, or add `unsafe` axioms to turn checks green.
            \\
        ;
    }
    if (std.mem.eql(u8, topic, "effects")) {
        return
            \\# Home Capabilities & Effects (RFC 0003)
            \\- Declare required capabilities on functions: `fn load() needs { Fs, Clock } { ... }`.
            \\- Supply implementations lexically: `provide { MemFs, Clock.Fixed } { ... }`.
            \\- Empty `needs {}` guarantees purity for contracts (`requires`/`ensures`) and `comptime`.
            \\- External packages default to zero host capabilities (`caps: []`, `allow_ffi: false`).
            \\
        ;
    }
    if (std.mem.eql(u8, topic, "sound-ts")) {
        return
            \\# Home Sound TypeScript Mode (`home.sound`)
            \\- Enable via `home tsc --home-sound`, `home run --sound`, or `HOME_RUN_SOUND=1`.
            \\- Closes TS holes: HM9001 (`any`), HM9002 (unmodeled any), HM9003 (readonly->mut),
            \\  HM9004 (bivariance/mutable covariance), HM9005 (unchecked `as`), HM9006 (`!`),
            \\  HM9007 (`@ts-ignore`), HM9008 (unverified type predicate), HM9009 (mixed machine ints).
            \\
        ;
    }
    if (std.mem.eql(u8, topic, "testing")) {
        return
            \\# Home Testing, Shrinking & Deterministic Simulation
            \\- `home test` runs unit tests and Tape-driven property tests with automatic shrinking.
            \\- Reproducible `hm1_...` replay tokens can be stored directly in regression tests.
            \\- Lint test quality with `home lint` (`home/assertless-test`, `home/conditional-assert`, `home/sleep-in-test`).
            \\
        ;
    }
    if (std.mem.eql(u8, topic, "perf")) {
        return
            \\# Home Performance, Budgets & Profiling
            \\- `@budget(max_steps: ..., max_heap_allocs: 0)` enforces comptime caps and zero-alloc hot paths.
            \\- `@overflow(wrap)` opts a function into wrapping arithmetic (`D006` traps in debug by default).
            \\- Pass `--self-profile` / `--self-profile-json` to inspect compiler stage latency.
            \\- Set `HOME_CALLS=1` to append local CLI timing logs to `~/.home/calls.jsonl`.
            \\
        ;
    }
    if (std.mem.eql(u8, topic, "traps")) {
        return
            \\# Common Traps & Gotchas
            \\- `home lint` reuses `pickier` (`D018`) for both TS/JS and `.home` with `--reporter=stylish|compact|json`.
            \\- Use `home cache prune [--max-gb N] [--dry-run]` to manage `~/.cache/home`.
            \\- Incremental caches and `--only <prefix>` runs are dev loops, never authoritative verdicts.
            \\
        ;
    }
    return null;
}

pub fn guideCommand(args: []const [:0]const u8) !void {
    const topic = if (args.len > 0) args[0] else "list";
    if (guideTopicText(topic)) |txt| {
        std.debug.print("{s}", .{txt});
        return;
    }
    std.debug.print("Unknown guide topic '{s}'. Run `home guide list` to see available topics.\n", .{topic});
    return error.UnknownTopic;
}

/// `home cache prune [--max-gb N] [--dry-run]` — manages external `~/.cache/home`.
pub fn cacheCommand(allocator: std.mem.Allocator, args: []const [:0]const u8, io: Io) !void {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "prune")) {
        std.debug.print("Usage: home cache prune [--max-gb N] [--dry-run]\n", .{});
        return error.InvalidArgument;
    }
    var max_gb: u64 = 10;
    var dry_run = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, args[i], "--max-gb") and i + 1 < args.len) {
            i += 1;
            max_gb = std.fmt.parseInt(u64, args[i], 10) catch return error.InvalidArgument;
        } else if (std.mem.startsWith(u8, args[i], "--max-gb=")) {
            max_gb = std.fmt.parseInt(u64, args[i]["--max-gb=".len..], 10) catch return error.InvalidArgument;
        } else {
            return error.UnknownOption;
        }
    }

    const cache_root = blk: {
        if (std.c.getenv("HOME_CACHE_DIR")) |raw| {
            const s = std.mem.span(raw);
            if (s.len > 0) break :blk try allocator.dupe(u8, s);
        }
        if (std.c.getenv("XDG_CACHE_HOME")) |raw| {
            const s = std.mem.span(raw);
            if (s.len > 0) break :blk try std.fs.path.join(allocator, &.{ s, "home" });
        }
        if (std.c.getenv("HOME")) |raw| {
            const s = std.mem.span(raw);
            if (s.len > 0) break :blk try std.fs.path.join(allocator, &.{ s, ".cache", "home" });
        }
        break :blk try allocator.dupe(u8, ".home-cache");
    };
    defer allocator.free(cache_root);

    const max_bytes: u64 = max_gb *| (1024 * 1024 * 1024);
    const CacheFile = struct {
        path: []u8,
        size: u64,
        mtime_ns: i96,

        fn older(_: void, a: @This(), b: @This()) bool {
            return a.mtime_ns < b.mtime_ns;
        }
    };
    var files = std.ArrayList(CacheFile).empty;
    defer {
        for (files.items) |f| allocator.free(f.path);
        files.deinit(allocator);
    }

    const Collector = struct {
        fn walk(alloc: std.mem.Allocator, io_ctx: Io, dir_path: []const u8, list: anytype) !void {
            var dir = Io.Dir.cwd().openDir(io_ctx, dir_path, .{ .iterate = true }) catch return;
            defer dir.close(io_ctx);
            var it = dir.iterate();
            while (try it.next(io_ctx)) |entry| {
                const child = try std.fs.path.join(alloc, &.{ dir_path, entry.name });
                if (entry.kind == .directory) {
                    defer alloc.free(child);
                    try walk(alloc, io_ctx, child, list);
                } else if (entry.kind == .file) {
                    const st = Io.Dir.cwd().statFile(io_ctx, child, .{}) catch {
                        alloc.free(child);
                        continue;
                    };
                    try list.append(alloc, .{ .path = child, .size = st.size, .mtime_ns = st.mtime.nanoseconds });
                } else {
                    alloc.free(child);
                }
            }
        }
    };
    try Collector.walk(allocator, io, cache_root, &files);

    var total: u64 = 0;
    for (files.items) |f| total += f.size;

    const target: u64 = if (max_bytes == 0) 0 else (max_bytes * 85) / 100;
    var removed: usize = 0;
    var reclaimed: u64 = 0;
    if (max_bytes == 0 or total > max_bytes) {
        std.mem.sort(CacheFile, files.items, {}, CacheFile.older);
        var cur = total;
        for (files.items) |f| {
            if (cur <= target) break;
            if (!dry_run) Io.Dir.cwd().deleteFile(io, f.path) catch continue;
            cur -|= f.size;
            reclaimed += f.size;
            removed += 1;
        }
    }

    std.debug.print("Cache {s}: scanned {d} files ({d} bytes), {s} {d} files ({d} bytes)\n", .{
        cache_root,
        files.items.len,
        total,
        if (dry_run) "would remove" else "removed",
        removed,
        reclaimed,
    });
}

/// Lightweight phase profiler (`--self-profile` / `--self-profile-json`).
pub const SelfProfiler = struct {
    pub const Phase = struct {
        name: []const u8,
        duration_ns: i128,
    };

    allocator: std.mem.Allocator,
    enabled: bool = false,
    json: bool = false,
    phases: std.ArrayList(Phase) = .empty,

    pub fn init(allocator: std.mem.Allocator, enabled: bool, json: bool) SelfProfiler {
        return .{ .allocator = allocator, .enabled = enabled, .json = json };
    }

    pub fn deinit(self: *SelfProfiler) void {
        self.phases.deinit(self.allocator);
    }

    pub fn record(self: *SelfProfiler, name: []const u8, duration_ns: i128) !void {
        if (!self.enabled) return;
        try self.phases.append(self.allocator, .{ .name = name, .duration_ns = duration_ns });
    }

    pub fn renderAlloc(self: *const SelfProfiler, allocator: std.mem.Allocator) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        if (self.json) {
            try out.appendSlice(allocator, "{\"self_profile\":[");
            for (self.phases.items, 0..) |p, idx| {
                if (idx > 0) try out.append(allocator, ',');
                try out.appendSlice(allocator, "{\"phase\":");
                try appendJsonStr(allocator, &out, p.name);
                const ms = @as(f64, @floatFromInt(p.duration_ns)) / 1_000_000.0;
                try out.print(allocator, ",\"ms\":{d:.3}}}", .{ms});
            }
            try out.appendSlice(allocator, "]}\n");
        } else {
            try out.appendSlice(allocator, "Self-profile:\n");
            var total_ns: i128 = 0;
            for (self.phases.items) |p| {
                total_ns += p.duration_ns;
                const ms = @as(f64, @floatFromInt(p.duration_ns)) / 1_000_000.0;
                try out.print(allocator, "  {s}: {d:.3} ms\n", .{ p.name, ms });
            }
            const total_ms = @as(f64, @floatFromInt(total_ns)) / 1_000_000.0;
            try out.print(allocator, "  total: {d:.3} ms\n", .{total_ms});
        }
        return out.toOwnedSlice(allocator);
    }
};

/// Opt-in local command telemetry (`HOME_CALLS=1`), writing one JSONL entry to
/// `~/.home/calls.jsonl` (never transmitted externally).
pub fn recordLocalCallLog(
    allocator: std.mem.Allocator,
    io: Io,
    command: []const u8,
    duration_ms: f64,
    exit_code: u8,
) void {
    const enabled = std.c.getenv("HOME_CALLS") orelse return;
    if (!std.mem.eql(u8, std.mem.span(enabled), "1")) return;
    const home_env = std.c.getenv("HOME") orelse return;
    const home_dir = std.mem.span(home_env);

    const log_dir = std.fs.path.join(allocator, &.{ home_dir, ".home" }) catch return;
    defer allocator.free(log_dir);
    Io.Dir.cwd().createDirPath(io, log_dir) catch return;

    const log_path = std.fs.path.join(allocator, &.{ log_dir, "calls.jsonl" }) catch return;
    defer allocator.free(log_path);

    const line = std.fmt.allocPrint(
        allocator,
        "{{\"command\":\"{s}\",\"duration_ms\":{d:.3},\"exit_code\":{d}}}\n",
        .{ command, duration_ms, exit_code },
    ) catch return;
    defer allocator.free(line);

    const file = Io.Dir.cwd().openFile(io, log_path, .{ .mode = .read_write }) catch
        (Io.Dir.cwd().createFile(io, log_path, .{}) catch return);
    defer file.close(io);
    const end_pos = file.length(io) catch return;
    file.writePositionalAll(io, line, end_pos) catch return;
}

test "dx_cli: extractMapEntries and renderMapAlloc extract signatures, deps, and JSON" {
    const allocator = std.testing.allocator;
    const src =
        \\/// Computes double of x.
        \\pub fn double(x: i32): i32 {
        \\    return x + x
        \\}
        \\struct Point { x: i32, y: i32 }
        \\fn main() {
        \\    let v = double(21)
        \\}
    ;

    var entries = std.ArrayList(MapEntry).empty;
    defer {
        for (entries.items) |*e| e.deinit(allocator);
        entries.deinit(allocator);
    }
    try extractMapEntries(allocator, "demo.home", src, true, &entries);
    try std.testing.expectEqual(@as(usize, 3), entries.items.len);

    const text = try renderMapAlloc(allocator, entries.items, .{ .show_sig = true, .show_deps = true });
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "pub fn double(x: i32): i32") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "deps: double") != null);

    const json = try renderMapAlloc(allocator, entries.items, .{ .json = true, .kind_filter = "type" });
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"Point\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"double\"") == null);
}

test "dx_cli: guideTopicText and SelfProfiler work offline" {
    try std.testing.expect(guideTopicText("list") != null);
    try std.testing.expect(guideTopicText("contracts") != null);
    try std.testing.expect(guideTopicText("nonexistent-topic") == null);

    var prof = SelfProfiler.init(std.testing.allocator, true, true);
    defer prof.deinit();
    try prof.record("parse", 1_500_000);
    try prof.record("typecheck", 2_250_000);
    const json = try prof.renderAlloc(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"phase\":\"parse\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"phase\":\"typecheck\"") != null);
}
