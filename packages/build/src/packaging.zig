const std = @import("std");
const Allocator = std.mem.Allocator;
const cross = @import("cross_compilation.zig");
const Target = cross.Target;

/// Package format
pub const PackageFormat = enum {
    tarball, // .tar.gz
    zip, // .zip
    deb, // Debian package
    rpm, // RedHat package
    dmg, // macOS disk image
    msi, // Windows installer
    appimage, // Linux AppImage
    flatpak, // Flatpak bundle
    snap, // Snap package

    pub fn extension(self: PackageFormat) []const u8 {
        return switch (self) {
            .tarball => ".tar.gz",
            .zip => ".zip",
            .deb => ".deb",
            .rpm => ".rpm",
            .dmg => ".dmg",
            .msi => ".msi",
            .appimage => ".AppImage",
            .flatpak => ".flatpak",
            .snap => ".snap",
        };
    }

    pub fn defaultForOS(os: cross.OS) PackageFormat {
        return switch (os) {
            .linux => .tarball,
            .macos => .dmg,
            .windows => .zip,
            else => .tarball,
        };
    }
};

/// Package metadata
pub const PackageMetadata = struct {
    name: []const u8,
    version: []const u8,
    description: []const u8,
    author: []const u8,
    license: []const u8,
    homepage: ?[]const u8 = null,
    dependencies: []const []const u8 = &.{},

    pub fn format(self: PackageMetadata, allocator: Allocator) ![]const u8 {
        var buffer: std.Io.Writer.Allocating = .init(allocator);
        defer buffer.deinit();
        const writer = &buffer.writer;

        try writer.print("Name: {s}\n", .{self.name});
        try writer.print("Version: {s}\n", .{self.version});
        try writer.print("Description: {s}\n", .{self.description});
        try writer.print("Author: {s}\n", .{self.author});
        try writer.print("License: {s}\n", .{self.license});

        if (self.homepage) |homepage| {
            try writer.print("Homepage: {s}\n", .{homepage});
        }

        if (self.dependencies.len > 0) {
            try writer.writeAll("Dependencies:\n");
            for (self.dependencies) |dep| {
                try writer.print("  - {s}\n", .{dep});
            }
        }

        return buffer.toOwnedSlice();
    }
};

