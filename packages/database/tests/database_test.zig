const std = @import("std");
const testing = std.testing;
const database = @import("database");
const postgresql = database.postgresql;
const migrations = @import("migrations");
const orm = @import("orm");
const typed_orm = @import("typed_orm");

const TypedWidget = struct {
    pub const table = "typed_widgets";

    id: i64 = 0,
    name: []const u8 = "",
};

test "database: public ORM declarations compile" {
    testing.refAllDecls(orm);
    testing.refAllDecls(typed_orm);
}

test "orm: field and schema SQL use caller-owned writers" {
    const field = orm.Field{
        .name = "id",
        .field_type = .integer,
        .primary_key = true,
        .auto_increment = true,
    };
    var field_buffer: [128]u8 = undefined;
    try testing.expectEqualStrings("\"id\" INTEGER PRIMARY KEY AUTOINCREMENT", try field.toSQL(&field_buffer));

    var schema = orm.Schema.init(testing.allocator, "widgets");
    defer schema.deinit();
    try schema.addField(field);
    const sql = try schema.toCreateSQL();
    defer testing.allocator.free(sql);
    try testing.expectEqualStrings(
        "CREATE TABLE IF NOT EXISTS \"widgets\" (\n  \"id\" INTEGER PRIMARY KEY AUTOINCREMENT,\n  created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,\n  updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP\n)",
        sql,
    );
}

test "typed orm: model schema generation uses allocator-explicit storage" {
    const WidgetModel = typed_orm.Model(TypedWidget);
    const sql = try WidgetModel.createTableSQL(testing.allocator);
    defer testing.allocator.free(sql);
    try testing.expectEqualStrings(
        "CREATE TABLE IF NOT EXISTS \"typed_widgets\" (\n  \"id\" BIGINT PRIMARY KEY AUTOINCREMENT,\n  \"name\" TEXT\n)",
        sql,
    );
}

fn defineWidgetTable(table: *migrations.TableBuilder) anyerror!void {
    try table.id();
    _ = try table.string("name", 64);
}

fn createWidgetTable(schema: *migrations.SchemaBuilder) anyerror!void {
    try schema.createTable("widgets", defineWidgetTable);
}

fn dropWidgetTable(schema: *migrations.SchemaBuilder) anyerror!void {
    try schema.dropTable("widgets");
}

test "database: open in-memory database" {
    const allocator = testing.allocator;

    var conn = try database.Connection.open(allocator, ":memory:");
    defer conn.close();

    try testing.expect(conn.db != null);
}

test "postgresql: decode command complete row counts" {
    const cases = [_]struct {
        payload: []const u8,
        kind: postgresql.CommandTagKind,
        rows: ?usize,
        affected_rows: usize,
    }{
        .{ .payload = "INSERT 0 1\x00", .kind = .insert, .rows = 1, .affected_rows = 1 },
        .{ .payload = "UPDATE 42\x00", .kind = .update, .rows = 42, .affected_rows = 42 },
        .{ .payload = "DELETE 0\x00", .kind = .delete, .rows = 0, .affected_rows = 0 },
        .{ .payload = "SELECT 3\x00", .kind = .select, .rows = 3, .affected_rows = 3 },
        .{ .payload = "COPY 9\x00", .kind = .copy, .rows = 9, .affected_rows = 9 },
        .{ .payload = "MERGE 5\x00", .kind = .merge, .rows = 5, .affected_rows = 5 },
        .{ .payload = "CREATE TABLE\x00", .kind = .create, .rows = null, .affected_rows = 0 },
    };

    for (cases) |case| {
        const decoded = try postgresql.decodeCommandComplete(case.payload);
        try testing.expectEqual(case.kind, decoded.command_tag.kind);
        try testing.expectEqual(case.rows, decoded.command_tag.rows);
        try testing.expectEqual(case.affected_rows, decoded.affectedRows());
    }
}

test "postgresql: decode command complete preserves insert oid" {
    const decoded = try postgresql.decodeCommandComplete("INSERT 123 7\x00");

    try testing.expectEqual(postgresql.CommandTagKind.insert, decoded.command_tag.kind);
    try testing.expectEqual(@as(?u64, 123), decoded.command_tag.oid);
    try testing.expectEqual(@as(?usize, 7), decoded.command_tag.rows);
    try testing.expectEqual(@as(usize, 7), decoded.affectedRows());
}

