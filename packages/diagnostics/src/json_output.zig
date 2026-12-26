const std = @import("std");
const diagnostics = @import("diagnostics.zig");
const ast = @import("ast");

/// JSON diagnostic output for editor integration
pub const JsonDiagnosticWriter = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8),

    pub fn init(allocator: std.mem.Allocator) JsonDiagnosticWriter {
        return .{
            .allocator = allocator,
            .buffer = std.ArrayList(u8).init(allocator),
        };
    }

    pub fn deinit(self: *JsonDiagnosticWriter) void {
        self.buffer.deinit();
    }

    /// Write diagnostics in JSON format (LSP-compatible)
    pub fn write(self: *JsonDiagnosticWriter, diags: []diagnostics.Diagnostic, file_path: []const u8) ![]const u8 {
        const writer = self.buffer.writer();
        try writer.writeAll("{\n");
        try writer.writeAll("  \"diagnostics\": [\n");

        for (diags, 0..) |diag, i| {
            try self.writeDiagnostic(diag, file_path);
            if (i < diags.len - 1) {
                try writer.writeAll(",\n");
            } else {
                try writer.writeAll("\n");
            }
        }

        try writer.writeAll("  ]\n");
        try writer.writeAll("}\n");

        return try self.buffer.toOwnedSlice();
    }

    fn writeDiagnostic(self: *JsonDiagnosticWriter, diag: diagnostics.Diagnostic, file_path: []const u8) !void {
        const writer = self.buffer.writer();
        try writer.writeAll("    {\n");

        // Severity
        try writer.writeAll("      \"severity\": ");
        try writer.print("{d},\n", .{@intFromEnum(diag.severity)});

        // Message
        try writer.writeAll("      \"message\": ");
        try self.writeJsonString(diag.message);
        try writer.writeAll(",\n");

        // Source
        try writer.writeAll("      \"source\": \"home\",\n");

        // Location/Range (LSP positions are 0-based; SourceLocation is 1-based)
        const lsp_line = if (diag.location.line > 0) diag.location.line - 1 else 0;
        const lsp_col = if (diag.location.column > 0) diag.location.column - 1 else 0;
        try writer.writeAll("      \"range\": {\n");
        try writer.writeAll("        \"start\": {\n");
        try writer.print("          \"line\": {d},\n", .{lsp_line});
        try writer.print("          \"character\": {d}\n", .{lsp_col});
        try writer.writeAll("        },\n");
        try writer.writeAll("        \"end\": {\n");
        try writer.print("          \"line\": {d},\n", .{lsp_line});
        try writer.print("          \"character\": {d}\n", .{lsp_col + 1});
        try writer.writeAll("        }\n");
        try writer.writeAll("      }");

        // Code (if available)
        if (diag.suggestion) |suggestion| {
            try writer.writeAll(",\n");
            try writer.writeAll("      \"code\": ");
            try self.writeJsonString(suggestion);
        }

        // Related information (source line)
        if (diag.source_line) |source_line| {
            try writer.writeAll(",\n");
            try writer.writeAll("      \"relatedInformation\": [{\n");
            try writer.writeAll("        \"location\": {\n");
            try writer.writeAll("          \"uri\": ");
            try self.writeJsonString(file_path);
            try writer.writeAll(",\n");
            try writer.writeAll("          \"range\": {\n");
            try writer.writeAll("            \"start\": { \"line\": ");
            try writer.print("{d}", .{diag.location.line});
            try writer.writeAll(", \"character\": 0 },\n");
            try writer.writeAll("            \"end\": { \"line\": ");
            try writer.print("{d}", .{diag.location.line});
            try writer.writeAll(", \"character\": ");
            try writer.print("{d}", .{source_line.len});
            try writer.writeAll(" }\n");
            try writer.writeAll("          }\n");
            try writer.writeAll("        },\n");
            try writer.writeAll("        \"message\": ");
            try self.writeJsonString(source_line);
            try writer.writeAll("\n");
            try writer.writeAll("      }]");
        }

        // Code actions (suggestions)
        if (diag.suggestion) |suggestion| {
            try writer.writeAll(",\n");
            try writer.writeAll("      \"codeActions\": [{\n");
            try writer.writeAll("        \"title\": ");
            try self.writeJsonString(suggestion);
            try writer.writeAll(",\n");
            try writer.writeAll("        \"kind\": \"quickfix\"\n");
            try writer.writeAll("      }]");
        }

        try writer.writeAll("\n    }");
    }

    fn writeJsonString(self: *JsonDiagnosticWriter, s: []const u8) !void {
        const writer = self.buffer.writer();
        try writer.writeByte('"');
        for (s) |c| {
            switch (c) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                0x08 => try writer.writeAll("\\b"),
                0x0C => try writer.writeAll("\\f"),
                else => {
                    if (c < 0x20) {
                        try writer.print("\\u{x:0>4}", .{c});
                    } else {
                        try writer.writeByte(c);
                    }
                },
            }
        }
        try writer.writeByte('"');
    }
};

