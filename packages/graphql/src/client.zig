const std = @import("std");

/// GraphQL client implementation
/// Type-safe query builder and execution
pub const GraphQLClient = struct {
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    headers: std.StringHashMap([]const u8),

    pub const Error = error{
        HttpError,
        InvalidResponse,
        InvalidJSON,
        QueryError,
        NetworkError,
        OutOfMemory,
        InvalidEndpoint,
    };

    /// GraphQL response
    pub const Response = struct {
        data: ?std.json.Value,
        errors: ?[]GraphQLError,
        parsed_arena: ?std.json.Parsed(std.json.Value) = null,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *Response) void {
            if (self.parsed_arena) |*parsed| {
                parsed.deinit();
                self.parsed_arena = null;
            }
            if (self.errors) |errors| {
                for (errors) |*err_item| {
                    err_item.deinit(self.allocator);
                }
                self.allocator.free(errors);
                self.errors = null;
            }
        }
    };

    pub const GraphQLError = struct {
        message: []const u8,
        path: ?[]const []const u8,
        locations: ?[]Location,

        pub const Location = struct {
            line: usize,
            column: usize,
        };

        pub fn deinit(self: *GraphQLError, allocator: std.mem.Allocator) void {
            if (self.message.len > 0) allocator.free(self.message);
            if (self.path) |segments| {
                for (segments) |seg| {
                    allocator.free(seg);
                }
                allocator.free(segments);
            }
            if (self.locations) |locs| {
                allocator.free(locs);
            }
        }
    };

    pub fn init(allocator: std.mem.Allocator, endpoint: []const u8) !GraphQLClient {
        return GraphQLClient{
            .allocator = allocator,
            .endpoint = try allocator.dupe(u8, endpoint),
            .headers = std.StringHashMap([]const u8).init(allocator),
        };
    }

    pub fn deinit(self: *GraphQLClient) void {
        self.allocator.free(self.endpoint);
        var it = self.headers.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.headers.deinit();
    }

    /// Set HTTP header (reserves capacity before removing any existing entry so OOM never loses headers)
    pub fn setHeader(self: *GraphQLClient, name: []const u8, value: []const u8) !void {
        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);
        const val = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(val);

        try self.headers.ensureUnusedCapacity(1);
        if (self.headers.fetchRemove(name)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }
        self.headers.putAssumeCapacity(key, val);
    }

    /// Execute a GraphQL query
    pub fn query(self: *GraphQLClient, query_str: []const u8, variables: ?std.json.Value) !Response {
        return try self.execute(query_str, variables, null);
    }

    /// Execute a GraphQL mutation
    pub fn mutation(self: *GraphQLClient, mutation_str: []const u8, variables: ?std.json.Value) !Response {
        return try self.execute(mutation_str, variables, null);
    }

    /// Execute a GraphQL subscription (returns immediately, use WebSocket for real subscriptions)
    pub fn subscription(self: *GraphQLClient, subscription_str: []const u8, variables: ?std.json.Value) !Response {
        return try self.execute(subscription_str, variables, null);
    }

    fn execute(self: *GraphQLClient, query_str: []const u8, variables: ?std.json.Value, operation_name: ?[]const u8) !Response {
        _ = operation_name; // Reserved for future use

        // Build request body
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.allocator);

        try body.appendSlice(self.allocator, "{\"query\":");
        var q_out: std.Io.Writer.Allocating = .init(self.allocator);
        defer q_out.deinit();
        try std.json.Stringify.value(query_str, .{}, &q_out.writer);
        try body.appendSlice(self.allocator, q_out.written());

        if (variables) |vars| {
            try body.appendSlice(self.allocator, ",\"variables\":");
            var v_out: std.Io.Writer.Allocating = .init(self.allocator);
            defer v_out.deinit();
            try std.json.Stringify.value(vars, .{}, &v_out.writer);
            try body.appendSlice(self.allocator, v_out.written());
        }

        try body.appendSlice(self.allocator, "}");

        // HTTP transport execution is not yet wired up; fail explicitly
        // rather than silently returning an empty Response.
        return error.NotImplemented;
    }
};

