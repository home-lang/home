//! Native ASI-safe JavaScript minifier for `Bun.build({ minify })`.
//!
//! Supports independent toggling of:
//! - `whitespace`: comment stripping, ASI-safe whitespace and newline removal,
//!   and redundant semicolon elision before `}`.
//! - `syntax`: safe literal shortening (`true` -> `!0`, `false` -> `!1`,
//!   unshadowed `undefined` -> `void 0`).
//! - `identifiers`: sound, scope-aware local identifier mangling inside function
//!   and block scopes, with full shorthand property/destructuring preservation,
//!   collision avoidance against free/global/outer references, and automatic
//!   bailout on direct `eval` / `with`.

const std = @import("std");

pub const Options = struct {
    whitespace: bool = true,
    syntax: bool = true,
    identifiers: bool = true,
};

const TokKind = enum(u8) {
    ident,
    private_ident,
    number,
    string,
    regex,
    tpl_no_sub,
    tpl_head, // `...${
    tpl_middle, // }...${
    tpl_tail, // }...`
    punct,
};

const IdentRole = enum(u8) {
    non_var,
    decl,
    decl_shorthand, // `{ foo }` in destructuring -> `{foo:m}`
    ref,
    ref_shorthand, // `{ foo }` in object literal -> `{foo:m}`
};

const Token = struct {
    kind: TokKind,
    start: u32,
    end: u32,
    newline_before: bool,
    role: IdentRole = .non_var,
    scope_id: u32 = 0,
    binding_id: u32 = NO_BINDING,

    fn slice(self: Token, src: []const u8) []const u8 {
        return src[self.start..self.end];
    }
};

const NO_BINDING: u32 = std.math.maxInt(u32);
const NO_MATCH: u32 = std.math.maxInt(u32);

fn isAsciiIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '$' or c >= 0x80;
}

fn isAsciiIdentPart(c: u8) bool {
    return isAsciiIdentStart(c) or (c >= '0' and c <= '9');
}

fn isRegexPrecedingKeyword(w: []const u8) bool {
    const kws = [_][]const u8{
        "return", "case",       "throw", "typeof", "void",
        "delete", "in",         "of",    "new",    "instanceof",
        "await",  "yield",      "else",  "do",
    };
    for (kws) |kw| {
        if (std.mem.eql(u8, w, kw)) return true;
    }
    return false;
}

fn isReservedWord(w: []const u8) bool {
    const kws = [_][]const u8{
        "await",      "break",    "case",       "catch",     "class",
        "const",      "continue", "debugger",   "default",   "delete",
        "do",         "else",     "enum",       "export",    "extends",
        "false",      "finally",  "for",        "function",  "if",
        "import",     "in",       "instanceof", "let",       "new",
        "null",       "package",  "private",    "protected", "public",
        "return",     "static",   "super",      "switch",    "this",
        "throw",      "true",     "try",        "typeof",    "var",
        "void",       "while",    "with",       "yield",     "implements",
        "interface",  "arguments", "eval",      "async",     "of",
        "as",         "from",     "get",        "set",       "target",
        "meta",       "undefined", "NaN",       "Infinity",
    };
    for (kws) |kw| {
        if (std.mem.eql(u8, w, kw)) return true;
    }
    return false;
}

fn isControlParenKeyword(w: []const u8) bool {
    return std.mem.eql(u8, w, "if") or
        std.mem.eql(u8, w, "while") or
        std.mem.eql(u8, w, "for") or
        std.mem.eql(u8, w, "with") or
        std.mem.eql(u8, w, "switch");
}

fn isWordLikeToken(kind: TokKind) bool {
    return kind == .ident or kind == .number or kind == .private_ident;
}

fn isBinaryOrAssignOp(p: []const u8) bool {
    const ops = [_][]const u8{
        "=",    "==",   "===",  "!=",   "!==",  "<",    "<=",   ">",
        ">=",   "+",    "-",    "*",    "/",    "%",    "**",   "&",
        "|",    "^",    "&&",   "||",   "??",   "<<",   ">>",   ">>>",
        "+=",   "-=",   "*=",   "/=",   "%=",   "**=",  "&=",   "|=",
        "^=",   "<<=",  ">>=",  ">>>=", "&&=",  "||=",  "??=",
    };
    for (ops) |op| {
        if (std.mem.eql(u8, p, op)) return true;
    }
    return false;
}

fn isExprExpectingToken(tok: Token, src: []const u8) bool {
    const s = tok.slice(src);
    switch (tok.kind) {
        .punct => {
            if (std.mem.eql(u8, s, "(") or
                std.mem.eql(u8, s, "[") or
                std.mem.eql(u8, s, ",") or
                std.mem.eql(u8, s, ":") or
                std.mem.eql(u8, s, "?") or
                std.mem.eql(u8, s, "=>") or
                std.mem.eql(u8, s, "...") or
                std.mem.eql(u8, s, "!") or
                std.mem.eql(u8, s, "~"))
            {
                return true;
            }
            return isBinaryOrAssignOp(s);
        },
        .ident => return isRegexPrecedingKeyword(s) and !std.mem.eql(u8, s, "else") and !std.mem.eql(u8, s, "do"),
        else => return false,
    }
}

