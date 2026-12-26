//! How a declaration file names a type that another file declares but this
//! file does not import: `import("./box").Plain`. Follows TypeScript 5.9.3's
//! choice of module and of module specifier.
const std = @import("std");
const ts_emit = @import("ts_emit");
const ts_program = @import("ts_program");

const hir_mod = ts_emit.hir;
const NodeId = hir_mod.NodeId;
const File = ts_program.File;
const ImportedName = ts_emit.d_ts_emit.ImportedName;

/// One per emit. Owns every name it hands out.
pub const ImportNames = struct {
    arena: std.heap.ArenaAllocator,
    program: *const ts_program.Program,
    /// Module references of each file, in source order.
    references: std.AutoHashMapUnmanaged(ts_program.FileId, []const Reference) = .empty,
    /// Every enum of the program by name, collected on first use.
    enums: ?std.StringHashMapUnmanaged(std.ArrayListUnmanaged(Target)) = null,

    const Reference = struct {
        specifier: []const u8,
        target: *const File,
    };
    /// A declaration, by its file and node.
    const Target = struct { file: *const File, node: NodeId };
    /// Files on the current chain of re-exports.
    const Active = struct { file: *const File, parent: ?*const Active };

    pub fn init(gpa: std.mem.Allocator, program: *const ts_program.Program) ImportNames {
        return .{ .arena = .init(gpa), .program = program };
    }

    pub fn deinit(self: *ImportNames) void {
        self.arena.deinit();
    }

    /// The lookup the emitter calls while it prints `file`.
    pub const View = struct {
        names: *ImportNames,
        file: *const File,
        /// Answers so far, by declaration.
        known: std.AutoHashMapUnmanaged(Target, ?ImportedName) = .empty,

        pub fn lookup(self: *View) ts_emit.d_ts_emit.ImportedNames {
            return .{ .context = self, .declaredAt = declaredAt, .enumNamed = enumNamed };
        }

        fn declaredAt(context: *anyopaque, path: []const u8, position: u32) error{OutOfMemory}!?ImportedName {
            const self: *View = @ptrCast(@alignCast(context));
            const owner = self.names.fileAt(path) orelse return null;
            return self.nameOf(.{ .file = owner, .node = declarationAt(owner, position) orelse return null });
        }

        /// An enum type carries only its name and the block that declares it,
        /// so it has a name here only if one block of the program matches.
        fn enumNamed(context: *anyopaque, name: []const u8, container: ?u32) error{OutOfMemory}!?ImportedName {
            const self: *View = @ptrCast(@alignCast(context));
            var found: ?Target = null;
            for (try self.names.enumsNamed(name)) |candidate| {
                const block = enclosingBlock(candidate.file, candidate.node);
                if (container) |expected| if (block != expected) continue;
                if (found) |other| {
                    if (other.file != candidate.file or enclosingBlock(other.file, other.node) != block) return null;
                } else found = candidate;
            }
            return self.nameOf(found orelse return null);
        }

        fn nameOf(self: *View, target: Target) error{OutOfMemory}!?ImportedName {
            if (target.file == self.file) return null;
            if (self.known.get(target)) |name| return name;
            var name = try self.names.nameFrom(self.file, target);
            if (name) |*found| found.setParameters(&target.file.compilation.?.hir, target.node);
            try self.known.put(self.names.arena.allocator(), target, name);
            return name;
        }
    };

    fn enumsNamed(self: *ImportNames, name: []const u8) error{OutOfMemory}![]const Target {
        const arena = self.arena.allocator();
        if (self.enums == null) {
            var enums: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(Target)) = .empty;
            for (self.program.files.items) |file| {
                const c = file.compilation orelse continue;
                if (file.redirect_target != null) continue;
                var node: NodeId = 1;
                while (node < c.hir.nodeCount()) : (node += 1) {
                    if (c.hir.kindOf(node) != .enum_decl) continue;
                    const entry = try enums.getOrPut(arena, declarationName(file, node) orelse continue);
                    if (!entry.found_existing) entry.value_ptr.* = .empty;
                    try entry.value_ptr.append(arena, .{ .file = file, .node = node });
                }
            }
            self.enums = enums;
        }
        return if (self.enums.?.get(name)) |list| list.items else &.{};
    }

    fn fileAt(self: *const ImportNames, path: []const u8) ?*const File {
        const id = self.program.by_path.getContext(path, self.program.file_name_context) orelse return null;
        const file = self.program.files.items[id];
        return if (file.compilation == null) null else file;
    }

    /// The name `importer` reaches `target` by, or null when it cannot: the
    /// declaration is not exported, or no specifier leads to its module.
    fn nameFrom(self: *ImportNames, importer: *const File, target: Target) error{OutOfMemory}!?ImportedName {
        const arena = self.arena.allocator();
        if (ambientModule(target)) |module| {
            return .{ .module = module, .path = try qualifiedName(arena, target) orelse return null };
        }
        if (!isModule(target.file) or isGlobalAugmentation(target)) {
            // A script declares globals, which need no import.
            return .{ .module = "", .path = try qualifiedName(arena, target) orelse return null };
        }
        if (try self.importedAs(importer, target)) |local| return .{ .module = "", .path = local, .is_local = true };
        // The declaring module first, then modules that export it again: the
        // ones this file already refers to, or else any in the program.
        var modules: std.ArrayListUnmanaged(*const File) = .empty;
        defer modules.deinit(arena);
        try modules.append(arena, target.file);
        for (try self.referencesOf(importer)) |reference| {
            if (try self.exportName(reference.target, target, null) != null) try modules.append(arena, reference.target);
        }
        if (modules.items.len == 1) for (self.program.files.items) |file| {
            if (file == importer or file == target.file or file.redirect_target != null or file.compilation == null or !isModule(file)) continue;
            if (try self.exportName(file, target, null) != null) try modules.append(arena, file);
        };
        var best: ?ImportedName = null;
        for (modules.items) |module| {
            const path = try self.exportName(module, target, null) orelse continue;
            const specifier = try self.specifierFor(importer, module) orelse continue;
            if (best) |known| if (!isBetter(specifier, known.module)) continue;
            best = .{ .module = specifier, .path = path };
        }
        return best;
    }

    /// The name `importer`'s own imports give `target`: `Plain`, or `ns.Plain`.
    fn importedAs(self: *ImportNames, importer: *const File, target: Target) error{OutOfMemory}!?[]const u8 {
        const arena = self.arena.allocator();
        const c = importer.compilation.?;
        var through_namespace: ?[]const u8 = null;
        for (statements(importer)) |node| {
            if (c.hir.kindOf(node) != .import_decl) continue;
            const imported = hir_mod.importOf(&c.hir, node);
            const from = try self.referenceTarget(importer, c.interner.get(imported.module)) orelse continue;
            const inner = try self.exportName(from, target, null) orelse continue;
            const head_len = std.mem.indexOfScalar(u8, inner, '.') orelse inner.len;
            if (std.mem.eql(u8, inner[0..head_len], "default")) {
                if (identifierText(importer, imported.default_binding)) |local| return try rename(arena, local, inner[head_len..]);
            }
            for (hir_mod.importNamed(&c.hir, node)) |spec| {
                if (c.hir.kindOf(spec) != .import_specifier) continue;
                const binding = hir_mod.importSpecifierOf(&c.hir, spec);
                if (std.mem.eql(u8, c.interner.get(binding.imported), inner[0..head_len]))
                    return try rename(arena, c.interner.get(binding.local), inner[head_len..]);
            }
            if (through_namespace == null) if (identifierText(importer, imported.namespace_binding)) |local| {
                through_namespace = try std.fmt.allocPrint(arena, "{s}.{s}", .{ local, inner });
            };
        }
        return through_namespace;
    }

    fn identifierText(file: *const File, node: NodeId) ?[]const u8 {
        const c = file.compilation.?;
        if (node == hir_mod.none_node_id or c.hir.kindOf(node) != .identifier) return null;
        return c.interner.get(hir_mod.identifierOf(&c.hir, node).name);
    }

    /// TypeScript prefers a package name to a relative path, then the shorter
    /// path, then the earlier module.
    fn isBetter(candidate: []const u8, known: []const u8) bool {
        if (isRelative(candidate) != isRelative(known)) return !isRelative(candidate);
        return directories(candidate) < directories(known);
    }

    fn directories(specifier: []const u8) usize {
        const rest = if (std.mem.startsWith(u8, specifier, "./")) specifier[2..] else specifier;
        return std.mem.count(u8, rest, "/");
    }

    fn isRelative(specifier: []const u8) bool {
        return std.mem.eql(u8, specifier, ".") or std.mem.eql(u8, specifier, "..") or
            std.mem.startsWith(u8, specifier, "./") or std.mem.startsWith(u8, specifier, "../");
    }

    fn resolveFrom(self: *const ImportNames, importer: *const File, specifier: []const u8) error{OutOfMemory}!?*const File {
        const resolution = self.program.resolver.resolve(specifier, importer.path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const file = self.fileAt(resolution.path) orelse return null;
        return if (file.redirect_target) |canonical| self.program.files.items[canonical] else file;
    }

    fn referencesOf(self: *ImportNames, file: *const File) error{OutOfMemory}![]const Reference {
        if (self.references.get(file.id)) |known| return known;
        const arena = self.arena.allocator();
        var result: std.ArrayListUnmanaged(Reference) = .empty;
        const c = file.compilation.?;
        for (statements(file)) |node| {
            const module = switch (c.hir.kindOf(node)) {
                .import_decl => hir_mod.importOf(&c.hir, node).module,
                .export_decl => hir_mod.exportOf(&c.hir, node).module,
                else => continue,
            };
            const specifier = c.interner.get(module);
            if (specifier.len == 0) continue;
            const target = try self.resolveFrom(file, specifier) orelse continue;
            try result.append(arena, .{ .specifier = specifier, .target = target });
        }
        const owned = try result.toOwnedSlice(arena);
        try self.references.put(arena, file.id, owned);
        return owned;
    }

    fn referenceTarget(self: *ImportNames, file: *const File, specifier: []const u8) error{OutOfMemory}!?*const File {
        for (try self.referencesOf(file)) |reference| {
            if (std.mem.eql(u8, reference.specifier, specifier)) return reference.target;
        }
        return null;
    }

    /// The path `module` exports `target` under, `Name`, `default` or `NS.Name`.
    fn exportName(self: *ImportNames, module: *const File, target: Target, parent: ?*const Active) error{OutOfMemory}!?[]const u8 {
        var above = parent;
        while (above) |active| : (above = active.parent) if (active.file == module) return null;
        const active: Active = .{ .file = module, .parent = parent };
        const arena = self.arena.allocator();
        const c = module.compilation orelse return null;

        if (module == target.file) {
            const path = try qualifiedName(arena, target) orelse return null;
            const head_len = std.mem.indexOfScalar(u8, path, '.') orelse path.len;
            const top = topLevel(target) orelse return null;
            if (c.hir.kindOf(top) == .export_decl) {
                return if (hir_mod.exportOf(&c.hir, top).is_default) try rename(arena, "default", path[head_len..]) else path;
            }
            if (c.is_declaration_file and !hasExportClause(module)) return path;
            return self.localExportName(module, path[0..head_len], path[head_len..]);
        }

        // Named re-exports win over `export *`.
        for (statements(module)) |node| {
            if (c.hir.kindOf(node) != .export_decl) continue;
            const exported = hir_mod.exportOf(&c.hir, node);
            const specifier = c.interner.get(exported.module);
            if (specifier.len == 0 or exported.is_namespace) continue;
            const from = try self.referenceTarget(module, specifier) orelse continue;
            const inner = try self.exportName(from, target, &active) orelse continue;
            if (try namedExport(arena, module, node, inner)) |name| return name;
        }
        // `import { X } from "m"; export { X };`
        for (statements(module)) |node| {
            if (c.hir.kindOf(node) != .import_decl) continue;
            const imported = hir_mod.importOf(&c.hir, node);
            const named = hir_mod.importNamed(&c.hir, node);
            if (named.len == 0 and imported.default_binding == hir_mod.none_node_id) continue;
            const from = try self.referenceTarget(module, c.interner.get(imported.module)) orelse continue;
            const inner = try self.exportName(from, target, &active) orelse continue;
            const head_len = std.mem.indexOfScalar(u8, inner, '.') orelse inner.len;
            if (imported.default_binding != hir_mod.none_node_id and std.mem.eql(u8, inner[0..head_len], "default") and
                c.hir.kindOf(imported.default_binding) == .identifier)
            {
                const local = c.interner.get(hir_mod.identifierOf(&c.hir, imported.default_binding).name);
                if (try self.localExportName(module, local, inner[head_len..])) |name| return name;
            }
            for (named) |spec| {
                if (c.hir.kindOf(spec) != .import_specifier) continue;
                const binding = hir_mod.importSpecifierOf(&c.hir, spec);
                if (!std.mem.eql(u8, c.interner.get(binding.imported), inner[0..head_len])) continue;
                if (try self.localExportName(module, c.interner.get(binding.local), inner[head_len..])) |name| return name;
            }
        }
        for (statements(module)) |node| {
            if (c.hir.kindOf(node) != .export_decl) continue;
            const exported = hir_mod.exportOf(&c.hir, node);
            if (!exported.is_namespace) continue;
            const from = try self.referenceTarget(module, c.interner.get(exported.module)) orelse continue;
            const inner = try self.exportName(from, target, &active) orelse continue;
            const alias = c.interner.get(exported.namespace_alias);
            if (alias.len > 0) return try std.fmt.allocPrint(arena, "{s}.{s}", .{ alias, inner });
            // `export *` leaves the default export out.
            if (!std.mem.eql(u8, inner, "default") and !std.mem.startsWith(u8, inner, "default.")) return inner;
        }
        return null;
    }

    /// The name an `export { local as Name }` or `export default local` in
    /// `module` gives to `local`, followed by `rest`.
    fn localExportName(self: *ImportNames, module: *const File, local: []const u8, rest: []const u8) error{OutOfMemory}!?[]const u8 {
        const arena = self.arena.allocator();
        const c = module.compilation.?;
        const path = try rename(arena, local, rest);
        var as_default = false;
        for (statements(module)) |node| {
            if (c.hir.kindOf(node) != .export_decl) continue;
            const exported = hir_mod.exportOf(&c.hir, node);
            if (exported.module != 0 and c.interner.get(exported.module).len > 0) continue;
            if (exported.is_default and !exported.is_export_equals and exported.decl != hir_mod.none_node_id and
                c.hir.kindOf(exported.decl) == .identifier and
                std.mem.eql(u8, c.interner.get(hir_mod.identifierOf(&c.hir, exported.decl).name), local)) as_default = true;
            if (try namedExport(arena, module, node, path)) |name| return name;
        }
        return if (as_default) try rename(arena, "default", rest) else null;
    }

    /// `inner` as the specifiers of one `export { … }` name it.
    fn namedExport(arena: std.mem.Allocator, module: *const File, node: NodeId, inner: []const u8) error{OutOfMemory}!?[]const u8 {
        const c = module.compilation.?;
        const head_len = std.mem.indexOfScalar(u8, inner, '.') orelse inner.len;
        for (hir_mod.exportNamed(&c.hir, node)) |spec| {
            if (c.hir.kindOf(spec) != .import_specifier) continue;
            const binding = hir_mod.importSpecifierOf(&c.hir, spec);
            if (!std.mem.eql(u8, c.interner.get(binding.imported), inner[0..head_len])) continue;
            const name = c.interner.get(binding.local);
            if (!isIdentifier(name)) continue;
            return try rename(arena, name, inner[head_len..]);
        }
        return null;
    }

    fn rename(arena: std.mem.Allocator, head: []const u8, rest: []const u8) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(arena, "{s}{s}", .{ head, rest });
    }

    fn isIdentifier(text: []const u8) bool {
        if (text.len == 0 or std.ascii.isDigit(text[0])) return false;
        for (text) |byte| if (byte < 0x80 and !std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '$') return false;
        return true;
    }

    // --- module specifiers ---------------------------------------------------

    /// A specifier that resolves from `importer` to `module`: the one the file
    /// already uses, or else the one TypeScript would write.
    fn specifierFor(self: *ImportNames, importer: *const File, module: *const File) error{OutOfMemory}!?[]const u8 {
        for (try self.referencesOf(importer)) |reference| {
            if (reference.target == module) return reference.specifier;
        }
        const arena = self.arena.allocator();
        var candidates: std.ArrayListUnmanaged([]const u8) = .empty;
        defer candidates.deinit(arena);
        const target = try slashes(arena, module.path);
        const marker = "/node_modules/";
        if (std.mem.lastIndexOf(u8, target, marker)) |at| {
            try appendPackageSpecifiers(arena, &candidates, target[at + marker.len ..]);
        } else {
            const directory = std.fs.path.dirname(importer.path) orelse return null;
            const path = try relativePath(arena, try slashes(arena, directory), target);
            const endings = moduleEndings(path) orelse return null;
            const with_ending = try std.fmt.allocPrint(arena, "{s}{s}", .{ endings.stem, endings.js });
            // `.mts` and `.cts` files always need their ending.
            const only_ending = !std.mem.eql(u8, endings.js, ".js");
            if (!only_ending and !try self.usesEndings(importer)) {
                try candidates.append(arena, withoutIndex(endings.stem));
                try candidates.append(arena, endings.stem);
            }
            try candidates.append(arena, with_ending);
        }
        for (candidates.items) |candidate| {
            if (try self.resolveFrom(importer, candidate) == module) return candidate;
        }
        return null;
    }

    /// Whether the file writes `./box.js` rather than `./box`.
    fn usesEndings(self: *ImportNames, file: *const File) error{OutOfMemory}!bool {
        for (try self.referencesOf(file)) |reference| {
            if (isRelative(reference.specifier) and
                (std.mem.endsWith(u8, reference.specifier, ".js") or std.mem.endsWith(u8, reference.specifier, ".jsx"))) return true;
        }
        return false;
    }

    /// `./` or `../` path from a directory to a file, both absolute.
    fn relativePath(arena: std.mem.Allocator, directory: []const u8, file: []const u8) error{OutOfMemory}![]const u8 {
        var shared: usize = 0;
        for (directory, 0..) |byte, i| {
            if (i >= file.len or file[i] != byte) break;
            if (byte == '/') shared = i + 1;
        } else if (file.len > directory.len and file[directory.len] == '/') shared = directory.len + 1;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        if (shared < directory.len) {
            for (0..std.mem.count(u8, directory[shared..], "/") + 1) |_| try out.appendSlice(arena, "../");
        } else try out.appendSlice(arena, "./");
        try out.appendSlice(arena, file[shared..]);
        return out.items;
    }

    const Endings = struct { stem: []const u8, js: []const u8 };

    fn moduleEndings(path: []const u8) ?Endings {
        const table = [_][2][]const u8{
            .{ ".d.mts", ".mjs" }, .{ ".d.cts", ".cjs" }, .{ ".d.ts", ".js" },
            .{ ".mts", ".mjs" },   .{ ".cts", ".cjs" },   .{ ".tsx", ".js" },
            .{ ".ts", ".js" },     .{ ".mjs", ".mjs" },   .{ ".cjs", ".cjs" },
            .{ ".jsx", ".js" },    .{ ".js", ".js" },
        };
        for (table) |entry| {
            if (std.mem.endsWith(u8, path, entry[0])) return .{ .stem = path[0 .. path.len - entry[0].len], .js = entry[1] };
        }
        return null;
    }

    /// `./dir/index` is written `./dir`, and `./index` is `.`.
    fn withoutIndex(stem: []const u8) []const u8 {
        return if (std.mem.endsWith(u8, stem, "/index")) stem[0 .. stem.len - "/index".len] else stem;
    }

    /// Names for a file inside a package, shortest first. The resolver decides
    /// which of them the package lets through.
    fn appendPackageSpecifiers(arena: std.mem.Allocator, out: *std.ArrayListUnmanaged([]const u8), inside: []const u8) error{OutOfMemory}!void {
        var name_len = std.mem.indexOfScalar(u8, inside, '/') orelse return;
        if (inside[0] == '@') name_len = std.mem.indexOfScalarPos(u8, inside, name_len + 1, '/') orelse return;
        var name = inside[0..name_len];
        if (std.mem.startsWith(u8, name, "@types/")) {
            name = name["@types/".len..];
            // `@types/scope__name` describes `@scope/name`.
            if (std.mem.indexOf(u8, name, "__")) |at|
                name = try std.fmt.allocPrint(arena, "@{s}/{s}", .{ name[0..at], name[at + 2 ..] });
        }
        try out.append(arena, name);
        const endings = moduleEndings(inside[name_len..]) orelse return;
        try out.append(arena, try std.fmt.allocPrint(arena, "{s}{s}", .{ name, withoutIndex(endings.stem) }));
        try out.append(arena, try std.fmt.allocPrint(arena, "{s}{s}", .{ name, endings.stem }));
        try out.append(arena, try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ name, endings.stem, endings.js }));
    }

    fn slashes(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]u8 {
        const copy = try arena.dupe(u8, path);
        std.mem.replaceScalar(u8, copy, '\\', '/');
        return copy;
    }

    // --- declarations --------------------------------------------------------

    fn statements(file: *const File) []const NodeId {
        const c = file.compilation orelse return &.{};
        if (c.root == hir_mod.none_node_id or c.hir.kindOf(c.root) != .block_stmt) return &.{};
        return hir_mod.blockStmts(&c.hir, c.root);
    }

    fn isModule(file: *const File) bool {
        const c = file.compilation.?;
        for (statements(file)) |node| switch (c.hir.kindOf(node)) {
            .import_decl, .export_decl => return true,
            else => {},
        };
        return false;
    }

    /// In a declaration file every declaration of a module is exported, unless
    /// the file lists its exports itself.
    fn hasExportClause(file: *const File) bool {
        const c = file.compilation.?;
        for (statements(file)) |node| {
            if (c.hir.kindOf(node) != .export_decl) continue;
            const exported = hir_mod.exportOf(&c.hir, node);
            if (exported.is_export_equals or exported.is_default or exported.decl == hir_mod.none_node_id) return true;
        }
        return false;
    }

    fn declarationAt(file: *const File, position: u32) ?NodeId {
        const c = file.compilation.?;
        var node: NodeId = 1;
        while (node < c.hir.nodeCount()) : (node += 1) {
            if (c.hir.spanOf(node).start == position and declarationName(file, node) != null) return node;
        }
        return null;
    }

    fn declarationName(file: *const File, node: NodeId) ?[]const u8 {
        const c = file.compilation.?;
        const name = switch (c.hir.kindOf(node)) {
            .class_decl => hir_mod.classOf(&c.hir, node).name,
            .interface_decl => hir_mod.interfaceOf(&c.hir, node).name,
            .type_alias_decl => hir_mod.typeAliasOf(&c.hir, node).name,
            .enum_decl => hir_mod.enumOf(&c.hir, node).name,
            else => return null,
        };
        if (name == hir_mod.none_node_id or c.hir.kindOf(name) != .identifier) return null;
        return c.interner.get(hir_mod.identifierOf(&c.hir, name).name);
    }

    /// The block or namespace around a declaration, as the checker counts it.
    fn enclosingBlock(file: *const File, node: NodeId) NodeId {
        const c = file.compilation.?;
        var current = c.hir.parentOf(node);
        while (current != hir_mod.none_node_id and c.hir.kindOf(current) == .export_decl) current = c.hir.parentOf(current);
        return current;
    }

    /// The statement of the file that holds a declaration.
    fn topLevel(target: Target) ?NodeId {
        const c = target.file.compilation.?;
        var current = target.node;
        while (true) {
            const parent = c.hir.parentOf(current);
            if (parent == hir_mod.none_node_id) return null;
            if (parent == c.root) return current;
            current = parent;
        }
    }

    /// `Name`, or `A.B.Name` inside exported namespaces. Null when a scope
    /// hides the declaration.
    fn qualifiedName(arena: std.mem.Allocator, target: Target) error{OutOfMemory}!?[]const u8 {
        const c = target.file.compilation.?;
        var path = declarationName(target.file, target.node) orelse return null;
        var child = target.node;
        var current = c.hir.parentOf(child);
        while (current != hir_mod.none_node_id and current != c.root) : ({
            child = current;
            current = c.hir.parentOf(current);
        }) switch (c.hir.kindOf(current)) {
            .export_decl => {},
            .block_stmt => if (c.hir.kindOf(c.hir.parentOf(current)) != .namespace_decl) return null,
            .namespace_decl => {
                const namespace = hir_mod.namespaceOf(&c.hir, current);
                if (namespace.is_string_named or isGlobalNamespace(c, current)) return path;
                const name = namespace.name;
                if (c.hir.kindOf(name) != .identifier) return null;
                if (!namespace.is_ambient and !c.is_declaration_file and c.hir.kindOf(child) != .export_decl) return null;
                path = try std.fmt.allocPrint(arena, "{s}.{s}", .{ c.interner.get(hir_mod.identifierOf(&c.hir, name).name), path });
            },
            else => return null,
        };
        return path;
    }

    /// The `declare module "name"` around a declaration.
    fn ambientModule(target: Target) ?[]const u8 {
        const c = target.file.compilation.?;
        var current = c.hir.parentOf(target.node);
        while (current != hir_mod.none_node_id) : (current = c.hir.parentOf(current)) {
            if (c.hir.kindOf(current) != .namespace_decl) continue;
            const namespace = hir_mod.namespaceOf(&c.hir, current);
            if (!namespace.is_string_named) continue;
            return switch (c.hir.kindOf(namespace.name)) {
                .literal_string => c.interner.get(hir_mod.literalStringOf(&c.hir, namespace.name).value),
                .identifier => c.interner.get(hir_mod.identifierOf(&c.hir, namespace.name).name),
                else => null,
            };
        }
        return null;
    }

    /// Whether `declare global { … }` holds the declaration.
    fn isGlobalAugmentation(target: Target) bool {
        const c = target.file.compilation.?;
        const top = topLevel(target) orelse return false;
        return c.hir.kindOf(top) == .namespace_decl and isGlobalNamespace(c, top);
    }

    fn isGlobalNamespace(c: anytype, node: NodeId) bool {
        // `global { … }` has no keyword before its name.
        const name = hir_mod.namespaceOf(&c.hir, node).name;
        return name != hir_mod.none_node_id and c.hir.spanOf(name).start == c.hir.spanOf(node).start;
    }
};