test "postgresql: decode command complete requires zero terminator" {
    try testing.expectError(error.MalformedCommandComplete, postgresql.decodeCommandComplete("UPDATE 1"));
}

test "postgresql: format complete MD5 password response" {
    const response = postgresql.formatMD5Password("user", "password", &.{ 1, 2, 3, 4 });
    try testing.expectEqual(@as(usize, 36), response.len);
    try testing.expectEqualStrings("md5a3576f1ae039b8996bc4fc2720f9c71a", response[0..35]);
    try testing.expectEqual(@as(u8, 0), response[35]);
}

test "database: migration lifecycle owns records and uses the injected clock" {
    var conn = try database.Connection.open(testing.allocator, ":memory:");
    defer conn.close();

    var migrator = migrations.Migrator.init(std.testing.io, testing.allocator, &conn);
    const plan = [_]migrations.Migration{.{
        .name = "clock'test",
        .up = createWidgetTable,
        .down = dropWidgetTable,
    }};
    try migrator.migrate(&plan);

    const applied = try migrator.getApplied();
    defer {
        for (applied) |*record| record.deinit();
        testing.allocator.free(applied);
    }
    try testing.expectEqual(@as(usize, 1), applied.len);
    try testing.expectEqualStrings("clock'test", applied[0].name);
    try testing.expectEqual(@as(i32, 1), applied[0].batch);
    try testing.expect(applied[0].applied_at > 0);

    var schema = migrations.SchemaBuilder.init(testing.allocator, &conn);
    try testing.expect(try schema.hasTable("widgets"));
    try testing.expect(try schema.hasColumn("widgets", "name"));

    try migrator.rollback(&plan);
    try testing.expect(!try schema.hasTable("widgets"));
}

test "database: create table" {
    const allocator = testing.allocator;

    var conn = try database.Connection.open(allocator, ":memory:");
    defer conn.close();

    try conn.exec(
        \\CREATE TABLE users (
        \\  id INTEGER PRIMARY KEY,
        \\  name TEXT NOT NULL,
        \\  email TEXT NOT NULL
        \\)
    );
}

test "database: insert data" {
    const allocator = testing.allocator;

    var conn = try database.Connection.open(allocator, ":memory:");
    defer conn.close();

    try conn.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)");
    try conn.exec("INSERT INTO users (name) VALUES ('Alice')");
    try conn.exec("INSERT INTO users (name) VALUES ('Bob')");

    try testing.expectEqual(@as(i32, 1), conn.changesCount());
}

test "database: query data" {
    const allocator = testing.allocator;

    var conn = try database.Connection.open(allocator, ":memory:");
    defer conn.close();

    try conn.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)");
    try conn.exec("INSERT INTO users (name) VALUES ('Alice')");

    var result = try conn.query("SELECT * FROM users");
    defer result.deinit();

    var count: usize = 0;
    while (try result.next()) |row| {
        count += 1;
        try testing.expectEqual(@as(i64, 1), row.getInt(0));
        const name = try row.getText(1);
        try testing.expectEqualStrings("Alice", name);
    }

    try testing.expectEqual(@as(usize, 1), count);
}

test "database: prepared statement with bindings" {
    const allocator = testing.allocator;

    var conn = try database.Connection.open(allocator, ":memory:");
    defer conn.close();

    try conn.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, age INTEGER)");

    var stmt = try conn.prepare("INSERT INTO users (name, age) VALUES (?, ?)");
    defer stmt.finalize();

    try stmt.bindText(1, "Charlie");
    try stmt.bindInt(2, 30);
    _ = try stmt.step();

    try stmt.reset();
    try stmt.bindText(1, "Diana");
    try stmt.bindInt(2, 25);
    _ = try stmt.step();
}

test "database: last insert ID" {
    const allocator = testing.allocator;

    var conn = try database.Connection.open(allocator, ":memory:");
    defer conn.close();

    try conn.exec("CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)");
    try conn.exec("INSERT INTO users (name) VALUES ('Alice')");

    const last_id = conn.lastInsertId();
    try testing.expectEqual(@as(i64, 1), last_id);

    try conn.exec("INSERT INTO users (name) VALUES ('Bob')");
    const last_id2 = conn.lastInsertId();
    try testing.expectEqual(@as(i64, 2), last_id2);
}