/// GraphQL query builder for type-safe query construction
pub const QueryBuilder = struct {
    allocator: std.mem.Allocator,
    operation_type: OperationType,
    operation_name: ?[]const u8,
    fields: std.ArrayList(Field),
    variables: std.ArrayList(Variable),
    fragments: std.ArrayList(Fragment),

    pub const OperationType = enum {
        query,
        mutation,
        subscription,
    };

    pub const Field = struct {
        name: []const u8,
        alias: ?[]const u8,
        arguments: std.ArrayList(Argument),
        selections: std.ArrayList(Field),
        allocator: std.mem.Allocator,

        pub fn init(allocator: std.mem.Allocator, name: []const u8) Field {
            return Field{
                .name = name,
                .alias = null,
                .arguments = .empty,
                .selections = .empty,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Field) void {
            self.arguments.deinit(self.allocator);
            for (self.selections.items) |*selection| {
                selection.deinit();
            }
            self.selections.deinit(self.allocator);
        }

        pub fn withAlias(self: *Field, alias: []const u8) *Field {
            self.alias = alias;
            return self;
        }

        pub fn withArg(self: *Field, name: []const u8, value: Value) !*Field {
            try self.arguments.append(self.allocator, Argument{
                .name = name,
                .value = value,
            });
            return self;
        }

        pub fn select(self: *Field, field: Field) !*Field {
            try self.selections.append(self.allocator, field);
            return self;
        }
    };

    pub const Argument = struct {
        name: []const u8,
        value: Value,
    };

    pub const Value = union(enum) {
        int: i64,
        float: f64,
        string: []const u8,
        boolean: bool,
        null: void,
        @"enum": []const u8,
        list: []const Value,
        object: []const ObjectField,
        variable: []const u8,

        pub const ObjectField = struct {
            name: []const u8,
            value: Value,
        };
    };

    pub const Variable = struct {
        name: []const u8,
        type_name: []const u8,
        default_value: ?Value,
    };

    pub const Fragment = struct {
        name: []const u8,
        type_condition: []const u8,
        selections: std.ArrayList(Field),
        allocator: std.mem.Allocator,

        pub fn init(allocator: std.mem.Allocator, name: []const u8, type_condition: []const u8) Fragment {
            return .{
                .name = name,
                .type_condition = type_condition,
                .selections = .empty,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Fragment) void {
            for (self.selections.items) |*sel| {
                sel.deinit();
            }
            self.selections.deinit(self.allocator);
        }
    };

    pub fn init(allocator: std.mem.Allocator, operation_type: OperationType) QueryBuilder {
        return QueryBuilder{
            .allocator = allocator,
            .operation_type = operation_type,
            .operation_name = null,
            .fields = .empty,
            .variables = .empty,
            .fragments = .empty,
        };
    }

    pub fn deinit(self: *QueryBuilder) void {
        for (self.fields.items) |*field| {
            field.deinit();
        }
        self.fields.deinit(self.allocator);
        self.variables.deinit(self.allocator);
        for (self.fragments.items) |*fragment| {
            fragment.deinit();
        }
        self.fragments.deinit(self.allocator);
    }

    pub fn withName(self: *QueryBuilder, name: []const u8) *QueryBuilder {
        self.operation_name = name;
        return self;
    }

    pub fn addVariable(self: *QueryBuilder, name: []const u8, type_name: []const u8, default_value: ?Value) !*QueryBuilder {
        try self.variables.append(self.allocator, Variable{
            .name = name,
            .type_name = type_name,
            .default_value = default_value,
        });
        return self;
    }

    pub fn addField(self: *QueryBuilder, field: Field) !*QueryBuilder {
        try self.fields.append(self.allocator, field);
        return self;
    }

    const MAX_QUERY_DEPTH: usize = 64;

    fn isValidGraphQLName(name: []const u8) bool {
        if (name.len == 0) return false;
        const first = name[0];
        if (!(std.ascii.isAlphabetic(first) or first == '_')) return false;
        for (name[1..]) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
        }
        return true;
    }

    fn isValidGraphQLTypeName(type_name: []const u8) bool {
        var s = type_name;
        var depth: usize = 0;
        while (true) {
            if (s.len == 0) return false;
            if (s[s.len - 1] == '!') {
                s = s[0 .. s.len - 1];
                if (s.len == 0) return false;
            }
            if (s[0] == '[') {
                if (depth >= MAX_QUERY_DEPTH) return false;
                if (s[s.len - 1] != ']') return false;
                s = s[1 .. s.len - 1];
                depth += 1;
                continue;
            }
            return isValidGraphQLName(s);
        }
    }

    /// Build the GraphQL query string
    pub fn build(self: *QueryBuilder) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        const writer = &aw.writer;

        // Write operation type
        switch (self.operation_type) {
            .query => try writer.writeAll("query"),
            .mutation => try writer.writeAll("mutation"),
            .subscription => try writer.writeAll("subscription"),
        }

        // Write operation name if present
        if (self.operation_name) |name| {
            if (!isValidGraphQLName(name)) return error.InvalidIdentifier;
            try writer.writeAll(" ");
            try writer.writeAll(name);
        }

        // Write variables if present
        if (self.variables.items.len > 0) {
            try writer.writeAll("(");
            for (self.variables.items, 0..) |variable, i| {
                if (!isValidGraphQLName(variable.name)) return error.InvalidIdentifier;
                if (!isValidGraphQLTypeName(variable.type_name)) return error.InvalidTypeName;
                if (i > 0) try writer.writeAll(", ");
                try writer.writeAll("$");
                try writer.writeAll(variable.name);
                try writer.writeAll(": ");
                try writer.writeAll(variable.type_name);

                if (variable.default_value) |default| {
                    try writer.writeAll(" = ");
                    try self.writeValue(writer, default, 0);
                }
            }
            try writer.writeAll(")");
        }

        // Write selection set
        try writer.writeAll(" {\n");
        for (self.fields.items) |field| {
            try self.writeField(writer, field, 1);
        }
        try writer.writeAll("}");

        // Write fragments
        for (self.fragments.items) |fragment| {
            if (!isValidGraphQLName(fragment.name)) return error.InvalidIdentifier;
            if (!isValidGraphQLName(fragment.type_condition)) return error.InvalidIdentifier;
            try writer.writeAll("\n\nfragment ");
            try writer.writeAll(fragment.name);
            try writer.writeAll(" on ");
            try writer.writeAll(fragment.type_condition);
            try writer.writeAll(" {\n");
            for (fragment.selections.items) |field| {
                try self.writeField(writer, field, 1);
            }
            try writer.writeAll("}");
        }

        return try aw.toOwnedSlice();
    }

    fn writeField(self: *QueryBuilder, writer: anytype, field: Field, indent: usize) !void {
        if (indent > MAX_QUERY_DEPTH) return error.MaxDepthExceeded;
        if (!isValidGraphQLName(field.name)) return error.InvalidIdentifier;

        // Indentation
        for (0..indent) |_| {
            try writer.writeAll("  ");
        }

        // Alias
        if (field.alias) |alias| {
            if (!isValidGraphQLName(alias)) return error.InvalidIdentifier;
            try writer.writeAll(alias);
            try writer.writeAll(": ");
        }

        // Field name
        try writer.writeAll(field.name);

        // Arguments
        if (field.arguments.items.len > 0) {
            try writer.writeAll("(");
            for (field.arguments.items, 0..) |arg, i| {
                if (!isValidGraphQLName(arg.name)) return error.InvalidIdentifier;
                if (i > 0) try writer.writeAll(", ");
                try writer.writeAll(arg.name);
                try writer.writeAll(": ");
                try self.writeValue(writer, arg.value, 0);
            }
            try writer.writeAll(")");
        }

        // Selection set
        if (field.selections.items.len > 0) {
            try writer.writeAll(" {\n");
            for (field.selections.items) |selection| {
                try self.writeField(writer, selection, indent + 1);
            }
            for (0..indent) |_| {
                try writer.writeAll("  ");
            }
            try writer.writeAll("}\n");
        } else {
            try writer.writeAll("\n");
        }
    }

    fn writeValue(self: *QueryBuilder, writer: anytype, value: Value, depth: usize) !void {
        if (depth > MAX_QUERY_DEPTH) return error.MaxDepthExceeded;
        switch (value) {
            .int => |v| try writer.print("{d}", .{v}),
            .float => |v| {
                if (!std.math.isFinite(v)) return error.InvalidFloat;
                try writer.print("{d}", .{v});
            },
            .string => |v| {
                try writer.writeAll("\"");
                for (v) |ch| {
                    switch (ch) {
                        '"' => try writer.writeAll("\\\""),
                        '\\' => try writer.writeAll("\\\\"),
                        '\n' => try writer.writeAll("\\n"),
                        '\r' => try writer.writeAll("\\r"),
                        '\t' => try writer.writeAll("\\t"),
                        else => {
                            if (ch < 0x20) {
                                try writer.print("\\u{x:0>4}", .{ch});
                            } else {
                                try writer.writeByte(ch);
                            }
                        },
                    }
                }
                try writer.writeAll("\"");
            },
            .boolean => |v| try writer.writeAll(if (v) "true" else "false"),
            .null => try writer.writeAll("null"),
            .@"enum" => |v| {
                if (!isValidGraphQLName(v)) return error.InvalidIdentifier;
                try writer.writeAll(v);
            },
            .list => |items| {
                try writer.writeAll("[");
                for (items, 0..) |item, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try self.writeValue(writer, item, depth + 1);
                }
                try writer.writeAll("]");
            },
            .object => |fields| {
                try writer.writeAll("{");
                for (fields, 0..) |field, i| {
                    if (!isValidGraphQLName(field.name)) return error.InvalidIdentifier;
                    if (i > 0) try writer.writeAll(", ");
                    try writer.writeAll(field.name);
                    try writer.writeAll(": ");
                    try self.writeValue(writer, field.value, depth + 1);
                }
                try writer.writeAll("}");
            },
            .variable => |v| {
                if (!isValidGraphQLName(v)) return error.InvalidIdentifier;
                try writer.writeAll("$");
                try writer.writeAll(v);
            },
        }
    }
};