/// Package builder
pub const PackageBuilder = struct {
    allocator: Allocator,
    metadata: PackageMetadata,
    target: Target,
    format: PackageFormat,
    output_dir: []const u8,
    files: std.ArrayList(PackageFile),

    pub const PackageFile = struct {
        source: []const u8,
        destination: []const u8,
        mode: u32 = 0o644, // Default file permissions
    };

    pub fn init(allocator: Allocator, metadata: PackageMetadata, target: Target, format: PackageFormat) PackageBuilder {
        return .{
            .allocator = allocator,
            .metadata = metadata,
            .target = target,
            .format = format,
            .output_dir = "dist",
            .files = .empty,
        };
    }

    pub fn deinit(self: *PackageBuilder) void {
        for (self.files.items) |file| {
            self.allocator.free(file.source);
            self.allocator.free(file.destination);
        }
        self.files.deinit(self.allocator);
    }

    /// Add a file to the package
    pub fn addFile(self: *PackageBuilder, source: []const u8, destination: []const u8, mode: u32) !void {
        const owned_source = try self.allocator.dupe(u8, source);
        errdefer self.allocator.free(owned_source);
        const owned_destination = try self.allocator.dupe(u8, destination);
        errdefer self.allocator.free(owned_destination);
        try self.files.append(self.allocator, .{
            .source = owned_source,
            .destination = owned_destination,
            .mode = mode,
        });
    }

    /// Add an executable to the package
    pub fn addExecutable(self: *PackageBuilder, source: []const u8, name: []const u8) !void {
        const dest = try std.fmt.allocPrint(
            self.allocator,
            "bin/{s}{s}",
            .{ name, self.target.os.executableExtension() },
        );
        defer self.allocator.free(dest);

        try self.addFile(source, dest, 0o755);
    }

    /// Add a library to the package
    pub fn addLibrary(self: *PackageBuilder, source: []const u8, name: []const u8, is_static: bool) !void {
        const ext = if (is_static)
            self.target.os.staticLibraryExtension()
        else
            self.target.os.dynamicLibraryExtension();

        const dest = try std.fmt.allocPrint(
            self.allocator,
            "lib/{s}{s}",
            .{ name, ext },
        );
        defer self.allocator.free(dest);

        try self.addFile(source, dest, 0o644);
    }

    /// Build the package
    pub fn build(self: *PackageBuilder) ![]const u8 {
        var threaded = std.Io.Threaded.init(self.allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();

        // Ensure output directory exists
        try std.Io.Dir.cwd().createDirPath(io, self.output_dir);

        const target_str = try self.target.toString(self.allocator);
        defer self.allocator.free(target_str);

        const package_name = try std.fmt.allocPrint(
            self.allocator,
            "{s}-{s}-{s}{s}",
            .{
                self.metadata.name,
                self.metadata.version,
                target_str,
                self.format.extension(),
            },
        );
        defer self.allocator.free(package_name);

        const output_path = try std.fs.path.join(
            self.allocator,
            &.{ self.output_dir, package_name },
        );
        errdefer self.allocator.free(output_path);

        switch (self.format) {
            .tarball => try self.buildTarball(io, output_path),
            .zip => try self.buildZip(io, output_path),
            .deb => try self.buildDeb(io, output_path),
            .rpm => try self.buildRpm(io, output_path),
            .dmg => try self.buildDmg(io, output_path),
            .msi => try self.buildMsi(io, output_path),
            .appimage => try self.buildAppImage(io, output_path),
            .flatpak => try self.buildFlatpak(io, output_path),
            .snap => try self.buildSnap(io, output_path),
        }

        return output_path;
    }

    fn nowSeconds(io: std.Io) i64 {
        return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    }

    fn writeFileAll(io: std.Io, path: []const u8, content: []const u8) !void {
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, content);
    }

    fn setFileMode(io: std.Io, path: []const u8, mode: u32) void {
        if (!@hasDecl(std.Io.File.Permissions, "fromMode")) return;
        const f = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch return;
        defer f.close(io);
        f.setPermissions(io, std.Io.File.Permissions.fromMode(@intCast(mode))) catch {};
    }

    fn copyCwdFile(io: std.Io, src: []const u8, dst: []const u8) !void {
        const cwd = std.Io.Dir.cwd();
        try cwd.copyFile(src, cwd, dst, io, .{});
    }

    fn runTool(self: *PackageBuilder, io: std.Io, argv: []const []const u8, cwd_path: ?[]const u8) !std.process.RunResult {
        return std.process.run(self.allocator, io, .{
            .argv = argv,
            .cwd = if (cwd_path) |p| .{ .path = p } else .inherit,
        });
    }

    fn validatePackageIdent(value: []const u8) !void {
        if (value.len == 0) return error.InvalidPackageMetadata;
        for (value) |c| {
            const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
                (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.' or c == '+';
            if (!ok) return error.InvalidPackageMetadata;
        }
        if (std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..") or std.mem.indexOf(u8, value, "..") != null) {
            return error.InvalidPackageMetadata;
        }
    }

    fn validateSingleLineField(value: []const u8) !void {
        for (value) |c| {
            if (c == '\n' or c == '\r' or c == 0 or c == '%') return error.InvalidPackageMetadata;
        }
    }

    fn validateRelativeDest(dest: []const u8) !void {
        if (dest.len == 0 or dest[0] == '/' or dest[0] == '\\') return error.InvalidDestinationPath;
        for (dest) |c| {
            if (c == 0 or c == '\n' or c == '\r' or c == '\\' or c == '%') return error.InvalidDestinationPath;
        }
        var it = std.mem.splitScalar(u8, dest, '/');
        while (it.next()) |seg| {
            if (std.mem.eql(u8, seg, "..")) return error.InvalidDestinationPath;
        }
    }

    fn createUniqueStagingDir(self: *PackageBuilder, io: std.Io, prefix: []const u8) ![]u8 {
        try validatePackageIdent(self.metadata.name);
        var rand_bytes: [8]u8 = undefined;
        std.Io.random(io, &rand_bytes);
        const rand_val = std.mem.readInt(u64, &rand_bytes, .little);
        const temp_dir = try std.fmt.allocPrint(
            self.allocator,
            "/tmp/{s}-{s}-{d}-{x:0>16}",
            .{ prefix, self.metadata.name, nowSeconds(io), rand_val },
        );
        errdefer self.allocator.free(temp_dir);
        // Atomic createDir fails with PathAlreadyExists if an attacker pre-created a symlink
        try std.Io.Dir.cwd().createDir(io, temp_dir, .default_dir);
        return temp_dir;
    }

    fn buildTarball(self: *PackageBuilder, io: std.Io, output_path: []const u8) !void {
        const temp_dir = try self.createUniqueStagingDir(io, "home-pkg");
        defer {
            std.Io.Dir.cwd().deleteTree(io, temp_dir) catch {};
            self.allocator.free(temp_dir);
        }

        // Copy files to staging directory (validating destination against path traversal)
        for (self.files.items) |file| {
            try validateRelativeDest(file.destination);
            const dest_path = try std.fs.path.join(self.allocator, &.{ temp_dir, file.destination });
            defer self.allocator.free(dest_path);

            const dest_dir = std.fs.path.dirname(dest_path) orelse temp_dir;
            try std.Io.Dir.cwd().createDirPath(io, dest_dir);

            try copyCwdFile(io, file.source, dest_path);

            // Set permissions
            setFileMode(io, dest_path, file.mode);
        }

        // Create tarball using tar command
        const result = try self.runTool(io, &.{
            "tar",
            "-czf",
            output_path,
            "-C",
            temp_dir,
            ".",
        }, null);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);

        if (!result.term.success()) {
            return error.TarFailed;
        }
    }

    fn buildZip(self: *PackageBuilder, io: std.Io, output_path: []const u8) !void {
        const temp_dir = try self.createUniqueStagingDir(io, "home-pkg");
        defer {
            std.Io.Dir.cwd().deleteTree(io, temp_dir) catch {};
            self.allocator.free(temp_dir);
        }

        // Resolve relative output_path against caller CWD before running `zip` with cwd = temp_dir
        const abs_output = if (std.fs.path.isAbsolute(output_path))
            try self.allocator.dupe(u8, output_path)
        else blk: {
            const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", self.allocator);
            defer self.allocator.free(cwd_path);
            break :blk try std.fs.path.join(self.allocator, &.{ cwd_path, output_path });
        };
        defer self.allocator.free(abs_output);

        // Copy files
        for (self.files.items) |file| {
            try validateRelativeDest(file.destination);
            const dest_path = try std.fs.path.join(self.allocator, &.{ temp_dir, file.destination });
            defer self.allocator.free(dest_path);

            const dest_dir = std.fs.path.dirname(dest_path) orelse temp_dir;
            try std.Io.Dir.cwd().createDirPath(io, dest_dir);

            try copyCwdFile(io, file.source, dest_path);
        }

        // Create zip using resolved absolute output path
        const result = try self.runTool(io, &.{
            "zip",
            "-r",
            abs_output,
            ".",
        }, temp_dir);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);

        if (!result.term.success()) {
            return error.ZipFailed;
        }
    }

    fn buildDeb(self: *PackageBuilder, io: std.Io, output_path: []const u8) !void {
        try validatePackageIdent(self.metadata.name);
        try validatePackageIdent(self.metadata.version);
        try validateSingleLineField(self.metadata.author);
        try validateSingleLineField(self.metadata.description);

        // Create Debian package structure
        const temp_dir = try self.createUniqueStagingDir(io, "home-deb");
        defer {
            std.Io.Dir.cwd().deleteTree(io, temp_dir) catch {};
            self.allocator.free(temp_dir);
        }

        // Create DEBIAN directory
        const debian_dir = try std.fs.path.join(self.allocator, &.{ temp_dir, "DEBIAN" });
        defer self.allocator.free(debian_dir);
        try std.Io.Dir.cwd().createDirPath(io, debian_dir);

        // Create control file
        const control_path = try std.fs.path.join(self.allocator, &.{ debian_dir, "control" });
        defer self.allocator.free(control_path);

        const arch_str = switch (self.target.arch) {
            .x86_64 => "amd64",
            .aarch64 => "arm64",
            .arm => "armhf",
            else => "all",
        };

        const control_content = try std.fmt.allocPrint(
            self.allocator,
            \\Package: {s}
            \\Version: {s}
            \\Section: utils
            \\Priority: optional
            \\Architecture: {s}
            \\Maintainer: {s}
            \\Description: {s}
            \\
        ,
            .{ self.metadata.name, self.metadata.version, arch_str, self.metadata.author, self.metadata.description },
        );
        defer self.allocator.free(control_content);

        try writeFileAll(io, control_path, control_content);

        // Create usr/local/bin directory for executables
        const bin_dir = try std.fs.path.join(self.allocator, &.{ temp_dir, "usr", "local", "bin" });
        defer self.allocator.free(bin_dir);
        try std.Io.Dir.cwd().createDirPath(io, bin_dir);

        // Copy files to package structure
        for (self.files.items) |file| {
            try validateRelativeDest(file.destination);
            const dest_path = if (std.mem.startsWith(u8, file.destination, "bin/"))
                try std.fs.path.join(self.allocator, &.{ temp_dir, "usr", "local", file.destination })
            else
                try std.fs.path.join(self.allocator, &.{ temp_dir, "usr", "share", self.metadata.name, file.destination });
            defer self.allocator.free(dest_path);

            const dest_dir = std.fs.path.dirname(dest_path) orelse temp_dir;
            try std.Io.Dir.cwd().createDirPath(io, dest_dir);
            try copyCwdFile(io, file.source, dest_path);

            // Set permissions
            setFileMode(io, dest_path, file.mode);
        }

        // Build deb package using dpkg-deb
        const result = try self.runTool(io, &.{
            "dpkg-deb",
            "--build",
            "--root-owner-group",
            temp_dir,
            output_path,
        }, null);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);

        if (!result.term.success()) {
            std.debug.print("dpkg-deb error: {s}\n", .{result.stderr});
            return error.DebBuildFailed;
        }
    }

    fn buildRpm(self: *PackageBuilder, io: std.Io, output_path: []const u8) !void {
        // Validate metadata before embedding into RPM spec (blocks shell/macro injection)
        try validatePackageIdent(self.metadata.name);
        try validatePackageIdent(self.metadata.version);
        try validateSingleLineField(self.metadata.description);
        try validateSingleLineField(self.metadata.license);

        // Create RPM spec file and build
        const temp_dir = try self.createUniqueStagingDir(io, "home-rpm");
        defer {
            std.Io.Dir.cwd().deleteTree(io, temp_dir) catch {};
            self.allocator.free(temp_dir);
        }

        // Create rpmbuild directory structure
        const dirs = [_][]const u8{ "BUILD", "RPMS", "SOURCES", "SPECS", "SRPMS", "BUILDROOT" };
        for (dirs) |dir| {
            const dir_path = try std.fs.path.join(self.allocator, &.{ temp_dir, dir });
            defer self.allocator.free(dir_path);
            try std.Io.Dir.cwd().createDirPath(io, dir_path);
        }

        // Create spec file
        const spec_path = try std.fs.path.join(self.allocator, &.{ temp_dir, "SPECS", "package.spec" });
        defer self.allocator.free(spec_path);

        const arch_str = switch (self.target.arch) {
            .x86_64 => "x86_64",
            .aarch64 => "aarch64",
            .arm => "armv7hl",
            else => "noarch",
        };

        // Build file list for spec (validating every destination path)
        var file_list: std.Io.Writer.Allocating = .init(self.allocator);
        defer file_list.deinit();
        const file_list_writer = &file_list.writer;
        for (self.files.items) |file| {
            try validateRelativeDest(file.destination);
            if (std.mem.startsWith(u8, file.destination, "bin/")) {
                try file_list_writer.print("/usr/local/{s}\n", .{file.destination});
            } else {
                try file_list_writer.print("/usr/share/{s}/{s}\n", .{ self.metadata.name, file.destination });
            }
        }

        const spec_content = try std.fmt.allocPrint(
            self.allocator,
            \\Name: {s}
            \\Version: {s}
            \\Release: 1
            \\Summary: {s}
            \\License: {s}
            \\BuildArch: {s}
            \\
            \\%description
            \\{s}
            \\
            \\%install
            \\mkdir -p '%{{buildroot}}/usr/local/bin'
            \\mkdir -p '%{{buildroot}}/usr/share/{s}'
            \\
            \\%files
            \\{s}
        ,
            .{
                self.metadata.name,
                self.metadata.version,
                self.metadata.description,
                self.metadata.license,
                arch_str,
                self.metadata.description,
                self.metadata.name,
                file_list.written(),
            },
        );
        defer self.allocator.free(spec_content);

        try writeFileAll(io, spec_path, spec_content);

        // Copy source files to BUILDROOT
        const buildroot_leaf = try std.fmt.allocPrint(self.allocator, "{s}-{s}-1.{s}", .{ self.metadata.name, self.metadata.version, arch_str });
        defer self.allocator.free(buildroot_leaf);
        const buildroot = try std.fs.path.join(self.allocator, &.{ temp_dir, "BUILDROOT", buildroot_leaf });
        defer self.allocator.free(buildroot);
        try std.Io.Dir.cwd().createDirPath(io, buildroot);

        for (self.files.items) |file| {
            const dest_path = if (std.mem.startsWith(u8, file.destination, "bin/"))
                try std.fs.path.join(self.allocator, &.{ buildroot, "usr", "local", file.destination })
            else
                try std.fs.path.join(self.allocator, &.{ buildroot, "usr", "share", self.metadata.name, file.destination });
            defer self.allocator.free(dest_path);

            const dest_dir = std.fs.path.dirname(dest_path) orelse buildroot;
            try std.Io.Dir.cwd().createDirPath(io, dest_dir);
            try copyCwdFile(io, file.source, dest_path);
        }

        // Build RPM
        const topdir_def = try std.fmt.allocPrint(self.allocator, "_topdir {s}", .{temp_dir});
        defer self.allocator.free(topdir_def);
        const result = try self.runTool(io, &.{
            "rpmbuild",
            "-bb",
            "--define",
            topdir_def,
            spec_path,
        }, null);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);

        if (!result.term.success()) {
            std.debug.print("rpmbuild error: {s}\n", .{result.stderr});
            return error.RpmBuildFailed;
        }

        // Copy resulting RPM to output path
        const rpm_dir = try std.fs.path.join(self.allocator, &.{ temp_dir, "RPMS", arch_str });
        defer self.allocator.free(rpm_dir);

        var dir = try std.Io.Dir.cwd().openDir(io, rpm_dir, .{ .iterate = true });
        defer dir.close(io);

        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (std.mem.endsWith(u8, entry.name, ".rpm")) {
                const rpm_path = try std.fs.path.join(self.allocator, &.{ rpm_dir, entry.name });
                defer self.allocator.free(rpm_path);
                try copyCwdFile(io, rpm_path, output_path);
                break;
            }
        }
    }

    fn buildDmg(self: *PackageBuilder, io: std.Io, output_path: []const u8) !void {
        // Create macOS DMG disk image
        const temp_dir = try std.fmt.allocPrint(
            self.allocator,
            "/tmp/home-dmg-{s}-{d}",
            .{ self.metadata.name, nowSeconds(io) },
        );
        defer self.allocator.free(temp_dir);

        try std.Io.Dir.cwd().createDirPath(io, temp_dir);
        defer std.Io.Dir.cwd().deleteTree(io, temp_dir) catch {};

        // Create .app bundle structure
        const app_name = try std.fmt.allocPrint(self.allocator, "{s}.app", .{self.metadata.name});
        defer self.allocator.free(app_name);

        const app_dir = try std.fs.path.join(self.allocator, &.{ temp_dir, app_name });
        defer self.allocator.free(app_dir);

        const contents_dir = try std.fs.path.join(self.allocator, &.{ app_dir, "Contents" });
        defer self.allocator.free(contents_dir);

        const macos_dir = try std.fs.path.join(self.allocator, &.{ contents_dir, "MacOS" });
        defer self.allocator.free(macos_dir);

        const resources_dir = try std.fs.path.join(self.allocator, &.{ contents_dir, "Resources" });
        defer self.allocator.free(resources_dir);

        try std.Io.Dir.cwd().createDirPath(io, macos_dir);
        try std.Io.Dir.cwd().createDirPath(io, resources_dir);

        // Create Info.plist
        const plist_path = try std.fs.path.join(self.allocator, &.{ contents_dir, "Info.plist" });
        defer self.allocator.free(plist_path);

        const bundle_id = try std.fmt.allocPrint(self.allocator, "com.home.{s}", .{self.metadata.name});
        defer self.allocator.free(bundle_id);

        const plist_content = try std.fmt.allocPrint(
            self.allocator,
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            \\<plist version="1.0">
            \\<dict>
            \\    <key>CFBundleExecutable</key>
            \\    <string>{s}</string>
            \\    <key>CFBundleIdentifier</key>
            \\    <string>{s}</string>
            \\    <key>CFBundleName</key>
            \\    <string>{s}</string>
            \\    <key>CFBundlePackageType</key>
            \\    <string>APPL</string>
            \\    <key>CFBundleShortVersionString</key>
            \\    <string>{s}</string>
            \\    <key>CFBundleVersion</key>
            \\    <string>{s}</string>
            \\    <key>LSMinimumSystemVersion</key>
            \\    <string>10.13</string>
            \\    <key>NSHighResolutionCapable</key>
            \\    <true/>
            \\    <key>NSHumanReadableCopyright</key>
            \\    <string>Copyright © {s}. {s}</string>
            \\</dict>
            \\</plist>
            \\
        ,
            .{
                self.metadata.name,
                bundle_id,
                self.metadata.name,
                self.metadata.version,
                self.metadata.version,
                self.metadata.author,
                self.metadata.license,
            },
        );
        defer self.allocator.free(plist_content);

        try writeFileAll(io, plist_path, plist_content);

        // Copy files to app bundle
        for (self.files.items) |file| {
            const dest_path = if (std.mem.startsWith(u8, file.destination, "bin/"))
                try std.fs.path.join(self.allocator, &.{ macos_dir, std.fs.path.basename(file.destination) })
            else
                try std.fs.path.join(self.allocator, &.{ resources_dir, file.destination });
            defer self.allocator.free(dest_path);

            const dest_dir = std.fs.path.dirname(dest_path) orelse macos_dir;
            try std.Io.Dir.cwd().createDirPath(io, dest_dir);
            try copyCwdFile(io, file.source, dest_path);

            // Set executable permissions for binaries
            if (std.mem.startsWith(u8, file.destination, "bin/")) {
                setFileMode(io, dest_path, 0o755);
            }
        }

        // Create symlink to /Applications in DMG
        const apps_link = try std.fs.path.join(self.allocator, &.{ temp_dir, "Applications" });
        defer self.allocator.free(apps_link);

        // Use ln -s for symlink (more portable)
        const ln_res = try self.runTool(io, &.{ "ln", "-s", "/Applications", apps_link }, null);
        self.allocator.free(ln_res.stdout);
        self.allocator.free(ln_res.stderr);

        // Create DMG using hdiutil
        const result = try self.runTool(io, &.{
            "hdiutil",
            "create",
            "-volname",
            self.metadata.name,
            "-srcfolder",
            temp_dir,
            "-ov",
            "-format",
            "UDZO",
            output_path,
        }, null);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);

        if (!result.term.success()) {
            std.debug.print("hdiutil error: {s}\n", .{result.stderr});
            return error.DmgBuildFailed;
        }
    }

    fn buildMsi(self: *PackageBuilder, io: std.Io, output_path: []const u8) !void {
        // Create Windows MSI installer using WiX or native tools
        const temp_dir = try std.fmt.allocPrint(
            self.allocator,
            "/tmp/home-msi-{s}-{d}",
            .{ self.metadata.name, nowSeconds(io) },
        );
        defer self.allocator.free(temp_dir);

        try std.Io.Dir.cwd().createDirPath(io, temp_dir);
        defer std.Io.Dir.cwd().deleteTree(io, temp_dir) catch {};

        // Generate a UUID for the product (deterministic based on name+version)
        const product_uuid = try generateUuid(self.allocator, self.metadata.name, self.metadata.version);
        defer self.allocator.free(product_uuid);

        // Create WiX XML file
        const wxs_path = try std.fs.path.join(self.allocator, &.{ temp_dir, "installer.wxs" });
        defer self.allocator.free(wxs_path);

        // Build file components
        var components: std.Io.Writer.Allocating = .init(self.allocator);
        defer components.deinit();
        const components_writer = &components.writer;
        var component_refs: std.Io.Writer.Allocating = .init(self.allocator);
        defer component_refs.deinit();
        const component_refs_writer = &component_refs.writer;

        var file_idx: u32 = 0;
        for (self.files.items) |file| {
            const comp_id = try std.fmt.allocPrint(self.allocator, "Component{d}", .{file_idx});
            defer self.allocator.free(comp_id);
            const file_id = try std.fmt.allocPrint(self.allocator, "File{d}", .{file_idx});
            defer self.allocator.free(file_id);

            try components_writer.print(
                \\            <Component Id="{s}" Guid="*">
                \\              <File Id="{s}" Source="{s}" KeyPath="yes"/>
                \\            </Component>
                \\
            , .{ comp_id, file_id, file.source });

            try component_refs_writer.print(
                \\        <ComponentRef Id="{s}"/>
                \\
            , .{comp_id});

            file_idx += 1;
        }

        const wxs_content = try std.fmt.allocPrint(
            self.allocator,
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">
            \\  <Product Id="{s}" Name="{s}" Language="1033"
            \\           Version="{s}" Manufacturer="{s}"
            \\           UpgradeCode="{s}">
            \\    <Package InstallerVersion="500" Compressed="yes" InstallScope="perMachine"/>
            \\    <MajorUpgrade DowngradeErrorMessage="A newer version is installed."/>
            \\    <MediaTemplate EmbedCab="yes"/>
            \\
            \\    <Feature Id="MainFeature" Title="{s}" Level="1">
            \\{s}
            \\    </Feature>
            \\
            \\    <Directory Id="TARGETDIR" Name="SourceDir">
            \\      <Directory Id="ProgramFilesFolder">
            \\        <Directory Id="INSTALLFOLDER" Name="{s}">
            \\{s}
            \\        </Directory>
            \\      </Directory>
            \\    </Directory>
            \\  </Product>
            \\</Wix>
            \\
        ,
            .{
                product_uuid,
                self.metadata.name,
                self.metadata.version,
                self.metadata.author,
                product_uuid,
                self.metadata.name,
                component_refs.written(),
                self.metadata.name,
                components.written(),
            },
        );
        defer self.allocator.free(wxs_content);

        try writeFileAll(io, wxs_path, wxs_content);

        // Check if WiX tools are available
        const candle_result = self.runTool(io, &.{ "which", "candle" }, null) catch {
            // WiX not available, create simple zip as fallback for Windows
            std.debug.print("WiX toolset not found, creating zip package for Windows instead\n", .{});
            try self.buildZip(io, output_path);
            return;
        };
        defer self.allocator.free(candle_result.stdout);
        defer self.allocator.free(candle_result.stderr);

        if (!candle_result.term.success()) {
            std.debug.print("WiX toolset not found, creating zip package for Windows instead\n", .{});
            try self.buildZip(io, output_path);
            return;
        }

        // Compile with candle
        const wixobj_path = try std.fs.path.join(self.allocator, &.{ temp_dir, "installer.wixobj" });
        defer self.allocator.free(wixobj_path);

        const candle = try self.runTool(io, &.{ "candle", "-o", wixobj_path, wxs_path }, null);
        defer self.allocator.free(candle.stdout);
        defer self.allocator.free(candle.stderr);

        if (!candle.term.success()) {
            std.debug.print("candle error: {s}\n", .{candle.stderr});
            return error.MsiBuildFailed;
        }

        // Link with light
        const light = try self.runTool(io, &.{ "light", "-o", output_path, wixobj_path }, null);
        defer self.allocator.free(light.stdout);
        defer self.allocator.free(light.stderr);

        if (!light.term.success()) {
            std.debug.print("light error: {s}\n", .{light.stderr});
            return error.MsiBuildFailed;
        }
    }

    fn buildAppImage(self: *PackageBuilder, io: std.Io, output_path: []const u8) !void {
        // Create Linux AppImage
        const temp_dir = try std.fmt.allocPrint(
            self.allocator,
            "/tmp/home-appimage-{s}-{d}",
            .{ self.metadata.name, nowSeconds(io) },
        );
        defer self.allocator.free(temp_dir);

        try std.Io.Dir.cwd().createDirPath(io, temp_dir);
        defer std.Io.Dir.cwd().deleteTree(io, temp_dir) catch {};

        // Create AppDir structure
        const appdir = try std.fs.path.join(self.allocator, &.{ temp_dir, "AppDir" });
        defer self.allocator.free(appdir);

        const usr_bin = try std.fs.path.join(self.allocator, &.{ appdir, "usr", "bin" });
        defer self.allocator.free(usr_bin);

        const usr_share = try std.fs.path.join(self.allocator, &.{ appdir, "usr", "share", "applications" });
        defer self.allocator.free(usr_share);

        const usr_icons = try std.fs.path.join(self.allocator, &.{ appdir, "usr", "share", "icons", "hicolor", "256x256", "apps" });
        defer self.allocator.free(usr_icons);

        try std.Io.Dir.cwd().createDirPath(io, usr_bin);
        try std.Io.Dir.cwd().createDirPath(io, usr_share);
        try std.Io.Dir.cwd().createDirPath(io, usr_icons);

        // Copy files
        for (self.files.items) |file| {
            const dest_path = if (std.mem.startsWith(u8, file.destination, "bin/"))
                try std.fs.path.join(self.allocator, &.{ usr_bin, std.fs.path.basename(file.destination) })
            else
                try std.fs.path.join(self.allocator, &.{ appdir, "usr", "share", self.metadata.name, file.destination });
            defer self.allocator.free(dest_path);

            const dest_dir = std.fs.path.dirname(dest_path) orelse usr_bin;
            try std.Io.Dir.cwd().createDirPath(io, dest_dir);
            try copyCwdFile(io, file.source, dest_path);

            if (std.mem.startsWith(u8, file.destination, "bin/")) {
                setFileMode(io, dest_path, 0o755);
            }
        }

        // Create .desktop file
        const desktop_filename = try std.fmt.allocPrint(self.allocator, "{s}.desktop", .{self.metadata.name});
        defer self.allocator.free(desktop_filename);
        const desktop_path = try std.fs.path.join(self.allocator, &.{ usr_share, desktop_filename });
        defer self.allocator.free(desktop_path);

        const desktop_content = try std.fmt.allocPrint(
            self.allocator,
            \\[Desktop Entry]
            \\Type=Application
            \\Name={s}
            \\Exec={s}
            \\Icon={s}
            \\Comment={s}
            \\Categories=Utility;
            \\Terminal=false
            \\
        ,
            .{ self.metadata.name, self.metadata.name, self.metadata.name, self.metadata.description },
        );
        defer self.allocator.free(desktop_content);

        try writeFileAll(io, desktop_path, desktop_content);

        // Create AppRun script
        const apprun_path = try std.fs.path.join(self.allocator, &.{ appdir, "AppRun" });
        defer self.allocator.free(apprun_path);

        const apprun_content = try std.fmt.allocPrint(
            self.allocator,
            \\#!/bin/bash
            \\HERE="$(dirname "$(readlink -f "${{0}}")")"
            \\exec "${{HERE}}/usr/bin/{s}" "$@"
            \\
        ,
            .{self.metadata.name},
        );
        defer self.allocator.free(apprun_content);

        try writeFileAll(io, apprun_path, apprun_content);
        setFileMode(io, apprun_path, 0o755);

        // Create symlinks at AppDir root
        const desktop_link = try std.fs.path.join(self.allocator, &.{ appdir, desktop_filename });
        defer self.allocator.free(desktop_link);
        const desktop_target = try std.fmt.allocPrint(self.allocator, "usr/share/applications/{s}", .{desktop_filename});
        defer self.allocator.free(desktop_target);

        const ln_res = try self.runTool(io, &.{ "ln", "-sf", desktop_target, desktop_link }, null);
        self.allocator.free(ln_res.stdout);
        self.allocator.free(ln_res.stderr);

        // Check for appimagetool
        const tool_check = self.runTool(io, &.{ "which", "appimagetool" }, null) catch {
            std.debug.print("appimagetool not found. Install from https://appimage.github.io/\n", .{});
            std.debug.print("Creating tarball instead...\n", .{});
            try self.buildTarball(io, output_path);
            return;
        };
        defer self.allocator.free(tool_check.stdout);
        defer self.allocator.free(tool_check.stderr);

        if (!tool_check.term.success()) {
            std.debug.print("appimagetool not found, creating tarball instead\n", .{});
            try self.buildTarball(io, output_path);
            return;
        }

        // Create AppImage
        const arch_env = switch (self.target.arch) {
            .x86_64 => "ARCH=x86_64",
            .aarch64 => "ARCH=aarch64",
            else => "ARCH=x86_64",
        };

        const result = try self.runTool(io, &.{ "env", arch_env, "appimagetool", "--comp", "gzip", appdir, output_path }, null);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);

        if (!result.term.success()) {
            std.debug.print("appimagetool error: {s}\n", .{result.stderr});
            return error.AppImageBuildFailed;
        }
    }

    fn buildFlatpak(self: *PackageBuilder, io: std.Io, output_path: []const u8) !void {
        // Create Flatpak bundle
        const temp_dir = try std.fmt.allocPrint(
            self.allocator,
            "/tmp/home-flatpak-{s}-{d}",
            .{ self.metadata.name, nowSeconds(io) },
        );
        defer self.allocator.free(temp_dir);

        try std.Io.Dir.cwd().createDirPath(io, temp_dir);
        defer std.Io.Dir.cwd().deleteTree(io, temp_dir) catch {};

        const app_id = try std.fmt.allocPrint(self.allocator, "org.home.{s}", .{self.metadata.name});
        defer self.allocator.free(app_id);

        // Create manifest file
        const manifest_path = try std.fs.path.join(self.allocator, &.{ temp_dir, "manifest.yml" });
        defer self.allocator.free(manifest_path);

        const manifest_content = try std.fmt.allocPrint(
            self.allocator,
            \\app-id: {s}
            \\runtime: org.freedesktop.Platform
            \\runtime-version: '23.08'
            \\sdk: org.freedesktop.Sdk
            \\command: {s}
            \\finish-args:
            \\  - --share=ipc
            \\  - --socket=fallback-x11
            \\  - --socket=wayland
            \\  - --device=dri
            \\modules:
            \\  - name: {s}
            \\    buildsystem: simple
            \\    build-commands:
            \\      - install -D {s} /app/bin/{s}
            \\    sources:
            \\      - type: file
            \\        path: bin/{s}
            \\
        ,
            .{ app_id, self.metadata.name, self.metadata.name, self.metadata.name, self.metadata.name, self.metadata.name },
        );
        defer self.allocator.free(manifest_content);

        try writeFileAll(io, manifest_path, manifest_content);

        // Copy binary
        const bin_dir = try std.fs.path.join(self.allocator, &.{ temp_dir, "bin" });
        defer self.allocator.free(bin_dir);
        try std.Io.Dir.cwd().createDirPath(io, bin_dir);

        for (self.files.items) |file| {
            if (std.mem.startsWith(u8, file.destination, "bin/")) {
                const dest_path = try std.fs.path.join(self.allocator, &.{ bin_dir, std.fs.path.basename(file.destination) });
                defer self.allocator.free(dest_path);
                try copyCwdFile(io, file.source, dest_path);
            }
        }

        // Check for flatpak-builder
        const tool_check = self.runTool(io, &.{ "which", "flatpak-builder" }, null) catch {
            std.debug.print("flatpak-builder not found, creating tarball instead\n", .{});
            try self.buildTarball(io, output_path);
            return;
        };
        defer self.allocator.free(tool_check.stdout);
        defer self.allocator.free(tool_check.stderr);

        if (!tool_check.term.success()) {
            std.debug.print("flatpak-builder not found, creating tarball instead\n", .{});
            try self.buildTarball(io, output_path);
            return;
        }

        // Build flatpak
        const build_dir = try std.fs.path.join(self.allocator, &.{ temp_dir, "build" });
        defer self.allocator.free(build_dir);

        const build_result = try self.runTool(io, &.{
            "flatpak-builder",
            "--force-clean",
            build_dir,
            manifest_path,
        }, temp_dir);
        defer self.allocator.free(build_result.stdout);
        defer self.allocator.free(build_result.stderr);

        if (!build_result.term.success()) {
            std.debug.print("flatpak-builder error: {s}\n", .{build_result.stderr});
            return error.FlatpakBuildFailed;
        }

        // Export to bundle
        const bundle_result = try self.runTool(io, &.{
            "flatpak",
            "build-bundle",
            build_dir,
            output_path,
            app_id,
        }, null);
        defer self.allocator.free(bundle_result.stdout);
        defer self.allocator.free(bundle_result.stderr);

        if (!bundle_result.term.success()) {
            std.debug.print("flatpak bundle error: {s}\n", .{bundle_result.stderr});
            return error.FlatpakBuildFailed;
        }
    }

    fn buildSnap(self: *PackageBuilder, io: std.Io, output_path: []const u8) !void {
        // Create Snap package
        const temp_dir = try std.fmt.allocPrint(
            self.allocator,
            "/tmp/home-snap-{s}-{d}",
            .{ self.metadata.name, nowSeconds(io) },
        );
        defer self.allocator.free(temp_dir);

        try std.Io.Dir.cwd().createDirPath(io, temp_dir);
        defer std.Io.Dir.cwd().deleteTree(io, temp_dir) catch {};

        // Create snap directory
        const snap_dir = try std.fs.path.join(self.allocator, &.{ temp_dir, "snap" });
        defer self.allocator.free(snap_dir);
        try std.Io.Dir.cwd().createDirPath(io, snap_dir);

        // Create snapcraft.yaml
        const snapcraft_path = try std.fs.path.join(self.allocator, &.{ snap_dir, "snapcraft.yaml" });
        defer self.allocator.free(snapcraft_path);

        const snapcraft_content = try std.fmt.allocPrint(
            self.allocator,
            \\name: {s}
            \\version: '{s}'
            \\summary: {s}
            \\description: |
            \\  {s}
            \\grade: stable
            \\confinement: strict
            \\base: core22
            \\
            \\apps:
            \\  {s}:
            \\    command: bin/{s}
            \\    plugs:
            \\      - home
            \\      - network
            \\      - x11
            \\      - wayland
            \\      - opengl
            \\
            \\parts:
            \\  {s}:
            \\    plugin: dump
            \\    source: .
            \\    organize:
            \\      {s}: bin/{s}
            \\
        ,
            .{
                self.metadata.name,
                self.metadata.version,
                self.metadata.description,
                self.metadata.description,
                self.metadata.name,
                self.metadata.name,
                self.metadata.name,
                self.metadata.name,
                self.metadata.name,
            },
        );
        defer self.allocator.free(snapcraft_content);

        try writeFileAll(io, snapcraft_path, snapcraft_content);

        // Copy binary to temp dir
        for (self.files.items) |file| {
            if (std.mem.startsWith(u8, file.destination, "bin/")) {
                const dest_path = try std.fs.path.join(self.allocator, &.{ temp_dir, std.fs.path.basename(file.destination) });
                defer self.allocator.free(dest_path);
                try copyCwdFile(io, file.source, dest_path);
            }
        }

        // Check for snapcraft
        const tool_check = self.runTool(io, &.{ "which", "snapcraft" }, null) catch {
            std.debug.print("snapcraft not found, creating tarball instead\n", .{});
            try self.buildTarball(io, output_path);
            return;
        };
        defer self.allocator.free(tool_check.stdout);
        defer self.allocator.free(tool_check.stderr);

        if (!tool_check.term.success()) {
            std.debug.print("snapcraft not found, creating tarball instead\n", .{});
            try self.buildTarball(io, output_path);
            return;
        }

        // Build snap
        const result = try self.runTool(io, &.{ "snapcraft", "--destructive-mode" }, temp_dir);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);

        if (!result.term.success()) {
            std.debug.print("snapcraft error: {s}\n", .{result.stderr});
            return error.SnapBuildFailed;
        }

        // Find and copy the snap file
        var dir = try std.Io.Dir.cwd().openDir(io, temp_dir, .{ .iterate = true });
        defer dir.close(io);

        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (std.mem.endsWith(u8, entry.name, ".snap")) {
                const snap_path = try std.fs.path.join(self.allocator, &.{ temp_dir, entry.name });
                defer self.allocator.free(snap_path);
                try copyCwdFile(io, snap_path, output_path);
                break;
            }
        }
    }
};

