const std = @import("std");
const http = @import("http");
const Allocator = std.mem.Allocator;

/// HTTP client for package registry communication
/// Handles package lookups, downloads, and metadata fetching
pub const RegistryClient = struct {
    allocator: Allocator,
    registry_url: []const u8,
    auth_token: ?[]const u8,
    client: *http.Client,
    cache: MetadataCache,

    pub const DEFAULT_REGISTRY = "https://packages.home-lang.org";
    pub const API_VERSION = "v1";

    pub const MetadataCache = struct {
        entries: std.StringHashMap(CachedMetadata),
        allocator: Allocator,

        pub const CachedMetadata = struct {
            data: PackageMetadata,
            timestamp: i64,
            ttl: i64, // Time to live in seconds
        };

        pub fn init(allocator: Allocator) MetadataCache {
            return .{
                .entries = std.StringHashMap(CachedMetadata).init(allocator),
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *MetadataCache) void {
            var it = self.entries.iterator();
            while (it.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                entry.value_ptr.data.deinit(self.allocator);
            }
            self.entries.deinit();
        }

        pub const MAX_ENTRIES: usize = 256;

        pub fn get(self: *MetadataCache, key: []const u8) ?PackageMetadata {
            const entry = self.entries.get(key) orelse return null;

            // Check if cache is still valid; evict expired entry immediately
            const now = std.time.timestamp();
            if (now - entry.timestamp > entry.ttl) {
                if (self.entries.fetchRemove(key)) |removed| {
                    self.allocator.free(removed.key);
                    var removed_data = removed.value.data;
                    removed_data.deinit(self.allocator);
                }
                return null;
            }

            return entry.data;
        }

        fn evictExpiredOrOldest(self: *MetadataCache, now: i64) void {
            var expired_keys: [64][]const u8 = undefined;
            var expired_count: usize = 0;
            var oldest_key: ?[]const u8 = null;
            var oldest_ts: i64 = std.math.maxInt(i64);

            var it = self.entries.iterator();
            while (it.next()) |entry| {
                if (now - entry.value_ptr.timestamp > entry.value_ptr.ttl) {
                    if (expired_count < expired_keys.len) {
                        expired_keys[expired_count] = entry.key_ptr.*;
                        expired_count += 1;
                    }
                }
                if (entry.value_ptr.timestamp < oldest_ts) {
                    oldest_ts = entry.value_ptr.timestamp;
                    oldest_key = entry.key_ptr.*;
                }
            }
            for (expired_keys[0..expired_count]) |k| {
                if (self.entries.fetchRemove(k)) |removed| {
                    self.allocator.free(removed.key);
                    var removed_data = removed.value.data;
                    removed_data.deinit(self.allocator);
                }
            }
            if (self.entries.count() >= MAX_ENTRIES) {
                if (oldest_key) |k| {
                    if (self.entries.fetchRemove(k)) |removed| {
                        self.allocator.free(removed.key);
                        var removed_data = removed.value.data;
                        removed_data.deinit(self.allocator);
                    }
                }
            }
        }

        pub fn put(self: *MetadataCache, key: []const u8, metadata: PackageMetadata, ttl: i64) !void {
            const now = std.time.timestamp();
            if (self.entries.count() >= MAX_ENTRIES and !self.entries.contains(key)) {
                self.evictExpiredOrOldest(now);
            }
            const cache_key = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(cache_key);
            if (try self.entries.fetchPut(cache_key, .{
                .data = metadata,
                .timestamp = now,
                .ttl = ttl,
            })) |old| {
                self.allocator.free(old.key);
                var old_data = old.value.data;
                old_data.deinit(self.allocator);
            }
        }
    };

    pub const PackageMetadata = struct {
        name: []const u8,
        description: ?[]const u8,
        versions: []VersionInfo,
        latest_version: []const u8,
        repository: ?[]const u8,
        homepage: ?[]const u8,
        license: ?[]const u8,
        keywords: [][]const u8,

        pub fn deinit(self: *PackageMetadata, allocator: Allocator) void {
            allocator.free(self.name);
            if (self.description) |desc| allocator.free(desc);
            for (self.versions) |*ver| {
                ver.deinit(allocator);
            }
            allocator.free(self.versions);
            allocator.free(self.latest_version);
            if (self.repository) |repo| allocator.free(repo);
            if (self.homepage) |home| allocator.free(home);
            if (self.license) |lic| allocator.free(lic);
            for (self.keywords) |kw| allocator.free(kw);
            allocator.free(self.keywords);
        }
    };

    pub const VersionInfo = struct {
        version: []const u8,
        published_at: []const u8,
        dependencies: []Dependency,
        checksum: []const u8,
        download_url: []const u8,

        pub fn deinit(self: *VersionInfo, allocator: Allocator) void {
            allocator.free(self.version);
            allocator.free(self.published_at);
            for (self.dependencies) |*dep| {
                allocator.free(dep.name);
                allocator.free(dep.version_constraint);
            }
            allocator.free(self.dependencies);
            allocator.free(self.checksum);
            allocator.free(self.download_url);
        }
    };

    pub const Dependency = struct {
        name: []const u8,
        version_constraint: []const u8,
    };

    pub const SearchResult = struct {
        packages: []PackageSearchHit,

        pub fn deinit(self: *SearchResult, allocator: Allocator) void {
            for (self.packages) |*pkg| {
                allocator.free(pkg.name);
                if (pkg.description) |desc| allocator.free(desc);
                allocator.free(pkg.version);
            }
            allocator.free(self.packages);
        }
    };

    pub const PackageSearchHit = struct {
        name: []const u8,
        description: ?[]const u8,
        version: []const u8,
        downloads: u64,
    };

    fn isValidHeaderValue(val: []const u8) bool {
        for (val) |c| {
            if ((c < 0x20 and c != '\t') or c == 0x7f) return false;
        }
        return true;
    }

    fn appendOwnedHeader(allocator: Allocator, headers: *std.ArrayList(http.Header), name: []const u8, value: []const u8) !void {
        if (!isValidHeaderValue(name) or !isValidHeaderValue(value)) return error.InvalidHeaderValue;
        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        const value_copy = try allocator.dupe(u8, value);
        errdefer allocator.free(value_copy);
        try headers.append(.{
            .name = name_copy,
            .value = value_copy,
        });
    }

    fn appendBearerAuth(self: *const RegistryClient, headers: *std.ArrayList(http.Header), target_url: []const u8, token: []const u8) !void {
        if (!std.ascii.startsWithIgnoreCase(target_url, "https://")) {
            return error.InsecureRegistryUrl;
        }
        if (!isValidHeaderValue(token)) return error.InvalidAuthToken;
        const name_copy = try self.allocator.dupe(u8, "Authorization");
        errdefer self.allocator.free(name_copy);
        const val_copy = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{token});
        errdefer self.allocator.free(val_copy);
        try headers.append(.{
            .name = name_copy,
            .value = val_copy,
        });
    }

    pub fn init(allocator: Allocator, registry_url: ?[]const u8, auth_token: ?[]const u8) !*RegistryClient {
        if (auth_token) |token| {
            if (!isValidHeaderValue(token)) return error.InvalidAuthToken;
        }
        const client = try allocator.create(RegistryClient);
        errdefer allocator.destroy(client);

        const http_client = try http.Client.init(allocator);
        errdefer http_client.deinit();

        client.* = .{
            .allocator = allocator,
            .registry_url = registry_url orelse DEFAULT_REGISTRY,
            .auth_token = if (auth_token) |token| try allocator.dupe(u8, token) else null,
            .client = http_client,
            .cache = MetadataCache.init(allocator),
        };

        return client;
    }

    pub fn deinit(self: *RegistryClient) void {
        if (self.auth_token) |token| {
            self.allocator.free(token);
        }
        self.client.deinit();
        self.cache.deinit();
        self.allocator.destroy(self);
    }

    /// Set authentication token
    pub fn setAuthToken(self: *RegistryClient, token: []const u8) !void {
        if (!isValidHeaderValue(token)) return error.InvalidAuthToken;
        const new_token = try self.allocator.dupe(u8, token);
        if (self.auth_token) |old_token| {
            self.allocator.free(old_token);
        }
        self.auth_token = new_token;
    }

    fn percentEncode(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
        var out = std.ArrayList(u8).init(allocator);
        errdefer out.deinit();
        const hex = "0123456789ABCDEF";
        for (input) |ch| {
            if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~') {
                try out.append(ch);
            } else {
                try out.append('%');
                try out.append(hex[ch >> 4]);
                try out.append(hex[ch & 0x0f]);
            }
        }
        return out.toOwnedSlice();
    }

    fn freeHeaders(allocator: std.mem.Allocator, headers: *std.ArrayList(http.Header)) void {
        for (headers.items) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        headers.deinit();
    }

    fn jsonRequiredString(obj: std.json.ObjectMap, key: []const u8) ![]const u8 {
        const val = obj.get(key) orelse return error.InvalidRegistryResponse;
        if (val != .string) return error.InvalidRegistryResponse;
        return val.string;
    }

    fn jsonOptionalString(obj: std.json.ObjectMap, key: []const u8) !?[]const u8 {
        const val = obj.get(key) orelse return null;
        if (val == .null) return null;
        if (val != .string) return error.InvalidRegistryResponse;
        return val.string;
    }

    fn jsonRequiredU64(obj: std.json.ObjectMap, key: []const u8) !u64 {
        const val = obj.get(key) orelse return error.InvalidRegistryResponse;
        if (val != .integer or val.integer < 0) return error.InvalidRegistryResponse;
        return @intCast(val.integer);
    }

    /// Get package metadata
    pub fn getPackageMetadata(self: *RegistryClient, package_name: []const u8) !PackageMetadata {
        // Check cache first — return an owned deep copy so caller deinit() never frees cache memory
        if (self.cache.get(package_name)) |cached| {
            return try self.clonePackageMetadata(cached);
        }

        const encoded_name = try percentEncode(self.allocator, package_name);
        defer self.allocator.free(encoded_name);

        // Construct URL: https://registry/v1/packages/{name}
        const url = try std.fmt.allocPrint(
            self.allocator,
            "{s}/{s}/packages/{s}",
            .{ self.registry_url, API_VERSION, encoded_name },
        );
        defer self.allocator.free(url);

        // Make HTTP request
        var headers = std.ArrayList(http.Header).init(self.allocator);
        defer freeHeaders(self.allocator, &headers);

        try appendOwnedHeader(self.allocator, &headers, "Accept", "application/json");

        if (self.auth_token) |token| {
            try self.appendBearerAuth(&headers, url, token);
        }

        const response = try self.client.get(url, headers.items);
        defer response.deinit();

        if (response.status != .Ok) {
            std.debug.print("Registry error: HTTP {d}\n", .{@intFromEnum(response.status)});
            return error.RegistryError;
        }

        // Parse JSON response
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            self.allocator,
            response.body,
            .{ .ignore_unknown_fields = true },
        );
        defer parsed.deinit();

        var metadata = try self.parsePackageMetadata(parsed.value);
        errdefer metadata.deinit(self.allocator);

        // Store an independent deep copy in the cache (TTL: 5 minutes) so cache and caller own separate memory
        var cached_copy = try self.clonePackageMetadata(metadata);
        errdefer cached_copy.deinit(self.allocator);
        try self.cache.put(package_name, cached_copy, 300);

        return metadata;
    }

    fn clonePackageMetadata(self: *RegistryClient, src: PackageMetadata) !PackageMetadata {
        const name = try self.allocator.dupe(u8, src.name);
        errdefer self.allocator.free(name);
        const description = if (src.description) |d| try self.allocator.dupe(u8, d) else null;
        errdefer if (description) |d| self.allocator.free(d);
        const latest_version = try self.allocator.dupe(u8, src.latest_version);
        errdefer self.allocator.free(latest_version);
        const repository = if (src.repository) |r| try self.allocator.dupe(u8, r) else null;
        errdefer if (repository) |r| self.allocator.free(r);
        const homepage = if (src.homepage) |h| try self.allocator.dupe(u8, h) else null;
        errdefer if (homepage) |h| self.allocator.free(h);
        const license = if (src.license) |l| try self.allocator.dupe(u8, l) else null;
        errdefer if (license) |l| self.allocator.free(l);

        var versions = try self.allocator.alloc(VersionInfo, src.versions.len);
        var v_built: usize = 0;
        errdefer {
            for (versions[0..v_built]) |*v| v.deinit(self.allocator);
            self.allocator.free(versions);
        }
        for (src.versions, 0..) |v, idx| {
            const ver_str = try self.allocator.dupe(u8, v.version);
            errdefer self.allocator.free(ver_str);
            const pub_at = try self.allocator.dupe(u8, v.published_at);
            errdefer self.allocator.free(pub_at);
            const cksum = try self.allocator.dupe(u8, v.checksum);
            errdefer self.allocator.free(cksum);
            const dl_url = try self.allocator.dupe(u8, v.download_url);
            errdefer self.allocator.free(dl_url);

            var deps = try self.allocator.alloc(Dependency, v.dependencies.len);
            var d_built: usize = 0;
            errdefer {
                for (deps[0..d_built]) |dep| {
                    self.allocator.free(dep.name);
                    self.allocator.free(dep.version_constraint);
                }
                self.allocator.free(deps);
            }
            for (v.dependencies, 0..) |dep, d_idx| {
                const dn = try self.allocator.dupe(u8, dep.name);
                errdefer self.allocator.free(dn);
                const dv = try self.allocator.dupe(u8, dep.version_constraint);
                deps[d_idx] = .{ .name = dn, .version_constraint = dv };
                d_built += 1;
            }
            versions[idx] = .{
                .version = ver_str,
                .published_at = pub_at,
                .dependencies = deps,
                .checksum = cksum,
                .download_url = dl_url,
            };
            v_built += 1;
        }

        var keywords = try self.allocator.alloc([]const u8, src.keywords.len);
        var k_built: usize = 0;
        errdefer {
            for (keywords[0..k_built]) |k| self.allocator.free(k);
            self.allocator.free(keywords);
        }
        for (src.keywords, 0..) |k, idx| {
            keywords[idx] = try self.allocator.dupe(u8, k);
            k_built += 1;
        }

        return PackageMetadata{
            .name = name,
            .description = description,
            .versions = versions,
            .latest_version = latest_version,
            .repository = repository,
            .homepage = homepage,
            .license = license,
            .keywords = keywords,
        };
    }

    fn sameOrigin(url_a: []const u8, url_b: []const u8) bool {
        const uri_a = std.Uri.parse(url_a) catch return false;
        const uri_b = std.Uri.parse(url_b) catch return false;
        if (!std.ascii.eqlIgnoreCase(uri_a.scheme, uri_b.scheme)) return false;
        const host_a = uri_a.host orelse return false;
        const host_b = uri_b.host orelse return false;
        if (!std.ascii.eqlIgnoreCase(host_a.percent_encoded, host_b.percent_encoded)) return false;
        const default_port_a: u16 = if (std.ascii.eqlIgnoreCase(uri_a.scheme, "https")) 443 else 80;
        const default_port_b: u16 = if (std.ascii.eqlIgnoreCase(uri_b.scheme, "https")) 443 else 80;
        return (uri_a.port orelse default_port_a) == (uri_b.port orelse default_port_b);
    }

    /// Parse package metadata from JSON (validated against malformed remote responses)
    fn parsePackageMetadata(self: *RegistryClient, json: std.json.Value) !PackageMetadata {
        if (json != .object) return error.InvalidRegistryResponse;
        const obj = json.object;

        const name = try self.allocator.dupe(u8, try jsonRequiredString(obj, "name"));
        errdefer self.allocator.free(name);
        const description = if (try jsonOptionalString(obj, "description")) |desc|
            try self.allocator.dupe(u8, desc)
        else
            null;
        errdefer if (description) |d| self.allocator.free(d);

        const latest_version = try self.allocator.dupe(u8, try jsonRequiredString(obj, "latest_version"));
        errdefer self.allocator.free(latest_version);

        const repository = if (try jsonOptionalString(obj, "repository")) |repo|
            try self.allocator.dupe(u8, repo)
        else
            null;
        errdefer if (repository) |r| self.allocator.free(r);

        const homepage = if (try jsonOptionalString(obj, "homepage")) |home|
            try self.allocator.dupe(u8, home)
        else
            null;
        errdefer if (homepage) |h| self.allocator.free(h);

        const license = if (try jsonOptionalString(obj, "license")) |lic|
            try self.allocator.dupe(u8, lic)
        else
            null;
        errdefer if (license) |l| self.allocator.free(l);

        // Parse versions
        var versions = std.ArrayList(VersionInfo).init(self.allocator);
        errdefer {
            for (versions.items) |*v| v.deinit(self.allocator);
            versions.deinit();
        }
        if (obj.get("versions")) |versions_arr| {
            if (versions_arr != .array) return error.InvalidRegistryResponse;
            for (versions_arr.array.items) |version_obj| {
                var ver = try self.parseVersionInfo(version_obj);
                errdefer ver.deinit(self.allocator);
                try versions.append(ver);
            }
        }

        // Parse keywords
        var keywords = std.ArrayList([]const u8).init(self.allocator);
        errdefer {
            for (keywords.items) |k| self.allocator.free(k);
            keywords.deinit();
        }
        if (obj.get("keywords")) |keywords_arr| {
            if (keywords_arr != .array) return error.InvalidRegistryResponse;
            for (keywords_arr.array.items) |kw| {
                if (kw != .string) return error.InvalidRegistryResponse;
                const kw_copy = try self.allocator.dupe(u8, kw.string);
                errdefer self.allocator.free(kw_copy);
                try keywords.append(kw_copy);
            }
        }

        const versions_slice = try versions.toOwnedSlice();
        errdefer {
            for (versions_slice) |*v| v.deinit(self.allocator);
            self.allocator.free(versions_slice);
        }
        const keywords_slice = try keywords.toOwnedSlice();

        return PackageMetadata{
            .name = name,
            .description = description,
            .versions = versions_slice,
            .latest_version = latest_version,
            .repository = repository,
            .homepage = homepage,
            .license = license,
            .keywords = keywords_slice,
        };
    }

    /// Parse version info from JSON
    fn parseVersionInfo(self: *RegistryClient, json: std.json.Value) !VersionInfo {
        if (json != .object) return error.InvalidRegistryResponse;
        const obj = json.object;

        const version = try self.allocator.dupe(u8, try jsonRequiredString(obj, "version"));
        errdefer self.allocator.free(version);
        const published_at = try self.allocator.dupe(u8, try jsonRequiredString(obj, "published_at"));
        errdefer self.allocator.free(published_at);
        const checksum = try self.allocator.dupe(u8, try jsonRequiredString(obj, "checksum"));
        errdefer self.allocator.free(checksum);
        const download_url = try self.allocator.dupe(u8, try jsonRequiredString(obj, "download_url"));
        errdefer self.allocator.free(download_url);

        // Parse dependencies
        var dependencies = std.ArrayList(Dependency).init(self.allocator);
        errdefer {
            for (dependencies.items) |dep| {
                self.allocator.free(dep.name);
                self.allocator.free(dep.version_constraint);
            }
            dependencies.deinit();
        }
        if (obj.get("dependencies")) |deps_obj| {
            if (deps_obj != .object) return error.InvalidRegistryResponse;
            var it = deps_obj.object.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* != .string) return error.InvalidRegistryResponse;
                const dep_name = try self.allocator.dupe(u8, entry.key_ptr.*);
                errdefer self.allocator.free(dep_name);
                const dep_constraint = try self.allocator.dupe(u8, entry.value_ptr.string);
                errdefer self.allocator.free(dep_constraint);
                try dependencies.append(.{
                    .name = dep_name,
                    .version_constraint = dep_constraint,
                });
            }
        }

        return VersionInfo{
            .version = version,
            .published_at = published_at,
            .dependencies = try dependencies.toOwnedSlice(),
            .checksum = checksum,
            .download_url = download_url,
        };
    }

    /// Download a package tarball
    pub fn downloadPackage(
        self: *RegistryClient,
        package_name: []const u8,
        version: []const u8,
        dest_path: []const u8,
    ) !void {
        // Get metadata to find download URL
        var metadata = try self.getPackageMetadata(package_name);
        defer metadata.deinit(self.allocator);

        // Find the version and its expected checksum
        var download_url: ?[]const u8 = null;
        var expected_checksum: ?[]const u8 = null;
        for (metadata.versions) |ver| {
            if (std.mem.eql(u8, ver.version, version)) {
                download_url = ver.download_url;
                expected_checksum = ver.checksum;
                break;
            }
        }

        const url = download_url orelse return error.VersionNotFound;
        if (!std.mem.startsWith(u8, url, "https://")) {
            return error.InsecureDownloadUrl;
        }

        // Download the tarball — only attach Bearer auth token to same-origin registry URLs
        var headers = std.ArrayList(http.Header).init(self.allocator);
        defer freeHeaders(self.allocator, &headers);

        if (self.auth_token) |token| {
            if (sameOrigin(url, self.registry_url)) {
                try self.appendBearerAuth(&headers, url, token);
            }
        }

        const response = try self.client.get(url, headers.items);
        defer response.deinit();

        if (response.status != .Ok) {
            return error.DownloadFailed;
        }

        // Verify SHA-256 checksum BEFORE persisting downloaded package bytes
        if (expected_checksum) |cksum| {
            const hex = if (std.mem.startsWith(u8, cksum, "sha256:"))
                cksum["sha256:".len..]
            else if (std.mem.startsWith(u8, cksum, "sha256-"))
                cksum["sha256-".len..]
            else
                cksum;
            if (hex.len != 64) return error.InvalidChecksum;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(response.body, &digest, .{});
            const actual_hex = std.fmt.bytesToHex(digest, .lower);
            if (!std.ascii.eqlIgnoreCase(&actual_hex, hex)) {
                return error.ChecksumMismatch;
            }
        }

        // Write to file
        const file = try std.fs.cwd().createFile(dest_path, .{});
        defer file.close();

        try file.writeAll(response.body);

        std.debug.print("Downloaded {s}@{s} to {s}\n", .{ package_name, version, dest_path });
    }

    /// Search for packages
    pub fn searchPackages(self: *RegistryClient, query: []const u8, limit: u32) !SearchResult {
        const encoded_query = try percentEncode(self.allocator, query);
        defer self.allocator.free(encoded_query);

        // Construct search URL
        const url = try std.fmt.allocPrint(
            self.allocator,
            "{s}/{s}/search?q={s}&limit={d}",
            .{ self.registry_url, API_VERSION, encoded_query, limit },
        );
        defer self.allocator.free(url);

        // Make HTTP request
        var headers = std.ArrayList(http.Header).init(self.allocator);
        defer freeHeaders(self.allocator, &headers);

        try appendOwnedHeader(self.allocator, &headers, "Accept", "application/json");

        const response = try self.client.get(url, headers.items);
        defer response.deinit();

        if (response.status != .Ok) {
            return error.SearchFailed;
        }

        // Parse JSON response
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            self.allocator,
            response.body,
            .{ .ignore_unknown_fields = true },
        );
        defer parsed.deinit();

        return try self.parseSearchResults(parsed.value);
    }

    /// Parse search results from JSON
    fn parseSearchResults(self: *RegistryClient, json: std.json.Value) !SearchResult {
        if (json != .object) return error.InvalidRegistryResponse;
        const results_val = json.object.get("results") orelse return error.InvalidRegistryResponse;
        if (results_val != .array) return error.InvalidRegistryResponse;

        var packages = std.ArrayList(PackageSearchHit).init(self.allocator);
        errdefer {
            for (packages.items) |pkg| {
                self.allocator.free(pkg.name);
                if (pkg.description) |desc| self.allocator.free(desc);
                self.allocator.free(pkg.version);
            }
            packages.deinit();
        }

        for (results_val.array.items) |result_obj| {
            if (result_obj != .object) return error.InvalidRegistryResponse;
            const obj = result_obj.object;

            const hit_name = try self.allocator.dupe(u8, try jsonRequiredString(obj, "name"));
            errdefer self.allocator.free(hit_name);
            const hit_desc = if (try jsonOptionalString(obj, "description")) |desc|
                try self.allocator.dupe(u8, desc)
            else
                null;
            errdefer if (hit_desc) |d| self.allocator.free(d);
            const hit_ver = try self.allocator.dupe(u8, try jsonRequiredString(obj, "version"));
            errdefer self.allocator.free(hit_ver);
            const hit_downloads = try jsonRequiredU64(obj, "downloads");

            try packages.append(.{
                .name = hit_name,
                .description = hit_desc,
                .version = hit_ver,
                .downloads = hit_downloads,
            });
        }

        return SearchResult{
            .packages = try packages.toOwnedSlice(),
        };
    }

    /// Publish a package to the registry
    pub fn publishPackage(
        self: *RegistryClient,
        package_path: []const u8,
        metadata: PackageMetadata,
    ) !void {
        if (self.auth_token == null) {
            return error.NotAuthenticated;
        }

        // Read package tarball
        const tarball = try std.fs.cwd().readFileAlloc(
            self.allocator,
            package_path,
            10 * 1024 * 1024, // 10MB max
        );
        defer self.allocator.free(tarball);

        // Construct publish URL
        const url = try std.fmt.allocPrint(
            self.allocator,
            "{s}/{s}/packages",
            .{ self.registry_url, API_VERSION },
        );
        defer self.allocator.free(url);

        // Add metadata as JSON first so we can verify the random boundary does not collide
        const metadata_json = try std.json.stringifyAlloc(
            self.allocator,
            metadata,
            .{},
        );
        defer self.allocator.free(metadata_json);

        // Prepare random 128-bit multipart boundary verified absent from both parts
        var boundary_buf: [48]u8 = undefined;
        var boundary: []const u8 = undefined;
        while (true) {
            var rand_bytes: [16]u8 = undefined;
            std.crypto.random.bytes(&rand_bytes);
            const hex_rand = std.fmt.bytesToHex(rand_bytes, .lower);
            boundary = std.fmt.bufPrint(&boundary_buf, "----HomePkg-{s}", .{hex_rand}) catch unreachable;
            if (std.mem.indexOf(u8, metadata_json, boundary) == null and
                std.mem.indexOf(u8, tarball, boundary) == null)
            {
                break;
            }
        }

        var body = std.ArrayList(u8).init(self.allocator);
        defer body.deinit();

        const part1 = try std.fmt.allocPrint(
            self.allocator,
            "--{s}\r\nContent-Disposition: form-data; name=\"metadata\"\r\n\r\n{s}\r\n",
            .{ boundary, metadata_json },
        );
        defer self.allocator.free(part1);
        try body.appendSlice(part1);

        // Add tarball
        const part2 = try std.fmt.allocPrint(
            self.allocator,
            "--{s}\r\nContent-Disposition: form-data; name=\"tarball\"; filename=\"package.tar.gz\"\r\nContent-Type: application/gzip\r\n\r\n",
            .{boundary},
        );
        defer self.allocator.free(part2);
        try body.appendSlice(part2);
        try body.appendSlice(tarball);
        const part3 = try std.fmt.allocPrint(
            self.allocator,
            "\r\n--{s}--\r\n",
            .{boundary},
        );
        defer self.allocator.free(part3);
        try body.appendSlice(part3);

        // Prepare headers
        var headers = std.ArrayList(http.Header).init(self.allocator);
        defer freeHeaders(self.allocator, &headers);

        try self.appendBearerAuth(&headers, url, self.auth_token.?);

        const ct_val = try std.fmt.allocPrint(self.allocator, "multipart/form-data; boundary={s}", .{boundary});
        defer self.allocator.free(ct_val);
        try appendOwnedHeader(self.allocator, &headers, "Content-Type", ct_val);

        // Make HTTP POST request
        const response = try self.client.post(url, headers.items, body.items);
        defer response.deinit();

        if (response.status != .Created) {
            std.debug.print("Publish failed: HTTP {d}\n", .{@intFromEnum(response.status)});
            std.debug.print("Response: {s}\n", .{response.body});
            return error.PublishFailed;
        }

        std.debug.print("Successfully published {s}\n", .{metadata.name});
    }

    /// Get download statistics for a package
    pub fn getPackageStats(self: *RegistryClient, package_name: []const u8) !PackageStats {
        const encoded_name = try percentEncode(self.allocator, package_name);
        defer self.allocator.free(encoded_name);

        const url = try std.fmt.allocPrint(
            self.allocator,
            "{s}/{s}/packages/{s}/stats",
            .{ self.registry_url, API_VERSION, encoded_name },
        );
        defer self.allocator.free(url);

        var headers = std.ArrayList(http.Header).init(self.allocator);
        defer freeHeaders(self.allocator, &headers);

        try appendOwnedHeader(self.allocator, &headers, "Accept", "application/json");

        const response = try self.client.get(url, headers.items);
        defer response.deinit();

        if (response.status != .Ok) {
            return error.StatsFailed;
        }

        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            self.allocator,
            response.body,
            .{ .ignore_unknown_fields = true },
        );
        defer parsed.deinit();

        if (parsed.value != .object) return error.InvalidRegistryResponse;
        const obj = parsed.value.object;

        return PackageStats{
            .total_downloads = try jsonRequiredU64(obj, "total_downloads"),
            .weekly_downloads = try jsonRequiredU64(obj, "weekly_downloads"),
            .dependents_count = try jsonRequiredU64(obj, "dependents_count"),
        };
    }

    pub const PackageStats = struct {
        total_downloads: u64,
        weekly_downloads: u64,
        dependents_count: u64,
    };
};

test "RegistryClient - initialization" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const client = try RegistryClient.init(allocator, null, null);
    defer client.deinit();

    try testing.expectEqualStrings(RegistryClient.DEFAULT_REGISTRY, client.registry_url);
}
