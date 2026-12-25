//! The stylesheet half of `Bun.build`: parsing, `@import` ordering, CSS modules
//! and printing, on Home's port of Bun's CSS parser.
//!
//! The JavaScript side owns file access and resolution. It scans each file for
//! its references (`scan`), resolves them, and then asks for the class names a
//! CSS module exports (`exports`) and for the finished stylesheet (`link`).
//! Requests and answers are JSON; every request parses the files it names, so
//! no syntax tree outlives a call.
//!
//! `link` follows `bundler/linker_context/`: `findImportedFilesInCSSOrder`,
//! `prepareCssAstsForChunk`, `generateCompileResultForCssChunk` and
//! `postProcessCSSChunk`; `exports` follows `generateCodeForLazyExport`.
const std = @import("std");
const bun = @import("bun");

const css = bun.css;
const Allocator = std.mem.Allocator;
const BabyList = bun.BabyList;
const Conditions = css.ImportConditions;
const ImportRecord = bun.ImportRecord;
const Index = bun.ast.Index;
const Ref = bun.ast.Ref;
const StyleSheet = css.BundlerStyleSheet;
const Symbol = bun.ast.Symbol;

const Op = enum { scan, exports, link };

const Request = struct {
    op: Op,
    target: bun.transpiler.options.Target = .browser,
    minify_whitespace: bool = false,
    /// Any kind of minification.
    minify: bool = false,
    /// Print each file on its own, without a comment that names it.
    bare: bool = false,
    roots: []const u32 = &.{},
    files: []const File,

    const File = struct {
        /// Relative to the working directory, for comments and class hashes.
        path: []const u8,
        source: []const u8,
        modules: bool = false,
        /// What each reference that `scan` listed resolved to.
        records: []const Record = &.{},
    };

    const Record = struct {
        /// A stylesheet of this request.
        file: ?u32 = null,
        /// The URL to print.
        url: ?[]const u8 = null,
        /// Another kind of file, which adds nothing to the stylesheet.
        other: ?[]const u8 = null,
    };
};

const Message = struct {
    text: []const u8,
    file: u32 = 0,
    /// As the parser reports them: lines from 0, columns from 1.
    line: ?u32 = null,
    column: ?u32 = null,
    /// A byte offset, for messages that are not about a token.
    offset: ?u32 = null,
};

/// `offset` and `length` are where the reference stands, in bytes.
const Reference = struct { url: []const u8, kind: bun.ImportKind, offset: i32, length: i32 };
const ClassName = struct { name: []const u8, value: []const u8 };

const Response = struct {
    errors: []const Message = &.{},
    warnings: []const Message = &.{},
    records: []const Reference = &.{},
    exports: []const []const ClassName = &.{},
    code: []const u8 = "",
};

/// The caller owns the answer.
pub fn run(gpa: Allocator, request_json: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try std.json.parseFromSliceLeaky(Request, arena, request_json, .{});
    var linker = Linker{ .arena = arena, .request = request };
    return std.json.Stringify.valueAlloc(gpa, try linker.answer(), .{});
}

const ParsedFile = struct {
    sheet: StyleSheet,
    records: BabyList(ImportRecord),
    symbols: css.SymbolList,
};

