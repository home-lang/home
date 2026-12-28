const std = @import("std");
const ast = @import("ast");

/// Escape analysis for stack allocation optimization
///
/// Determines if allocations can be moved from heap to stack.
/// An allocation "escapes" if it:
/// - Is returned from a function
/// - Is stored in a global
/// - Outlives the function scope
/// - Is accessed after the function returns
pub const EscapeAnalyzer = struct {
    allocator: std.mem.Allocator,
    /// Map from variable name to escape status
    escape_info: std.StringHashMap(EscapeStatus),
    /// Current function being analyzed
    current_function: ?[]const u8,
    /// Variables that escape
    escaping_vars: std.StringHashMap(void),
    /// Statistics
    stack_eligible: usize,
    heap_required: usize,

    pub const EscapeStatus = enum {
        /// Does not escape, can be stack-allocated
        NoEscape,
        /// Escapes to return value
        EscapesReturn,
        /// Escapes to heap (stored in global, closure, etc.)
        EscapesHeap,
        /// Escapes to another function's parameters
        EscapesParameter,
        /// Unknown - conservative assumption
        Unknown,
    };

    pub fn init(allocator: std.mem.Allocator) EscapeAnalyzer {
        return .{
            .allocator = allocator,
            .escape_info = std.StringHashMap(EscapeStatus).init(allocator),
            .current_function = null,
            .escaping_vars = std.StringHashMap(void).init(allocator),
            .stack_eligible = 0,
            .heap_required = 0,
        };
    }

    pub fn deinit(self: *EscapeAnalyzer) void {
        self.escape_info.deinit();
        self.escaping_vars.deinit();
    }

    /// Analyze a program
    pub fn analyze(self: *EscapeAnalyzer, program: *ast.Program) !void {
        for (program.statements) |*stmt| {
            try self.analyzeStmt(stmt);
        }
    }

    fn analyzeStmt(self: *EscapeAnalyzer, stmt: *ast.Stmt) anyerror!void {
        switch (stmt.*) {
            .FnDecl => |func| {
                const prev_fn = self.current_function;
                self.current_function = func.name;
                defer self.current_function = prev_fn;

                // Isolate per-function escape state so same-named locals in
                // different functions never pollute each other.
                var saved_info = self.escape_info;
                var saved_escaping = self.escaping_vars;
                self.escape_info = std.StringHashMap(EscapeStatus).init(self.allocator);
                self.escaping_vars = std.StringHashMap(void).init(self.allocator);
                defer {
                    // Merge function results conservatively into outer summary:
                    // if a variable escaped in either function, keep the escaping status.
                    var it = self.escape_info.iterator();
                    while (it.next()) |entry| {
                        const existing = saved_info.get(entry.key_ptr.*);
                        if (existing == null or existing.? == .NoEscape or entry.value_ptr.* != .NoEscape) {
                            saved_info.put(entry.key_ptr.*, entry.value_ptr.*) catch {};
                        }
                    }
                    var eit = self.escaping_vars.keyIterator();
                    while (eit.next()) |k| {
                        saved_escaping.put(k.*, {}) catch {};
                    }
                    self.escape_info.deinit();
                    self.escaping_vars.deinit();
                    self.escape_info = saved_info;
                    self.escaping_vars = saved_escaping;
                }

                // Analyze parameters - they come from outside, so they escape
                for (func.params) |param| {
                    try self.escape_info.put(param.name, .EscapesParameter);
                }

                // Pass 1: discover all local allocations across the entire function body
                // (including inside branches, loops, matches, switches, and try blocks).
                var local_allocs = std.ArrayList([]const u8).empty;
                defer local_allocs.deinit(self.allocator);
                for (func.body.statements) |*body_stmt| {
                    try self.collectAllocationsInStmt(body_stmt, &local_allocs);
                }

                // Pass 2: analyze escapes across ALL statements in the function body
                for (func.body.statements) |*body_stmt| {
                    try self.analyzeStmt(body_stmt);
                }

                // Pass 3: tally final escape statistics strictly once per local allocation
                for (local_allocs.items) |name| {
                    if (self.escape_info.get(name) == .NoEscape) {
                        self.stack_eligible += 1;
                    } else {
                        self.heap_required += 1;
                    }
                }
            },
            .LetDecl => |let_decl| {
                if (let_decl.value) |init_expr| {
                    if (self.isAllocation(init_expr)) {
                        if (!self.escape_info.contains(let_decl.name)) {
                            try self.escape_info.put(let_decl.name, .NoEscape);
                        }
                    } else {
                        // Aliasing `let y = x` — conservatively mark `x` escaping if referenced.
                        try self.analyzeExpr(init_expr);
                        if (init_expr.* == .Identifier) {
                            const src = init_expr.Identifier.name;
                            if (self.escape_info.contains(src)) {
                                try self.escape_info.put(src, .EscapesHeap);
                                try self.escaping_vars.put(src, {});
                            }
                        }
                    }
                }
            },
            .TupleDestructureDecl => |td| {
                try self.markEscapesInExpr(td.value, .EscapesHeap);
            },
            .ReturnStmt => |ret_stmt| {
                if (ret_stmt.value) |expr| {
                    try self.markEscapesInExpr(expr, .EscapesReturn);
                }
            },
            .IfStmt => |if_stmt| {
                try self.analyzeExpr(if_stmt.condition);
                for (if_stmt.then_block.statements) |*s| try self.analyzeStmt(s);
                if (if_stmt.else_block) |eb| {
                    for (eb.statements) |*s| try self.analyzeStmt(s);
                }
            },
            .IfLetStmt => |il| {
                try self.analyzeExpr(il.value);
                for (il.then_block.statements) |*s| try self.analyzeStmt(s);
                if (il.else_block) |eb| {
                    for (eb.statements) |*s| try self.analyzeStmt(s);
                }
            },
            .WhileStmt => |while_stmt| {
                try self.analyzeExpr(while_stmt.condition);
                if (while_stmt.continue_expr) |ce| try self.analyzeExpr(ce);
                for (while_stmt.body.statements) |*s| try self.analyzeStmt(s);
            },
            .DoWhileStmt => |dw| {
                for (dw.body.statements) |*s| try self.analyzeStmt(s);
                try self.analyzeExpr(dw.condition);
            },
            .ForStmt => |for_stmt| {
                try self.analyzeExpr(for_stmt.iterable);
                for (for_stmt.body.statements) |*s| try self.analyzeStmt(s);
            },
            .MatchStmt => |ms| {
                try self.analyzeExpr(ms.value);
                for (ms.arms) |arm| {
                    if (arm.guard) |g| try self.analyzeExpr(g);
                    try self.analyzeExpr(arm.body);
                }
            },
            .SwitchStmt => |sw| {
                try self.analyzeExpr(sw.value);
                for (sw.cases) |case| {
                    for (case.patterns) |pat| try self.analyzeExpr(pat);
                    for (case.body) |*s| try self.analyzeStmt(@constCast(s));
                }
            },
            .TryStmt => |ts| {
                for (ts.try_block.statements) |*s| try self.analyzeStmt(s);
                for (ts.catch_clauses) |cc| {
                    for (cc.body.statements) |*s| try self.analyzeStmt(s);
                }
                if (ts.finally_block) |fb| {
                    for (fb.statements) |*s| try self.analyzeStmt(s);
                }
            },
            .DeferStmt => |ds| try self.analyzeExpr(ds.body),
            .AssertStmt => |as| {
                try self.analyzeExpr(as.condition);
                if (as.message) |m| try self.analyzeExpr(m);
            },
            .BlockStmt => |blk| {
                for (blk.statements) |*s| try self.analyzeStmt(s);
            },
            .ExprStmt => |expr| {
                try self.analyzeExpr(expr);
            },
            else => {},
        }
    }

    fn collectAllocationsInStmt(self: *EscapeAnalyzer, stmt: *ast.Stmt, out: *std.ArrayList([]const u8)) !void {
        switch (stmt.*) {
            .LetDecl => |let_decl| {
                if (let_decl.value) |init_expr| {
                    if (self.isAllocation(init_expr)) {
                        try self.escape_info.put(let_decl.name, .NoEscape);
                        try out.append(self.allocator, let_decl.name);
                    }
                }
            },
            .IfStmt => |if_stmt| {
                for (if_stmt.then_block.statements) |*s| try self.collectAllocationsInStmt(s, out);
                if (if_stmt.else_block) |eb| {
                    for (eb.statements) |*s| try self.collectAllocationsInStmt(s, out);
                }
            },
            .IfLetStmt => |il| {
                for (il.then_block.statements) |*s| try self.collectAllocationsInStmt(s, out);
                if (il.else_block) |eb| {
                    for (eb.statements) |*s| try self.collectAllocationsInStmt(s, out);
                }
            },
            .WhileStmt => |w| {
                for (w.body.statements) |*s| try self.collectAllocationsInStmt(s, out);
            },
            .DoWhileStmt => |dw| {
                for (dw.body.statements) |*s| try self.collectAllocationsInStmt(s, out);
            },
            .ForStmt => |f| {
                for (f.body.statements) |*s| try self.collectAllocationsInStmt(s, out);
            },
            .MatchStmt => |ms| {
                for (ms.arms) |arm| {
                    if (arm.body.* == .BlockExpr) {
                        for (arm.body.BlockExpr.statements) |*s| try self.collectAllocationsInStmt(@constCast(s), out);
                    }
                }
            },
            .SwitchStmt => |sw| {
                for (sw.cases) |case| {
                    for (case.body) |*s| try self.collectAllocationsInStmt(@constCast(s), out);
                }
            },
            .TryStmt => |ts| {
                for (ts.try_block.statements) |*s| try self.collectAllocationsInStmt(s, out);
                for (ts.catch_clauses) |cc| {
                    for (cc.body.statements) |*s| try self.collectAllocationsInStmt(s, out);
                }
                if (ts.finally_block) |fb| {
                    for (fb.statements) |*s| try self.collectAllocationsInStmt(s, out);
                }
            },
            .BlockStmt => |b| {
                for (b.statements) |*s| try self.collectAllocationsInStmt(s, out);
            },
            else => {},
        }
    }

    fn analyzeExpr(self: *EscapeAnalyzer, expr: *ast.Expr) anyerror!void {
        switch (expr.*) {
            .CallExpr => |call| {
                try self.analyzeExpr(call.callee);
                // Arguments passed to functions may escape
                for (call.args) |arg| {
                    try self.markEscapesInExpr(arg, .EscapesParameter);
                }
                for (call.named_args) |na| {
                    try self.markEscapesInExpr(na.value, .EscapesParameter);
                }
            },
            .StaticCallExpr => |sc| {
                for (sc.args) |arg| {
                    try self.markEscapesInExpr(arg, .EscapesParameter);
                }
                for (sc.named_args) |na| {
                    try self.markEscapesInExpr(na.value, .EscapesParameter);
                }
            },
            .AssignmentExpr => |assign| {
                // Storing into a field, array index, or outer variable causes RHS to escape.
                try self.markEscapesInExpr(assign.value, .EscapesHeap);
                try self.analyzeExpr(assign.target);
            },
            .StructLiteral => |sl| {
                for (sl.fields) |f| try self.markEscapesInExpr(f.value, .EscapesHeap);
            },
            .AnonymousStruct => |as| {
                for (as.fields) |f| try self.markEscapesInExpr(f.value, .EscapesHeap);
            },
            .TupleStructLiteral => |tsl| {
                for (tsl.values) |v| try self.markEscapesInExpr(v, .EscapesHeap);
            },
            .InterpolatedString => |is| {
                for (is.expressions) |*sub| try self.analyzeExpr(sub);
            },
            .ArrayLiteral => |arr| {
                for (arr.elements) |el| try self.markEscapesInExpr(el, .EscapesHeap);
            },
            .ArrayRepeat => |rep| {
                try self.markEscapesInExpr(rep.value, .EscapesHeap);
                if (rep.count_expr) |c| try self.analyzeExpr(c);
            },
            .TupleExpr => |tup| {
                for (tup.elements) |el| try self.markEscapesInExpr(el, .EscapesHeap);
            },
            .MapLiteral => |ml| {
                for (ml.entries) |e| {
                    try self.markEscapesInExpr(e.key, .EscapesHeap);
                    try self.markEscapesInExpr(e.value, .EscapesHeap);
                }
            },
            .BinaryExpr => |bin| {
                try self.analyzeExpr(bin.left);
                try self.analyzeExpr(bin.right);
            },
            .UnaryExpr => |un| {
                if (un.op == .AddressOf or un.op == .Borrow or un.op == .BorrowMut) {
                    try self.markEscapesInExpr(un.operand, .EscapesHeap);
                } else {
                    try self.analyzeExpr(un.operand);
                }
            },
            .MemberExpr => |m| try self.analyzeExpr(m.object),
            .IndexExpr => |idx| {
                try self.analyzeExpr(idx.array);
                try self.analyzeExpr(idx.index);
            },
            .SliceExpr => |se| {
                try self.analyzeExpr(se.array);
                if (se.start) |s| try self.analyzeExpr(s);
                if (se.end) |e| try self.analyzeExpr(e);
            },
            .IfExpr => |ie| {
                try self.analyzeExpr(ie.condition);
                try self.analyzeExpr(ie.then_branch);
                try self.analyzeExpr(ie.else_branch);
            },
            .TernaryExpr => |te| {
                try self.analyzeExpr(te.condition);
                try self.analyzeExpr(te.true_val);
                try self.analyzeExpr(te.false_val);
            },
            .MatchExpr => |me| {
                try self.analyzeExpr(me.value);
                for (me.arms) |arm| {
                    if (arm.guard) |g| try self.analyzeExpr(g);
                    try self.analyzeExpr(arm.body);
                }
            },
            .BlockExpr => |be| {
                for (be.statements) |*s| try self.analyzeStmt(@constCast(s));
            },
            .ClosureExpr => |cl| {
                // Any outer variable referenced inside a closure conservatively escapes to heap.
                switch (cl.body) {
                    .Expression => |e| try self.markEscapesInExpr(e, .EscapesHeap),
                    .Block => |b| {
                        for (b.statements) |*s| try self.markEscapesInStmt(s, .EscapesHeap);
                    },
                }
            },
            .SpawnExpr => |sp| try self.markEscapesInExpr(sp.expression, .EscapesHeap),
            .TryExpr => |te| {
                try self.analyzeExpr(te.operand);
                if (te.else_branch) |eb| try self.analyzeExpr(eb);
            },
            .TypeCastExpr => |tc| try self.analyzeExpr(tc.value),
            .AwaitExpr => |ae| try self.analyzeExpr(ae.expression),
            .ReturnExpr => |re| {
                if (re.value) |v| try self.markEscapesInExpr(v, .EscapesReturn);
            },
            else => {},
        }
    }

    fn isAllocation(self: *EscapeAnalyzer, expr: *ast.Expr) bool {
        _ = self;
        return switch (expr.*) {
            .CallExpr => |call| {
                // Check if calling a constructor or allocation function
                if (call.callee.* == .Identifier) {
                    const name = call.callee.Identifier.name;
                    return std.mem.eql(u8, name, "new") or
                        std.mem.eql(u8, name, "alloc") or
                        std.mem.eql(u8, name, "Box") or
                        std.mem.eql(u8, name, "Vec");
                }
                return false;
            },
            .StructLiteral => true,
            .ArrayLiteral => true,
            else => false,
        };
    }

    /// Walk the scope statement and all nested statements/expressions to determine
    /// whether `var_name` escapes (returned, stored in a global, or passed to a
    /// function that could retain it).
    fn analyzeVariableUses(self: *EscapeAnalyzer, var_name: []const u8, scope: *ast.Stmt) !void {
        switch (scope.*) {
            .FnDecl => |func| {
                for (func.body.statements) |*body_stmt| {
                    try self.analyzeVariableUsesInStmt(var_name, body_stmt);
                }
            },
            .LetDecl => |let_decl| {
                if (let_decl.value) |init_expr| {
                    try self.analyzeVariableUsesInExpr(var_name, init_expr);
                }
            },
            else => {},
        }
    }

    fn analyzeVariableUsesInStmt(self: *EscapeAnalyzer, var_name: []const u8, stmt: *ast.Stmt) anyerror!void {
        switch (stmt.*) {
            .ReturnStmt => |ret_stmt| {
                if (ret_stmt.value) |expr| {
                    if (self.exprReferencesVar(expr, var_name)) {
                        try self.escape_info.put(var_name, .EscapesReturn);
                        try self.escaping_vars.put(var_name, {});
                    }
                }
            },
            .ExprStmt => |expr| {
                try self.analyzeVariableUsesInExpr(var_name, expr);
            },
            .LetDecl => |let_decl| {
                if (let_decl.value) |init_expr| {
                    try self.analyzeVariableUsesInExpr(var_name, init_expr);
                }
            },
            .IfStmt => |if_stmt| {
                try self.analyzeVariableUsesInExpr(var_name, if_stmt.condition);
                for (if_stmt.then_block.statements) |*body_stmt| {
                    try self.analyzeVariableUsesInStmt(var_name, body_stmt);
                }
                if (if_stmt.else_block) |else_block| {
                    for (else_block.statements) |*body_stmt| {
                        try self.analyzeVariableUsesInStmt(var_name, body_stmt);
                    }
                }
            },
            .IfLetStmt => |il| {
                try self.analyzeVariableUsesInExpr(var_name, il.value);
                for (il.then_block.statements) |*s| try self.analyzeVariableUsesInStmt(var_name, s);
                if (il.else_block) |eb| {
                    for (eb.statements) |*s| try self.analyzeVariableUsesInStmt(var_name, s);
                }
            },
            .WhileStmt => |w| {
                try self.analyzeVariableUsesInExpr(var_name, w.condition);
                for (w.body.statements) |*s| try self.analyzeVariableUsesInStmt(var_name, s);
            },
            .DoWhileStmt => |dw| {
                for (dw.body.statements) |*s| try self.analyzeVariableUsesInStmt(var_name, s);
                try self.analyzeVariableUsesInExpr(var_name, dw.condition);
            },
            .ForStmt => |f| {
                try self.analyzeVariableUsesInExpr(var_name, f.iterable);
                for (f.body.statements) |*s| try self.analyzeVariableUsesInStmt(var_name, s);
            },
            .MatchStmt => |ms| {
                try self.analyzeVariableUsesInExpr(var_name, ms.value);
                for (ms.arms) |arm| {
                    if (arm.guard) |g| try self.analyzeVariableUsesInExpr(var_name, g);
                    try self.analyzeVariableUsesInExpr(var_name, arm.body);
                }
            },
            .SwitchStmt => |sw| {
                try self.analyzeVariableUsesInExpr(var_name, sw.value);
                for (sw.cases) |case| {
                    for (case.patterns) |pat| try self.analyzeVariableUsesInExpr(var_name, pat);
                    for (case.body) |*s| try self.analyzeVariableUsesInStmt(var_name, @constCast(s));
                }
            },
            .TryStmt => |ts| {
                for (ts.try_block.statements) |*s| try self.analyzeVariableUsesInStmt(var_name, s);
                for (ts.catch_clauses) |cc| {
                    for (cc.body.statements) |*s| try self.analyzeVariableUsesInStmt(var_name, s);
                }
                if (ts.finally_block) |fb| {
                    for (fb.statements) |*s| try self.analyzeVariableUsesInStmt(var_name, s);
                }
            },
            .BlockStmt => |blk| {
                for (blk.statements) |*s| try self.analyzeVariableUsesInStmt(var_name, s);
            },
            else => {},
        }
    }

    fn analyzeVariableUsesInExpr(self: *EscapeAnalyzer, var_name: []const u8, expr: *ast.Expr) anyerror!void {
        switch (expr.*) {
            .CallExpr => |call| {
                try self.analyzeVariableUsesInExpr(var_name, call.callee);
                for (call.args) |arg| {
                    if (self.exprReferencesVar(arg, var_name)) {
                        try self.escape_info.put(var_name, .EscapesParameter);
                        try self.escaping_vars.put(var_name, {});
                        return;
                    }
                }
                for (call.named_args) |na| {
                    if (self.exprReferencesVar(na.value, var_name)) {
                        try self.escape_info.put(var_name, .EscapesParameter);
                        try self.escaping_vars.put(var_name, {});
                        return;
                    }
                }
            },
            .UnaryExpr => |un| {
                if ((un.op == .AddressOf or un.op == .Borrow or un.op == .BorrowMut) and self.exprReferencesVar(un.operand, var_name)) {
                    try self.escape_info.put(var_name, .EscapesHeap);
                    try self.escaping_vars.put(var_name, {});
                } else {
                    try self.analyzeVariableUsesInExpr(var_name, un.operand);
                }
            },
            .BinaryExpr => |bin| {
                try self.analyzeVariableUsesInExpr(var_name, bin.left);
                try self.analyzeVariableUsesInExpr(var_name, bin.right);
            },
            .AssignmentExpr => |a| {
                if (self.exprReferencesVar(a.value, var_name)) {
                    try self.escape_info.put(var_name, .EscapesHeap);
                    try self.escaping_vars.put(var_name, {});
                }
                try self.analyzeVariableUsesInExpr(var_name, a.target);
            },
            .StructLiteral => |sl| {
                for (sl.fields) |f| {
                    if (self.exprReferencesVar(f.value, var_name)) {
                        try self.escape_info.put(var_name, .EscapesHeap);
                        try self.escaping_vars.put(var_name, {});
                    }
                }
            },
            .ArrayLiteral => |arr| {
                for (arr.elements) |el| {
                    if (self.exprReferencesVar(el, var_name)) {
                        try self.escape_info.put(var_name, .EscapesHeap);
                        try self.escaping_vars.put(var_name, {});
                    }
                }
            },
            .MemberExpr => |m| try self.analyzeVariableUsesInExpr(var_name, m.object),
            .IndexExpr => |idx| {
                try self.analyzeVariableUsesInExpr(var_name, idx.array);
                try self.analyzeVariableUsesInExpr(var_name, idx.index);
            },
            .IfExpr => |ie| {
                try self.analyzeVariableUsesInExpr(var_name, ie.condition);
                try self.analyzeVariableUsesInExpr(var_name, ie.then_branch);
                try self.analyzeVariableUsesInExpr(var_name, ie.else_branch);
            },
            .BlockExpr => |be| {
                for (be.statements) |*s| try self.analyzeVariableUsesInStmt(var_name, @constCast(s));
            },
            .MatchExpr => |me| {
                try self.analyzeVariableUsesInExpr(var_name, me.value);
                for (me.arms) |arm| {
                    if (arm.guard) |g| try self.analyzeVariableUsesInExpr(var_name, g);
                    try self.analyzeVariableUsesInExpr(var_name, arm.body);
                }
            },
            .ClosureExpr => |cl| {
                if (self.exprReferencesVar(expr, var_name)) {
                    try self.escape_info.put(var_name, .EscapesHeap);
                    try self.escaping_vars.put(var_name, {});
                }
                _ = cl;
            },
            .ReturnExpr => |re| {
                if (re.value) |v| {
                    if (self.exprReferencesVar(v, var_name)) {
                        try self.escape_info.put(var_name, .EscapesReturn);
                        try self.escaping_vars.put(var_name, {});
                    }
                }
            },
            else => {},
        }
    }

    fn stmtReferencesVar(self: *EscapeAnalyzer, stmt: *const ast.Stmt, var_name: []const u8) bool {
        return switch (stmt.*) {
            .LetDecl => |ld| if (ld.value) |v| self.exprReferencesVar(v, var_name) else false,
            .ExprStmt => |e| self.exprReferencesVar(e, var_name),
            .ReturnStmt => |r| if (r.value) |v| self.exprReferencesVar(v, var_name) else false,
            .IfStmt => |i| self.exprReferencesVar(i.condition, var_name) or blk: {
                for (i.then_block.statements) |*s| if (self.stmtReferencesVar(s, var_name)) break :blk true;
                if (i.else_block) |eb| {
                    for (eb.statements) |*s| if (self.stmtReferencesVar(s, var_name)) break :blk true;
                }
                break :blk false;
            },
            .WhileStmt => |w| self.exprReferencesVar(w.condition, var_name) or blk: {
                for (w.body.statements) |*s| if (self.stmtReferencesVar(s, var_name)) break :blk true;
                break :blk false;
            },
            .ForStmt => |f| self.exprReferencesVar(f.iterable, var_name) or blk: {
                for (f.body.statements) |*s| if (self.stmtReferencesVar(s, var_name)) break :blk true;
                break :blk false;
            },
            .BlockStmt => |b| blk: {
                for (b.statements) |*s| if (self.stmtReferencesVar(s, var_name)) break :blk true;
                break :blk false;
            },
            else => false,
        };
    }

    /// Check whether an expression tree contains a reference to `var_name`.
    fn exprReferencesVar(self: *EscapeAnalyzer, expr: *const ast.Expr, var_name: []const u8) bool {
        return switch (expr.*) {
            .Identifier => |id| std.mem.eql(u8, id.name, var_name),
            .UnaryExpr => |un| self.exprReferencesVar(un.operand, var_name),
            .BinaryExpr => |bin| self.exprReferencesVar(bin.left, var_name) or
                self.exprReferencesVar(bin.right, var_name),
            .AssignmentExpr => |a| self.exprReferencesVar(a.target, var_name) or
                self.exprReferencesVar(a.value, var_name),
            .CallExpr => |call| self.exprReferencesVar(call.callee, var_name) or blk: {
                for (call.args) |arg| {
                    if (self.exprReferencesVar(arg, var_name)) break :blk true;
                }
                for (call.named_args) |na| {
                    if (self.exprReferencesVar(na.value, var_name)) break :blk true;
                }
                break :blk false;
            },
            .StaticCallExpr => |sc| blk: {
                for (sc.args) |arg| if (self.exprReferencesVar(arg, var_name)) break :blk true;
                for (sc.named_args) |na| if (self.exprReferencesVar(na.value, var_name)) break :blk true;
                break :blk false;
            },
            .StructLiteral => |sl| blk: {
                for (sl.fields) |f| if (self.exprReferencesVar(f.value, var_name)) break :blk true;
                break :blk false;
            },
            .AnonymousStruct => |as| blk: {
                for (as.fields) |f| if (self.exprReferencesVar(f.value, var_name)) break :blk true;
                break :blk false;
            },
            .TupleStructLiteral => |tsl| blk: {
                for (tsl.values) |v| if (self.exprReferencesVar(v, var_name)) break :blk true;
                break :blk false;
            },
            .ArrayLiteral => |arr| blk: {
                for (arr.elements) |el| if (self.exprReferencesVar(el, var_name)) break :blk true;
                break :blk false;
            },
            .ArrayRepeat => |rep| self.exprReferencesVar(rep.value, var_name) or
                (if (rep.count_expr) |c| self.exprReferencesVar(c, var_name) else false),
            .TupleExpr => |tup| blk: {
                for (tup.elements) |el| if (self.exprReferencesVar(el, var_name)) break :blk true;
                break :blk false;
            },
            .MapLiteral => |ml| blk: {
                for (ml.entries) |e| {
                    if (self.exprReferencesVar(e.key, var_name) or self.exprReferencesVar(e.value, var_name)) break :blk true;
                }
                break :blk false;
            },
            .InterpolatedString => |is| blk: {
                for (is.expressions) |*sub| if (self.exprReferencesVar(sub, var_name)) break :blk true;
                break :blk false;
            },
            .MemberExpr => |m| self.exprReferencesVar(m.object, var_name),
            .IndexExpr => |idx| self.exprReferencesVar(idx.array, var_name) or
                self.exprReferencesVar(idx.index, var_name),
            .SliceExpr => |se| self.exprReferencesVar(se.array, var_name) or
                (if (se.start) |s| self.exprReferencesVar(s, var_name) else false) or
                (if (se.end) |e| self.exprReferencesVar(e, var_name) else false),
            .IfExpr => |ie| self.exprReferencesVar(ie.condition, var_name) or
                self.exprReferencesVar(ie.then_branch, var_name) or
                self.exprReferencesVar(ie.else_branch, var_name),
            .TernaryExpr => |te| self.exprReferencesVar(te.condition, var_name) or
                self.exprReferencesVar(te.true_val, var_name) or
                self.exprReferencesVar(te.false_val, var_name),
            .MatchExpr => |me| self.exprReferencesVar(me.value, var_name) or blk: {
                for (me.arms) |arm| {
                    if (arm.guard) |g| if (self.exprReferencesVar(g, var_name)) break :blk true;
                    if (self.exprReferencesVar(arm.body, var_name)) break :blk true;
                }
                break :blk false;
            },
            .BlockExpr => |be| blk: {
                for (be.statements) |*s| if (self.stmtReferencesVar(s, var_name)) break :blk true;
                break :blk false;
            },
            .ClosureExpr => |cl| switch (cl.body) {
                .Expression => |e| self.exprReferencesVar(e, var_name),
                .Block => |b| blk: {
                    for (b.statements) |*s| if (self.stmtReferencesVar(s, var_name)) break :blk true;
                    break :blk false;
                },
            },
            .TryExpr => |te| self.exprReferencesVar(te.operand, var_name) or
                (if (te.else_branch) |eb| self.exprReferencesVar(eb, var_name) else false),
            .TypeCastExpr => |tc| self.exprReferencesVar(tc.value, var_name),
            .RangeExpr => |re| self.exprReferencesVar(re.start, var_name) or
                self.exprReferencesVar(re.end, var_name) or
                (if (re.step) |s| self.exprReferencesVar(s, var_name) else false),
            .PipeExpr => |pe| self.exprReferencesVar(pe.left, var_name) or self.exprReferencesVar(pe.right, var_name),
            .SpreadExpr => |se| self.exprReferencesVar(se.operand, var_name),
            .SplatExpr => |se| self.exprReferencesVar(se.expr, var_name),
            .NullCoalesceExpr => |nc| self.exprReferencesVar(nc.left, var_name) or self.exprReferencesVar(nc.right, var_name),
            .SafeNavExpr => |sn| self.exprReferencesVar(sn.object, var_name),
            .ElvisExpr => |ee| self.exprReferencesVar(ee.left, var_name) or self.exprReferencesVar(ee.right, var_name),
            .SafeIndexExpr => |si| self.exprReferencesVar(si.object, var_name) or self.exprReferencesVar(si.index, var_name),
            .AwaitExpr => |ae| self.exprReferencesVar(ae.expression, var_name),
            .SpawnExpr => |sp| self.exprReferencesVar(sp.expression, var_name),
            .ReturnExpr => |re| if (re.value) |v| self.exprReferencesVar(v, var_name) else false,
            else => false,
        };
    }

    fn markEscapesInStmt(self: *EscapeAnalyzer, stmt: *const ast.Stmt, status: EscapeStatus) anyerror!void {
        switch (stmt.*) {
            .LetDecl => |ld| {
                if (ld.value) |init_e| try self.markEscapesInExpr(init_e, status);
            },
            .ExprStmt => |e| try self.markEscapesInExpr(e, status),
            .ReturnStmt => |r| {
                if (r.value) |e| try self.markEscapesInExpr(e, status);
            },
            .IfStmt => |i| {
                try self.markEscapesInExpr(i.condition, status);
                for (i.then_block.statements) |*s| try self.markEscapesInStmt(s, status);
                if (i.else_block) |eb| {
                    for (eb.statements) |*s| try self.markEscapesInStmt(s, status);
                }
            },
            .WhileStmt => |w| {
                try self.markEscapesInExpr(w.condition, status);
                for (w.body.statements) |*s| try self.markEscapesInStmt(s, status);
            },
            .ForStmt => |f| {
                try self.markEscapesInExpr(f.iterable, status);
                for (f.body.statements) |*s| try self.markEscapesInStmt(s, status);
            },
            .MatchStmt => |ms| {
                try self.markEscapesInExpr(ms.value, status);
                for (ms.arms) |arm| {
                    if (arm.guard) |g| try self.markEscapesInExpr(g, status);
                    try self.markEscapesInExpr(arm.body, status);
                }
            },
            .SwitchStmt => |sw| {
                try self.markEscapesInExpr(sw.value, status);
                for (sw.cases) |case| {
                    for (case.patterns) |pat| try self.markEscapesInExpr(pat, status);
                    for (case.body) |*s| try self.markEscapesInStmt(s, status);
                }
            },
            .BlockStmt => |b| {
                for (b.statements) |*s| try self.markEscapesInStmt(s, status);
            },
            else => {},
        }
    }

    fn markEscapesInExpr(self: *EscapeAnalyzer, expr: *ast.Expr, status: EscapeStatus) anyerror!void {
        switch (expr.*) {
            .Identifier => |id| {
                try self.escape_info.put(id.name, status);
                if (status != .NoEscape) {
                    try self.escaping_vars.put(id.name, {});
                }
            },
            .UnaryExpr => |un| try self.markEscapesInExpr(un.operand, status),
            .BinaryExpr => |bin| {
                try self.markEscapesInExpr(bin.left, status);
                try self.markEscapesInExpr(bin.right, status);
            },
            .AssignmentExpr => |assign| {
                try self.markEscapesInExpr(assign.target, status);
                try self.markEscapesInExpr(assign.value, status);
            },
            .CallExpr => |call| {
                try self.markEscapesInExpr(call.callee, status);
                for (call.args) |arg| {
                    try self.markEscapesInExpr(arg, status);
                }
                for (call.named_args) |na| {
                    try self.markEscapesInExpr(na.value, status);
                }
            },
            .StaticCallExpr => |sc| {
                for (sc.args) |arg| try self.markEscapesInExpr(arg, status);
                for (sc.named_args) |na| try self.markEscapesInExpr(na.value, status);
            },
            .MemberExpr => |m| try self.markEscapesInExpr(m.object, status),
            .IndexExpr => |idx| {
                try self.markEscapesInExpr(idx.array, status);
                try self.markEscapesInExpr(idx.index, status);
            },
            .SliceExpr => |se| {
                try self.markEscapesInExpr(se.array, status);
                if (se.start) |s| try self.markEscapesInExpr(s, status);
                if (se.end) |e| try self.markEscapesInExpr(e, status);
            },
            .StructLiteral => |sl| {
                for (sl.fields) |f| try self.markEscapesInExpr(f.value, status);
            },
            .AnonymousStruct => |as| {
                for (as.fields) |f| try self.markEscapesInExpr(f.value, status);
            },
            .InterpolatedString => |is| {
                for (is.expressions) |*sub| try self.markEscapesInExpr(sub, status);
            },
            .TupleStructLiteral => |tsl| {
                for (tsl.values) |v| try self.markEscapesInExpr(v, status);
            },
            .ArrayLiteral => |arr| {
                for (arr.elements) |el| try self.markEscapesInExpr(el, status);
            },
            .ArrayRepeat => |rep| {
                try self.markEscapesInExpr(rep.value, status);
                if (rep.count_expr) |c| try self.markEscapesInExpr(c, status);
            },
            .TupleExpr => |tup| {
                for (tup.elements) |el| try self.markEscapesInExpr(el, status);
            },
            .MapLiteral => |ml| {
                for (ml.entries) |e| {
                    try self.markEscapesInExpr(e.key, status);
                    try self.markEscapesInExpr(e.value, status);
                }
            },
            .IfExpr => |ie| {
                try self.markEscapesInExpr(ie.condition, status);
                try self.markEscapesInExpr(ie.then_branch, status);
                try self.markEscapesInExpr(ie.else_branch, status);
            },
            .TernaryExpr => |te| {
                try self.markEscapesInExpr(te.condition, status);
                try self.markEscapesInExpr(te.true_val, status);
                try self.markEscapesInExpr(te.false_val, status);
            },
            .MatchExpr => |me| {
                try self.markEscapesInExpr(me.value, status);
                for (me.arms) |arm| {
                    if (arm.guard) |g| try self.markEscapesInExpr(g, status);
                    try self.markEscapesInExpr(arm.body, status);
                }
            },
            .BlockExpr => |be| {
                for (be.statements) |*s| try self.markEscapesInStmt(s, status);
            },
            .ClosureExpr => |cl| {
                switch (cl.body) {
                    .Expression => |e| try self.markEscapesInExpr(e, status),
                    .Block => |b| {
                        for (b.statements) |*s| try self.markEscapesInStmt(s, status);
                    },
                }
            },
            .TryExpr => |te| {
                try self.markEscapesInExpr(te.operand, status);
                if (te.else_branch) |eb| try self.markEscapesInExpr(eb, status);
            },
            .TypeCastExpr => |tc| try self.markEscapesInExpr(tc.value, status),
            .RangeExpr => |re| {
                try self.markEscapesInExpr(re.start, status);
                try self.markEscapesInExpr(re.end, status);
                if (re.step) |s| try self.markEscapesInExpr(s, status);
            },
            .PipeExpr => |pe| {
                try self.markEscapesInExpr(pe.left, status);
                try self.markEscapesInExpr(pe.right, status);
            },
            .SpreadExpr => |se| try self.markEscapesInExpr(se.operand, status),
            .NullCoalesceExpr => |nc| {
                try self.markEscapesInExpr(nc.left, status);
                try self.markEscapesInExpr(nc.right, status);
            },
            .SafeNavExpr => |sn| try self.markEscapesInExpr(sn.object, status),
            .ElvisExpr => |ee| {
                try self.markEscapesInExpr(ee.left, status);
                try self.markEscapesInExpr(ee.right, status);
            },
            .SafeIndexExpr => |si| {
                try self.markEscapesInExpr(si.object, status);
                try self.markEscapesInExpr(si.index, status);
            },
            .AwaitExpr => |ae| try self.markEscapesInExpr(ae.expression, status),
            .SpawnExpr => |sp| try self.markEscapesInExpr(sp.expression, status),
            .ReturnExpr => |re| {
                if (re.value) |v| try self.markEscapesInExpr(v, status);
            },
            else => {},
        }
    }

    pub fn getEscapeStatus(self: *EscapeAnalyzer, var_name: []const u8) EscapeStatus {
        return self.escape_info.get(var_name) orelse .Unknown;
    }

    pub fn canStackAllocate(self: *EscapeAnalyzer, var_name: []const u8) bool {
        return self.getEscapeStatus(var_name) == .NoEscape;
    }

    pub fn printStats(self: *EscapeAnalyzer) void {
        std.debug.print("\n=== Escape Analysis Statistics ===\n", .{});
        std.debug.print("Stack-eligible allocations: {d}\n", .{self.stack_eligible});
        std.debug.print("Heap-required allocations:  {d}\n", .{self.heap_required});

        if (self.stack_eligible + self.heap_required > 0) {
            const total = @as(f64, @floatFromInt(self.stack_eligible + self.heap_required));
            const pct = @as(f64, @floatFromInt(self.stack_eligible)) / total * 100.0;
            std.debug.print("Stack allocation rate:      {d:.1}%\n", .{pct});
        }

        std.debug.print("==================================\n\n", .{});
    }
};

