const std = @import("std");
const net_mod = @import("net.zig");
const TcpStream = net_mod.TcpStream;
const SocketAddr = net_mod.SocketAddr;
const IpAddr = net_mod.IpAddr;
const NetError = net_mod.NetError;
const future_mod = @import("future.zig");
const Future = future_mod.Future;
const PollResult = future_mod.PollResult;
const Context = future_mod.Context;
const reactor_mod = @import("reactor.zig");
const Reactor = reactor_mod.Reactor;
const result_mod = @import("result_future.zig");
const Result = result_mod.Result;

/// Async HTTP client
///
/// Provides a simple async HTTP client for making requests.

/// HTTP error types
pub const HttpError = error{
    InvalidUrl,
    InvalidResponse,
    UnsupportedScheme,
    ConnectionFailed,
    ReadError,
    WriteError,
    Timeout,
    TooManyRedirects,
};

/// HTTP methods
pub const Method = enum {
    GET,
    POST,
    PUT,
    DELETE,
    HEAD,
    PATCH,
    OPTIONS,

    pub fn toString(self: Method) []const u8 {
        return switch (self) {
            .GET => "GET",
            .POST => "POST",
            .PUT => "PUT",
            .DELETE => "DELETE",
            .HEAD => "HEAD",
            .PATCH => "PATCH",
            .OPTIONS => "OPTIONS",
        };
    }
};

/// HTTP version
pub const Version = enum {
    HTTP_1_0,
    HTTP_1_1,
    HTTP_2_0,

    pub fn toString(self: Version) []const u8 {
        return switch (self) {
            .HTTP_1_0 => "HTTP/1.0",
            .HTTP_1_1 => "HTTP/1.1",
            .HTTP_2_0 => "HTTP/2.0",
        };
    }
};

/// HTTP headers
pub const Headers = struct {
    map: std.StringHashMap([]const u8),

    pub fn init(allocator: std.mem.Allocator) Headers {
        return .{
            .map = std.StringHashMap([]const u8).init(allocator),
        };
    }

    pub fn deinit(self: *Headers) void {
        self.map.deinit();
    }

    pub fn set(self: *Headers, key: []const u8, value: []const u8) !void {
        try self.map.put(key, value);
    }

    pub fn get(self: *const Headers, key: []const u8) ?[]const u8 {
        return self.map.get(key);
    }
};

/// HTTP request
pub const Request = struct {
    method: Method,
    url: []const u8,
    version: Version,
    headers: Headers,
    body: ?[]const u8,

    pub fn init(allocator: std.mem.Allocator, method: Method, url: []const u8) Request {
        return .{
            .method = method,
            .url = url,
            .version = .HTTP_1_1,
            .headers = Headers.init(allocator),
            .body = null,
        };
    }

    pub fn deinit(self: *Request) void {
        self.headers.deinit();
    }

    pub fn setHeader(self: *Request, key: []const u8, value: []const u8) !void {
        try self.headers.set(key, value);
    }

    pub fn setBody(self: *Request, body: []const u8) void {
        self.body = body;
    }
};

/// HTTP response
pub const Response = struct {
    version: Version,
    status_code: u16,
    status_text: []const u8,
    headers: Headers,
    body: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Response) void {
        self.headers.deinit();
        self.allocator.free(self.body);
    }
};

/// URL parser result
pub const ParsedUrl = struct {
    scheme: []const u8,
    host: []const u8,
    port: u16,
    path: []const u8,
};

/// Parse a URL
fn parseUrl(url: []const u8) !ParsedUrl {
    // Simple URL parsing (scheme://host:port/path)
    var scheme_end: usize = 0;
    while (scheme_end < url.len and url[scheme_end] != ':') : (scheme_end += 1) {}

    if (scheme_end >= url.len or scheme_end + 3 > url.len) {
        return error.InvalidUrl;
    }

    const scheme = url[0..scheme_end];

    // Skip "://"
    const host_start = scheme_end + 3;
    if (url[scheme_end + 1] != '/' or url[scheme_end + 2] != '/') {
        return error.InvalidUrl;
    }

    // Find host end (either : or /)
    var host_end = host_start;
    while (host_end < url.len and url[host_end] != ':' and url[host_end] != '/') : (host_end += 1) {}

    const host = url[host_start..host_end];

    // Default ports
    var port: u16 = if (std.mem.eql(u8, scheme, "https")) 443 else 80;
    var path_start = host_end;

    // Check for explicit port
    if (host_end < url.len and url[host_end] == ':') {
        const port_start = host_end + 1;
        var port_end = port_start;
        while (port_end < url.len and url[port_end] != '/') : (port_end += 1) {}

        port = std.fmt.parseInt(u16, url[port_start..port_end], 10) catch return error.InvalidUrl;
        path_start = port_end;
    }

    // Path
    const path = if (path_start < url.len) url[path_start..] else "/";

    return ParsedUrl{
        .scheme = scheme,
        .host = host,
        .port = port,
        .path = path,
    };
}

