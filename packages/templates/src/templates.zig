const std = @import("std");
const fs = std.fs;

/// Template value types
pub const Value = union(enum) {
    string: []const u8,
    int: i64,
    float: f64,
    boolean: bool,
    array: []const Value,
    object: std.StringHashMapUnmanaged(Value),
    null_val: void,

    pub fn toString(self: Value, allocator: std.mem.Allocator) ![]const u8 {
        return switch (self) {
            .string => |s| try allocator.dupe(u8, s),
            .int => |i| try std.fmt.allocPrint(allocator, "{d}", .{i}),
            .float => |f| try std.fmt.allocPrint(allocator, "{d:.2}", .{f}),
            .boolean => |b| try allocator.dupe(u8, if (b) "true" else "false"),
            .null_val => try allocator.dupe(u8, ""),
            .array => try allocator.dupe(u8, "[Array]"),
            .object => try allocator.dupe(u8, "[Object]"),
        };
    }

    pub fn isTruthy(self: Value) bool {
        return switch (self) {
            .string => |s| s.len > 0,
            .int => |i| i != 0,
            .float => |f| f != 0.0,
            .boolean => |b| b,
            .array => |a| a.len > 0,
            .object => true,
            .null_val => false,
        };
    }
};

/// Template context for variable resolution
pub const Context = struct {
    allocator: std.mem.Allocator,
    data: std.StringHashMap(Value),
    parent: ?*const Context = null,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .data = std.StringHashMap(Value).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        self.data.deinit();
    }

    pub fn set(self: *Self, key: []const u8, value: Value) !void {
        try self.data.put(key, value);
    }

    pub fn setString(self: *Self, key: []const u8, value: []const u8) !void {
        try self.set(key, .{ .string = value });
    }

    pub fn setInt(self: *Self, key: []const u8, value: i64) !void {
        try self.set(key, .{ .int = value });
    }

    pub fn setBool(self: *Self, key: []const u8, value: bool) !void {
        try self.set(key, .{ .boolean = value });
    }

    pub fn setArray(self: *Self, key: []const u8, value: []const Value) !void {
        try self.set(key, .{ .array = value });
    }

    pub fn get(self: *const Self, key: []const u8) ?Value {
        // Check exact key first (e.g. flat keys like "loop.index")
        if (self.data.get(key)) |val| {
            return val;
        }

        // Support multi-level dot notation: a.b.c
        if (std.mem.indexOfScalar(u8, key, '.') != null) {
            var it = std.mem.splitScalar(u8, key, '.');
            const first = it.next() orelse return null;
            if (self.data.get(first)) |root_val| {
                // Once `first` is shadowed in the current scope, NEVER fall through to
                // `self.parent` if a nested property is missing or `root_val` is not an object.
                var current = root_val;
                while (it.next()) |seg| {
                    if (current == .object) {
                        if (current.object.get(seg)) |nested| {
                            current = nested;
                        } else {
                            return null;
                        }
                    } else {
                        return null;
                    }
                }
                return current;
            }
        }

        if (self.parent) |p| {
            return p.get(key);
        }

        return null;
    }

    pub fn child(self: *const Self, allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .data = std.StringHashMap(Value).init(allocator),
            .parent = self,
        };
    }
};