/// Generate a deterministic UUID from strings
fn generateUuid(allocator: Allocator, name: []const u8, version: []const u8) ![]const u8 {
    // Create a simple hash-based UUID v5 style (deterministic)
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(name);
    hasher.update(version);
    const hash = hasher.final();

    return try std.fmt.allocPrint(
        allocator,
        "{x:0>8}-{x:0>4}-{x:0>4}-{x:0>4}-{x:0>12}",
        .{
            @as(u32, @truncate(hash >> 32)),
            @as(u16, @truncate(hash >> 16)),
            @as(u16, @truncate(hash)) | 0x5000, // Version 5
            @as(u16, @truncate(hash >> 48)) | 0x8000, // Variant
            @as(u48, @truncate(hash)),
        },
    );
}

/// Distribution manager - handles multi-target builds and packaging
pub const DistributionManager = struct {
    allocator: Allocator,
    metadata: PackageMetadata,
    targets: std.ArrayList(Target),
    formats: std.ArrayList(PackageFormat),

    pub fn init(allocator: Allocator, metadata: PackageMetadata) DistributionManager {
        return .{
            .allocator = allocator,
            .metadata = metadata,
            .targets = .empty,
            .formats = .empty,
        };
    }

    pub fn deinit(self: *DistributionManager) void {
        self.targets.deinit(self.allocator);
        self.formats.deinit(self.allocator);
    }

    /// Add target platform
    pub fn addTarget(self: *DistributionManager, target: Target) !void {
        try self.targets.append(self.allocator, target);
    }

    /// Add package format
    pub fn addFormat(self: *DistributionManager, format: PackageFormat) !void {
        try self.formats.append(self.allocator, format);
    }

    /// Build all target combinations
    pub fn buildAll(self: *DistributionManager, build_fn: *const fn (Target) anyerror![]const u8) !void {
        for (self.targets.items) |target| {
            // Build for this target
            const binary_path = try build_fn(target);
            defer self.allocator.free(binary_path);

            // Package in each requested format
            for (self.formats.items) |format| {
                var builder = PackageBuilder.init(self.allocator, self.metadata, target, format);
                defer builder.deinit();

                try builder.addExecutable(binary_path, self.metadata.name);

                const package_path = try builder.build();
                defer self.allocator.free(package_path);

                std.debug.print("Created package: {s}\n", .{package_path});
            }
        }
    }
};