/// HTTP client
pub const Client = struct {
    reactor: *Reactor,
    allocator: std.mem.Allocator,

    pub fn init(reactor: *Reactor, allocator: std.mem.Allocator) Client {
        return .{
            .reactor = reactor,
            .allocator = allocator,
        };
    }

    /// Make a GET request
    pub fn get(self: *Client, url: []const u8) RequestFuture {
        const req = Request.init(self.allocator, .GET, url);
        return self.send(req);
    }

    /// Make a POST request
    pub fn post(self: *Client, url: []const u8, body: []const u8) RequestFuture {
        var req = Request.init(self.allocator, .POST, url);
        req.setBody(body);
        return self.send(req);
    }

    /// Send a request
    pub fn send(self: *Client, request: Request) RequestFuture {
        return RequestFuture{
            .client = self,
            .request = request,
            .state = .ParseUrl,
            .parsed_url = undefined,
            .stream = null,
            .connect_fut = null,
            .write_fut = null,
            .read_fut = null,
            .request_buffer = .empty,
            .read_buf = undefined,
            .response_buffer = .empty,
        };
    }
};

fn resolveHost(allocator: std.mem.Allocator, host: []const u8, port: u16) !SocketAddr {
    if (std.mem.eql(u8, host, "localhost")) {
        return SocketAddr.init(IpAddr.localhost(), port);
    }
    if (std.net.Address.parseIp4(host, port)) |addr| {
        return SocketAddr.fromNative(addr);
    } else |_| {}
    if (std.net.Address.parseIp6(host, port)) |addr| {
        return SocketAddr.fromNative(addr);
    } else |_| {}

    const list = try std.net.getAddressList(allocator, host, port);
    defer list.deinit();
    if (list.addrs.len == 0) return error.UnknownHostName;
    return SocketAddr.fromNative(list.addrs[0]);
}