fn tokenize(allocator: std.mem.Allocator, src: []const u8) ![]Token {
    var tokens = std.ArrayList(Token).empty;
    errdefer tokens.deinit(allocator);
    try tokens.ensureTotalCapacity(allocator, src.len / 4 + 16);

    const BraceKind = enum(u8) { block, object, tpl_expr };
    var brace_stack = std.ArrayList(BraceKind).empty;
    defer brace_stack.deinit(allocator);

    const ParenKind = enum(u8) { expr, control };
    var paren_stack = std.ArrayList(ParenKind).empty;
    defer paren_stack.deinit(allocator);

    var i: usize = 0;
    var saw_newline = false;
    var can_allow_regex = true;
    var prev_was_dot = false;
    var last_word_start: usize = 0;
    var last_word_end: usize = 0;
    var last_was_ident = false;

    while (i < src.len) {
        const c = src[i];

        // Whitespace
        if (c == ' ' or c == '\t' or c == '\x0b' or c == '\x0c' or c == '\r') {
            i += 1;
            continue;
        }
        if (c == '\n') {
            saw_newline = true;
            i += 1;
            continue;
        }
        // Unicode line separators U+2028 / U+2029
        if (c == 0xE2 and i + 2 < src.len and src[i + 1] == 0x80 and (src[i + 2] == 0xA8 or src[i + 2] == 0xA9)) {
            saw_newline = true;
            i += 3;
            continue;
        }

        // Line comment
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n' and src[i] != '\r') : (i += 1) {}
            continue;
        }

        // Block comment
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {
                if (src[i] == '\n' or src[i] == '\r') saw_newline = true;
            }
            if (i + 1 < src.len) i += 2 else i = src.len;
            continue;
        }

        const start = i;

        // String literal
        if (c == '\'' or c == '"') {
            const q = c;
            i += 1;
            while (i < src.len) {
                const sc = src[i];
                i += 1;
                if (sc == '\\' and i < src.len) {
                    if (src[i] == '\r' and i + 1 < src.len and src[i + 1] == '\n') i += 2 else i += 1;
                } else if (sc == q) {
                    break;
                }
            }
            try tokens.append(allocator, .{ .kind = .string, .start = @intCast(start), .end = @intCast(i), .newline_before = saw_newline });
            saw_newline = false;
            can_allow_regex = false;
            prev_was_dot = false;
            last_was_ident = false;
            continue;
        }

        // Template literal start: `...` or `...${
        if (c == '`') {
            i += 1;
            var hit_interp = false;
            while (i < src.len) {
                const tc = src[i];
                if (tc == '\\' and i + 1 < src.len) {
                    i += 2;
                    continue;
                }
                if (tc == '`') {
                    i += 1;
                    break;
                }
                if (tc == '$' and i + 1 < src.len and src[i + 1] == '{') {
                    i += 2;
                    hit_interp = true;
                    break;
                }
                i += 1;
            }
            if (hit_interp) {
                try brace_stack.append(allocator, .tpl_expr);
                try tokens.append(allocator, .{ .kind = .tpl_head, .start = @intCast(start), .end = @intCast(i), .newline_before = saw_newline });
                can_allow_regex = true;
            } else {
                try tokens.append(allocator, .{ .kind = .tpl_no_sub, .start = @intCast(start), .end = @intCast(i), .newline_before = saw_newline });
                can_allow_regex = false;
            }
            saw_newline = false;
            prev_was_dot = false;
            last_was_ident = false;
            continue;
        }

        // Template continuation after closing `}` of `${...}`
        if (c == '}' and brace_stack.items.len > 0 and brace_stack.items[brace_stack.items.len - 1] == .tpl_expr) {
            _ = brace_stack.pop();
            i += 1;
            var hit_interp = false;
            while (i < src.len) {
                const tc = src[i];
                if (tc == '\\' and i + 1 < src.len) {
                    i += 2;
                    continue;
                }
                if (tc == '`') {
                    i += 1;
                    break;
                }
                if (tc == '$' and i + 1 < src.len and src[i + 1] == '{') {
                    i += 2;
                    hit_interp = true;
                    break;
                }
                i += 1;
            }
            if (hit_interp) {
                try brace_stack.append(allocator, .tpl_expr);
                try tokens.append(allocator, .{ .kind = .tpl_middle, .start = @intCast(start), .end = @intCast(i), .newline_before = saw_newline });
                can_allow_regex = true;
            } else {
                try tokens.append(allocator, .{ .kind = .tpl_tail, .start = @intCast(start), .end = @intCast(i), .newline_before = saw_newline });
                can_allow_regex = false;
            }
            saw_newline = false;
            prev_was_dot = false;
            last_was_ident = false;
            continue;
        }

        // Regex literal
        if (c == '/' and can_allow_regex) {
            i += 1;
            var in_class = false;
            var closed = false;
            while (i < src.len) {
                const rc = src[i];
                if (rc == '\n' or rc == '\r') break;
                if (rc == '\\' and i + 1 < src.len) {
                    i += 2;
                    continue;
                }
                if (rc == '[') {
                    in_class = true;
                } else if (rc == ']') {
                    in_class = false;
                } else if (rc == '/' and !in_class) {
                    i += 1;
                    closed = true;
                    break;
                }
                i += 1;
            }
            if (closed) {
                while (i < src.len and ((src[i] >= 'a' and src[i] <= 'z') or (src[i] >= 'A' and src[i] <= 'Z'))) : (i += 1) {}
                try tokens.append(allocator, .{ .kind = .regex, .start = @intCast(start), .end = @intCast(i), .newline_before = saw_newline });
                saw_newline = false;
                can_allow_regex = false;
                prev_was_dot = false;
                last_was_ident = false;
                continue;
            }
            // Fallback to division operator if not a valid regex
            i = start;
        }

        // Private identifier: #foo
        if (c == '#' and i + 1 < src.len and isAsciiIdentStart(src[i + 1])) {
            i += 2;
            while (i < src.len and isAsciiIdentPart(src[i])) : (i += 1) {}
            try tokens.append(allocator, .{ .kind = .private_ident, .start = @intCast(start), .end = @intCast(i), .newline_before = saw_newline });
            saw_newline = false;
            can_allow_regex = false;
            prev_was_dot = false;
            last_was_ident = false;
            continue;
        }

        // Number literal (including .5, 0x..., 1e-5, 1_000n)
        if ((c >= '0' and c <= '9') or (c == '.' and i + 1 < src.len and src[i + 1] >= '0' and src[i + 1] <= '9')) {
            if (c == '0' and i + 1 < src.len and (src[i + 1] == 'x' or src[i + 1] == 'X' or src[i + 1] == 'b' or src[i + 1] == 'B' or src[i + 1] == 'o' or src[i + 1] == 'O')) {
                i += 2;
                while (i < src.len and (isAsciiIdentPart(src[i]) or src[i] == '_')) : (i += 1) {}
            } else {
                while (i < src.len and ((src[i] >= '0' and src[i] <= '9') or src[i] == '_')) : (i += 1) {}
                if (i < src.len and src[i] == '.') {
                    i += 1;
                    while (i < src.len and ((src[i] >= '0' and src[i] <= '9') or src[i] == '_')) : (i += 1) {}
                }
                if (i < src.len and (src[i] == 'e' or src[i] == 'E')) {
                    i += 1;
                    if (i < src.len and (src[i] == '+' or src[i] == '-')) i += 1;
                    while (i < src.len and ((src[i] >= '0' and src[i] <= '9') or src[i] == '_')) : (i += 1) {}
                }
                if (i < src.len and src[i] == 'n') i += 1;
            }
            try tokens.append(allocator, .{ .kind = .number, .start = @intCast(start), .end = @intCast(i), .newline_before = saw_newline });
            saw_newline = false;
            can_allow_regex = false;
            prev_was_dot = false;
            last_was_ident = false;
            continue;
        }

        // Identifier or keyword (also handles \uXXXX escape starts)
        if (isAsciiIdentStart(c) or (c == '\\' and i + 1 < src.len and src[i + 1] == 'u')) {
            while (i < src.len) {
                if (isAsciiIdentPart(src[i])) {
                    i += 1;
                } else if (src[i] == '\\' and i + 1 < src.len and src[i + 1] == 'u') {
                    i += 2;
                    if (i < src.len and src[i] == '{') {
                        while (i < src.len and src[i] != '}') : (i += 1) {}
                        if (i < src.len) i += 1;
                    } else {
                        var k: usize = 0;
                        while (k < 4 and i < src.len) : (k += 1) i += 1;
                    }
                } else break;
            }
            const w = src[start..i];
            try tokens.append(allocator, .{ .kind = .ident, .start = @intCast(start), .end = @intCast(i), .newline_before = saw_newline });
            saw_newline = false;
            can_allow_regex = !prev_was_dot and isRegexPrecedingKeyword(w);
            prev_was_dot = false;
            last_word_start = start;
            last_word_end = i;
            last_was_ident = true;
            continue;
        }

        // Punctuators (longest match first)
        var plen: usize = 1;
        if (i + 3 < src.len and std.mem.eql(u8, src[i .. i + 4], ">>>=")) {
            plen = 4;
        } else if (i + 2 < src.len) {
            const t3 = src[i .. i + 3];
            if (std.mem.eql(u8, t3, "===") or std.mem.eql(u8, t3, "!==") or
                std.mem.eql(u8, t3, ">>>") or std.mem.eql(u8, t3, "...") or
                std.mem.eql(u8, t3, "&&=") or std.mem.eql(u8, t3, "||=") or
                std.mem.eql(u8, t3, "??=") or std.mem.eql(u8, t3, "**=") or
                std.mem.eql(u8, t3, "<<=") or std.mem.eql(u8, t3, ">>="))
            {
                plen = 3;
            }
        }
        if (plen == 1 and i + 1 < src.len) {
            const t2 = src[i .. i + 2];
            if (std.mem.eql(u8, t2, "=>") or std.mem.eql(u8, t2, "++") or
                std.mem.eql(u8, t2, "--") or std.mem.eql(u8, t2, "==") or
                std.mem.eql(u8, t2, "!=") or std.mem.eql(u8, t2, "<=") or
                std.mem.eql(u8, t2, ">=") or std.mem.eql(u8, t2, "&&") or
                std.mem.eql(u8, t2, "||") or std.mem.eql(u8, t2, "??") or
                std.mem.eql(u8, t2, "**") or std.mem.eql(u8, t2, "<<") or
                std.mem.eql(u8, t2, ">>") or std.mem.eql(u8, t2, "+=") or
                std.mem.eql(u8, t2, "-=") or std.mem.eql(u8, t2, "*=") or
                std.mem.eql(u8, t2, "/=") or std.mem.eql(u8, t2, "%=") or
                std.mem.eql(u8, t2, "&=") or std.mem.eql(u8, t2, "|=") or
                std.mem.eql(u8, t2, "^="))
            {
                plen = 2;
            } else if (std.mem.eql(u8, t2, "?.")) {
                // `?.` followed by a digit is ternary `?` followed by `.5`
                if (!(i + 2 < src.len and src[i + 2] >= '0' and src[i + 2] <= '9')) {
                    plen = 2;
                }
            }
        }

        const p = src[i .. i + plen];
        i += plen;

        if (std.mem.eql(u8, p, "(")) {
            const pk: ParenKind = if (last_was_ident and !prev_was_dot and isControlParenKeyword(src[last_word_start..last_word_end])) .control else .expr;
            try paren_stack.append(allocator, pk);
            can_allow_regex = true;
        } else if (std.mem.eql(u8, p, ")")) {
            const pk: ParenKind = if (paren_stack.items.len > 0) paren_stack.pop().? else .expr;
            can_allow_regex = (pk == .control);
        } else if (std.mem.eql(u8, p, "{")) {
            const is_obj = tokens.items.len > 0 and isExprExpectingToken(tokens.items[tokens.items.len - 1], src);
            try brace_stack.append(allocator, if (is_obj) .object else .block);
            can_allow_regex = true;
        } else if (std.mem.eql(u8, p, "}")) {
            const bk: BraceKind = if (brace_stack.items.len > 0) brace_stack.pop().? else .block;
            can_allow_regex = (bk == .block);
        } else if (std.mem.eql(u8, p, "]") or std.mem.eql(u8, p, "++") or std.mem.eql(u8, p, "--")) {
            can_allow_regex = false;
        } else {
            can_allow_regex = true;
        }

        try tokens.append(allocator, .{ .kind = .punct, .start = @intCast(start), .end = @intCast(i), .newline_before = saw_newline });
        saw_newline = false;
        prev_was_dot = std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "?.");
        last_was_ident = false;
    }

    return tokens.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Scope-aware local identifier analyzer
// ---------------------------------------------------------------------------

const Scope = struct {
    parent: ?u32,
    is_function: bool,
    tainted: bool = false,
    decls: std.StringHashMapUnmanaged(u32) = .empty,
    blocked: std.StringHashMapUnmanaged(void) = .empty,

    fn deinit(self: *Scope, allocator: std.mem.Allocator) void {
        self.decls.deinit(allocator);
        self.blocked.deinit(allocator);
    }
};

const Binding = struct {
    name: []const u8,
    scope_id: u32,
    occurrences: u32 = 0,
    shorthand_count: u32 = 0,
    mangled: ?[]const u8 = null,
    // Highest-depth scopes that reference this binding (used to block mangled name along path)
    ref_scopes: std.ArrayListUnmanaged(u32) = .empty,

    fn deinit(self: *Binding, allocator: std.mem.Allocator) void {
        self.ref_scopes.deinit(allocator);
    }
};