/// Lifetime analysis for borrow checking optimization
pub const LifetimeAnalyzer = struct {
    allocator: std.mem.Allocator,
    /// Map from variable to its lifetime bounds
    lifetimes: std.StringHashMap(Lifetime),

    pub const Lifetime = struct {
        start: usize, // Statement index where lifetime begins
        end: usize, // Statement index where lifetime ends
        scope_depth: usize,
    };

    pub fn init(allocator: std.mem.Allocator) LifetimeAnalyzer {
        return .{
            .allocator = allocator,
            .lifetimes = std.StringHashMap(Lifetime).init(allocator),
        };
    }

    pub fn deinit(self: *LifetimeAnalyzer) void {
        self.lifetimes.deinit();
    }

    pub fn analyze(self: *LifetimeAnalyzer, program: *ast.Program) !void {
        for (program.statements, 0..) |*stmt, i| {
            try self.analyzeStmt(stmt, i, 0);
        }
    }

    fn analyzeStmt(self: *LifetimeAnalyzer, stmt: *ast.Stmt, index: usize, scope_depth: usize) !void {
        switch (stmt.*) {
            .LetDecl => |let_decl| {
                if (let_decl.value) |init_expr| {
                    self.recordExprUses(init_expr, index);
                }
                try self.lifetimes.put(let_decl.name, .{
                    .start = index,
                    .end = index,
                    .scope_depth = scope_depth,
                });
            },
            .ExprStmt => |expr| self.recordExprUses(expr, index),
            .ReturnStmt => |ret| {
                if (ret.value) |e| self.recordExprUses(e, index);
            },
            .IfStmt => |if_stmt| {
                self.recordExprUses(if_stmt.condition, index);
                for (if_stmt.then_block.statements, 0..) |*s, i| {
                    try self.analyzeStmt(s, index + i + 1, scope_depth + 1);
                }
                if (if_stmt.else_block) |eb| {
                    for (eb.statements, 0..) |*s, i| {
                        try self.analyzeStmt(s, index + i + 1, scope_depth + 1);
                    }
                }
            },
            .WhileStmt => |w| {
                self.recordExprUses(w.condition, index);
                for (w.body.statements, 0..) |*s, i| {
                    try self.analyzeStmt(s, index + i + 1, scope_depth + 1);
                }
            },
            .FnDecl => |func| {
                for (func.body.statements, 0..) |*body_stmt, i| {
                    try self.analyzeStmt(body_stmt, i, scope_depth + 1);
                }
            },
            else => {},
        }
    }

    fn recordExprUses(self: *LifetimeAnalyzer, expr: *const ast.Expr, index: usize) void {
        switch (expr.*) {
            .Identifier => |id| {
                if (self.lifetimes.getPtr(id.name)) |lt| {
                    if (index > lt.end) lt.end = index;
                }
            },
            .BinaryExpr => |bin| {
                self.recordExprUses(bin.left, index);
                self.recordExprUses(bin.right, index);
            },
            .UnaryExpr => |un| self.recordExprUses(un.operand, index),
            .CallExpr => |call| {
                self.recordExprUses(call.callee, index);
                for (call.args) |arg| self.recordExprUses(arg, index);
                for (call.named_args) |na| self.recordExprUses(na.value, index);
            },
            .AssignmentExpr => |assign| {
                self.recordExprUses(assign.target, index);
                self.recordExprUses(assign.value, index);
            },
            else => {},
        }
    }

    pub fn getLifetime(self: *LifetimeAnalyzer, var_name: []const u8) ?Lifetime {
        return self.lifetimes.get(var_name);
    }

    pub fn lifetimesOverlap(self: *LifetimeAnalyzer, var1: []const u8, var2: []const u8) bool {
        const lt1 = self.getLifetime(var1) orelse return false;
        const lt2 = self.getLifetime(var2) orelse return false;

        return !(lt1.end < lt2.start or lt2.end < lt1.start);
    }
};

