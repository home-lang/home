const std = @import("std");
const posix = std.posix;

// Re-export AWS services (runtime clients)
pub const sqs = @import("sqs.zig");
pub const ses = @import("ses.zig");
pub const sns = @import("sns.zig");
pub const dynamodb = @import("dynamodb.zig");
pub const s3 = @import("s3.zig");

// Re-export CloudFormation infrastructure-as-code modules
pub const cloudformation = @import("cloudformation.zig");
pub const resources = @import("resources/resources.zig");
pub const presets = @import("presets.zig");

// Convenience re-exports for CloudFormation
pub const Builder = cloudformation.Builder;
pub const Template = cloudformation.Template;
pub const CfValue = cloudformation.CfValue;
pub const Fn = cloudformation.Fn;
pub const Resource = cloudformation.Resource;
pub const Parameter = cloudformation.Parameter;
pub const Output = cloudformation.Output;

// Resource modules
pub const Storage = resources.Storage;
pub const Compute = resources.Compute;
pub const Database = resources.Database;
pub const Network = resources.Network;

// Presets
pub const Presets = presets.Presets;

/// AWS region definitions
pub const Region = enum {
    us_east_1,
    us_east_2,
    us_west_1,
    us_west_2,
    eu_west_1,
    eu_west_2,
    eu_west_3,
    eu_central_1,
    eu_north_1,
    ap_northeast_1,
    ap_northeast_2,
    ap_southeast_1,
    ap_southeast_2,
    ap_south_1,
    sa_east_1,
    ca_central_1,

    pub fn toString(self: Region) []const u8 {
        return switch (self) {
            .us_east_1 => "us-east-1",
            .us_east_2 => "us-east-2",
            .us_west_1 => "us-west-1",
            .us_west_2 => "us-west-2",
            .eu_west_1 => "eu-west-1",
            .eu_west_2 => "eu-west-2",
            .eu_west_3 => "eu-west-3",
            .eu_central_1 => "eu-central-1",
            .eu_north_1 => "eu-north-1",
            .ap_northeast_1 => "ap-northeast-1",
            .ap_northeast_2 => "ap-northeast-2",
            .ap_southeast_1 => "ap-southeast-1",
            .ap_southeast_2 => "ap-southeast-2",
            .ap_south_1 => "ap-south-1",
            .sa_east_1 => "sa-east-1",
            .ca_central_1 => "ca-central-1",
        };
    }

    pub fn fromString(s: []const u8) ?Region {
        const map = std.StaticStringMap(Region).initComptime(.{
            .{ "us-east-1", .us_east_1 },
            .{ "us-east-2", .us_east_2 },
            .{ "us-west-1", .us_west_1 },
            .{ "us-west-2", .us_west_2 },
            .{ "eu-west-1", .eu_west_1 },
            .{ "eu-west-2", .eu_west_2 },
            .{ "eu-west-3", .eu_west_3 },
            .{ "eu-central-1", .eu_central_1 },
            .{ "eu-north-1", .eu_north_1 },
            .{ "ap-northeast-1", .ap_northeast_1 },
            .{ "ap-northeast-2", .ap_northeast_2 },
            .{ "ap-southeast-1", .ap_southeast_1 },
            .{ "ap-southeast-2", .ap_southeast_2 },
            .{ "ap-south-1", .ap_south_1 },
            .{ "sa-east-1", .sa_east_1 },
            .{ "ca-central-1", .ca_central_1 },
        });
        return map.get(s);
    }
};

/// AWS credentials
pub const Credentials = struct {
    access_key_id: []const u8,
    secret_access_key: []const u8,
    session_token: ?[]const u8 = null,

    pub fn init(access_key_id: []const u8, secret_access_key: []const u8) Credentials {
        return .{
            .access_key_id = access_key_id,
            .secret_access_key = secret_access_key,
        };
    }

    pub fn withSessionToken(access_key_id: []const u8, secret_access_key: []const u8, session_token: []const u8) Credentials {
        return .{
            .access_key_id = access_key_id,
            .secret_access_key = secret_access_key,
            .session_token = session_token,
        };
    }

    /// Load credentials from environment variables
    pub fn fromEnvironment() ?Credentials {
        const access_key = std.posix.getenv("AWS_ACCESS_KEY_ID") orelse return null;
        const secret_key = std.posix.getenv("AWS_SECRET_ACCESS_KEY") orelse return null;
        const session_token = std.posix.getenv("AWS_SESSION_TOKEN");

        return .{
            .access_key_id = access_key,
            .secret_access_key = secret_key,
            .session_token = session_token,
        };
    }
};

