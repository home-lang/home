const std = @import("std");
const storage = @import("storage.zig");

/// Unix timestamp used for presigned URL expiry.
fn getTimestamp() i64 {
    return std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
}

/// S3 storage driver
pub const S3Driver = struct {
    allocator: std.mem.Allocator,
    bucket: []const u8,
    region: []const u8,
    access_key: []const u8,
    secret_key: []const u8,
    endpoint: ?[]const u8,
    use_path_style: bool,
    url_base: ?[]const u8,
    root: []const u8,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, config: storage.StorageConfig) !*Self {
        // Build each owned field first so we can free already-allocated
        // strings on any subsequent failure. Previously, a later dupe
        // failure leaked every successful dupe above it.
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);

        const bucket = try allocator.dupe(u8, config.s3_bucket orelse return error.MissingBucket);
        errdefer allocator.free(bucket);
        const region = try allocator.dupe(u8, config.s3_region orelse "us-east-1");
        errdefer allocator.free(region);
        const access_key = try allocator.dupe(u8, config.s3_access_key orelse return error.MissingAccessKey);
        errdefer allocator.free(access_key);
        const secret_key = try allocator.dupe(u8, config.s3_secret_key orelse return error.MissingSecretKey);
        errdefer allocator.free(secret_key);
        const endpoint: ?[]const u8 = if (config.s3_endpoint) |e| try allocator.dupe(u8, e) else null;
        errdefer if (endpoint) |e| allocator.free(e);
        const url_base: ?[]const u8 = if (config.url_base) |u| try allocator.dupe(u8, u) else null;
        errdefer if (url_base) |u| allocator.free(u);
        const root = try allocator.dupe(u8, config.root);
        errdefer allocator.free(root);

        self.* = .{
            .allocator = allocator,
            .bucket = bucket,
            .region = region,
            .access_key = access_key,
            .secret_key = secret_key,
            .endpoint = endpoint,
            .use_path_style = config.s3_use_path_style,
            .url_base = url_base,
            .root = root,
        };
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.bucket);
        self.allocator.free(self.region);
        self.allocator.free(self.access_key);
        self.allocator.free(self.secret_key);
        if (self.endpoint) |e| self.allocator.free(e);
        if (self.url_base) |u| self.allocator.free(u);
        self.allocator.free(self.root);
        self.allocator.destroy(self);
    }

    /// Get the StorageDriver interface
    pub fn driver(self: *Self) storage.StorageDriver {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const ParsedEndpoint = struct {
        scheme: []const u8,
        host_header: []u8,
        path_prefix: []u8,

        fn deinit(self: *ParsedEndpoint, allocator: std.mem.Allocator) void {
            allocator.free(self.host_header);
            allocator.free(self.path_prefix);
        }
    };

    fn parseEndpoint(self: *Self) !ParsedEndpoint {
        if (self.endpoint) |ep| {
            if (std.mem.indexOf(u8, ep, "://") != null) {
                const uri = std.Uri.parse(ep) catch return error.InvalidEndpoint;
                const host_raw = if (uri.host) |h| h.percent_encoded else return error.InvalidEndpoint;
                const host_header = if (uri.port) |p|
                    try std.fmt.allocPrint(self.allocator, "{s}:{d}", .{ host_raw, p })
                else
                    try self.allocator.dupe(u8, host_raw);
                errdefer self.allocator.free(host_header);
                const raw_path = std.mem.trimEnd(u8, uri.path.percent_encoded, "/");
                const path_prefix = try self.allocator.dupe(u8, raw_path);
                return .{
                    .scheme = uri.scheme,
                    .host_header = host_header,
                    .path_prefix = path_prefix,
                };
            }
            return .{
                .scheme = "https",
                .host_header = try self.allocator.dupe(u8, std.mem.trimEnd(u8, ep, "/")),
                .path_prefix = try self.allocator.dupe(u8, ""),
            };
        }

        const host_header = if (self.use_path_style)
            try std.fmt.allocPrint(self.allocator, "s3.{s}.amazonaws.com", .{self.region})
        else
            try std.fmt.allocPrint(self.allocator, "{s}.s3.{s}.amazonaws.com", .{ self.bucket, self.region });
        errdefer self.allocator.free(host_header);
        return .{
            .scheme = "https",
            .host_header = host_header,
            .path_prefix = try self.allocator.dupe(u8, ""),
        };
    }

    fn fullKey(self: *Self, path: []const u8) ![]const u8 {
        const clean_path = std.mem.trimStart(u8, path, "/");
        if (self.root.len == 0) {
            return try self.allocator.dupe(u8, clean_path);
        }
        const clean_root = std.mem.trim(u8, self.root, "/");
        if (clean_root.len == 0) {
            return try self.allocator.dupe(u8, clean_path);
        }
        return storage.Path.join(self.allocator, &[_][]const u8{ clean_root, clean_path });
    }

    fn getHost(self: *Self) ![]const u8 {
        const ep = try self.parseEndpoint();
        defer self.allocator.free(ep.path_prefix);
        return ep.host_header;
    }

    // VTable implementations

    fn put(ptr: *anyopaque, path: []const u8, contents: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const key = try self.fullKey(path);
        defer self.allocator.free(key);
        _ = contents;
        return error.NotImplemented;
    }

    fn get(ptr: *anyopaque, path: []const u8) anyerror!?[]const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const key = try self.fullKey(path);
        defer self.allocator.free(key);
        return error.NotImplemented;
    }

    fn exists(ptr: *anyopaque, path: []const u8) bool {
        _ = ptr;
        _ = path;
        return false;
    }

    fn deleteFn(ptr: *anyopaque, path: []const u8) anyerror!bool {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const key = try self.fullKey(path);
        defer self.allocator.free(key);
        return error.NotImplemented;
    }

    fn copy(ptr: *anyopaque, source: []const u8, dest: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const source_key = try self.fullKey(source);
        defer self.allocator.free(source_key);
        const dest_key = try self.fullKey(dest);
        defer self.allocator.free(dest_key);
        return error.NotImplemented;
    }

    fn move(ptr: *anyopaque, source: []const u8, dest: []const u8) anyerror!void {
        try copy(ptr, source, dest);
        _ = try deleteFn(ptr, source);
    }

    fn size(ptr: *anyopaque, path: []const u8) anyerror!u64 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const key = try self.fullKey(path);
        defer self.allocator.free(key);
        return error.NotImplemented;
    }

    fn lastModified(ptr: *anyopaque, path: []const u8) anyerror!i64 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const key = try self.fullKey(path);
        defer self.allocator.free(key);
        return error.NotImplemented;
    }

    fn metadata(ptr: *anyopaque, path: []const u8) anyerror!storage.FileMetadata {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const key = try self.fullKey(path);
        defer self.allocator.free(key);
        return error.NotImplemented;
    }

    fn url(ptr: *anyopaque, path: []const u8) anyerror![]const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const key = try self.fullKey(path);
        defer self.allocator.free(key);

        const encoded_key = try uriEncodePath(self.allocator, key, false);
        defer self.allocator.free(encoded_key);

        if (self.url_base) |base| {
            const clean_base = std.mem.trimEnd(u8, base, "/");
            return try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ clean_base, encoded_key });
        }

        var ep = try self.parseEndpoint();
        defer ep.deinit(self.allocator);

        if (self.use_path_style) {
            return try std.fmt.allocPrint(self.allocator, "{s}://{s}{s}/{s}/{s}", .{ ep.scheme, ep.host_header, ep.path_prefix, self.bucket, encoded_key });
        }

        return try std.fmt.allocPrint(self.allocator, "{s}://{s}{s}/{s}", .{ ep.scheme, ep.host_header, ep.path_prefix, encoded_key });
    }

    fn hmacSha256(key: []const u8, msg: []const u8) [32]u8 {
        var out: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&out, msg, key);
        return out;
    }

    fn formatAmzDate(ts: i64, amz_date_buf: *[16]u8, date_stamp_buf: *[8]u8) !void {
        const secs: u64 = if (ts >= 0) @intCast(ts) else 0;
        const epoch_secs = std.time.epoch.EpochSeconds{ .secs = secs };
        const epoch_day = epoch_secs.getEpochDay();
        const day_secs = epoch_secs.getDaySeconds();
        const year_day = epoch_day.calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        const year: u32 = year_day.year;
        if (year > 9999) return error.InvalidTimestamp;
        const month: u32 = month_day.month.numeric();
        const day: u32 = @as(u32, month_day.day_index) + 1;
        _ = std.fmt.bufPrint(date_stamp_buf, "{d:0>4}{d:0>2}{d:0>2}", .{ year, month, day }) catch return error.InvalidTimestamp;
        _ = std.fmt.bufPrint(amz_date_buf, "{s}T{d:0>2}{d:0>2}{d:0>2}Z", .{
            date_stamp_buf,
            day_secs.getHoursIntoDay(),
            day_secs.getMinutesIntoHour(),
            day_secs.getSecondsIntoMinute(),
        }) catch return error.InvalidTimestamp;
    }

    fn uriEncodePath(allocator: std.mem.Allocator, input: []const u8, encode_slash: bool) ![]u8 {
        const hex = "0123456789ABCDEF";
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (input) |c| {
            const unreserved = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
            if (unreserved or (!encode_slash and c == '/')) {
                try out.append(allocator, c);
            } else {
                try out.append(allocator, '%');
                try out.append(allocator, hex[c >> 4]);
                try out.append(allocator, hex[c & 0x0F]);
            }
        }
        return out.toOwnedSlice(allocator);
    }

    fn temporaryUrl(ptr: *anyopaque, path: []const u8, expiration: i64) anyerror![]const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const key = try self.fullKey(path);
        defer self.allocator.free(key);

        var ep = try self.parseEndpoint();
        defer ep.deinit(self.allocator);

        const now = getTimestamp();
        if (expiration <= now) return error.InvalidExpiration;
        const remaining: u64 = @min(@as(u64, @intCast(expiration - now)), 604800); // AWS SigV4 max 7 days

        var amz_date: [16]u8 = undefined;
        var date_stamp: [8]u8 = undefined;
        try formatAmzDate(now, &amz_date, &date_stamp);

        const encoded_key = try uriEncodePath(self.allocator, key, false);
        defer self.allocator.free(encoded_key);
        const canonical_uri = if (self.use_path_style)
            try std.fmt.allocPrint(self.allocator, "{s}/{s}/{s}", .{ ep.path_prefix, self.bucket, encoded_key })
        else
            try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ ep.path_prefix, encoded_key });
        defer self.allocator.free(canonical_uri);

        const cred_scope = try std.fmt.allocPrint(self.allocator, "{s}/{s}/s3/aws4_request", .{ date_stamp, self.region });
        defer self.allocator.free(cred_scope);
        const credential_raw = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.access_key, cred_scope });
        defer self.allocator.free(credential_raw);
        const credential_enc = try uriEncodePath(self.allocator, credential_raw, true);
        defer self.allocator.free(credential_enc);

        const canonical_query = try std.fmt.allocPrint(
            self.allocator,
            "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential={s}&X-Amz-Date={s}&X-Amz-Expires={d}&X-Amz-SignedHeaders=host",
            .{ credential_enc, amz_date, remaining },
        );
        defer self.allocator.free(canonical_query);

        const canonical_request = try std.fmt.allocPrint(
            self.allocator,
            "GET\n{s}\n{s}\nhost:{s}\n\nhost\nUNSIGNED-PAYLOAD",
            .{ canonical_uri, canonical_query, ep.host_header },
        );
        defer self.allocator.free(canonical_request);

        var canonical_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(canonical_request, &canonical_hash, .{});
        const canonical_hash_hex = std.fmt.bytesToHex(canonical_hash, .lower);

        const string_to_sign = try std.fmt.allocPrint(
            self.allocator,
            "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}",
            .{ amz_date, cred_scope, canonical_hash_hex },
        );
        defer self.allocator.free(string_to_sign);

        const k_secret = try std.fmt.allocPrint(self.allocator, "AWS4{s}", .{self.secret_key});
        defer self.allocator.free(k_secret);
        const k_date = hmacSha256(k_secret, &date_stamp);
        const k_region = hmacSha256(&k_date, self.region);
        const k_service = hmacSha256(&k_region, "s3");
        const k_signing = hmacSha256(&k_service, "aws4_request");
        const signature = hmacSha256(&k_signing, string_to_sign);
        const signature_hex = std.fmt.bytesToHex(signature, .lower);

        return try std.fmt.allocPrint(
            self.allocator,
            "{s}://{s}{s}?{s}&X-Amz-Signature={s}",
            .{ ep.scheme, ep.host_header, canonical_uri, canonical_query, signature_hex },
        );
    }

    fn setVisibility(ptr: *anyopaque, path: []const u8, visibility: storage.Visibility) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const key = try self.fullKey(path);
        defer self.allocator.free(key);
        _ = visibility;
        return error.NotImplemented;
    }

    fn getVisibility(ptr: *anyopaque, path: []const u8) anyerror!storage.Visibility {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const key = try self.fullKey(path);
        defer self.allocator.free(key);
        return error.NotImplemented;
    }

    fn makeDirectory(ptr: *anyopaque, path: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const key = try self.fullKey(path);
        defer self.allocator.free(key);
        return error.NotImplemented;
    }

    fn deleteDirectory(ptr: *anyopaque, path: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const key = try self.fullKey(path);
        defer self.allocator.free(key);
        return error.NotImplemented;
    }

    fn listContents(ptr: *anyopaque, path: []const u8, recursive: bool) anyerror![]storage.DirectoryEntry {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const prefix = try self.fullKey(path);
        defer self.allocator.free(prefix);
        _ = recursive;
        return error.NotImplemented;
    }

    fn deinitFn(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    const vtable = storage.StorageDriver.VTable{
        .put = put,
        .get = get,
        .exists = exists,
        .delete = deleteFn,
        .copy = copy,
        .move = move,
        .size = size,
        .lastModified = lastModified,
        .metadata = metadata,
        .url = url,
        .temporaryUrl = temporaryUrl,
        .setVisibility = setVisibility,
        .getVisibility = getVisibility,
        .makeDirectory = makeDirectory,
        .deleteDirectory = deleteDirectory,
        .listContents = listContents,
        .deinit = deinitFn,
    };
};

