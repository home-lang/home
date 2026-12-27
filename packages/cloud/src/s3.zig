const std = @import("std");
const aws = @import("aws.zig");

/// S3 object metadata
pub const ObjectMetadata = struct {
    content_type: ?[]const u8 = null,
    content_length: ?u64 = null,
    content_encoding: ?[]const u8 = null,
    content_disposition: ?[]const u8 = null,
    cache_control: ?[]const u8 = null,
    etag: ?[]const u8 = null,
    last_modified: ?i64 = null,
    user_metadata: ?std.StringHashMap([]const u8) = null,
};

/// S3 object
pub const Object = struct {
    key: []const u8,
    last_modified: i64,
    etag: []const u8,
    size: u64,
    storage_class: StorageClass,
    owner: ?Owner = null,
};

/// S3 bucket owner
pub const Owner = struct {
    id: []const u8,
    display_name: ?[]const u8 = null,
};

/// Storage class
pub const StorageClass = enum {
    STANDARD,
    REDUCED_REDUNDANCY,
    STANDARD_IA,
    ONEZONE_IA,
    INTELLIGENT_TIERING,
    GLACIER,
    DEEP_ARCHIVE,
    GLACIER_IR,

    pub fn toString(self: StorageClass) []const u8 {
        return switch (self) {
            .STANDARD => "STANDARD",
            .REDUCED_REDUNDANCY => "REDUCED_REDUNDANCY",
            .STANDARD_IA => "STANDARD_IA",
            .ONEZONE_IA => "ONEZONE_IA",
            .INTELLIGENT_TIERING => "INTELLIGENT_TIERING",
            .GLACIER => "GLACIER",
            .DEEP_ARCHIVE => "DEEP_ARCHIVE",
            .GLACIER_IR => "GLACIER_IR",
        };
    }
};

/// Bucket
pub const Bucket = struct {
    name: []const u8,
    creation_date: i64,
};

/// Put object result
pub const PutObjectResult = struct {
    etag: []const u8,
    version_id: ?[]const u8 = null,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *PutObjectResult) void {
        self.allocator.free(self.etag);
        if (self.version_id) |vid| self.allocator.free(vid);
    }
};

/// Get object result
pub const GetObjectResult = struct {
    body: []const u8,
    metadata: ObjectMetadata,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *GetObjectResult) void {
        self.allocator.free(self.body);
        if (self.metadata.etag) |etag| self.allocator.free(etag);
    }
};

/// List objects result
pub const ListObjectsResult = struct {
    contents: []const Object,
    is_truncated: bool,
    next_continuation_token: ?[]const u8 = null,
    key_count: u32,
    common_prefixes: []const []const u8 = &.{},
};

/// Copy object result
pub const CopyObjectResult = struct {
    etag: []const u8,
    last_modified: i64,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *CopyObjectResult) void {
        self.allocator.free(self.etag);
    }
};

/// Presigned URL options
pub const PresignOptions = struct {
    expires_in_seconds: u32 = 3600,
    content_type: ?[]const u8 = null,
    content_disposition: ?[]const u8 = null,
};

/// S3 ACL
pub const ObjectCannedACL = enum {
    private,
    public_read,
    public_read_write,
    authenticated_read,
    aws_exec_read,
    bucket_owner_read,
    bucket_owner_full_control,

    pub fn toString(self: ObjectCannedACL) []const u8 {
        return switch (self) {
            .private => "private",
            .public_read => "public-read",
            .public_read_write => "public-read-write",
            .authenticated_read => "authenticated-read",
            .aws_exec_read => "aws-exec-read",
            .bucket_owner_read => "bucket-owner-read",
            .bucket_owner_full_control => "bucket-owner-full-control",
        };
    }
};