test "database: query builder - simple select" {
    const allocator = testing.allocator;

    var builder = database.QueryBuilder.init(allocator);
    defer builder.deinit();

    const sql = try builder.from("users").build();
    defer allocator.free(sql);

    try testing.expectEqualStrings("SELECT * FROM \"users\"", sql);
}

test "database: query builder - select with fields" {
    const allocator = testing.allocator;

    var builder = database.QueryBuilder.init(allocator);
    defer builder.deinit();

    const fields = [_][]const u8{ "id", "name", "email" };
    const sql = try (try builder
        .from("users")
        .select(&fields))
        .build();
    defer allocator.free(sql);

    try testing.expectEqualStrings("SELECT id, name, email FROM \"users\"", sql);
}

test "database: query builder - where clause" {
    const allocator = testing.allocator;

    var builder = database.QueryBuilder.init(allocator);
    defer builder.deinit();

    const sql = try (try builder
        .from("users")
        .where("age > 18"))
        .build();
    defer allocator.free(sql);

    try testing.expectEqualStrings("SELECT * FROM \"users\" WHERE age > 18", sql);
}

test "database: query builder - order by" {
    const allocator = testing.allocator;

    var builder = database.QueryBuilder.init(allocator);
    defer builder.deinit();

    const sql = try builder
        .from("users")
        .orderBy("name ASC")
        .build();
    defer allocator.free(sql);

    try testing.expectEqualStrings("SELECT * FROM \"users\" ORDER BY name ASC", sql);
}

test "database: query builder - limit and offset" {
    const allocator = testing.allocator;

    var builder = database.QueryBuilder.init(allocator);
    defer builder.deinit();

    const sql = try builder
        .from("users")
        .limit(10)
        .offset(20)
        .build();
    defer allocator.free(sql);

    try testing.expectEqualStrings("SELECT * FROM \"users\" LIMIT 10 OFFSET 20", sql);
}

test "database: query builder - complex query" {
    const allocator = testing.allocator;

    var builder = database.QueryBuilder.init(allocator);
    defer builder.deinit();

    const fields = [_][]const u8{ "id", "name" };
    const sql = try (try (try (try builder
        .from("users")
        .select(&fields))
        .where("age > 18"))
        .where("active = 1"))
        .orderBy("name DESC")
        .limit(5)
        .build();
    defer allocator.free(sql);

    try testing.expectEqualStrings(
        "SELECT id, name FROM \"users\" WHERE age > 18 AND active = 1 ORDER BY name DESC LIMIT 5",
        sql,
    );
}

test "database: bind null value" {
    const allocator = testing.allocator;

    var conn = try database.Connection.open(allocator, ":memory:");
    defer conn.close();

    try conn.exec("CREATE TABLE users (id INTEGER, name TEXT, email TEXT)");

    var stmt = try conn.prepare("INSERT INTO users (id, name, email) VALUES (?, ?, ?)");
    defer stmt.finalize();

    try stmt.bindInt(1, 1);
    try stmt.bindText(2, "Alice");
    try stmt.bindNull(3); // NULL email
    _ = try stmt.step();
}

test "database: bind double value" {
    const allocator = testing.allocator;

    var conn = try database.Connection.open(allocator, ":memory:");
    defer conn.close();

    try conn.exec("CREATE TABLE products (id INTEGER, price REAL)");

    var stmt = try conn.prepare("INSERT INTO products (id, price) VALUES (?, ?)");
    defer stmt.finalize();

    try stmt.bindInt(1, 1);
    try stmt.bindDouble(2, 19.99);
    _ = try stmt.step();

    var result = try conn.query("SELECT price FROM products WHERE id = 1");
    defer result.deinit();

    if (try result.next()) |row| {
        const price = row.getDouble(0);
        try testing.expectEqual(@as(f64, 19.99), price);
    }
}

test "database: column names" {
    const allocator = testing.allocator;

    var conn = try database.Connection.open(allocator, ":memory:");
    defer conn.close();

    try conn.exec("CREATE TABLE users (id INTEGER, name TEXT)");
    try conn.exec("INSERT INTO users VALUES (1, 'Alice')");

    var result = try conn.query("SELECT id, name FROM users");
    defer result.deinit();

    if (try result.next()) |row| {
        const col1_name = row.getColumnName(0);
        const col2_name = row.getColumnName(1);

        try testing.expectEqualStrings("id", col1_name);
        try testing.expectEqualStrings("name", col2_name);
    }
}