/// AWS client configuration
pub const Config = struct {
    credentials: Credentials,
    region: Region,
    endpoint: ?[]const u8 = null, // Override for local testing

    pub fn init(credentials: Credentials, region: Region) Config {
        return .{
            .credentials = credentials,
            .region = region,
        };
    }

    pub fn withEndpoint(credentials: Credentials, region: Region, endpoint: []const u8) Config {
        return .{
            .credentials = credentials,
            .region = region,
            .endpoint = endpoint,
        };
    }
};

/// AWS Signature Version 4 signing
pub const Signer = struct {
    allocator: std.mem.Allocator,
    credentials: Credentials,
    region: []const u8,
    service: []const u8,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, credentials: Credentials, region: []const u8, service: []const u8) Self {
        return .{
            .allocator = allocator,
            .credentials = credentials,
            .region = region,
            .service = service,
        };
    }

    fn hasControlChars(s: []const u8) bool {
        for (s) |c| {
            if (c == '\r' or c == '\n' or c == 0) return true;
        }
        return false;
    }

    fn writeUriEncoded(writer: *std.Io.Writer, input: []const u8, encode_slash: bool) !void {
        const hex = "0123456789ABCDEF";
        for (input) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~' or (!encode_slash and c == '/')) {
                try writer.writeByte(c);
            } else {
                try writer.writeByte('%');
                try writer.writeByte(hex[c >> 4]);
                try writer.writeByte(hex[c & 0x0F]);
            }
        }
    }

    fn writeCanonicalQuery(self: *const Self, writer: *std.Io.Writer, query: []const u8) !void {
        if (query.len == 0) return;
        const Pair = struct { key: []u8, val: []u8 };
        var pairs: std.ArrayList(Pair) = .empty;
        defer {
            for (pairs.items) |p| {
                self.allocator.free(p.key);
                self.allocator.free(p.val);
            }
            pairs.deinit(self.allocator);
        }
        var it = std.mem.splitScalar(u8, query, '&');
        while (it.next()) |part| {
            if (part.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, part, '=');
            const raw_k = if (eq) |i| part[0..i] else part;
            const raw_v = if (eq) |i| part[i + 1 ..] else "";
            var kb: std.Io.Writer.Allocating = .init(self.allocator);
            errdefer kb.deinit();
            try writeUriEncoded(&kb.writer, raw_k, true);
            const ek = try kb.toOwnedSlice();
            errdefer self.allocator.free(ek);
            var vb: std.Io.Writer.Allocating = .init(self.allocator);
            errdefer vb.deinit();
            try writeUriEncoded(&vb.writer, raw_v, true);
            const ev = try vb.toOwnedSlice();
            errdefer self.allocator.free(ev);
            try pairs.append(self.allocator, .{ .key = ek, .val = ev });
        }
        std.mem.sort(Pair, pairs.items, {}, struct {
            fn lessThan(_: void, a: Pair, b: Pair) bool {
                const ord = std.mem.order(u8, a.key, b.key);
                if (ord != .eq) return ord == .lt;
                return std.mem.lessThan(u8, a.val, b.val);
            }
        }.lessThan);
        for (pairs.items, 0..) |p, idx| {
            if (idx > 0) try writer.writeByte('&');
            try writer.writeAll(p.key);
            try writer.writeByte('=');
            try writer.writeAll(p.val);
        }
    }

    fn writeNormalizedHeaderValue(writer: *std.Io.Writer, raw: []const u8) !void {
        const trimmed = std.mem.trim(u8, raw, " \t");
        var prev_space = false;
        for (trimmed) |c| {
            if (c == ' ' or c == '\t') {
                if (!prev_space) {
                    try writer.writeByte(' ');
                    prev_space = true;
                }
            } else {
                try writer.writeByte(c);
                prev_space = false;
            }
        }
    }

    /// Sign a request with AWS Signature Version 4
    pub fn sign(
        self: *Self,
        method: []const u8,
        uri: []const u8,
        query: []const u8,
        headers: []const [2][]const u8,
        payload: []const u8,
        timestamp: i64,
    ) !SignedRequest {
        if (hasControlChars(method) or hasControlChars(uri) or hasControlChars(query) or
            hasControlChars(self.region) or hasControlChars(self.service))
        {
            return error.InvalidRequest;
        }
        for (headers) |h| {
            if (h[0].len == 0 or hasControlChars(h[0]) or hasControlChars(h[1])) {
                return error.InvalidHeader;
            }
        }
        if (self.credentials.session_token) |tok| {
            if (hasControlChars(tok)) return error.InvalidHeader;
        }

        var datetime_buf: [16]u8 = undefined;
        var date_buf: [8]u8 = undefined;

        const datetime = formatIso8601(&datetime_buf, timestamp);
        const date = datetime[0..8];
        @memcpy(&date_buf, date);

        // Create canonical request
        var canonical: std.Io.Writer.Allocating = .init(self.allocator);
        defer canonical.deinit();
        const cw = &canonical.writer;

        // Method
        try cw.writeAll(method);
        try cw.writeAll("\n");

        // Canonical URI
        if (uri.len == 0) {
            try cw.writeAll("/");
        } else {
            try writeUriEncoded(cw, uri, false);
        }
        try cw.writeAll("\n");

        // Canonical Query string (URI-encoded & sorted)
        try self.writeCanonicalQuery(cw, query);
        try cw.writeAll("\n");

        // Collect all headers, ensuring x-amz-date and x-amz-security-token (when present) are signed.
        const HdrPair = struct { lower_name: []u8, value: []const u8 };
        var all_headers: std.ArrayList(HdrPair) = .empty;
        defer {
            for (all_headers.items) |h| self.allocator.free(h.lower_name);
            all_headers.deinit(self.allocator);
        }

        var has_sec_token = false;
        var has_amz_date = false;
        for (headers) |h| {
            const lower = try std.ascii.allocLowerString(self.allocator, std.mem.trim(u8, h[0], " \t"));
            errdefer self.allocator.free(lower);
            if (std.mem.eql(u8, lower, "x-amz-security-token")) has_sec_token = true;
            if (std.mem.eql(u8, lower, "x-amz-date")) has_amz_date = true;
            try all_headers.append(self.allocator, .{ .lower_name = lower, .value = h[1] });
        }
        if (!has_amz_date) {
            const lower = try self.allocator.dupe(u8, "x-amz-date");
            errdefer self.allocator.free(lower);
            try all_headers.append(self.allocator, .{ .lower_name = lower, .value = datetime });
        }
        if (self.credentials.session_token) |tok| {
            if (!has_sec_token and tok.len > 0) {
                const lower = try self.allocator.dupe(u8, "x-amz-security-token");
                errdefer self.allocator.free(lower);
                try all_headers.append(self.allocator, .{ .lower_name = lower, .value = tok });
            }
        }

        // Sort headers by lowercase name; combine duplicates with commas per AWS SigV4 spec.
        std.mem.sort(HdrPair, all_headers.items, {}, struct {
            fn lessThan(_: void, a: HdrPair, b: HdrPair) bool {
                return std.mem.lessThan(u8, a.lower_name, b.lower_name);
            }
        }.lessThan);

        var signed_headers: std.Io.Writer.Allocating = .init(self.allocator);
        defer signed_headers.deinit();
        const shw = &signed_headers.writer;

        var idx: usize = 0;
        var unique_count: usize = 0;
        while (idx < all_headers.items.len) {
            const name = all_headers.items[idx].lower_name;
            if (unique_count > 0) try shw.writeByte(';');
            try shw.writeAll(name);
            unique_count += 1;

            try cw.writeAll(name);
            try cw.writeByte(':');
            try writeNormalizedHeaderValue(cw, all_headers.items[idx].value);
            idx += 1;
            while (idx < all_headers.items.len and std.mem.eql(u8, all_headers.items[idx].lower_name, name)) : (idx += 1) {
                try cw.writeByte(',');
                try writeNormalizedHeaderValue(cw, all_headers.items[idx].value);
            }
            try cw.writeByte('\n');
        }
        try cw.writeByte('\n');

        try cw.writeAll(signed_headers.written());
        try cw.writeAll("\n");

        // Payload hash
        var payload_hash: [64]u8 = undefined;
        sha256Hex(payload, &payload_hash);
        try cw.writeAll(&payload_hash);

        // Hash the canonical request
        var canonical_hash: [64]u8 = undefined;
        sha256Hex(canonical.written(), &canonical_hash);

        // Create string to sign
        var string_to_sign: std.Io.Writer.Allocating = .init(self.allocator);
        defer string_to_sign.deinit();
        const stsw = &string_to_sign.writer;

        try stsw.writeAll("AWS4-HMAC-SHA256\n");
        try stsw.writeAll(datetime);
        try stsw.writeAll("\n");
        try stsw.print("{s}/{s}/{s}/aws4_request\n", .{ &date_buf, self.region, self.service });
        try stsw.writeAll(&canonical_hash);

        // Calculate signing key (zeroize all key material on exit)
        var k_date: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &k_date);
        var k_region: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &k_region);
        var k_service: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &k_service);
        var k_signing: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &k_signing);

        var key_buf: [256]u8 = undefined;
        defer std.crypto.secureZero(u8, &key_buf);
        const aws4_key = std.fmt.bufPrint(&key_buf, "AWS4{s}", .{self.credentials.secret_access_key}) catch return error.KeyTooLong;

        hmacSha256(aws4_key, &date_buf, &k_date);
        hmacSha256(&k_date, self.region, &k_region);
        hmacSha256(&k_region, self.service, &k_service);
        hmacSha256(&k_service, "aws4_request", &k_signing);

        // Calculate signature
        var signature: [32]u8 = undefined;
        hmacSha256(&k_signing, string_to_sign.written(), &signature);

        var signature_hex: [64]u8 = undefined;
        _ = std.fmt.bufPrint(&signature_hex, "{x}", .{signature}) catch {};

        // Build authorization header
        var auth_header: std.Io.Writer.Allocating = .init(self.allocator);
        defer auth_header.deinit();
        const ahw = &auth_header.writer;

        try ahw.print("AWS4-HMAC-SHA256 Credential={s}/{s}/{s}/{s}/aws4_request, SignedHeaders={s}, Signature={s}", .{
            self.credentials.access_key_id,
            &date_buf,
            self.region,
            self.service,
            signed_headers.written(),
            &signature_hex,
        });

        const auth = try auth_header.toOwnedSlice();
        errdefer self.allocator.free(auth);
        const dt = try self.allocator.dupe(u8, datetime);
        errdefer self.allocator.free(dt);
        const content_hash = try self.allocator.dupe(u8, &payload_hash);

        return SignedRequest{
            .authorization = auth,
            .x_amz_date = dt,
            .x_amz_content_sha256 = content_hash,
            .allocator = self.allocator,
        };
    }

    fn writeLowerAscii(writer: *std.Io.Writer, value: []const u8) !void {
        for (value) |byte| try writer.writeByte(std.ascii.toLower(byte));
    }

    fn formatIso8601(buf: *[16]u8, timestamp: i64) []const u8 {
        const epoch_secs: u64 = if (timestamp < 0) 0 else @intCast(timestamp);
        const days_since_epoch = epoch_secs / 86400;
        const time_of_day = epoch_secs % 86400;

        // Calculate date (simplified)
        var year: u32 = 1970;
        var remaining_days = days_since_epoch;

        while (remaining_days >= 365) {
            const is_leap = (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
            const year_days: u32 = if (is_leap) 366 else 365;
            if (remaining_days < year_days) break;
            remaining_days -= year_days;
            year += 1;
        }

        const is_leap = (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
        const days_per_month = if (is_leap)
            [_]u32{ 31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
        else
            [_]u32{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };

        var month: u32 = 1;
        for (days_per_month) |dm| {
            if (remaining_days < dm) break;
            remaining_days -= dm;
            month += 1;
        }
        const day = @as(u32, @intCast(remaining_days)) + 1;

        const hour = @as(u32, @intCast(time_of_day / 3600));
        const minute = @as(u32, @intCast((time_of_day % 3600) / 60));
        const second = @as(u32, @intCast(time_of_day % 60));

        _ = std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{ year, month, day, hour, minute, second }) catch {};
        return buf;
    }

    fn sha256Hex(data: []const u8, out: *[64]u8) void {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &hash, .{});
        _ = std.fmt.bufPrint(out, "{x}", .{hash}) catch {};
    }

    fn hmacSha256(key: []const u8, data: []const u8, out: *[32]u8) void {
        var mac = std.crypto.auth.hmac.sha2.HmacSha256.init(key);
        mac.update(data);
        mac.final(out);
    }
};

