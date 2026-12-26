const std = @import("std");
const ast = @import("ast");
const types = @import("types");

/// Serializes and deserializes compilation metadata for incremental compilation
/// Stores type information, symbol tables, and other compilation artifacts
pub const MetadataSerializer = struct {
    allocator: std.mem.Allocator,

    const MAX_STRING_LEN: u32 = 1024 * 1024;
    const MAX_COLLECTION_COUNT: u32 = 65536;

    pub const Metadata = struct {
        version: u32 = 1,
        module_name: []const u8,
        exports: []ExportedSymbol,
        imports: []ImportedSymbol,
        type_definitions: []TypeDefinition,
        function_signatures: []FunctionSignature,

        pub fn deinit(self: *Metadata, allocator: std.mem.Allocator) void {
            allocator.free(self.module_name);
            for (self.exports) |exp| {
                allocator.free(exp.name);
                allocator.free(exp.type_info);
            }
            allocator.free(self.exports);
            for (self.imports) |imp| {
                allocator.free(imp.name);
                allocator.free(imp.module);
                if (imp.alias) |a| allocator.free(a);
            }
            allocator.free(self.imports);
            for (self.type_definitions) |td| {
                allocator.free(td.name);
                for (td.fields) |f| {
                    allocator.free(f.name);
                    allocator.free(f.type_name);
                }
                allocator.free(td.fields);
            }
            allocator.free(self.type_definitions);
            for (self.function_signatures) |fs| {
                allocator.free(fs.name);
                for (fs.params) |p| {
                    allocator.free(p.name);
                    allocator.free(p.type_name);
                }
                allocator.free(fs.params);
                allocator.free(fs.return_type);
            }
            allocator.free(self.function_signatures);
        }

        pub const ExportedSymbol = struct {
            name: []const u8,
            kind: SymbolKind,
            type_info: []const u8, // Serialized type information

            pub const SymbolKind = enum {
                Function,
                Type,
                Constant,
                Variable,
            };
        };

        pub const ImportedSymbol = struct {
            name: []const u8,
            module: []const u8,
            alias: ?[]const u8 = null,
        };

        pub const TypeDefinition = struct {
            name: []const u8,
            kind: TypeKind,
            fields: []Field,

            pub const TypeKind = enum {
                Struct,
                Enum,
                Trait,
                TypeAlias,
            };

            pub const Field = struct {
                name: []const u8,
                type_name: []const u8,
                offset: usize,
            };
        };

        pub const FunctionSignature = struct {
            name: []const u8,
            params: []Param,
            return_type: []const u8,
            is_generic: bool,

            pub const Param = struct {
                name: []const u8,
                type_name: []const u8,
            };
        };
    };

    pub fn init(allocator: std.mem.Allocator) MetadataSerializer {
        return .{ .allocator = allocator };
    }

    /// Serialize metadata to binary format
    pub fn serialize(self: *MetadataSerializer, metadata: Metadata) ![]const u8 {
        var buffer = std.ArrayList(u8).init(self.allocator);
        errdefer buffer.deinit();

        const writer = buffer.writer();

        // Write version
        try writer.writeInt(u32, metadata.version, .little);

        // Write module name
        try self.writeString(writer, metadata.module_name);

        // Write exports
        try writer.writeInt(u32, @intCast(metadata.exports.len), .little);
        for (metadata.exports) |export_sym| {
            try self.writeExportedSymbol(writer, export_sym);
        }

        // Write imports
        try writer.writeInt(u32, @intCast(metadata.imports.len), .little);
        for (metadata.imports) |import_sym| {
            try self.writeImportedSymbol(writer, import_sym);
        }

        // Write type definitions
        try writer.writeInt(u32, @intCast(metadata.type_definitions.len), .little);
        for (metadata.type_definitions) |type_def| {
            try self.writeTypeDefinition(writer, type_def);
        }

        // Write function signatures
        try writer.writeInt(u32, @intCast(metadata.function_signatures.len), .little);
        for (metadata.function_signatures) |func_sig| {
            try self.writeFunctionSignature(writer, func_sig);
        }

        return buffer.toOwnedSlice();
    }

    /// Deserialize metadata from binary format
    pub fn deserialize(self: *MetadataSerializer, data: []const u8) !Metadata {
        var stream = std.io.fixedBufferStream(data);
        const reader = stream.reader();

        // Read version
        const version = try reader.readInt(u32, .little);
        if (version != 1) {
            return error.UnsupportedMetadataVersion;
        }

        // Read module name
        const module_name = try self.readString(reader);
        errdefer self.allocator.free(module_name);

        // Read exports (bounded to prevent untrusted 4 GB OOM allocations)
        const export_count = try reader.readInt(u32, .little);
        if (export_count > MAX_COLLECTION_COUNT) return error.InvalidMetadata;
        const exports = try self.allocator.alloc(Metadata.ExportedSymbol, export_count);
        var exports_init: usize = 0;
        errdefer {
            for (exports[0..exports_init]) |exp| {
                self.allocator.free(exp.name);
                self.allocator.free(exp.type_info);
            }
            self.allocator.free(exports);
        }
        for (exports) |*export_sym| {
            export_sym.* = try self.readExportedSymbol(reader);
            exports_init += 1;
        }

        // Read imports
        const import_count = try reader.readInt(u32, .little);
        if (import_count > MAX_COLLECTION_COUNT) return error.InvalidMetadata;
        const imports = try self.allocator.alloc(Metadata.ImportedSymbol, import_count);
        var imports_init: usize = 0;
        errdefer {
            for (imports[0..imports_init]) |imp| {
                self.allocator.free(imp.name);
                self.allocator.free(imp.module);
                if (imp.alias) |a| self.allocator.free(a);
            }
            self.allocator.free(imports);
        }
        for (imports) |*import_sym| {
            import_sym.* = try self.readImportedSymbol(reader);
            imports_init += 1;
        }

        // Read type definitions
        const type_def_count = try reader.readInt(u32, .little);
        if (type_def_count > MAX_COLLECTION_COUNT) return error.InvalidMetadata;
        const type_definitions = try self.allocator.alloc(Metadata.TypeDefinition, type_def_count);
        var types_init: usize = 0;
        errdefer {
            for (type_definitions[0..types_init]) |td| {
                self.allocator.free(td.name);
                for (td.fields) |f| {
                    self.allocator.free(f.name);
                    self.allocator.free(f.type_name);
                }
                self.allocator.free(td.fields);
            }
            self.allocator.free(type_definitions);
        }
        for (type_definitions) |*type_def| {
            type_def.* = try self.readTypeDefinition(reader);
            types_init += 1;
        }

        // Read function signatures
        const func_sig_count = try reader.readInt(u32, .little);
        if (func_sig_count > MAX_COLLECTION_COUNT) return error.InvalidMetadata;
        const function_signatures = try self.allocator.alloc(Metadata.FunctionSignature, func_sig_count);
        var funcs_init: usize = 0;
        errdefer {
            for (function_signatures[0..funcs_init]) |fs| {
                self.allocator.free(fs.name);
                for (fs.params) |p| {
                    self.allocator.free(p.name);
                    self.allocator.free(p.type_name);
                }
                self.allocator.free(fs.params);
                self.allocator.free(fs.return_type);
            }
            self.allocator.free(function_signatures);
        }
        for (function_signatures) |*func_sig| {
            func_sig.* = try self.readFunctionSignature(reader);
            funcs_init += 1;
        }

        return .{
            .version = version,
            .module_name = module_name,
            .exports = exports,
            .imports = imports,
            .type_definitions = type_definitions,
            .function_signatures = function_signatures,
        };
    }

    /// Extract metadata from AST
    pub fn extractFromAST(self: *MetadataSerializer, program: *ast.Program, module_name: []const u8) !Metadata {
        var exports = std.ArrayList(Metadata.ExportedSymbol).init(self.allocator);
        errdefer {
            for (exports.items) |e| {
                self.allocator.free(e.name);
                self.allocator.free(e.type_info);
            }
            exports.deinit();
        }
        var imports = std.ArrayList(Metadata.ImportedSymbol).init(self.allocator);
        errdefer {
            for (imports.items) |im| {
                self.allocator.free(im.name);
                self.allocator.free(im.module);
                if (im.alias) |a| self.allocator.free(a);
            }
            imports.deinit();
        }
        var type_definitions = std.ArrayList(Metadata.TypeDefinition).init(self.allocator);
        errdefer {
            for (type_definitions.items) |td| {
                self.allocator.free(td.name);
                for (td.fields) |f| {
                    self.allocator.free(f.name);
                    self.allocator.free(f.type_name);
                }
                self.allocator.free(td.fields);
            }
            type_definitions.deinit();
        }
        var function_signatures = std.ArrayList(Metadata.FunctionSignature).init(self.allocator);
        errdefer {
            for (function_signatures.items) |fs| {
                self.allocator.free(fs.name);
                for (fs.params) |p| {
                    self.allocator.free(p.name);
                    self.allocator.free(p.type_name);
                }
                self.allocator.free(fs.params);
                self.allocator.free(fs.return_type);
            }
            function_signatures.deinit();
        }

        // Walk AST and extract symbol information
        for (program.statements) |stmt| {
            switch (stmt) {
                .ImportDecl => |import_decl| {
                    // Build module path from segments
                    var module_path = std.ArrayList(u8).init(self.allocator);
                    defer module_path.deinit();

                    for (import_decl.path, 0..) |segment, i| {
                        if (i > 0) try module_path.appendSlice("::");
                        try module_path.appendSlice(segment);
                    }

                    const module_str = try module_path.toOwnedSlice();

                    // If specific imports listed, add each one
                    if (import_decl.imports) |import_list| {
                        defer self.allocator.free(module_str);
                        for (import_list) |import_name| {
                            const name_dup = try self.allocator.dupe(u8, import_name);
                            errdefer self.allocator.free(name_dup);
                            const mod_dup = try self.allocator.dupe(u8, module_str);
                            errdefer self.allocator.free(mod_dup);
                            const alias_dup = if (import_decl.alias) |a| try self.allocator.dupe(u8, a) else null;
                            errdefer if (alias_dup) |a| self.allocator.free(a);
                            try imports.append(.{
                                .name = name_dup,
                                .module = mod_dup,
                                .alias = alias_dup,
                            });
                        }
                    } else {
                        errdefer self.allocator.free(module_str);
                        // Wildcard import - guard against empty path before indexing
                        const name = if (import_decl.alias) |a|
                            a
                        else if (import_decl.path.len > 0)
                            import_decl.path[import_decl.path.len - 1]
                        else
                            "";
                        const name_dup = try self.allocator.dupe(u8, name);
                        errdefer self.allocator.free(name_dup);
                        const alias_dup = if (import_decl.alias) |a| try self.allocator.dupe(u8, a) else null;
                        errdefer if (alias_dup) |a| self.allocator.free(a);
                        try imports.append(.{
                            .name = name_dup,
                            .module = module_str,
                            .alias = alias_dup,
                        });
                    }
                },
                .FunctionDecl => |func_decl| {
                    if (func_decl.is_public) {
                        try exports.append(.{
                            .name = try self.allocator.dupe(u8, func_decl.name),
                            .kind = .Function,
                            .type_info = try self.allocator.dupe(u8, "function"),
                        });
                    }

                    var params = try self.allocator.alloc(Metadata.FunctionSignature.Param, func_decl.params.len);
                    for (func_decl.params, 0..) |param, i| {
                        params[i] = .{
                            .name = try self.allocator.dupe(u8, param.name),
                            .type_name = try self.allocator.dupe(u8, param.type_name),
                        };
                    }

                    try function_signatures.append(.{
                        .name = try self.allocator.dupe(u8, func_decl.name),
                        .params = params,
                        .return_type = if (func_decl.return_type) |ret| try self.allocator.dupe(u8, ret) else try self.allocator.dupe(u8, "void"),
                        .is_generic = func_decl.generic_params.len > 0,
                    });
                },
                .StructDecl => |struct_decl| {
                    if (struct_decl.is_public) {
                        try exports.append(.{
                            .name = try self.allocator.dupe(u8, struct_decl.name),
                            .kind = .Type,
                            .type_info = try self.allocator.dupe(u8, "struct"),
                        });
                    }

                    var fields = try self.allocator.alloc(Metadata.TypeDefinition.Field, struct_decl.fields.len);
                    for (struct_decl.fields, 0..) |field, i| {
                        fields[i] = .{
                            .name = try self.allocator.dupe(u8, field.name),
                            .type_name = try self.allocator.dupe(u8, field.type_name),
                            .offset = i,
                        };
                    }

                    try type_definitions.append(.{
                        .name = try self.allocator.dupe(u8, struct_decl.name),
                        .kind = .Struct,
                        .fields = fields,
                    });
                },
                else => {},
            }
        }

        return .{
            .module_name = try self.allocator.dupe(u8, module_name),
            .exports = try exports.toOwnedSlice(),
            .imports = try imports.toOwnedSlice(),
            .type_definitions = try type_definitions.toOwnedSlice(),
            .function_signatures = try function_signatures.toOwnedSlice(),
        };
    }

    // Helper methods for writing

    fn writeString(self: *MetadataSerializer, writer: anytype, str: []const u8) !void {
        _ = self;
        try writer.writeInt(u32, @intCast(str.len), .little);
        try writer.writeAll(str);
    }

    fn writeExportedSymbol(self: *MetadataSerializer, writer: anytype, symbol: Metadata.ExportedSymbol) !void {
        try self.writeString(writer, symbol.name);
        try writer.writeInt(u8, @intFromEnum(symbol.kind), .little);
        try self.writeString(writer, symbol.type_info);
    }

    fn writeImportedSymbol(self: *MetadataSerializer, writer: anytype, symbol: Metadata.ImportedSymbol) !void {
        try self.writeString(writer, symbol.name);
        try self.writeString(writer, symbol.module);
        if (symbol.alias) |alias| {
            try writer.writeInt(u8, 1, .little);
            try self.writeString(writer, alias);
        } else {
            try writer.writeInt(u8, 0, .little);
        }
    }

    fn writeTypeDefinition(self: *MetadataSerializer, writer: anytype, type_def: Metadata.TypeDefinition) !void {
        try self.writeString(writer, type_def.name);
        try writer.writeInt(u8, @intFromEnum(type_def.kind), .little);
        try writer.writeInt(u32, @intCast(type_def.fields.len), .little);
        for (type_def.fields) |field| {
            try self.writeString(writer, field.name);
            try self.writeString(writer, field.type_name);
            try writer.writeInt(u64, @intCast(field.offset), .little);
        }
    }

    fn writeFunctionSignature(self: *MetadataSerializer, writer: anytype, func_sig: Metadata.FunctionSignature) !void {
        try self.writeString(writer, func_sig.name);
        try writer.writeInt(u32, @intCast(func_sig.params.len), .little);
        for (func_sig.params) |param| {
            try self.writeString(writer, param.name);
            try self.writeString(writer, param.type_name);
        }
        try self.writeString(writer, func_sig.return_type);
        try writer.writeInt(u8, if (func_sig.is_generic) 1 else 0, .little);
    }

    // Helper methods for reading

    fn readString(self: *MetadataSerializer, reader: anytype) ![]const u8 {
        const len = try reader.readInt(u32, .little);
        if (len > MAX_STRING_LEN) return error.InvalidMetadata;
        const str = try self.allocator.alloc(u8, len);
        errdefer self.allocator.free(str);
        try reader.readNoEof(str);
        return str;
    }

    fn readExportedSymbol(self: *MetadataSerializer, reader: anytype) !Metadata.ExportedSymbol {
        const name = try self.readString(reader);
        errdefer self.allocator.free(name);
        const kind_int = try reader.readInt(u8, .little);
        const kind = std.meta.intToEnum(Metadata.ExportedSymbol.SymbolKind, kind_int) catch return error.InvalidMetadata;
        const type_info = try self.readString(reader);

        return .{
            .name = name,
            .kind = kind,
            .type_info = type_info,
        };
    }

    fn readImportedSymbol(self: *MetadataSerializer, reader: anytype) !Metadata.ImportedSymbol {
        const name = try self.readString(reader);
        errdefer self.allocator.free(name);
        const module = try self.readString(reader);
        errdefer self.allocator.free(module);
        const has_alias = try reader.readInt(u8, .little);
        const alias = if (has_alias == 1) try self.readString(reader) else null;

        return .{
            .name = name,
            .module = module,
            .alias = alias,
        };
    }

    fn readTypeDefinition(self: *MetadataSerializer, reader: anytype) !Metadata.TypeDefinition {
        const name = try self.readString(reader);
        errdefer self.allocator.free(name);
        const kind_int = try reader.readInt(u8, .little);
        const kind = std.meta.intToEnum(Metadata.TypeDefinition.TypeKind, kind_int) catch return error.InvalidMetadata;
        const field_count = try reader.readInt(u32, .little);
        if (field_count > MAX_COLLECTION_COUNT) return error.InvalidMetadata;

        const fields = try self.allocator.alloc(Metadata.TypeDefinition.Field, field_count);
        var fields_init: usize = 0;
        errdefer {
            for (fields[0..fields_init]) |f| {
                self.allocator.free(f.name);
                self.allocator.free(f.type_name);
            }
            self.allocator.free(fields);
        }
        for (fields) |*field| {
            field.name = try self.readString(reader);
            errdefer self.allocator.free(field.name);
            field.type_name = try self.readString(reader);
            errdefer self.allocator.free(field.type_name);
            const offset_u64 = try reader.readInt(u64, .little);
            field.offset = std.math.cast(@TypeOf(field.offset), offset_u64) orelse return error.OffsetTooLarge;
            fields_init += 1;
        }

        return .{
            .name = name,
            .kind = kind,
            .fields = fields,
        };
    }

    fn readFunctionSignature(self: *MetadataSerializer, reader: anytype) !Metadata.FunctionSignature {
        const name = try self.readString(reader);
        errdefer self.allocator.free(name);
        const param_count = try reader.readInt(u32, .little);
        if (param_count > MAX_COLLECTION_COUNT) return error.InvalidMetadata;

        const params = try self.allocator.alloc(Metadata.FunctionSignature.Param, param_count);
        var params_init: usize = 0;
        errdefer {
            for (params[0..params_init]) |p| {
                self.allocator.free(p.name);
                self.allocator.free(p.type_name);
            }
            self.allocator.free(params);
        }
        for (params) |*param| {
            param.name = try self.readString(reader);
            errdefer self.allocator.free(param.name);
            param.type_name = try self.readString(reader);
            params_init += 1;
        }

        const return_type = try self.readString(reader);
        errdefer self.allocator.free(return_type);
        const is_generic = (try reader.readInt(u8, .little)) == 1;

        return .{
            .name = name,
            .params = params,
            .return_type = return_type,
            .is_generic = is_generic,
        };
    }
};
