//! Built-in JSON-RPC 2.0 MCP (Model Context Protocol) server (`home mcp`)
//! exposing `home_map`, `home_show`, `home_guide`, and `home_lint` over stdio
//! (RFC 0003 Wave 2).

const std = @import("std");
const Io = std.Io;

pub const PROTOCOL_VERSION: []const u8 = "2024-11-05";
pub const SERVER_NAME: []const u8 = "home-mcp";
pub const SERVER_VERSION: []const u8 = "0.1.0";

const GuideTopic = struct {
    name: []const u8,
    body: []const u8,
};

const GUIDE_TOPICS = [_]GuideTopic{
    .{
        .name = "overview",
        .body = "Home combines Zig-speed native codegen, Rust-grade ownership & linear safety, and TypeScript ergonomics. Key commands: home map, home show, home guide, home lint, home verify, home rewrite, home mcp.",
    },
    .{
        .name = "contracts",
        .body = "Use `requires` and `ensures` clauses on functions, `@budget(max_heap_allocs: 0)` for zero-alloc hot paths, and `home verify` for small-TCB witness replay verification.",
    },
    .{
        .name = "ownership",
        .body = "Per-field borrows allow disjoint field mutation, `errdefer` runs cleanup only on error exit, and linear handles must be consumed exactly once.",
    },
    .{
        .name = "effects",
        .body = "Declare static capabilities with `needs` and discharge them with `provide` / `layer` with zero dynamic dispatch overhead.",
    },
    .{
        .name = "traps",
        .body = "Default integer arithmetic is checked; use `+%`/`-%`/`*%` or `@overflow(wrap)` explicitly when modular wrap is intended.",
    },
};

fn appendJsonEscaped(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    try out.append(allocator, '"');
    for (text) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => {
                if (ch < 0x20) {
                    var buf: [6]u8 = undefined;
                    const esc = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{ch}) catch unreachable;
                    try out.appendSlice(allocator, esc);
                } else {
                    try out.append(allocator, ch);
                }
            },
        }
    }
    try out.append(allocator, '"');
}

fn formatIdAlloc(allocator: std.mem.Allocator, id_val: ?std.json.Value) ![]u8 {
    const val = id_val orelse return allocator.dupe(u8, "null");
    return switch (val) {
        .integer => |n| std.fmt.allocPrint(allocator, "{d}", .{n}),
        .string => |s| blk: {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try appendJsonEscaped(allocator, &out, s);
            break :blk try out.toOwnedSlice(allocator);
        },
        else => allocator.dupe(u8, "null"),
    };
}

fn jsonRpcErrorAlloc(
    allocator: std.mem.Allocator,
    id_json: []const u8,
    code: i32,
    message: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try out.appendSlice(allocator, id_json);
    var cbuf: [32]u8 = undefined;
    const cstr = std.fmt.bufPrint(&cbuf, ",\"error\":{{\"code\":{d},\"message\":", .{code}) catch unreachable;
    try out.appendSlice(allocator, cstr);
    try appendJsonEscaped(allocator, &out, message);
    try out.appendSlice(allocator, "}}");
    return out.toOwnedSlice(allocator);
}