/// Result of signing a request
pub const SignedRequest = struct {
    authorization: []const u8,
    x_amz_date: []const u8,
    x_amz_content_sha256: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *SignedRequest) void {
        self.allocator.free(self.authorization);
        self.allocator.free(self.x_amz_date);
        self.allocator.free(self.x_amz_content_sha256);
    }
};

/// HTTP client for AWS services (enforces HTTPS/TLS, full request transmission, and bounded responses)
pub const HttpClient = struct {
    allocator: std.mem.Allocator,
    max_response_bytes: usize = 16 * 1024 * 1024,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Self) void {
        _ = self;
    }

    fn hasControlOrCrlf(s: []const u8) bool {
        for (s) |c| {
            if ((c < 0x20 and c != '\t') or c == 0x7f) return true;
        }
        return false;
    }

    fn parseHttpMethod(method: []const u8) !std.http.Method {
        if (std.mem.eql(u8, method, "GET")) return .GET;
        if (std.mem.eql(u8, method, "HEAD")) return .HEAD;
        if (std.mem.eql(u8, method, "POST")) return .POST;
        if (std.mem.eql(u8, method, "PUT")) return .PUT;
        if (std.mem.eql(u8, method, "DELETE")) return .DELETE;
        if (std.mem.eql(u8, method, "PATCH")) return .PATCH;
        if (std.mem.eql(u8, method, "OPTIONS")) return .OPTIONS;
        return error.UnsupportedMethod;
    }

    const BoundedResponseWriter = struct {
        allocator: std.mem.Allocator,
        list: std.ArrayListUnmanaged(u8) = .empty,
        max_bytes: usize,
        overflowed: bool = false,
        writer: std.Io.Writer,

        fn init(allocator: std.mem.Allocator, max_bytes: usize, buf: []u8) BoundedResponseWriter {
            return .{
                .allocator = allocator,
                .max_bytes = max_bytes,
                .writer = .{
                    .vtable = &.{ .drain = drain },
                    .buffer = buf,
                },
            };
        }

        fn deinit(self: *BoundedResponseWriter) void {
            self.list.deinit(self.allocator);
        }

        fn appendBounded(self: *BoundedResponseWriter, chunk: []const u8) std.Io.Writer.Error!void {
            if (chunk.len == 0) return;
            const avail = self.max_bytes -| self.list.items.len;
            if (chunk.len > avail) {
                self.overflowed = true;
                return error.WriteFailed;
            }
            self.list.appendSlice(self.allocator, chunk) catch return error.WriteFailed;
        }

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *BoundedResponseWriter = @fieldParentPtr("writer", w);
            try self.appendBounded(w.buffered());
            w.end = 0;

            var total: usize = 0;
            if (data.len > 1) {
                for (data[0 .. data.len - 1]) |slice| {
                    try self.appendBounded(slice);
                    total += slice.len;
                }
            }
            if (data.len > 0) {
                const pattern = data[data.len - 1];
                for (0..splat) |_| {
                    try self.appendBounded(pattern);
                    total += pattern.len;
                }
            }
            return total;
        }

        fn finish(self: *BoundedResponseWriter) ![]u8 {
            try self.appendBounded(self.writer.buffered());
            self.writer.end = 0;
            return self.list.toOwnedSlice(self.allocator);
        }
    };

    pub fn request(
        self: *Self,
        method: []const u8,
        host: []const u8,
        port: u16,
        path: []const u8,
        headers: []const [2][]const u8,
        body: []const u8,
    ) !Response {
        // Reject CRLF / NUL / control-char injection in request line and headers.
        if (host.len == 0 or hasControlOrCrlf(method) or hasControlOrCrlf(host) or hasControlOrCrlf(path)) {
            return error.InvalidHeader;
        }
        if (std.mem.indexOfAny(u8, host, "/\\@? ") != null) {
            return error.InvalidHost;
        }
        const http_method = try parseHttpMethod(method);

        var extra_headers = try self.allocator.alloc(std.http.Header, headers.len);
        defer self.allocator.free(extra_headers);
        for (headers, 0..) |h, i| {
            if (h[0].len == 0 or hasControlOrCrlf(h[0]) or hasControlOrCrlf(h[1]) or
                std.mem.indexOfScalar(u8, h[0], ':') != null)
            {
                return error.InvalidHeader;
            }
            extra_headers[i] = .{ .name = h[0], .value = h[1] };
        }

        const norm_path: []const u8 = if (path.len == 0) "/" else path;
        const url = if (port == 443 or port == 0)
            try std.fmt.allocPrint(self.allocator, "https://{s}{s}", .{ host, norm_path })
        else
            try std.fmt.allocPrint(self.allocator, "https://{s}:{d}{s}", .{ host, port, norm_path });
        defer self.allocator.free(url);

        var threaded = std.Io.Threaded.init(self.allocator, .{ .environ = std.process.Environ.empty });
        defer threaded.deinit();

        var client = std.http.Client{
            .allocator = self.allocator,
            .io = threaded.io(),
        };
        defer client.deinit();

        var scratch: [8192]u8 = undefined;
        var bounded = BoundedResponseWriter.init(self.allocator, self.max_response_bytes, &scratch);
        defer bounded.deinit();

        const fetch_res = client.fetch(.{
            .location = .{ .url = url },
            .method = http_method,
            .payload = if (body.len > 0) body else null,
            .extra_headers = extra_headers,
            .redirect_behavior = .not_allowed,
            .response_writer = &bounded.writer,
        }) catch |err| {
            if (bounded.overflowed) return error.ResponseTooLarge;
            return err;
        };

        const resp_body = bounded.finish() catch |err| {
            if (bounded.overflowed) return error.ResponseTooLarge;
            return err;
        };

        return Response{
            .status = @intFromEnum(fetch_res.status),
            .body = resp_body,
            .allocator = self.allocator,
        };
    }
};

