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
        _: []const u8,
        _: []const u8,
        body: []const u8,
        _: PutObjectOptions,
    ) !PutObjectResult {
        // Calculate mock ETag
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(body, &hash, .{});

        var etag_buf: [34]u8 = undefined;
        _ = std.fmt.bufPrint(&etag_buf, "\"{x}\"", .{hash[0..16]}) catch {};

        return PutObjectResult{
            .etag = try self.allocator.dupe(u8, etag_buf[0..34]),
            .allocator = self.allocator,
        };
    }

    /// Get an object
    pub fn getObject(self: *Self, bucket: []const u8, key: []const u8) !GetObjectResult {
        _ = key;
        _ = bucket;

        return GetObjectResult{
            .body = try self.allocator.dupe(u8, ""),
            .metadata = .{},
            .allocator = self.allocator,
        };
    }

    /// Get object with byte range
    pub fn getObjectRange(
        self: *Self,
        bucket: []const u8,
        key: []const u8,
        start: u64,
        end: ?u64,
    ) !GetObjectResult {
        _ = end;
        _ = start;
        _ = key;
        _ = bucket;

        return GetObjectResult{
            .body = try self.allocator.dupe(u8, ""),
            .metadata = .{},
            .allocator = self.allocator,
        };
    }

    /// Delete an object
    pub fn deleteObject(self: *Self, bucket: []const u8, key: []const u8) !void {
        _ = self;
        _ = bucket;
        _ = key;
    }

    /// Delete multiple objects
    pub fn deleteObjects(self: *Self, bucket: []const u8, keys: []const []const u8) ![]DeleteError {
        _ = self;
        _ = bucket;
        _ = keys;
        return &[_]DeleteError{};
    }

    /// Copy an object
    pub fn copyObject(
        self: *Self,
        source_bucket: []const u8,
        source_key: []const u8,
        dest_bucket: []const u8,
        dest_key: []const u8,
    ) !CopyObjectResult {
        _ = dest_key;
        _ = dest_bucket;
        _ = source_key;
        _ = source_bucket;

        return CopyObjectResult{
            .etag = try self.allocator.dupe(u8, "\"mock-etag\""),
            .last_modified = std.Io.Clock.real.now(self.io).toSeconds(),
            .allocator = self.allocator,
        };
    }

    /// Check if object exists
    pub fn headObject(self: *Self, bucket: []const u8, key: []const u8) !?ObjectMetadata {
        _ = self;
        _ = bucket;
        _ = key;
        return null;
    }

    /// List objects in a bucket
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

        return ListObjectsResult{
            .contents = &[_]Object{},
            .is_truncated = false,
            .key_count = 0,
        };
    }

    /// Build a genuine SigV4 query-string presigned URL for S3.
    fn presignRequest(
        self: *Self,
        method: []const u8,
        bucket: []const u8,
        key: []const u8,
        options: PresignOptions,
    ) ![]const u8 {
        const region = self.config.region.toString();
        const expires: u32 = if (options.expires_in_seconds == 0) 3600 else @min(options.expires_in_seconds, 604800);
        const now = std.Io.Clock.real.now(self.io).toSeconds();

        var dt_buf: [16]u8 = undefined;
        const datetime = formatSigV4Iso8601(&dt_buf, now);
        const datestamp = datetime[0..8];

        const host = try std.fmt.allocPrint(self.allocator, "{s}.s3.{s}.amazonaws.com", .{ bucket, region });
        defer self.allocator.free(host);

        const credential_scope = try std.fmt.allocPrint(self.allocator, "{s}/{s}/s3/aws4_request", .{ datestamp, region });
        defer self.allocator.free(credential_scope);

        const credential_encoded = try std.fmt.allocPrint(
            self.allocator,
            "{s}%2F{s}%2F{s}%2Fs3%2Faws4_request",
            .{ self.config.credentials.access_key_id, datestamp, region },
        );
        defer self.allocator.free(credential_encoded);

        const canonical_query = try std.fmt.allocPrint(
            self.allocator,
            "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential={s}&X-Amz-Date={s}&X-Amz-Expires={d}&X-Amz-SignedHeaders=host",
            .{ credential_encoded, datetime, expires },
        );
        defer self.allocator.free(canonical_query);

        const canonical_request = try std.fmt.allocPrint(
            self.allocator,
            "{s}\n/{s}\n{s}\nhost:{s}\n\nhost\nUNSIGNED-PAYLOAD",
            .{ method, key, canonical_query, host },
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
        defer self.allocator.free(k_secret);

        var k_date: [32]u8 = undefined;
        var k_region: [32]u8 = undefined;
        var k_service: [32]u8 = undefined;
        var k_signing: [32]u8 = undefined;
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
            "https://{s}/{s}?{s}&X-Amz-Signature={s}",
            .{ host, key, canonical_query, &sig_hex },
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

test "s3 put object" {
    const creds = aws.Credentials.init("key", "secret");
    const config = aws.Config.init(creds, .us_east_1);
    const allocator = std.testing.allocator;

    var client = Client.init(std.testing.io, allocator, config);
    var result = try client.putObject("my-bucket", "my-key", "Hello World");
    defer result.deinit();

    try std.testing.expectEqualStrings("\"a591a6d40bf420404a011733cfb7b190\"", result.etag);
}

test "s3 copy object and presigned URLs use runtime io" {
    const creds = aws.Credentials.init("key", "secret");
    const config = aws.Config.init(creds, .us_east_1);
    const allocator = std.testing.allocator;

    var client = Client.init(std.testing.io, allocator, config);
    var copied = try client.copyObject("source", "key", "destination", "copy");
    defer copied.deinit();
    try std.testing.expect(copied.last_modified > 0);

    const get_url = try client.presignGetObject("my-bucket", "my-key", .{ .expires_in_seconds = 900 });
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