const Analyzer = struct {
    allocator: std.mem.Allocator,
    src: []const u8,
    tokens: []Token,
    matching: []u32,
    scopes: std.ArrayListUnmanaged(Scope) = .empty,
    bindings: std.ArrayListUnmanaged(Binding) = .empty,
    failed: bool = false,

    fn deinit(self: *Analyzer) void {
        for (self.scopes.items) |*s| s.deinit(self.allocator);
        self.scopes.deinit(self.allocator);
        for (self.bindings.items) |*b| b.deinit(self.allocator);
        self.bindings.deinit(self.allocator);
        self.allocator.free(self.matching);
    }

    fn tokSlice(self: *const Analyzer, idx: usize) []const u8 {
        return self.tokens[idx].slice(self.src);
    }

    fn isPunct(self: *const Analyzer, idx: usize, text: []const u8) bool {
        return idx < self.tokens.len and self.tokens[idx].kind == .punct and std.mem.eql(u8, self.tokSlice(idx), text);
    }

    fn isIdentEq(self: *const Analyzer, idx: usize, text: []const u8) bool {
        return idx < self.tokens.len and self.tokens[idx].kind == .ident and std.mem.eql(u8, self.tokSlice(idx), text);
    }

    fn pushScope(self: *Analyzer, parent: ?u32, is_function: bool) !u32 {
        const id: u32 = @intCast(self.scopes.items.len);
        try self.scopes.append(self.allocator, .{ .parent = parent, .is_function = is_function });
        return id;
    }

    fn nearestFuncScope(self: *const Analyzer, scope_id: u32) u32 {
        var cur = scope_id;
        while (true) {
            if (self.scopes.items[cur].is_function) return cur;
            cur = self.scopes.items[cur].parent orelse return 0;
        }
    }

    fn taintScopeChain(self: *Analyzer, scope_id: u32) void {
        var cur: ?u32 = scope_id;
        while (cur) |sid| {
            self.scopes.items[sid].tainted = true;
            cur = self.scopes.items[sid].parent;
        }
    }

    fn declareBinding(self: *Analyzer, scope_id: u32, tok_idx: usize, is_shorthand: bool) !void {
        const name = self.tokSlice(tok_idx);
        if (isReservedWord(name)) return;
        const scope = &self.scopes.items[scope_id];
        const bid = if (scope.decls.get(name)) |existing| existing else blk: {
            const id: u32 = @intCast(self.bindings.items.len);
            try self.bindings.append(self.allocator, .{ .name = name, .scope_id = scope_id });
            try scope.decls.put(self.allocator, name, id);
            break :blk id;
        };
        self.tokens[tok_idx].role = if (is_shorthand) .decl_shorthand else .decl;
        self.tokens[tok_idx].scope_id = scope_id;
        self.tokens[tok_idx].binding_id = bid;
        self.bindings.items[bid].occurrences += 1;
        if (is_shorthand) self.bindings.items[bid].shorthand_count += 1;
    }

    fn markRef(self: *Analyzer, scope_id: u32, tok_idx: usize, is_shorthand: bool) void {
        const name = self.tokSlice(tok_idx);
        if (std.mem.eql(u8, name, "eval")) {
            if (tok_idx + 1 < self.tokens.len and self.isPunct(tok_idx + 1, "(")) {
                self.taintScopeChain(scope_id);
            }
        }
        if (isReservedWord(name)) return;
        self.tokens[tok_idx].role = if (is_shorthand) .ref_shorthand else .ref;
        self.tokens[tok_idx].scope_id = scope_id;
    }

    fn computeMatching(allocator: std.mem.Allocator, src: []const u8, tokens: []const Token) ![]u32 {
        const matching = try allocator.alloc(u32, tokens.len);
        @memset(matching, NO_MATCH);
        var stack = std.ArrayList(u32).empty;
        defer stack.deinit(allocator);
        for (tokens, 0..) |t, idx| {
            if (t.kind == .tpl_head) {
                try stack.append(allocator, @intCast(idx));
                continue;
            }
            if (t.kind == .tpl_middle) {
                if (stack.items.len > 0) {
                    const open = stack.pop().?;
                    matching[open] = @intCast(idx);
                }
                try stack.append(allocator, @intCast(idx));
                continue;
            }
            if (t.kind == .tpl_tail) {
                if (stack.items.len > 0) {
                    const open = stack.pop().?;
                    matching[open] = @intCast(idx);
                }
                continue;
            }
            if (t.kind != .punct) continue;
            const s = t.slice(src);
            if (std.mem.eql(u8, s, "(") or std.mem.eql(u8, s, "[") or std.mem.eql(u8, s, "{")) {
                try stack.append(allocator, @intCast(idx));
            } else if (std.mem.eql(u8, s, ")") or std.mem.eql(u8, s, "]") or std.mem.eql(u8, s, "}")) {
                if (stack.items.len > 0) {
                    const open = stack.pop().?;
                    matching[open] = @intCast(idx);
                }
            }
        }
        return matching;
    }

    /// Parse a binding pattern (identifier, array pattern, object pattern)
    /// starting at `pos`, declaring identifiers into `decl_scope` and scanning
    /// any default-value / computed-key expressions in `expr_scope`.
    fn parsePattern(self: *Analyzer, start_pos: usize, limit: usize, decl_scope: u32, expr_scope: u32) anyerror!usize {
        var i = start_pos;
        if (i >= limit) return i;
        if (self.isPunct(i, "...")) i += 1;
        if (i >= limit) return i;

        if (self.tokens[i].kind == .ident) {
            try self.declareBinding(decl_scope, i, false);
            return i + 1;
        }
        if (self.isPunct(i, "[")) {
            const close = self.matching[i];
            if (close == NO_MATCH or close >= limit) {
                self.failed = true;
                return limit;
            }
            var j = i + 1;
            while (j < close) {
                if (self.isPunct(j, ",")) {
                    j += 1;
                    continue;
                }
                j = try self.parsePattern(j, close, decl_scope, expr_scope);
                if (j < close and self.isPunct(j, "=")) {
                    j = try self.scanExpr(j + 1, close, expr_scope, true);
                }
                if (j < close and self.isPunct(j, ",")) j += 1 else break;
            }
            return close + 1;
        }
        if (self.isPunct(i, "{")) {
            const close = self.matching[i];
            if (close == NO_MATCH or close >= limit) {
                self.failed = true;
                return limit;
            }
            var j = i + 1;
            while (j < close) {
                if (self.isPunct(j, ",")) {
                    j += 1;
                    continue;
                }
                if (self.isPunct(j, "...")) {
                    j = try self.parsePattern(j + 1, close, decl_scope, expr_scope);
                    if (j < close and self.isPunct(j, ",")) j += 1;
                    continue;
                }
                if (self.isPunct(j, "[")) {
                    // Computed property key: `[expr]: pattern`
                    const key_close = self.matching[j];
                    if (key_close == NO_MATCH or key_close >= close) {
                        self.failed = true;
                        return limit;
                    }
                    _ = try self.scanExpr(j + 1, key_close, expr_scope, false);
                    j = key_close + 1;
                    if (j < close and self.isPunct(j, ":")) {
                        j = try self.parsePattern(j + 1, close, decl_scope, expr_scope);
                    }
                } else if (self.tokens[j].kind == .string or self.tokens[j].kind == .number) {
                    j += 1;
                    if (j < close and self.isPunct(j, ":")) {
                        j = try self.parsePattern(j + 1, close, decl_scope, expr_scope);
                    }
                } else if (self.tokens[j].kind == .ident) {
                    if (j + 1 < close and self.isPunct(j + 1, ":")) {
                        // `{ propName: localPattern }` -> propName is non_var
                        j = try self.parsePattern(j + 2, close, decl_scope, expr_scope);
                    } else {
                        // Shorthand destructuring `{ foo }` or `{ foo = def }`
                        try self.declareBinding(decl_scope, j, true);
                        j += 1;
                    }
                } else {
                    j += 1;
                }
                if (j < close and self.isPunct(j, "=")) {
                    j = try self.scanExpr(j + 1, close, expr_scope, true);
                }
                if (j < close and self.isPunct(j, ",")) j += 1 else break;
            }
            return close + 1;
        }
        return i;
    }

    /// Parse `(param1, param2 = expr, ...rest)` and declare bindings into `fn_scope`.
    fn parseParamList(self: *Analyzer, open_paren: usize, fn_scope: u32) anyerror!usize {
        const close = self.matching[open_paren];
        if (close == NO_MATCH) {
            self.failed = true;
            return self.tokens.len;
        }
        var j = open_paren + 1;
        while (j < close) {
            if (self.isPunct(j, ",")) {
                j += 1;
                continue;
            }
            j = try self.parsePattern(j, close, fn_scope, fn_scope);
            if (j < close and self.isPunct(j, "=")) {
                j = try self.scanExpr(j + 1, close, fn_scope, true);
            }
            if (j < close and self.isPunct(j, ",")) j += 1 else break;
        }
        return close + 1;
    }

    /// Parse `function [name](params) { body }` (starting at the `function` token).
    fn parseFunction(self: *Analyzer, fn_tok: usize, limit: usize, outer_scope: u32, is_stmt: bool) anyerror!usize {
        var i = fn_tok + 1;
        if (i < limit and self.isPunct(i, "*")) i += 1;
        var name_tok: ?usize = null;
        if (i < limit and self.tokens[i].kind == .ident) {
            name_tok = i;
            i += 1;
        }
        if (i >= limit or !self.isPunct(i, "(")) return i;
        if (is_stmt) {
            if (name_tok) |nt| {
                const target_scope = self.nearestFuncScope(outer_scope);
                try self.declareBinding(target_scope, nt, false);
            }
        }
        const fn_scope = try self.pushScope(outer_scope, true);
        if (!is_stmt) {
            if (name_tok) |nt| {
                try self.declareBinding(fn_scope, nt, false);
            }
        }
        i = try self.parseParamList(i, fn_scope);
        if (i < limit and self.isPunct(i, "{")) {
            const close = self.matching[i];
            if (close == NO_MATCH or close >= limit) {
                self.failed = true;
                return limit;
            }
            try self.scanBlockBody(i + 1, close, fn_scope);
            return close + 1;
        }
        return i;
    }

    /// Parse `class [Name] [extends Expr] { ... }` starting at `class`.
    fn parseClass(self: *Analyzer, cls_tok: usize, limit: usize, outer_scope: u32, is_stmt: bool) anyerror!usize {
        var i = cls_tok + 1;
        var name_tok: ?usize = null;
        if (i < limit and self.tokens[i].kind == .ident and !self.isIdentEq(i, "extends")) {
            name_tok = i;
            i += 1;
        }
        if (is_stmt) {
            if (name_tok) |nt| try self.declareBinding(outer_scope, nt, false);
        }
        const cls_scope = try self.pushScope(outer_scope, false);
        if (!is_stmt) {
            if (name_tok) |nt| try self.declareBinding(cls_scope, nt, false);
        }
        if (i < limit and self.isIdentEq(i, "extends")) {
            i += 1;
            while (i < limit and !self.isPunct(i, "{")) {
                i = try self.scanExprStep(i, limit, outer_scope);
            }
        }
        if (i >= limit or !self.isPunct(i, "{")) return i;
        const close = self.matching[i];
        if (close == NO_MATCH or close >= limit) {
            self.failed = true;
            return limit;
        }
        var j = i + 1;
        while (j < close) {
            if (self.isPunct(j, ";")) {
                j += 1;
                continue;
            }
            if (self.isIdentEq(j, "static") and j + 1 < close and self.isPunct(j + 1, "{")) {
                const sb_close = self.matching[j + 1];
                if (sb_close == NO_MATCH or sb_close >= close) {
                    self.failed = true;
                    return close + 1;
                }
                const sb_scope = try self.pushScope(cls_scope, true);
                try self.scanBlockBody(j + 2, sb_close, sb_scope);
                j = sb_close + 1;
                continue;
            }
            // Optional modifiers: static, async, get, set, *
            while (j < close) {
                if ((self.isIdentEq(j, "static") or self.isIdentEq(j, "async") or self.isIdentEq(j, "get") or self.isIdentEq(j, "set")) and
                    j + 1 < close and !self.isPunct(j + 1, "(") and !self.isPunct(j + 1, "=") and !self.isPunct(j + 1, ";"))
                {
                    j += 1;
                } else if (self.isPunct(j, "*")) {
                    j += 1;
                } else break;
            }
            if (j >= close) break;
            // Method/field name
            if (self.isPunct(j, "[")) {
                const kclose = self.matching[j];
                if (kclose == NO_MATCH or kclose >= close) {
                    self.failed = true;
                    return close + 1;
                }
                _ = try self.scanExpr(j + 1, kclose, cls_scope, false);
                j = kclose + 1;
            } else {
                // Member name (ident, private_ident, string, number) -> non_var
                j += 1;
            }
            if (j < close and self.isPunct(j, "(")) {
                const m_scope = try self.pushScope(cls_scope, true);
                j = try self.parseParamList(j, m_scope);
                if (j < close and self.isPunct(j, "{")) {
                    const m_close = self.matching[j];
                    if (m_close == NO_MATCH or m_close >= close) {
                        self.failed = true;
                        return close + 1;
                    }
                    try self.scanBlockBody(j + 1, m_close, m_scope);
                    j = m_close + 1;
                }
            } else if (j < close and self.isPunct(j, "=")) {
                j = try self.scanExpr(j + 1, close, cls_scope, false);
                if (j < close and self.isPunct(j, ";")) j += 1;
            } else if (j < close and self.isPunct(j, ";")) {
                j += 1;
            }
        }
        return close + 1;
    }

    /// Parse object literal `{ ... }` starting at `{`.
    fn parseObjectLiteral(self: *Analyzer, open_brace: usize, scope_id: u32) anyerror!usize {
        const close = self.matching[open_brace];
        if (close == NO_MATCH) {
            self.failed = true;
            return self.tokens.len;
        }
        var j = open_brace + 1;
        while (j < close) {
            if (self.isPunct(j, ",")) {
                j += 1;
                continue;
            }
            if (self.isPunct(j, "...")) {
                j = try self.scanExpr(j + 1, close, scope_id, true);
                if (j < close and self.isPunct(j, ",")) j += 1;
                continue;
            }
            // Optional method modifiers: async, get, set, *
            var had_modifier = false;
            while (j < close) {
                if ((self.isIdentEq(j, "async") or self.isIdentEq(j, "get") or self.isIdentEq(j, "set")) and
                    j + 1 < close and !self.isPunct(j + 1, ":") and !self.isPunct(j + 1, ",") and !self.isPunct(j + 1, "}") and !self.isPunct(j + 1, "("))
                {
                    had_modifier = true;
                    j += 1;
                } else if (self.isPunct(j, "*")) {
                    had_modifier = true;
                    j += 1;
                } else break;
            }
            if (j >= close) break;

            if (self.isPunct(j, "[")) {
                const kclose = self.matching[j];
                if (kclose == NO_MATCH or kclose >= close) {
                    self.failed = true;
                    return close + 1;
                }
                _ = try self.scanExpr(j + 1, kclose, scope_id, false);
                j = kclose + 1;
            } else if (self.tokens[j].kind == .ident) {
                if (!had_modifier and (j + 1 >= close or self.isPunct(j + 1, ",") or self.isPunct(j + 1, "="))) {
                    // Shorthand property `{ foo }` or `{ foo = def }`
                    self.markRef(scope_id, j, true);
                    j += 1;
                    if (j < close and self.isPunct(j, "=")) {
                        j = try self.scanExpr(j + 1, close, scope_id, true);
                    }
                    if (j < close and self.isPunct(j, ",")) j += 1;
                    continue;
                }
                // Property key or method name -> non_var
                j += 1;
            } else {
                // string or number key
                j += 1;
            }

            if (j < close and self.isPunct(j, ":")) {
                j = try self.scanExpr(j + 1, close, scope_id, true);
            } else if (j < close and self.isPunct(j, "(")) {
                const m_scope = try self.pushScope(scope_id, true);
                j = try self.parseParamList(j, m_scope);
                if (j < close and self.isPunct(j, "{")) {
                    const m_close = self.matching[j];
                    if (m_close == NO_MATCH or m_close >= close) {
                        self.failed = true;
                        return close + 1;
                    }
                    try self.scanBlockBody(j + 1, m_close, m_scope);
                    j = m_close + 1;
                }
            }
            if (j < close and self.isPunct(j, ",")) j += 1;
        }
        return close + 1;
    }

    fn parseVarDecl(self: *Analyzer, kw_tok: usize, limit: usize, scope_id: u32, in_for_head: bool) anyerror!usize {
        const is_var = self.isIdentEq(kw_tok, "var");
        const decl_scope = if (is_var) self.nearestFuncScope(scope_id) else scope_id;
        var i = kw_tok + 1;
        while (i < limit) {
            i = try self.parsePattern(i, limit, decl_scope, scope_id);
            if (i < limit and self.isPunct(i, "=")) {
                i = try self.scanExpr(i + 1, limit, scope_id, true);
            }
            if (i < limit and self.isPunct(i, ",")) {
                i += 1;
                continue;
            }
            if (in_for_head and (self.isIdentEq(i, "in") or self.isIdentEq(i, "of"))) {
                return i;
            }
            break;
        }
        if (!in_for_head and i < limit and self.isPunct(i, ";")) i += 1;
        return i;
    }

    /// Scan one expression unit starting at `pos`.
    fn scanExprStep(self: *Analyzer, pos: usize, limit: usize, scope_id: u32) anyerror!usize {
        const i = pos;
        if (i >= limit) return i;
        const tok = self.tokens[i];

        // `async` followed by arrow or function expression
        if (self.isIdentEq(i, "async") and i + 1 < limit and !self.tokens[i + 1].newline_before) {
            if (self.isIdentEq(i + 1, "function")) {
                return self.parseFunction(i + 1, limit, scope_id, false);
            }
            if (self.isPunct(i + 1, "(")) {
                const close = self.matching[i + 1];
                if (close != NO_MATCH and close + 1 < limit and self.isPunct(close + 1, "=>")) {
                    const arrow_scope = try self.pushScope(scope_id, true);
                    _ = try self.parseParamList(i + 1, arrow_scope);
                    return self.parseArrowBody(close + 2, limit, arrow_scope);
                }
            }
            if (self.tokens[i + 1].kind == .ident and i + 2 < limit and self.isPunct(i + 2, "=>")) {
                const arrow_scope = try self.pushScope(scope_id, true);
                try self.declareBinding(arrow_scope, i + 1, false);
                return self.parseArrowBody(i + 3, limit, arrow_scope);
            }
        }

        if (self.isIdentEq(i, "function")) {
            return self.parseFunction(i, limit, scope_id, false);
        }
        if (self.isIdentEq(i, "class")) {
            return self.parseClass(i, limit, scope_id, false);
        }

        // Single-param arrow: `x => ...`
        if (tok.kind == .ident and i + 1 < limit and self.isPunct(i + 1, "=>")) {
            const arrow_scope = try self.pushScope(scope_id, true);
            try self.declareBinding(arrow_scope, i, false);
            return self.parseArrowBody(i + 2, limit, arrow_scope);
        }

        // Parenthesized expression or multi-param arrow `(a, b) => ...`
        if (self.isPunct(i, "(")) {
            const close = self.matching[i];
            if (close == NO_MATCH or close >= limit) {
                self.failed = true;
                return limit;
            }
            if (close + 1 < limit and self.isPunct(close + 1, "=>")) {
                const arrow_scope = try self.pushScope(scope_id, true);
                _ = try self.parseParamList(i, arrow_scope);
                return self.parseArrowBody(close + 2, limit, arrow_scope);
            }
            _ = try self.scanExpr(i + 1, close, scope_id, false);
            return close + 1;
        }

        // Array literal `[...]`
        if (self.isPunct(i, "[")) {
            const close = self.matching[i];
            if (close == NO_MATCH or close >= limit) {
                self.failed = true;
                return limit;
            }
            _ = try self.scanExpr(i + 1, close, scope_id, false);
            return close + 1;
        }

        // Object literal `{...}`
        if (self.isPunct(i, "{")) {
            return self.parseObjectLiteral(i, scope_id);
        }

        // Template literal interpolation `${...}`
        if (tok.kind == .tpl_head or tok.kind == .tpl_middle) {
            const close = self.matching[i];
            if (close == NO_MATCH or close >= limit) {
                self.failed = true;
                return limit;
            }
            _ = try self.scanExpr(i + 1, close, scope_id, false);
            // If `close` is `tpl_middle`, continue scanning the next interpolation too.
            if (self.tokens[close].kind == .tpl_middle) {
                return self.scanExprStep(close, limit, scope_id);
            }
            return close + 1;
        }

        // Property access `.prop` / `?.prop` -> skip property identifier as non_var
        if (self.isPunct(i, ".") or self.isPunct(i, "?.")) {
            if (i + 1 < limit and (self.tokens[i + 1].kind == .ident or self.tokens[i + 1].kind == .private_ident)) {
                return i + 2;
            }
            return i + 1;
        }

        // Identifier reference
        if (tok.kind == .ident) {
            self.markRef(scope_id, i, false);
            return i + 1;
        }

        return i + 1;
    }

    fn parseArrowBody(self: *Analyzer, pos: usize, limit: usize, arrow_scope: u32) anyerror!usize {
        if (pos >= limit) return pos;
        if (self.isPunct(pos, "{")) {
            const close = self.matching[pos];
            if (close == NO_MATCH or close >= limit) {
                self.failed = true;
                return limit;
            }
            try self.scanBlockBody(pos + 1, close, arrow_scope);
            return close + 1;
        }
        return self.scanExpr(pos, limit, arrow_scope, true);
    }

    /// Scan an expression until `;`, `}` (or `,` when `stop_at_comma`), or ASI newline.
    fn scanExpr(self: *Analyzer, start_pos: usize, limit: usize, scope_id: u32, stop_at_comma: bool) anyerror!usize {
        var i = start_pos;
        var ternary_depth: usize = 0;
        while (i < limit) {
            if (self.isPunct(i, ";") or self.isPunct(i, "}") or self.isPunct(i, ")") or self.isPunct(i, "]")) {
                break;
            }
            if (stop_at_comma and self.isPunct(i, ",")) {
                break;
            }
            if (self.isPunct(i, "?")) {
                ternary_depth += 1;
                i += 1;
                continue;
            }
            if (self.isPunct(i, ":")) {
                if (ternary_depth > 0) {
                    ternary_depth -= 1;
                    i += 1;
                    continue;
                }
                break;
            }
            // Stop at ASI statement boundary when newline precedes a new statement keyword
            // and the previous token could legally terminate an expression.
            if (i > start_pos and self.tokens[i].newline_before and !isExprExpectingToken(self.tokens[i - 1], self.src) and
                !self.isPunct(i - 1, ".") and !self.isPunct(i - 1, "?."))
            {
                if (self.tokens[i].kind == .ident) {
                    const w = self.tokSlice(i);
                    if (std.mem.eql(u8, w, "var") or std.mem.eql(u8, w, "let") or std.mem.eql(u8, w, "const") or
                        std.mem.eql(u8, w, "return") or std.mem.eql(u8, w, "if") or std.mem.eql(u8, w, "for") or
                        std.mem.eql(u8, w, "while") or std.mem.eql(u8, w, "do") or std.mem.eql(u8, w, "switch") or
                        std.mem.eql(u8, w, "try") or std.mem.eql(u8, w, "throw") or std.mem.eql(u8, w, "break") or
                        std.mem.eql(u8, w, "continue") or std.mem.eql(u8, w, "function") or std.mem.eql(u8, w, "class") or
                        std.mem.eql(u8, w, "case") or std.mem.eql(u8, w, "default") or std.mem.eql(u8, w, "else"))
                    {
                        break;
                    }
                    // Also if previous token was ident/number/string/)/]/} and current is ident (not `in`/`of`/`instanceof`/`as`)
                    if (!std.mem.eql(u8, w, "in") and !std.mem.eql(u8, w, "of") and !std.mem.eql(u8, w, "instanceof")) {
                        break;
                    }
                }
            }
            const next = try self.scanExprStep(i, limit, scope_id);
            if (next <= i) i += 1 else i = next;
        }
        return i;
    }

    fn scanStatement(self: *Analyzer, start_pos: usize, limit: usize, scope_id: u32) anyerror!usize {
        var i = start_pos;
        if (i >= limit) return i;

        if (self.isPunct(i, ";")) return i + 1;

        // Block statement `{ ... }`
        if (self.isPunct(i, "{")) {
            const close = self.matching[i];
            if (close == NO_MATCH or close >= limit) {
                self.failed = true;
                return limit;
            }
            const block_scope = try self.pushScope(scope_id, false);
            try self.scanBlockBody(i + 1, close, block_scope);
            return close + 1;
        }

        // Labeled statement: `label: stmt`
        if (self.tokens[i].kind == .ident and i + 1 < limit and self.isPunct(i + 1, ":") and
            !self.isIdentEq(i, "default"))
        {
            return self.scanStatement(i + 2, limit, scope_id);
        }

        if (self.isIdentEq(i, "var") or self.isIdentEq(i, "const")) {
            return self.parseVarDecl(i, limit, scope_id, false);
        }
        if (self.isIdentEq(i, "let")) {
            // Distinguish `let x = 1` / `let {a} = x` / `let [a] = x` from identifier `let`
            if (i + 1 < limit and (self.tokens[i + 1].kind == .ident or self.isPunct(i + 1, "{") or self.isPunct(i + 1, "[")) and
                !self.tokens[i + 1].newline_before)
            {
                return self.parseVarDecl(i, limit, scope_id, false);
            }
        }

        if (self.isIdentEq(i, "async") and i + 1 < limit and self.isIdentEq(i + 1, "function") and !self.tokens[i + 1].newline_before) {
            return self.parseFunction(i + 1, limit, scope_id, true);
        }
        if (self.isIdentEq(i, "function")) {
            return self.parseFunction(i, limit, scope_id, true);
        }
        if (self.isIdentEq(i, "class")) {
            return self.parseClass(i, limit, scope_id, true);
        }

        if (self.isIdentEq(i, "with")) {
            self.taintScopeChain(scope_id);
            i += 1;
            if (i < limit and self.isPunct(i, "(")) {
                const close = self.matching[i];
                if (close != NO_MATCH and close < limit) {
                    _ = try self.scanExpr(i + 1, close, scope_id, false);
                    i = close + 1;
                }
            }
            return self.scanStatement(i, limit, scope_id);
        }

        if (self.isIdentEq(i, "if") or self.isIdentEq(i, "while")) {
            i += 1;
            if (i < limit and self.isPunct(i, "(")) {
                const close = self.matching[i];
                if (close == NO_MATCH or close >= limit) {
                    self.failed = true;
                    return limit;
                }
                _ = try self.scanExpr(i + 1, close, scope_id, false);
                i = close + 1;
            }
            i = try self.scanStatement(i, limit, scope_id);
            if (i < limit and self.isIdentEq(i, "else")) {
                i = try self.scanStatement(i + 1, limit, scope_id);
            }
            return i;
        }

        if (self.isIdentEq(i, "do")) {
            i = try self.scanStatement(i + 1, limit, scope_id);
            if (i < limit and self.isIdentEq(i, "while")) {
                i += 1;
                if (i < limit and self.isPunct(i, "(")) {
                    const close = self.matching[i];
                    if (close != NO_MATCH and close < limit) {
                        _ = try self.scanExpr(i + 1, close, scope_id, false);
                        i = close + 1;
                    }
                }
                if (i < limit and self.isPunct(i, ";")) i += 1;
            }
            return i;
        }

        if (self.isIdentEq(i, "for")) {
            i += 1;
            if (i < limit and self.isIdentEq(i, "await")) i += 1;
            if (i >= limit or !self.isPunct(i, "(")) return i;
            const close = self.matching[i];
            if (close == NO_MATCH or close >= limit) {
                self.failed = true;
                return limit;
            }
            const for_scope = try self.pushScope(scope_id, false);
            var h = i + 1;
            if (h < close and (self.isIdentEq(h, "var") or self.isIdentEq(h, "let") or self.isIdentEq(h, "const"))) {
                h = try self.parseVarDecl(h, close, for_scope, true);
            }
            while (h < close) {
                if (self.isPunct(h, ";") or self.isIdentEq(h, "in") or self.isIdentEq(h, "of")) {
                    h += 1;
                    continue;
                }
                const nh = try self.scanExprStep(h, close, for_scope);
                if (nh <= h) h += 1 else h = nh;
            }
            return self.scanStatement(close + 1, limit, for_scope);
        }

        if (self.isIdentEq(i, "switch")) {
            i += 1;
            if (i < limit and self.isPunct(i, "(")) {
                const close = self.matching[i];
                if (close == NO_MATCH or close >= limit) {
                    self.failed = true;
                    return limit;
                }
                _ = try self.scanExpr(i + 1, close, scope_id, false);
                i = close + 1;
            }
            if (i < limit and self.isPunct(i, "{")) {
                const close = self.matching[i];
                if (close == NO_MATCH or close >= limit) {
                    self.failed = true;
                    return limit;
                }
                const sw_scope = try self.pushScope(scope_id, false);
                try self.scanBlockBody(i + 1, close, sw_scope);
                return close + 1;
            }
            return i;
        }

        if (self.isIdentEq(i, "case")) {
            i = try self.scanExpr(i + 1, limit, scope_id, false);
            if (i < limit and self.isPunct(i, ":")) i += 1;
            return i;
        }
        if (self.isIdentEq(i, "default") and i + 1 < limit and self.isPunct(i + 1, ":")) {
            return i + 2;
        }

        if (self.isIdentEq(i, "try")) {
            i = try self.scanStatement(i + 1, limit, scope_id);
            if (i < limit and self.isIdentEq(i, "catch")) {
                i += 1;
                const catch_scope = try self.pushScope(scope_id, false);
                if (i < limit and self.isPunct(i, "(")) {
                    const close = self.matching[i];
                    if (close == NO_MATCH or close >= limit) {
                        self.failed = true;
                        return limit;
                    }
                    _ = try self.parsePattern(i + 1, close, catch_scope, catch_scope);
                    i = close + 1;
                }
                if (i < limit and self.isPunct(i, "{")) {
                    const close = self.matching[i];
                    if (close == NO_MATCH or close >= limit) {
                        self.failed = true;
                        return limit;
                    }
                    try self.scanBlockBody(i + 1, close, catch_scope);
                    i = close + 1;
                }
            }
            if (i < limit and self.isIdentEq(i, "finally")) {
                i = try self.scanStatement(i + 1, limit, scope_id);
            }
            return i;
        }

        if (self.isIdentEq(i, "break") or self.isIdentEq(i, "continue")) {
            i += 1;
            if (i < limit and self.tokens[i].kind == .ident and !self.tokens[i].newline_before) i += 1; // label
            if (i < limit and self.isPunct(i, ";")) i += 1;
            return i;
        }

        if (self.isIdentEq(i, "return") or self.isIdentEq(i, "throw")) {
            i += 1;
            if (i < limit and !self.isPunct(i, ";") and !self.isPunct(i, "}") and !self.tokens[i].newline_before) {
                i = try self.scanExpr(i, limit, scope_id, false);
            }
            if (i < limit and self.isPunct(i, ";")) i += 1;
            return i;
        }

        if (self.isIdentEq(i, "import") or self.isIdentEq(i, "export")) {
            // Skip static import/export statements at top level (never mangle their names);
            // still scan dynamic `import(...)` expressions!
            if (self.isIdentEq(i, "import") and i + 1 < limit and (self.isPunct(i + 1, "(") or self.isPunct(i + 1, "."))) {
                i = try self.scanExpr(i, limit, scope_id, false);
                if (i < limit and self.isPunct(i, ";")) i += 1;
                return i;
            }
            i += 1;
            while (i < limit and !self.isPunct(i, ";")) {
                if (self.isPunct(i, "{")) {
                    const close = self.matching[i];
                    if (close != NO_MATCH and close < limit) {
                        i = close + 1;
                        continue;
                    }
                }
                if (self.tokens[i].newline_before and i > start_pos + 1) break;
                i += 1;
            }
            if (i < limit and self.isPunct(i, ";")) i += 1;
            return i;
        }

        // Expression statement
        const end = try self.scanExpr(i, limit, scope_id, false);
        if (end == i) return i + 1;
        if (end < limit and self.isPunct(end, ";")) return end + 1;
        return end;
    }

    fn scanBlockBody(self: *Analyzer, start_pos: usize, limit: usize, scope_id: u32) anyerror!void {
        var i = start_pos;
        while (i < limit and !self.failed) {
            const next = try self.scanStatement(i, limit, scope_id);
            if (next <= i) i += 1 else i = next;
        }
    }

    fn blockUpTo(self: *Analyzer, from_scope: u32, stop_scope: ?u32, name: []const u8) !void {
        var cur: ?u32 = from_scope;
        while (cur) |sid| {
            try self.scopes.items[sid].blocked.put(self.allocator, name, {});
            if (stop_scope != null and sid == stop_scope.?) break;
            cur = self.scopes.items[sid].parent;
        }
    }

    fn resolveAndAssign(self: *Analyzer, arena: std.mem.Allocator) !void {
        // 1. Resolve every reference token to its declaring binding, or block the
        //    free/global/tainted name across the whole ancestor chain.
        for (self.tokens) |*t| {
            if (t.role != .ref and t.role != .ref_shorthand) continue;
            const name = t.slice(self.src);
            var found: ?u32 = null;
            var cur: ?u32 = t.scope_id;
            while (cur) |sid| {
                if (self.scopes.items[sid].decls.get(name)) |bid| {
                    found = bid;
                    break;
                }
                cur = self.scopes.items[sid].parent;
            }
            if (found) |bid| {
                const b = &self.bindings.items[bid];
                if (b.scope_id == 0 or self.scopes.items[b.scope_id].tainted) {
                    try self.blockUpTo(t.scope_id, null, name);
                } else {
                    t.binding_id = bid;
                    b.occurrences += 1;
                    if (t.role == .ref_shorthand) b.shorthand_count += 1;
                    if (t.scope_id != b.scope_id) {
                        try b.ref_scopes.append(self.allocator, t.scope_id);
                    }
                }
            } else {
                try self.blockUpTo(t.scope_id, null, name);
            }
        }

        // 2. For every tainted scope, block all declared names upward so nothing shadows them.
        for (self.bindings.items) |*b| {
            if (b.scope_id == 0 or self.scopes.items[b.scope_id].tainted) {
                try self.blockUpTo(b.scope_id, null, b.name);
            }
        }

        // 3. Assign mangled names top-down (scope index order guarantees parents precede children).
        var scope_bindings = std.ArrayList(u32).empty;
        defer scope_bindings.deinit(self.allocator);

        for (self.scopes.items, 0..) |*scope, sid_usize| {
            const sid: u32 = @intCast(sid_usize);
            if (sid == 0 or scope.tainted or scope.decls.count() == 0) continue;

            scope_bindings.clearRetainingCapacity();
            var it = scope.decls.valueIterator();
            while (it.next()) |bid_ptr| {
                const bid = bid_ptr.*;
                const b = &self.bindings.items[bid];
                const must_rename = scope.blocked.contains(b.name);
                // Pre-keep bindings that cannot save bytes even with a 1-char name,
                // UNLESS `b.name` is already blocked in this scope by an ancestor's
                // mangled name (in which case keeping `b.name` would shadow it!).
                const best_possible = b.occurrences + b.shorthand_count * @as(u32, @intCast(b.name.len + 1));
                const orig_cost = b.occurrences * @as(u32, @intCast(b.name.len));
                if (!must_rename and best_possible >= orig_cost) {
                    b.mangled = b.name;
                    try scope.blocked.put(self.allocator, b.name, {});
                    for (b.ref_scopes.items) |rs| {
                        try self.blockUpTo(rs, sid, b.name);
                    }
                } else {
                    try scope_bindings.append(self.allocator, bid);
                }
            }

            if (scope_bindings.items.len == 0) continue;

            // Sort by potential byte savings descending (forced renames first so they
            // never miss out on short 1-char names).
            const SortCtx = struct {
                bindings: []const Binding,
                blocked: *const std.StringHashMapUnmanaged(void),
                fn lessThan(ctx: @This(), a: u32, b_id: u32) bool {
                    const ba = ctx.bindings[a];
                    const bb = ctx.bindings[b_id];
                    const fa = ctx.blocked.contains(ba.name);
                    const fb = ctx.blocked.contains(bb.name);
                    if (fa != fb) return fa;
                    const sa: i64 = @as(i64, ba.occurrences) * @as(i64, @intCast(ba.name.len)) -
                        @as(i64, ba.occurrences) - @as(i64, ba.shorthand_count) * @as(i64, @intCast(ba.name.len + 1));
                    const sb: i64 = @as(i64, bb.occurrences) * @as(i64, @intCast(bb.name.len)) -
                        @as(i64, bb.occurrences) - @as(i64, bb.shorthand_count) * @as(i64, @intCast(bb.name.len + 1));
                    return sa > sb;
                }
            };
            std.mem.sort(u32, scope_bindings.items, SortCtx{ .bindings = self.bindings.items, .blocked = &scope.blocked }, SortCtx.lessThan);

            var name_gen: usize = 0;
            var name_buf: [16]u8 = undefined;
            for (scope_bindings.items) |bid| {
                const b = &self.bindings.items[bid];
                const must_rename = scope.blocked.contains(b.name);
                var chosen: ?[]const u8 = null;
                while (true) {
                    const cand = nextMangledName(name_gen, &name_buf);
                    name_gen += 1;
                    if (isReservedWord(cand)) continue;
                    if (scope.blocked.contains(cand)) continue;
                    // Also avoid colliding with any not-yet-assigned original decl name in this scope
                    if (scope.decls.get(cand)) |other_bid| {
                        if (other_bid != bid and self.bindings.items[other_bid].mangled == null) continue;
                    }
                    const new_cost = b.occurrences * @as(u32, @intCast(cand.len)) +
                        b.shorthand_count * @as(u32, @intCast(b.name.len + 1));
                    const orig_cost = b.occurrences * @as(u32, @intCast(b.name.len));
                    if (must_rename or new_cost < orig_cost) {
                        chosen = try arena.dupe(u8, cand);
                    }
                    break;
                }
                const final_name = chosen orelse b.name;
                b.mangled = final_name;
                try scope.blocked.put(self.allocator, final_name, {});
                for (b.ref_scopes.items) |rs| {
                    try self.blockUpTo(rs, sid, final_name);
                }
            }
        }
    }
};