/// HTTP response
pub const Response = struct {
    status: u16,
    body: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Response) void {
        self.allocator.free(self.body);
    }

    pub fn isSuccess(self: *const Response) bool {
        return self.status >= 200 and self.status < 300;
    }
};

/// AWS error types
pub const AwsError = error{
    AccessDenied,
    InvalidCredentials,
    ResourceNotFound,
    ServiceUnavailable,
    Throttling,
    ValidationError,
    UnknownError,
    ConnectionFailed,
    SocketError,
    SendFailed,
    RecvFailed,
    BufferOverflow,
    KeyTooLong,
    OutOfMemory,
};

// Tests
test "region toString" {
    try std.testing.expectEqualStrings("us-east-1", Region.us_east_1.toString());
    try std.testing.expectEqualStrings("eu-west-1", Region.eu_west_1.toString());
}

test "region fromString" {
    try std.testing.expectEqual(Region.us_east_1, Region.fromString("us-east-1").?);
    try std.testing.expect(Region.fromString("invalid") == null);
}

test "credentials init" {
    const creds = Credentials.init("access_key", "secret_key");
    try std.testing.expectEqualStrings("access_key", creds.access_key_id);
    try std.testing.expect(creds.session_token == null);
}

test "config init" {
    const creds = Credentials.init("key", "secret");
    const config = Config.init(creds, .us_east_1);
    try std.testing.expectEqual(Region.us_east_1, config.region);
}

test "public runtime service declarations" {
    std.testing.refAllDecls(sqs);
    std.testing.refAllDecls(ses);
    std.testing.refAllDecls(sns);
    std.testing.refAllDecls(dynamodb);
    std.testing.refAllDecls(s3);
}