/// Compact JSON format (single line)
pub const CompactJsonWriter = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) CompactJsonWriter {
        return .{ .allocator = allocator };
    }

    pub fn write(self: *CompactJsonWriter, diags: []diagnostics.Diagnostic) ![]const u8 {
        var buffer = std.ArrayList(u8).init(self.allocator);
        errdefer buffer.deinit();
        var writer = buffer.writer();

        try writer.writeAll("{\"diagnostics\":[");

        for (diags, 0..) |diag, i| {
            try writer.writeAll("{");

            // Severity
            try writer.print("\"severity\":{d},", .{@intFromEnum(diag.severity)});

            // Message
            try writer.writeAll("\"message\":\"");
            try self.writeEscaped(writer, diag.message);
            try writer.writeAll("\",");

            // Location
            try writer.print("\"line\":{d},", .{diag.location.line});
            try writer.print("\"column\":{d}", .{diag.location.column});

            // Suggestion
            if (diag.suggestion) |suggestion| {
                try writer.writeAll(",\"suggestion\":\"");
                try self.writeEscaped(writer, suggestion);
                try writer.writeAll("\"");
            }

            try writer.writeAll("}");

            if (i < diags.len - 1) {
                try writer.writeAll(",");
            }
        }

        try writer.writeAll("]}");

        return buffer.toOwnedSlice();
    }

    fn writeEscaped(self: *CompactJsonWriter, writer: anytype, s: []const u8) !void {
        _ = self;
        for (s) |c| {
            switch (c) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                0x08 => try writer.writeAll("\\b"),
                0x0C => try writer.writeAll("\\f"),
                else => {
                    if (c < 0x20) {
                        try writer.print("\\u{x:0>4}", .{c});
                    } else {
                        try writer.writeByte(c);
                    }
                },
            }
        }
    }
};

/// SARIF format for static analysis tools
pub const SarifWriter = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) SarifWriter {
        return .{ .allocator = allocator };
    }

    pub fn write(self: *SarifWriter, diags: []diagnostics.Diagnostic, file_path: []const u8) ![]const u8 {
        var buffer = std.ArrayList(u8).init(self.allocator);
        errdefer buffer.deinit();
        var writer = buffer.writer();

        try writer.writeAll("{\n");
        try writer.writeAll("  \"version\": \"2.1.0\",\n");
        try writer.writeAll("  \"$schema\": \"https://json.schemastore.org/sarif-2.1.0.json\",\n");
        try writer.writeAll("  \"runs\": [{\n");
        try writer.writeAll("    \"tool\": {\n");
        try writer.writeAll("      \"driver\": {\n");
        try writer.writeAll("        \"name\": \"Home Compiler\",\n");
        try writer.writeAll("        \"version\": \"0.1.0\",\n");
        try writer.writeAll("        \"informationUri\": \"https://ion-lang.org\"\n");
        try writer.writeAll("      }\n");
        try writer.writeAll("    },\n");
        try writer.writeAll("    \"results\": [\n");

        for (diags, 0..) |diag, i| {
            try self.writeResult(writer, diag, file_path);
            if (i < diags.len - 1) {
                try writer.writeAll(",\n");
            } else {
                try writer.writeAll("\n");
            }
        }

        try writer.writeAll("    ]\n");
        try writer.writeAll("  }]\n");
        try writer.writeAll("}\n");

        return buffer.toOwnedSlice();
    }

    fn writeEscapedJson(writer: anytype, s: []const u8) !void {
        try writer.writeByte('"');
        for (s) |c| {
            switch (c) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                0x08 => try writer.writeAll("\\b"),
                0x0C => try writer.writeAll("\\f"),
                else => {
                    if (c < 0x20) {
                        try writer.print("\\u{x:0>4}", .{c});
                    } else {
                        try writer.writeByte(c);
                    }
                },
            }
        }
        try writer.writeByte('"');
    }

    fn writeResult(self: *SarifWriter, writer: anytype, diag: diagnostics.Diagnostic, file_path: []const u8) !void {
        _ = self;

        try writer.writeAll("      {\n");

        // Rule ID
        if (diag.code) |code| {
            try writer.writeAll("        \"ruleId\": ");
            try writeEscapedJson(writer, code);
            try writer.writeAll(",\n");
        }

        // Level
        try writer.writeAll("        \"level\": \"");
        try writer.writeAll(switch (diag.severity) {
            .Error => "error",
            .Warning => "warning",
            .Info => "note",
            .Hint => "note",
        });
        try writer.writeAll("\",\n");

        // Message
        try writer.writeAll("        \"message\": {\n");
        try writer.writeAll("          \"text\": ");
        try writeEscapedJson(writer, diag.message);
        try writer.writeAll("\n");
        try writer.writeAll("        },\n");

        // Locations
        try writer.writeAll("        \"locations\": [{\n");
        try writer.writeAll("          \"physicalLocation\": {\n");
        try writer.writeAll("            \"artifactLocation\": {\n");
        try writer.writeAll("              \"uri\": ");
        try writeEscapedJson(writer, file_path);
        try writer.writeAll("\n");
        try writer.writeAll("            },\n");
        try writer.writeAll("            \"region\": {\n");
        // SARIF regions are 1-based (matching SourceLocation).
        try writer.print("              \"startLine\": {d},\n", .{@max(diag.location.line, 1)});
        try writer.print("              \"startColumn\": {d}\n", .{@max(diag.location.column, 1)});
        try writer.writeAll("            }\n");
        try writer.writeAll("          }\n");
        try writer.writeAll("        }]\n");

        try writer.writeAll("      }");
    }
};

/// Diagnostic severity for JSON output (LSP-compatible)
pub const DiagnosticSeverity = enum(u8) {
    Error = 1,
    Warning = 2,
    Information = 3,
    Hint = 4,
};
