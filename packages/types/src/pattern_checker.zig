const std = @import("std");
const ast = @import("ast");
const Type = @import("type_system.zig").Type;

/// Pattern matching checker for exhaustiveness and type safety
pub const PatternChecker = struct {
    allocator: std.mem.Allocator,
    errors: std.ArrayList(PatternError),

    pub const PatternError = struct {
        message: []const u8,
        loc: ast.SourceLocation,
    };

    pub fn init(allocator: std.mem.Allocator) PatternChecker {
        return .{
            .allocator = allocator,
            .errors = std.ArrayList(PatternError).empty,
        };
    }

    pub fn deinit(self: *PatternChecker) void {
        for (self.errors.items) |err| {
            self.allocator.free(err.message);
        }
        self.errors.deinit(self.allocator);
    }

    fn isIntType(t: Type) bool {
        return switch (t) {
            .Int, .I8, .I16, .I32, .I64, .I128, .U8, .U16, .U32, .U64, .U128 => true,
            else => false,
        };
    }

    fn unwrapAs(pattern: *const ast.Pattern) *const ast.Pattern {
        var cur = pattern;
        while (cur.* == .As) {
            cur = cur.As.pattern;
        }
        return cur;
    }

    /// Check if a match expression is exhaustive.
    ///
    /// Dispatches on the scrutinee type so each algebraic family gets its own
    /// coverage analysis. The previous implementation built a coverage set and
    /// then dispatched with empty pattern arrays — meaning the dispatch
    /// functions never saw the real patterns and always reported "missing
    /// cases". This passes patterns through directly.
    pub fn checkExhaustiveness(
        self: *PatternChecker,
        match_type: Type,
        patterns: []const *ast.Pattern,
        loc: ast.SourceLocation,
    ) !bool {
        // Bare wildcard or identifier (including wrapped in `x @ _`) is always exhaustive.
        for (patterns) |p| {
            const inner = unwrapAs(p);
            if (inner.* == .Wildcard or inner.* == .Identifier) return true;
        }

        return switch (match_type) {
            .Enum => |et| try self.checkEnumExhaustiveness(et, patterns, loc),
            .Result => try self.checkResultExhaustiveness(patterns, loc),
            .Optional => try self.checkOptionalExhaustiveness(patterns, loc),
            .Bool => try self.checkBoolExhaustiveness(patterns, loc),
            // For Int/Float/String the only way to be total is via a wildcard
            // (handled above). Anything else is non-exhaustive.
            .Int, .I8, .I16, .I32, .I64, .I128, .U8, .U16, .U32, .U64, .U128, .Float, .F32, .F64, .String => blk: {
                try self.addError(
                    "non-exhaustive patterns: add a wildcard `_` arm to match the remaining cases",
                    loc,
                );
                break :blk false;
            },
            // Tuples and structs are total if every component pattern is irrefutable.
            // We don't yet decompose structurally, so accept anything that
            // includes at least one irrefutable arm.
            else => blk: {
                for (patterns) |p| {
                    if (PatternMatcher.isIrrefutable(p)) break :blk true;
                }
                try self.addError(
                    "non-exhaustive patterns: add a wildcard `_` arm",
                    loc,
                );
                break :blk false;
            },
        };
    }

    /// Check if a pattern is valid for the given type
    pub fn checkPattern(
        self: *PatternChecker,
        pattern: *const ast.Pattern,
        expected_type: Type,
        loc: ast.SourceLocation,
    ) !bool {
        return switch (pattern.*) {
            .IntLiteral => isIntType(expected_type),
            .FloatLiteral => expected_type == .Float or expected_type == .F32 or expected_type == .F64,
            .StringLiteral => expected_type == .String,
            .BoolLiteral => expected_type == .Bool,
            .Wildcard => true, // Wildcard matches anything
            .Identifier => true, // Identifier binds to anything

            .Tuple => |tuple_patterns| blk: {
                if (expected_type != .Tuple) {
                    try self.addError("Pattern is a tuple but type is not", loc);
                    break :blk false;
                }
                const tuple_type = expected_type.Tuple;
                if (tuple_patterns.len != tuple_type.element_types.len) {
                    try self.addError("Tuple pattern length mismatch", loc);
                    break :blk false;
                }
                // Check each element
                for (tuple_patterns, tuple_type.element_types) |pat, typ| {
                    if (!try self.checkPattern(pat, typ, loc)) {
                        break :blk false;
                    }
                }
                break :blk true;
            },

            .Array => |array_pat| blk: {
                if (expected_type != .Array) {
                    try self.addError("Pattern is an array but type is not", loc);
                    break :blk false;
                }
                const array_type = expected_type.Array;
                // Check each element pattern against element type
                for (array_pat.elements) |pat| {
                    if (!try self.checkPattern(pat, array_type.element_type.*, loc)) {
                        break :blk false;
                    }
                }
                break :blk true;
            },

            .Struct => |struct_pat| blk: {
                if (expected_type != .Struct) {
                    try self.addError("Pattern is a struct but type is not", loc);
                    break :blk false;
                }
                const struct_type = expected_type.Struct;
                // Check each field pattern
                for (struct_pat.fields) |field_pat| {
                    var found = false;
                    for (struct_type.fields) |struct_field| {
                        if (std.mem.eql(u8, field_pat.name, struct_field.name)) {
                            found = true;
                            if (!try self.checkPattern(field_pat.pattern, struct_field.type, loc)) {
                                break :blk false;
                            }
                            break;
                        }
                    }
                    if (!found) {
                        const msg = try std.fmt.allocPrint(
                            self.allocator,
                            "Field '{s}' not found in struct '{s}'",
                            .{ field_pat.name, struct_type.name },
                        );
                        errdefer self.allocator.free(msg);
                        try self.errors.append(self.allocator, .{ .message = msg, .loc = loc });
                        break :blk false;
                    }
                }
                break :blk true;
            },

            .EnumVariant => |variant_pat| blk: {
                if (expected_type == .Optional) {
                    const is_some = std.mem.eql(u8, variant_pat.variant, "Some");
                    const is_none = std.mem.eql(u8, variant_pat.variant, "None");
                    if (!is_some and !is_none) {
                        try self.addError("Optional patterns must use Some or None", loc);
                        break :blk false;
                    }
                    if (is_none) {
                        if (variant_pat.payload != null) {
                            try self.addError("Optional None pattern does not take a payload", loc);
                            break :blk false;
                        }
                        break :blk true;
                    }
                    const payload = variant_pat.payload orelse {
                        try self.addError("Optional Some pattern requires a payload", loc);
                        break :blk false;
                    };
                    break :blk try self.checkPattern(payload, expected_type.Optional.*, loc);
                }
                if (expected_type == .Result) {
                    const is_ok = std.mem.eql(u8, variant_pat.variant, "Ok");
                    const is_err = std.mem.eql(u8, variant_pat.variant, "Err");
                    if (!is_ok and !is_err) {
                        try self.addError("Result patterns must use Ok or Err", loc);
                        break :blk false;
                    }
                    const payload = variant_pat.payload orelse {
                        try self.addError("Result variant pattern requires a payload", loc);
                        break :blk false;
                    };
                    const payload_type = if (is_ok) expected_type.Result.ok_type.* else expected_type.Result.err_type.*;
                    break :blk try self.checkPattern(payload, payload_type, loc);
                }
                if (expected_type != .Enum) {
                    try self.addError("Pattern is an enum variant but type is not an enum", loc);
                    break :blk false;
                }
                const enum_type = expected_type.Enum;
                // Find the variant
                var found = false;
                for (enum_type.variants) |variant| {
                    if (std.mem.eql(u8, variant_pat.variant, variant.name)) {
                        found = true;
                        // Check payload pattern if present
                        if (variant_pat.payload) |payload_pat| {
                            if (variant.data_type == null) {
                                try self.addError("Variant has no payload but pattern expects one", loc);
                                break :blk false;
                            }
                            if (!try self.checkPattern(payload_pat, variant.data_type.?, loc)) {
                                break :blk false;
                            }
                        }
                        break;
                    }
                }
                if (!found) {
                    const msg = try std.fmt.allocPrint(
                        self.allocator,
                        "Variant '{s}' not found in enum '{s}'",
                        .{ variant_pat.variant, enum_type.name },
                    );
                    errdefer self.allocator.free(msg);
                    try self.errors.append(self.allocator, .{ .message = msg, .loc = loc });
                    break :blk false;
                }
                break :blk true;
            },

            .Range => blk: {
                if (isIntType(expected_type) or expected_type == .Float or expected_type == .F32 or expected_type == .F64) {
                    break :blk true;
                }
                try self.addError("Range pattern is only valid for numeric types", loc);
                break :blk false;
            },
            .Or => |or_patterns| blk: {
                // All alternatives must be valid for the type
                for (or_patterns) |pat| {
                    if (!try self.checkPattern(pat, expected_type, loc)) {
                        break :blk false;
                    }
                }
                break :blk true;
            },

            .As => |as_pat| try self.checkPattern(as_pat.pattern, expected_type, loc),
        };
    }

    /// Check if patterns are exhaustive for an enum type
    pub fn checkEnumExhaustiveness(
        self: *PatternChecker,
        enum_type: Type.EnumType,
        patterns: []const *ast.Pattern,
        loc: ast.SourceLocation,
    ) !bool {
        var covered_variants = std.StringHashMap(void).init(self.allocator);
        defer covered_variants.deinit();

        var has_wildcard = false;

        for (patterns) |raw_pattern| {
            const pattern = unwrapAs(raw_pattern);
            switch (pattern.*) {
                .Wildcard, .Identifier => {
                    has_wildcard = true;
                    break;
                },
                .EnumVariant => |variant_pat| {
                    // Only marks the variant fully covered when its payload is absent or irrefutable!
                    if (variant_pat.payload == null or PatternMatcher.isIrrefutable(variant_pat.payload.?)) {
                        try covered_variants.put(variant_pat.variant, {});
                    }
                },
                .Or => |or_patterns| {
                    for (or_patterns) |raw_or_pat| {
                        const or_pat = unwrapAs(raw_or_pat);
                        if (or_pat.* == .EnumVariant) {
                            if (or_pat.EnumVariant.payload == null or PatternMatcher.isIrrefutable(or_pat.EnumVariant.payload.?)) {
                                try covered_variants.put(or_pat.EnumVariant.variant, {});
                            }
                        } else if (or_pat.* == .Wildcard or or_pat.* == .Identifier) {
                            has_wildcard = true;
                            break;
                        }
                    }
                },
                else => {},
            }
        }

        if (has_wildcard) {
            return true; // Wildcard covers all cases
        }

        // Check if all variants are covered
        for (enum_type.variants) |variant| {
            if (!covered_variants.contains(variant.name)) {
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Match is not exhaustive: missing variant '{s}'",
                    .{variant.name},
                );
                errdefer self.allocator.free(msg);
                try self.errors.append(self.allocator, .{ .message = msg, .loc = loc });
                return false;
            }
        }

        return true;
    }

    /// Check if statement patterns cover both Optional constructors (`Some` and `None`).
    pub fn checkOptionalExhaustiveness(
        self: *PatternChecker,
        patterns: []const *ast.Pattern,
        loc: ast.SourceLocation,
    ) !bool {
        var has_some = false;
        var has_none = false;
        for (patterns) |raw_pattern| {
            const pattern = unwrapAs(raw_pattern);
            switch (pattern.*) {
                .Wildcard, .Identifier => return true,
                .EnumVariant => |variant| {
                    if (std.mem.eql(u8, variant.variant, "Some")) {
                        if (variant.payload == null or PatternMatcher.isIrrefutable(variant.payload.?)) {
                            has_some = true;
                        }
                    }
                    if (std.mem.eql(u8, variant.variant, "None")) has_none = true;
                },
                .Or => |alternatives| for (alternatives) |raw_alt| {
                    const alternative = unwrapAs(raw_alt);
                    if (alternative.* == .Wildcard or alternative.* == .Identifier) return true;
                    if (alternative.* != .EnumVariant) continue;
                    if (std.mem.eql(u8, alternative.EnumVariant.variant, "Some")) {
                        if (alternative.EnumVariant.payload == null or PatternMatcher.isIrrefutable(alternative.EnumVariant.payload.?)) {
                            has_some = true;
                        }
                    }
                    if (std.mem.eql(u8, alternative.EnumVariant.variant, "None")) has_none = true;
                },
                else => {},
            }
        }
        if (has_some and has_none) return true;
        try self.addError(if (!has_some)
            "Match is not exhaustive: missing Optional variant 'Some'"
        else
            "Match is not exhaustive: missing Optional variant 'None'", loc);
        return false;
    }

    /// Check if patterns are exhaustive for a boolean type
    pub fn checkBoolExhaustiveness(
        self: *PatternChecker,
        patterns: []const *ast.Pattern,
        loc: ast.SourceLocation,
    ) !bool {
        var has_true = false;
        var has_false = false;
        var has_wildcard = false;

        for (patterns) |raw_pattern| {
            const pattern = unwrapAs(raw_pattern);
            switch (pattern.*) {
                .Wildcard, .Identifier => {
                    has_wildcard = true;
                    break;
                },
                .BoolLiteral => |val| {
                    if (val) {
                        has_true = true;
                    } else {
                        has_false = true;
                    }
                },
                .Or => |or_patterns| {
                    for (or_patterns) |raw_or_pat| {
                        const or_pat = unwrapAs(raw_or_pat);
                        if (or_pat.* == .BoolLiteral) {
                            if (or_pat.BoolLiteral) {
                                has_true = true;
                            } else {
                                has_false = true;
                            }
                        } else if (or_pat.* == .Wildcard or or_pat.* == .Identifier) {
                            has_wildcard = true;
                            break;
                        }
                    }
                },
                else => {},
            }
        }

        if (has_wildcard or (has_true and has_false)) {
            return true;
        }

        try self.addError("Match is not exhaustive: missing boolean cases", loc);
        return false;
    }

    /// Check if statement patterns cover both Result constructors.
    pub fn checkResultExhaustiveness(
        self: *PatternChecker,
        patterns: []const *ast.Pattern,
        loc: ast.SourceLocation,
    ) !bool {
        var has_ok = false;
        var has_err = false;
        for (patterns) |raw_pattern| {
            const pattern = unwrapAs(raw_pattern);
            switch (pattern.*) {
                .Wildcard, .Identifier => return true,
                .EnumVariant => |variant| {
                    if (std.mem.eql(u8, variant.variant, "Ok")) has_ok = true;
                    if (std.mem.eql(u8, variant.variant, "Err")) has_err = true;
                },
                .Or => |alternatives| for (alternatives) |raw_alt| {
                    const alternative = unwrapAs(raw_alt);
                    if (alternative.* == .Wildcard or alternative.* == .Identifier) return true;
                    if (alternative.* != .EnumVariant) continue;
                    if (std.mem.eql(u8, alternative.EnumVariant.variant, "Ok")) has_ok = true;
                    if (std.mem.eql(u8, alternative.EnumVariant.variant, "Err")) has_err = true;
                },
                else => {},
            }
        }
        if (has_ok and has_err) return true;
        try self.addError(if (!has_ok)
            "Match is not exhaustive: missing Result variant 'Ok'"
        else
            "Match is not exhaustive: missing Result variant 'Err'", loc);
        return false;
    }

    /// Check expression-form match arms. Guarded arms never contribute to
    /// total coverage because their guard can reject a value after its pattern
    /// matched.
    pub fn checkExpressionExhaustiveness(
        self: *PatternChecker,
        match_type: Type,
        arms: []const ast.MatchExprArm,
        loc: ast.SourceLocation,
    ) !bool {
        var has_true = false;
        var has_false = false;
        var has_ok = false;
        var has_err = false;
        var has_some = false;
        var has_none = false;
        var covered_variants = std.StringHashMap(void).init(self.allocator);
        defer covered_variants.deinit();

        for (arms) |arm| {
            if (arm.guard != null) continue;
            const pattern = arm.pattern;
            if (pattern.* == .Identifier) {
                const name = pattern.Identifier.name;
                if (std.mem.eql(u8, name, "_")) return true;
                if (match_type == .Optional) {
                    if (std.mem.eql(u8, name, "None") or std.mem.eql(u8, name, "null")) {
                        has_none = true;
                        continue;
                    }
                    return true;
                }
                if (match_type == .Enum) {
                    for (match_type.Enum.variants) |variant| {
                        if (std.mem.eql(u8, name, variant.name)) {
                            try covered_variants.put(name, {});
                            break;
                        }
                    } else return true;
                    continue;
                }
                return true;
            }
            if (match_type == .Bool and pattern.* == .BooleanLiteral) {
                if (pattern.BooleanLiteral.value) has_true = true else has_false = true;
                continue;
            }
            const variant_name = expressionVariantName(pattern) orelse continue;
            if (match_type == .Result) {
                if (std.mem.eql(u8, variant_name, "Ok")) has_ok = true;
                if (std.mem.eql(u8, variant_name, "Err")) has_err = true;
            } else if (match_type == .Optional) {
                if (std.mem.eql(u8, variant_name, "Some")) has_some = true;
                if (std.mem.eql(u8, variant_name, "None")) has_none = true;
            } else if (match_type == .Enum) {
                for (match_type.Enum.variants) |variant| {
                    if (std.mem.eql(u8, variant_name, variant.name)) {
                        try covered_variants.put(variant_name, {});
                        break;
                    }
                }
            }
        }

        const exhaustive = switch (match_type) {
            .Bool => has_true and has_false,
            .Result => has_ok and has_err,
            .Optional => has_some and has_none,
            .Enum => |enum_type| blk: {
                for (enum_type.variants) |variant| {
                    if (!covered_variants.contains(variant.name)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        };
        if (exhaustive) return true;
        try self.addError("Match expression is not exhaustive: add the missing case or a wildcard `_` arm", loc);
        return false;
    }

    fn expressionVariantName(pattern: *const ast.Expr) ?[]const u8 {
        return switch (pattern.*) {
            .CallExpr => |call| switch (call.callee.*) {
                .Identifier => |identifier| identifier.name,
                .MemberExpr => |member| member.member,
                else => null,
            },
            .StaticCallExpr => |call| call.method_name,
            .MemberExpr => |member| member.member,
            else => null,
        };
    }

    fn addError(self: *PatternChecker, message: []const u8, loc: ast.SourceLocation) !void {
        const msg = try self.allocator.dupe(u8, message);
        errdefer self.allocator.free(msg);
        try self.errors.append(self.allocator, .{ .message = msg, .loc = loc });
    }

    pub fn hasErrors(self: *PatternChecker) bool {
        return self.errors.items.len > 0;
    }
};

/// Utility for matching patterns against values
pub const PatternMatcher = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) PatternMatcher {
        return .{ .allocator = allocator };
    }

    /// Check if a pattern is irrefutable (always matches)
    pub fn isIrrefutable(pattern: *const ast.Pattern) bool {
        return switch (pattern.*) {
            .Wildcard, .Identifier => true,
            .Tuple => |tuple_patterns| blk: {
                for (tuple_patterns) |pat| {
                    if (!isIrrefutable(pat)) {
                        break :blk false;
                    }
                }
                break :blk true;
            },
            .Struct => |struct_pat| blk: {
                for (struct_pat.fields) |field_pat| {
                    if (!isIrrefutable(field_pat.pattern)) {
                        break :blk false;
                    }
                }
                break :blk true;
            },
            .As => |as_pat| isIrrefutable(as_pat.pattern),
            else => false,
        };
    }

    /// Check if patterns overlap (could match the same value)
    pub fn patternsOverlap(raw_p1: *const ast.Pattern, raw_p2: *const ast.Pattern) bool {
        const p1 = PatternChecker.unwrapAs(raw_p1);
        const p2 = PatternChecker.unwrapAs(raw_p2);

        // Wildcard or identifier overlaps with everything
        if (p1.* == .Wildcard or p2.* == .Wildcard) return true;
        if (p1.* == .Identifier or p2.* == .Identifier) return true;

        // Or-patterns overlap if any alternative overlaps
        if (p1.* == .Or) {
            for (p1.Or) |alt| {
                if (patternsOverlap(alt, p2)) return true;
            }
            return false;
        }
        if (p2.* == .Or) {
            for (p2.Or) |alt| {
                if (patternsOverlap(p1, alt)) return true;
            }
            return false;
        }

        // Cross-tag Range vs IntLiteral/FloatLiteral overlap!
        if (p1.* == .Range and p2.* == .IntLiteral) {
            return rangeContainsInt(p1.Range, p2.IntLiteral);
        }
        if (p2.* == .Range and p1.* == .IntLiteral) {
            return rangeContainsInt(p2.Range, p1.IntLiteral);
        }

        // Same pattern type: check specifics
        const p1_tag = @as(std.meta.Tag(ast.Pattern), p1.*);
        const p2_tag = @as(std.meta.Tag(ast.Pattern), p2.*);

        if (p1_tag != p2_tag) return false;

        return switch (p1.*) {
            .IntLiteral => |v1| v1 == p2.IntLiteral,
            .FloatLiteral => |v1| v1 == p2.FloatLiteral,
            .StringLiteral => |s1| std.mem.eql(u8, s1, p2.StringLiteral),
            .BoolLiteral => |b1| b1 == p2.BoolLiteral,
            .Range => |r1| rangesOverlap(r1, p2.Range),
            .Array => |a1| blk: {
                const a2 = p2.Array;
                if (a1.rest == null and a2.rest == null and a1.elements.len != a2.elements.len) break :blk false;
                const min_len = @min(a1.elements.len, a2.elements.len);
                for (0..min_len) |i| {
                    if (!patternsOverlap(a1.elements[i], a2.elements[i])) break :blk false;
                }
                break :blk true;
            },
            .Struct => |s1| blk: {
                if (!std.mem.eql(u8, s1.name, p2.Struct.name)) break :blk false;
                for (s1.fields) |f1| {
                    for (p2.Struct.fields) |f2| {
                        if (std.mem.eql(u8, f1.name, f2.name)) {
                            if (!patternsOverlap(f1.pattern, f2.pattern)) break :blk false;
                        }
                    }
                }
                break :blk true;
            },
            .EnumVariant => |v1| blk: {
                if (!std.mem.eql(u8, v1.variant, p2.EnumVariant.variant)) break :blk false;
                if (v1.payload) |pay1| {
                    if (p2.EnumVariant.payload) |pay2| {
                        break :blk patternsOverlap(pay1, pay2);
                    }
                }
                break :blk true;
            },
            .Tuple => |t1| blk: {
                if (t1.len != p2.Tuple.len) break :blk false;
                for (t1, p2.Tuple) |e1, e2| {
                    if (!patternsOverlap(e1, e2)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        };
    }

    fn evalIntConst(expr: *const ast.Expr) ?i128 {
        return switch (expr.*) {
            .IntegerLiteral => |lit| lit.value,
            .UnaryExpr => |u| if (u.op == .Neg) blk: {
                const v = evalIntConst(u.operand) orelse break :blk null;
                break :blk std.math.negate(v) catch null;
            } else null,
            else => null,
        };
    }

    fn rangeBounds(r: anytype) ?struct { lo: i128, hi: i128 } {
        const s = evalIntConst(r.start) orelse return null;
        const e = evalIntConst(r.end) orelse return null;
        const hi = if (r.inclusive) e else (std.math.sub(i128, e, 1) catch return null);
        if (s > hi) return null;
        return .{ .lo = s, .hi = hi };
    }

    fn rangeContainsInt(r: anytype, val: i128) bool {
        const b = rangeBounds(r) orelse return true; // conservative when non-constant bounds
        return val >= b.lo and val <= b.hi;
    }

    fn rangesOverlap(r1: anytype, r2: anytype) bool {
        const b1 = rangeBounds(r1) orelse return true;
        const b2 = rangeBounds(r2) orelse return true;
        return b1.lo <= b2.hi and b2.lo <= b1.hi;
    }
};

// =================================================================================
//                            EXHAUSTIVENESS TESTS
// =================================================================================

const dummy_loc = ast.SourceLocation{ .line = 1, .column = 1 };

fn makeBoolPattern(value: bool) ast.Pattern {
    return .{ .BoolLiteral = value };
}

test "exhaustiveness: bool with both true and false is exhaustive" {
    const allocator = std.testing.allocator;
    var checker = PatternChecker.init(allocator);
    defer checker.deinit();

    var p_true = makeBoolPattern(true);
    var p_false = makeBoolPattern(false);
    const patterns = [_]*ast.Pattern{ &p_true, &p_false };

    const ok = try checker.checkExhaustiveness(.Bool, &patterns, dummy_loc);
    try std.testing.expect(ok);
    try std.testing.expectEqual(@as(usize, 0), checker.errors.items.len);
}

test "exhaustiveness: bool with only true is non-exhaustive" {
    const allocator = std.testing.allocator;
    var checker = PatternChecker.init(allocator);
    defer checker.deinit();

    var p_true = makeBoolPattern(true);
    const patterns = [_]*ast.Pattern{&p_true};

    const ok = try checker.checkExhaustiveness(.Bool, &patterns, dummy_loc);
    try std.testing.expect(!ok);
    try std.testing.expect(checker.errors.items.len >= 1);
}

test "exhaustiveness: wildcard alone is exhaustive for any type" {
    const allocator = std.testing.allocator;
    var checker = PatternChecker.init(allocator);
    defer checker.deinit();

    var wildcard: ast.Pattern = .Wildcard;
    const patterns = [_]*ast.Pattern{&wildcard};

    try std.testing.expect(try checker.checkExhaustiveness(.Bool, &patterns, dummy_loc));
    try std.testing.expect(try checker.checkExhaustiveness(.Int, &patterns, dummy_loc));
    try std.testing.expect(try checker.checkExhaustiveness(.String, &patterns, dummy_loc));
    try std.testing.expectEqual(@as(usize, 0), checker.errors.items.len);
}

test "exhaustiveness: identifier pattern is also irrefutable" {
    const allocator = std.testing.allocator;
    var checker = PatternChecker.init(allocator);
    defer checker.deinit();

    var ident: ast.Pattern = .{ .Identifier = "x" };
    const patterns = [_]*ast.Pattern{&ident};

    try std.testing.expect(try checker.checkExhaustiveness(.Int, &patterns, dummy_loc));
}

test "exhaustiveness: int without wildcard is non-exhaustive" {
    const allocator = std.testing.allocator;
    var checker = PatternChecker.init(allocator);
    defer checker.deinit();

    var p_one: ast.Pattern = .{ .IntLiteral = 1 };
    var p_two: ast.Pattern = .{ .IntLiteral = 2 };
    const patterns = [_]*ast.Pattern{ &p_one, &p_two };

    const ok = try checker.checkExhaustiveness(.Int, &patterns, dummy_loc);
    try std.testing.expect(!ok);
    try std.testing.expect(checker.errors.items.len >= 1);
    // The diagnostic should mention the wildcard fix.
    try std.testing.expect(std.mem.indexOf(u8, checker.errors.items[0].message, "_") != null);
}

test "exhaustiveness: string with wildcard is exhaustive" {
    const allocator = std.testing.allocator;
    var checker = PatternChecker.init(allocator);
    defer checker.deinit();

    var p_a: ast.Pattern = .{ .StringLiteral = "a" };
    var w: ast.Pattern = .Wildcard;
    const patterns = [_]*ast.Pattern{ &p_a, &w };

    try std.testing.expect(try checker.checkExhaustiveness(.String, &patterns, dummy_loc));
}

test "isIrrefutable: only wildcard / identifier / nested-irrefutable" {
    var w: ast.Pattern = .Wildcard;
    var i: ast.Pattern = .{ .Identifier = "x" };
    var n: ast.Pattern = .{ .IntLiteral = 7 };

    try std.testing.expect(PatternMatcher.isIrrefutable(&w));
    try std.testing.expect(PatternMatcher.isIrrefutable(&i));
    try std.testing.expect(!PatternMatcher.isIrrefutable(&n));
}

test "checkPattern accepts fixed-width unsigned and small signed integer literals" {
    var checker = PatternChecker.init(std.testing.allocator);
    defer checker.deinit();

    var p: ast.Pattern = .{ .IntLiteral = 42 };
    try std.testing.expect(try checker.checkPattern(&p, .U8, dummy_loc));
    try std.testing.expect(try checker.checkPattern(&p, .U32, dummy_loc));
    try std.testing.expect(try checker.checkPattern(&p, .U64, dummy_loc));
    try std.testing.expect(try checker.checkPattern(&p, .I8, dummy_loc));
    try std.testing.expect(try checker.checkPattern(&p, .I16, dummy_loc));
    try std.testing.expect(!try checker.checkPattern(&p, .Bool, dummy_loc));
}

test "exhaustiveness unwraps As patterns for Bool" {
    var checker = PatternChecker.init(std.testing.allocator);
    defer checker.deinit();

    var p_true = makeBoolPattern(true);
    var p_false = makeBoolPattern(false);
    var as_true: ast.Pattern = .{ .As = .{ .identifier = "t", .pattern = &p_true } };
    var as_false: ast.Pattern = .{ .As = .{ .identifier = "f", .pattern = &p_false } };
    const patterns = [_]*ast.Pattern{ &as_true, &as_false };

    try std.testing.expect(try checker.checkExhaustiveness(.Bool, &patterns, dummy_loc));
}

test "checkPattern validates Result payload pattern type" {
    var checker = PatternChecker.init(std.testing.allocator);
    defer checker.deinit();

    const ok_t: Type = .I32;
    const err_t: Type = .String;
    const res_t: Type = .{ .Result = .{ .ok_type = &ok_t, .err_type = &err_t } };

    var bad_payload: ast.Pattern = .{ .StringLiteral = "oops" };
    var ok_pat: ast.Pattern = .{ .EnumVariant = .{ .variant = "Ok", .payload = &bad_payload } };
    try std.testing.expect(!try checker.checkPattern(&ok_pat, res_t, dummy_loc));

    var good_payload: ast.Pattern = .{ .IntLiteral = 7 };
    var ok_good: ast.Pattern = .{ .EnumVariant = .{ .variant = "Ok", .payload = &good_payload } };
    try std.testing.expect(try checker.checkPattern(&ok_good, res_t, dummy_loc));
}

test "Optional exhaustiveness and pattern validation" {
    var checker = PatternChecker.init(std.testing.allocator);
    defer checker.deinit();

    const inner_t: Type = .I32;
    const opt_t: Type = .{ .Optional = &inner_t };

    var p_val: ast.Pattern = .{ .Identifier = "x" };
    var p_some: ast.Pattern = .{ .EnumVariant = .{ .variant = "Some", .payload = &p_val } };
    var p_none: ast.Pattern = .{ .EnumVariant = .{ .variant = "None", .payload = null } };

    try std.testing.expect(try checker.checkPattern(&p_some, opt_t, dummy_loc));
    try std.testing.expect(try checker.checkPattern(&p_none, opt_t, dummy_loc));

    const both = [_]*ast.Pattern{ &p_some, &p_none };
    try std.testing.expect(try checker.checkExhaustiveness(opt_t, &both, dummy_loc));

    const only_some = [_]*ast.Pattern{&p_some};
    try std.testing.expect(!try checker.checkExhaustiveness(opt_t, &only_some, dummy_loc));
}

test "patternsOverlap checks Or, Tuple, and EnumVariant payloads" {
    var p1: ast.Pattern = .{ .IntLiteral = 1 };
    var p2: ast.Pattern = .{ .IntLiteral = 2 };
    var ok1: ast.Pattern = .{ .EnumVariant = .{ .variant = "Ok", .payload = &p1 } };
    var ok2: ast.Pattern = .{ .EnumVariant = .{ .variant = "Ok", .payload = &p2 } };
    try std.testing.expect(!PatternMatcher.patternsOverlap(&ok1, &ok2));

    var or_pat: ast.Pattern = .{ .Or = &[_]*ast.Pattern{ &p1, &p2 } };
    try std.testing.expect(PatternMatcher.patternsOverlap(&or_pat, &p2));
}

test "Optional exhaustiveness rejects refutable Some payload without wildcard" {
    var checker = PatternChecker.init(std.testing.allocator);
    defer checker.deinit();

    const inner_t: Type = .I32;
    const opt_t: Type = .{ .Optional = &inner_t };

    var p_one: ast.Pattern = .{ .IntLiteral = 1 };
    var p_some_one: ast.Pattern = .{ .EnumVariant = .{ .variant = "Some", .payload = &p_one } };
    var p_none: ast.Pattern = .{ .EnumVariant = .{ .variant = "None", .payload = null } };

    const incomplete = [_]*ast.Pattern{ &p_some_one, &p_none };
    try std.testing.expect(!try checker.checkExhaustiveness(opt_t, &incomplete, dummy_loc));
}