test "PackageBuilder - tarball" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const metadata = PackageMetadata{
        .name = "test-app",
        .version = "1.0.0",
        .description = "Test application",
        .author = "Test Author",
        .license = "MIT",
    };

    var builder = PackageBuilder.init(
        allocator,
        metadata,
        cross.CommonTargets.linux_x86_64,
        .tarball,
    );
    defer builder.deinit();

    const formatted = try metadata.format(allocator);
    defer allocator.free(formatted);
    try testing.expect(std.mem.indexOf(u8, formatted, "Name: test-app") != null);

    try builder.addFile("zig-out/bin/home", "bin/home", 0o755);
    try testing.expectEqual(@as(usize, 1), builder.files.items.len);
    try testing.expectEqualStrings("zig-out/bin/home", builder.files.items[0].source);
    try testing.expectEqualStrings("bin/home", builder.files.items[0].destination);
    try testing.expectEqual(@as(u32, 0o755), builder.files.items[0].mode);

    var distribution = DistributionManager.init(allocator, metadata);
    defer distribution.deinit();
    try distribution.addTarget(cross.CommonTargets.linux_x86_64);
    try distribution.addFormat(.tarball);
    try testing.expectEqual(@as(usize, 1), distribution.targets.items.len);
    try testing.expectEqual(@as(usize, 1), distribution.formats.items.len);
}
