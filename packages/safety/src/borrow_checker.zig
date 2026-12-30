const std = @import("std");
const ast = @import("ast");
const ownership = @import("../../types/src/ownership.zig");
const Type = @import("../../types/src/type_system.zig").Type;
pub const linear_and_views = @import("linear_and_views.zig");
pub const LinearTracker = linear_and_views.LinearTracker;
pub const FieldViewTracker = linear_and_views.FieldViewTracker;

const inferred_pointee_type: Type = .Inferred;

/// Full borrow checker implementation for Home
pub const BorrowChecker = struct {
    allocator: std.mem.Allocator,
    tracker: ownership.OwnershipTracker,
    scopes: std.ArrayList(Scope),
    errors: std.ArrayList(BorrowError),
    synced_tracker_errors: usize = 0,
    current_function: ?[]const u8,

    pub fn init(allocator: std.mem.Allocator) BorrowChecker {
        return .{
            .allocator = allocator,
            .tracker = ownership.OwnershipTracker.init(allocator),
            .scopes = .empty,
            .errors = .empty,
            .synced_tracker_errors = 0,
            .current_function = null,
        };
    }

    pub fn deinit(self: *BorrowChecker) void {
        self.tracker.deinit();
        for (self.scopes.items) |*scope| {
            scope.deinit();
        }
        self.scopes.deinit(self.allocator);
        for (self.errors.items) |err| {
            self.allocator.free(err.message);
        }
        self.errors.deinit(self.allocator);
    }

    /// Check a full program
    pub fn checkProgram(self: *BorrowChecker, program: *ast.Program) !void {
        for (program.statements) |stmt| {
            try self.checkStatement(stmt);
        }
    }

    /// Check a statement
    fn checkStatement(self: *BorrowChecker, stmt: ast.Stmt) anyerror!void {
        switch (stmt) {
            .LetDecl => |let_decl| try self.checkLetDecl(let_decl),
            .FnDecl => |fn_decl| try self.checkFnDecl(fn_decl),
            .ReturnStmt => |ret_stmt| try self.checkReturnStmt(ret_stmt),
            .IfStmt => |if_stmt| try self.checkIfStmt(if_stmt),
            .IfLetStmt => |if_let| try self.checkIfLetStmt(if_let),
            .WhileStmt => |while_stmt| try self.checkWhileStmt(while_stmt),
            .DoWhileStmt => |do_while| {
                try self.checkBlock(do_while.body);
                try self.checkExpression(do_while.condition);
                try self.checkBlock(do_while.body);
            },
            .ForStmt => |for_stmt| try self.checkForStmt(for_stmt),
            .SwitchStmt => |sw| {
                try self.checkExpression(sw.value);
                var pre = try self.tracker.snapshotStates();
                defer pre.deinit();
                var merged = try self.tracker.snapshotStates();
                defer merged.deinit();
                for (sw.cases) |case_clause| {
                    try self.tracker.restoreStates(&pre);
                    for (case_clause.patterns) |pat| {
                        try self.checkExpression(pat);
                    }
                    try self.enterScope();
                    defer self.exitScope() catch {};
                    for (case_clause.body) |s| {
                        try self.checkStatement(s);
                    }
                    try self.tracker.joinMovedFrom(&merged);
                    merged.deinit();
                    merged = try self.tracker.snapshotStates();
                }
                try self.tracker.restoreStates(&merged);
            },
            .MatchStmt => |ms| {
                try self.checkExpression(ms.value);
                var pre = try self.tracker.snapshotStates();
                defer pre.deinit();
                var merged = try self.tracker.snapshotStates();
                defer merged.deinit();
                for (ms.arms) |arm| {
                    try self.tracker.restoreStates(&pre);
                    try self.enterScope();
                    defer self.exitScope() catch {};
                    if (arm.guard) |g| try self.checkExpression(g);
                    try self.checkExpression(arm.body);
                    try self.tracker.joinMovedFrom(&merged);
                    merged.deinit();
                    merged = try self.tracker.snapshotStates();
                }
                try self.tracker.restoreStates(&merged);
            },
            .TryStmt => |ts| {
                try self.checkBlock(ts.try_block);
                for (ts.catch_clauses) |cc| {
                    try self.checkBlock(cc.body);
                }
                if (ts.finally_block) |fb| try self.checkBlock(fb);
            },
            .DeferStmt => |ds| try self.checkExpression(ds.body),
            .AssertStmt => |as| {
                try self.checkExpression(as.condition);
                if (as.message) |m| try self.checkExpression(m);
            },
            .BlockStmt => |block| try self.checkBlock(block),
            .ExprStmt => |expr| try self.checkExpression(expr),
            else => {},
        }
    }

    fn checkIfLetStmt(self: *BorrowChecker, if_let: *ast.IfLetStmt) anyerror!void {
        try self.checkExpression(if_let.value);
        var pre_snap = try self.tracker.snapshotStates();
        defer pre_snap.deinit();

        try self.enterScope();
        if (if_let.binding) |b| {
            try self.tracker.define(b, .Inferred, if_let.node.loc);
        }
        try self.checkBlock(if_let.then_block);
        try self.exitScope();

        if (if_let.else_block) |eb| {
            var then_snap = try self.tracker.snapshotStates();
            defer then_snap.deinit();
            try self.tracker.restoreStates(&pre_snap);
            try self.checkBlock(eb);
            try self.tracker.joinMovedFrom(&then_snap);
        } else {
            try self.tracker.joinMovedFrom(&pre_snap);
        }
    }

    /// Infer ownership-relevant type for an initializer or RHS expression.
    fn inferExprOwnershipType(self: *const BorrowChecker, val: *ast.Expr) Type {
        if (val.* == .UnaryExpr) {
            if (std.mem.eql(u8, val.UnaryExpr.operator, "&")) {
                return .{ .Reference = &inferred_pointee_type };
            } else if (std.mem.eql(u8, val.UnaryExpr.operator, "&mut")) {
                return .{ .MutableReference = &inferred_pointee_type };
            }
        } else if (val.* == .Identifier) {
            if (self.tracker.variables.get(val.Identifier.name)) |info| {
                return info.type;
            }
        }
        return .Inferred;
    }

    /// Resolve the root variable of a place expression (`x`, `x.f`, `x[i]`, `*x`).
    fn resolvePlaceBase(expr: *ast.Expr) ?struct { name: []const u8, loc: ast.SourceLocation } {
        var cur = expr;
        while (true) {
            switch (cur.*) {
                .Identifier => |id| return .{ .name = id.name, .loc = id.node.loc },
                .MemberExpr => |m| cur = m.object,
                .IndexExpr => |idx| cur = idx.object,
                .UnaryExpr => |u| {
                    if (std.mem.eql(u8, u.operator, "*")) {
                        cur = u.operand;
                    } else {
                        return null;
                    }
                },
                else => return null,
            }
        }
    }

    fn syncTrackerErrors(self: *BorrowChecker, kind: BorrowErrorKind) !void {
        while (self.synced_tracker_errors < self.tracker.errors.items.len) : (self.synced_tracker_errors += 1) {
            const te = self.tracker.errors.items[self.synced_tracker_errors];
            try self.addError(.{
                .kind = kind,
                .message = try self.allocator.dupe(u8, te.message),
                .loc = te.loc,
            });
        }
    }

    fn trackerErrorKind(err: ownership.OwnershipError) BorrowErrorKind {
        return switch (err) {
            error.UseAfterMove => .UseAfterMove,
            error.MultipleMutableBorrows => .MultipleMutableBorrows,
            error.BorrowWhileMutablyBorrowed => .BorrowWhileMutablyBorrowed,
            error.MutBorrowWhileBorrowed => .MutBorrowWhileBorrowed,
            error.OutOfMemory => .InvalidLifetime,
        };
    }

    fn trackerCheckUse(self: *BorrowChecker, name: []const u8, loc: ast.SourceLocation) !void {
        self.tracker.checkUse(name, loc) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try self.syncTrackerErrors(trackerErrorKind(err)),
        };
    }

    fn trackerMove(self: *BorrowChecker, name: []const u8, loc: ast.SourceLocation) !void {
        self.tracker.move(name, loc) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try self.syncTrackerErrors(trackerErrorKind(err)),
        };
    }

    fn trackerBorrow(self: *BorrowChecker, name: []const u8, is_mutable: bool, loc: ast.SourceLocation) !void {
        self.tracker.borrow(name, is_mutable, loc) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try self.syncTrackerErrors(trackerErrorKind(err)),
        };
    }

    /// Check let declaration
    fn checkLetDecl(self: *BorrowChecker, decl: *ast.LetDecl) !void {
        var inferred_typ: Type = Type.Inferred;
        // Check initializer expression and propagate reference/move ownership
        if (decl.value) |val| {
            try self.checkExpression(val);
            inferred_typ = self.inferExprOwnershipType(val);
            if (val.* == .Identifier) {
                const src_name = val.Identifier.name;
                if (self.tracker.variables.get(src_name)) |info| {
                    if (info.type != .Reference and info.type != .MutableReference and !self.isCopyType(info.type)) {
                        try self.trackerMove(src_name, val.Identifier.node.loc);
                    }
                }
            }
        }

        // Register variable in ownership tracker
        const typ = if (decl.type_name) |type_name|
            self.parseTypeName(type_name)
        else
            inferred_typ;
        try self.tracker.define(decl.name, typ, decl.node.loc);
    }

    /// Check function declaration
    fn checkFnDecl(self: *BorrowChecker, decl: *ast.FnDecl) !void {
        const prev_function = self.current_function;
        self.current_function = decl.name;
        defer self.current_function = prev_function;

        // Enter new scope for function
        try self.enterScope();
        defer self.exitScope() catch {};

        // Register parameters
        for (decl.params) |param| {
            const typ = self.parseTypeExpr(param.type_expr);
            try self.tracker.define(param.name, typ, param.type_expr.loc);
        }

        // Check function body
        try self.checkBlock(decl.body);
    }

    /// Check return statement
    fn checkReturnStmt(self: *BorrowChecker, ret: *ast.ReturnStmt) !void {
        if (ret.value) |val| {
            try self.checkExpression(val);

            // Check if returning borrowed reference (not allowed)
            if (try self.isReturningBorrow(val)) {
                try self.addError(.{
                    .kind = .ReturnBorrowedValue,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "cannot return borrowed value from function",
                        .{},
                    ),
                    .loc = ret.node.loc,
                    .suggestion = "return an owned value or use a lifetime parameter",
                });
            }
        }
    }

    /// Check if statement with branch snapshot/restore/join
    fn checkIfStmt(self: *BorrowChecker, if_stmt: *ast.IfStmt) !void {
        try self.checkExpression(if_stmt.condition);

        var pre_snap = try self.tracker.snapshotStates();
        defer pre_snap.deinit();

        try self.checkBlock(if_stmt.then_branch);

        if (if_stmt.else_branch) |else_branch| {
            var then_snap = try self.tracker.snapshotStates();
            defer then_snap.deinit();

            try self.tracker.restoreStates(&pre_snap);
            try self.checkBlock(else_branch);
            try self.tracker.joinMovedFrom(&then_snap);
        } else {
            try self.tracker.joinMovedFrom(&pre_snap);
        }
    }

    /// Check while statement (2-iteration check catches moves across loop back-edge)
    fn checkWhileStmt(self: *BorrowChecker, while_stmt: *ast.WhileStmt) !void {
        try self.checkExpression(while_stmt.condition);
        try self.checkBlock(while_stmt.body);
        try self.checkExpression(while_stmt.condition);
        try self.checkBlock(while_stmt.body);
    }

    /// Check for statement (2-iteration check catches moves across loop back-edge)
    fn checkForStmt(self: *BorrowChecker, for_stmt: *ast.ForStmt) !void {
        try self.enterScope();
        defer self.exitScope() catch {};

        if (for_stmt.initializer) |init_stmt| {
            try self.checkStatement(init_stmt);
        }
        for (0..2) |_| {
            if (for_stmt.condition) |cond| {
                try self.checkExpression(cond);
            }
            try self.checkBlock(for_stmt.body);
            if (for_stmt.increment) |inc| {
                try self.checkExpression(inc);
            }
        }
    }

    /// Check block statement
    fn checkBlock(self: *BorrowChecker, block: *ast.BlockStmt) !void {
        try self.enterScope();
        defer self.exitScope() catch {};

        for (block.statements) |stmt| {
            try self.checkStatement(stmt);
        }
    }

    /// Check assignment: evaluate RHS, check LHS borrow conflicts, mark moved RHS,
    /// and restore LHS to `.Owned` on direct variable reassignment.
    fn checkAssignment(self: *BorrowChecker, assign: *ast.AssignmentExpr) !void {
        try self.checkExpression(assign.value);

        const is_self_assign = assign.target.* == .Identifier and
            assign.value.* == .Identifier and
            std.mem.eql(u8, assign.target.Identifier.name, assign.value.Identifier.name);

        // Inspect assignment target (direct variable or place expression like x.f / x[i])
        // for active borrow conflicts.
        if (resolvePlaceBase(assign.target)) |base| {
            if (self.tracker.variables.getPtr(base.name)) |info| {
                if (info.state == .Borrowed or info.state == .MutBorrowed) {
                    try self.addError(.{
                        .kind = .MutateWhileBorrowed,
                        .message = try std.fmt.allocPrint(
                            self.allocator,
                            "cannot assign to '{s}' because it is borrowed",
                            .{base.name},
                        ),
                        .loc = base.loc,
                        .suggestion = "end all active borrows before reassigning",
                    });
                } else if (assign.target.* == .Identifier and info.state == .Moved and !is_self_assign) {
                    // Direct reassignment re-initializes the variable
                    info.state = .Owned;
                }
                if (assign.target.* == .Identifier) {
                    const rhs_type = self.inferExprOwnershipType(assign.value);
                    if (rhs_type == .Reference or rhs_type == .MutableReference) {
                        info.type = rhs_type;
                    } else if (info.type == .Reference or info.type == .MutableReference) {
                        info.type = rhs_type;
                    }
                }
            }
            if (assign.target.* != .Identifier) {
                try self.checkExpression(assign.target);
            }
        } else {
            try self.checkExpression(assign.target);
        }

        // If the RHS is a moved non-Copy identifier (`x = y`), mark the SOURCE (`y`) moved,
        // unless it is a self-assignment (`x = x`).
        if (!is_self_assign and assign.value.* == .Identifier and try self.isMovingValue(assign.value)) {
            const src_name = assign.value.Identifier.name;
            if (self.tracker.variables.get(src_name)) |info| {
                if (!self.isCopyType(info.type) and info.type != .Reference and info.type != .MutableReference) {
                    try self.trackerMove(src_name, assign.value.Identifier.node.loc);
                }
            }
        }
    }

    /// Check expression
    fn checkExpression(self: *BorrowChecker, expr: *ast.Expr) anyerror!void {
        switch (expr.*) {
            .Identifier => |id| {
                try self.trackerCheckUse(id.name, id.node.loc);
            },
            .AssignmentExpr => |assign| {
                try self.checkAssignment(assign);
            },
            .BinaryExpr => |binary| {
                try self.checkExpression(binary.left);
                try self.checkExpression(binary.right);
            },
            .UnaryExpr => |unary| {
                try self.checkExpression(unary.operand);

                // Check for reference/dereference operations
                if (std.mem.eql(u8, unary.operator, "&")) {
                    try self.checkBorrow(unary.operand, false);
                } else if (std.mem.eql(u8, unary.operator, "&mut")) {
                    try self.checkBorrow(unary.operand, true);
                } else if (std.mem.eql(u8, unary.operator, "*")) {
                    try self.checkDereference(unary.operand);
                }
            },
            .CallExpr => |call| {
                try self.checkExpression(call.callee);
                for (call.args) |arg| {
                    try self.checkExpression(arg);
                    if (arg.* == .Identifier) {
                        const arg_name = arg.Identifier.name;
                        if (self.tracker.variables.get(arg_name)) |info| {
                            if (!self.isCopyType(info.type) and info.type != .Reference and info.type != .MutableReference) {
                                try self.trackerMove(arg_name, arg.Identifier.node.loc);
                            }
                        }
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
                try self.checkExpression(index.object);
                try self.checkExpression(index.index);
            },
            .ArrayLiteral => |arr| {
                for (arr.elements) |el| try self.checkExpression(el);
            },
            .ArrayRepeat => |rep| {
                try self.checkExpression(rep.value);
                if (rep.count_expr) |c| try self.checkExpression(c);
            },
            .MapLiteral => |map| {
                for (map.entries) |entry| {
                    try self.checkExpression(entry.key);
                    try self.checkExpression(entry.value);
                }
            },
            .TupleExpr => |tup| {
                for (tup.elements) |el| try self.checkExpression(el);
            },
            .StructLiteral => |sl| {
                for (sl.fields) |f| try self.checkExpression(f.value);
            },
            .TupleStructLiteral => |tsl| {
                for (tsl.values) |v| try self.checkExpression(v);
            },
            .ClosureExpr => |cl| {
                try self.enterScope();
                defer self.exitScope() catch {};
                for (cl.params) |p| {
                    try self.tracker.define(p.name, .Inferred, cl.node.loc);
                }
                switch (cl.body) {
                    .Expression => |e| try self.checkExpression(e),
                    .Block => |b| try self.checkBlock(b),
                }
            },
            .BlockExpr => |be| {
                try self.enterScope();
                defer self.exitScope() catch {};
                for (be.statements) |s| try self.checkStatement(s);
            },
            .IfExpr => |ie| {
                try self.checkExpression(ie.condition);
                var pre = try self.tracker.snapshotStates();
                defer pre.deinit();
                try self.checkExpression(ie.then_branch);
                var then_snap = try self.tracker.snapshotStates();
                defer then_snap.deinit();
                try self.tracker.restoreStates(&pre);
                try self.checkExpression(ie.else_branch);
                try self.tracker.joinMovedFrom(&then_snap);
            },
            .MatchExpr => |me| {
                try self.checkExpression(me.value);
                var pre = try self.tracker.snapshotStates();
                defer pre.deinit();
                var merged = try self.tracker.snapshotStates();
                defer merged.deinit();
                for (me.arms) |arm| {
                    try self.tracker.restoreStates(&pre);
                    if (arm.guard) |g| try self.checkExpression(g);
                    try self.checkExpression(arm.body);
                    try self.tracker.joinMovedFrom(&merged);
                    merged.deinit();
                    merged = try self.tracker.snapshotStates();
                }
                try self.tracker.restoreStates(&merged);
            },
            .TernaryExpr => |te| {
                try self.checkExpression(te.condition);
                try self.checkExpression(te.true_val);
                try self.checkExpression(te.false_val);
            },
            .RangeExpr => |re| {
                try self.checkExpression(re.start);
                try self.checkExpression(re.end);
                if (re.step) |s| try self.checkExpression(s);
            },
            .SliceExpr => |se| {
                try self.checkExpression(se.array);
                if (se.start) |s| try self.checkExpression(s);
                if (se.end) |e| try self.checkExpression(e);
            },
            .PipeExpr => |pe| {
                try self.checkExpression(pe.left);
                try self.checkExpression(pe.right);
            },
            .SpreadExpr => |se| try self.checkExpression(se.operand),
            .NullCoalesceExpr => |nc| {
                try self.checkExpression(nc.left);
                try self.checkExpression(nc.right);
            },
            .SafeNavExpr => |sn| try self.checkExpression(sn.object),
            .ElvisExpr => |ee| {
                try self.checkExpression(ee.left);
                try self.checkExpression(ee.right);
            },
            .SafeIndexExpr => |si| {
                try self.checkExpression(si.object);
                try self.checkExpression(si.index);
            },
            .TryExpr => |te| {
                try self.checkExpression(te.operand);
                if (te.else_branch) |eb| try self.checkExpression(eb);
            },
            .TypeCastExpr => |tc| try self.checkExpression(tc.value),
            .IsExpr => |ie| try self.checkExpression(ie.value),
            .ReturnExpr => |re| {
                if (re.value) |v| try self.checkExpression(v);
            },
            .AwaitExpr => |ae| try self.checkExpression(ae.expression),
            .SpawnExpr => |se| try self.checkExpression(se.expression),
            .ComptimeExpr => |ce| try self.checkExpression(ce.expression),
            .InterpolatedString => |is| {
                for (is.expressions) |*e| try self.checkExpression(e);
            },
            else => {},
        }
    }

    /// Check borrow operation on any place expression (`x`, `x.f`, `x[i]`, `*x`).
    fn checkBorrow(self: *BorrowChecker, expr: *ast.Expr, is_mutable: bool) !void {
        if (resolvePlaceBase(expr)) |base| {
            try self.trackerBorrow(base.name, is_mutable, base.loc);
        }
    }

    /// Check dereference operation
    fn checkDereference(self: *BorrowChecker, expr: *ast.Expr) !void {
        try self.checkExpression(expr);
        // Additional checks for dereferencing raw pointers would go here
    }

    /// Check if expression is moving a value
    fn isMovingValue(self: *BorrowChecker, expr: *ast.Expr) !bool {
        _ = self;
        return switch (expr.*) {
            .Identifier => true,
            .CallExpr => true,
            else => false,
        };
    }

    fn isCopyType(self: *const BorrowChecker, typ: Type) bool {
        _ = self;
        return switch (typ) {
            .Int, .I8, .I16, .I32, .I64, .I128, .U8, .U16, .U32, .U64, .U128, .Float, .F32, .F64, .Bool, .Void, .Never => true,
            else => false,
        };
    }

    /// Check if returning a borrowed reference (`&x`, `&mut x`, or a local borrow variable)
    fn isReturningBorrow(self: *BorrowChecker, expr: *ast.Expr) !bool {
        return switch (expr.*) {
            .UnaryExpr => |unary| std.mem.eql(u8, unary.operator, "&") or std.mem.eql(u8, unary.operator, "&mut"),
            .Identifier => |id| blk: {
                if (self.tracker.variables.get(id.name)) |info| {
                    break :blk info.type == .Reference or info.type == .MutableReference;
                }
                break :blk false;
            },
            else => false,
        };
    }

    /// Enter a new lexical scope (synchronized with OwnershipTracker)
    fn enterScope(self: *BorrowChecker) !void {
        self.tracker.enterScope();
        try self.scopes.append(self.allocator, Scope.init(self.allocator));
    }

    /// Exit current lexical scope (releases borrows created in this scope)
    fn exitScope(self: *BorrowChecker) !void {
        self.tracker.exitScope();
        if (self.scopes.pop()) |scope_val| {
            var scope = scope_val;
            scope.deinit();
        }
    }

    /// Add error
    fn addError(self: *BorrowChecker, err: BorrowError) !void {
        try self.errors.append(self.allocator, err);
    }

    /// Get all errors
    pub fn getErrors(self: *BorrowChecker) []BorrowError {
        return self.errors.items;
    }

    /// Check if there are any errors
    pub fn hasErrors(self: *BorrowChecker) bool {
        return self.errors.items.len > 0 or self.tracker.errors.items.len > 0;
    }

    /// Parse type name string to Type enum
    fn parseTypeName(self: *BorrowChecker, type_name: []const u8) Type {
        _ = self;
        // Basic type name parsing
        if (std.mem.eql(u8, type_name, "i32") or std.mem.eql(u8, type_name, "i64") or
            std.mem.eql(u8, type_name, "i8") or std.mem.eql(u8, type_name, "i16") or
            std.mem.eql(u8, type_name, "isize") or std.mem.eql(u8, type_name, "int"))
        {
            return Type.Int;
        } else if (std.mem.eql(u8, type_name, "f32") or std.mem.eql(u8, type_name, "f64") or
            std.mem.eql(u8, type_name, "float"))
        {
            return Type.Float;
        } else if (std.mem.eql(u8, type_name, "bool")) {
            return Type.Bool;
        } else if (std.mem.eql(u8, type_name, "str") or std.mem.eql(u8, type_name, "string")) {
            return Type.String;
        } else {
            // For complex types, return a generic type for now
            return Type.Custom;
        }
    }

    /// Parse TypeExpr to Type enum
    fn parseTypeExpr(self: *BorrowChecker, type_expr: *ast.TypeExpr) Type {
        // Convert TypeExpr to type name string and parse it
        switch (type_expr.*) {
            .Simple => |simple| {
                return self.parseTypeName(simple.name);
            },
            .Pointer, .MutablePointer, .Option, .Result, .Array, .Slice => {
                // For complex types, return Custom for now
                return Type.Custom;
            },
            else => {
                return Type.Custom;
            },
        }
    }
};

/// Scope tracking for borrow checker
const Scope = struct {
    variables: std.StringHashMap(ScopeVar),
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator) Scope {
        return .{
            .variables = std.StringHashMap(ScopeVar).init(allocator),
            .allocator = allocator,
        };
    }

    fn deinit(self: *Scope) void {
        self.variables.deinit();
    }
};

const ScopeVar = struct {
    name: []const u8,
    is_borrowed: bool,
    is_mut_borrowed: bool,
};

/// Borrow checker errors
pub const BorrowError = struct {
    kind: BorrowErrorKind,
    message: []const u8,
    loc: ast.SourceLocation,
    suggestion: ?[]const u8 = null,
};

pub const BorrowErrorKind = enum {
    UseAfterMove,
    MultipleMutableBorrows,
    BorrowWhileMutablyBorrowed,
    MutBorrowWhileBorrowed,
    MutateWhileBorrowed,
    ReturnBorrowedValue,
    CannotMoveBorrowed,
    InvalidLifetime,
};

/// Lifetime annotations for advanced borrow checking
pub const Lifetime = struct {
    name: []const u8,
    scope_level: usize,
};

/// Reference type tracking
pub const ReferenceType = enum {
    Shared, // &T
    Mutable, // &mut T
    Owned, // T
};