const Linker = struct {
    arena: Allocator,
    request: Request,
    files: []ParsedFile = &.{},
    symbols: Symbol.Map = .{},
    names: css.LocalsResultsMap = .{},
    errors: std.ArrayListUnmanaged(Message) = .empty,
    warnings: std.ArrayListUnmanaged(Message) = .empty,

    fn answer(this: *Linker) !Response {
        this.files = try this.arena.alloc(ParsedFile, this.request.files.len);
        for (this.request.files, this.files, 0..) |*file, *parsed, index| {
            parsed.* = try this.parse(file, @intCast(index)) orelse return this.finish(.{});
        }
        switch (this.request.op) {
            .scan => return this.finish(.{ .records = try this.references() }),
            .exports => {
                try this.nameLocals();
                try this.checkComposedNames();
                return this.finish(.{ .exports = try this.moduleExports() });
            },
            .link => {
                try this.nameLocals();
                return this.finish(.{ .code = try this.link() });
            },
        }
    }

    fn finish(this: *Linker, response: Response) Response {
        var out = response;
        out.errors = this.errors.items;
        out.warnings = this.warnings.items;
        return out;
    }

    fn targets(this: *const Linker) css.Targets {
        return css.Targets.forBundlerTarget(this.request.target);
    }

    // ---- Parsing (`.css` in `bundler/ParseTask.zig`) ----

    fn parse(this: *Linker, file: *const Request.File, index: u32) !?ParsedFile {
        var log = bun.logger.Log{};
        var options = css.ParserOptions.default(this.arena, &log);
        if (file.modules) {
            options.filename = file.path;
            options.css_modules = css.CssModuleConfig{};
        }
        var records: BabyList(ImportRecord) = .{};
        defer for (log.warnings.items) |warning| {
            const location = warning.location.?;
            bun.handleOom(this.warnings.append(this.arena, .{
                .text = warning.text,
                .file = index,
                .line = @intCast(location.line),
                .column = @intCast(location.column),
            }));
        };

        var sheet, var extra = switch (StyleSheet.parseBundler(this.arena, file.source, options, &records, Index.init(index))) {
            .result => |result| result,
            .err => |err| {
                try this.fail(index, err);
                return null;
            },
        };
        if (sheet.minify(this.arena, .{ .targets = this.targets(), .unused_symbols = .{} }, &extra).asErr()) |err| {
            try this.fail(index, err);
            return null;
        }
        // The log is this call's; nothing reports to it from here on.
        sheet.options.logger = null;

        for (file.records, 0..) |resolved, i| {
            const record = records.mut(i);
            if (resolved.file) |target| record.source_index = Index.init(target);
            if (resolved.url) |url| record.path = bun.fs.Path.init(url);
        }
        return .{ .sheet = sheet, .records = records, .symbols = extra.symbols };
    }

    /// `err` is a `css.Err` of any kind.
    fn fail(this: *Linker, index: u32, err: anytype) !void {
        try this.errors.append(this.arena, .{
            .text = try std.fmt.allocPrint(this.arena, "{f}", .{err.kind}),
            .file = index,
            .line = if (err.loc) |loc| loc.line else null,
            .column = if (err.loc) |loc| loc.column else null,
        });
    }

    fn references(this: *Linker) ![]const Reference {
        var out: std.ArrayListUnmanaged(Reference) = .empty;
        for (this.files) |*file| {
            for (file.records.sliceConst()) |*record| {
                try out.append(this.arena, .{ .url = record.path.text, .kind = record.kind, .offset = record.range.loc.start, .length = record.range.len });
            }
        }
        return out.items;
    }

    // ---- CSS modules ----

    /// `LinkerContext.mangleLocalCss`.
    fn nameLocals(this: *Linker) !void {
        var lists: Symbol.NestedList = .{};
        for (this.files) |*file| try lists.append(this.arena, file.symbols);
        this.symbols = Symbol.Map.initList(lists);

        for (this.files, this.request.files, 0..) |*file, *source, index| {
            if (file.sheet.local_scope.count() == 0) continue;
            const path_hash = css.css_modules.hash(this.arena, "{s}", .{source.path}, false);
            for (file.symbols.sliceConst(), 0..) |*symbol, inner| {
                if (symbol.kind != .local_css) continue;
                const ref = Ref{ .inner_index = @intCast(inner), .source_index = @intCast(index), .tag = .symbol };
                try this.names.put(this.arena, ref, try std.fmt.allocPrint(this.arena, "{s}_{s}", .{ symbol.original_name, path_hash }));
            }
        }
    }

    fn otherFile(this: *const Linker, index: u32, record_index: u32) ?[]const u8 {
        const records = this.request.files[index].records;
        return if (record_index < records.len) records[record_index].other else null;
    }

    /// "Validate cross-file `composes: ... from`" in `scanImportsAndExports.zig`,
    /// which reports a missing class on the file that should have it.
    fn checkComposedNames(this: *Linker) !void {
        for (this.files) |*file| {
            for (file.sheet.composes.values()) |*entry| {
                for (entry.composes.slice()) |*compose| {
                    const from = compose.from orelse continue;
                    if (from != .import_record_index) continue;
                    const record = file.records.at(from.import_record_index);
                    if (!record.source_index.isValid()) continue;
                    const other = record.source_index.get();
                    for (compose.names.slice()) |name| {
                        if (this.files[other].sheet.local_scope.contains(name.v)) continue;
                        try this.failMissingClass(other, compose.loc, name.v);
                    }
                }
            }
        }
    }

    fn failMissingClass(this: *Linker, index: u32, loc: bun.logger.Loc, name: []const u8) !void {
        try this.failAt(index, loc, "The name {f} never appears in {f} as a CSS modules locally scoped class name. Note that \"composes\" only works with single class selectors.", .{ quote(name), quote(this.request.files[index].path) });
    }

    fn moduleExports(this: *Linker) ![]const []const ClassName {
        const out = try this.arena.alloc([]const ClassName, this.files.len);
        for (this.files, out, 0..) |*file, *exported, index| {
            const entries = file.sheet.local_scope.values();
            const list = try this.arena.alloc(ClassName, entries.len);
            for (entries, list) |entry, *item| {
                var composed = Composed{ .linker = this };
                try composed.visited.put(this.arena, entry.ref.toRealRef(@intCast(index)), {});
                if (entry.ref.tag.class) try composed.visitComposes(entry.ref, @intCast(index));
                const own = this.names.get(entry.ref.toRealRef(@intCast(index))).?;
                try composed.text.appendSlice(this.arena, own);
                item.* = .{ .name = file.symbols.at(entry.ref.innerIndex()).original_name, .value = composed.text.items };
            }
            exported.* = list;
        }
        return out;
    }

    const Composed = struct {
        linker: *Linker,
        visited: std.AutoArrayHashMapUnmanaged(Ref, void) = .{},
        text: std.ArrayListUnmanaged(u8) = .empty,

        fn visitName(this: *Composed, ref: css.CssRef, index: u32) Allocator.Error!void {
            const real = ref.toRealRef(index);
            if (this.visited.contains(real)) return;
            // Also ends cycles.
            try this.visited.put(this.linker.arena, real, {});
            try this.visitComposes(ref, index);
            try this.add(this.linker.names.get(real).?);
        }

        fn add(this: *Composed, name: []const u8) !void {
            try this.text.appendSlice(this.linker.arena, name);
            try this.text.append(this.linker.arena, ' ');
        }

        fn visitComposes(this: *Composed, ref: css.CssRef, index: u32) Allocator.Error!void {
            const linker = this.linker;
            const file = &linker.files[index];
            const entry = file.sheet.composes.getPtr(ref.toRealRef(index)) orelse return;
            for (entry.composes.slice()) |*compose| {
                const from = compose.from orelse {
                    for (compose.names.slice()) |name| {
                        const local = file.sheet.local_scope.get(name.v) orelse {
                            try linker.failMissingClass(index, compose.loc, name.v);
                            continue;
                        };
                        try this.visitLocal(local.ref, index, name.v, compose.loc);
                    }
                    continue;
                };
                switch (from) {
                    .import_record_index => |record_index| {
                        if (linker.otherFile(index, record_index)) |path| {
                            try linker.failAt(index, compose.loc, "Cannot use the \"composes\" property with the {f} file (it is not a CSS file)", .{quote(path)});
                            continue;
                        }
                        const record = file.records.at(record_index);
                        if (!record.source_index.isValid()) continue;
                        const other = record.source_index.get();
                        for (compose.names.slice()) |name| {
                            const local = linker.files[other].sheet.local_scope.get(name.v) orelse continue;
                            try this.visitLocal(local.ref, other, name.v, compose.loc);
                        }
                    },
                    // `composes: name from global` keeps the name as written.
                    .global => for (compose.names.slice()) |name| try this.add(name.v),
                }
            }
        }

        fn visitLocal(this: *Composed, ref: css.CssRef, index: u32, name: []const u8, loc: bun.logger.Loc) !void {
            if (ref.canBeComposed()) return this.visitName(ref, index);
            try this.linker.failAt(index, loc, "The composes property cannot be used with {f}, because it is not a single class name.", .{quote(name)});
        }
    };

    fn failAt(this: *Linker, index: u32, loc: bun.logger.Loc, comptime format: []const u8, args: anytype) !void {
        const text = try std.fmt.allocPrint(this.arena, format, args);
        const offset: u32 = @intCast(@max(loc.start, 0));
        // A class that several others compose is visited for each of them.
        for (this.errors.items) |message| {
            if (message.file == index and message.offset == offset and std.mem.eql(u8, message.text, text)) return;
        }
        try this.errors.append(this.arena, .{ .text = text, .file = index, .offset = offset });
    }

    // ---- Import order (`findImportedFilesInCSSOrder.zig`) ----

    const Layers = BabyList(css.LayerName);

    const Entry = struct {
        conditions: BabyList(Conditions) = .{},
        kind: union(enum) {
            /// An import that a later one makes redundant, except for the
            /// position it gives its layers in the cascade.
            layers: Layers,
            external: []const u8,
            source: u32,
        },
    };

    const Order = std.ArrayListUnmanaged(Entry);

    /// Depth-first postorder: an `@import` counts every time, at its place.
    fn visit(this: *Linker, order: *Order, chain: *std.ArrayListUnmanaged(u32), index: u32, wrapping: *const BabyList(Conditions)) Allocator.Error!void {
        // Browsers skip a stylesheet that is already among its own importers.
        if (std.mem.indexOfScalar(u32, chain.items, index) != null) return;
        try chain.append(this.arena, index);
        defer _ = chain.pop();

        const file = &this.files[index];
        for (file.sheet.rules.v.items) |*rule| {
            if (rule.* != .import) continue;
            if (this.otherFile(index, rule.import.import_record_idx) != null) continue;
            const record = file.records.at(rule.import.import_record_idx);
            var conditions = wrapping.*;
            if (rule.import.hasConditions()) {
                conditions = wrapping.deepCloneInfallible(this.arena);
                // Conditions never reference files, so there are no records to
                // copy along with them.
                var unused: BabyList(ImportRecord) = .{};
                try conditions.append(this.arena, rule.import.conditionsWithImportRecords(this.arena, &unused));
            }
            if (record.source_index.isValid()) {
                try this.visit(order, chain, record.source_index.get(), &conditions);
            } else {
                try order.append(this.arena, .{ .kind = .{ .external = record.path.text }, .conditions = conditions });
            }
        }
        for (file.records.sliceConst()) |*record| {
            if (record.kind == .composes and record.source_index.isValid()) {
                try this.visit(order, chain, record.source_index.get(), wrapping);
            }
        }
        try order.append(this.arena, .{ .kind = .{ .source = index }, .conditions = wrapping.* });
    }

    fn importOrder(this: *Linker) !Order {
        var visited: Order = .empty;
        var chain: std.ArrayListUnmanaged(u32) = .empty;
        const none: BabyList(Conditions) = .{};
        for (this.request.roots) |root| try this.visit(&visited, &chain, root, &none);

        // `@import` is only allowed at the top of a file, so external imports
        // have to move there.
        var order: Order = .empty;
        for (visited.items) |entry| if (entry.kind == .external) try order.append(this.arena, entry);
        for (visited.items) |entry| if (entry.kind != .external) try order.append(this.arena, entry);

        try this.dropRepeatedImports(&order);
        return this.dropRepeatedLayers(&order);
    }

    /// The last copy of a file wins the cascade, so earlier ones only keep
    /// their layers.
    fn dropRepeatedImports(this: *Linker, order: *Order) !void {
        var sources: std.AutoArrayHashMapUnmanaged(u32, BabyList(u32)) = .{};
        var externals: bun.StringArrayHashMapUnmanaged(BabyList(u32)) = .{};
        var i = order.items.len;
        next: while (i != 0) {
            i -= 1;
            const entry = &order.items[i];
            const later: *BabyList(u32), const layers: Layers = switch (entry.kind) {
                .source => |index| .{ (try sources.getOrPutValue(this.arena, index, .{})).value_ptr, this.files[index].sheet.layer_names },
                .external => |url| .{ (try externals.getOrPutValue(this.arena, url, .{})).value_ptr, .{} },
                .layers => continue,
            };
            for (later.slice()) |j| {
                if (isRedundant(&entry.conditions, &order.items[j].conditions)) {
                    entry.kind = .{ .layers = layers };
                    continue :next;
                }
            }
            try later.append(this.arena, @intCast(i));
        }
    }

    /// Layers take their place in the cascade from their first mention, so
    /// this goes forward.
    fn dropRepeatedLayers(this: *Linker, order: *Order) !Order {
        const Seen = struct { layers: []const css.LayerName, indices: std.ArrayListUnmanaged(usize) = .empty };
        var seen: std.ArrayListUnmanaged(Seen) = .empty;
        var out: Order = .empty;

        next: for (order.items) |*entry| {
            if (entry.kind == .layers) {
                // Nothing inside an anonymous layer can be named from outside.
                for (entry.conditions.slice(), 0..) |*condition, i| {
                    if (!condition.hasAnonymousLayer()) continue;
                    entry.conditions.len = @intCast(i);
                    entry.kind = .{ .layers = .{} };
                    break;
                }
                // Without layer names only conditions that name one matter.
                if (entry.kind.layers.len == 0) {
                    while (entry.conditions.len != 0 and entry.conditions.at(entry.conditions.len - 1).layer == null) entry.conditions.len -= 1;
                    if (entry.conditions.len == 0) continue;
                }
            }

            const layers: []const css.LayerName = switch (entry.kind) {
                .source => |index| this.files[index].sheet.layer_names.sliceConst(),
                .layers => |*names| names.sliceConst(),
                .external => &.{},
            };
            const same = for (seen.items) |*candidate| {
                if (layersEqual(candidate.layers, layers)) break candidate;
            } else new: {
                try seen.append(this.arena, .{ .layers = layers });
                break :new &seen.items[seen.items.len - 1];
            };

            var j = same.indices.items.len;
            while (j != 0) {
                j -= 1;
                const earlier = same.indices.items[j];
                if (!isRedundant(&entry.conditions, &out.items[earlier].conditions)) continue;
                if (entry.kind == .layers) continue :next;
                // `@layer a;` directly before `@layer a { … }` adds nothing.
                if (j == same.indices.items.len - 1 and earlier == out.items.len - 1 and out.items[earlier].kind == .layers and
                    conditionsEqual(entry.conditions.sliceConst(), out.items[earlier].conditions.sliceConst()))
                {
                    same.indices.items.len = j;
                    out.items.len = earlier;
                    break;
                }
                // Everything but the layers still has an effect.
                try out.append(this.arena, entry.*);
                continue :next;
            }
            try same.indices.append(this.arena, out.items.len);
            try out.append(this.arena, entry.*);
        }
        return out;
    }

    // ---- Printing ----

    fn link(this: *Linker) ![]const u8 {
        if (this.request.bare) return try this.print(&this.files[0].sheet, 0, &this.files[0].records, this.request.minify) orelse "";
        const order = try this.importOrder();
        var out: std.ArrayListUnmanaged(u8) = .empty;
        var separate = false;
        for (order.items) |*entry| {
            if (entry.kind == .source and !this.request.minify_whitespace) {
                if (separate) try out.append(this.arena, '\n');
                try out.appendSlice(this.arena, "/* ");
                // The path must not end the comment.
                try out.appendSlice(this.arena, try std.mem.replaceOwned(u8, this.arena, this.request.files[entry.kind.source].path, "*/", "*\\/"));
                try out.appendSlice(this.arena, " */\n");
            }
            const code = try this.printEntry(entry) orelse return "";
            if (code.len > 0) separate = true;
            try out.appendSlice(this.arena, code);
        }
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(this.arena, '\n');
        return out.items;
    }

    /// `prepareCssAstsForChunk`, then `generateCompileResultForCssChunk`.
    fn printEntry(this: *Linker, entry: *const Entry) !?[]const u8 {
        const no_records: BabyList(ImportRecord) = .{};
        switch (entry.kind) {
            .layers => |*layers| {
                var sheet = emptySheet(this.arena);
                if (layers.len > 0) {
                    var names: css.SmallList(css.LayerName, 1) = .{};
                    for (layers.sliceConst()) |layer| names.append(this.arena, layer);
                    try sheet.rules.v.append(this.arena, .{ .layer_statement = .{ .names = names, .loc = css.Location.dummy() } });
                }
                try this.wrap(&sheet, &entry.conditions);
                return this.print(&sheet, 0, &no_records, this.request.minify_whitespace);
            },
            .external => |external| {
                // Several sets of conditions cannot be joined: each may name a
                // layer, and that layer only exists where the outer conditions
                // hold. An import of a data: stylesheet keeps the nesting.
                var url = external;
                var i = entry.conditions.len;
                while (i > 1) {
                    i -= 1;
                    const inner = try this.importSheet(url, entry.conditions.at(i));
                    const code = try this.print(&inner, 0, &no_records, this.request.minify) orelse return null;
                    url = try dataUrl(this.arena, std.mem.trim(u8, code, " \n\r\t"));
                }
                const none = Conditions{};
                const sheet = try this.importSheet(url, if (entry.conditions.len > 0) entry.conditions.at(0) else &none);
                return this.print(&sheet, 0, &no_records, this.request.minify_whitespace);
            },
            .source => |index| {
                // A file may be imported several times under other conditions,
                // so its own rule list stays as it is.
                var sheet = this.files[index].sheet;
                const rules = sheet.rules.v.items;
                sheet.rules = .{};
                // The imports are resolved by now. `@layer` statements between
                // them still decide the order of the layers.
                var in_prefix = true;
                for (rules) |rule| {
                    switch (rule) {
                        .import, .ignored => if (in_prefix) continue,
                        .layer_statement => {},
                        else => in_prefix = false,
                    }
                    try sheet.rules.v.append(this.arena, rule);
                }
                try this.wrap(&sheet, &entry.conditions);
                return this.print(&sheet, index, &this.files[index].records, this.request.minify);
            },
        }
    }

    fn importSheet(this: *Linker, url: []const u8, conditions: *const Conditions) !StyleSheet {
        var sheet = emptySheet(this.arena);
        try sheet.rules.v.append(this.arena, .{ .import = css.ImportRule.fromConditionsAndUrl(url, conditions.*) });
        return sheet;
    }

    /// Null after a printing error, which is then in `errors`.
    fn print(this: *Linker, sheet: *const StyleSheet, index: u32, records: *const BabyList(ImportRecord), minify: bool) !?[]const u8 {
        // Every reference is a finished URL by now, never a file to look up.
        const urls = try this.arena.alloc([]const u8, this.files.len);
        @memset(urls, "");
        const printed = sheet.toCss(this.arena, .{ .targets = this.targets(), .minify = minify }, .{
            .import_records = records,
            .ast_urls_for_css = urls,
            .ast_unique_key_for_additional_file = urls,
        }, &this.names, &this.symbols);
        switch (printed) {
            .result => |result| return result.code,
            .err => |err| {
                try this.fail(index, err);
                return null;
            },
        }
    }

    /// `wrapRulesWithConditions`: the innermost conditions come last.
    fn wrap(this: *Linker, sheet: *StyleSheet, conditions: *const BabyList(Conditions)) !void {
        const loc = css.Location.dummy();
        var i = conditions.len;
        while (i > 0) {
            i -= 1;
            const item = conditions.at(i);
            // An empty layer still takes its place in the cascade.
            if (item.layer) |layer| {
                const rules = sheet.rules;
                if (rules.v.items.len == 0 and layer.v == null) continue;
                sheet.rules = .{};
                try sheet.rules.v.append(this.arena, if (rules.v.items.len > 0)
                    .{ .layer_block = .{ .name = layer.v, .rules = rules, .loc = loc } }
                else
                    .{ .layer_statement = .{ .names = css.SmallList(css.LayerName, 1).withOne(layer.v.?), .loc = loc } });
            }
            if (sheet.rules.v.items.len == 0) continue;
            if (item.supports) |*supports| {
                const rules = sheet.rules;
                sheet.rules = .{};
                try sheet.rules.v.append(this.arena, .{ .supports = .{ .condition = supports.deepClone(this.arena), .rules = rules, .loc = loc } });
            }
            if (item.media.media_queries.items.len > 0) {
                const rules = sheet.rules;
                sheet.rules = .{};
                try sheet.rules.v.append(this.arena, .{ .media = .{ .query = item.media.deepClone(this.arena), .rules = rules, .loc = loc } });
            }
        }
    }
};

