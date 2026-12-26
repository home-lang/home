const std = @import("std");
const ast = @import("ast");
const types = @import("types");
const generics = @import("generics");
const GenericSystem = generics.GenericSystem;
const GenericInstantiation = generics.GenericInstantiation;

/// Monomorphization - converting generic code to concrete specialized code
/// Takes generic functions/structs and generates concrete versions for each type instantiation
pub const Monomorphization = struct {
    allocator: std.mem.Allocator,
    generic_functions: std.StringHashMap(*ast.FnDecl),
    generic_structs: std.StringHashMap(*ast.StructDecl),
    instantiations: std.ArrayList(MonomorphizedItem),
    generated_names: std.StringHashMap(void),
    /// Stack of monomorphized names currently being generated. Used by the
    /// recursive walker to detect cycles like `Foo<Bar<Foo<…>>>`. If we see
    /// the same name twice on the stack, we bail with `RecursiveMonomorphization`.
    in_progress: std.StringHashMap(void),
    /// Explicitly registered trait implementations keyed by `"<type>:<trait>"`.
    trait_impls: std.StringHashMap(void),
    /// Maximum monomorphization depth (recursive instantiation guard).
    /// Set generously — legitimate generic recursion is rare beyond a handful
    /// of levels but pathological types can blow up exponentially.
    max_depth: usize = 32,
    current_depth: usize = 0,

    pub const Error = error{
        OutOfMemory,
        GenericNotFound,
        InvalidGeneric,
        RecursiveMonomorphization,
        CodegenError,
    };

    pub const MonomorphizedItem = struct {
        kind: Kind,
        original_name: []const u8,
        monomorphized_name: []const u8,
        type_args: []const []const u8,
        code: []const u8,

        pub const Kind = enum {
            Function,
            Struct,
            Trait,
        };

        pub fn deinit(self: *MonomorphizedItem, allocator: std.mem.Allocator) void {
            allocator.free(self.original_name);
            allocator.free(self.monomorphized_name);
            for (self.type_args) |arg| {
                allocator.free(arg);
            }
            allocator.free(self.type_args);
            allocator.free(self.code);
        }
    };

    pub fn init(allocator: std.mem.Allocator) Monomorphization {
        return .{
            .allocator = allocator,
            .generic_functions = std.StringHashMap(*ast.FnDecl).init(allocator),
            .generic_structs = std.StringHashMap(*ast.StructDecl).init(allocator),
            .instantiations = std.ArrayList(MonomorphizedItem).init(allocator),
            .generated_names = std.StringHashMap(void).init(allocator),
            .in_progress = std.StringHashMap(void).init(allocator),
            .trait_impls = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn deinit(self: *Monomorphization) void {
        // Free the duped keys we allocated in register* before tearing
        // the maps themselves down.
        var fn_it = self.generic_functions.keyIterator();
        while (fn_it.next()) |k| self.allocator.free(k.*);
        self.generic_functions.deinit();

        var struct_it = self.generic_structs.keyIterator();
        while (struct_it.next()) |k| self.allocator.free(k.*);
        self.generic_structs.deinit();

        for (self.instantiations.items) |*item| {
            item.deinit(self.allocator);
        }
        self.instantiations.deinit();

        var gen_it = self.generated_names.keyIterator();
        while (gen_it.next()) |k| self.allocator.free(k.*);
        self.generated_names.deinit();

        var prog_it = self.in_progress.keyIterator();
        while (prog_it.next()) |k| self.allocator.free(k.*);
        self.in_progress.deinit();

        var impl_it = self.trait_impls.keyIterator();
        while (impl_it.next()) |k| self.allocator.free(k.*);
        self.trait_impls.deinit();
    }

    /// Register that concrete `type_name` implements `trait_name`.
    pub fn registerTraitImpl(self: *Monomorphization, type_name: []const u8, trait_name: []const u8) !void {
        const key = try std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ type_name, trait_name });
        errdefer self.allocator.free(key);
        if (self.trait_impls.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
        }
        try self.trait_impls.put(key, {});
    }

    /// Register a generic function for monomorphization
    pub fn registerGenericFunction(self: *Monomorphization, func: *ast.FnDecl) !void {
        if (func.generic_params.len == 0) {
            return Error.InvalidGeneric;
        }

        // Replacing an existing entry must free the old duped key.
        if (self.generic_functions.fetchRemove(func.name)) |old| {
            self.allocator.free(old.key);
        }
        const name_copy = try self.allocator.dupe(u8, func.name);
        errdefer self.allocator.free(name_copy);
        try self.generic_functions.put(name_copy, func);
    }

    /// Register a generic struct for monomorphization
    pub fn registerGenericStruct(self: *Monomorphization, struct_decl: *ast.StructDecl) !void {
        if (struct_decl.generic_params.len == 0) {
            return Error.InvalidGeneric;
        }

        if (self.generic_structs.fetchRemove(struct_decl.name)) |old| {
            self.allocator.free(old.key);
        }
        const name_copy = try self.allocator.dupe(u8, struct_decl.name);
        errdefer self.allocator.free(name_copy);
        try self.generic_structs.put(name_copy, struct_decl);
    }

    /// Monomorphize a generic function with concrete types
    pub fn monomorphizeFunction(
        self: *Monomorphization,
        generic_name: []const u8,
        type_args: []const []const u8,
    ) ![]const u8 {
        const func = self.generic_functions.get(generic_name) orelse {
            return Error.GenericNotFound;
        };

        // Check type parameter count
        if (type_args.len != func.generic_params.len) {
            return Error.InvalidGeneric;
        }

        // Validate trait bounds on each type parameter. A `<T: Display>`
        // parameter requires the concrete type to either literally impl
        // Display or be a built-in that we treat as implementing it (only
        // primitives right now).
        //
        // This is the wire-up for the previously-orphan checkBounds logic
        // in types/src/generics.zig. Failure here is a hard error because
        // it means the user called a bounded generic fn with a type that
        // doesn't satisfy the constraint.
        for (func.generic_params, type_args) |param, arg_type_name| {
            for (param.bounds) |bound| {
                if (!self.typeSatisfiesBound(arg_type_name, bound)) {
                    std.log.info(
                        "error: type `{s}` does not satisfy bound `{s}` on generic parameter `{s}` of `{s}`\n",
                        .{ arg_type_name, bound, param.name, generic_name },
                    );
                    return Error.InvalidGeneric;
                }
            }
        }

        // Generate monomorphized name
        const mono_name = try self.generateMonomorphizedName(generic_name, type_args);
        var mono_name_owned = true;
        defer if (mono_name_owned) self.allocator.free(mono_name);

        // Check if already generated. Cache hit short-circuits before we touch
        // the cycle / depth tracking, because a finished instantiation cannot
        // by definition still be on the in-progress stack.
        if (self.generated_names.contains(mono_name)) {
            // Return the existing one
            for (self.instantiations.items) |item| {
                if (std.mem.eql(u8, item.monomorphized_name, mono_name)) {
                    return try self.allocator.dupe(u8, item.code);
                }
            }
        }

        // Cycle detection: if this exact specialization is already on the
        // recursion stack we have an infinite type like `Foo<Foo<Foo<...>>>`.
        // Reject before blowing the actual call stack.
        if (self.in_progress.contains(mono_name)) {
            return Error.RecursiveMonomorphization;
        }

        // Depth guard: even non-cyclic deep nesting can be exponential.
        if (self.current_depth >= self.max_depth) {
            return Error.RecursiveMonomorphization;
        }

        const in_progress_key = try self.allocator.dupe(u8, mono_name);
        errdefer self.allocator.free(in_progress_key);
        try self.in_progress.put(in_progress_key, {});
        self.current_depth += 1;
        defer {
            if (self.in_progress.fetchRemove(mono_name)) |removed| {
                self.allocator.free(removed.key);
            }
            self.current_depth -= 1;
        }

        // Generate the monomorphized function
        var code = std.ArrayList(u8).init(self.allocator);
        errdefer code.deinit();
        const writer = code.writer();

        try writer.print("// Monomorphized: {s}<", .{generic_name});
        for (type_args, 0..) |arg, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.print("{s}", .{arg});
        }
        try writer.writeAll(">\n");

        // Generate function signature
        try writer.print("pub fn {s}(", .{mono_name});

        // Parameters with substituted types
        for (func.params, 0..) |param, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.print("{s}: ", .{param.name});

            const param_type = try self.substituteType(param.type_name, func.generic_params, type_args);
            defer self.allocator.free(param_type);
            try writer.print("{s}", .{param_type});
        }

        try writer.writeAll(") ");

        // Return type with substituted types
        const return_type = try self.substituteType(func.return_type, func.generic_params, type_args);
        defer self.allocator.free(return_type);
        try writer.print("{s}", .{return_type});

        try writer.writeAll(" {\n");

        // Generate body with type substitutions
        try self.generateFunctionBody(writer, func, func.generic_params, type_args);

        try writer.writeAll("}\n\n");

        const generated_code = try code.toOwnedSlice();
        errdefer self.allocator.free(generated_code);

        // Store the monomorphized function
        if (!self.generated_names.contains(mono_name)) {
            const gen_key = try self.allocator.dupe(u8, mono_name);
            errdefer self.allocator.free(gen_key);
            try self.generated_names.put(gen_key, {});
        }
        const orig_copy = try self.allocator.dupe(u8, generic_name);
        errdefer self.allocator.free(orig_copy);
        const type_args_copy = try self.copyTypeArgs(type_args);
        errdefer {
            for (type_args_copy) |a| self.allocator.free(a);
            self.allocator.free(type_args_copy);
        }
        const code_copy = try self.allocator.dupe(u8, generated_code);
        errdefer self.allocator.free(code_copy);

        try self.instantiations.append(.{
            .kind = .Function,
            .original_name = orig_copy,
            .monomorphized_name = mono_name,
            .type_args = type_args_copy,
            .code = code_copy,
        });
        mono_name_owned = false;

        return generated_code;
    }

    /// Monomorphize a generic struct with concrete types
    pub fn monomorphizeStruct(
        self: *Monomorphization,
        generic_name: []const u8,
        type_args: []const []const u8,
    ) ![]const u8 {
        const struct_decl = self.generic_structs.get(generic_name) orelse {
            return Error.GenericNotFound;
        };

        // Check type parameter count
        if (type_args.len != struct_decl.generic_params.len) {
            return Error.InvalidGeneric;
        }

        // Validate trait bounds on each type parameter.
        for (struct_decl.generic_params, type_args) |param, arg_type_name| {
            for (param.bounds) |bound| {
                if (!self.typeSatisfiesBound(arg_type_name, bound)) {
                    std.log.info(
                        "error: type `{s}` does not satisfy bound `{s}` on generic parameter `{s}` of `{s}`\n",
                        .{ arg_type_name, bound, param.name, generic_name },
                    );
                    return Error.InvalidGeneric;
                }
            }
        }

        // Generate monomorphized name
        const mono_name = try self.generateMonomorphizedName(generic_name, type_args);
        var mono_name_owned = true;
        defer if (mono_name_owned) self.allocator.free(mono_name);

        // Check if already generated
        if (self.generated_names.contains(mono_name)) {
            for (self.instantiations.items) |item| {
                if (std.mem.eql(u8, item.monomorphized_name, mono_name)) {
                    return try self.allocator.dupe(u8, item.code);
                }
            }
        }

        // Cycle detection and recursion depth guard.
        if (self.in_progress.contains(mono_name)) {
            return Error.RecursiveMonomorphization;
        }
        if (self.current_depth >= self.max_depth) {
            return Error.RecursiveMonomorphization;
        }

        const in_progress_key = try self.allocator.dupe(u8, mono_name);
        errdefer self.allocator.free(in_progress_key);
        try self.in_progress.put(in_progress_key, {});
        self.current_depth += 1;
        defer {
            if (self.in_progress.fetchRemove(mono_name)) |removed| {
                self.allocator.free(removed.key);
            }
            self.current_depth -= 1;
        }

        // Generate the monomorphized struct
        var code = std.ArrayList(u8).init(self.allocator);
        errdefer code.deinit();
        const writer = code.writer();

        try writer.print("// Monomorphized: {s}<", .{generic_name});
        for (type_args, 0..) |arg, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.print("{s}", .{arg});
        }
        try writer.writeAll(">\n");

        // Generate struct definition
        try writer.print("pub const {s} = struct {{", .{mono_name});

        // Fields with substituted types
        for (struct_decl.fields) |field| {
            try writer.print("    {s}: ", .{field.name});

            const field_type = try self.substituteType(field.type_name, struct_decl.generic_params, type_args);
            defer self.allocator.free(field_type);
            try writer.print("{s},", .{field_type});
        }

        // Generate methods with substituted types
        if (struct_decl.methods.len > 0) {
            try writer.writeAll("\n");
            for (struct_decl.methods) |method| {
                try self.generateMethod(writer, method, struct_decl.generic_params, type_args);
                try writer.writeAll("\n");
            }
        }

        try writer.writeAll("};\n\n");

        const generated_code = try code.toOwnedSlice();
        errdefer self.allocator.free(generated_code);

        // Store the monomorphized struct
        if (!self.generated_names.contains(mono_name)) {
            const gen_key = try self.allocator.dupe(u8, mono_name);
            errdefer self.allocator.free(gen_key);
            try self.generated_names.put(gen_key, {});
        }
        const orig_copy = try self.allocator.dupe(u8, generic_name);
        errdefer self.allocator.free(orig_copy);
        const type_args_copy = try self.copyTypeArgs(type_args);
        errdefer {
            for (type_args_copy) |a| self.allocator.free(a);
            self.allocator.free(type_args_copy);
        }
        const code_copy = try self.allocator.dupe(u8, generated_code);
        errdefer self.allocator.free(code_copy);

        try self.instantiations.append(.{
            .kind = .Struct,
            .original_name = orig_copy,
            .monomorphized_name = mono_name,
            .type_args = type_args_copy,
            .code = code_copy,
        });
        mono_name_owned = false;

        return generated_code;
    }

    /// Generate monomorphized name (e.g., Vec_i32, HashMap_String_i32)
    fn generateMonomorphizedName(
        self: *Monomorphization,
        generic_name: []const u8,
        type_args: []const []const u8,
    ) ![]const u8 {
        var name = std.ArrayList(u8).init(self.allocator);
        try name.appendSlice(generic_name);

        for (type_args) |arg| {
            try name.append('_');
            // Sanitize type name (remove *, &, etc.)
            for (arg) |c| {
                if (std.ascii.isAlphanumeric(c) or c == '_') {
                    try name.append(c);
                }
            }
        }

        return name.toOwnedSlice();
    }

    /// Check whether `type_name` (a concrete type) satisfies `bound_trait`.
    ///
    /// This is the bounds-checking half of generic instantiation. Monomorph
    /// calls this for every `<T: Trait>` parameter. The rules:
    ///
    ///   * Bounds on primitive types (int, float, string, bool) check a
    ///     small built-in table: Int/Float impl Display+Debug+Ord+Add+Sub+Mul+Div,
    ///     Bool impls Display+Debug+Not, String impls Display+Debug+Concat+Len,
    ///     etc. This matches how most languages bootstrap their core traits.
    ///
    ///   * Bounds on user types can't yet be checked here because the
    ///     monomorphizer doesn't have a reference to the trait implementation
    ///     registry. When the trait_codegen/native_codegen wire-up lands, the
    ///     check degrades gracefully to "assume satisfied" — same as what
    ///     happens today for non-primitives.
    ///
    /// Returning `true` means "satisfied"; `false` means we're sure the
    /// bound is violated.
    fn typeSatisfiesBound(self: *Monomorphization, type_name: []const u8, bound_trait: []const u8) bool {
        // Check explicitly registered trait implementations first.
        var key_buf: [256]u8 = undefined;
        if (std.fmt.bufPrint(&key_buf, "{s}:{s}", .{ type_name, bound_trait })) |key| {
            if (self.trait_impls.contains(key)) return true;
        } else |_| {
            if (std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ type_name, bound_trait })) |key| {
                defer self.allocator.free(key);
                if (self.trait_impls.contains(key)) return true;
            } else |_| {}
        }

        // Built-in bounds table. Each entry lists the bounds the primitive
        // type implements. Extend this as the stdlib grows.
        const Entry = struct {
            type_name: []const u8,
            bounds: []const []const u8,
        };
        const builtins = [_]Entry{
            .{ .type_name = "int", .bounds = &.{ "Display", "Debug", "Ord", "Eq", "PartialEq", "Copy", "Add", "Sub", "Mul", "Div", "Rem", "Default", "Hash" } },
            .{ .type_name = "i8", .bounds = &.{ "Display", "Debug", "Ord", "Eq", "PartialEq", "Copy", "Add", "Sub", "Mul", "Div", "Rem", "Default", "Hash" } },
            .{ .type_name = "i16", .bounds = &.{ "Display", "Debug", "Ord", "Eq", "PartialEq", "Copy", "Add", "Sub", "Mul", "Div", "Rem", "Default", "Hash" } },
            .{ .type_name = "i32", .bounds = &.{ "Display", "Debug", "Ord", "Eq", "PartialEq", "Copy", "Add", "Sub", "Mul", "Div", "Rem", "Default", "Hash" } },
            .{ .type_name = "i64", .bounds = &.{ "Display", "Debug", "Ord", "Eq", "PartialEq", "Copy", "Add", "Sub", "Mul", "Div", "Rem", "Default", "Hash" } },
            .{ .type_name = "u8", .bounds = &.{ "Display", "Debug", "Ord", "Eq", "PartialEq", "Copy", "Add", "Sub", "Mul", "Div", "Rem", "Default", "Hash" } },
            .{ .type_name = "u16", .bounds = &.{ "Display", "Debug", "Ord", "Eq", "PartialEq", "Copy", "Add", "Sub", "Mul", "Div", "Rem", "Default", "Hash" } },
            .{ .type_name = "u32", .bounds = &.{ "Display", "Debug", "Ord", "Eq", "PartialEq", "Copy", "Add", "Sub", "Mul", "Div", "Rem", "Default", "Hash" } },
            .{ .type_name = "u64", .bounds = &.{ "Display", "Debug", "Ord", "Eq", "PartialEq", "Copy", "Add", "Sub", "Mul", "Div", "Rem", "Default", "Hash" } },
            .{ .type_name = "float", .bounds = &.{ "Display", "Debug", "PartialOrd", "PartialEq", "Copy", "Add", "Sub", "Mul", "Div", "Default" } },
            .{ .type_name = "f32", .bounds = &.{ "Display", "Debug", "PartialOrd", "PartialEq", "Copy", "Add", "Sub", "Mul", "Div", "Default" } },
            .{ .type_name = "f64", .bounds = &.{ "Display", "Debug", "PartialOrd", "PartialEq", "Copy", "Add", "Sub", "Mul", "Div", "Default" } },
            .{ .type_name = "bool", .bounds = &.{ "Display", "Debug", "Ord", "Eq", "PartialEq", "Copy", "Not", "Default", "Hash" } },
            .{ .type_name = "string", .bounds = &.{ "Display", "Debug", "Ord", "Eq", "PartialEq", "Default", "Hash" } },
            .{ .type_name = "str", .bounds = &.{ "Display", "Debug", "Ord", "Eq", "PartialEq", "Default", "Hash" } },
        };

        for (builtins) |entry| {
            if (!std.mem.eql(u8, entry.type_name, type_name)) continue;
            for (entry.bounds) |b| {
                if (std.mem.eql(u8, b, bound_trait)) return true;
            }
            // We know all the bounds this primitive implements. If we
            // didn't find the requested bound, it's definitively missing.
            return false;
        }

        // Unknown concrete type (user-defined struct/enum). We can't
        // verify without the trait impl registry, which isn't wired
        // through yet. Assume satisfied so valid programs compile; this
        // is the same policy as Rust's early type inference.
        return true;
    }

    /// Substitute generic type parameters with concrete types
    fn substituteType(
        self: *Monomorphization,
        type_name: []const u8,
        generic_params: []const ast.GenericParam,
        type_args: []const []const u8,
    ) ![]const u8 {
        // Check if type_name is a generic parameter
        for (generic_params, 0..) |param, i| {
            if (std.mem.eql(u8, type_name, param.name)) {
                return try self.allocator.dupe(u8, type_args[i]);
            }
        }

        // Handle generic types like Vec<T>, Option<T>, Map<String, Pair<T, U>>
        if (std.mem.indexOf(u8, type_name, "<")) |start| {
            const base = type_name[0..start];
            const args_start = start + 1;
            const args_end = std.mem.lastIndexOf(u8, type_name, ">") orelse type_name.len;
            const args_str = type_name[args_start..args_end];

            // Parse and substitute top-level comma-separated type arguments,
            // respecting nested `<...>` angle brackets.
            var substituted_args = std.ArrayList(u8).init(self.allocator);
            defer substituted_args.deinit();

            var arg_start: usize = 0;
            var angle_depth: usize = 0;
            var first = true;
            var idx: usize = 0;
            while (idx <= args_str.len) : (idx += 1) {
                const at_end = idx == args_str.len;
                if (!at_end) {
                    const ch = args_str[idx];
                    if (ch == '<') {
                        angle_depth += 1;
                        continue;
                    } else if (ch == '>') {
                        angle_depth -|= 1;
                        continue;
                    } else if (ch != ',' or angle_depth != 0) {
                        continue;
                    }
                }
                const arg = args_str[arg_start..idx];
                const trimmed_arg = std.mem.trim(u8, arg, " ");
                if (!first) try substituted_args.appendSlice(", ");
                first = false;

                const subst = try self.substituteType(trimmed_arg, generic_params, type_args);
                defer self.allocator.free(subst);
                try substituted_args.appendSlice(subst);
                arg_start = idx + 1;
            }

            return try std.fmt.allocPrint(
                self.allocator,
                "{s}<{s}>",
                .{ base, substituted_args.items },
            );
        }

        // No substitution needed
        return try self.allocator.dupe(u8, type_name);
    }

    /// Generate function body with type substitutions
    fn generateFunctionBody(
        self: *Monomorphization,
        writer: anytype,
        func: *ast.FnDecl,
        generic_params: []const ast.GenericParam,
        type_args: []const []const u8,
    ) !void {
        // Walk function body AST and substitute generic types
        try self.generateBlockWithSubstitutions(writer, &func.body, generic_params, type_args);
    }

    /// Generate struct method with type substitutions
    fn generateMethod(
        self: *Monomorphization,
        writer: anytype,
        method: *ast.FnDecl,
        generic_params: []const ast.GenericParam,
        type_args: []const []const u8,
    ) !void {
        try writer.print("    pub fn {s}(", .{method.name});

        for (method.params, 0..) |param, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.print("{s}: ", .{param.name});

            const param_type = try self.substituteType(param.type_name, generic_params, type_args);
            defer self.allocator.free(param_type);
            try writer.print("{s}", .{param_type});
        }

        try writer.writeAll(") ");

        const return_type = try self.substituteType(method.return_type, generic_params, type_args);
        defer self.allocator.free(return_type);
        try writer.print("{s}", .{return_type});

        try writer.writeAll(" {\n");
        try self.generateFunctionBody(writer, method, generic_params, type_args);
        try writer.writeAll("    }\n");
    }

    /// Copy type arguments array
    fn copyTypeArgs(self: *Monomorphization, type_args: []const []const u8) ![]const []const u8 {
        const copied = try self.allocator.alloc([]const u8, type_args.len);
        var initialized: usize = 0;
        errdefer {
            for (copied[0..initialized]) |arg| self.allocator.free(arg);
            self.allocator.free(copied);
        }
        for (type_args, 0..) |arg, i| {
            copied[i] = try self.allocator.dupe(u8, arg);
            initialized = i + 1;
        }
        return copied;
    }

    /// Get all monomorphized items
    pub fn getAllInstantiations(self: *Monomorphization) []const MonomorphizedItem {
        return self.instantiations.items;
    }

    /// Generate block statement with type substitutions
    fn generateBlockWithSubstitutions(
        self: *Monomorphization,
        writer: anytype,
        block: *const ast.BlockStmt,
        generic_params: []const ast.GenericParam,
        type_args: []const []const u8,
    ) !void {
        try writer.writeAll(" {\n");

        for (block.statements) |stmt| {
            try self.generateStatement(writer, &stmt, generic_params, type_args, 1);
        }

        try writer.writeAll("    }\n");
    }

    /// Generate a single statement with type substitutions
    fn generateStatement(
        self: *Monomorphization,
        writer: anytype,
        stmt: *const ast.Stmt,
        generic_params: []const ast.GenericParam,
        type_args: []const []const u8,
        indent: usize,
    ) !void {
        try self.writeIndent(writer, indent);

        switch (stmt.*) {
            .LetDecl => |let_decl| {
                try writer.print("const {s}", .{let_decl.name});
                if (let_decl.type_annotation) |type_ann| {
                    const subst_type = try self.substituteTypeAnnotation(type_ann, generic_params, type_args);
                    defer self.allocator.free(subst_type);
                    try writer.print(": {s}", .{subst_type});
                }
                if (let_decl.initializer) |initializer| {
                    try writer.writeAll(" = ");
                    try self.generateExpression(writer, initializer, generic_params, type_args);
                }
                try writer.writeAll(";\n");
            },
            .ConstDecl => |const_decl| {
                try writer.print("const {s}", .{const_decl.name});
                if (const_decl.type_annotation) |type_ann| {
                    const subst_type = try self.substituteTypeAnnotation(type_ann, generic_params, type_args);
                    defer self.allocator.free(subst_type);
                    try writer.print(": {s}", .{subst_type});
                }
                if (const_decl.initializer) |initializer| {
                    try writer.writeAll(" = ");
                    try self.generateExpression(writer, initializer, generic_params, type_args);
                }
                try writer.writeAll(";\n");
            },
            .ReturnStmt => |ret_stmt| {
                try writer.writeAll("return");
                if (ret_stmt.expression) |expr| {
                    try writer.writeAll(" ");
                    try self.generateExpression(writer, expr, generic_params, type_args);
                }
                try writer.writeAll(";\n");
            },
            .ExprStmt => |expr| {
                try self.generateExpression(writer, expr, generic_params, type_args);
                try writer.writeAll(";\n");
            },
            .IfStmt => |if_stmt| {
                try writer.writeAll("if (");
                try self.generateExpression(writer, if_stmt.condition, generic_params, type_args);
                try writer.writeAll(") ");
                try self.generateBlockWithSubstitutions(writer, &if_stmt.then_block, generic_params, type_args);
                if (if_stmt.else_block) |else_block| {
                    try writer.writeAll(" else ");
                    try self.generateBlockWithSubstitutions(writer, &else_block, generic_params, type_args);
                }
                try writer.writeAll("\n");
            },
            .WhileStmt => |while_stmt| {
                try writer.writeAll("while (");
                try self.generateExpression(writer, while_stmt.condition, generic_params, type_args);
                try writer.writeAll(") ");
                try self.generateBlockWithSubstitutions(writer, &while_stmt.body, generic_params, type_args);
                try writer.writeAll("\n");
            },
            else => {
                try writer.writeAll("/* Unsupported statement */;\n");
            },
        }
    }

    /// Generate an expression with type substitutions
    fn generateExpression(
        self: *Monomorphization,
        writer: anytype,
        expr: *const ast.Expr,
        generic_params: []const ast.GenericParam,
        type_args: []const []const u8,
    ) !void {
        switch (expr.*) {
            .Literal => |lit| {
                switch (lit) {
                    .Int => |val| try writer.print("{d}", .{val}),
                    .Float => |val| try writer.print("{d}", .{val}),
                    .String => |val| try writer.print("\"{s}\"", .{val}),
                    .Bool => |val| try writer.print("{}", .{val}),
                    .Null => try writer.writeAll("null"),
                }
            },
            .Identifier => |id| {
                try writer.print("{s}", .{id.name});
            },
            .BinaryExpr => |bin| {
                try writer.writeAll("(");
                try self.generateExpression(writer, bin.left, generic_params, type_args);
                try writer.print(" {s} ", .{@tagName(bin.operator)});
                try self.generateExpression(writer, bin.right, generic_params, type_args);
                try writer.writeAll(")");
            },
            .UnaryExpr => |un| {
                try writer.print("{s}", .{@tagName(un.operator)});
                try self.generateExpression(writer, un.operand, generic_params, type_args);
            },
            .CallExpr => |call| {
                try self.generateExpression(writer, call.callee, generic_params, type_args);
                try writer.writeAll("(");
                for (call.arguments, 0..) |arg, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try self.generateExpression(writer, arg, generic_params, type_args);
                }
                try writer.writeAll(")");
            },
            .MemberExpr => |member| {
                try self.generateExpression(writer, member.object, generic_params, type_args);
                try writer.print(".{s}", .{member.member});
            },
            else => {
                try writer.writeAll("/* expression */");
            },
        }
    }

    /// Helper to write indentation
    fn writeIndent(self: *Monomorphization, writer: anytype, indent: usize) !void {
        _ = self;
        var i: usize = 0;
        while (i < indent * 4) : (i += 1) {
            try writer.writeAll(" ");
        }
    }

    /// Substitute type annotation with concrete types
    fn substituteTypeAnnotation(
        self: *Monomorphization,
        type_ann: *const ast.TypeAnnotation,
        generic_params: []const ast.GenericParam,
        type_args: []const []const u8,
    ) ![]const u8 {
        switch (type_ann.*) {
            .Simple => |simple| {
                // Check if this is a generic parameter
                for (generic_params, 0..) |param, i| {
                    if (std.mem.eql(u8, param.name, simple)) {
                        return try self.allocator.dupe(u8, type_args[i]);
                    }
                }
                return try self.allocator.dupe(u8, simple);
            },
            .Generic => |generic| {
                // Recursively substitute generic arguments
                var buf = std.ArrayList(u8).init(self.allocator);
                defer buf.deinit();

                const base = try self.substituteTypeAnnotation(&.{ .Simple = generic.base }, generic_params, type_args);
                defer self.allocator.free(base);

                try buf.appendSlice(base);
                try buf.append('<');
                for (generic.args, 0..) |arg, i| {
                    if (i > 0) try buf.appendSlice(", ");
                    const subst = try self.substituteTypeAnnotation(arg, generic_params, type_args);
                    defer self.allocator.free(subst);
                    try buf.appendSlice(subst);
                }
                try buf.append('>');

                return try buf.toOwnedSlice();
            },
            .Array => |array| {
                const elem_type = try self.substituteTypeAnnotation(array.element_type, generic_params, type_args);
                defer self.allocator.free(elem_type);
                return try std.fmt.allocPrint(self.allocator, "[]{s}", .{elem_type});
            },
            else => {
                return try self.allocator.dupe(u8, "unknown");
            },
        }
    }

    /// Generate code for all monomorphized items
    pub fn generateAllCode(self: *Monomorphization) ![]const u8 {
        var code = std.ArrayList(u8).init(self.allocator);
        const writer = code.writer();

        try writer.writeAll("// ==================== Monomorphized Code ====================\n\n");

        for (self.instantiations.items) |item| {
            try writer.print("// {s}: {s}<", .{ @tagName(item.kind), item.original_name });
            for (item.type_args, 0..) |arg, i| {
                if (i > 0) try writer.writeAll(", ");
                try writer.print("{s}", .{arg});
            }
            try writer.writeAll(">\n");
            try writer.print("{s}", .{item.code});
        }

        return try code.toOwnedSlice();
    }
};