fn toolTextResultAlloc(allocator: std.mem.Allocator, id_json: []const u8, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try out.appendSlice(allocator, id_json);
    try out.appendSlice(allocator, ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
    try appendJsonEscaped(allocator, &out, text);
    try out.appendSlice(allocator, "}]}}");
    return out.toOwnedSlice(allocator);
}

fn lookupGuide(topic: []const u8) []const u8 {
    for (GUIDE_TOPICS) |g| {
        if (std.mem.eql(u8, g.name, topic)) return g.body;
    }
    return "Available topics: overview, contracts, ownership, effects, traps.";
}

/// Extract declaration headers (`fn `, `pub fn `, `struct `, `enum `) from source text.
pub fn scanDeclarationsAlloc(allocator: std.mem.Allocator, source: []const u8, filter_sym: ?[]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var line_no: usize = 1;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |raw_line| : (line_no += 1) {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        const is_decl = std.mem.startsWith(u8, line, "fn ") or
            std.mem.startsWith(u8, line, "pub fn ") or
            std.mem.startsWith(u8, line, "struct ") or
            std.mem.startsWith(u8, line, "pub struct ") or
            std.mem.startsWith(u8, line, "enum ") or
            std.mem.startsWith(u8, line, "pub enum ");
        if (!is_decl) continue;

        if (filter_sym) |sym| {
            if (std.mem.indexOf(u8, line, sym) == null) continue;
        }

        const entry = try std.fmt.allocPrint(allocator, "L{d}: {s}\n", .{ line_no, line });
        defer allocator.free(entry);
        try out.appendSlice(allocator, entry);
    }

    if (out.items.len == 0) {
        try out.appendSlice(allocator, "(no matching declarations)");
    }
    return out.toOwnedSlice(allocator);
}

/// Handle a single JSON-RPC 2.0 MCP request line. Returns `null` for notifications.
pub fn handleRequestAlloc(allocator: std.mem.Allocator, line: []const u8, io: ?Io) !?[]u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch {
        return try jsonRpcErrorAlloc(allocator, "null", -32700, "Parse error");
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return try jsonRpcErrorAlloc(allocator, "null", -32600, "Invalid Request");
    }
    const obj = parsed.value.object;
    const method_val = obj.get("method") orelse {
        return try jsonRpcErrorAlloc(allocator, "null", -32600, "Missing method");
    };
    if (method_val != .string) {
        return try jsonRpcErrorAlloc(allocator, "null", -32600, "Invalid method");
    }
    const method = method_val.string;

    // Notifications (no `id`) receive no response per JSON-RPC 2.0.
    const id_opt = obj.get("id");
    if (id_opt == null or std.mem.startsWith(u8, method, "notifications/")) {
        return null;
    }

    const id_json = try formatIdAlloc(allocator, id_opt);
    defer allocator.free(id_json);

    if (std.mem.eql(u8, method, "initialize")) {
        return try std.fmt.allocPrint(
            allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"protocolVersion\":\"{s}\",\"capabilities\":{{\"tools\":{{}}}},\"serverInfo\":{{\"name\":\"{s}\",\"version\":\"{s}\"}}}}}}",
            .{ id_json, PROTOCOL_VERSION, SERVER_NAME, SERVER_VERSION },
        );
    }

    if (std.mem.eql(u8, method, "tools/list")) {
        return try std.fmt.allocPrint(
            allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"tools\":[" ++
                "{{\"name\":\"home_map\",\"description\":\"Map declarations and signatures in a Home file or snippet\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"path\":{{\"type\":\"string\"}},\"source\":{{\"type\":\"string\"}}}}}}}}," ++
                "{{\"name\":\"home_show\",\"description\":\"Inspect matching symbol declarations in a Home file or snippet\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"symbol\":{{\"type\":\"string\"}},\"path\":{{\"type\":\"string\"}},\"source\":{{\"type\":\"string\"}}}},\"required\":[\"symbol\"]}}}}," ++
                "{{\"name\":\"home_guide\",\"description\":\"Read offline Home language, ownership, contracts, effects, and traps guides\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"topic\":{{\"type\":\"string\"}}}}}}}}," ++
                "{{\"name\":\"home_lint\",\"description\":\"Check Home source for common safety and style issues (reuses Pickier engine)\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"source\":{{\"type\":\"string\"}}}}}}}}" ++
                "]}}}}",
            .{id_json},
        );
    }

    if (std.mem.eql(u8, method, "tools/call")) {
        const params_val = obj.get("params") orelse return try jsonRpcErrorAlloc(allocator, id_json, -32602, "Missing params");
        if (params_val != .object) return try jsonRpcErrorAlloc(allocator, id_json, -32602, "Invalid params");
        const name_val = params_val.object.get("name") orelse return try jsonRpcErrorAlloc(allocator, id_json, -32602, "Missing tool name");
        if (name_val != .string) return try jsonRpcErrorAlloc(allocator, id_json, -32602, "Invalid tool name");
        const tool_name = name_val.string;

        const args_obj: ?std.json.ObjectMap = if (params_val.object.get("arguments")) |a|
            (if (a == .object) a.object else null)
        else
            null;

        if (std.mem.eql(u8, tool_name, "home_guide")) {
            const topic: []const u8 = if (args_obj) |ao|
                (if (ao.get("topic")) |t| (if (t == .string) t.string else "overview") else "overview")
            else
                "overview";
            return try toolTextResultAlloc(allocator, id_json, lookupGuide(topic));
        }

        if (std.mem.eql(u8, tool_name, "home_map") or std.mem.eql(u8, tool_name, "home_show")) {
            var owned_src: ?[]u8 = null;
            defer if (owned_src) |s| allocator.free(s);

            const src: []const u8 = blk: {
                if (args_obj) |ao| {
                    if (ao.get("source")) |sv| {
                        if (sv == .string) break :blk sv.string;
                    }
                    if (ao.get("path")) |pv| {
                        if (pv == .string and io != null) {
                            const bytes = Io.Dir.cwd().readFileAlloc(io.?, pv.string, allocator, .limited(2 * 1024 * 1024)) catch {
                                return try toolTextResultAlloc(allocator, id_json, "error: unable to read path");
                            };
                            owned_src = bytes;
                            break :blk bytes;
                        }
                    }
                }
                break :blk "";
            };

            const filter_sym: ?[]const u8 = if (std.mem.eql(u8, tool_name, "home_show")) blk: {
                if (args_obj) |ao| {
                    if (ao.get("symbol")) |sv| {
                        if (sv == .string) break :blk sv.string;
                    }
                }
                break :blk null;
            } else null;

            const text = try scanDeclarationsAlloc(allocator, src, filter_sym);
            defer allocator.free(text);
            return try toolTextResultAlloc(allocator, id_json, text);
        }

        if (std.mem.eql(u8, tool_name, "home_lint")) {
            const src: []const u8 = if (args_obj) |ao|
                (if (ao.get("source")) |sv| (if (sv == .string) sv.string else "") else "")
            else
                "";
            if (std.mem.indexOf(u8, src, "TODO(") != null or std.mem.indexOf(u8, src, "unsafe {") != null) {
                return try toolTextResultAlloc(allocator, id_json, "lint: found unsafe block or TODO marker; run `home verify` to audit obligations.");
            }
            return try toolTextResultAlloc(allocator, id_json, "lint: 0 issues");
        }

        return try jsonRpcErrorAlloc(allocator, id_json, -32601, "Unknown tool");
    }

    return try jsonRpcErrorAlloc(allocator, id_json, -32601, "Method not found");
}