fn emptySheet(allocator: Allocator) StyleSheet {
    return StyleSheet.empty(allocator);
}

fn quote(text: []const u8) std.json.Formatter([]const u8) {
    return std.json.fmt(text, .{});
}

fn layersEqual(a: []const css.LayerName, b: []const css.LayerName) bool {
    if (a.len != b.len) return false;
    for (a, b) |*x, *y| if (!x.eql(y)) return false;
    return true;
}

fn conditionsEqual(a: []const Conditions, b: []const Conditions) bool {
    if (a.len != b.len) return false;
    for (a, b) |*x, *y| {
        if (!x.layersEql(y) or !x.supportsEql(y) or !x.media.eql(&y.media)) return false;
    }
    return true;
}

/// Whether `later` applies wherever `earlier` does: its conditions are a prefix
/// of the earlier ones, each the same or less strict. Layers are handled apart.
fn isRedundant(earlier: *const BabyList(Conditions), later: *const BabyList(Conditions)) bool {
    if (later.len > earlier.len) return false;
    for (later.sliceConst(), earlier.sliceConst()[0..later.len]) |*b, *a| {
        if (!a.layersEql(b)) return false;
        const same_supports = a.supportsEql(b);
        const same_media = a.media.eql(&b.media);
        if (same_supports and same_media) continue;
        if (same_media and b.supports == null) continue;
        if (same_supports and b.media.media_queries.items.len == 0) continue;
        return false;
    }
    return true;
}