const BASE54_HEAD = "etnrioasulcdfphmgvybwkxSTCEMPARNLDIOBFGHKUVWXYZ_$";
const BASE64_TAIL = "etnrioasulcdfphmgvybwkxSTCEMPARNLDIOBFGHKUVWXYZ_$0123456789";

fn nextMangledName(index: usize, buf: *[16]u8) []const u8 {
    var n = index;
    var len: usize = 0;
    const head_len = BASE54_HEAD.len;
    const tail_len = BASE64_TAIL.len;
    if (n < head_len) {
        buf[0] = BASE54_HEAD[n];
        return buf[0..1];
    }
    buf[len] = BASE54_HEAD[n % head_len];
    len += 1;
    n = n / head_len - 1;
    while (true) {
        buf[len] = BASE64_TAIL[n % tail_len];
        len += 1;
        if (n < tail_len) break;
        n = n / tail_len - 1;
    }
    return buf[0..len];
}

// ---------------------------------------------------------------------------
// Emitter (ASI-safe whitespace + syntax + identifier output)
// ---------------------------------------------------------------------------

fn isRestrictedProductionKw(w: []const u8) bool {
    return std.mem.eql(u8, w, "return") or
        std.mem.eql(u8, w, "throw") or
        std.mem.eql(u8, w, "break") or
        std.mem.eql(u8, w, "continue") or
        std.mem.eql(u8, w, "yield") or
        std.mem.eql(u8, w, "await") or
        std.mem.eql(u8, w, "async");
}