/// Template engine
pub const Engine = struct {
    allocator: std.mem.Allocator,
    templates: std.StringHashMap([]const u8),
    root_dir: ?[]const u8 = null,
    cache_enabled: bool = true,
    auto_escape: bool = true,
    max_include_depth: usize = 16,
    max_block_depth: usize = 64,
    max_expansions: usize = 10_000,
    max_output_bytes: usize = 16 * 1024 * 1024,
    max_template_bytes: usize = 16 * 1024 * 1024,

    // Delimiters
    var_start: []const u8 = "{{",
    var_end: []const u8 = "}}",
    block_start: []const u8 = "{%",
    block_end: []const u8 = "%}",
    comment_start: []const u8 = "{#",
    comment_end: []const u8 = "#}",

    const Self = @This();

    const RenderBudget = struct {
        expansions: usize = 0,
        output_bytes: usize = 0,
    };

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .templates = std.StringHashMap([]const u8).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        var iter = self.templates.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.templates.deinit();
    }

    /// Register a template by name.
    /// Duplicates name & content and reserves map capacity BEFORE removing/freeing
    /// any previous entry so aliased keys cannot UAF and OOM never deletes existing entries.
    pub fn register(self: *Self, name: []const u8, content: []const u8) !void {
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        const content_copy = try self.allocator.dupe(u8, content);
        errdefer self.allocator.free(content_copy);
        try self.templates.ensureUnusedCapacity(1);

        if (self.templates.fetchRemove(name_copy)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }
        self.templates.putAssumeCapacity(name_copy, content_copy);
    }

    fn isSafeTemplatePath(path: []const u8) bool {
        if (path.len == 0) return false;
        if (std.fs.path.isAbsolute(path)) return false;
        if (path[0] == '/' or path[0] == '\\') return false;
        if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') return false;
        for (path) |c| {
            if (c == 0) return false;
        }
        var it = std.mem.splitAny(u8, path, "/\\");
        while (it.next()) |seg| {
            if (std.mem.eql(u8, seg, "..")) return false;
        }
        return true;
    }

    fn isUnderRoot(root: []const u8, candidate: []const u8) bool {
        if (std.mem.eql(u8, candidate, root)) return true;
        if (!std.mem.startsWith(u8, candidate, root)) return false;
        if (root.len == 0) return false;
        if (std.fs.path.isSep(root[root.len - 1])) return true;
        return candidate.len > root.len and std.fs.path.isSep(candidate[root.len]);
    }

    /// Load template from file (rejects absolute paths, path traversal, and symlink escapes outside `root_dir`).
    pub fn loadFile(self: *Self, name: []const u8, path: []const u8) !void {
        if (!isSafeTemplatePath(path)) return error.InvalidPath;

        const io = std.Io.Threaded.global_single_threaded.io();
        const base_dir = self.root_dir orelse ".";
        const canonical_root = std.Io.Dir.cwd().realPathFileAlloc(io, base_dir, self.allocator) catch return error.InvalidPath;
        defer self.allocator.free(canonical_root);

        const candidate = try std.fs.path.join(self.allocator, &.{ base_dir, path });
        defer self.allocator.free(candidate);

        const canonical_target = std.Io.Dir.cwd().realPathFileAlloc(io, candidate, self.allocator) catch |err| switch (err) {
            error.FileNotFound => return error.FileNotFound,
            else => return error.InvalidPath,
        };
        defer self.allocator.free(canonical_target);

        if (!isUnderRoot(canonical_root, canonical_target)) return error.InvalidPath;

        const file = try std.Io.Dir.openFileAbsolute(io, canonical_target, .{});
        defer file.close(io);

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(self.allocator);

        var chunk: [4096]u8 = undefined;
        var offset: u64 = 0;
        while (true) {
            const n = try file.readPositional(io, &.{&chunk}, offset);
            if (n == 0) break;
            if (buf.items.len > self.max_template_bytes or n > self.max_template_bytes - buf.items.len) {
                return error.FileTooBig;
            }
            try buf.appendSlice(self.allocator, chunk[0..n]);
            offset += n;
        }

        const content = try buf.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(content);

        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        try self.templates.ensureUnusedCapacity(1);

        if (self.templates.fetchRemove(name_copy)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }
        self.templates.putAssumeCapacity(name_copy, content);
    }

    /// Render a template with context
    pub fn render(self: *Self, name: []const u8, ctx: *const Context) ![]const u8 {
        const template = self.templates.get(name) orelse return error.TemplateNotFound;
        return self.renderString(template, ctx);
    }

    /// Render a template string directly
    pub fn renderString(self: *Self, template: []const u8, ctx: *const Context) ![]const u8 {
        var budget = RenderBudget{};
        return self.renderStringDepth(template, ctx, 0, 0, &budget);
    }

    fn chargeOutput(self: *Self, budget: *RenderBudget, bytes: usize) !void {
        if (bytes > self.max_output_bytes or budget.output_bytes > self.max_output_bytes - bytes) {
            return error.MaxOutputSizeExceeded;
        }
        budget.output_bytes += bytes;
    }

    fn chargeExpansion(self: *Self, budget: *RenderBudget) !void {
        if (budget.expansions >= self.max_expansions) {
            return error.MaxExpansionsExceeded;
        }
        budget.expansions += 1;
    }

    fn renderStringDepth(
        self: *Self,
        template: []const u8,
        ctx: *const Context,
        include_depth: usize,
        block_depth: usize,
        budget: *RenderBudget,
    ) anyerror![]const u8 {
        if (self.var_start.len == 0 or self.var_end.len == 0 or
            self.block_start.len == 0 or self.block_end.len == 0 or
            self.comment_start.len == 0 or self.comment_end.len == 0)
        {
            return error.InvalidDelimiters;
        }
        if (include_depth > self.max_include_depth) return error.MaxIncludeDepthExceeded;
        if (block_depth > self.max_block_depth) return error.MaxBlockDepthExceeded;
        try self.chargeExpansion(budget);

        var result: std.ArrayListUnmanaged(u8) = .empty;
        errdefer result.deinit(self.allocator);

        var i: usize = 0;
        while (i < template.len) {
            // Check for comment
            if (self.startsWith(template, i, self.comment_start)) {
                const end = self.findEnd(template, i + self.comment_start.len, self.comment_end) orelse {
                    try self.chargeOutput(budget, 1);
                    try result.append(self.allocator, template[i]);
                    i += 1;
                    continue;
                };
                i = end + self.comment_end.len;
                continue;
            }

            // Check for block tag
            if (self.startsWith(template, i, self.block_start)) {
                const tag_end = self.findEnd(template, i + self.block_start.len, self.block_end) orelse {
                    try self.chargeOutput(budget, 1);
                    try result.append(self.allocator, template[i]);
                    i += 1;
                    continue;
                };

                const tag_content = std.mem.trim(u8, template[i + self.block_start.len .. tag_end], " \t\n\r");
                const processed = try self.processBlock(
                    template,
                    tag_end + self.block_end.len,
                    tag_content,
                    ctx,
                    include_depth,
                    block_depth,
                    budget,
                );
                defer self.allocator.free(processed.content);
                try result.appendSlice(self.allocator, processed.content);
                i = processed.end_pos;
                continue;
            }

            // Check for variable — stream directly into budget-checked `result`
            if (self.startsWith(template, i, self.var_start)) {
                const end = self.findEnd(template, i + self.var_start.len, self.var_end) orelse {
                    try self.chargeOutput(budget, 1);
                    try result.append(self.allocator, template[i]);
                    i += 1;
                    continue;
                };

                try self.chargeExpansion(budget);
                const var_expr = std.mem.trim(u8, template[i + self.var_start.len .. end], " \t");
                try self.renderExprBudgeted(var_expr, ctx, budget, &result);
                i = end + self.var_end.len;
                continue;
            }

            try self.chargeOutput(budget, 1);
            try result.append(self.allocator, template[i]);
            i += 1;
        }

        return result.toOwnedSlice(self.allocator);
    }

    fn startsWith(self: *Self, template: []const u8, pos: usize, prefix: []const u8) bool {
        _ = self;
        if (pos + prefix.len > template.len) return false;
        return std.mem.eql(u8, template[pos .. pos + prefix.len], prefix);
    }

    fn findEnd(self: *Self, template: []const u8, start: usize, end_marker: []const u8) ?usize {
        _ = self;
        const offset = std.mem.indexOf(u8, template[start..], end_marker) orelse return null;
        return start + offset;
    }

    /// Evaluate variable expression, applying transformation filters BEFORE
    /// HTML escaping (preventing entity corruption like `&LT;`) and streaming
    /// directly into the budget-checked output buffer (preventing 5x pre-budget OOM).
    fn renderExprBudgeted(
        self: *Self,
        expr: []const u8,
        ctx: *const Context,
        budget: *RenderBudget,
        out: *std.ArrayListUnmanaged(u8),
    ) !void {
        var parts = std.mem.splitScalar(u8, expr, '|');
        const var_name = std.mem.trim(u8, parts.next() orelse "", " \t");

        const value = ctx.get(var_name) orelse return;
        var current = try value.toString(self.allocator);
        defer self.allocator.free(current);

        // Reject oversized raw value before running transformation filters
        if (current.len > self.max_output_bytes - budget.output_bytes) {
            return error.MaxOutputSizeExceeded;
        }

        var is_raw = false;
        var explicit_escape = false;

        while (parts.next()) |raw_filter| {
            const filter_name = std.mem.trim(u8, raw_filter, " \t");
            if (filter_name.len == 0) continue;

            if (std.mem.eql(u8, filter_name, "raw") or std.mem.eql(u8, filter_name, "safe")) {
                is_raw = true;
                explicit_escape = false;
                continue;
            }
            if (std.mem.eql(u8, filter_name, "escape") or std.mem.eql(u8, filter_name, "e")) {
                explicit_escape = true;
                is_raw = false;
                continue;
            }

            const next_val = try self.applyFilter(current, filter_name);
            self.allocator.free(current);
            current = next_val;
            if (current.len > self.max_output_bytes - budget.output_bytes) {
                return error.MaxOutputSizeExceeded;
            }
        }

        const should_escape = explicit_escape or (self.auto_escape and !is_raw);
        if (should_escape) {
            for (current) |c| {
                const slice: []const u8 = switch (c) {
                    '<' => "&lt;",
                    '>' => "&gt;",
                    '&' => "&amp;",
                    '"' => "&quot;",
                    '\'' => "&#39;",
                    else => &.{c},
                };
                try self.chargeOutput(budget, slice.len);
                try out.appendSlice(self.allocator, slice);
            }
        } else {
            try self.chargeOutput(budget, current.len);
            try out.appendSlice(self.allocator, current);
        }
    }

    fn evaluateExpr(self: *Self, expr: []const u8, ctx: *const Context) ![]const u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(self.allocator);
        var budget = RenderBudget{};
        try self.renderExprBudgeted(expr, ctx, &budget, &out);
        return out.toOwnedSlice(self.allocator);
    }

    fn applyFilter(self: *Self, value: []const u8, filter: []const u8) ![]const u8 {
        if (std.mem.eql(u8, filter, "upper")) {
            var result = try self.allocator.alloc(u8, value.len);
            for (value, 0..) |c, idx| {
                result[idx] = std.ascii.toUpper(c);
            }
            return result;
        }

        if (std.mem.eql(u8, filter, "lower")) {
            var result = try self.allocator.alloc(u8, value.len);
            for (value, 0..) |c, idx| {
                result[idx] = std.ascii.toLower(c);
            }
            return result;
        }

        if (std.mem.eql(u8, filter, "trim")) {
            const trimmed = std.mem.trim(u8, value, " \t\n\r");
            return try self.allocator.dupe(u8, trimmed);
        }

        if (std.mem.eql(u8, filter, "escape") or std.mem.eql(u8, filter, "e")) {
            return self.escapeHtml(value);
        }

        if (std.mem.eql(u8, filter, "length")) {
            return try std.fmt.allocPrint(self.allocator, "{d}", .{value.len});
        }

        // No filter match, return as-is
        return try self.allocator.dupe(u8, value);
    }

    fn escapeHtml(self: *Self, input: []const u8) ![]const u8 {
        var result: std.ArrayListUnmanaged(u8) = .empty;
        errdefer result.deinit(self.allocator);

        for (input) |c| {
            switch (c) {
                '<' => try result.appendSlice(self.allocator, "&lt;"),
                '>' => try result.appendSlice(self.allocator, "&gt;"),
                '&' => try result.appendSlice(self.allocator, "&amp;"),
                '"' => try result.appendSlice(self.allocator, "&quot;"),
                '\'' => try result.appendSlice(self.allocator, "&#39;"),
                else => try result.append(self.allocator, c),
            }
        }

        return result.toOwnedSlice(self.allocator);
    }

    const BlockResult = struct {
        content: []const u8,
        end_pos: usize,
    };

    fn processBlock(
        self: *Self,
        template: []const u8,
        start: usize,
        tag: []const u8,
        ctx: *const Context,
        include_depth: usize,
        block_depth: usize,
        budget: *RenderBudget,
    ) anyerror!BlockResult {
        // Parse tag type
        var tokens = std.mem.tokenizeAny(u8, tag, " \t\n\r");
        const keyword = tokens.next() orelse return .{ .content = try self.allocator.dupe(u8, ""), .end_pos = start };

        // if block
        if (std.mem.eql(u8, keyword, "if")) {
            const condition = tokens.rest();
            return self.processIf(template, start, condition, ctx, include_depth, block_depth, budget);
        }

        // for block
        if (std.mem.eql(u8, keyword, "for")) {
            return self.processFor(template, start, tokens.rest(), ctx, include_depth, block_depth, budget);
        }

        // Reject stray closing/branch tags instead of silently ignoring them
        if (std.mem.eql(u8, keyword, "endif") or
            std.mem.eql(u8, keyword, "else") or
            std.mem.eql(u8, keyword, "endfor"))
        {
            return error.UnexpectedBlockTag;
        }

        // include — require matched quotes and error on missing template
        if (std.mem.eql(u8, keyword, "include")) {
            const raw_arg = std.mem.trim(u8, tokens.rest(), " \t\r\n");
            if (raw_arg.len < 2) return error.InvalidInclude;
            const quote = raw_arg[0];
            if ((quote != '"' and quote != '\'') or raw_arg[raw_arg.len - 1] != quote) {
                return error.InvalidInclude;
            }
            const template_name = raw_arg[1 .. raw_arg.len - 1];
            if (template_name.len == 0) return error.InvalidInclude;
            const included = self.templates.get(template_name) orelse return error.TemplateNotFound;
            const rendered = try self.renderStringDepth(included, ctx, include_depth + 1, block_depth, budget);
            return .{ .content = rendered, .end_pos = start };
        }

        return .{ .content = try self.allocator.dupe(u8, ""), .end_pos = start };
    }

    fn processIf(
        self: *Self,
        template: []const u8,
        start: usize,
        condition: []const u8,
        ctx: *const Context,
        include_depth: usize,
        block_depth: usize,
        budget: *RenderBudget,
    ) !BlockResult {
        var endif_start: usize = start;
        var end_pos: usize = start;
        var else_start: ?usize = null;
        var else_body_start: usize = start;
        var depth: usize = 1;
        var i: usize = start;

        while (i < template.len) {
            // Skip comment spans so block keywords inside comments are ignored
            if (self.startsWith(template, i, self.comment_start)) {
                if (self.findEnd(template, i + self.comment_start.len, self.comment_end)) |cend| {
                    i = cend + self.comment_end.len;
                    continue;
                }
            }
            if (self.startsWith(template, i, self.block_start)) {
                if (self.findEnd(template, i + self.block_start.len, self.block_end)) |tag_end| {
                    const inner = std.mem.trim(u8, template[i + self.block_start.len .. tag_end], " \t\n\r");
                    var tok = std.mem.tokenizeAny(u8, inner, " \t\n\r");
                    const kw = tok.next() orelse "";
                    if (std.mem.eql(u8, kw, "if")) {
                        depth += 1;
                    } else if (std.mem.eql(u8, kw, "endif")) {
                        depth -= 1;
                        if (depth == 0) {
                            endif_start = i;
                            end_pos = tag_end + self.block_end.len;
                            break;
                        }
                    } else if (depth == 1 and else_start == null and std.mem.eql(u8, kw, "else")) {
                        else_start = i;
                        else_body_start = tag_end + self.block_end.len;
                    }
                    i = tag_end + self.block_end.len;
                    continue;
                }
            }
            i += 1;
        }

        if (depth != 0) return error.UnclosedBlock;

        // Evaluate condition
        const is_true = self.evaluateCondition(condition, ctx);

        const true_end = else_start orelse endif_start;
        const true_block = template[start..true_end];

        if (is_true) {
            const rendered = try self.renderStringDepth(true_block, ctx, include_depth, block_depth + 1, budget);
            return .{ .content = rendered, .end_pos = end_pos };
        } else if (else_start != null) {
            const false_block = template[else_body_start..endif_start];
            const rendered = try self.renderStringDepth(false_block, ctx, include_depth, block_depth + 1, budget);
            return .{ .content = rendered, .end_pos = end_pos };
        }

        return .{ .content = try self.allocator.dupe(u8, ""), .end_pos = end_pos };
    }

    fn evaluateCondition(self: *Self, condition: []const u8, ctx: *const Context) bool {
        _ = self;
        var rest = std.mem.trim(u8, condition, " \t\r\n");
        var negated = false;

        // Loop over arbitrary whitespace-delimited chained `not` prefixes (`not\tx`, `not not x`)
        while (std.mem.startsWith(u8, rest, "not") and rest.len > 3 and
            (rest[3] == ' ' or rest[3] == '\t' or rest[3] == '\r' or rest[3] == '\n'))
        {
            negated = !negated;
            rest = std.mem.trim(u8, rest[3..], " \t\r\n");
        }

        const truthy = if (ctx.get(rest)) |value| value.isTruthy() else false;
        return if (negated) !truthy else truthy;
    }

    fn processFor(
        self: *Self,
        template: []const u8,
        start: usize,
        loop_expr: []const u8,
        ctx: *const Context,
        include_depth: usize,
        block_depth: usize,
        budget: *RenderBudget,
    ) !BlockResult {
        // Always find the matching endfor first (respecting custom delimiters & skipping comments)
        // so malformed loop headers still consume their block cleanly or report UnclosedBlock.
        var endfor_start: usize = start;
        var end_pos: usize = start;
        var depth: usize = 1;
        var i: usize = start;

        while (i < template.len) {
            if (self.startsWith(template, i, self.comment_start)) {
                if (self.findEnd(template, i + self.comment_start.len, self.comment_end)) |cend| {
                    i = cend + self.comment_end.len;
                    continue;
                }
            }
            if (self.startsWith(template, i, self.block_start)) {
                if (self.findEnd(template, i + self.block_start.len, self.block_end)) |tag_end| {
                    const inner = std.mem.trim(u8, template[i + self.block_start.len .. tag_end], " \t\n\r");
                    var tok = std.mem.tokenizeAny(u8, inner, " \t\n\r");
                    const kw = tok.next() orelse "";
                    if (std.mem.eql(u8, kw, "for")) {
                        depth += 1;
                    } else if (std.mem.eql(u8, kw, "endfor")) {
                        depth -= 1;
                        if (depth == 0) {
                            endfor_start = i;
                            end_pos = tag_end + self.block_end.len;
                            break;
                        }
                    }
                    i = tag_end + self.block_end.len;
                    continue;
                }
            }
            i += 1;
        }

        if (depth != 0) return error.UnclosedBlock;

        // Parse "item in items"
        var parts = std.mem.tokenizeAny(u8, loop_expr, " \t\n\r");
        const item_name = parts.next() orelse return .{ .content = try self.allocator.dupe(u8, ""), .end_pos = end_pos };
        const in_keyword = parts.next() orelse return .{ .content = try self.allocator.dupe(u8, ""), .end_pos = end_pos };
        if (!std.mem.eql(u8, in_keyword, "in")) {
            return .{ .content = try self.allocator.dupe(u8, ""), .end_pos = end_pos };
        }
        const array_name = parts.next() orelse return .{ .content = try self.allocator.dupe(u8, ""), .end_pos = end_pos };

        const loop_body = template[start..endfor_start];

        // Get array
        const array_value = ctx.get(array_name) orelse return .{ .content = try self.allocator.dupe(u8, ""), .end_pos = end_pos };
        if (array_value != .array) {
            return .{ .content = try self.allocator.dupe(u8, ""), .end_pos = end_pos };
        }

        var result: std.ArrayListUnmanaged(u8) = .empty;
        errdefer result.deinit(self.allocator);

        for (array_value.array, 0..) |item, idx| {
            var loop_ctx = ctx.child(self.allocator);
            defer loop_ctx.deinit();

            try loop_ctx.set(item_name, item);
            try loop_ctx.setInt("loop.index", @intCast(idx));
            try loop_ctx.setInt("loop.index1", @intCast(idx + 1));
            try loop_ctx.setBool("loop.first", idx == 0);
            try loop_ctx.setBool("loop.last", idx == array_value.array.len - 1);

            const rendered = try self.renderStringDepth(loop_body, &loop_ctx, include_depth, block_depth + 1, budget);
            defer self.allocator.free(rendered);
            try result.appendSlice(self.allocator, rendered);
        }

        return .{ .content = try result.toOwnedSlice(self.allocator), .end_pos = end_pos };
    }
};