/// `DataURL.encodeStringAsShortestDataURL`.
fn dataUrl(allocator: Allocator, text: []const u8) ![]const u8 {
    const prefix = "data:text/css,";
    var escaped: std.ArrayListUnmanaged(u8) = .empty;
    try escaped.appendSlice(allocator, prefix);
    // Trailing control characters would be trimmed from the URL.
    var trailing = text.len;
    while (trailing > 0 and text[trailing - 1] <= 0x20 and std.mem.indexOfScalar(u8, "\t\n\r", text[trailing - 1]) == null) trailing -= 1;
    for (text, 0..) |c, i| {
        const escape = switch (c) {
            '\t', '\n', '\r', '#' => true,
            '%' => i + 2 < text.len and std.ascii.isHex(text[i + 1]) and std.ascii.isHex(text[i + 2]),
            else => i >= trailing,
        };
        if (escape) try escaped.print(allocator, "%{X:0>2}", .{c}) else try escaped.append(allocator, c);
    }
    const encoder = std.base64.standard.Encoder;
    const base64_prefix = "data:text/css;base64,";
    const base64_len = base64_prefix.len + encoder.calcSize(text.len);
    if (escaped.items.len <= base64_len and std.unicode.utf8ValidateSlice(text)) return escaped.items;
    const out = try allocator.alloc(u8, base64_len);
    @memcpy(out[0..base64_prefix.len], base64_prefix);
    _ = encoder.encode(out[base64_prefix.len..], text);
    return out;
}