/// Schema introspection helpers
pub const Introspection = struct {
    /// Build introspection query
    pub fn buildIntrospectionQuery(allocator: std.mem.Allocator) ![]u8 {
        var builder = QueryBuilder.init(allocator, .query);
        defer builder.deinit();

        var schema_field = QueryBuilder.Field.init(allocator, "__schema");
        var schema_added = false;
        errdefer if (!schema_added) schema_field.deinit();

        var types_field = QueryBuilder.Field.init(allocator, "types");
        var types_added = false;
        errdefer if (!types_added) types_field.deinit();

        const name_field = QueryBuilder.Field.init(allocator, "name");
        const kind_field = QueryBuilder.Field.init(allocator, "kind");
        const description_field = QueryBuilder.Field.init(allocator, "description");

        _ = try types_field.select(name_field);
        _ = try types_field.select(kind_field);
        _ = try types_field.select(description_field);

        _ = try schema_field.select(types_field);
        types_added = true;
        _ = try builder.addField(schema_field);
        schema_added = true;

        return try builder.build();
    }
};

test "query builder basic query" {
    const allocator = std.testing.allocator;

    var builder = QueryBuilder.init(allocator, .query);
    defer builder.deinit();

    var user_field = QueryBuilder.Field.init(allocator, "user");
    _ = try user_field.withArg("id", QueryBuilder.Value{ .int = 123 });

    const id_field = QueryBuilder.Field.init(allocator, "id");
    const name_field = QueryBuilder.Field.init(allocator, "name");

    _ = try user_field.select(id_field);
    _ = try user_field.select(name_field);

    _ = try builder.addField(user_field);

    const query_str = try builder.build();
    defer allocator.free(query_str);

    try std.testing.expect(std.mem.indexOf(u8, query_str, "query {") != null);
    try std.testing.expect(std.mem.indexOf(u8, query_str, "user(id: 123)") != null);
    try std.testing.expect(std.mem.indexOf(u8, query_str, "id") != null);
    try std.testing.expect(std.mem.indexOf(u8, query_str, "name") != null);
}

