//! Finds the requests in what a client of the HTTP server in `abi.zig` sends.
//!
//! A read from a socket gives any part of a request, or parts of several. As in
//! Node, a request starts its handler once its headers are complete. Handlers
//! cannot read the body, so it is only skipped, to find the next request.

const std = @import("std");

/// The most bytes the first line and the headers may take, as in Node.
pub const max_head = 16 * 1024;

pub const Request = struct {
    method: []const u8,
    url: []const u8,
    /// An HTTP/1.0 client keeps the connection open only if the response says so.
    confirm_keep_alive: bool,
};

pub const Next = union(enum) {
    /// Valid until `freeSpace`.
    request: Request,
    /// The rest has not arrived yet.
    incomplete,
    /// The client expects the connection to end after the last request.
    finished,
    invalid_head,
    head_too_large,
    invalid_body,
};

const Body = union(enum) {
    none,
    length: u64,
    chunk_size,
    chunk_data: u64,
    chunk_end,
    trailers,
};

/// The input of one connection.
pub const Input = struct {
    buf: [max_head]u8,
    start: usize,
    end: usize,
    body: Body,
    closing: bool,

    pub fn init(self: *Input) void {
        self.start = 0;
        self.end = 0;
        self.body = .none;
        self.closing = false;
    }

    /// Where the next bytes go. Never empty after `next` returned `incomplete`.
    pub fn freeSpace(self: *Input) []u8 {
        const rest = self.buf[self.start..self.end];
        if (self.start > 0) std.mem.copyForwards(u8, self.buf[0..rest.len], rest);
        self.start = 0;
        self.end = rest.len;
        return self.buf[self.end..];
    }

    /// Counts bytes written to `freeSpace`.
    pub fn added(self: *Input, len: usize) void {
        self.end += len;
    }

    pub fn next(self: *Input) Next {
        const skipped = self.skipBody() catch return .invalid_body;
        if (!skipped) return .incomplete;
        if (self.closing) return .finished;
        // Some clients send a line break after a body.
        while (self.start < self.end and (self.buf[self.start] == '\r' or self.buf[self.start] == '\n')) self.start += 1;

        const bytes = self.buf[self.start..self.end];
        const len = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse
            return if (bytes.len == max_head) .head_too_large else .incomplete;
        const request = self.parseHead(bytes[0..len]) catch return .invalid_head;
        self.start += len + 4;
        return .{ .request = request };
    }

    fn parseHead(self: *Input, head: []const u8) error{Invalid}!Request {
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        var words = std.mem.splitScalar(u8, lines.first(), ' ');
        const method = words.first();
        const url = words.next() orelse return error.Invalid;
        const version = words.next() orelse return error.Invalid;
        if (words.next() != null or !isToken(method) or url.len == 0) return error.Invalid;
        for (url) |c| if (c < ' ' or c == 0x7f) return error.Invalid;
        const old = std.mem.eql(u8, version, "HTTP/1.0");
        if (!old and !std.mem.eql(u8, version, "HTTP/1.1")) return error.Invalid;

        var close = false;
        var keep_alive = false;
        var length: ?u64 = null;
        var chunked = false;
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.Invalid;
            const name = line[0..colon];
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (!isToken(name)) return error.Invalid;
            for (value) |c| if ((c < ' ' and c != '\t') or c == 0x7f) return error.Invalid;
            if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                if (length != null) return error.Invalid;
                length = try parseSize(value, 10);
            } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
                // Without `chunked` nothing tells where the body ends.
                if (chunked or !std.ascii.eqlIgnoreCase(value, "chunked")) return error.Invalid;
                chunked = true;
            } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
                var options = std.mem.splitScalar(u8, value, ',');
                while (options.next()) |option| {
                    const text = std.mem.trim(u8, option, " \t");
                    if (std.ascii.eqlIgnoreCase(text, "close")) close = true;
                    if (std.ascii.eqlIgnoreCase(text, "keep-alive")) keep_alive = true;
                }
            }
        }
        if (chunked and length != null) return error.Invalid;
        // HTTP/1.0 clients wait for the end of the connection unless they ask otherwise.
        self.closing = close or (old and !keep_alive);
        self.body = if (chunked) .chunk_size else .{ .length = length orelse 0 };
        return .{ .method = method, .url = url, .confirm_keep_alive = old and !self.closing };
    }

    /// Whether all of the body has arrived.
    fn skipBody(self: *Input) error{Invalid}!bool {
        while (true) switch (self.body) {
            .none => return true,
            .length => |left| {
                const rest = left - self.skip(left);
                self.body = if (rest == 0) .none else .{ .length = rest };
                if (rest > 0) return false;
            },
            .chunk_size => {
                const line = try self.takeLine() orelse return false;
                const digits = line[0 .. std.mem.indexOfScalar(u8, line, ';') orelse line.len];
                const size = try parseSize(std.mem.trim(u8, digits, " \t"), 16);
                self.body = if (size == 0) .trailers else .{ .chunk_data = size };
            },
            .chunk_data => |left| {
                const rest = left - self.skip(left);
                self.body = if (rest == 0) .chunk_end else .{ .chunk_data = rest };
                if (rest > 0) return false;
            },
            .chunk_end => {
                if (self.end - self.start < 2) return false;
                if (!std.mem.eql(u8, self.buf[self.start..][0..2], "\r\n")) return error.Invalid;
                self.start += 2;
                self.body = .chunk_size;
            },
            .trailers => {
                const line = try self.takeLine() orelse return false;
                if (line.len == 0) self.body = .none;
            },
        };
    }

    /// Skips at most `len` bytes and returns how many there were.
    fn skip(self: *Input, len: u64) usize {
        const n: usize = @intCast(@min(len, self.end - self.start));
        self.start += n;
        return n;
    }

    fn takeLine(self: *Input) error{Invalid}!?[]const u8 {
        const bytes = self.buf[self.start..self.end];
        const len = std.mem.indexOf(u8, bytes, "\r\n") orelse
            return if (bytes.len == max_head) error.Invalid else null;
        self.start += len + 2;
        return bytes[0..len];
    }
};