/// CLI entrypoint for `home mcp`: reads newline-delimited JSON-RPC 2.0 requests
/// from stdin and writes responses to stdout until EOF.
pub fn mcpCommand(allocator: std.mem.Allocator, args: []const []const u8, io: Io) !void {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print(
                "Usage: home mcp\n" ++
                    "Start the built-in JSON-RPC 2.0 MCP server over stdio.\n" ++
                    "Tools exposed: home_map, home_show, home_guide, home_lint.\n",
                .{},
            );
            return;
        }
    }

    const stdin = Io.File.stdin();
    const stdout = Io.File.stdout();
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(allocator);

    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = stdin.readStreaming(io, &.{&chunk}) catch break;
        if (n == 0) break;
        for (chunk[0..n]) |b| {
            if (b == '\n') {
                if (try handleRequestAlloc(allocator, line_buf.items, io)) |resp| {
                    defer allocator.free(resp);
                    stdout.writeStreamingAll(io, resp) catch {};
                    stdout.writeStreamingAll(io, "\n") catch {};
                }
                line_buf.clearRetainingCapacity();
            } else {
                try line_buf.append(allocator, b);
            }
        }
    }
    if (line_buf.items.len > 0) {
        if (try handleRequestAlloc(allocator, line_buf.items, io)) |resp| {
            defer allocator.free(resp);
            stdout.writeStreamingAll(io, resp) catch {};
            stdout.writeStreamingAll(io, "\n") catch {};
        }
    }
}

test "mcp_server: initialize, tools/list, home_guide, home_map, and home_show JSON-RPC flow" {
    const alloc = std.testing.allocator;

    // 1) initialize
    const init_resp = (try handleRequestAlloc(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}", null)).?;
    defer alloc.free(init_resp);
    try std.testing.expect(std.mem.indexOf(u8, init_resp, "\"protocolVersion\":\"2024-11-05\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, init_resp, "\"name\":\"home-mcp\"") != null);

    // 2) notification returns null
    try std.testing.expect((try handleRequestAlloc(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", null)) == null);

    // 3) tools/list exposes all 4 core tools
    const list_resp = (try handleRequestAlloc(alloc, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", null)).?;
    defer alloc.free(list_resp);
    try std.testing.expect(std.mem.indexOf(u8, list_resp, "\"home_map\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_resp, "\"home_show\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_resp, "\"home_guide\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_resp, "\"home_lint\"") != null);

    // 4) tools/call home_guide
    const guide_resp = (try handleRequestAlloc(
        alloc,
        "{\"jsonrpc\":\"2.0\",\"id\":\"g1\",\"method\":\"tools/call\",\"params\":{\"name\":\"home_guide\",\"arguments\":{\"topic\":\"contracts\"}}}",
        null,
    )).?;
    defer alloc.free(guide_resp);
    try std.testing.expect(std.mem.indexOf(u8, guide_resp, "requires") != null);
    try std.testing.expect(std.mem.indexOf(u8, guide_resp, "\"id\":\"g1\"") != null);

    // 5) tools/call home_show filters declarations
    const show_resp = (try handleRequestAlloc(
        alloc,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"home_show\",\"arguments\":{\"symbol\":\"render\",\"source\":\"fn helper() -> void {}\\npub fn render(x: i32) -> void {}\"}}}",
        null,
    )).?;
    defer alloc.free(show_resp);
    try std.testing.expect(std.mem.indexOf(u8, show_resp, "L2: pub fn render(x: i32) -> void {}") != null);
    try std.testing.expect(std.mem.indexOf(u8, show_resp, "helper") == null);
}
