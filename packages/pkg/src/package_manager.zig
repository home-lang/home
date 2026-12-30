const std = @import("std");
const auth_mod = @import("auth.zig");
const dependency_resolver_mod = @import("dependency_resolver.zig");
const lockfile_mod = @import("lockfile.zig");
pub const pack = @import("pack.zig");
pub const capability_policy = @import("capability_policy.zig");
const progress_mod = @import("progress.zig");
const scripts_mod = @import("scripts.zig");
const tree_mod = @import("tree.zig");
const workspace_mod = @import("workspace.zig");
const Io = std.Io;

/// Test-and-test-and-set spinlock built from a u32 atomic. `std.atomic.Mutex`
/// was removed in Zig 0.16; see also packages/codegen/src/type_registry.zig
/// for the same workaround.
const SpinMutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn lock(self: *SpinMutex) void {
        while (true) {
            if (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) return;
            while (self.state.load(.monotonic) != 0) std.atomic.spinLoopHint();
        }
    }
    pub fn unlock(self: *SpinMutex) void {
        self.state.store(0, .release);
    }
};

/// Mutex-synchronized allocator adapter for worker threads sharing a non-thread-safe allocator.
const ThreadSafeAllocator = struct {
    child: std.mem.Allocator,
    mutex: SpinMutex = .{},

    pub fn allocator(self: *ThreadSafeAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

pub const AuthManager = auth_mod.AuthManager;
pub const AuthToken = auth_mod.AuthToken;
/// Resolve the full registered dependency closure, retrying earlier version
/// choices when a later constraint or dependency cycle rules them out. The
/// returned slice is caller-owned; entries borrow the resolver's solution.
pub const AdvancedDependencyResolver = dependency_resolver_mod.AdvancedDependencyResolver;
/// In-memory version/dependency metadata consumed by the resolver. Version
/// dependencies are owned by the registry and cloned into resolved results.
pub const PackageRegistry = dependency_resolver_mod.PackageRegistry;
pub const InstallSummary = progress_mod.InstallSummary;
pub const LifecycleHooks = scripts_mod.LifecycleHooks;
pub const Lockfile = lockfile_mod.Lockfile;
pub const ProgressBar = progress_mod.ProgressBar;
pub const ProgressTracker = progress_mod.ProgressTracker;
pub const ScriptRunner = scripts_mod.ScriptRunner;
pub const DependencyTree = tree_mod.DependencyTree;
pub const buildDependencyTreeFromLockFile = tree_mod.buildFromLockFile;
pub const Workspace = workspace_mod.Workspace;
pub const WorkspacePackage = workspace_mod.WorkspacePackage;

/// Package manager for Home
pub const PackageManager = struct {
    allocator: std.mem.Allocator,
    config: *PackageConfig,
    lockfile: ?*LockFile,
    cache_dir: []const u8,
    registry_url: []const u8,
    auth_manager: ?*AuthManager,
    io: ?Io = null,

    pub const DEFAULT_REGISTRY = "https://packages.home-lang.org";
    pub const DEFAULT_CACHE_DIR = ".home/cache";
    pub const PACKAGES_DIR = "pantry"; // Where dependencies are installed
    pub const LOCKFILE_NAME = ".freezer"; // Lockfile for reproducible builds

    pub fn init(allocator: std.mem.Allocator, io: ?Io) !*PackageManager {
        const pm = try allocator.create(PackageManager);
        errdefer allocator.destroy(pm);

        // Try config files in priority order:
        // 1. couch.jsonc (preferred - JSON with comments)
        // 2. couch.json
        // 3. home.json
        // 4. package.jsonc (npm-compatible with comments)
        // 5. package.json (npm-compatible)
        // 6. home.toml / couch.toml (fallback)
        const config_files = [_][]const u8{
            "couch.jsonc",
            "couch.json",
            "home.json",
            "package.jsonc",
            "package.json",
            "home.toml",
            "couch.toml",
        };

        var config: ?*PackageConfig = null;
        var last_err: ?anyerror = null;

        for (config_files) |config_file| {
            config = PackageConfig.load(allocator, config_file, io) catch |err| {
                last_err = err;
                continue;
            };
            break;
        }

        if (config == null) {
            std.debug.print("Error: No configuration file found. Expected one of:\n", .{});
            std.debug.print("  - couch.jsonc (recommended)\n", .{});
            std.debug.print("  - couch.json\n", .{});
            std.debug.print("  - home.json\n", .{});
            std.debug.print("  - package.jsonc\n", .{});
            std.debug.print("  - package.json\n", .{});
            std.debug.print("  - home.toml\n", .{});
            std.debug.print("  - couch.toml\n", .{});
            return last_err orelse error.NoConfigFile;
        }
        const loaded_config = config.?;
        errdefer loaded_config.deinit();

        // Initialize auth manager
        const auth_manager = try allocator.create(AuthManager);
        errdefer allocator.destroy(auth_manager);
        auth_manager.* = try AuthManager.init(allocator, DEFAULT_REGISTRY);
        errdefer auth_manager.deinit();

        pm.* = .{
            .allocator = allocator,
            .config = loaded_config,
            .lockfile = null,
            .cache_dir = DEFAULT_CACHE_DIR,
            .registry_url = DEFAULT_REGISTRY,
            .auth_manager = auth_manager,
            .io = io,
        };

        // Try to load lockfile
        pm.lockfile = LockFile.load(allocator, "home.lock", io) catch null;

        return pm;
    }

    pub fn deinit(self: *PackageManager) void {
        self.config.deinit();
        if (self.lockfile) |lock| {
            lock.deinit();
        }
        if (self.auth_manager) |auth| {
            auth.deinit();
            self.allocator.destroy(auth);
        }
        self.allocator.destroy(self);
    }

    /// Login to package registry
    pub fn login(self: *PackageManager, registry: ?[]const u8, username: ?[]const u8, token: ?[]const u8) !void {
        const auth = self.auth_manager orelse return error.AuthNotInitialized;
        try auth.login(registry, username, token);
    }

    /// Logout from package registry
    pub fn logout(self: *PackageManager, registry: ?[]const u8) !void {
        const auth = self.auth_manager orelse return error.AuthNotInitialized;
        try auth.logout(registry);
    }

    /// Check if authenticated to registry
    pub fn isAuthenticated(self: *PackageManager, registry: ?[]const u8) bool {
        const auth = self.auth_manager orelse return false;
        const reg = registry orelse self.registry_url;
        return auth.isAuthenticated(reg);
    }

    /// Get authentication token for registry
    pub fn getAuthToken(self: *PackageManager, registry: ?[]const u8) ?AuthToken {
        const auth = self.auth_manager orelse return null;
        const reg = registry orelse self.registry_url;
        return auth.getToken(reg);
    }

    /// List authenticated registries
    pub fn listAuthenticatedRegistries(self: *PackageManager) ![][]const u8 {
        const auth = self.auth_manager orelse return error.AuthNotInitialized;
        return auth.listAuthenticated();
    }

    /// Add a dependency to home.toml (or couch.toml/couch.json)
    pub fn addDependency(self: *PackageManager, name: []const u8, version: []const u8) !void {
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        const reg_copy = try self.allocator.dupe(u8, self.registry_url);
        errdefer self.allocator.free(reg_copy);

        const dep = Dependency{
            .name = name_copy,
            .version = try self.parseVersion(version),
            .source = .{ .Registry = reg_copy },
        };

        try self.config.dependencies.append(self.allocator, dep);
        try self.config.save(self.config.config_file, self.io);

        // Resolve and download
        try self.resolve();
    }

    /// Add a dependency from Git (supports GitHub shortcuts like "user/repo")
    pub fn addGitDependency(self: *PackageManager, name: []const u8, url: []const u8, rev: ?[]const u8) !void {
        // Expand GitHub shortcuts: "user/repo" -> "https://github.com/user/repo"
        const expanded_url = try self.expandGitUrl(url);
        defer if (!std.mem.eql(u8, expanded_url, url)) self.allocator.free(expanded_url);

        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        const url_copy = try self.allocator.dupe(u8, expanded_url);
        errdefer self.allocator.free(url_copy);
        const ver_rev_copy = if (rev) |r| try self.allocator.dupe(u8, r) else null;
        errdefer if (ver_rev_copy) |r| self.allocator.free(r);
        const src_rev_copy = if (rev) |r| try self.allocator.dupe(u8, r) else null;
        errdefer if (src_rev_copy) |r| self.allocator.free(r);

        const dep = Dependency{
            .name = name_copy,
            .version = Version{ .git = ver_rev_copy },
            .source = .{ .Git = .{ .url = url_copy, .rev = src_rev_copy } },
        };

        try self.config.dependencies.append(self.allocator, dep);
        try self.config.save(self.config.config_file, self.io);

        try self.resolve();
    }

    /// Add a dependency from a URL (direct HTTP/HTTPS download)
    pub fn addUrlDependency(self: *PackageManager, name: []const u8, url: []const u8) !void {
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        const ver_url = try self.allocator.dupe(u8, url);
        errdefer self.allocator.free(ver_url);
        const src_url = try self.allocator.dupe(u8, url);
        errdefer self.allocator.free(src_url);

        const dep = Dependency{
            .name = name_copy,
            .version = Version{ .url = ver_url },
            .source = .{ .Url = src_url },
        };

        try self.config.dependencies.append(self.allocator, dep);
        try self.config.save(self.config.config_file, self.io);

        try self.resolve();
    }

    /// Expand GitHub shortcuts to full URLs
    pub fn expandGitUrl(self: *PackageManager, url: []const u8) ![]const u8 {
        // Check if it's a GitHub shortcut (user/repo or user/repo.git)
        if (std.mem.indexOf(u8, url, "://") == null and std.mem.indexOf(u8, url, "/") != null) {
            // Count slashes - should have exactly 1 for user/repo
            var slash_count: usize = 0;
            for (url) |c| {
                if (c == '/') slash_count += 1;
            }

            if (slash_count == 1) {
                // It's a GitHub shortcut
                const has_git_ext = std.mem.endsWith(u8, url, ".git");
                if (has_git_ext) {
                    return try std.fmt.allocPrint(self.allocator, "https://github.com/{s}", .{url});
                } else {
                    return try std.fmt.allocPrint(self.allocator, "https://github.com/{s}.git", .{url});
                }
            }
        }

        // Already a full URL or local path
        return url;
    }

    /// Remove a dependency
    pub fn removeDependency(self: *PackageManager, name: []const u8) !void {
        var i: usize = 0;
        while (i < self.config.dependencies.items.len) {
            if (std.mem.eql(u8, self.config.dependencies.items[i].name, name)) {
                const removed = self.config.dependencies.orderedRemove(i);
                removed.deinit(self.allocator);
                break;
            }
            i += 1;
        }

        try self.config.save(self.config.config_file, self.io);
        try self.resolve();
    }

    /// Resolve all dependencies
    pub fn resolve(self: *PackageManager) !void {
        std.debug.print("Resolving dependencies...\n", .{});

        var resolver = DependencyResolver.init(self.allocator);
        defer resolver.deinit();

        // Build dependency graph
        for (self.config.dependencies.items) |dep| {
            try resolver.addDependency(dep);
        }

        // Resolve transitive dependencies
        const resolved = try resolver.resolve();
        defer self.allocator.free(resolved);

        // Create new lockfile (null before create so OOM cannot double-free old_lock)
        if (self.lockfile) |old_lock| {
            old_lock.deinit();
            self.lockfile = null;
        }

        self.lockfile = try LockFile.create(self.allocator, resolved);
        try self.lockfile.?.save("home.lock", self.io);

        // Download packages
        try self.downloadAll();

        std.debug.print("✓ Resolved {} dependencies\n", .{resolved.len});
    }

    /// Update dependencies to latest versions
    pub fn update(self: *PackageManager) !void {
        std.debug.print("Updating dependencies...\n", .{});

        // Clear lockfile to force re-resolution
        if (self.lockfile) |lock| {
            lock.deinit();
            self.lockfile = null;
        }

        try self.resolve();
    }

    /// Download all dependencies (parallel like Bun!)
    fn downloadAll(self: *PackageManager) !void {
        if (self.lockfile) |lock| {
            const num_packages = lock.packages.items.len;
            if (num_packages == 0) return;

            // Use thread pool for parallel downloads (Bun-style speed)
            const num_threads = @min(num_packages, 8); // Max 8 parallel downloads

            std.debug.print("📦 Installing {d} packages ({d} parallel downloads)...\n", .{ num_packages, num_threads });

            // Wrap self.allocator in a thread-safe adapter while worker threads execute.
            const orig_allocator = self.allocator;
            var ts_alloc = ThreadSafeAllocator{ .child = orig_allocator };
            const safe_alloc = ts_alloc.allocator();
            self.allocator = safe_alloc;
            defer self.allocator = orig_allocator;

            // Create a download context for thread synchronization
            var errors = std.ArrayList(DownloadError).empty;
            defer errors.deinit(safe_alloc);

            var download_ctx = DownloadContext{
                .allocator = safe_alloc,
                .packages = lock.packages.items,
                .pm = self,
                .current_index = 0,
                .mutex = .{},
                .errors = &errors,
            };

            // Launch worker threads — ensure any already-spawned threads are joined
            // before stack-local download_ctx/errors go out of scope on spawn failure.
            var threads = std.ArrayList(std.Thread).empty;
            defer threads.deinit(safe_alloc);
            var joined = false;
            errdefer if (!joined) {
                for (threads.items) |thread| {
                    thread.join();
                }
            };

            try threads.ensureTotalCapacity(safe_alloc, num_threads);

            var i: usize = 0;
            while (i < num_threads) : (i += 1) {
                const thread = try std.Thread.spawn(.{}, downloadWorker, .{&download_ctx});
                threads.appendAssumeCapacity(thread);
            }

            // Wait for all threads to complete
            for (threads.items) |thread| {
                thread.join();
            }
            joined = true;

            // Report any errors
            if (download_ctx.errors.items.len > 0) {
                std.debug.print("\n⚠️  Download errors:\n", .{});
                for (download_ctx.errors.items) |err| {
                    std.debug.print("  • {s}: {s}\n", .{ err.package_name, err.message });
                }
                return error.DownloadsFailed;
            }
        }
    }

    /// Worker thread function for parallel downloads
    fn downloadWorker(ctx: *DownloadContext) void {
        while (true) {
            // Get next package to download (thread-safe)
            ctx.mutex.lock();
            const index = ctx.current_index;
            if (index >= ctx.packages.len) {
                ctx.mutex.unlock();
                break;
            }
            ctx.current_index += 1;
            ctx.mutex.unlock();

            const pkg = ctx.packages[index];

            // Download package
            ctx.pm.downloadPackage(pkg) catch |err| {
                // Record error
                ctx.mutex.lock();
                ctx.errors.append(ctx.allocator, .{
                    .package_name = pkg.name,
                    .message = @errorName(err),
                }) catch {};
                ctx.mutex.unlock();
            };
        }
    }

    /// Download a single package
    fn downloadPackage(self: *PackageManager, pkg: LockedPackage) !void {
        const io_val = self.io orelse return error.IoNotInitialized;
        const cwd = Io.Dir.cwd();

        // Validate package name and version to prevent path traversal attacks.
        if (pkg.name.len == 0 or pkg.version.len == 0) return error.InvalidPackageName;
        if (std.mem.eql(u8, pkg.name, ".") or std.mem.eql(u8, pkg.name, "..")) return error.InvalidPackageName;
        if (std.mem.eql(u8, pkg.version, ".") or std.mem.eql(u8, pkg.version, "..")) return error.InvalidPackageName;
        for (pkg.name) |ch| {
            if (ch == '/' or ch == '\\' or ch == 0) return error.InvalidPackageName;
        }
        if (std.mem.indexOf(u8, pkg.name, "..") != null) return error.InvalidPackageName;
        for (pkg.version) |ch| {
            if (ch == '/' or ch == '\\' or ch == 0) return error.InvalidPackageName;
        }
        if (std.mem.indexOf(u8, pkg.version, "..") != null) return error.InvalidPackageName;

        const pkg_dir = try std.fs.path.join(self.allocator, &[_][]const u8{
            self.cache_dir,
            pkg.name,
            pkg.version,
        });
        defer self.allocator.free(pkg_dir);

        // Check if already cached
        cwd.access(io_val, pkg_dir, .{}) catch {
            std.debug.print("  → Downloading {s}@{s}...\n", .{ pkg.name, pkg.version });

            switch (pkg.source) {
                .Registry => try self.downloadFromRegistry(pkg, pkg_dir),
                .Git => |git| try self.downloadFromGit(git.url, git.rev, pkg_dir),
                .Local => |path| try self.copyLocal(path, pkg_dir),
                .Url => |url| try self.downloadFromUrl(url, pkg.checksum, pkg_dir),
            }

            std.debug.print("    ✓ Downloaded {s}@{s}\n", .{ pkg.name, pkg.version });
            return;
        };

        std.debug.print("  → Using cached {s}@{s}\n", .{ pkg.name, pkg.version });
    }

    fn isSafeRemoteUrl(url: []const u8) bool {
        if (url.len == 0 or url[0] == '-') return false;
        if (std.mem.indexOfScalar(u8, url, 0) != null) return false;
        return std.mem.startsWith(u8, url, "https://");
    }

    fn verifyFileSha256(self: *PackageManager, path: []const u8, expected_checksum: []const u8) !void {
        // Fail closed when checksum is missing or placeholder "unknown".
        if (expected_checksum.len == 0 or std.mem.eql(u8, expected_checksum, "unknown")) {
            return error.MissingChecksum;
        }
        const io_val = self.io orelse return error.IoNotInitialized;
        const expected_hex = if (std.mem.startsWith(u8, expected_checksum, "sha256:"))
            expected_checksum["sha256:".len..]
        else if (std.mem.startsWith(u8, expected_checksum, "sha256-"))
            expected_checksum["sha256-".len..]
        else
            expected_checksum;
        if (expected_hex.len != 64) return error.InvalidChecksum;
        for (expected_hex) |c| {
            if (!std.ascii.isHex(c)) return error.InvalidChecksum;
        }

        const data = try Io.Dir.cwd().readFileAlloc(io_val, path, self.allocator, .limited(256 * 1024 * 1024));
        defer self.allocator.free(data);

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
        const actual_hex = std.fmt.bytesToHex(digest, .lower);
        if (!std.ascii.eqlIgnoreCase(&actual_hex, expected_hex)) {
            return error.ChecksumMismatch;
        }
    }

    fn downloadFromRegistry(self: *PackageManager, pkg: LockedPackage, dest: []const u8) !void {
        _ = self;
        _ = pkg;
        _ = dest;
        return error.RegistryDownloadNotImplemented;
    }

    fn downloadFromGit(self: *PackageManager, url: []const u8, rev: ?[]const u8, dest: []const u8) !void {
        const io_val = self.io orelse return error.IoNotInitialized;
        const cwd = Io.Dir.cwd();
        if (!isSafeRemoteUrl(url)) return error.InvalidPackageUrl;
        if (rev) |r| {
            if (r.len == 0 or r[0] == '-' or std.mem.indexOfScalar(u8, r, 0) != null) return error.InvalidGitRef;
        }
        // Ensure destination directory doesn't exist
        cwd.deleteTree(io_val, dest) catch {};

        var args = std.ArrayList([]const u8).empty;
        defer args.deinit(self.allocator);

        try args.append(self.allocator, "git");
        try args.append(self.allocator, "clone");
        try args.append(self.allocator, "--depth");
        try args.append(self.allocator, "1");

        if (rev) |r| {
            try args.append(self.allocator, "--branch");
            try args.append(self.allocator, r);
        }

        // Prevent option injection via `--` separator before URL and destination path.
        try args.append(self.allocator, "--");
        try args.append(self.allocator, url);
        try args.append(self.allocator, dest);

        // Execute git clone
        var child = try std.process.spawn(io_val, .{ .argv = args.items, .stdout = .ignore, .stderr = .ignore });
        const term = try child.wait(io_val);
        switch (term) {
            .exited => |code| {
                if (code != 0) {
                    return error.GitCloneFailed;
                }
            },
            else => return error.GitCloneFailed,
        }

        // Remove .git directory to save space
        const git_dir = try std.fs.path.join(self.allocator, &[_][]const u8{ dest, ".git" });
        defer self.allocator.free(git_dir);
        cwd.deleteTree(io_val, git_dir) catch {};
    }

    fn downloadFromUrl(self: *PackageManager, url: []const u8, expected_checksum: []const u8, dest: []const u8) !void {
        const io_val = self.io orelse return error.IoNotInitialized;
        const cwd = Io.Dir.cwd();
        if (!isSafeRemoteUrl(url)) return error.InvalidPackageUrl;
        // Create destination directory
        try cwd.createDirPath(io_val, dest);

        // Download to a sibling temp path OUTSIDE `dest` so untrusted bytes never land in `dest`
        // before checksum verification and archive validation.
        var rand_bytes: [8]u8 = undefined;
        io_val.random(&rand_bytes);
        const suffix = std.fmt.bytesToHex(rand_bytes, .lower);
        const ext: []const u8 = if (std.mem.endsWith(u8, url, ".zip")) ".zip" else ".tar.gz";
        const archive_path = try std.fmt.allocPrint(self.allocator, "{s}.download-{s}{s}", .{ dest, suffix, ext });
        defer self.allocator.free(archive_path);
        defer cwd.deleteFile(io_val, archive_path) catch {};

        // Enforce HTTPS-only redirects, connect/total timeouts, and 256 MiB size cap.
        const term = blk: {
            var child = std.process.spawn(io_val, .{
                .argv = &[_][]const u8{
                    "curl",
                    "-fsSL",
                    "--proto",
                    "=https",
                    "--proto-redir",
                    "=https",
                    "--connect-timeout",
                    "30",
                    "--max-time",
                    "120",
                    "--max-filesize",
                    "268435456",
                    "-o",
                    archive_path,
                    "--",
                    url,
                },
                .stdout = .ignore,
                .stderr = .ignore,
            }) catch |err| {
                if (err == error.FileNotFound) {
                    var wget_child = try std.process.spawn(io_val, .{
                        .argv = &[_][]const u8{
                            "wget",
                            "-q",
                            "--https-only",
                            "--timeout=30",
                            "--tries=2",
                            "-O",
                            archive_path,
                            "--",
                            url,
                        },
                        .stdout = .ignore,
                        .stderr = .ignore,
                    });
                    break :blk try wget_child.wait(io_val);
                }
                return err;
            };
            break :blk try child.wait(io_val);
        };

        switch (term) {
            .exited => |code| {
                if (code != 0) return error.DownloadFailed;
            },
            else => return error.DownloadFailed,
        }

        // Verify SHA-256 checksum BEFORE extracting the untrusted archive!
        try self.verifyFileSha256(archive_path, expected_checksum);

        try self.extractArchive(archive_path, dest);
    }

    fn isSafeArchiveEntryPath(entry: []const u8) bool {
        if (entry.len == 0) return false;
        if (entry[0] == '/' or entry[0] == '\\') return false;
        if (std.mem.indexOfAny(u8, entry, ":\x00") != null) return false;
        var it = std.mem.splitAny(u8, entry, "/\\");
        while (it.next()) |seg| {
            if (std.mem.eql(u8, seg, "..")) return false;
        }
        return true;
    }

    /// Extract a `.tar.gz` archive strictly in-process using `std.compress.flate` + `std.tar.Iterator`
    /// (zero external `tar` TOCTOU, rejects symlinks/hardlinks/devices/traversal, bounds total size).
    fn extractTarGzInProcess(self: *PackageManager, io_val: Io, archive_path: []const u8, dest_dir: []const u8) !void {
        const cwd = Io.Dir.cwd();
        const file = try cwd.openFile(io_val, archive_path, .{});
        defer file.close(io_val);

        var file_buf: [64 * 1024]u8 = undefined;
        var file_reader = file.reader(io_val, &file_buf);

        const flate_buf = try self.allocator.alloc(u8, std.compress.flate.max_window_len);
        defer self.allocator.free(flate_buf);
        var decompress = std.compress.flate.Decompress.init(&file_reader.interface, .gzip, flate_buf);

        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        var tar_it = std.tar.Iterator.init(&decompress.reader, .{
            .file_name_buffer = &name_buf,
            .link_name_buffer = &link_buf,
        });

        var out_dir = try cwd.openDir(io_val, dest_dir, .{});
        defer out_dir.close(io_val);

        const max_total_bytes: u64 = 256 * 1024 * 1024;
        const max_entries: usize = 50_000;
        var total_bytes: u64 = 0;
        var entry_count: usize = 0;

        while (try tar_it.next()) |entry| {
            entry_count += 1;
            if (entry_count > max_entries) return error.ArchiveTooLarge;
            const clean_name = std.mem.trimEnd(u8, entry.name, "/");
            if (clean_name.len == 0 or std.mem.eql(u8, clean_name, ".")) continue;
            if (!isSafeArchiveEntryPath(clean_name)) return error.ArchivePathTraversal;

            switch (entry.kind) {
                .directory => {
                    try out_dir.createDirPath(io_val, clean_name);
                },
                .file => {
                    total_bytes = std.math.add(u64, total_bytes, entry.size) catch return error.ArchiveTooLarge;
                    if (total_bytes > max_total_bytes) return error.ArchiveTooLarge;
                    if (std.fs.path.dirname(clean_name)) |parent| {
                        try out_dir.createDirPath(io_val, parent);
                    }
                    const out_file = try out_dir.createFile(io_val, clean_name, .{});
                    defer out_file.close(io_val);
                    var wbuf: [16 * 1024]u8 = undefined;
                    var fw = out_file.writer(io_val, &wbuf);
                    try tar_it.streamRemaining(entry, &fw.interface);
                    try fw.interface.flush();
                },
                else => return error.UnsafeArchiveEntry,
            }
        }
    }

    /// Extract an archive (.tar.gz, .zip) after validating every entry against tar-slip / zip-slip.
    fn extractArchive(self: *PackageManager, archive_path: []const u8, dest_dir: []const u8) !void {
        const io_val = self.io orelse return error.IoNotInitialized;
        const cwd = Io.Dir.cwd();
        const is_tar_gz = std.mem.endsWith(u8, archive_path, ".tar.gz") or std.mem.endsWith(u8, archive_path, ".tgz");
        const is_zip = std.mem.endsWith(u8, archive_path, ".zip");

        if (is_tar_gz) {
            try self.extractTarGzInProcess(io_val, archive_path, dest_dir);
            cwd.deleteFile(io_val, archive_path) catch {};
        } else if (is_zip) {
            // Inspect entry modes (`unzip -Z`) to reject symlinks inside zip archives.
            const mode_res = try std.process.run(self.allocator, io_val, .{
                .argv = &[_][]const u8{ "unzip", "-Z", archive_path },
            });
            defer self.allocator.free(mode_res.stdout);
            defer self.allocator.free(mode_res.stderr);
            switch (mode_res.term) {
                .exited => |c| if (c != 0) return error.ExtractionFailed,
                else => return error.ExtractionFailed,
            }
            var mlines = std.mem.splitScalar(u8, mode_res.stdout, '\n');
            while (mlines.next()) |raw_line| {
                const line = std.mem.trim(u8, raw_line, " \r\t");
                if (line.len == 0) continue;
                if (std.mem.startsWith(u8, line, "l")) {
                    // Reject Unix symlink entries (e.g. lrwxrwxrwx)
                    if (line.len >= 10 and (line[1] == 'r' or line[1] == '-')) {
                        return error.UnsafeArchiveEntry;
                    }
                }
            }

            const list_res = try std.process.run(self.allocator, io_val, .{
                .argv = &[_][]const u8{ "unzip", "-Z1", archive_path },
            });
            defer self.allocator.free(list_res.stdout);
            defer self.allocator.free(list_res.stderr);
            switch (list_res.term) {
                .exited => |c| if (c != 0) return error.ExtractionFailed,
                else => return error.ExtractionFailed,
            }
            var lines = std.mem.splitScalar(u8, list_res.stdout, '\n');
            while (lines.next()) |raw_line| {
                const line = std.mem.trim(u8, raw_line, " \r\t");
                if (line.len == 0) continue;
                if (!isSafeArchiveEntryPath(line)) return error.ArchivePathTraversal;
            }

            var child = try std.process.spawn(io_val, .{
                .argv = &[_][]const u8{ "unzip", "-q", "-o", archive_path, "-d", dest_dir },
                .stdout = .ignore,
                .stderr = .ignore,
            });
            const term = try child.wait(io_val);
            switch (term) {
                .exited => |code| if (code != 0) return error.ExtractionFailed,
                else => return error.ExtractionFailed,
            }
            cwd.deleteFile(io_val, archive_path) catch {};
        } else {
            return error.UnsupportedArchiveFormat;
        }
    }

    fn copyLocal(self: *PackageManager, src: []const u8, dest: []const u8) !void {
        _ = self;
        _ = src;
        _ = dest;
        return error.LocalCopyNotImplemented;
    }

    fn parseVersion(self: *PackageManager, version_str: []const u8) !Version {
        _ = self;

        // Handle version range prefixes (^, ~, >=, >, <=, <, =)
        var clean_version = version_str;
        if (version_str.len > 0) {
            if (version_str[0] == '^' or version_str[0] == '~' or version_str[0] == '=') {
                clean_version = version_str[1..];
            } else if (version_str.len >= 2 and (std.mem.startsWith(u8, version_str, ">=") or
                std.mem.startsWith(u8, version_str, "<=") or
                std.mem.startsWith(u8, version_str, "<") or
                std.mem.startsWith(u8, version_str, ">")))
            {
                // Skip comparison operators
                var i: usize = 0;
                while (i < version_str.len and !std.ascii.isDigit(version_str[i])) : (i += 1) {}
                clean_version = std.mem.trim(u8, version_str[i..], " \t");
            }
        }

        // Parse x.y.z format
        var parts = std.mem.splitScalar(u8, clean_version, '.');
        const major_str = parts.next() orelse return error.InvalidVersion;
        const minor_str = parts.next() orelse return error.InvalidVersion;
        const patch_str = parts.next() orelse return error.InvalidVersion;

        // Handle pre-release and build metadata (e.g., 1.0.0-alpha+build)
        // For now, just strip them
        var patch_clean = patch_str;
        if (std.mem.indexOf(u8, patch_str, "-")) |idx| {
            patch_clean = patch_str[0..idx];
        } else if (std.mem.indexOf(u8, patch_str, "+")) |idx| {
            patch_clean = patch_str[0..idx];
        }

        const major = std.fmt.parseInt(u32, major_str, 10) catch return error.InvalidVersion;
        const minor = std.fmt.parseInt(u32, minor_str, 10) catch return error.InvalidVersion;
        const patch = std.fmt.parseInt(u32, patch_clean, 10) catch return error.InvalidVersion;

        return Version{
            .semantic = .{
                .major = major,
                .minor = minor,
                .patch = patch,
            },
        };
    }

    /// Compare two semantic versions
    /// Returns: -1 if a < b, 0 if a == b, 1 if a > b
    fn compareVersions(a: SemanticVersion, b: SemanticVersion) i32 {
        if (a.major != b.major) {
            return if (a.major < b.major) -1 else 1;
        }
        if (a.minor != b.minor) {
            return if (a.minor < b.minor) -1 else 1;
        }
        if (a.patch != b.patch) {
            return if (a.patch < b.patch) -1 else 1;
        }
        return 0;
    }

    /// Check if a version satisfies a version range
    /// Supports: ^1.2.3 (compatible), ~1.2.3 (reasonably close), >=1.2.3, etc.
    fn satisfiesRange(version: SemanticVersion, range: []const u8) bool {
        // Parse range prefix
        if (range.len == 0) return false;

        if (range[0] == '^') {
            // Caret: ^1.2.3 allows changes that don't modify left-most non-zero digit
            // ^0.2.3 → >=0.2.3 <0.3.0
            // ^1.2.3 → >=1.2.3 <2.0.0
            const range_ver = parseVersionString(range[1..]) catch return false;
            if (range_ver.major > 0) {
                return version.major == range_ver.major and
                    (version.minor > range_ver.minor or
                        (version.minor == range_ver.minor and version.patch >= range_ver.patch));
            } else if (range_ver.minor > 0) {
                return version.major == 0 and version.minor == range_ver.minor and version.patch >= range_ver.patch;
            } else {
                return version.major == 0 and version.minor == 0 and version.patch == range_ver.patch;
            }
        } else if (range[0] == '~') {
            // Tilde: ~1.2.3 allows patch-level changes
            // ~1.2.3 → >=1.2.3 <1.3.0
            const range_ver = parseVersionString(range[1..]) catch return false;
            return version.major == range_ver.major and
                version.minor == range_ver.minor and
                version.patch >= range_ver.patch;
        } else if (std.mem.startsWith(u8, range, ">=")) {
            const range_ver = parseVersionString(range[2..]) catch return false;
            return compareVersions(version, range_ver) >= 0;
        } else if (std.mem.startsWith(u8, range, "<=")) {
            const range_ver = parseVersionString(range[2..]) catch return false;
            return compareVersions(version, range_ver) <= 0;
        } else if (range[0] == '>') {
            const range_ver = parseVersionString(range[1..]) catch return false;
            return compareVersions(version, range_ver) > 0;
        } else if (range[0] == '<') {
            const range_ver = parseVersionString(range[1..]) catch return false;
            return compareVersions(version, range_ver) < 0;
        } else {
            // Exact match
            const range_ver = parseVersionString(range) catch return false;
            return compareVersions(version, range_ver) == 0;
        }
    }

    fn parseVersionString(version_str: []const u8) !SemanticVersion {
        const clean = std.mem.trim(u8, version_str, " \t");
        var parts = std.mem.splitScalar(u8, clean, '.');
        const major = std.fmt.parseInt(u32, parts.next() orelse return error.InvalidVersion, 10) catch return error.InvalidVersion;
        const minor = std.fmt.parseInt(u32, parts.next() orelse return error.InvalidVersion, 10) catch return error.InvalidVersion;
        const patch_str = parts.next() orelse return error.InvalidVersion;

        // Strip pre-release/build metadata
        var patch_clean = patch_str;
        if (std.mem.indexOf(u8, patch_str, "-")) |idx| {
            patch_clean = patch_str[0..idx];
        }
        const patch = std.fmt.parseInt(u32, patch_clean, 10) catch return error.InvalidVersion;

        return SemanticVersion{ .major = major, .minor = minor, .patch = patch };
    }
};

/// Package configuration from home.toml (or couch.toml/couch.json)
pub const PackageConfig = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    version: []const u8,
    authors: [][]const u8,
    dependencies: std.ArrayList(Dependency),
    workspaces: ?[][]const u8, // Bun-style workspaces
    scripts: ?std.StringHashMap([]const u8), // Bun-style scripts
    config_file: []const u8, // Track which file was used

    pub fn load(allocator: std.mem.Allocator, path: []const u8, io: ?Io) !*PackageConfig {
        const io_val = io orelse return error.IoNotInitialized;
        const cwd = Io.Dir.cwd();
        const content = try cwd.readFileAlloc(io_val, path, allocator, Io.Limit.limited(1024 * 1024));
        defer allocator.free(content);

        const config = try allocator.create(PackageConfig);
        errdefer allocator.destroy(config);

        // Detect format based on file extension
        const is_json = std.mem.endsWith(u8, path, ".json");
        const is_jsonc = std.mem.endsWith(u8, path, ".jsonc");

        if (is_json or is_jsonc) {
            // Strip comments if JSONC
            var json_content = content;
            var owned_content: ?[]u8 = null;

            if (is_jsonc) {
                owned_content = try stripJsonComments(allocator, content);
                json_content = owned_content.?;
            }
            defer if (owned_content) |oc| allocator.free(oc);

            // Parse JSON using std.json
            const parsed = try std.json.parseFromSlice(
                std.json.Value,
                allocator,
                json_content,
                .{ .ignore_unknown_fields = true },
            );
            defer parsed.deinit();

            if (parsed.value != .object) return error.InvalidManifest;
            const root = parsed.value.object;

            // Extract fields with strict tag validation (no unchecked union reads)
            const name_val = root.get("name") orelse return error.MissingName;
            if (name_val != .string) return error.InvalidManifest;
            const version_val = root.get("version") orelse return error.MissingVersion;
            if (version_val != .string) return error.InvalidManifest;

            var deps = std.ArrayList(Dependency).empty;
            errdefer {
                for (deps.items) |dep| dep.deinit(allocator);
                deps.deinit(allocator);
            }

            // Parse dependencies if present
            if (root.get("dependencies")) |deps_obj| {
                if (deps_obj == .object) {
                    var iter = deps_obj.object.iterator();
                    while (iter.next()) |entry| {
                        const dep_name = entry.key_ptr.*;
                        const dep_value = entry.value_ptr.*;

                        if (dep_value == .string) {
                            // Simple version string: "^1.0.0"
                            const version_str = dep_value.string;
                            const dname = try allocator.dupe(u8, dep_name);
                            errdefer allocator.free(dname);
                            const dreg = try allocator.dupe(u8, PackageManager.DEFAULT_REGISTRY);
                            errdefer allocator.free(dreg);
                            const dep = Dependency{
                                .name = dname,
                                .version = try parseVersionString(allocator, version_str),
                                .source = .{ .Registry = dreg },
                            };
                            try deps.append(allocator, dep);
                        } else if (dep_value == .object) {
                            // Complex dependency with git/url/path
                            const dep_obj = dep_value.object;

                            if (dep_obj.get("git")) |git_url| {
                                if (git_url != .string) return error.InvalidManifest;
                                const rev: ?[]const u8 = if (dep_obj.get("rev")) |r| blk: {
                                    if (r != .string) return error.InvalidManifest;
                                    break :blk r.string;
                                } else null;
                                const dname = try allocator.dupe(u8, dep_name);
                                errdefer allocator.free(dname);
                                const durl = try allocator.dupe(u8, git_url.string);
                                errdefer allocator.free(durl);
                                const dver_rev = if (rev) |r| try allocator.dupe(u8, r) else null;
                                errdefer if (dver_rev) |r| allocator.free(r);
                                const dsrc_rev = if (rev) |r| try allocator.dupe(u8, r) else null;
                                errdefer if (dsrc_rev) |r| allocator.free(r);
                                const dep = Dependency{
                                    .name = dname,
                                    .version = Version{ .git = dver_rev },
                                    .source = .{ .Git = .{
                                        .url = durl,
                                        .rev = dsrc_rev,
                                    } },
                                };
                                try deps.append(allocator, dep);
                            } else if (dep_obj.get("url")) |url| {
                                if (url != .string) return error.InvalidManifest;
                                const dname = try allocator.dupe(u8, dep_name);
                                errdefer allocator.free(dname);
                                const dver_url = try allocator.dupe(u8, url.string);
                                errdefer allocator.free(dver_url);
                                const dsrc_url = try allocator.dupe(u8, url.string);
                                errdefer allocator.free(dsrc_url);
                                const dep = Dependency{
                                    .name = dname,
                                    .version = Version{ .url = dver_url },
                                    .source = .{ .Url = dsrc_url },
                                };
                                try deps.append(allocator, dep);
                            }
                        }
                    }
                }
            }

            const pkg_name = try allocator.dupe(u8, name_val.string);
            errdefer allocator.free(pkg_name);
            const pkg_version = try allocator.dupe(u8, version_val.string);
            errdefer allocator.free(pkg_version);
            const cfg_file = try allocator.dupe(u8, path);
            errdefer allocator.free(cfg_file);

            config.* = .{
                .allocator = allocator,
                .name = pkg_name,
                .version = pkg_version,
                .authors = &[_][]const u8{},
                .dependencies = deps,
                .workspaces = null,
                .scripts = null,
                .config_file = cfg_file,
            };
        } else {
            const pkg_name = try allocator.dupe(u8, "myproject");
            errdefer allocator.free(pkg_name);
            const pkg_version = try allocator.dupe(u8, "0.1.0");
            errdefer allocator.free(pkg_version);
            const cfg_file = try allocator.dupe(u8, path);
            errdefer allocator.free(cfg_file);
            config.* = .{
                .allocator = allocator,
                .name = pkg_name,
                .version = pkg_version,
                .authors = &[_][]const u8{},
                .dependencies = std.ArrayList(Dependency).empty,
                .workspaces = null,
                .scripts = null,
                .config_file = cfg_file,
            };
        }

        return config;
    }

    /// Strip comments from JSONC (JSON with Comments)
    fn stripJsonComments(allocator: std.mem.Allocator, content: []const u8) ![]u8 {
        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(allocator);

        var i: usize = 0;
        var in_string = false;
        var escape_next = false;

        while (i < content.len) : (i += 1) {
            const c = content[i];

            if (escape_next) {
                try result.append(allocator, c);
                escape_next = false;
                continue;
            }

            if (c == '\\' and in_string) {
                escape_next = true;
                try result.append(allocator, c);
                continue;
            }

            if (c == '"') {
                in_string = !in_string;
                try result.append(allocator, c);
                continue;
            }

            if (in_string) {
                try result.append(allocator, c);
                continue;
            }

            // Handle single-line comments //
            if (c == '/' and i + 1 < content.len and content[i + 1] == '/') {
                // Skip until end of line
                while (i < content.len and content[i] != '\n') : (i += 1) {}
                if (i < content.len) {
                    try result.append(allocator, '\n'); // Preserve newline
                }
                continue;
            }

            // Handle multi-line comments /* */
            if (c == '/' and i + 1 < content.len and content[i + 1] == '*') {
                i += 2;
                // Skip until */
                while (i + 1 < content.len) : (i += 1) {
                    if (content[i] == '*' and content[i + 1] == '/') {
                        i += 1; // Skip the /
                        break;
                    }
                }
                continue;
            }

            try result.append(allocator, c);
        }

        return result.toOwnedSlice(allocator);
    }

    /// Parse version string (^1.0.0, ~1.0.0, 1.0.0, etc.)
    fn parseVersionString(allocator: std.mem.Allocator, version_str: []const u8) !Version {
        _ = allocator;

        // Remove prefixes like ^, ~, >=, etc.
        var clean_version = version_str;
        if (version_str.len > 0) {
            if (version_str[0] == '^' or version_str[0] == '~') {
                clean_version = version_str[1..];
            } else if (std.mem.startsWith(u8, version_str, ">=")) {
                clean_version = version_str[2..];
            }
        }

        // Parse x.y.z
        var parts = std.mem.splitScalar(u8, clean_version, '.');
        const major = if (parts.next()) |p| try std.fmt.parseInt(u32, p, 10) else 0;
        const minor = if (parts.next()) |p| try std.fmt.parseInt(u32, p, 10) else 0;
        const patch = if (parts.next()) |p| try std.fmt.parseInt(u32, p, 10) else 0;

        return Version{
            .semantic = .{
                .major = major,
                .minor = minor,
                .patch = patch,
            },
        };
    }

    pub fn deinit(self: *PackageConfig) void {
        self.allocator.free(self.name);
        self.allocator.free(self.version);
        self.allocator.free(self.config_file);
        for (self.dependencies.items) |dep| {
            dep.deinit(self.allocator);
        }
        self.dependencies.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn writeTomlBasicString(writer: *Io.Writer, value: []const u8) !void {
        try writer.writeByte('"');
        for (value) |c| {
            switch (c) {
                '\\' => try writer.writeAll("\\\\"),
                '"' => try writer.writeAll("\\\""),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                0x00...0x08, 0x0b...0x0c, 0x0e...0x1f, 0x7f => try writer.print("\\u{x:0>4}", .{c}),
                else => try writer.writeByte(c),
            }
        }
        try writer.writeByte('"');
    }

    pub fn save(self: *PackageConfig, path: []const u8, io: ?Io) !void {
        const io_val = io orelse return error.IoNotInitialized;
        const cwd = Io.Dir.cwd();
        const file = try cwd.createFile(io_val, path, .{});
        defer file.close(io_val);

        const is_json = std.mem.endsWith(u8, path, ".json") or std.mem.endsWith(u8, path, ".jsonc");

        var out: Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        const writer = &out.writer;

        if (is_json) {
            try writer.writeAll("{\n  \"name\": ");
            try std.json.Stringify.encodeJsonString(self.name, .{}, writer);
            try writer.writeAll(",\n  \"version\": ");
            try std.json.Stringify.encodeJsonString(self.version, .{}, writer);

            if (self.dependencies.items.len > 0) {
                try writer.writeAll(",\n  \"dependencies\": {\n");
                var emitted: usize = 0;
                for (self.dependencies.items) |dep| {
                    switch (dep.version) {
                        .semantic => |sem| {
                            if (emitted > 0) try writer.writeAll(",\n");
                            try writer.writeAll("    ");
                            try std.json.Stringify.encodeJsonString(dep.name, .{}, writer);
                            try writer.print(": \"{d}.{d}.{d}\"", .{ sem.major, sem.minor, sem.patch });
                            emitted += 1;
                        },
                        .git => |rev| switch (dep.source) {
                            .Git => |git| {
                                if (emitted > 0) try writer.writeAll(",\n");
                                try writer.writeAll("    ");
                                try std.json.Stringify.encodeJsonString(dep.name, .{}, writer);
                                try writer.writeAll(": { \"git\": ");
                                try std.json.Stringify.encodeJsonString(git.url, .{}, writer);
                                if (rev) |r| {
                                    try writer.writeAll(", \"rev\": ");
                                    try std.json.Stringify.encodeJsonString(r, .{}, writer);
                                }
                                try writer.writeAll(" }");
                                emitted += 1;
                            },
                            else => {},
                        },
                        .url => |url| {
                            if (emitted > 0) try writer.writeAll(",\n");
                            try writer.writeAll("    ");
                            try std.json.Stringify.encodeJsonString(dep.name, .{}, writer);
                            try writer.writeAll(": { \"url\": ");
                            try std.json.Stringify.encodeJsonString(url, .{}, writer);
                            try writer.writeAll(" }");
                            emitted += 1;
                        },
                    }
                }
                if (emitted > 0) try writer.writeByte('\n');
                try writer.writeAll("  }\n");
            } else {
                try writer.writeByte('\n');
            }

            try writer.writeAll("}\n");
            try file.writeStreamingAll(io_val, out.written());
        } else {
            try writer.writeAll("[package]\nname = ");
            try writeTomlBasicString(writer, self.name);
            try writer.writeAll("\nversion = ");
            try writeTomlBasicString(writer, self.version);
            try writer.writeAll("\n\n[dependencies]\n");

            for (self.dependencies.items) |dep| {
                switch (dep.version) {
                    .semantic => |sem| {
                        try writeTomlBasicString(writer, dep.name);
                        try writer.print(" = \"{d}.{d}.{d}\"\n", .{ sem.major, sem.minor, sem.patch });
                    },
                    .git => |rev| switch (dep.source) {
                        .Git => |git| {
                            try writeTomlBasicString(writer, dep.name);
                            try writer.writeAll(" = { git = ");
                            try writeTomlBasicString(writer, git.url);
                            if (rev) |r| {
                                try writer.writeAll(", rev = ");
                                try writeTomlBasicString(writer, r);
                            }
                            try writer.writeAll(" }\n");
                        },
                        else => {},
                    },
                    .url => |url| {
                        try writeTomlBasicString(writer, dep.name);
                        try writer.writeAll(" = { url = ");
                        try writeTomlBasicString(writer, url);
                        try writer.writeAll(" }\n");
                    },
                }
            }

            try file.writeStreamingAll(io_val, out.written());
        }
    }
};

/// Dependency specification
pub const Dependency = struct {
    name: []const u8,
    version: Version,
    source: DependencySource,

    pub fn deinit(self: Dependency, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        switch (self.version) {
            .semantic => {},
            .git => |rev| if (rev) |r| allocator.free(r),
            .url => |u| allocator.free(u),
        }
        switch (self.source) {
            .Registry => |r| allocator.free(r),
            .Git => |g| {
                allocator.free(g.url);
                if (g.rev) |r| allocator.free(r);
            },
            .Local => |p| allocator.free(p),
            .Url => |u| allocator.free(u),
        }
    }
};

pub const Version = union(enum) {
    semantic: SemanticVersion,
    git: ?[]const u8, // Git commit/tag/branch
    url: []const u8, // Direct URL
};

pub const SemanticVersion = struct {
    major: u32,
    minor: u32,
    patch: u32,
};

pub const DependencySource = union(enum) {
    Registry: []const u8,
    Git: struct {
        url: []const u8,
        rev: ?[]const u8,
    },
    Local: []const u8,
    Url: []const u8, // Direct HTTP/HTTPS download

    pub fn clone(self: DependencySource, allocator: std.mem.Allocator) !DependencySource {
        return switch (self) {
            .Registry => |r| .{ .Registry = try allocator.dupe(u8, r) },
            .Git => |g| blk: {
                const url_c = try allocator.dupe(u8, g.url);
                errdefer allocator.free(url_c);
                const rev_c = if (g.rev) |r| try allocator.dupe(u8, r) else null;
                break :blk .{ .Git = .{ .url = url_c, .rev = rev_c } };
            },
            .Local => |p| .{ .Local = try allocator.dupe(u8, p) },
            .Url => |u| .{ .Url = try allocator.dupe(u8, u) },
        };
    }

    pub fn deinit(self: DependencySource, allocator: std.mem.Allocator) void {
        switch (self) {
            .Registry => |r| allocator.free(r),
            .Git => |g| {
                allocator.free(g.url);
                if (g.rev) |r| allocator.free(r);
            },
            .Local => |p| allocator.free(p),
            .Url => |u| allocator.free(u),
        }
    }
};

/// Lock file (home.lock) for reproducible builds
pub const LockFile = struct {
    allocator: std.mem.Allocator,
    version: u32,
    packages: std.ArrayList(LockedPackage),

    pub fn create(allocator: std.mem.Allocator, packages: []ResolvedPackage) !*LockFile {
        const lock = try allocator.create(LockFile);
        lock.* = .{
            .allocator = allocator,
            .version = 1,
            .packages = std.ArrayList(LockedPackage).empty,
        };
        errdefer lock.deinit();

        for (packages) |pkg| {
            const name_c = try allocator.dupe(u8, pkg.name);
            errdefer allocator.free(name_c);
            const ver_c = try allocator.dupe(u8, pkg.version);
            errdefer allocator.free(ver_c);
            const cksum_c = try allocator.dupe(u8, pkg.checksum);
            errdefer allocator.free(cksum_c);
            const src_c = try pkg.source.clone(allocator);
            errdefer src_c.deinit(allocator);

            try lock.packages.append(allocator, .{
                .name = name_c,
                .version = ver_c,
                .checksum = cksum_c,
                .source = src_c,
            });
        }

        return lock;
    }

    fn stripTomlQuotes(raw: []const u8) []const u8 {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') {
            return trimmed[1 .. trimmed.len - 1];
        }
        return trimmed;
    }

    pub fn load(allocator: std.mem.Allocator, path: []const u8, io: ?Io) !*LockFile {
        const io_val = io orelse return error.IoNotInitialized;
        const cwd = Io.Dir.cwd();
        const content = try cwd.readFileAlloc(io_val, path, allocator, Io.Limit.limited(10 * 1024 * 1024));
        defer allocator.free(content);

        const lock = try allocator.create(LockFile);
        lock.* = .{
            .allocator = allocator,
            .version = 1,
            .packages = std.ArrayList(LockedPackage).empty,
        };
        errdefer lock.deinit();

        var in_pkg = false;
        var cur_name: ?[]const u8 = null;
        var cur_version: ?[]const u8 = null;
        var cur_checksum: ?[]const u8 = null;
        var cur_source_kind: ?[]const u8 = null;
        var cur_source_url: ?[]const u8 = null;
        var cur_source_rev: ?[]const u8 = null;

        const flushPkg = struct {
            fn call(
                alloc: std.mem.Allocator,
                dst: *std.ArrayList(LockedPackage),
                name_opt: *?[]const u8,
                ver_opt: *?[]const u8,
                cksum_opt: *?[]const u8,
                kind_opt: *?[]const u8,
                url_opt: *?[]const u8,
                rev_opt: *?[]const u8,
            ) !void {
                defer {
                    name_opt.* = null;
                    ver_opt.* = null;
                    cksum_opt.* = null;
                    kind_opt.* = null;
                    url_opt.* = null;
                    rev_opt.* = null;
                }
                const n = name_opt.* orelse return;
                const v = ver_opt.* orelse return;
                const c = cksum_opt.* orelse "";
                const name_c = try alloc.dupe(u8, n);
                errdefer alloc.free(name_c);
                const ver_c = try alloc.dupe(u8, v);
                errdefer alloc.free(ver_c);
                const cksum_c = try alloc.dupe(u8, c);
                errdefer alloc.free(cksum_c);
                const kind = kind_opt.* orelse "registry";
                const src_url = url_opt.* orelse PackageManager.DEFAULT_REGISTRY;
                const src: DependencySource = if (std.mem.eql(u8, kind, "git")) blk: {
                    const u = try alloc.dupe(u8, src_url);
                    errdefer alloc.free(u);
                    const r = if (rev_opt.*) |rv| try alloc.dupe(u8, rv) else null;
                    break :blk .{ .Git = .{ .url = u, .rev = r } };
                } else if (std.mem.eql(u8, kind, "url"))
                    .{ .Url = try alloc.dupe(u8, src_url) }
                else if (std.mem.eql(u8, kind, "local"))
                    .{ .Local = try alloc.dupe(u8, src_url) }
                else
                    .{ .Registry = try alloc.dupe(u8, src_url) };
                errdefer src.deinit(alloc);
                try dst.append(alloc, .{
                    .name = name_c,
                    .version = ver_c,
                    .checksum = cksum_c,
                    .source = src,
                });
            }
        }.call;

        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            if (std.mem.eql(u8, trimmed, "[[package]]")) {
                if (in_pkg) {
                    try flushPkg(allocator, &lock.packages, &cur_name, &cur_version, &cur_checksum, &cur_source_kind, &cur_source_url, &cur_source_rev);
                }
                in_pkg = true;
                continue;
            }
            const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            const key = std.mem.trim(u8, trimmed[0..eq], " \t");
            const val = stripTomlQuotes(trimmed[eq + 1 ..]);
            if (!in_pkg) {
                if (std.mem.eql(u8, key, "version")) {
                    lock.version = std.fmt.parseInt(u32, val, 10) catch 1;
                }
            } else {
                if (std.mem.eql(u8, key, "name")) cur_name = val else if (std.mem.eql(u8, key, "version")) cur_version = val else if (std.mem.eql(u8, key, "checksum")) cur_checksum = val else if (std.mem.eql(u8, key, "source_kind")) cur_source_kind = val else if (std.mem.eql(u8, key, "source_url")) cur_source_url = val else if (std.mem.eql(u8, key, "source_rev")) cur_source_rev = val;
            }
        }
        if (in_pkg) {
            try flushPkg(allocator, &lock.packages, &cur_name, &cur_version, &cur_checksum, &cur_source_kind, &cur_source_url, &cur_source_rev);
        }

        return lock;
    }

    pub fn deinit(self: *LockFile) void {
        for (self.packages.items) |pkg| {
            pkg.deinit(self.allocator);
        }
        self.packages.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn save(self: *LockFile, path: []const u8, io: ?Io) !void {
        const io_val = io orelse return error.IoNotInitialized;
        const cwd = Io.Dir.cwd();
        const file = try cwd.createFile(io_val, path, .{});
        defer file.close(io_val);

        var out: Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        const writer = &out.writer;

        try writer.print("# This file is generated by home pkg\nversion = {d}\n\n", .{self.version});

        for (self.packages.items) |pkg| {
            try writer.writeAll("[[package]]\nname = ");
            try PackageConfig.writeTomlBasicString(writer, pkg.name);
            try writer.writeAll("\nversion = ");
            try PackageConfig.writeTomlBasicString(writer, pkg.version);
            try writer.writeAll("\nchecksum = ");
            try PackageConfig.writeTomlBasicString(writer, pkg.checksum);
            switch (pkg.source) {
                .Registry => |r| {
                    try writer.writeAll("\nsource_kind = \"registry\"\nsource_url = ");
                    try PackageConfig.writeTomlBasicString(writer, r);
                },
                .Git => |g| {
                    try writer.writeAll("\nsource_kind = \"git\"\nsource_url = ");
                    try PackageConfig.writeTomlBasicString(writer, g.url);
                    if (g.rev) |r| {
                        try writer.writeAll("\nsource_rev = ");
                        try PackageConfig.writeTomlBasicString(writer, r);
                    }
                },
                .Local => |p| {
                    try writer.writeAll("\nsource_kind = \"local\"\nsource_url = ");
                    try PackageConfig.writeTomlBasicString(writer, p);
                },
                .Url => |u| {
                    try writer.writeAll("\nsource_kind = \"url\"\nsource_url = ");
                    try PackageConfig.writeTomlBasicString(writer, u);
                },
            }
            try writer.writeAll("\n\n");
        }

        try file.writeStreamingAll(io_val, out.written());
    }
};

pub const LockedPackage = struct {
    name: []const u8,
    version: []const u8,
    checksum: []const u8,
    source: DependencySource,

    pub fn deinit(self: LockedPackage, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.version);
        allocator.free(self.checksum);
        self.source.deinit(allocator);
    }
};