fn canDropNewlineAfter(tok: Token, text: []const u8) bool {
    switch (tok.kind) {
        .punct => {
            if (std.mem.eql(u8, text, "{") or std.mem.eql(u8, text, "(") or
                std.mem.eql(u8, text, "[") or std.mem.eql(u8, text, ",") or
                std.mem.eql(u8, text, ";") or std.mem.eql(u8, text, ".") or
                std.mem.eql(u8, text, "?.") or std.mem.eql(u8, text, "...") or
                std.mem.eql(u8, text, ":") or std.mem.eql(u8, text, "?") or
                std.mem.eql(u8, text, "=>") or std.mem.eql(u8, text, "!") or
                std.mem.eql(u8, text, "~"))
            {
                return true;
            }
            return isBinaryOrAssignOp(text);
        },
        .tpl_head, .tpl_middle => return true,
        .ident => {
            const safe = [_][]const u8{
                "var",    "let",        "const",  "else",   "do",     "try",
                "finally", "in",        "of",     "instanceof", "typeof", "void",
                "delete", "new",        "case",   "function", "class", "import",
                "export", "default",    "extends",
            };
            for (safe) |kw| {
                if (std.mem.eql(u8, text, kw)) return true;
            }
            return false;
        },
        else => return false,
    }
}