test "scan lists references and problems" {
    const allocator = std.testing.allocator;
    const ok = try run(allocator, "{\"op\":\"scan\",\"files\":[{\"path\":\"a.css\",\"source\":\"@import 'b.css' print; a{background:url(x.png)}\"}]}");
    defer allocator.free(ok);
    try std.testing.expectEqualStrings("{\"errors\":[],\"warnings\":[],\"records\":[{\"url\":\"b.css\",\"kind\":\"at\",\"offset\":0,\"length\":1},{\"url\":\"x.png\",\"kind\":\"url\",\"offset\":36,\"length\":10}],\"exports\":[],\"code\":\"\"}", ok);
    const bad = try run(allocator, "{\"op\":\"scan\",\"files\":[{\"path\":\"a.css\",\"source\":\"}{color:red}\"}]}");
    defer allocator.free(bad);
    try std.testing.expect(std.mem.indexOf(u8, bad, "\"text\":\"Invalid selector. Empty selector is not allowed\"") != null);
}

test "link wraps imports in their conditions" {
    const allocator = std.testing.allocator;
    const out = try run(allocator, "{\"op\":\"link\",\"roots\":[0],\"files\":[{\"path\":\"a.css\",\"source\":\"@import 'b.css' layer(base) print; a{color:red}\",\"records\":[{\"file\":1}]},{\"path\":\"b.css\",\"source\":\"b{color:blue}\"}]}");
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "/* b.css */\\n@media print {\\n  @layer base {\\n    b {") != null);
}