/// Dependency resolver
pub const DependencyResolver = struct {
    allocator: std.mem.Allocator,
    dependencies: std.ArrayList(Dependency),
    resolved: std.StringHashMap(ResolvedPackage),
    owned_strings: std.ArrayList([]u8),

    pub fn init(allocator: std.mem.Allocator) DependencyResolver {
        return .{
            .allocator = allocator,
            .dependencies = std.ArrayList(Dependency).empty,
            .resolved = std.StringHashMap(ResolvedPackage).init(allocator),
            .owned_strings = std.ArrayList([]u8).empty,
        };
    }

    pub fn deinit(self: *DependencyResolver) void {
        for (self.owned_strings.items) |s| self.allocator.free(s);
        self.owned_strings.deinit(self.allocator);
        self.dependencies.deinit(self.allocator);
        self.resolved.deinit();
    }

    pub fn addDependency(self: *DependencyResolver, dep: Dependency) !void {
        try self.dependencies.append(self.allocator, dep);
    }

    pub fn resolve(self: *DependencyResolver) ![]ResolvedPackage {
        // Resolve each dependency and derive a deterministic SHA-256 descriptor digest
        // (never a hardcoded placeholder like "abc123").
        for (self.dependencies.items) |dep| {
            const version_str: []const u8 = switch (dep.version) {
                .semantic => |sem| blk: {
                    const s = try std.fmt.allocPrint(
                        self.allocator,
                        "{d}.{d}.{d}",
                        .{ sem.major, sem.minor, sem.patch },
                    );
                    errdefer self.allocator.free(s);
                    try self.owned_strings.append(self.allocator, s);
                    break :blk s;
                },
                .git => |rev| rev orelse "HEAD",
                .url => "url-based",
            };

            var hasher = std.crypto.hash.sha2.Sha256.init(.{});
            hasher.update(dep.name);
            hasher.update("\x00");
            hasher.update(version_str);
            hasher.update("\x00");
            switch (dep.source) {
                .Registry => |r| {
                    hasher.update("registry:");
                    hasher.update(r);
                },
                .Git => |g| {
                    hasher.update("git:");
                    hasher.update(g.url);
                    if (g.rev) |r| {
                        hasher.update("#");
                        hasher.update(r);
                    }
                },
                .Local => |p| {
                    hasher.update("local:");
                    hasher.update(p);
                },
                .Url => |u| {
                    hasher.update("url:");
                    hasher.update(u);
                },
            }
            var digest: [32]u8 = undefined;
            hasher.final(&digest);
            const hex_digest = std.fmt.bytesToHex(digest, .lower);
            const checksum_str = try std.fmt.allocPrint(self.allocator, "sha256:{s}", .{hex_digest});
            errdefer self.allocator.free(checksum_str);
            try self.owned_strings.append(self.allocator, checksum_str);

            try self.resolved.put(dep.name, .{
                .name = dep.name,
                .version = version_str,
                .checksum = checksum_str,
                .source = dep.source,
            });
        }

        // Convert to slice
        var result = std.ArrayList(ResolvedPackage).empty;
        errdefer result.deinit(self.allocator);
        var iter = self.resolved.iterator();
        while (iter.next()) |entry| {
            try result.append(self.allocator, entry.value_ptr.*);
        }

        return result.toOwnedSlice(self.allocator);
    }
};

pub const ResolvedPackage = struct {
    name: []const u8,
    version: []const u8,
    checksum: []const u8,
    source: DependencySource,
};

/// Context for parallel downloads
const DownloadContext = struct {
    allocator: std.mem.Allocator,
    packages: []LockedPackage,
    pm: *PackageManager,
    current_index: usize,
    mutex: SpinMutex,
    errors: *std.ArrayList(DownloadError),
};

/// Download error info
const DownloadError = struct {
    package_name: []const u8,
    message: []const u8,
};