fn canDropNewlineBefore(tok: Token, text: []const u8) bool {
    switch (tok.kind) {
        .punct => {
            return std.mem.eql(u8, text, "}") or
                std.mem.eql(u8, text, ")") or
                std.mem.eql(u8, text, "]") or
                std.mem.eql(u8, text, ",") or
                std.mem.eql(u8, text, ";") or
                std.mem.eql(u8, text, ".") or
                std.mem.eql(u8, text, "?.") or
                std.mem.eql(u8, text, ":") or
                std.mem.eql(u8, text, "?");
        },
        .tpl_middle, .tpl_tail => return true,
        else => return false,
    }
}

fn needsSpaceBetween(prev_last: u8, next_first: u8, prev_kind: TokKind, prev_text: []const u8, next_kind: TokKind, next_text: []const u8) bool {
    if (isAsciiIdentPart(prev_last) and isAsciiIdentPart(next_first)) return true;
    // Prevent `1.toString()` collapsing or `1 .` -> `1.` float ambiguity
    if (prev_kind == .number and next_first == '.' and std.mem.indexOfScalar(u8, prev_text, '.') == null) return true;
    // Prevent `+` + `+` -> `++`, `-` + `-` -> `--`, `/` + `/` -> `//`
    if (prev_last == '+' and next_first == '+') return true;
    if (prev_last == '-' and next_first == '-') return true;
    if (prev_last == '/' and next_first == '/') return true;
    // Prevent `a / /re/` -> `a//re/`
    if (prev_last == '/' and next_kind == .regex) return true;
    // Prevent `</` or `<!--` accidental token merging (e.g., `a < !--b`) and Annex B `-->`
    if (prev_last == '<' and next_first == '!') return true;
    if (std.mem.eql(u8, prev_text, "--") and next_first == '>') return true;
    if (prev_kind == .punct and std.mem.eql(u8, prev_text, "in") and next_first == '!') return false;
    _ = next_text;
    return false;
}