// Tests
test "s3 driver init" {
    const allocator = std.testing.allocator;
    const config = storage.StorageConfig.s3Disk(
        "my-bucket",
        "us-west-2",
        "AKIAIOSFODNN7EXAMPLE",
        "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
    );

    const drv = try S3Driver.init(allocator, config);
    defer drv.deinit();

    try std.testing.expectEqualStrings("my-bucket", drv.bucket);
    try std.testing.expectEqualStrings("us-west-2", drv.region);
}

test "s3 driver url generation" {
    const allocator = std.testing.allocator;
    const config = storage.StorageConfig.s3Disk(
        "my-bucket",
        "us-west-2",
        "AKIAIOSFODNN7EXAMPLE",
        "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
    );

    const drv = try S3Driver.init(allocator, config);
    defer drv.deinit();

    var d = drv.driver();

    const file_url = try d.url("photos/image.jpg");
    defer allocator.free(file_url);

    try std.testing.expect(std.mem.indexOf(u8, file_url, "my-bucket") != null);
    try std.testing.expect(std.mem.indexOf(u8, file_url, "photos/image.jpg") != null);
}

test "s3 driver temporary url" {
    const allocator = std.testing.allocator;
    const config = storage.StorageConfig.s3Disk(
        "my-bucket",
        "us-west-2",
        "AKIAIOSFODNN7EXAMPLE",
        "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
    );

    const drv = try S3Driver.init(allocator, config);
    defer drv.deinit();

    var d = drv.driver();

    const expiration = getTimestamp() + 3600; // 1 hour
    const temp_url = try d.temporaryUrl("private/doc.pdf", expiration);
    defer allocator.free(temp_url);

    try std.testing.expect(std.mem.indexOf(u8, temp_url, "X-Amz-Algorithm=AWS4-HMAC-SHA256") != null);
    try std.testing.expect(std.mem.indexOf(u8, temp_url, "X-Amz-Credential=") != null);
    try std.testing.expect(std.mem.indexOf(u8, temp_url, "X-Amz-Date=") != null);
    try std.testing.expect(std.mem.indexOf(u8, temp_url, "X-Amz-Expires=") != null);
    try std.testing.expect(std.mem.indexOf(u8, temp_url, "X-Amz-Signature=") != null);
}
