const std = @import("std");
const ast = @import("ast");
const lexer_mod = @import("lexer");
const parser_mod = @import("parser");

/// Maximum size of a module file in bytes (10 MB)
/// This prevents loading extremely large files that could exhaust memory
const MAX_MODULE_SIZE = 10 * 1024 * 1024;

/// Module represents a compiled Home module
pub const Module = struct {
    name: []const u8,
    file_path: []const u8,
    /// Owned source backing token and AST name slices for the module lifetime.
    source: []const u8,
    program: *ast.Program,
    exports: std.StringHashMap(Export),
    allocator: std.mem.Allocator,

    pub const Export = struct {
        name: []const u8,
        kind: ExportKind,
    };

    pub const ExportKind = enum {
        Function,
        Type,
        Constant,
        Variable,
    };

    pub fn init(allocator: std.mem.Allocator, name: []const u8, file_path: []const u8, source: []const u8, program: *ast.Program) Module {
        return .{
            .name = name,
            .file_path = file_path,
            .source = source,
            .program = program,
            .exports = std.StringHashMap(Export).init(allocator),
            .allocator = allocator,
        };
    }

    fn deinitExports(self: *Module) void {
        var it = self.exports.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.exports.deinit();
    }

    pub fn deinit(self: *Module) void {
        self.deinitExports();
        self.program.deinit(self.allocator);
        self.allocator.free(self.source);
        self.allocator.free(self.file_path);
        self.allocator.free(self.name);
    }

    pub fn addExport(self: *Module, name: []const u8, kind: ExportKind) !void {
        // Replacing an existing export must free the old key — otherwise
        // `put` keeps the old key and leaks the new dupe.
        if (self.exports.fetchRemove(name)) |old| {
            self.allocator.free(old.key);
        }
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        try self.exports.put(name_copy, .{ .name = name_copy, .kind = kind });
    }
};