/// Quick render helper
pub fn render(allocator: std.mem.Allocator, template: []const u8, ctx: *const Context) ![]const u8 {
    var engine = Engine.init(allocator);
    defer engine.deinit();
    return engine.renderString(template, ctx);
}

// Tests
test "simple variable substitution" {
    const allocator = std.testing.allocator;

    var ctx = Context.init(allocator);
    defer ctx.deinit();

    try ctx.setString("name", "World");

    var engine = Engine.init(allocator);
    defer engine.deinit();

    const result = try engine.renderString("Hello, {{ name }}!", &ctx);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("Hello, World!", result);
}

test "multiple variables" {
    const allocator = std.testing.allocator;

    var ctx = Context.init(allocator);
    defer ctx.deinit();

    try ctx.setString("first", "John");
    try ctx.setString("last", "Doe");
    try ctx.setInt("age", 30);

    var engine = Engine.init(allocator);
    defer engine.deinit();

    const result = try engine.renderString("{{ first }} {{ last }}, age {{ age }}", &ctx);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("John Doe, age 30", result);
}

test "filter upper" {
    const allocator = std.testing.allocator;

    var ctx = Context.init(allocator);
    defer ctx.deinit();

    try ctx.setString("name", "hello");

    var engine = Engine.init(allocator);
    defer engine.deinit();

    const result = try engine.renderString("{{ name | upper }}", &ctx);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("HELLO", result);
}