/// S3 client
pub const Client = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    config: aws.Config,
    signer: aws.Signer,

    const Self = @This();
    const SERVICE = "s3";

    pub fn init(io: std.Io, allocator: std.mem.Allocator, config: aws.Config) Self {
        return .{
            .io = io,
            .allocator = allocator,
            .config = config,
            .signer = aws.Signer.init(allocator, config.credentials, config.region.toString(), SERVICE),
        };
    }

    /// Create a bucket (requires live AWS HTTPS transport)
    pub fn createBucket(self: *Self, bucket_name: []const u8) !void {
        _ = self;
        _ = bucket_name;
        return error.NotImplemented;
    }

    /// Delete a bucket (requires live AWS HTTPS transport)
    pub fn deleteBucket(self: *Self, bucket_name: []const u8) !void {
        _ = self;
        _ = bucket_name;
        return error.NotImplemented;
    }

    /// Check if bucket exists (requires live AWS HTTPS transport)
    pub fn headBucket(self: *Self, bucket_name: []const u8) !bool {
        _ = self;
        _ = bucket_name;
        return error.NotImplemented;
    }

    /// Put an object
    pub fn putObject(
        self: *Self,
        bucket: []const u8,
        key: []const u8,
        body: []const u8,
    ) !PutObjectResult {
        return self.putObjectWithOptions(bucket, key, body, .{});
    }

    pub const PutObjectOptions = struct {
        content_type: ?[]const u8 = null,
        content_encoding: ?[]const u8 = null,
        content_disposition: ?[]const u8 = null,
        cache_control: ?[]const u8 = null,
        metadata: ?std.StringHashMap([]const u8) = null,
        acl: ?ObjectCannedACL = null,
        storage_class: StorageClass = .STANDARD,
    };

    pub fn putObjectWithOptions(
        self: *Self,
        bucket: []const u8,
        key: []const u8,
        body: []const u8,
        options: PutObjectOptions,
    ) !PutObjectResult {
        _ = self;
        _ = bucket;
        _ = key;
        _ = body;
        _ = options;
        return error.NotImplemented;
    }

    /// Get an object (requires live AWS HTTPS transport)
    pub fn getObject(self: *Self, bucket: []const u8, key: []const u8) !GetObjectResult {
        _ = self;
        _ = key;
        _ = bucket;
        return error.NotImplemented;
    }

    /// Get object with byte range (requires live AWS HTTPS transport)
    pub fn getObjectRange(
        self: *Self,
        bucket: []const u8,
        key: []const u8,
        start: u64,
        end: ?u64,
    ) !GetObjectResult {
        _ = self;
        _ = end;
        _ = start;
        _ = key;
        _ = bucket;
        return error.NotImplemented;
    }

    /// Delete an object (requires live AWS HTTPS transport)
    pub fn deleteObject(self: *Self, bucket: []const u8, key: []const u8) !void {
        _ = self;
        _ = bucket;
        _ = key;
        return error.NotImplemented;
    }

    /// Delete multiple objects (requires live AWS HTTPS transport)
    pub fn deleteObjects(self: *Self, bucket: []const u8, keys: []const []const u8) ![]DeleteError {
        _ = self;
        _ = bucket;
        _ = keys;
        return error.NotImplemented;
    }

    /// Copy an object (requires live AWS HTTPS transport)
    pub fn copyObject(
        self: *Self,
        source_bucket: []const u8,
        source_key: []const u8,
        dest_bucket: []const u8,
        dest_key: []const u8,
    ) !CopyObjectResult {
        _ = self;
        _ = dest_key;
        _ = dest_bucket;
        _ = source_key;
        _ = source_bucket;
        return error.NotImplemented;
    }

    /// Check if object exists (requires live AWS HTTPS transport)
    pub fn headObject(self: *Self, bucket: []const u8, key: []const u8) !?ObjectMetadata {
        _ = self;
        _ = bucket;
        _ = key;
        return error.NotImplemented;
    }

    /// List objects in a bucket (requires live AWS HTTPS transport)
    pub fn listObjects(self: *Self, bucket: []const u8) !ListObjectsResult {
        return self.listObjectsWithOptions(bucket, .{});
    }

    pub const ListObjectsOptions = struct {
        prefix: ?[]const u8 = null,
        delimiter: ?[]const u8 = null,
        max_keys: u32 = 1000,
        continuation_token: ?[]const u8 = null,
        start_after: ?[]const u8 = null,
    };

    pub fn listObjectsWithOptions(
        self: *Self,
        bucket: []const u8,
        options: ListObjectsOptions,
    ) !ListObjectsResult {
        _ = self;
        _ = bucket;
        _ = options;
        return error.NotImplemented;
    }

    fn isValidBucketName(bucket: []const u8) bool {
        if (bucket.len < 3 or bucket.len > 63) return false;
        if (!std.ascii.isAlphanumeric(bucket[0]) or !std.ascii.isAlphanumeric(bucket[bucket.len - 1])) return false;
        if (std.mem.indexOf(u8, bucket, "..") != null) return false;
        for (bucket) |c| {
            const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-' or c == '.';
            if (!ok) return false;
        }
        return true;
    }

    fn uriEncodeS3Path(allocator: std.mem.Allocator, key: []const u8, encode_slash: bool) ![]u8 {
        const hex = "0123456789ABCDEF";
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (key) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~' or (!encode_slash and c == '/')) {
                try out.append(allocator, c);
            } else {
                try out.append(allocator, '%');
                try out.append(allocator, hex[c >> 4]);
                try out.append(allocator, hex[c & 0x0F]);
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// Build a genuine SigV4 query-string presigned URL for S3 (validates bucket, encodes credentials,
    /// honors custom endpoint & PresignOptions, strips leading `/`, and zeroizes signing keys).
    fn presignRequest(
        self: *Self,
        method: []const u8,
        bucket: []const u8,
        key: []const u8,
        options: PresignOptions,
    ) ![]const u8 {
        if (!isValidBucketName(bucket)) return error.InvalidBucketName;
        const region = self.config.region.toString();
        const expires: u32 = if (options.expires_in_seconds == 0) 3600 else @min(options.expires_in_seconds, 604800);
        const now = @max(std.Io.Clock.real.now(self.io).toSeconds(), 0);

        var dt_buf: [16]u8 = undefined;
        const datetime = formatSigV4Iso8601(&dt_buf, now);
        const datestamp = datetime[0..8];

        const trimmed_key = std.mem.trimStart(u8, key, "/");
        const encoded_key = try uriEncodeS3Path(self.allocator, trimmed_key, false);
        defer self.allocator.free(encoded_key);

        const use_custom_endpoint = self.config.endpoint != null;
        var host: []u8 = undefined;
        var canonical_uri: []u8 = undefined;
        if (self.config.endpoint) |ep| {
            var ep_host = ep;
            if (std.mem.startsWith(u8, ep_host, "https://")) ep_host = ep_host["https://".len..] else if (std.mem.startsWith(u8, ep_host, "http://")) return error.InsecureEndpoint;
            ep_host = std.mem.trimEnd(u8, ep_host, "/");
            if (ep_host.len == 0 or std.mem.indexOfAny(u8, ep_host, "/\\@? \r\n\x00") != null) return error.InvalidEndpoint;
            host = try self.allocator.dupe(u8, ep_host);
            canonical_uri = try std.fmt.allocPrint(self.allocator, "/{s}/{s}", .{ bucket, encoded_key });
        } else {
            host = try std.fmt.allocPrint(self.allocator, "{s}.s3.{s}.amazonaws.com", .{ bucket, region });
            canonical_uri = try std.fmt.allocPrint(self.allocator, "/{s}", .{encoded_key});
        }
        defer self.allocator.free(host);
        defer self.allocator.free(canonical_uri);
        _ = use_custom_endpoint;

        const credential_scope = try std.fmt.allocPrint(self.allocator, "{s}/{s}/s3/aws4_request", .{ datestamp, region });
        defer self.allocator.free(credential_scope);

        const encoded_access_key = try uriEncodeS3Path(self.allocator, self.config.credentials.access_key_id, true);
        defer self.allocator.free(encoded_access_key);

        const credential_encoded = try std.fmt.allocPrint(
            self.allocator,
            "{s}%2F{s}%2F{s}%2Fs3%2Faws4_request",
            .{ encoded_access_key, datestamp, region },
        );
        defer self.allocator.free(credential_encoded);

        const signed_headers_str: []const u8 = if (options.content_type != null) "content-type;host" else "host";
        const signed_headers_enc: []const u8 = if (options.content_type != null) "content-type%3Bhost" else "host";

        var query_aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer query_aw.deinit();
        const qw = &query_aw.writer;
        try qw.print(
            "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential={s}&X-Amz-Date={s}&X-Amz-Expires={d}",
            .{ credential_encoded, datetime, expires },
        );
        if (self.config.credentials.session_token) |tok| {
            const encoded_tok = try uriEncodeS3Path(self.allocator, tok, true);
            defer self.allocator.free(encoded_tok);
            try qw.print("&X-Amz-Security-Token={s}", .{encoded_tok});
        }
        try qw.print("&X-Amz-SignedHeaders={s}", .{signed_headers_enc});
        if (options.content_disposition) |disp| {
            const encoded_disp = try uriEncodeS3Path(self.allocator, disp, true);
            defer self.allocator.free(encoded_disp);
            try qw.print("&response-content-disposition={s}", .{encoded_disp});
        }
        const canonical_query = query_aw.written();

        const canonical_headers = if (options.content_type) |ct|
            try std.fmt.allocPrint(self.allocator, "content-type:{s}\nhost:{s}\n", .{ ct, host })
        else
            try std.fmt.allocPrint(self.allocator, "host:{s}\n", .{host});
        defer self.allocator.free(canonical_headers);

        const canonical_request = try std.fmt.allocPrint(
            self.allocator,
            "{s}\n{s}\n{s}\n{s}\n{s}\nUNSIGNED-PAYLOAD",
            .{ method, canonical_uri, canonical_query, canonical_headers, signed_headers_str },
        );
        defer self.allocator.free(canonical_request);

        var creq_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(canonical_request, &creq_hash, .{});
        var creq_hex: [64]u8 = undefined;
        _ = std.fmt.bufPrint(&creq_hex, "{x}", .{creq_hash}) catch unreachable;

        const string_to_sign = try std.fmt.allocPrint(
            self.allocator,
            "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}",
            .{ datetime, credential_scope, &creq_hex },
        );
        defer self.allocator.free(string_to_sign);

        const k_secret = try std.fmt.allocPrint(self.allocator, "AWS4{s}", .{self.config.credentials.secret_access_key});
        defer {
            std.crypto.secureZero(u8, k_secret);
            self.allocator.free(k_secret);
        }

        var k_date: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &k_date);
        var k_region: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &k_region);
        var k_service: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &k_service);
        var k_signing: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &k_signing);
        var sig_bytes: [32]u8 = undefined;
        hmacSha256Raw(k_secret, datestamp, &k_date);
        hmacSha256Raw(&k_date, region, &k_region);
        hmacSha256Raw(&k_region, SERVICE, &k_service);
        hmacSha256Raw(&k_service, "aws4_request", &k_signing);
        hmacSha256Raw(&k_signing, string_to_sign, &sig_bytes);

        var sig_hex: [64]u8 = undefined;
        _ = std.fmt.bufPrint(&sig_hex, "{x}", .{sig_bytes}) catch unreachable;

        return std.fmt.allocPrint(
            self.allocator,
            "https://{s}{s}?{s}&X-Amz-Signature={s}",
            .{ host, canonical_uri, canonical_query, &sig_hex },
        );
    }

    fn hmacSha256Raw(key: []const u8, data: []const u8, out: *[32]u8) void {
        var mac = std.crypto.auth.hmac.sha2.HmacSha256.init(key);
        mac.update(data);
        mac.final(out);
    }

    fn formatSigV4Iso8601(buf: *[16]u8, timestamp: i64) []const u8 {
        const epoch_secs: u64 = if (timestamp > 0) @intCast(timestamp) else 0;
        var remaining_days = epoch_secs / 86400;
        const time_of_day = epoch_secs % 86400;
        var year: u32 = 1970;
        while (true) {
            const leap = (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
            const yd: u64 = if (leap) 366 else 365;
            if (remaining_days < yd) break;
            remaining_days -= yd;
            year += 1;
        }
        const leap = (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
        const days_per_month = if (leap)
            [_]u32{ 31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
        else
            [_]u32{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
        var month: u32 = 1;
        for (days_per_month) |dm| {
            if (remaining_days < dm) break;
            remaining_days -= dm;
            month += 1;
        }
        const day: u32 = @as(u32, @intCast(remaining_days)) + 1;
        const hour: u32 = @intCast(time_of_day / 3600);
        const minute: u32 = @intCast((time_of_day % 3600) / 60);
        const second: u32 = @intCast(time_of_day % 60);
        return std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{ year, month, day, hour, minute, second }) catch buf;
    }

    /// Generate a SigV4-signed presigned URL for GET
    pub fn presignGetObject(
        self: *Self,
        bucket: []const u8,
        key: []const u8,
        options: PresignOptions,
    ) ![]const u8 {
        return self.presignRequest("GET", bucket, key, options);
    }

    /// Generate a SigV4-signed presigned URL for PUT
    pub fn presignPutObject(
        self: *Self,
        bucket: []const u8,
        key: []const u8,
        options: PresignOptions,
    ) ![]const u8 {
        return self.presignRequest("PUT", bucket, key, options);
    }

    /// Start multipart upload (requires live AWS HTTPS transport)
    pub fn createMultipartUpload(
        self: *Self,
        bucket: []const u8,
        key: []const u8,
    ) ![]const u8 {
        _ = self;
        _ = key;
        _ = bucket;
        return error.NotImplemented;
    }

    /// Upload a part (requires live AWS HTTPS transport)
    pub fn uploadPart(
        self: *Self,
        bucket: []const u8,
        key: []const u8,
        upload_id: []const u8,
        part_number: u32,
        body: []const u8,
    ) ![]const u8 {
        _ = self;
        _ = body;
        _ = part_number;
        _ = upload_id;
        _ = key;
        _ = bucket;
        return error.NotImplemented;
    }

    /// Complete multipart upload (requires live AWS HTTPS transport)
    pub fn completeMultipartUpload(
        self: *Self,
        bucket: []const u8,
        key: []const u8,
        upload_id: []const u8,
        parts: []const struct { part_number: u32, etag: []const u8 },
    ) !PutObjectResult {
        _ = self;
        _ = parts;
        _ = upload_id;
        _ = key;
        _ = bucket;
        return error.NotImplemented;
    }

    /// Abort multipart upload (requires live AWS HTTPS transport)
    pub fn abortMultipartUpload(
        self: *Self,
        bucket: []const u8,
        key: []const u8,
        upload_id: []const u8,
    ) !void {
        _ = self;
        _ = bucket;
        _ = key;
        _ = upload_id;
        return error.NotImplemented;
    }
};

/// Delete error for batch delete operations
pub const DeleteError = struct {
    key: []const u8,
    code: []const u8,
    message: []const u8,
};

// Tests
test "s3 client init" {
    const creds = aws.Credentials.init("key", "secret");
    const config = aws.Config.init(creds, .us_east_1);
    const allocator = std.testing.allocator;

    var client = Client.init(std.testing.io, allocator, config);
    _ = &client;
}

test "s3 put and copy fail closed without live transport" {
    const creds = aws.Credentials.init("key", "secret");
    const config = aws.Config.init(creds, .us_east_1);
    const allocator = std.testing.allocator;

    var client = Client.init(std.testing.io, allocator, config);
    try std.testing.expectError(error.NotImplemented, client.putObject("my-bucket", "my-key", "Hello World"));
    try std.testing.expectError(error.NotImplemented, client.copyObject("source", "key", "destination", "copy"));
}

test "s3 presigned URLs validate buckets, strip leading slash, and sign verb" {
    const creds = aws.Credentials.init("key", "secret");
    const config = aws.Config.init(creds, .us_east_1);
    const allocator = std.testing.allocator;

    var client = Client.init(std.testing.io, allocator, config);

    try std.testing.expectError(error.InvalidBucketName, client.presignGetObject("evil.com/inject#", "my-key", .{}));

    const get_url = try client.presignGetObject("my-bucket", "/my-key", .{ .expires_in_seconds = 900 });
    defer allocator.free(get_url);
    try std.testing.expect(std.mem.startsWith(u8, get_url, "https://my-bucket.s3.us-east-1.amazonaws.com/my-key?X-Amz-Algorithm=AWS4-HMAC-SHA256&"));
    try std.testing.expect(std.mem.indexOf(u8, get_url, "X-Amz-Expires=900") != null);
    try std.testing.expect(std.mem.indexOf(u8, get_url, "&X-Amz-Signature=") != null);

    const put_url = try client.presignPutObject("my-bucket", "my-key", .{ .expires_in_seconds = 900 });
    defer allocator.free(put_url);
    try std.testing.expect(std.mem.indexOf(u8, put_url, "&X-Amz-Signature=") != null);
    // GET and PUT signatures must differ because the HTTP verb is signed.
    try std.testing.expect(!std.mem.eql(u8, get_url, put_url));
}

test "storage class toString" {
    try std.testing.expectEqualStrings("STANDARD", StorageClass.STANDARD.toString());
    try std.testing.expectEqualStrings("GLACIER", StorageClass.GLACIER.toString());
}