/// Module loader and resolver
pub const ModuleLoader = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Request-name aliases do not own modules. This preserves repeat-load
    /// behavior even if the file is removed after the first successful load.
    bare_names: std.StringHashMap(*Module),
    /// A relative request is scoped to its canonical importing module. These
    /// aliases do not own the modules they point to.
    relative_names: std.StringHashMap(*Module),
    /// Canonical paths own each distinct module exactly once.
    modules: std.StringHashMap(*Module),
    search_paths: std.ArrayList([]const u8),

    pub fn init(allocator: std.mem.Allocator, io: std.Io) ModuleLoader {
        return .{
            .allocator = allocator,
            .io = io,
            .bare_names = std.StringHashMap(*Module).init(allocator),
            .relative_names = std.StringHashMap(*Module).init(allocator),
            .modules = std.StringHashMap(*Module).init(allocator),
            .search_paths = std.ArrayList([]const u8).empty,
        };
    }

    pub fn deinit(self: *ModuleLoader) void {
        var names = self.bare_names.iterator();
        while (names.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.bare_names.deinit();

        var relative_names = self.relative_names.iterator();
        while (relative_names.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.relative_names.deinit();

        var it = self.modules.iterator();
        while (it.next()) |entry| {
            // The canonical cache key borrows Module.file_path. Each module
            // owns that path and is destroyed exactly once by this map.
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.modules.deinit();

        for (self.search_paths.items) |path| {
            self.allocator.free(path);
        }
        self.search_paths.deinit(self.allocator);
    }

    pub fn addSearchPath(self: *ModuleLoader, path: []const u8) !void {
        const path_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_copy);
        try self.search_paths.append(self.allocator, path_copy);
    }

    pub fn loadModule(self: *ModuleLoader, module_name: []const u8) !*Module {
        if (self.bare_names.get(module_name)) |module| return module;
        const file_path = try self.findModuleFile(module_name);
        defer self.allocator.free(file_path);
        const name_copy = try self.allocator.dupe(u8, module_name);
        errdefer self.allocator.free(name_copy);
        // Reserve before parsing: once a newly parsed module enters the
        // canonical owner map, publishing its request alias cannot fail.
        try self.bare_names.ensureUnusedCapacity(1);
        const module = try self.loadResolvedFile(module_name, file_path);
        self.bare_names.putAssumeCapacityNoClobber(name_copy, module);
        return module;
    }

    fn loadResolvedFile(self: *ModuleLoader, module_name: []const u8, file_path: []const u8) !*Module {
        // Resolve aliases and repeated imports to the same owned program.
        if (self.modules.get(file_path)) |module| return module;

        // Retain source: AST names may borrow slices from lexer tokens.
        // readFileAlloc rejects a length that reaches its limit, so include
        // one extra byte to admit a file of exactly MAX_MODULE_SIZE bytes.
        const source = try std.Io.Dir.cwd().readFileAlloc(self.io, file_path, self.allocator, .limited(MAX_MODULE_SIZE + 1));
        errdefer self.allocator.free(source);

        // Tokenize and parse
        var lex = lexer_mod.Lexer.init(self.allocator, source);
        var tokens = try lex.tokenize();
        defer tokens.deinit(self.allocator);

        var par = try parser_mod.Parser.init(self.allocator, tokens.items);
        defer par.deinit();
        const program = try par.parse();
        errdefer program.deinit(self.allocator);
        if (par.errors.items.len != 0) return error.ModuleParseFailed;

        // Dupe the name and path so Module owns them independently of the
        // file_path/module_name arguments (both of which are owned by the
        // caller / freed by defer above).
        const owned_name = try self.allocator.dupe(u8, module_name);
        errdefer self.allocator.free(owned_name);
        const owned_path = try self.allocator.dupe(u8, file_path);
        errdefer self.allocator.free(owned_path);

        // Create module
        const module = try self.allocator.create(Module);
        errdefer self.allocator.destroy(module);
        module.* = Module.init(self.allocator, owned_name, owned_path, source, program);
        errdefer module.deinitExports();

        // Export declaration ownership comes from the parser's visibility
        // flags, never from the presence of a top-level name alone.
        for (program.statements) |stmt| {
            switch (stmt) {
                .FnDecl => |decl| if (decl.is_public) try module.addExport(decl.name, .Function),
                .LetDecl => |decl| if (decl.is_public) try module.addExport(decl.name, if (decl.is_mutable) .Variable else .Constant),
                .StructDecl => |decl| if (decl.is_public) try module.addExport(decl.name, .Type),
                .EnumDecl => |decl| if (decl.is_public) try module.addExport(decl.name, .Type),
                .UnionDecl => |decl| if (decl.is_public) try module.addExport(decl.name, .Type),
                .TypeAliasDecl => |decl| if (decl.is_public) try module.addExport(decl.name, .Type),
                .TraitDecl => |decl| if (decl.is_public) try module.addExport(decl.name, .Type),
                else => {},
            }
        }

        // The canonical path is owned by Module and borrowed by the map.
        // No alias gets a second ownership entry (or a second deinit).
        try self.modules.put(module.file_path, module);

        return module;
    }

    fn hasExplicitHomeExtension(path: []const u8) bool {
        const ext = std.fs.path.extension(path);
        return std.mem.eql(u8, ext, ".home") or std.mem.eql(u8, ext, ".hm");
    }

    fn probeModulePath(self: *ModuleLoader, base_path: []const u8) !?[]const u8 {
        if (base_path.len == 0) return null;
        const cwd = std.Io.Dir.cwd();
        if (hasExplicitHomeExtension(base_path)) {
            if (try self.openCandidate(cwd, base_path)) |file| {
                file.close(self.io);
                return try self.canonicalFilePath(base_path);
            }
            return null;
        }
        // Probe exact path (e.g., dotted file name), then `.home`, `.hm`,
        // `index.home`, and `index.hm` so imports like `./config.prod` work.
        const suffixes = [_][]const u8{ "", ".home", ".hm", "/index.home", "/index.hm" };
        for (suffixes) |suffix| {
            const candidate = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ base_path, suffix });
            defer self.allocator.free(candidate);
            if (try self.openCandidate(cwd, candidate)) |file| {
                file.close(self.io);
                return try self.canonicalFilePath(candidate);
            }
        }
        return null;
    }

    fn findModuleFile(self: *ModuleLoader, module_name: []const u8) ![]const u8 {
        if (try self.probeModulePath(module_name)) |resolved| {
            return resolved;
        }

        // Try search paths
        for (self.search_paths.items) |search_path| {
            const base = try std.fs.path.join(self.allocator, &[_][]const u8{ search_path, module_name });
            defer self.allocator.free(base);
            if (try self.probeModulePath(base)) |resolved| {
                return resolved;
            }
        }

        return error.ModuleNotFound;
    }

    fn openCandidate(self: *ModuleLoader, dir: std.Io.Dir, path: []const u8) !?std.Io.File {
        return dir.openFile(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.IsDir => null,
            else => |other| return other,
        };
    }

    fn canonicalFilePath(self: *ModuleLoader, path: []const u8) ![]u8 {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try std.Io.Dir.cwd().realPathFile(self.io, path, &buffer);
        return self.allocator.dupe(u8, buffer[0..len]);
    }

    pub fn resolveImport(self: *ModuleLoader, from_module: []const u8, import_name: []const u8) !*Module {
        // Bare names keep the cwd/search-path lookup order. Relative names
        // require the canonical path of an already loaded importing module.
        if (!isRelativeImport(import_name)) return self.loadModule(import_name);
        const importer = self.modules.get(from_module) orelse return error.ImportingModuleNotLoaded;
        // Canonical paths cannot contain NUL, so the separator makes this
        // unambiguous even when two importers use the same relative spelling.
        const request_key = try std.fmt.allocPrint(self.allocator, "{s}\x00{s}", .{ importer.file_path, import_name });
        errdefer self.allocator.free(request_key);
        if (self.relative_names.get(request_key)) |module| {
            self.allocator.free(request_key);
            return module;
        }
        // Reserve before loading: a newly parsed module may already be in the
        // canonical owner map when its request alias is published.
        try self.relative_names.ensureUnusedCapacity(1);
        const parent = std.fs.path.dirname(importer.file_path) orelse unreachable;
        const base = try std.fs.path.join(self.allocator, &.{ parent, import_name });
        defer self.allocator.free(base);
        if (try self.probeModulePath(base)) |canonical| {
            defer self.allocator.free(canonical);
            const module = try self.loadResolvedFile(import_name, canonical);
            self.relative_names.putAssumeCapacityNoClobber(request_key, module);
            return module;
        }
        return error.ModuleNotFound;
    }

    fn isRelativeImport(import_name: []const u8) bool {
        return std.mem.eql(u8, import_name, ".") or
            std.mem.eql(u8, import_name, "..") or
            (import_name.len >= 2 and import_name[0] == '.' and std.fs.path.isSep(import_name[1])) or
            (import_name.len >= 3 and import_name[0] == '.' and import_name[1] == '.' and std.fs.path.isSep(import_name[2]));
    }
};