test "filter escape" {
    const allocator = std.testing.allocator;

    var ctx = Context.init(allocator);
    defer ctx.deinit();

    try ctx.setString("html", "<script>alert('xss')</script>");

    var engine = Engine.init(allocator);
    defer engine.deinit();

    const result = try engine.renderString("{{ html | escape }}", &ctx);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("&lt;script&gt;alert(&#39;xss&#39;)&lt;/script&gt;", result);
}

test "if block true" {
    const allocator = std.testing.allocator;

    var ctx = Context.init(allocator);
    defer ctx.deinit();

    try ctx.setBool("show", true);

    var engine = Engine.init(allocator);
    defer engine.deinit();

    const result = try engine.renderString("{% if show %}visible{% endif %}", &ctx);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("visible", result);
}

test "if block false" {
    const allocator = std.testing.allocator;

    var ctx = Context.init(allocator);
    defer ctx.deinit();

    try ctx.setBool("show", false);

    var engine = Engine.init(allocator);
    defer engine.deinit();

    const result = try engine.renderString("{% if show %}visible{% endif %}", &ctx);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("", result);
}

test "if else block" {
    const allocator = std.testing.allocator;

    var ctx = Context.init(allocator);
    defer ctx.deinit();

    try ctx.setBool("logged_in", false);

    var engine = Engine.init(allocator);
    defer engine.deinit();

    const result = try engine.renderString("{% if logged_in %}Welcome{% else %}Please login{% endif %}", &ctx);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("Please login", result);
}