/// Register allocation using graph coloring
pub const RegisterAllocator = struct {
    allocator: std.mem.Allocator,
    /// Interference graph (content-hashed by variable name, never slice pointer identity)
    interference: std.StringHashMap(std.StringHashMap(void)),
    /// Register assignment
    assignment: std.StringHashMap(usize),
    /// Number of available registers
    num_registers: usize,

    pub fn init(allocator: std.mem.Allocator, num_registers: usize) RegisterAllocator {
        return .{
            .allocator = allocator,
            .interference = std.StringHashMap(std.StringHashMap(void)).init(allocator),
            .assignment = std.StringHashMap(usize).init(allocator),
            .num_registers = num_registers,
        };
    }

    pub fn deinit(self: *RegisterAllocator) void {
        var it = self.interference.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.deinit();
        }
        self.interference.deinit();
        self.assignment.deinit();
    }

    pub fn addInterference(self: *RegisterAllocator, var1: []const u8, var2: []const u8) !void {
        const entry1 = try self.interference.getOrPut(var1);
        if (!entry1.found_existing) {
            entry1.value_ptr.* = std.StringHashMap(void).init(self.allocator);
        }
        try entry1.value_ptr.put(var2, {});

        const entry2 = try self.interference.getOrPut(var2);
        if (!entry2.found_existing) {
            entry2.value_ptr.* = std.StringHashMap(void).init(self.allocator);
        }
        try entry2.value_ptr.put(var1, {});
    }

    pub fn allocateRegisters(self: *RegisterAllocator) !void {
        // Simplified graph coloring
        // Real implementation would use Chaitin's algorithm

        var it = self.interference.iterator();
        while (it.next()) |entry| {
            const var_name = entry.key_ptr.*;
            const neighbors = entry.value_ptr.*;

            // Find available register (color)
            var color: usize = 0;
            while (color < self.num_registers) : (color += 1) {
                var available = true;

                var neighbor_it = neighbors.iterator();
                while (neighbor_it.next()) |neighbor| {
                    if (self.assignment.get(neighbor.key_ptr.*)) |neighbor_color| {
                        if (neighbor_color == color) {
                            available = false;
                            break;
                        }
                    }
                }

                if (available) {
                    try self.assignment.put(var_name, color);
                    break;
                }
            }

            // If no register available, spill to memory
            if (color == self.num_registers) {
                try self.assignment.put(var_name, std.math.maxInt(usize));
            }
        }
    }

    pub fn getRegister(self: *RegisterAllocator, var_name: []const u8) ?usize {
        return self.assignment.get(var_name);
    }

    pub fn isSpilled(self: *RegisterAllocator, var_name: []const u8) bool {
        if (self.assignment.get(var_name)) |reg| {
            return reg == std.math.maxInt(usize);
        }
        return false;
    }
};