fn canMinifySyntaxKeyword(tokens: []const Token, src: []const u8, idx: usize, text: []const u8) bool {
    const t = tokens[idx];
    if (t.kind != .ident) return false;
    // Never touch property access `.true` / `?.true`
    if (idx > 0 and tokens[idx - 1].kind == .punct) {
        const ps = tokens[idx - 1].slice(src);
        if (std.mem.eql(u8, ps, ".") or std.mem.eql(u8, ps, "?.")) return false;
    }
    // Never touch object keys / labels `true:` or method names `true(` or member/exponentiation `true.x` / `true**2`
    if (idx + 1 < tokens.len and tokens[idx + 1].kind == .punct) {
        const ns = tokens[idx + 1].slice(src);
        if (std.mem.eql(u8, ns, ":") or std.mem.eql(u8, ns, "(") or
            std.mem.eql(u8, ns, ".") or std.mem.eql(u8, ns, "?.") or
            std.mem.eql(u8, ns, "[") or std.mem.eql(u8, ns, "**"))
        {
            // Note: `cond ? true : false` HAS `:` after `true`; allow if preceded by `?`.
            if (std.mem.eql(u8, ns, ":") and idx > 0 and tokens[idx - 1].kind == .punct and std.mem.eql(u8, tokens[idx - 1].slice(src), "?")) {
                // Ternary true-branch literal: safe!
            } else {
                return false;
            }
        }
        // For `undefined`, also skip assignment LHS (`undefined = ...`) or update (`undefined++`)
        if (std.mem.eql(u8, text, "undefined")) {
            if (std.mem.eql(u8, ns, "=") or std.mem.eql(u8, ns, "+=") or std.mem.eql(u8, ns, "-=") or
                std.mem.eql(u8, ns, "++") or std.mem.eql(u8, ns, "--"))
            {
                return false;
            }
        }
    }
    // Never touch `var/let/const/function/class/catch` binding names or `delete undefined`
    if (idx > 0 and tokens[idx - 1].kind == .ident) {
        const pw = tokens[idx - 1].slice(src);
        if (std.mem.eql(u8, pw, "var") or std.mem.eql(u8, pw, "let") or std.mem.eql(u8, pw, "const") or
            std.mem.eql(u8, pw, "function") or std.mem.eql(u8, pw, "class") or
            std.mem.eql(u8, pw, "delete") or std.mem.eql(u8, pw, "as") or
            std.mem.eql(u8, pw, "import") or std.mem.eql(u8, pw, "export"))
        {
            return false;
        }
    }
    return true;
}