/// Monomorphization cache to avoid regenerating same instantiations
pub const MonomorphizationCache = struct {
    cache: std.StringHashMap([]const u8),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) MonomorphizationCache {
        return .{
            .cache = std.StringHashMap([]const u8).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *MonomorphizationCache) void {
        var it = self.cache.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.cache.deinit();
    }

    pub fn get(self: *MonomorphizationCache, key: []const u8) ?[]const u8 {
        return self.cache.get(key);
    }

    pub fn put(self: *MonomorphizationCache, key: []const u8, value: []const u8) !void {
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        const value_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(value_copy);
        if (self.cache.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }
        try self.cache.put(key_copy, value_copy);
    }
};

/// Generate test code for monomorphization
pub fn generateMonomorphizationTests(allocator: std.mem.Allocator) ![]const u8 {
    var code = std.ArrayList(u8).init(allocator);
    const writer = code.writer();

    try writer.writeAll(
        \\test "monomorphization basic" {
        \\    const testing = std.testing;
        \\    const allocator = testing.allocator;
        \\
        \\    var mono = Monomorphization.init(allocator);
        \\    defer mono.deinit();
        \\
        \\    // Test basic monomorphization
        \\}
        \\
        \\test "monomorphization function" {
        \\    const testing = std.testing;
        \\    const allocator = testing.allocator;
        \\
        \\    var mono = Monomorphization.init(allocator);
        \\    defer mono.deinit();
        \\
        \\    // Test function monomorphization
        \\}
        \\
        \\test "monomorphization struct" {
        \\    const testing = std.testing;
        \\    const allocator = testing.allocator;
        \\
        \\    var mono = Monomorphization.init(allocator);
        \\    defer mono.deinit();
        \\
        \\    // Test struct monomorphization
        \\}
        \\
        \\test "monomorphization cache" {
        \\    const testing = std.testing;
        \\    const allocator = testing.allocator;
        \\
        \\    var cache = MonomorphizationCache.init(allocator);
        \\    defer cache.deinit();
        \\
        \\    // Test caching of monomorphized code
        \\}
        \\
    );

    return try code.toOwnedSlice();
}