test "for loop" {
    const allocator = std.testing.allocator;

    var ctx = Context.init(allocator);
    defer ctx.deinit();

    const items = [_]Value{
        .{ .string = "apple" },
        .{ .string = "banana" },
        .{ .string = "cherry" },
    };
    try ctx.setArray("fruits", &items);

    var engine = Engine.init(allocator);
    defer engine.deinit();

    const result = try engine.renderString("{% for fruit in fruits %}{{ fruit }} {% endfor %}", &ctx);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("apple banana cherry ", result);
}

test "comment ignored" {
    const allocator = std.testing.allocator;

    var ctx = Context.init(allocator);
    defer ctx.deinit();

    var engine = Engine.init(allocator);
    defer engine.deinit();

    const result = try engine.renderString("Hello{# this is a comment #} World", &ctx);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("Hello World", result);
}

test "value truthiness" {
    const true_bool = Value{ .boolean = true };
    try std.testing.expect(true_bool.isTruthy());

    const false_bool = Value{ .boolean = false };
    try std.testing.expect(!false_bool.isTruthy());

    const hello_str = Value{ .string = "hello" };
    try std.testing.expect(hello_str.isTruthy());

    const empty_str = Value{ .string = "" };
    try std.testing.expect(!empty_str.isTruthy());

    const one_int = Value{ .int = 1 };
    try std.testing.expect(one_int.isTruthy());

    const zero_int = Value{ .int = 0 };
    try std.testing.expect(!zero_int.isTruthy());

    const null_val = Value{ .null_val = {} };
    try std.testing.expect(!null_val.isTruthy());
}

