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
    fn containsIrrefutableOrWildcard(pattern: *const ast.Pattern) bool {
        const inner = unwrapAs(pattern);
        return switch (inner.*) {
            .Wildcard, .Identifier => true,
            .Or => |alts| blk: {
                for (alts) |alt| {
                    if (containsIrrefutableOrWildcard(alt)) break :blk true;
                }
                break :blk false;
            },
            else => false,
        };
    }

    pub fn checkExhaustiveness(
        self: *PatternChecker,
        match_type: Type,
        patterns: []const *ast.Pattern,
        loc: ast.SourceLocation,
    ) std.mem.Allocator.Error!bool {
        // Bare wildcard or identifier (including inside `x @ _` or `Or`) is always exhaustive.
        for (patterns) |p| {
            if (containsIrrefutableOrWildcard(p)) return true;
        }

        return switch (match_type) {
            .Enum => |et| try self.checkEnumExhaustiveness(et, patterns, loc),
            .Result => |rt| try self.checkResultExhaustivenessTyped(rt.ok_type.*, rt.err_type.*, patterns, loc),
            .Optional => |opt_inner| try self.checkOptionalExhaustivenessTyped(opt_inner.*, patterns, loc),
            .Bool => try self.checkBoolExhaustiveness(patterns, loc),
            .Tuple => |tt| try self.checkTupleExhaustiveness(tt.element_types, patterns, loc),
            .I8, .I16, .I32, .I64, .U8, .U16, .U32, .U64 => try self.checkIntRangeExhaustiveness(match_type, patterns, loc),
            // For unbounded Int/I128/U128/Float/String the only way to be total is via a wildcard
            // (handled above). Anything else is non-exhaustive.
            .Int, .I128, .U128, .Float, .F32, .F64, .String => blk: {
                try self.addError(
                    "non-exhaustive patterns: add a wildcard `_` arm to match the remaining cases",
                    loc,
                );
                break :blk false;
            },
            // Structs and other composites are total if at least one arm is irrefutable for match_type.
            else => blk: {
                for (patterns) |p| {
                    if (PatternMatcher.isIrrefutableForType(p, match_type)) break :blk true;
                }
                try self.addError(
                    "non-exhaustive patterns: add a wildcard `_` arm",
                    loc,
                );
                break :blk false;
            },
        };
    }

    const IntInterval = struct {
        lo: i128,
        hi: i128,
    };

    fn intTypeBounds(t: Type) ?IntInterval {
        return switch (t) {
            .I8 => .{ .lo = std.math.minInt(i8), .hi = std.math.maxInt(i8) },
            .I16 => .{ .lo = std.math.minInt(i16), .hi = std.math.maxInt(i16) },
            .I32 => .{ .lo = std.math.minInt(i32), .hi = std.math.maxInt(i32) },
            .I64 => .{ .lo = std.math.minInt(i64), .hi = std.math.maxInt(i64) },
            .U8 => .{ .lo = 0, .hi = std.math.maxInt(u8) },
            .U16 => .{ .lo = 0, .hi = std.math.maxInt(u16) },
            .U32 => .{ .lo = 0, .hi = std.math.maxInt(u32) },
            .U64 => .{ .lo = 0, .hi = std.math.maxInt(u64) },
            else => null,
        };
    }

    fn evalConstIntExpr(expr: *const ast.Expr) ?i128 {
        return switch (expr.*) {
            .IntegerLiteral => |lit| lit.value,
            .UnaryExpr => |u| if (u.op == .Neg) blk: {
                const v = evalConstIntExpr(u.operand) orelse break :blk null;
                break :blk std.math.negate(v) catch null;
            } else null,
            else => null,
        };
    }

    fn collectIntIntervals(
        self: *PatternChecker,
        pattern: *const ast.Pattern,
        bounds: IntInterval,
        out: *std.ArrayList(IntInterval),
    ) !bool {
        const p = unwrapAs(pattern);
        switch (p.*) {
            .Wildcard, .Identifier => return true,
            .IntLiteral => |v| {
                const iv: i128 = v;
                if (iv >= bounds.lo and iv <= bounds.hi) {
                    try out.append(self.allocator, .{ .lo = iv, .hi = iv });
                }
            },
            .Range => |r| {
                const start_v = evalConstIntExpr(r.start) orelse return false;
                const end_raw = evalConstIntExpr(r.end) orelse return false;
                const end_v = if (r.inclusive) end_raw else (std.math.sub(i128, end_raw, 1) catch return false);
                if (start_v <= end_v) {
                    const lo = @max(start_v, bounds.lo);
                    const hi = @min(end_v, bounds.hi);
                    if (lo <= hi) {
                        try out.append(self.allocator, .{ .lo = lo, .hi = hi });
                    }
                }
            },
            .Or => |alts| {
                for (alts) |alt| {
                    if (try self.collectIntIntervals(alt, bounds, out)) return true;
                }
            },
            else => {},
        }
        return false;
    }

    /// Interval-union exhaustiveness check for bounded integer types (e.g. `0..=127`, `128..=255` on `u8`).
    fn checkIntRangeExhaustiveness(
        self: *PatternChecker,
        match_type: Type,
        patterns: []const *ast.Pattern,
        loc: ast.SourceLocation,
    ) !bool {
        const bounds = intTypeBounds(match_type) orelse return false;
        var intervals = std.ArrayList(IntInterval).empty;
        defer intervals.deinit(self.allocator);

        for (patterns) |pat| {
            if (try self.collectIntIntervals(pat, bounds, &intervals)) return true;
        }
        if (intervals.items.len > 0) {
            std.mem.sort(IntInterval, intervals.items, {}, struct {
                fn lt(_: void, a: IntInterval, b: IntInterval) bool {
                    if (a.lo != b.lo) return a.lo < b.lo;
                    return a.hi < b.hi;
                }
            }.lt);
            var covered_hi: i128 = bounds.lo - 1;
            var all_covered = true;
            for (intervals.items) |iv| {
                if (iv.lo > covered_hi + 1) {
                    all_covered = false;
                    break;
                }
                if (iv.hi > covered_hi) covered_hi = iv.hi;
                if (covered_hi >= bounds.hi) break;
            }
            if (all_covered and covered_hi >= bounds.hi) return true;
        }
        try self.addError(
            "non-exhaustive patterns: add a wildcard `_` arm or cover the full integer range",
            loc,
        );
        return false;
    }

    fn isWildcardLike(p: *const ast.Pattern) bool {
        const inner = unwrapAs(p);
        return inner.* == .Wildcard or inner.* == .Identifier;
    }

    fn tupleRowCoversBool(
        self: *PatternChecker,
        elem_types: []const Type,
        rows: []const []const *const ast.Pattern,
        col: usize,
    ) std.mem.Allocator.Error!bool {
        if (col >= elem_types.len) return rows.len > 0;
        // Fast path: if any row has wildcards from `col..end`, covered.
        for (rows) |row| {
            var all_wild = true;
            for (row[col..]) |cell| {
                if (!isWildcardLike(cell)) {
                    all_wild = false;
                    break;
                }
            }
            if (all_wild) return true;
        }
        const col_type = elem_types[col];
        switch (col_type) {
            .Bool => {
                for ([_]bool{ true, false }) |bval| {
                    var specialized = std.ArrayList([]const *const ast.Pattern).empty;
                    defer specialized.deinit(self.allocator);
                    for (rows) |row| {
                        const cell = unwrapAs(row[col]);
                        const matches = switch (cell.*) {
                            .Wildcard, .Identifier => true,
                            .BoolLiteral => |v| v == bval,
                            else => false,
                        };
                        if (matches) try specialized.append(self.allocator, row);
                    }
                    if (specialized.items.len == 0) return false;
                    if (!try self.tupleRowCoversBool(elem_types, specialized.items, col + 1)) return false;
                }
                return true;
            },
            .Enum => |et| {
                if (et.variants.len == 0) return true;
                for (et.variants) |variant| {
                    var specialized = std.ArrayList([]const *const ast.Pattern).empty;
                    defer specialized.deinit(self.allocator);
                    for (rows) |row| {
                        const cell = unwrapAs(row[col]);
                        const matches = switch (cell.*) {
                            .Wildcard, .Identifier => true,
                            .EnumVariant => |ev| std.mem.eql(u8, ev.variant, variant.name) and
                                (ev.payload == null or PatternMatcher.isIrrefutable(ev.payload.?)),
                            else => false,
                        };
                        if (matches) try specialized.append(self.allocator, row);
                    }
                    if (specialized.items.len == 0) return false;
                    if (!try self.tupleRowCoversBool(elem_types, specialized.items, col + 1)) return false;
                }
                return true;
            },
            .Optional => |inner_t| {
                // Check Some(_) / Some(irrefutable) and None coverage
                var some_rows = std.ArrayList([]const *const ast.Pattern).empty;
                defer some_rows.deinit(self.allocator);
                var none_rows = std.ArrayList([]const *const ast.Pattern).empty;
                defer none_rows.deinit(self.allocator);
                for (rows) |row| {
                    const cell = unwrapAs(row[col]);
                    switch (cell.*) {
                        .Wildcard, .Identifier => {
                            try some_rows.append(self.allocator, row);
                            try none_rows.append(self.allocator, row);
                        },
                        .EnumVariant => |ev| {
                            if (std.mem.eql(u8, ev.variant, "None")) {
                                try none_rows.append(self.allocator, row);
                            } else if (std.mem.eql(u8, ev.variant, "Some") and
                                (ev.payload == null or PatternMatcher.isIrrefutableForType(ev.payload.?, inner_t.*)))
                            {
                                try some_rows.append(self.allocator, row);
                            }
                        },
                        else => {},
                    }
                }
                if (some_rows.items.len == 0 or none_rows.items.len == 0) return false;
                return (try self.tupleRowCoversBool(elem_types, some_rows.items, col + 1)) and
                    (try self.tupleRowCoversBool(elem_types, none_rows.items, col + 1));
            },
            .Result => |rt| {
                var ok_rows = std.ArrayList([]const *const ast.Pattern).empty;
                defer ok_rows.deinit(self.allocator);
                var err_rows = std.ArrayList([]const *const ast.Pattern).empty;
                defer err_rows.deinit(self.allocator);
                for (rows) |row| {
                    const cell = unwrapAs(row[col]);
                    switch (cell.*) {
                        .Wildcard, .Identifier => {
                            try ok_rows.append(self.allocator, row);
                            try err_rows.append(self.allocator, row);
                        },
                        .EnumVariant => |ev| {
                            if (std.mem.eql(u8, ev.variant, "Ok") and
                                (ev.payload == null or PatternMatcher.isIrrefutableForType(ev.payload.?, rt.ok_type.*)))
                            {
                                try ok_rows.append(self.allocator, row);
                            } else if (std.mem.eql(u8, ev.variant, "Err") and
                                (ev.payload == null or PatternMatcher.isIrrefutableForType(ev.payload.?, rt.err_type.*)))
                            {
                                try err_rows.append(self.allocator, row);
                            }
                        },
                        else => {},
                    }
                }
                if (ok_rows.items.len == 0 or err_rows.items.len == 0) return false;
                return (try self.tupleRowCoversBool(elem_types, ok_rows.items, col + 1)) and
                    (try self.tupleRowCoversBool(elem_types, err_rows.items, col + 1));
            },
            else => {
                var default_rows = std.ArrayList([]const *const ast.Pattern).empty;
                defer default_rows.deinit(self.allocator);
                for (rows) |row| {
                    if (PatternMatcher.isIrrefutableForType(row[col], col_type)) {
                        try default_rows.append(self.allocator, row);
                    }
                }
                if (default_rows.items.len == 0) return false;
                return try self.tupleRowCoversBool(elem_types, default_rows.items, col + 1);
            },
        }
    }

    /// Structural Maranget matrix specialization for Tuple scrutinees.
    fn checkTupleExhaustiveness(
        self: *PatternChecker,
        elem_types: []const Type,
        patterns: []const *ast.Pattern,
        loc: ast.SourceLocation,
    ) !bool {
        const tuple_ty = Type{ .Tuple = .{ .element_types = elem_types } };
        for (patterns) |p| {
            if (PatternMatcher.isIrrefutableForType(p, tuple_ty)) return true;
        }
        var rows = std.ArrayList([]const *const ast.Pattern).empty;
        defer rows.deinit(self.allocator);
        for (patterns) |raw_p| {
            const p = unwrapAs(raw_p);
            switch (p.*) {
                .Tuple => |elems| {
                    if (elems.len == elem_types.len) try rows.append(self.allocator, elems);
                },
                .Or => |alts| {
                    for (alts) |raw_alt| {
                        const alt = unwrapAs(raw_alt);
                        if (alt.* == .Tuple and alt.Tuple.len == elem_types.len) {
                            try rows.append(self.allocator, alt.Tuple);
                        }
                    }
                },
                else => {},
            }
        }
        if (rows.items.len > 0 and try self.tupleRowCoversBool(elem_types, rows.items, 0)) {
            return true;
        }
        try self.addError("non-exhaustive tuple patterns: add a wildcard `_` arm or cover all combinations", loc);
        return false;
    }

    /// Optional exhaustiveness that also checks nested `Some(payload)` exhaustiveness.
    fn checkOptionalExhaustivenessTyped(
        self: *PatternChecker,
        inner_type: Type,
        patterns: []const *ast.Pattern,
        loc: ast.SourceLocation,
    ) std.mem.Allocator.Error!bool {
        var has_some_irrefutable = false;
        var has_none = false;
        var some_payloads = std.ArrayList(*ast.Pattern).empty;
        defer some_payloads.deinit(self.allocator);

        for (patterns) |raw_pattern| {
            const pattern = unwrapAs(raw_pattern);
            switch (pattern.*) {
                .Wildcard, .Identifier => return true,
                .EnumVariant => |variant| {
                    if (std.mem.eql(u8, variant.variant, "Some")) {
                        if (variant.payload == null or PatternMatcher.isIrrefutable(variant.payload.?)) {
                            has_some_irrefutable = true;
                        } else {
                            try some_payloads.append(self.allocator, variant.payload.?);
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
                            has_some_irrefutable = true;
                        } else {
                            try some_payloads.append(self.allocator, alternative.EnumVariant.payload.?);
                        }
                    }
                    if (std.mem.eql(u8, alternative.EnumVariant.variant, "None")) has_none = true;
                },
                else => {},
            }
        }
        var some_covered = has_some_irrefutable;
        if (!some_covered and some_payloads.items.len > 0) {
            var sub = PatternChecker.init(self.allocator);
            defer sub.deinit();
            some_covered = try sub.checkExhaustiveness(inner_type, some_payloads.items, loc);
        }
        if (some_covered and has_none) return true;
        try self.addError(if (!some_covered)
            "Match is not exhaustive: missing Optional variant 'Some' cases"
        else
            "Match is not exhaustive: missing Optional variant 'None'", loc);
        return false;
    }

    /// Result exhaustiveness that also checks nested `Ok(p)` and `Err(p)` payload exhaustiveness.
    fn checkResultExhaustivenessTyped(
        self: *PatternChecker,
        ok_type: Type,
        err_type: Type,
        patterns: []const *ast.Pattern,
        loc: ast.SourceLocation,
    ) std.mem.Allocator.Error!bool {
        var has_ok_irrefutable = false;
        var has_err_irrefutable = false;
        var ok_payloads = std.ArrayList(*ast.Pattern).empty;
        defer ok_payloads.deinit(self.allocator);
        var err_payloads = std.ArrayList(*ast.Pattern).empty;
        defer err_payloads.deinit(self.allocator);

        for (patterns) |raw_pattern| {
            const pattern = unwrapAs(raw_pattern);
            switch (pattern.*) {
                .Wildcard, .Identifier => return true,
                .EnumVariant => |variant| {
                    if (std.mem.eql(u8, variant.variant, "Ok")) {
                        if (variant.payload == null or PatternMatcher.isIrrefutable(variant.payload.?)) {
                            has_ok_irrefutable = true;
                        } else {
                            try ok_payloads.append(self.allocator, variant.payload.?);
                        }
                    } else if (std.mem.eql(u8, variant.variant, "Err")) {
                        if (variant.payload == null or PatternMatcher.isIrrefutable(variant.payload.?)) {
                            has_err_irrefutable = true;
                        } else {
                            try err_payloads.append(self.allocator, variant.payload.?);
                        }
                    }
                },
                .Or => |alternatives| for (alternatives) |raw_alt| {
                    const alternative = unwrapAs(raw_alt);
                    if (alternative.* == .Wildcard or alternative.* == .Identifier) return true;
                    if (alternative.* != .EnumVariant) continue;
                    if (std.mem.eql(u8, alternative.EnumVariant.variant, "Ok")) {
                        if (alternative.EnumVariant.payload == null or PatternMatcher.isIrrefutable(alternative.EnumVariant.payload.?)) {
                            has_ok_irrefutable = true;
                        } else {
                            try ok_payloads.append(self.allocator, alternative.EnumVariant.payload.?);
                        }
                    } else if (std.mem.eql(u8, alternative.EnumVariant.variant, "Err")) {
                        if (alternative.EnumVariant.payload == null or PatternMatcher.isIrrefutable(alternative.EnumVariant.payload.?)) {
                            has_err_irrefutable = true;
                        } else {
                            try err_payloads.append(self.allocator, alternative.EnumVariant.payload.?);
                        }
                    }
                },
                else => {},
            }
        }
        var ok_covered = has_ok_irrefutable;
        if (!ok_covered and ok_payloads.items.len > 0) {
            var sub = PatternChecker.init(self.allocator);
            defer sub.deinit();
            ok_covered = try sub.checkExhaustiveness(ok_type, ok_payloads.items, loc);
        }
        var err_covered = has_err_irrefutable;
        if (!err_covered and err_payloads.items.len > 0) {
            var sub = PatternChecker.init(self.allocator);
            defer sub.deinit();
            err_covered = try sub.checkExhaustiveness(err_type, err_payloads.items, loc);
        }
        if (ok_covered and err_covered) return true;
        try self.addError(if (!ok_covered)
            "Match is not exhaustive: missing Result variant 'Ok' cases"
        else
            "Match is not exhaustive: missing Result variant 'Err' cases", loc);
        return false;
    }

    /// Check if a pattern is valid for the given type
    pub fn checkPattern(
        self: *PatternChecker,
        pattern: *const ast.Pattern,
        expected_type: Type,
        loc: ast.SourceLocation,
    ) !bool {
        return switch (pattern.*) {
            .IntLiteral => |v| blk: {
                if (!isIntType(expected_type)) break :blk false;
                if (intTypeBounds(expected_type)) |bounds| {
                    const iv: i128 = v;
                    if (iv < bounds.lo or iv > bounds.hi) {
                        try self.addError("Integer literal pattern is out of range for target type", loc);
                        break :blk false;
                    }
                }
                break :blk true;
            },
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
                        // Check payload pattern if present, and reject missing payloads
                        // when the enum variant carries associated data.
                        if (variant_pat.payload) |payload_pat| {
                            if (variant.data_type == null) {
                                try self.addError("Variant has no payload but pattern expects one", loc);
                                break :blk false;
                            }
                            if (!try self.checkPattern(payload_pat, variant.data_type.?, loc)) {
                                break :blk false;
                            }
                        } else if (variant.data_type != null) {
                            try self.addError("Variant has a payload and requires a payload pattern", loc);
                            break :blk false;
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

            .Range => |r| blk: {
                if (isIntType(expected_type)) {
                    const start_v = evalConstIntExpr(r.start) orelse {
                        try self.addError("Range pattern start must be a constant integer", loc);
                        break :blk false;
                    };
                    const end_raw = evalConstIntExpr(r.end) orelse {
                        try self.addError("Range pattern end must be a constant integer", loc);
                        break :blk false;
                    };
                    const end_v = if (r.inclusive) end_raw else (std.math.sub(i128, end_raw, 1) catch {
                        try self.addError("Range pattern end underflows", loc);
                        break :blk false;
                    });
                    if (start_v > end_v) {
                        try self.addError("Range pattern is empty (start > end)", loc);
                        break :blk false;
                    }
                    if (intTypeBounds(expected_type)) |bounds| {
                        if (start_v < bounds.lo or end_v > bounds.hi) {
                            try self.addError("Range pattern bounds exceed target integer type", loc);
                            break :blk false;
                        }
                    }
                    break :blk true;
                }
                if (expected_type == .Float or expected_type == .F32 or expected_type == .F64) {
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

    /// Check if patterns are exhaustive for an enum type (including recursive
    /// exhaustiveness over enum variant payloads, e.g. `Variant(true)` + `Variant(false)`).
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

        // Check if all variants are covered (recursing into payload patterns when present)
        for (enum_type.variants) |variant| {
            if (covered_variants.contains(variant.name)) continue;

            if (variant.data_type) |payload_ty| {
                var variant_payloads = std.ArrayList(*ast.Pattern).empty;
                defer variant_payloads.deinit(self.allocator);
                for (patterns) |raw_p| {
                    const p = unwrapAs(raw_p);
                    if (p.* == .EnumVariant and std.mem.eql(u8, p.EnumVariant.variant, variant.name)) {
                        if (p.EnumVariant.payload) |pay| try variant_payloads.append(self.allocator, pay);
                    } else if (p.* == .Or) {
                        for (p.Or) |raw_alt| {
                            const alt = unwrapAs(raw_alt);
                            if (alt.* == .EnumVariant and std.mem.eql(u8, alt.EnumVariant.variant, variant.name)) {
                                if (alt.EnumVariant.payload) |pay| try variant_payloads.append(self.allocator, pay);
                            }
                        }
                    }
                }
                if (variant_payloads.items.len > 0) {
                    var sub = PatternChecker.init(self.allocator);
                    defer sub.deinit();
                    if (try sub.checkExhaustiveness(payload_ty, variant_payloads.items, loc)) {
                        continue;
                    }
                }
            }

            const msg = try std.fmt.allocPrint(
                self.allocator,
                "Match is not exhaustive: missing variant '{s}'",
                .{variant.name},
            );
            errdefer self.allocator.free(msg);
            try self.errors.append(self.allocator, .{ .message = msg, .loc = loc });
            return false;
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

    /// Check if statement patterns cover both Result constructors with irrefutable payloads.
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
                    const irrefutable = variant.payload == null or PatternMatcher.isIrrefutable(variant.payload.?);
                    if (irrefutable) {
                        if (std.mem.eql(u8, variant.variant, "Ok")) has_ok = true;
                        if (std.mem.eql(u8, variant.variant, "Err")) has_err = true;
                    }
                },
                .Or => |alternatives| for (alternatives) |raw_alt| {
                    const alternative = unwrapAs(raw_alt);
                    if (alternative.* == .Wildcard or alternative.* == .Identifier) return true;
                    if (alternative.* != .EnumVariant) continue;
                    const v = alternative.EnumVariant;
                    const irrefutable = v.payload == null or PatternMatcher.isIrrefutable(v.payload.?);
                    if (irrefutable) {
                        if (std.mem.eql(u8, v.variant, "Ok")) has_ok = true;
                        if (std.mem.eql(u8, v.variant, "Err")) has_err = true;
                    }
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

    fn isExprPatternIrrefutable(expr: *const ast.Expr) bool {
        return switch (expr.*) {
            .Identifier => |id| blk: {
                // Variant constructors like `None`/`Ok`/`Err` are refutable; bindings & `_` are irrefutable.
                if (std.mem.eql(u8, id.name, "None") or std.mem.eql(u8, id.name, "null") or
                    std.mem.eql(u8, id.name, "true") or std.mem.eql(u8, id.name, "false"))
                    break :blk false;
                break :blk true;
            },
            .TupleExpr => |t| blk: {
                for (t.elements) |el| {
                    if (!isExprPatternIrrefutable(el)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        };
    }

    fn callPatternPayloadsIrrefutable(pattern: *const ast.Expr) bool {
        return switch (pattern.*) {
            .CallExpr => |call| blk: {
                for (call.args) |arg| {
                    if (!isExprPatternIrrefutable(arg)) break :blk false;
                }
                break :blk true;
            },
            .StaticCallExpr => |call| blk: {
                for (call.args) |arg| {
                    if (!isExprPatternIrrefutable(arg)) break :blk false;
                }
                break :blk true;
            },
            else => true,
        };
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
                    if (std.mem.eql(u8, name, "Some")) {
                        has_some = true;
                        continue;
                    }
                    return true;
                }
                if (match_type == .Result) {
                    if (std.mem.eql(u8, name, "Ok")) {
                        has_ok = true;
                        continue;
                    }
                    if (std.mem.eql(u8, name, "Err")) {
                        has_err = true;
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
            if (!callPatternPayloadsIrrefutable(pattern)) continue;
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

    /// Type-aware irrefutability check: ensures tuple arity and struct name match `expected_type`.
    pub fn isIrrefutableForType(pattern: *const ast.Pattern, expected_type: Type) bool {
        return switch (pattern.*) {
            .Wildcard, .Identifier => true,
            .Tuple => |tuple_patterns| blk: {
                if (expected_type != .Tuple) break :blk false;
                if (tuple_patterns.len != expected_type.Tuple.element_types.len) break :blk false;
                for (tuple_patterns, expected_type.Tuple.element_types) |pat, elem_t| {
                    if (!isIrrefutableForType(pat, elem_t)) break :blk false;
                }
                break :blk true;
            },
            .Struct => |struct_pat| blk: {
                if (expected_type != .Struct) break :blk false;
                if (struct_pat.name.len > 0 and !std.mem.eql(u8, struct_pat.name, expected_type.Struct.name)) break :blk false;
                for (struct_pat.fields) |field_pat| {
                    var matched_t: ?Type = null;
                    for (expected_type.Struct.fields) |sf| {
                        if (std.mem.eql(u8, sf.name, field_pat.name)) {
                            matched_t = sf.type;
                            break;
                        }
                    }
                    const ft = matched_t orelse break :blk false;
                    if (!isIrrefutableForType(field_pat.pattern, ft)) break :blk false;
                }
                break :blk true;
            },
            .As => |as_pat| isIrrefutableForType(as_pat.pattern, expected_type),
            .Or => |alts| blk: {
                for (alts) |alt| {
                    if (isIrrefutableForType(alt, expected_type)) break :blk true;
                }
                break :blk false;
            },
            else => false,
        };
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
                // A fixed-length pattern cannot overlap with a pattern requiring
                // more prefix elements than the fixed length.
                if (a1.rest == null and a2.rest == null and a1.elements.len != a2.elements.len) break :blk false;
                if (a1.rest == null and a1.elements.len < a2.elements.len) break :blk false;
                if (a2.rest == null and a2.elements.len < a1.elements.len) break :blk false;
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

    const RangeBoundsResult = union(enum) {
        bounded: struct { lo: i128, hi: i128 },
        empty: void,
        unknown: void,
    };

    fn rangeBounds(r: anytype) RangeBoundsResult {
        const s = evalIntConst(r.start) orelse return .unknown;
        const e = evalIntConst(r.end) orelse return .unknown;
        const hi = if (r.inclusive) e else (std.math.sub(i128, e, 1) catch return .empty);
        if (s > hi) return .empty;
        return .{ .bounded = .{ .lo = s, .hi = hi } };
    }

    fn rangeContainsInt(r: anytype, val: i128) bool {
        return switch (rangeBounds(r)) {
            .empty => false,
            .unknown => true,
            .bounded => |b| val >= b.lo and val <= b.hi,
        };
    }

    fn rangesOverlap(r1: anytype, r2: anytype) bool {
        const b1 = rangeBounds(r1);
        const b2 = rangeBounds(r2);
        if (b1 == .empty or b2 == .empty) return false;
        if (b1 == .unknown or b2 == .unknown) return true;
        return b1.bounded.lo <= b2.bounded.hi and b2.bounded.lo <= b1.bounded.hi;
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