test "query builder with variables" {
    const allocator = std.testing.allocator;

    var builder = QueryBuilder.init(allocator, .query);
    defer builder.deinit();

    _ = try builder.withName("GetUser")
        .addVariable("userId", "ID!", null);

    var user_field = QueryBuilder.Field.init(allocator, "user");
    _ = try user_field.withArg("id", QueryBuilder.Value{ .variable = "userId" });

    const id_field = QueryBuilder.Field.init(allocator, "id");
    _ = try user_field.select(id_field);

    _ = try builder.addField(user_field);

    const query_str = try builder.build();
    defer allocator.free(query_str);

    try std.testing.expect(std.mem.indexOf(u8, query_str, "query GetUser($userId: ID!)") != null);
    try std.testing.expect(std.mem.indexOf(u8, query_str, "user(id: $userId)") != null);
}

test "query builder mutation" {
    const allocator = std.testing.allocator;

    var builder = QueryBuilder.init(allocator, .mutation);
    defer builder.deinit();

    var create_user_field = QueryBuilder.Field.init(allocator, "createUser");
    _ = try create_user_field.withArg("name", QueryBuilder.Value{ .string = "John Doe" });
    _ = try create_user_field.withArg("age", QueryBuilder.Value{ .int = 30 });

    const id_field = QueryBuilder.Field.init(allocator, "id");
    _ = try create_user_field.select(id_field);

    _ = try builder.addField(create_user_field);

    const mutation_str = try builder.build();
    defer allocator.free(mutation_str);

    try std.testing.expect(std.mem.indexOf(u8, mutation_str, "mutation {") != null);
    try std.testing.expect(std.mem.indexOf(u8, mutation_str, "createUser(") != null);
}

test "graphql client init" {
    const allocator = std.testing.allocator;

    var client = try GraphQLClient.init(allocator, "https://api.example.com/graphql");
    defer client.deinit();

    try client.setHeader("Authorization", "Bearer token123");

    try std.testing.expectEqualStrings("https://api.example.com/graphql", client.endpoint);
}

test "introspection query" {
    const allocator = std.testing.allocator;

    const query = try Introspection.buildIntrospectionQuery(allocator);
    defer allocator.free(query);

    try std.testing.expect(std.mem.indexOf(u8, query, "__schema") != null);
    try std.testing.expect(std.mem.indexOf(u8, query, "types") != null);
}