test "auto-escape, raw filter, chained filters, unclosed block, and recursive include guard" {
    const allocator = std.testing.allocator;

    var ctx = Context.init(allocator);
    defer ctx.deinit();
    try ctx.setString("xss", "<b>hi</b>");
    try ctx.setString("padded", "  hello  ");
    try ctx.setBool("show", true);

    var engine = Engine.init(allocator);
    defer engine.deinit();

    // Auto-escape by default
    const escaped = try engine.renderString("{{ xss }}", &ctx);
    defer allocator.free(escaped);
    try std.testing.expectEqualStrings("&lt;b&gt;hi&lt;/b&gt;", escaped);

    // Explicit raw opt-out
    const raw = try engine.renderString("{{ xss | raw }}", &ctx);
    defer allocator.free(raw);
    try std.testing.expectEqualStrings("<b>hi</b>", raw);

    // Chained filters
    const chained = try engine.renderString("{{ padded | trim | upper }}", &ctx);
    defer allocator.free(chained);
    try std.testing.expectEqualStrings("HELLO", chained);

    // Unclosed if/for blocks return error.UnclosedBlock instead of underflowing
    try std.testing.expectError(error.UnclosedBlock, engine.renderString("{% if show %}oops", &ctx));
    try std.testing.expectError(error.UnclosedBlock, engine.renderString("{% for x in xs %}oops", &ctx));

    // Self-recursive include hits max_include_depth cleanly
    try engine.register("loop", "{% include 'loop' %}");
    try std.testing.expectError(error.MaxIncludeDepthExceeded, engine.render("loop", &ctx));
}
