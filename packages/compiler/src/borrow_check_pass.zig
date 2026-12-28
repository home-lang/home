const std = @import("std");
const ast = @import("ast");
const types = @import("types");
const traits = @import("traits");
const OwnershipTracker = types.OwnershipTracker;
const OwnershipState = types.OwnershipState;
const diagnostics = @import("diagnostics");
const EnhancedReporter = diagnostics.enhanced_reporter.EnhancedReporter;

/// Borrow checking compiler pass
/// Validates ownership, borrowing, and Send/Sync thread-safety rules at compile time.
pub const BorrowCheckPass = struct {
    allocator: std.mem.Allocator,
    tracker: OwnershipTracker,
    reporter: *EnhancedReporter,
    errors: std.ArrayList(BorrowError),
    /// Struct declarations in the program for structural Send/Sync derivation.
    struct_defs: std.StringHashMap(*const ast.StructDecl),
    /// Enum declarations in the program for structural Send/Sync derivation.
    enum_defs: std.StringHashMap(*const ast.EnumDecl),
    /// Declared or inferred type-name strings for variables in scope.
    var_type_names: std.StringHashMap([]const u8),
    /// Reference-variable -> borrowed base local variable name (for return-escape tracking).
    ref_origins: std.StringHashMap([]const u8),
    /// Owned synthesized type-name strings (e.g. `&mut i32` inferred from `&mut x`).
    owned_type_names: std.ArrayList([]u8),
    /// Nesting depth inside `thread_scope` / `scoped_spawn` where stack borrows are bounded.
    scoped_thread_depth: usize = 0,
    /// Real source file path registered with `EnhancedReporter` for diagnostic snippets.
    source_file: []const u8 = "source.home",

    pub const BorrowError = struct {
        kind: ErrorKind,
        location: ast.SourceLocation,
        variable: []const u8,
        additional_info: ?[]const u8 = null,

        pub const ErrorKind = enum {
            UseAfterMove,
            MultipleMutableBorrows,
            BorrowWhileMutablyBorrowed,
            MutBorrowWhileBorrowed,
            MoveWhileBorrowed,
            InvalidLifetime,
            UseAfterScopeClosed,
            /// HM2002: value whose type does not implement `Send` sent into `spawn`.
            NotSendCapture,
            /// HM2003: shared reference `&T` where `T` is not `Sync` shared across threads.
            NotSyncShare,
            /// HM2004: mutable reference `&mut T` shared across threads.
            MutBorrowAcrossThread,
            /// HM2005: stack borrow escaping into an unscoped `spawn`.
            UnscopedBorrowAcrossThread,
        };

        pub fn diagnosticCode(self: BorrowError) []const u8 {
            return codeForKind(self.kind);
        }
    };

    pub fn codeForKind(kind: BorrowError.ErrorKind) []const u8 {
        return switch (kind) {
            .UseAfterMove => "E0382",
            .MultipleMutableBorrows => "E0499",
            .BorrowWhileMutablyBorrowed => "E0502",
            .MutBorrowWhileBorrowed => "E0502",
            .MoveWhileBorrowed => "E0505",
            .InvalidLifetime => "E0621",
            .UseAfterScopeClosed => "E0597",
            .NotSendCapture => "HM2002",
            .NotSyncShare => "HM2003",
            .MutBorrowAcrossThread => "HM2004",
            .UnscopedBorrowAcrossThread => "HM2005",
        };
    }

    pub fn init(allocator: std.mem.Allocator, reporter: *EnhancedReporter) BorrowCheckPass {
        return .{
            .allocator = allocator,
            .tracker = OwnershipTracker.init(allocator),
            .reporter = reporter,
            .errors = .empty,
            .struct_defs = std.StringHashMap(*const ast.StructDecl).init(allocator),
            .enum_defs = std.StringHashMap(*const ast.EnumDecl).init(allocator),
            .var_type_names = std.StringHashMap([]const u8).init(allocator),
            .ref_origins = std.StringHashMap([]const u8).init(allocator),
            .owned_type_names = .empty,
            .scoped_thread_depth = 0,
            .source_file = "source.home",
        };
    }

    pub fn setSourceFile(self: *BorrowCheckPass, path: []const u8) void {
        self.source_file = path;
    }

    pub fn deinit(self: *BorrowCheckPass) void {
        self.tracker.deinit();
        self.struct_defs.deinit();
        self.enum_defs.deinit();
        self.var_type_names.deinit();
        self.ref_origins.deinit();
        for (self.owned_type_names.items) |s| {
            self.allocator.free(s);
        }
        self.owned_type_names.deinit(self.allocator);
        for (self.errors.items) |err| {
            if (err.additional_info) |info| {
                self.allocator.free(info);
            }
        }
        self.errors.deinit(self.allocator);
    }

    /// Run borrow check on entire program
    pub fn check(self: *BorrowCheckPass, program: *ast.Program) !bool {
        // First pass: index struct and enum definitions for structural Send/Sync derivation.
        for (program.statements) |*stmt| {
            if (stmt.* == .StructDecl) {
                try self.struct_defs.put(stmt.StructDecl.name, stmt.StructDecl);
            } else if (stmt.* == .EnumDecl) {
                try self.enum_defs.put(stmt.EnumDecl.name, stmt.EnumDecl);
            }
        }

        for (program.statements) |*stmt| {
            try self.checkStatement(stmt);
        }

        // Report all errors
        for (self.errors.items) |err| {
            try self.reportError(err);
        }

        return self.errors.items.len == 0;
    }

    fn ownTypeName(self: *BorrowCheckPass, text: []const u8) ![]const u8 {
        const copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(copy);
        try self.owned_type_names.append(self.allocator, copy);
        return copy;
    }

    fn resolvePlaceBase(expr: *const ast.Expr) ?struct { name: []const u8, loc: ast.SourceLocation } {
        var cur = expr;
        while (true) {
            switch (cur.*) {
                .Identifier => |id| return .{ .name = id.name, .loc = id.node.loc },
                .MemberExpr => |m| cur = m.object,
                .IndexExpr => |idx| cur = idx.array,
                .UnaryExpr => |u| {
                    if (u.op == .Deref) {
                        cur = u.operand;
                    } else {
                        return null;
                    }
                },
                else => return null,
            }
        }
    }

    fn inferExprTypeName(self: *BorrowCheckPass, expr: *const ast.Expr) !?[]const u8 {
        return switch (expr.*) {
            .Identifier => |id| self.var_type_names.get(id.name),
            .UnaryExpr => |un| blk: {
                const inner_opt = try self.inferExprTypeName(un.operand);
                const inner = inner_opt orelse "<unknown>";
                if (un.op == .BorrowMut) {
                    const combined = try std.fmt.allocPrint(self.allocator, "&mut {s}", .{inner});
                    defer self.allocator.free(combined);
                    break :blk try self.ownTypeName(combined);
                }
                if (un.op == .AddressOf or un.op == .Borrow) {
                    const combined = try std.fmt.allocPrint(self.allocator, "&{s}", .{inner});
                    defer self.allocator.free(combined);
                    break :blk try self.ownTypeName(combined);
                }
                break :blk inner_opt;
            },
            .StaticCallExpr => |sc| sc.type_name,
            .StructLiteral => |sl| if (sl.type_name.len > 0) sl.type_name else null,
            .TupleStructLiteral => |tsl| if (tsl.type_name.len > 0) tsl.type_name else null,
            .CallExpr => |call| blk: {
                if (call.callee.* == .MemberExpr and call.callee.MemberExpr.object.* == .Identifier) {
                    const base = call.callee.MemberExpr.object.Identifier.name;
                    if (std.mem.eql(u8, call.callee.MemberExpr.member, "new") or
                        std.mem.eql(u8, call.callee.MemberExpr.member, "init") or
                        std.mem.eql(u8, call.callee.MemberExpr.member, "from"))
                    {
                        break :blk base;
                    }
                }
                break :blk null;
            },
            .IntegerLiteral => "int",
            .FloatLiteral => "f64",
            .BooleanLiteral => "bool",
            .StringLiteral => "string",
            else => null,
        };
    }

    fn typeFromName(type_name: ?[]const u8) types.Type {
        const raw = type_name orelse return .Int;
        const tn = std.mem.trim(u8, raw, " \t\r\n");
        if (tn.len == 0) return .Int;
        if (std.mem.eql(u8, tn, "bool")) return .Bool;
        if (std.mem.eql(u8, tn, "float") or std.mem.eql(u8, tn, "f64") or std.mem.eql(u8, tn, "f32")) return .Float;
        if (std.mem.eql(u8, tn, "int") or std.mem.eql(u8, tn, "i8") or std.mem.eql(u8, tn, "i16") or
            std.mem.eql(u8, tn, "i32") or std.mem.eql(u8, tn, "i64") or std.mem.eql(u8, tn, "i128") or
            std.mem.eql(u8, tn, "u8") or std.mem.eql(u8, tn, "u16") or std.mem.eql(u8, tn, "u32") or
            std.mem.eql(u8, tn, "u64") or std.mem.eql(u8, tn, "u128") or std.mem.eql(u8, tn, "isize") or
            std.mem.eql(u8, tn, "usize") or std.mem.eql(u8, tn, "char") or std.mem.eql(u8, tn, "void"))
        {
            return .Int;
        }
        if (std.mem.eql(u8, tn, "str") or std.mem.eql(u8, tn, "string") or std.mem.eql(u8, tn, "String")) {
            return .String;
        }
        // Preserve non-Copy move semantics for structs, Vec<T>, Box<T>, HashMap, etc.
        return .{ .Struct = .{ .name = tn, .fields = &.{} } };
    }

    fn saveVarTypeNames(self: *BorrowCheckPass) !std.StringHashMap([]const u8) {
        var saved = std.StringHashMap([]const u8).init(self.allocator);
        var it = self.var_type_names.iterator();
        while (it.next()) |entry| {
            try saved.put(entry.key_ptr.*, entry.value_ptr.*);
        }
        return saved;
    }

    fn restoreVarTypeNames(self: *BorrowCheckPass, saved: *std.StringHashMap([]const u8)) void {
        self.var_type_names.clearRetainingCapacity();
        var it = saved.iterator();
        while (it.next()) |entry| {
            self.var_type_names.put(entry.key_ptr.*, entry.value_ptr.*) catch {};
        }
        saved.deinit();
    }

    /// Check a single statement
    fn checkStatement(self: *BorrowCheckPass, stmt: *const ast.Stmt) anyerror!void {
        switch (stmt.*) {
            .StructDecl => |struct_decl| {
                try self.struct_defs.put(struct_decl.name, struct_decl);
            },
            .EnumDecl => |enum_decl| {
                try self.enum_defs.put(enum_decl.name, enum_decl);
            },
            .FnDecl => |func_decl| {
                try self.checkFunction(func_decl);
            },
            .LetDecl => |let_decl| {
                if (let_decl.value) |val| {
                    try self.checkExpression(val);
                    // Track reference origins for return-escape checking (`let r = &local`, `let r2 = r`).
                    if (val.* == .UnaryExpr and
                        (val.UnaryExpr.op == .Borrow or val.UnaryExpr.op == .BorrowMut or val.UnaryExpr.op == .AddressOf))
                    {
                        if (resolvePlaceBase(val.UnaryExpr.operand)) |base| {
                            try self.ref_origins.put(let_decl.name, base.name);
                        }
                    } else if (val.* == .Identifier) {
                        const rhs_name = val.Identifier.name;
                        if (self.ref_origins.get(rhs_name)) |orig| {
                            try self.ref_origins.put(let_decl.name, orig);
                        } else {
                            _ = self.ref_origins.remove(let_decl.name);
                        }
                        self.tracker.move(rhs_name, val.Identifier.node.loc) catch |err| {
                            try self.handleBorrowError(err, rhs_name, val.Identifier.node.loc);
                        };
                    } else {
                        _ = self.ref_origins.remove(let_decl.name);
                    }
                }
                const declared_or_inferred: ?[]const u8 = if (let_decl.type_name) |tn|
                    tn
                else if (let_decl.value) |val|
                    try self.inferExprTypeName(val)
                else
                    null;

                if (declared_or_inferred) |tn| {
                    try self.var_type_names.put(let_decl.name, tn);
                } else {
                    _ = self.var_type_names.remove(let_decl.name);
                }

                // Derive the ownership type from declared OR inferred type_name so
                // structs, Vec, Box, and unannotated strings keep non-Copy move semantics.
                const owner_type = typeFromName(declared_or_inferred);
                try self.tracker.define(let_decl.name, owner_type, let_decl.node.loc);
            },
            .ExprStmt => |expr| {
                switch (expr.*) {
                    .AssignmentExpr => |assign| {
                        try self.checkExpression(assign.target);
                        try self.checkExpression(assign.value);
                        if (assign.value.* == .Identifier) {
                            const rhs_name = assign.value.Identifier.name;
                            self.tracker.move(rhs_name, assign.value.Identifier.node.loc) catch |err| {
                                try self.handleBorrowError(err, rhs_name, assign.value.Identifier.node.loc);
                            };
                        }
                    },
                    else => {
                        try self.checkExpression(expr);
                    },
                }
            },
            .ReturnStmt => |ret_stmt| {
                if (ret_stmt.value) |val| {
                    try self.checkExpression(val);
                    // Reject returning a borrow of a local variable (`return &local`,
                    // `return &local.field`, or `let r = &local; return r;`).
                    var escaped_local: ?[]const u8 = null;
                    if (val.* == .UnaryExpr and
                        (val.UnaryExpr.op == .Borrow or val.UnaryExpr.op == .BorrowMut or val.UnaryExpr.op == .AddressOf))
                    {
                        if (resolvePlaceBase(val.UnaryExpr.operand)) |base| {
                            escaped_local = base.name;
                        }
                    } else if (val.* == .Identifier) {
                        if (self.ref_origins.get(val.Identifier.name)) |orig| {
                            escaped_local = orig;
                        }
                    }
                    if (escaped_local) |target_name| {
                        if (self.tracker.variables.get(target_name)) |info| {
                            if (info.scope_depth > 0) {
                                try self.errors.append(self.allocator, .{
                                    .kind = .UseAfterScopeClosed,
                                    .location = ret_stmt.node.loc,
                                    .variable = target_name,
                                });
                            }
                        }
                    }
                }
            },
            .IfStmt => |if_stmt| {
                try self.checkExpression(if_stmt.condition);
                var pre_snap = try self.tracker.snapshotStates();
                defer pre_snap.deinit();

                self.tracker.enterScope();
                var saved_then = try self.saveVarTypeNames();
                defer self.restoreVarTypeNames(&saved_then);
                try self.checkBlock(if_stmt.then_block);
                self.tracker.exitScope();

                var then_snap = try self.tracker.snapshotStates();
                defer then_snap.deinit();

                if (if_stmt.else_block) |else_block| {
                    // Restore pre-branch ownership state so mutually exclusive branches
                    // do not trigger false-positive UseAfterMove across `then` and `else`.
                    self.tracker.restoreStates(&pre_snap);
                    self.tracker.enterScope();
                    var saved_else = try self.saveVarTypeNames();
                    defer self.restoreVarTypeNames(&saved_else);
                    try self.checkBlock(else_block);
                    self.tracker.exitScope();
                    // Any value moved in either branch is conservatively moved after merge.
                    self.tracker.joinMovedFrom(&then_snap);
                }
            },
            .IfLetStmt => |if_let| {
                try self.checkExpression(if_let.value);
                var pre_snap = try self.tracker.snapshotStates();
                defer pre_snap.deinit();

                self.tracker.enterScope();
                var saved_then = try self.saveVarTypeNames();
                defer self.restoreVarTypeNames(&saved_then);
                if (if_let.binding) |bname| {
                    try self.tracker.define(bname, .Unknown, if_let.node.loc);
                }
                try self.checkBlock(if_let.then_block);
                self.tracker.exitScope();

                var then_snap = try self.tracker.snapshotStates();
                defer then_snap.deinit();

                if (if_let.else_block) |else_block| {
                    self.tracker.restoreStates(&pre_snap);
                    self.tracker.enterScope();
                    var saved_else = try self.saveVarTypeNames();
                    defer self.restoreVarTypeNames(&saved_else);
                    try self.checkBlock(else_block);
                    self.tracker.exitScope();
                    self.tracker.joinMovedFrom(&then_snap);
                }
            },
            .WhileStmt => |while_stmt| {
                try self.checkExpression(while_stmt.condition);
                // Two-iteration loop fixpoint: catches use-after-move across loop back-edges.
                var iter: usize = 0;
                while (iter < 2) : (iter += 1) {
                    const prev_err_count = self.errors.items.len;
                    self.tracker.enterScope();
                    var saved_while = try self.saveVarTypeNames();
                    defer self.restoreVarTypeNames(&saved_while);
                    try self.checkBlock(while_stmt.body);
                    self.tracker.exitScope();
                    if (self.errors.items.len > prev_err_count) break;
                }
            },
            .DoWhileStmt => |do_while| {
                var iter: usize = 0;
                while (iter < 2) : (iter += 1) {
                    const prev_err_count = self.errors.items.len;
                    self.tracker.enterScope();
                    var saved_dw = try self.saveVarTypeNames();
                    defer self.restoreVarTypeNames(&saved_dw);
                    try self.checkBlock(do_while.body);
                    try self.checkExpression(do_while.condition);
                    self.tracker.exitScope();
                    if (self.errors.items.len > prev_err_count) break;
                }
            },
            .ForStmt => |for_stmt| {
                try self.checkExpression(for_stmt.iterable);
                var iter: usize = 0;
                while (iter < 2) : (iter += 1) {
                    const prev_err_count = self.errors.items.len;
                    self.tracker.enterScope();
                    var saved_for = try self.saveVarTypeNames();
                    defer self.restoreVarTypeNames(&saved_for);
                    if (for_stmt.index) |idx_name| {
                        try self.tracker.define(idx_name, .Int, for_stmt.node.loc);
                    }
                    try self.tracker.define(for_stmt.iterator, .Unknown, for_stmt.node.loc);
                    try self.checkBlock(for_stmt.body);
                    self.tracker.exitScope();
                    if (self.errors.items.len > prev_err_count) break;
                }
            },
            .ImplDecl => |impl_decl| {
                for (impl_decl.methods) |method| {
                    try self.checkFunction(method);
                }
            },
            .ExtendDecl => |ext_decl| {
                for (ext_decl.methods) |method| {
                    try self.checkFunction(method);
                }
            },
            .MatchStmt => |match_stmt| {
                try self.checkExpression(match_stmt.value);
                var pre_snap = try self.tracker.snapshotStates();
                defer pre_snap.deinit();
                var merged = try self.tracker.snapshotStates();
                defer merged.deinit();
                for (match_stmt.arms) |arm| {
                    self.tracker.restoreStates(&pre_snap);
                    self.tracker.enterScope();
                    var saved_arm = try self.saveVarTypeNames();
                    defer self.restoreVarTypeNames(&saved_arm);
                    if (arm.guard) |g| try self.checkExpression(g);
                    try self.checkExpression(arm.body);
                    self.tracker.exitScope();
                    var arm_snap = try self.tracker.snapshotStates();
                    defer arm_snap.deinit();
                    var ait = arm_snap.states.iterator();
                    while (ait.next()) |e| {
                        if (e.value_ptr.state == .Moved) {
                            if (merged.states.getPtr(e.key_ptr.*)) |mp| mp.state = .Moved;
                        }
                    }
                }
                self.tracker.restoreStates(&merged);
            },
            .SwitchStmt => |switch_stmt| {
                try self.checkExpression(switch_stmt.value);
                var pre_snap = try self.tracker.snapshotStates();
                defer pre_snap.deinit();
                var merged = try self.tracker.snapshotStates();
                defer merged.deinit();
                for (switch_stmt.cases) |case_clause| {
                    self.tracker.restoreStates(&pre_snap);
                    self.tracker.enterScope();
                    var saved_case = try self.saveVarTypeNames();
                    defer self.restoreVarTypeNames(&saved_case);
                    for (case_clause.patterns) |pat_expr| try self.checkExpression(pat_expr);
                    for (case_clause.body) |*s| try self.checkStatement(s);
                    self.tracker.exitScope();
                    var case_snap = try self.tracker.snapshotStates();
                    defer case_snap.deinit();
                    var cit = case_snap.states.iterator();
                    while (cit.next()) |e| {
                        if (e.value_ptr.state == .Moved) {
                            if (merged.states.getPtr(e.key_ptr.*)) |mp| mp.state = .Moved;
                        }
                    }
                }
                self.tracker.restoreStates(&merged);
            },
            .TryStmt => |try_stmt| {
                var pre_snap = try self.tracker.snapshotStates();
                defer pre_snap.deinit();
                self.tracker.enterScope();
                var saved_try = try self.saveVarTypeNames();
                defer self.restoreVarTypeNames(&saved_try);
                try self.checkBlock(try_stmt.try_block);
                self.tracker.exitScope();
                var merged = try self.tracker.snapshotStates();
                defer merged.deinit();
                for (try_stmt.catch_clauses) |cc| {
                    self.tracker.restoreStates(&pre_snap);
                    self.tracker.enterScope();
                    var saved_c = try self.saveVarTypeNames();
                    defer self.restoreVarTypeNames(&saved_c);
                    if (cc.error_name) |ename| {
                        try self.tracker.define(ename, .Unknown, cc.node.loc);
                    }
                    try self.checkBlock(cc.body);
                    self.tracker.exitScope();
                    self.tracker.joinMovedFrom(&merged);
                }
                if (try_stmt.finally_block) |fin| {
                    self.tracker.enterScope();
                    var saved_f = try self.saveVarTypeNames();
                    defer self.restoreVarTypeNames(&saved_f);
                    try self.checkBlock(fin);
                    self.tracker.exitScope();
                }
            },
            .DeferStmt => |defer_stmt| {
                try self.checkExpression(defer_stmt.body);
            },
            .AssertStmt => |assert_stmt| {
                try self.checkExpression(assert_stmt.condition);
                if (assert_stmt.message) |m| try self.checkExpression(m);
            },
            .BlockStmt => |block| {
                self.tracker.enterScope();
                var saved_blk = try self.saveVarTypeNames();
                defer self.restoreVarTypeNames(&saved_blk);
                try self.checkBlock(block);
                self.tracker.exitScope();
            },
            else => {},
        }
    }

    /// Check function body
    fn checkFunction(self: *BorrowCheckPass, func: *ast.FnDecl) anyerror!void {
        // Clear per-function flow facts so stale Moved/Borrowed state never leaks across functions.
        self.tracker.clearFlowFacts();
        self.ref_origins.clearRetainingCapacity();
        defer {
            self.tracker.clearFlowFacts();
            self.ref_origins.clearRetainingCapacity();
        }
        self.tracker.enterScope();
        var saved_types = std.StringHashMap([]const u8).init(self.allocator);
        defer saved_types.deinit();
        var it = self.var_type_names.iterator();
        while (it.next()) |entry| {
            try saved_types.put(entry.key_ptr.*, entry.value_ptr.*);
        }
        defer {
            self.var_type_names.clearRetainingCapacity();
            var sit = saved_types.iterator();
            while (sit.next()) |entry| {
                self.var_type_names.put(entry.key_ptr.*, entry.value_ptr.*) catch {};
            }
        }

        // Register parameters — preserve full type_name for Send/Sync and move checks.
        for (func.params) |param| {
            if (param.type_name.len > 0) {
                try self.var_type_names.put(param.name, param.type_name);
            }
            const param_type = typeFromName(if (param.type_name.len > 0) param.type_name else null);
            try self.tracker.define(param.name, param_type, param.loc);
        }

        try self.checkBlock(func.body);
        self.tracker.exitScope();
    }

    /// Check block of statements
    fn checkBlock(self: *BorrowCheckPass, block: *const ast.BlockStmt) anyerror!void {
        for (block.statements) |stmt| {
            try self.checkStatement(&stmt);
        }
    }

    fn isUnscopedSpawnName(name: []const u8) bool {
        return std.mem.eql(u8, name, "spawn") or std.mem.eql(u8, name, "thread_spawn");
    }

    fn isScopedSpawnName(name: []const u8) bool {
        return std.mem.eql(u8, name, "scoped_spawn");
    }

    fn isThreadScopeCall(call: *const ast.CallExpr) bool {
        return switch (call.callee.*) {
            .Identifier => |id| std.mem.eql(u8, id.name, "thread_scope"),
            .MemberExpr => |m| blk: {
                if (!std.mem.eql(u8, m.member, "scope") and !std.mem.eql(u8, m.member, "thread_scope")) {
                    break :blk false;
                }
                // Only recognize stdlib `thread.scope(...)` / `std.thread.scope(...)`,
                // not arbitrary user `obj.scope(...)` methods.
                break :blk switch (m.object.*) {
                    .Identifier => |obj_id| std.mem.eql(u8, obj_id.name, "thread") or std.mem.eql(u8, obj_id.name, "Thread"),
                    .MemberExpr => |outer| std.mem.eql(u8, outer.member, "thread") and
                        outer.object.* == .Identifier and std.mem.eql(u8, outer.object.Identifier.name, "std"),
                    else => false,
                };
            },
            else => false,
        };
    }

    /// Validate a single value or reference crossing into a spawned thread.
    fn checkThreadTransferType(
        self: *BorrowCheckPass,
        var_name: []const u8,
        type_name: []const u8,
        loc: ast.SourceLocation,
        is_scoped: bool,
    ) !void {
        const trimmed = std.mem.trim(u8, type_name, " \t\r\n");
        if (trimmed.len == 0) {
            try self.errors.append(self.allocator, .{
                .kind = .NotSendCapture,
                .location = loc,
                .variable = var_name,
                .additional_info = try self.allocator.dupe(u8, "<unknown>"),
            });
            return;
        }

        // Rule 1: `&mut T` cannot be shared across threads (mutable aliasing / data race).
        if (std.mem.startsWith(u8, trimmed, "&mut ")) {
            try self.errors.append(self.allocator, .{
                .kind = .MutBorrowAcrossThread,
                .location = loc,
                .variable = var_name,
                .additional_info = try self.allocator.dupe(u8, trimmed),
            });
            return;
        }

        // Rule 2: shared reference `&T` requires `T: Sync` AND a scoped thread boundary.
        if (trimmed[0] == '&') {
            const inner = std.mem.trim(u8, trimmed[1..], " \t\r\n");
            if (!traits.auto_traits.isSyncWithEnums(inner, &self.struct_defs, &self.enum_defs)) {
                try self.errors.append(self.allocator, .{
                    .kind = .NotSyncShare,
                    .location = loc,
                    .variable = var_name,
                    .additional_info = try self.allocator.dupe(u8, trimmed),
                });
                return;
            }
            if (!is_scoped and self.scoped_thread_depth == 0) {
                try self.errors.append(self.allocator, .{
                    .kind = .UnscopedBorrowAcrossThread,
                    .location = loc,
                    .variable = var_name,
                    .additional_info = try self.allocator.dupe(u8, trimmed),
                });
            }
            return;
        }

        // Rule 3: owned/captured value must implement `Send`.
        if (!traits.auto_traits.isSendWithEnums(trimmed, &self.struct_defs, &self.enum_defs)) {
            try self.errors.append(self.allocator, .{
                .kind = .NotSendCapture,
                .location = loc,
                .variable = var_name,
                .additional_info = try self.allocator.dupe(u8, trimmed),
            });
        }
    }

    /// Check all expressions and captured variables inside a spawned closure body.
    fn checkSpawnClosureBody(
        self: *BorrowCheckPass,
        expr: *const ast.Expr,
        local_params: *const std.StringHashMap(void),
        checked_vars: *std.StringHashMap(void),
        is_scoped: bool,
    ) anyerror!void {
        switch (expr.*) {
            .Identifier => |id| {
                if (local_params.contains(id.name)) return;
                if (checked_vars.contains(id.name)) return;
                if (self.var_type_names.get(id.name)) |tn| {
                    try checked_vars.put(id.name, {});
                    try self.checkThreadTransferType(id.name, tn, id.node.loc, is_scoped);
                } else if (self.tracker.variables.contains(id.name)) {
                    // Fail closed when a local variable with unknown type crosses into a spawn.
                    try checked_vars.put(id.name, {});
                    try self.checkThreadTransferType(id.name, "<unknown>", id.node.loc, is_scoped);
                }
            },
            .UnaryExpr => |un| {
                if (un.op == .BorrowMut) {
                    if (resolvePlaceBase(un.operand)) |base| {
                        if (!local_params.contains(base.name)) {
                            try checked_vars.put(base.name, {});
                            const inner = self.var_type_names.get(base.name) orelse "<unknown>";
                            const mut_ty = try std.fmt.allocPrint(self.allocator, "&mut {s}", .{inner});
                            defer self.allocator.free(mut_ty);
                            try self.checkThreadTransferType(base.name, mut_ty, un.node.loc, is_scoped);
                            return;
                        }
                    }
                }
                if (un.op == .AddressOf or un.op == .Borrow) {
                    if (resolvePlaceBase(un.operand)) |base| {
                        if (!local_params.contains(base.name)) {
                            try checked_vars.put(base.name, {});
                            const inner = self.var_type_names.get(base.name) orelse "<unknown>";
                            const ref_ty = try std.fmt.allocPrint(self.allocator, "&{s}", .{inner});
                            defer self.allocator.free(ref_ty);
                            try self.checkThreadTransferType(base.name, ref_ty, un.node.loc, is_scoped);
                            return;
                        }
                    }
                }
                try self.checkSpawnClosureBody(un.operand, local_params, checked_vars, is_scoped);
            },
            .BinaryExpr => |bin| {
                try self.checkSpawnClosureBody(bin.left, local_params, checked_vars, is_scoped);
                try self.checkSpawnClosureBody(bin.right, local_params, checked_vars, is_scoped);
            },
            .AssignmentExpr => |assign| {
                try self.checkSpawnClosureBody(assign.target, local_params, checked_vars, is_scoped);
                try self.checkSpawnClosureBody(assign.value, local_params, checked_vars, is_scoped);
            },
            .CallExpr => |call| {
                try self.checkSpawnClosureBody(call.callee, local_params, checked_vars, is_scoped);
                for (call.args) |arg| {
                    try self.checkSpawnClosureBody(arg, local_params, checked_vars, is_scoped);
                }
            },
            .MemberExpr => |member| {
                try self.checkSpawnClosureBody(member.object, local_params, checked_vars, is_scoped);
            },
            .IndexExpr => |index| {
                try self.checkSpawnClosureBody(index.array, local_params, checked_vars, is_scoped);
                try self.checkSpawnClosureBody(index.index, local_params, checked_vars, is_scoped);
            },
            .BlockExpr => |blk| {
                try self.checkSpawnClosureBlock(blk.statements, local_params, checked_vars, is_scoped);
            },
            .ArrayLiteral => |arr| {
                for (arr.elements) |elem| {
                    try self.checkSpawnClosureBody(elem, local_params, checked_vars, is_scoped);
                }
            },
            .TupleExpr => |tup| {
                for (tup.elements) |elem| {
                    try self.checkSpawnClosureBody(elem, local_params, checked_vars, is_scoped);
                }
            },
            .StructLiteral => |sl| {
                for (sl.fields) |field| {
                    try self.checkSpawnClosureBody(field.value, local_params, checked_vars, is_scoped);
                }
            },
            .IfExpr => |ie| {
                try self.checkSpawnClosureBody(ie.condition, local_params, checked_vars, is_scoped);
                try self.checkSpawnClosureBody(ie.then_branch, local_params, checked_vars, is_scoped);
                try self.checkSpawnClosureBody(ie.else_branch, local_params, checked_vars, is_scoped);
            },
            .MatchExpr => |me| {
                try self.checkSpawnClosureBody(me.value, local_params, checked_vars, is_scoped);
                for (me.arms) |arm| {
                    if (arm.guard) |g| try self.checkSpawnClosureBody(g, local_params, checked_vars, is_scoped);
                    try self.checkSpawnClosureBody(arm.body, local_params, checked_vars, is_scoped);
                }
            },
            .ClosureExpr => |nested| {
                switch (nested.body) {
                    .Expression => |e| try self.checkSpawnClosureBody(e, local_params, checked_vars, is_scoped),
                    .Block => |b| try self.checkSpawnClosureBlock(b.statements, local_params, checked_vars, is_scoped),
                }
            },
            else => {},
        }
    }

    fn checkSpawnClosureBlock(
        self: *BorrowCheckPass,
        stmts: []const ast.Stmt,
        local_params: *const std.StringHashMap(void),
        checked_vars: *std.StringHashMap(void),
        is_scoped: bool,
    ) anyerror!void {
        for (stmts) |stmt| {
            switch (stmt) {
                .LetDecl => |ld| {
                    if (ld.value) |v| try self.checkSpawnClosureBody(v, local_params, checked_vars, is_scoped);
                },
                .ExprStmt => |e| try self.checkSpawnClosureBody(e, local_params, checked_vars, is_scoped),
                .ReturnStmt => |r| {
                    if (r.value) |v| try self.checkSpawnClosureBody(v, local_params, checked_vars, is_scoped);
                },
                .IfStmt => |i| {
                    try self.checkSpawnClosureBody(i.condition, local_params, checked_vars, is_scoped);
                    try self.checkSpawnClosureBlock(i.then_block.statements, local_params, checked_vars, is_scoped);
                    if (i.else_block) |eb| try self.checkSpawnClosureBlock(eb.statements, local_params, checked_vars, is_scoped);
                },
                .WhileStmt => |w| {
                    try self.checkSpawnClosureBody(w.condition, local_params, checked_vars, is_scoped);
                    try self.checkSpawnClosureBlock(w.body.statements, local_params, checked_vars, is_scoped);
                },
                .ForStmt => |f| {
                    try self.checkSpawnClosureBody(f.iterable, local_params, checked_vars, is_scoped);
                    try self.checkSpawnClosureBlock(f.body.statements, local_params, checked_vars, is_scoped);
                },
                .BlockStmt => |b| try self.checkSpawnClosureBlock(b.statements, local_params, checked_vars, is_scoped),
                else => {},
            }
        }
    }

    fn checkSpawnCall(self: *BorrowCheckPass, call: *const ast.CallExpr, is_scoped: bool) anyerror!void {
        for (call.args) |arg| {
            try self.checkSpawnArg(arg, is_scoped);
        }
    }

    fn checkSpawnArg(self: *BorrowCheckPass, arg: *const ast.Expr, is_scoped: bool) anyerror!void {
        switch (arg.*) {
                .ClosureExpr => |closure| {
                    var local_params = std.StringHashMap(void).init(self.allocator);
                    defer local_params.deinit();
                    for (closure.params) |p| try local_params.put(p.name, {});

                    var checked_vars = std.StringHashMap(void).init(self.allocator);
                    defer checked_vars.deinit();

                    // Check explicit captures first.
                    for (closure.captures) |cap| {
                        try checked_vars.put(cap.name, {});
                        if (self.var_type_names.get(cap.name)) |tn| {
                            switch (cap.mode) {
                                .ByMutRef => {
                                    const mut_ty = try std.fmt.allocPrint(self.allocator, "&mut {s}", .{tn});
                                    defer self.allocator.free(mut_ty);
                                    try self.checkThreadTransferType(cap.name, mut_ty, cap.source_location, is_scoped);
                                },
                                .ByRef => {
                                    const ref_ty = try std.fmt.allocPrint(self.allocator, "&{s}", .{tn});
                                    defer self.allocator.free(ref_ty);
                                    try self.checkThreadTransferType(cap.name, ref_ty, cap.source_location, is_scoped);
                                },
                                .ByValue, .ByMove => {
                                    try self.checkThreadTransferType(cap.name, tn, cap.source_location, is_scoped);
                                },
                            }
                        }
                    }

                    // Walk body to catch implicit captures and `&mut`/`&` borrows across threads.
                    switch (closure.body) {
                        .Expression => |e| try self.checkSpawnClosureBody(e, &local_params, &checked_vars, is_scoped),
                        .Block => |b| try self.checkSpawnClosureBlock(b.statements, &local_params, &checked_vars, is_scoped),
                    }
                },
                .UnaryExpr => |un| {
                    if (un.op == .BorrowMut) {
                        const name = if (un.operand.* == .Identifier) un.operand.Identifier.name else "<expr>";
                        const inner = (try self.inferExprTypeName(un.operand)) orelse "int";
                        const mut_ty = try std.fmt.allocPrint(self.allocator, "&mut {s}", .{inner});
                        defer self.allocator.free(mut_ty);
                        try self.checkThreadTransferType(name, mut_ty, un.node.loc, is_scoped);
                    } else if (un.op == .AddressOf or un.op == .Borrow) {
                        const name = if (un.operand.* == .Identifier) un.operand.Identifier.name else "<expr>";
                        const inner = (try self.inferExprTypeName(un.operand)) orelse "int";
                        const ref_ty = try std.fmt.allocPrint(self.allocator, "&{s}", .{inner});
                        defer self.allocator.free(ref_ty);
                        try self.checkThreadTransferType(name, ref_ty, un.node.loc, is_scoped);
                    }
                },
                .Identifier => |id| {
                    if (self.var_type_names.get(id.name)) |tn| {
                        try self.checkThreadTransferType(id.name, tn, id.node.loc, is_scoped);
                    }
                },
                .BlockExpr => |blk| {
                    var local_params = std.StringHashMap(void).init(self.allocator);
                    defer local_params.deinit();
                    var checked_vars = std.StringHashMap(void).init(self.allocator);
                    defer checked_vars.deinit();
                    try self.checkSpawnClosureBlock(blk.statements, &local_params, &checked_vars, is_scoped);
                },
                .CallExpr => |inner_call| {
                    for (inner_call.args) |inner_arg| {
                        try self.checkSpawnArg(inner_arg, is_scoped);
                    }
                },
                else => {},
            }
    }

    /// Check expression for borrow and thread-safety violations
    fn checkExpression(self: *BorrowCheckPass, expr: *ast.Expr) anyerror!void {
        switch (expr.*) {
            .Identifier => |id| {
                if (self.tracker.variables.get(id.name)) |info| {
                    if (info.state == .Moved) {
                        try self.errors.append(self.allocator, .{
                            .kind = .UseAfterMove,
                            .location = id.node.loc,
                            .variable = id.name,
                        });
                    }
                }
            },
            .UnaryExpr => |un| {
                if (un.op == .AddressOf or un.op == .Borrow) {
                    if (resolvePlaceBase(un.operand)) |base| {
                        self.tracker.borrow(base.name, false, base.loc) catch |err| {
                            try self.handleBorrowError(err, base.name, base.loc);
                        };
                    } else {
                        try self.checkExpression(un.operand);
                    }
                } else if (un.op == .BorrowMut) {
                    if (resolvePlaceBase(un.operand)) |base| {
                        self.tracker.borrow(base.name, true, base.loc) catch |err| {
                            try self.handleBorrowError(err, base.name, base.loc);
                        };
                    } else {
                        try self.checkExpression(un.operand);
                    }
                } else {
                    try self.checkExpression(un.operand);
                }
            },
            .AssignmentExpr => |assign| {
                try self.checkExpression(assign.target);
                try self.checkExpression(assign.value);
                if (assign.value.* == .Identifier) {
                    const rhs_name = assign.value.Identifier.name;
                    self.tracker.move(rhs_name, assign.value.Identifier.node.loc) catch |err| {
                        try self.handleBorrowError(err, rhs_name, assign.value.Identifier.node.loc);
                    };
                }
            },
            .BinaryExpr => |bin| {
                try self.checkExpression(bin.left);
                try self.checkExpression(bin.right);
            },
            .ClosureExpr => |closure| {
                switch (closure.body) {
                    .Expression => |e| try self.checkExpression(e),
                    .Block => |b| try self.checkBlock(b),
                }
            },
            .SpawnExpr => |sp| {
                try self.checkSpawnArg(sp.expression, false);
                try self.checkExpression(sp.expression);
            },
            .CallExpr => |call| {
                try self.checkExpression(call.callee);

                if (isThreadScopeCall(call)) {
                    self.scoped_thread_depth += 1;
                    defer self.scoped_thread_depth -= 1;
                    for (call.args) |arg| {
                        try self.checkExpression(arg);
                    }
                    return;
                }

                const callee_name: ?[]const u8 = switch (call.callee.*) {
                    .Identifier => |id| id.name,
                    .MemberExpr => |m| m.member,
                    else => null,
                };

                if (callee_name) |name| {
                    if (isUnscopedSpawnName(name) or isScopedSpawnName(name)) {
                        try self.checkSpawnCall(call, isScopedSpawnName(name));
                        for (call.args) |arg| {
                            try self.checkExpression(arg);
                        }
                        return;
                    }
                }

                for (call.args) |arg| {
                    try self.checkExpression(arg);

                    if (arg.* == .Identifier) {
                        const var_name = arg.Identifier.name;
                        self.tracker.move(var_name, arg.Identifier.node.loc) catch |err| {
                            try self.handleBorrowError(err, var_name, arg.Identifier.node.loc);
                        };
                    }
                }
            },
            .StaticCallExpr => |sc| {
                for (sc.args) |arg| try self.checkExpression(arg);
            },
            .MemberExpr => |member| {
                try self.checkExpression(member.object);
            },
            .IndexExpr => |index| {
                try self.checkExpression(index.array);
                try self.checkExpression(index.index);
            },
            .ArrayLiteral => |arr| {
                for (arr.elements) |elem| {
                    try self.checkExpression(elem);
                }
            },
            .TupleExpr => |tup| {
                for (tup.elements) |elem| try self.checkExpression(elem);
            },
            .StructLiteral => |sl| {
                for (sl.fields) |f| try self.checkExpression(f.value);
            },
            .TupleStructLiteral => |tsl| {
                for (tsl.values) |v| try self.checkExpression(v);
            },
            .MapLiteral => |ml| {
                for (ml.entries) |e| {
                    try self.checkExpression(e.key);
                    try self.checkExpression(e.value);
                }
            },
            .IfExpr => |ie| {
                try self.checkExpression(ie.condition);
                var pre = try self.tracker.snapshotStates();
                defer pre.deinit();
                try self.checkExpression(ie.then_branch);
                var then_snap = try self.tracker.snapshotStates();
                defer then_snap.deinit();
                self.tracker.restoreStates(&pre);
                try self.checkExpression(ie.else_branch);
                self.tracker.joinMovedFrom(&then_snap);
            },
            .MatchExpr => |me| {
                try self.checkExpression(me.value);
                var pre = try self.tracker.snapshotStates();
                defer pre.deinit();
                var merged = try self.tracker.snapshotStates();
                defer merged.deinit();
                for (me.arms) |arm| {
                    self.tracker.restoreStates(&pre);
                    if (arm.guard) |g| try self.checkExpression(g);
                    try self.checkExpression(arm.body);
                    self.tracker.joinMovedFrom(&merged);
                    merged.deinit();
                    merged = try self.tracker.snapshotStates();
                }
                self.tracker.restoreStates(&merged);
            },
            .BlockExpr => |be| {
                self.tracker.enterScope();
                var saved = try self.saveVarTypeNames();
                defer self.restoreVarTypeNames(&saved);
                for (be.statements) |s| try self.checkStatement(&s);
                self.tracker.exitScope();
            },
            .TernaryExpr => |te| {
                try self.checkExpression(te.condition);
                try self.checkExpression(te.true_val);
                try self.checkExpression(te.false_val);
            },
            .TryExpr => |te| {
                try self.checkExpression(te.operand);
                if (te.else_branch) |eb| try self.checkExpression(eb);
            },
            .TypeCastExpr => |tc| try self.checkExpression(tc.value),
            .AwaitExpr => |ae| try self.checkExpression(ae.expression),
            else => {},
        }
    }

    /// Handle borrow checking errors
    fn handleBorrowError(self: *BorrowCheckPass, err: anyerror, var_name: []const u8, loc: ast.SourceLocation) !void {
        const kind: BorrowError.ErrorKind = switch (err) {
            error.UseAfterMove => .UseAfterMove,
            error.MultipleMutableBorrows => .MultipleMutableBorrows,
            error.BorrowWhileMutablyBorrowed => .BorrowWhileMutablyBorrowed,
            error.MutBorrowWhileBorrowed => .MutBorrowWhileBorrowed,
            else => return err,
        };

        try self.errors.append(self.allocator, .{
            .kind = kind,
            .location = loc,
            .variable = var_name,
        });
    }

    /// Report a borrow error using enhanced diagnostics (zero leaked allocations).
    fn reportError(self: *BorrowCheckPass, err: BorrowError) !void {
        const code = codeForKind(err.kind);
        const msg = try self.formatErrorMessage(err.kind, err.variable, err.additional_info);
        defer self.allocator.free(msg);

        const help = try self.formatHelpText(err.kind, err.variable);
        defer self.allocator.free(help);

        var labels = [_]EnhancedReporter.EnhancedDiagnostic.Label{.{
            .location = err.location,
            .message = self.getLabelMessage(err.kind),
            .style = .primary,
        }};

        const diagnostic = EnhancedReporter.EnhancedDiagnostic{
            .severity = .Error,
            .code = code,
            .message = msg,
            .location = err.location,
            .labels = &labels,
            .help = help,
        };

        try self.reporter.report(diagnostic, self.source_file);
    }

    fn formatErrorMessage(self: *BorrowCheckPass, kind: BorrowError.ErrorKind, var_name: []const u8, type_info: ?[]const u8) ![]u8 {
        const ty = type_info orelse "value";
        return switch (kind) {
            .UseAfterMove => std.fmt.allocPrint(self.allocator, "use of moved value: `{s}`", .{var_name}),
            .MultipleMutableBorrows => std.fmt.allocPrint(self.allocator, "cannot borrow `{s}` as mutable more than once at a time", .{var_name}),
            .BorrowWhileMutablyBorrowed => std.fmt.allocPrint(self.allocator, "cannot borrow `{s}` as immutable because it is also borrowed as mutable", .{var_name}),
            .MutBorrowWhileBorrowed => std.fmt.allocPrint(self.allocator, "cannot borrow `{s}` as mutable because it is also borrowed as immutable", .{var_name}),
            .MoveWhileBorrowed => std.fmt.allocPrint(self.allocator, "cannot move out of `{s}` because it is borrowed", .{var_name}),
            .InvalidLifetime => self.allocator.dupe(u8, "lifetime parameter mismatch"),
            .UseAfterScopeClosed => std.fmt.allocPrint(self.allocator, "`{s}` does not live long enough", .{var_name}),
            .NotSendCapture => std.fmt.allocPrint(self.allocator, "[HM2002] cannot send `{s}` of type `{s}` across threads: `{s}` does not implement `Send`", .{ var_name, ty, ty }),
            .NotSyncShare => std.fmt.allocPrint(self.allocator, "[HM2003] cannot share `{s}` of type `{s}` across threads: inner type does not implement `Sync`", .{ var_name, ty }),
            .MutBorrowAcrossThread => std.fmt.allocPrint(self.allocator, "[HM2004] cannot share mutable borrow `{s}` (`{s}`) across threads", .{ var_name, ty }),
            .UnscopedBorrowAcrossThread => std.fmt.allocPrint(self.allocator, "[HM2005] borrowed value `{s}` (`{s}`) cannot escape into unscoped `spawn`", .{ var_name, ty }),
        };
    }

    fn getLabelMessage(self: *BorrowCheckPass, kind: BorrowError.ErrorKind) []const u8 {
        _ = self;
        return switch (kind) {
            .UseAfterMove => "value used here after move",
            .MultipleMutableBorrows => "second mutable borrow occurs here",
            .BorrowWhileMutablyBorrowed => "immutable borrow occurs here",
            .MutBorrowWhileBorrowed => "mutable borrow occurs here",
            .MoveWhileBorrowed => "move out of borrowed content",
            .InvalidLifetime => "lifetime parameter does not match",
            .UseAfterScopeClosed => "borrowed value does not live long enough",
            .NotSendCapture => "non-Send value captured by spawned thread",
            .NotSyncShare => "reference to non-Sync value shared across threads",
            .MutBorrowAcrossThread => "mutable reference cannot be shared across threads",
            .UnscopedBorrowAcrossThread => "borrowed value does not outlive unscoped thread",
        };
    }

    fn formatHelpText(self: *BorrowCheckPass, kind: BorrowError.ErrorKind, var_name: []const u8) ![]u8 {
        return switch (kind) {
            .UseAfterMove => std.fmt.allocPrint(self.allocator, "consider cloning the value before moving: `{s}.clone()`", .{var_name}),
            .MultipleMutableBorrows => self.allocator.dupe(u8, "mutable borrows cannot exist simultaneously; consider restructuring your code"),
            .BorrowWhileMutablyBorrowed => self.allocator.dupe(u8, "immutable and mutable borrows cannot coexist; end the mutable borrow first"),
            .MutBorrowWhileBorrowed => self.allocator.dupe(u8, "mutable borrows cannot occur while immutable borrows exist; end all borrows first"),
            .MoveWhileBorrowed => self.allocator.dupe(u8, "cannot move borrowed data; consider cloning or restructuring"),
            .InvalidLifetime => self.allocator.dupe(u8, "ensure all lifetime parameters are properly annotated"),
            .UseAfterScopeClosed => self.allocator.dupe(u8, "extend the lifetime of the borrowed value or move it to outer scope"),
            .NotSendCapture => self.allocator.dupe(u8, "use a `Send` type such as `Arc<Mutex<T>>` or `Atomic<T>` instead of raw pointers or `Rc<T>`"),
            .NotSyncShare => self.allocator.dupe(u8, "wrap shared state in `Mutex<T>`, `RwLock<T>`, or `Atomic<T>` to satisfy `Sync`"),
            .MutBorrowAcrossThread => self.allocator.dupe(u8, "wrap shared mutable state in `Arc<Mutex<T>>` instead of passing `&mut` across threads"),
            .UnscopedBorrowAcrossThread => self.allocator.dupe(u8, "use `thread_scope` / `scoped_spawn` to borrow stack locals, or move an `Arc<T>`"),
        };
    }
};