/// Not `parseInt` alone, which takes signs and underscores.
fn parseSize(text: []const u8, base: u8) error{Invalid}!u64 {
    for (text) |c| _ = std.fmt.charToDigit(c, base) catch return error.Invalid;
    return std.fmt.parseInt(u64, text, base) catch error.Invalid;
}

fn isToken(text: []const u8) bool {
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    }
    return text.len > 0;
}

/// The requests in `text`, sent `piece` bytes at a time, and how the input ends.
fn expectRequests(text: []const u8, piece: usize, expected: []const []const u8, last: std.meta.Tag(Next)) !void {
    const testing = std.testing;
    const input = try testing.allocator.create(Input);
    defer testing.allocator.destroy(input);
    input.init();
    var sent: usize = 0;
    var seen: usize = 0;
    while (true) switch (input.next()) {
        .request => |request| {
            var buf: [64]u8 = undefined;
            try testing.expect(seen < expected.len);
            try testing.expectEqualStrings(expected[seen], try std.fmt.bufPrint(&buf, "{s} {s}", .{ request.method, request.url }));
            seen += 1;
        },
        .incomplete => if (sent < text.len) {
            const space = input.freeSpace();
            const n = @min(space.len, piece, text.len - sent);
            try testing.expect(n > 0);
            @memcpy(space[0..n], text[sent..][0..n]);
            input.added(n);
            sent += n;
        } else return expectEnd(expected.len, seen, last, .incomplete),
        else => |end| return expectEnd(expected.len, seen, last, end),
    };
}

fn expectEnd(expected: usize, seen: usize, last: std.meta.Tag(Next), end: std.meta.Tag(Next)) !void {
    try std.testing.expectEqual(expected, seen);
    try std.testing.expectEqual(last, end);
}