/// Future for HTTP request
pub const RequestFuture = struct {
    client: *Client,
    request: Request,
    state: enum {
        ParseUrl,
        Connect,
        SendRequest,
        ReadResponse,
        Done,
    },
    parsed_url: ParsedUrl,
    stream: ?TcpStream,
    connect_fut: ?net_mod.ConnectFuture,
    write_fut: ?net_mod.TcpWriteAllFuture,
    read_fut: ?net_mod.TcpReadFuture,
    request_buffer: std.ArrayList(u8),
    read_buf: [4096]u8,
    response_buffer: std.ArrayList(u8),

    pub fn deinit(self: *@This()) void {
        if (self.stream) |*s| {
            s.close();
            self.stream = null;
        }
        self.request_buffer.deinit(self.client.allocator);
        self.response_buffer.deinit(self.client.allocator);
    }

    fn fail(self: *@This(), err: HttpError) PollResult(Result(Response, HttpError)) {
        self.deinit();
        self.state = .Done;
        return .{ .Ready = Result(Response, HttpError).err_value(err) };
    }

    pub fn poll(self: *@This(), ctx: *Context) PollResult(Result(Response, HttpError)) {
        while (true) {
            switch (self.state) {
                .ParseUrl => {
                    self.parsed_url = parseUrl(self.request.url) catch {
                        return self.fail(HttpError.InvalidUrl);
                    };

                    if (!std.mem.eql(u8, self.parsed_url.scheme, "http")) {
                        return self.fail(HttpError.UnsupportedScheme);
                    }

                    const addr = resolveHost(self.client.allocator, self.parsed_url.host, self.parsed_url.port) catch {
                        return self.fail(HttpError.ConnectionFailed);
                    };
                    self.connect_fut = net_mod.connect(addr, self.client.reactor, self.client.allocator);
                    self.state = .Connect;
                    continue;
                },
                .Connect => {
                    switch (self.connect_fut.?.poll(ctx)) {
                        .Ready => |result| {
                            self.connect_fut = null;
                            switch (result) {
                                .ok => |stream| {
                                    self.stream = stream;
                                    self.state = .SendRequest;
                                    continue;
                                },
                                .err => return self.fail(HttpError.ConnectionFailed),
                            }
                        },
                        .Pending => return .Pending,
                    }
                },
                .SendRequest => {
                    if (self.write_fut == null) {
                        const alloc = self.client.allocator;
                        var line_buf: [1024]u8 = undefined;
                        const req_line = std.fmt.bufPrint(&line_buf, "{s} {s} {s}\r\n", .{
                            self.request.method.toString(),
                            self.parsed_url.path,
                            self.request.version.toString(),
                        }) catch return self.fail(HttpError.WriteError);
                        self.request_buffer.appendSlice(alloc, req_line) catch return self.fail(HttpError.WriteError);

                        if (self.request.headers.get("Host") == null) {
                            const host_line = std.fmt.bufPrint(&line_buf, "Host: {s}\r\n", .{self.parsed_url.host}) catch return self.fail(HttpError.WriteError);
                            self.request_buffer.appendSlice(alloc, host_line) catch return self.fail(HttpError.WriteError);
                        }

                        var iter = self.request.headers.map.iterator();
                        while (iter.next()) |entry| {
                            self.request_buffer.appendSlice(alloc, entry.key_ptr.*) catch return self.fail(HttpError.WriteError);
                            self.request_buffer.appendSlice(alloc, ": ") catch return self.fail(HttpError.WriteError);
                            self.request_buffer.appendSlice(alloc, entry.value_ptr.*) catch return self.fail(HttpError.WriteError);
                            self.request_buffer.appendSlice(alloc, "\r\n") catch return self.fail(HttpError.WriteError);
                        }

                        if (self.request.body) |body| {
                            const cl_line = std.fmt.bufPrint(&line_buf, "Content-Length: {d}\r\n", .{body.len}) catch return self.fail(HttpError.WriteError);
                            self.request_buffer.appendSlice(alloc, cl_line) catch return self.fail(HttpError.WriteError);
                        }

                        self.request_buffer.appendSlice(alloc, "Connection: close\r\n\r\n") catch return self.fail(HttpError.WriteError);

                        if (self.request.body) |body| {
                            self.request_buffer.appendSlice(alloc, body) catch return self.fail(HttpError.WriteError);
                        }

                        self.write_fut = self.stream.?.writeAll(self.request_buffer.items);
                    }

                    switch (self.write_fut.?.poll(ctx)) {
                        .Ready => |result| {
                            self.write_fut = null;
                            self.request_buffer.clearAndFree(self.client.allocator);
                            switch (result) {
                                .ok => {
                                    self.state = .ReadResponse;
                                    continue;
                                },
                                .err => return self.fail(HttpError.WriteError),
                            }
                        },
                        .Pending => return .Pending,
                    }
                },
                .ReadResponse => {
                    if (self.read_fut == null) {
                        self.read_fut = self.stream.?.read(&self.read_buf);
                    }

                    switch (self.read_fut.?.poll(ctx)) {
                        .Ready => |result| {
                            self.read_fut = null;
                            switch (result) {
                                .ok => |n| {
                                    if (n == 0) {
                                        self.state = .Done;
                                        continue;
                                    }

                                    self.response_buffer.appendSlice(self.client.allocator, self.read_buf[0..n]) catch {
                                        return self.fail(HttpError.ReadError);
                                    };
                                    continue;
                                },
                                .err => return self.fail(HttpError.ReadError),
                            }
                        },
                        .Pending => return .Pending,
                    }
                },
                .Done => {
                    if (self.stream) |*s| {
                        s.close();
                        self.stream = null;
                    }

                    const raw = self.response_buffer.items;
                    const header_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse {
                        return self.fail(HttpError.InvalidResponse);
                    };
                    const header_block = raw[0..header_end];
                    const body_slice = raw[header_end + 4 ..];

                    var lines = std.mem.splitSequence(u8, header_block, "\r\n");
                    const status_line = lines.next() orelse return self.fail(HttpError.InvalidResponse);
                    var status_parts = std.mem.splitScalar(u8, status_line, ' ');
                    _ = status_parts.next() orelse return self.fail(HttpError.InvalidResponse);
                    const code_str = status_parts.next() orelse return self.fail(HttpError.InvalidResponse);
                    const status_code = std.fmt.parseInt(u16, code_str, 10) catch {
                        return self.fail(HttpError.InvalidResponse);
                    };
                    const status_text = status_parts.rest();

                    var headers = Headers.init(self.client.allocator);
                    errdefer headers.deinit();
                    while (lines.next()) |line| {
                        if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
                            const name = std.mem.trim(u8, line[0..colon], " \t");
                            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
                            headers.set(name, val) catch return self.fail(HttpError.ReadError);
                        }
                    }

                    const body_owned = self.client.allocator.dupe(u8, body_slice) catch {
                        headers.deinit();
                        return self.fail(HttpError.ReadError);
                    };
                    const status_text_owned = if (status_text.len > 0) status_text else "OK";
                    self.response_buffer.clearAndFree(self.client.allocator);

                    const response = Response{
                        .version = .HTTP_1_1,
                        .status_code = status_code,
                        .status_text = status_text_owned,
                        .headers = headers,
                        .body = body_owned,
                        .allocator = self.client.allocator,
                    };

                    return .{ .Ready = Result(Response, HttpError).ok_value(response) };
                },
            }
        }
    }
};

// =================================================================================
//                                    TESTS
// =================================================================================

test "parseUrl - basic" {
    const testing = std.testing;

    const result = try parseUrl("http://example.com/path");
    try testing.expectEqualStrings("http", result.scheme);
    try testing.expectEqualStrings("example.com", result.host);
    try testing.expectEqual(@as(u16, 80), result.port);
    try testing.expectEqualStrings("/path", result.path);
}

test "parseUrl - with port" {
    const testing = std.testing;

    const result = try parseUrl("http://example.com:8080/path");
    try testing.expectEqualStrings("http", result.scheme);
    try testing.expectEqualStrings("example.com", result.host);
    try testing.expectEqual(@as(u16, 8080), result.port);
    try testing.expectEqualStrings("/path", result.path);
}

test "parseUrl - https default port" {
    const testing = std.testing;

    const result = try parseUrl("https://example.com/path");
    try testing.expectEqual(@as(u16, 443), result.port);
}