/// Minify JavaScript source according to `opts`.
/// Caller owns the returned slice allocated from `allocator`.
pub fn minifyJs(allocator: std.mem.Allocator, src: []const u8, opts: Options) ![]u8 {
    if (!opts.whitespace and !opts.syntax and !opts.identifiers) {
        return allocator.dupe(u8, src);
    }

    // Preserve leading shebang verbatim
    var shebang_end: usize = 0;
    if (src.len >= 2 and src[0] == '#' and src[1] == '!') {
        if (std.mem.indexOfScalar(u8, src, '\n')) |nl| {
            shebang_end = nl + 1;
        } else {
            return allocator.dupe(u8, src);
        }
    }

    // Preserve trailing `//# sourceMappingURL=...` comment verbatim
    var body_end: usize = src.len;
    var trimmed_end = src.len;
    while (trimmed_end > shebang_end and (src[trimmed_end - 1] == '\n' or src[trimmed_end - 1] == '\r' or src[trimmed_end - 1] == ' ')) {
        trimmed_end -= 1;
    }
    const last_nl = std.mem.lastIndexOfScalar(u8, src[shebang_end..trimmed_end], '\n');
    const last_line_start = if (last_nl) |nl| shebang_end + nl + 1 else shebang_end;
    const last_line = src[last_line_start..trimmed_end];
    var trailing_map_comment: []const u8 = "";
    if (std.mem.startsWith(u8, last_line, "//# sourceMappingURL=") or
        std.mem.startsWith(u8, last_line, "//# sourceURL="))
    {
        trailing_map_comment = last_line;
        body_end = last_line_start;
    }

    const body = src[shebang_end..body_end];
    const tokens = try tokenize(allocator, body);
    defer allocator.free(tokens);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var analyzer_opt: ?Analyzer = null;
    defer if (analyzer_opt) |*a| a.deinit();

    var has_local_undefined = false;
    if (opts.identifiers or opts.syntax) {
        const matching = try Analyzer.computeMatching(allocator, body, tokens);
        var analyzer = Analyzer{
            .allocator = allocator,
            .src = body,
            .tokens = tokens,
            .matching = matching,
        };
        _ = try analyzer.pushScope(null, true); // scope 0 = top-level/global
        try analyzer.scanBlockBody(0, tokens.len, 0);
        if (!analyzer.failed) {
            if (opts.identifiers) {
                try analyzer.resolveAndAssign(arena);
            }
            for (analyzer.bindings.items) |b| {
                if (std.mem.eql(u8, b.name, "undefined")) {
                    has_local_undefined = true;
                    break;
                }
            }
            analyzer_opt = analyzer;
        } else {
            analyzer.deinit();
        }
    }

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, src.len);

    if (shebang_end > 0) {
        try out.appendSlice(allocator, src[0..shebang_end]);
    }

    var has_prev = false;
    var prev_tok: Token = undefined;
    var prev_emitted_text: []const u8 = "";
    var prev_last_byte: u8 = 0;

    for (tokens, 0..) |tok, idx| {
        const raw = tok.slice(body);

        // Elide redundant `;` immediately before `}` when whitespace minification is active
        if (opts.whitespace and tok.kind == .punct and std.mem.eql(u8, raw, ";") and
            idx + 1 < tokens.len and tokens[idx + 1].kind == .punct and std.mem.eql(u8, tokens[idx + 1].slice(body), "}"))
        {
            // Keep `;` if immediately after `)` of control-statement or `do`/`else` or empty `for(;;)`
            // or a label, whose statement it is
            if (idx > 0 and tokens[idx - 1].kind == .punct) {
                const ps = tokens[idx - 1].slice(body);
                if (std.mem.eql(u8, ps, ")") or std.mem.eql(u8, ps, ";") or std.mem.eql(u8, ps, ":")) {
                    // keep conservatively
                } else {
                    continue;
                }
            } else if (idx > 0 and tokens[idx - 1].kind == .ident) {
                const pw = tokens[idx - 1].slice(body);
                if (std.mem.eql(u8, pw, "else") or std.mem.eql(u8, pw, "do")) {
                    // keep conservatively
                } else {
                    continue;
                }
            } else {
                continue;
            }
        }

        // Determine emitted text (identifier mangling or syntax shortening)
        var emitted: []const u8 = raw;
        var emitted_kind: TokKind = tok.kind;
        var expand_shorthand = false;

        if (opts.identifiers and analyzer_opt != null and tok.binding_id != NO_BINDING) {
            if (analyzer_opt.?.bindings.items[tok.binding_id].mangled) |mangled| {
                if (!std.mem.eql(u8, mangled, raw)) {
                    emitted = mangled;
                    if (tok.role == .ref_shorthand or tok.role == .decl_shorthand) {
                        expand_shorthand = true;
                    }
                }
            }
        } else if (opts.syntax and tok.kind == .ident and canMinifySyntaxKeyword(tokens, body, idx, raw)) {
            if (std.mem.eql(u8, raw, "true")) {
                emitted = "!0";
                emitted_kind = .punct;
            } else if (std.mem.eql(u8, raw, "false")) {
                emitted = "!1";
                emitted_kind = .punct;
            } else if (!has_local_undefined and std.mem.eql(u8, raw, "undefined") and
                tok.role != .ref_shorthand and tok.role != .decl_shorthand)
            {
                emitted = "void 0";
                emitted_kind = .ident;
            }
        }

        const first_byte: u8 = if (expand_shorthand) raw[0] else emitted[0];

        if (has_prev) {
            var emit_nl = false;
            if (tok.newline_before) {
                if (!opts.whitespace) {
                    emit_nl = true;
                } else {
                    const prev_raw = prev_tok.slice(body);
                    // `m.default` ends an expression, whatever the word means elsewhere.
                    const prev_is_property = prev_tok.kind == .ident and idx > 1 and tokens[idx - 2].kind == .punct and
                        (std.mem.eql(u8, tokens[idx - 2].slice(body), ".") or std.mem.eql(u8, tokens[idx - 2].slice(body), "?."));
                    const restricted_prev = prev_tok.kind == .ident and isRestrictedProductionKw(prev_raw);
                    const risky_next = (tok.kind == .punct and (std.mem.eql(u8, raw, "++") or std.mem.eql(u8, raw, "--") or std.mem.eql(u8, raw, "=>"))) or
                        (prev_tok.kind == .punct and std.mem.eql(u8, prev_raw, "}") and
                            ((tok.kind == .punct and (std.mem.eql(u8, raw, "(") or std.mem.eql(u8, raw, "[") or std.mem.eql(u8, raw, "+") or std.mem.eql(u8, raw, "-") or std.mem.eql(u8, raw, "/"))) or
                                tok.kind == .tpl_no_sub or tok.kind == .tpl_head or tok.kind == .regex));
                    const safe_block_continuation = prev_tok.kind == .punct and (std.mem.eql(u8, prev_raw, "}") or std.mem.eql(u8, prev_raw, ";")) and
                        tok.kind == .ident and (std.mem.eql(u8, raw, "else") or std.mem.eql(u8, raw, "catch") or std.mem.eql(u8, raw, "finally"));
                    if (restricted_prev) {
                        // Safe to drop newline after `return` only right before `}` or `;`
                        emit_nl = !(tok.kind == .punct and (std.mem.eql(u8, raw, "}") or std.mem.eql(u8, raw, ";")));
                    } else if (risky_next) {
                        emit_nl = true;
                    } else if (safe_block_continuation or (!prev_is_property and canDropNewlineAfter(prev_tok, prev_raw)) or canDropNewlineBefore(tok, raw)) {
                        emit_nl = false;
                    } else {
                        emit_nl = true;
                    }
                }
            }

            if (emit_nl) {
                try out.append(allocator, '\n');
            } else if (needsSpaceBetween(prev_last_byte, first_byte, prev_tok.kind, prev_emitted_text, emitted_kind, emitted)) {
                try out.append(allocator, ' ');
            } else if (!opts.whitespace and isWordLikeToken(prev_tok.kind) and isWordLikeToken(emitted_kind)) {
                try out.append(allocator, ' ');
            }
        }

        if (expand_shorthand) {
            try out.appendSlice(allocator, raw);
            try out.append(allocator, ':');
            try out.appendSlice(allocator, emitted);
        } else {
            try out.appendSlice(allocator, emitted);
        }

        has_prev = true;
        prev_tok = tok;
        prev_emitted_text = emitted;
        prev_last_byte = emitted[emitted.len - 1];
    }

    if (trailing_map_comment.len > 0) {
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
            try out.append(allocator, '\n');
        }
        try out.appendSlice(allocator, trailing_map_comment);
        try out.append(allocator, '\n');
    }

    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "minifyJs strips comments, inline spaces, and safe newlines while preserving ASI" {
    const alloc = std.testing.allocator;
    const src =
        \\// leading comment
        \\function add(firstVal, secondVal) {
        \\  /* block */
        \\  const totalSum = firstVal + secondVal;
        \\  return totalSum;
        \\}
    ;
    const out = try minifyJs(alloc, src, .{ .whitespace = true, .syntax = true, .identifiers = true });
    defer alloc.free(out);
    try std.testing.expect(out.len < src.len / 2);
    try std.testing.expect(std.mem.indexOf(u8, out, "firstVal") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "totalSum") == null);
    // Top-level function name `add` is preserved at depth 0
    try std.testing.expect(std.mem.startsWith(u8, out, "function add("));
}

test "minifyJs preserves shorthand object properties and destructuring keys" {
    const alloc = std.testing.allocator;
    const src =
        \\(function() {
        \\  function buildObj(longInputValue) {
        \\    const { alphaKey, betaKey: localBeta } = longInputValue;
        \\    const totalCount = alphaKey + localBeta + alphaKey;
        \\    return { alphaKey, totalCount, nested: alphaKey };
        \\  }
        \\  return buildObj({ alphaKey: 1, betaKey: 2 });
        \\})();
    ;
    const out = try minifyJs(alloc, src, .{ .whitespace = true, .syntax = true, .identifiers = true });
    defer alloc.free(out);
    // Destructured and returned property key names MUST remain intact!
    try std.testing.expect(std.mem.indexOf(u8, out, "alphaKey") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "betaKey:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "totalCount") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "longInputValue") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "localBeta") == null);
}

test "minifyJs bails out of mangling scopes containing direct eval" {
    const alloc = std.testing.allocator;
    const src =
        \\(function() {
        \\  const secretVariable = 42;
        \\  return eval("secretVariable");
        \\})();
    ;
    const out = try minifyJs(alloc, src, .{ .whitespace = true, .syntax = true, .identifiers = true });
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "secretVariable") != null);
}

test "minifyJs syntax shortening handles true, false, undefined safely" {
    const alloc = std.testing.allocator;
    const src =
        \\(function() {
        \\  const a = true;
        \\  const b = false;
        \\  const c = undefined;
        \\  const obj = { true: 1, false: 2, undefined: 3 };
        \\  return [a, b, c, obj.true, a ? true : false];
        \\})();
    ;
    const out = try minifyJs(alloc, src, .{ .whitespace = true, .syntax = true, .identifiers = false });
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "= !0") != null or std.mem.indexOf(u8, out, "=!0") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "=!1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "=void 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "{true:1,false:2,undefined:3}") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "obj.true") != null);
}

test "minifyJs preserves regex literals, template expressions, and ASI return newline" {
    const alloc = std.testing.allocator;
    const src =
        \\(function() {
        \\  function check(longStr) {
        \\    const pat = /foo\/bar/gi;
        \\    const msg = `val=${longStr + 1}`;
        \\    if (pat.test(longStr)) return
        \\    longStr
        \\  }
        \\  return check;
        \\})();
    ;
    const out = try minifyJs(alloc, src, .{ .whitespace = true, .syntax = true, .identifiers = true });
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "/foo\\/bar/gi") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "return\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "longStr") == null);
}

test "minifyJs renames 1-char inner loop binding when outer mangled name collides" {
    const alloc = std.testing.allocator;
    const src =
        \\(function() {
        \\  function matchKey(longName, keysList) {
        \\    for (let e = 0; e < keysList.length; e++) {
        \\      if (longName.endsWith(keysList[e])) return longName;
        \\    }
        \\    return longName;
        \\  }
        \\  return matchKey;
        \\})();
    ;
    const out = try minifyJs(alloc, src, .{ .whitespace = true, .syntax = true, .identifiers = true });
    defer alloc.free(out);
    // Outer `longName` is mangled to `e`, so inner `for (let e = 0; ...)` MUST be renamed away from `e`!
    try std.testing.expect(std.mem.indexOf(u8, out, "for(let e=0") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "e.endsWith(") != null);
}

test "minifyJs keeps number receivers, labelled empty statements, and lines ending in a property" {
    const alloc = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "x = 1..toString() + 1.0.toFixed(1) + 1.5.toFixed();", "x=1..toString()+1.0.toFixed(1)+1.5.toFixed();" },
        .{ "x = 1 .toString();", "x=1 .toString();" },
        .{ "function f() { a: ; }", "function f(){a:;}" },
        .{ "x = m.default\nfoo()\ny = m?.in\nbar()", "x=m.default\nfoo()\ny=m?.in\nbar()" },
    };
    for (cases) |case| {
        const out = try minifyJs(alloc, case[0], .{ .identifiers = false });
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case[1], out);
    }
}