test "HTTP requests are found however they are split" {
    const text = "GET /a?b=c HTTP/1.1\r\nHost: x\r\nProxy-Connection: close\r\n\r\n" ++
        "POST /length HTTP/1.1\r\ncontent-length:  7 \r\n\r\nGET / H" ++
        "\r\nPUT /chunked HTTP/1.1\r\nTransfer-Encoding: Chunked\r\n\r\n" ++
        "a;name=value\r\n0123456789\r\n2 \r\n\r\n\r\n0\r\nTrailer: x\r\n\r\n" ++
        "OPTIONS * HTTP/1.0\r\nConnection: x, Close\r\nContent-Length: 2\r\n\r\nab" ++
        "GET /after HTTP/1.1\r\n\r\n";
    const requests = [_][]const u8{ "GET /a?b=c", "POST /length", "PUT /chunked", "OPTIONS *" };
    for (1..text.len + 1) |piece| try expectRequests(text, piece, &requests, .finished);
}

test "HTTP requests that keep the connection open" {
    try expectRequests("GET /a HTTP/1.1\r\n\r\nGET /b HTTP/1.1\r\nConnection: keep-alive\r\n\r\n", 9, &.{ "GET /a", "GET /b" }, .incomplete);
    try expectRequests("GET /a HTTP/1.0\r\nConnection: Keep-Alive\r\n\r\nGET /b HTTP/1.0\r\n\r\nGET /c HTTP/1.0\r\n\r\n", 9, &.{ "GET /a", "GET /b" }, .finished);
    try expectRequests("GET /a HTTP/1.1\r\nConnection: keep-alive\r\nConnection: close\r\n\r\nGET /b HTTP/1.1\r\n\r\n", 9, &.{"GET /a"}, .finished);
}

test "HTTP requests that are not valid" {
    const invalid_heads = [_][]const u8{
        "nonsense",
        "GET /",
        "GET  / HTTP/1.1",
        "GET / HTTP/2.0",
        "GET / HTTP/1.1 ",
        "G(T / HTTP/1.1",
        "GET / HTTP/1.1\r\nno colon",
        "GET / HTTP/1.1\r\nSpace : x",
        "GET / HTTP/1.1\r\nA: b\r\n folded",
        "GET / HTTP/1.1\r\nA: b\nC: d",
        "GET / HTTP/1.1\r\nContent-Length:",
        "GET / HTTP/1.1\r\nContent-Length: +1",
        "GET / HTTP/1.1\r\nContent-Length: 1_0",
        "GET / HTTP/1.1\r\nContent-Length: 99999999999999999999",
        "GET / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 1",
        "GET / HTTP/1.1\r\nContent-Length: 1\r\nTransfer-Encoding: chunked",
        "GET / HTTP/1.1\r\nTransfer-Encoding: gzip",
    };
    inline for (invalid_heads) |head| try expectRequests(head ++ "\r\n\r\n", 5, &.{}, .invalid_head);

    const chunked = "GET / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n";
    inline for (.{ "\r\n", "x\r\n", "-1\r\n", "11111111111111111\r\n", "1\r\nabc" }) |body| {
        try expectRequests(chunked ++ body, 5, &.{"GET /"}, .invalid_body);
    }
}

test "HTTP requests at the limit of the size of their headers" {
    const start = "GET / HTTP/1.1\r\nA: ";
    const filler: [max_head]u8 = @splat('x');
    const longest = start ++ filler[0 .. max_head - start.len - 4] ++ "\r\n\r\n";
    for ([_]usize{ 1000, max_head }) |piece| {
        try expectRequests(longest ++ longest, piece, &.{ "GET /", "GET /" }, .incomplete);
        try expectRequests(start ++ &filler, piece, &.{}, .head_too_large);
    }
    try expectRequests("GET / HTTP/1.1\r\nContent-Length: 16384\r\n\r\n" ++ filler ++ longest, 1000, &.{ "GET /", "GET /" }, .incomplete);
}
