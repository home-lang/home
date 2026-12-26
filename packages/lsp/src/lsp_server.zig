const std = @import("std");
const ast = @import("../ast/ast.zig");
const lexer = @import("../lexer/lexer.zig");
const parser = @import("../parser/parser.zig");
const types = @import("../types/type_system.zig");
const diagnostics = @import("../diagnostics/diagnostics.zig");

/// LSP protocol version
pub const LSP_VERSION = "3.17";

/// Language Server Protocol server
pub const LSPServer = struct {
    allocator: std.mem.Allocator,
    workspace: Workspace,
    capabilities: ServerCapabilities,
    running: bool,
    stdin: std.fs.File,
    stdout: std.fs.File,

    pub fn init(allocator: std.mem.Allocator) !LSPServer {
        return .{
            .allocator = allocator,
            .workspace = Workspace.init(allocator),
            .capabilities = ServerCapabilities.full(),
            .running = false,
            .stdin = std.io.getStdIn(),
            .stdout = std.io.getStdOut(),
        };
    }

    pub fn deinit(self: *LSPServer) void {
        self.workspace.deinit();
    }

    /// Start the LSP server
    pub fn run(self: *LSPServer) !void {
        self.running = true;

        const reader = self.stdin.reader();
        const writer = self.stdout.writer();

        while (self.running) {
            // Read LSP message (Content-Length header + JSON body)
            const message = self.readMessage(reader) catch |err| {
                if (err == error.EndOfStream) break;
                const parse_err = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Malformed LSP frame\"}}";
                self.sendMessage(writer, parse_err) catch {};
                continue;
            } orelse break;
            defer self.allocator.free(message);

            // Parse JSON-RPC message without terminating the server on invalid payloads
            const request = self.parseRequest(message) catch {
                const req_err = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid JSON-RPC request\"}}";
                self.sendMessage(writer, req_err) catch {};
                continue;
            };
            defer self.allocator.free(request.method);
            defer if (request.params) |p| self.allocator.free(p);

            // Handle request and send response
            const response = self.handleRequest(request) catch {
                const int_err = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Internal LSP error\"}}";
                self.sendMessage(writer, int_err) catch {};
                continue;
            };
            defer if (response) |r| self.allocator.free(r);

            if (response) |r| {
                try self.sendMessage(writer, r);
            }
        }
    }

    /// Read an LSP message
    fn readMessage(self: *LSPServer, reader: anytype) !?[]const u8 {
        var content_length: usize = 0;

        // Read headers with generous line cap
        var header_buf: [8192]u8 = undefined;
        while (true) {
            const line = reader.readUntilDelimiter(&header_buf, '\n') catch |err| {
                if (err == error.EndOfStream) return null;
                if (err == error.StreamTooLong) {
                    // Drain remainder of overlong header line to stay framed
                    reader.skipUntilDelimiterOrEof('\n') catch {};
                }
                return err;
            };

            // Remove \r if present
            const trimmed = std.mem.trimRight(u8, line, "\r");

            // Empty line indicates end of headers
            if (trimmed.len == 0) break;

            // Parse Content-Length header (case-insensitive, bounded)
            if (std.mem.indexOfScalar(u8, trimmed, ':')) |colon| {
                const name = std.mem.trim(u8, trimmed[0..colon], " \t");
                if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                    const length_str = std.mem.trim(u8, trimmed[colon + 1 ..], " \t");
                    content_length = try std.fmt.parseInt(usize, length_str, 10);
                }
            }
        }

        const max_lsp_message_bytes: usize = 16 * 1024 * 1024;
        if (content_length == 0 or content_length > max_lsp_message_bytes) return error.InvalidMessage;

        // Read content
        const content = try self.allocator.alloc(u8, content_length);
        errdefer self.allocator.free(content);

        try reader.readNoEof(content);

        return content;
    }

    /// Send an LSP message
    fn sendMessage(self: *LSPServer, writer: anytype, content: []const u8) !void {
        _ = self;
        try writer.print("Content-Length: {d}\r\n\r\n{s}", .{ content.len, content });
    }

    /// Parse JSON-RPC request
    fn parseRequest(self: *LSPServer, message: []const u8) !LSPRequest {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, message, .{}) catch {
            return error.InvalidMessage;
        };
        defer parsed.deinit();

        if (parsed.value != .object) return error.InvalidMessage;
        const obj = parsed.value.object;

        const id: i64 = if (obj.get("id")) |id_val| switch (id_val) {
            .integer => |n| n,
            else => 0,
        } else 0;

        const method_val = obj.get("method") orelse return error.InvalidMessage;
        if (method_val != .string) return error.InvalidMessage;
        const method_copy = try self.allocator.dupe(u8, method_val.string);
        errdefer self.allocator.free(method_copy);

        // Preserve raw message so notification handlers can parse `params` fields directly
        const raw_params = try self.allocator.dupe(u8, message);

        return LSPRequest{
            .id = id,
            .method = method_copy,
            .params = raw_params,
        };
    }

    /// Handle incoming LSP request
    fn handleRequest(self: *LSPServer, request: LSPRequest) !?[]const u8 {
        if (std.mem.eql(u8, request.method, "initialize")) {
            return try self.handleInitialize(request);
        } else if (std.mem.eql(u8, request.method, "textDocument/didOpen")) {
            try self.handleDidOpen(request);
            return null;
        } else if (std.mem.eql(u8, request.method, "textDocument/didChange")) {
            try self.handleDidChange(request);
            return null;
        } else if (std.mem.eql(u8, request.method, "textDocument/completion")) {
            return try self.handleCompletion(request);
        } else if (std.mem.eql(u8, request.method, "textDocument/hover")) {
            return try self.handleHover(request);
        } else if (std.mem.eql(u8, request.method, "textDocument/definition")) {
            return try self.handleDefinition(request);
        } else if (std.mem.eql(u8, request.method, "textDocument/references")) {
            return try self.handleReferences(request);
        } else if (std.mem.eql(u8, request.method, "textDocument/formatting")) {
            return try self.handleFormatting(request);
        } else if (std.mem.eql(u8, request.method, "shutdown")) {
            return try self.handleShutdown(request);
        } else if (std.mem.eql(u8, request.method, "exit")) {
            self.running = false;
            return null;
        }

        return null;
    }

    fn handleInitialize(self: *LSPServer, request: LSPRequest) ![]const u8 {
        return try std.fmt.allocPrint(
            self.allocator,
            \\{{"jsonrpc":"2.0","id":{d},"result":{{"capabilities":{{
            \\  "textDocumentSync":1,
            \\  "completionProvider":{{"triggerCharacters":["."]}},
            \\  "hoverProvider":true,
            \\  "definitionProvider":true,
            \\  "referencesProvider":true,
            \\  "documentFormattingProvider":true,
            \\  "documentSymbolProvider":true,
            \\  "codeActionProvider":true,
            \\  "renameProvider":true,
            \\  "signatureHelpProvider":{{"triggerCharacters":["(", ","]}}
            \\}}}}}}
        ,
            .{request.id},
        );
    }

    fn handleDidOpen(self: *LSPServer, request: LSPRequest) !void {
        const raw = request.params orelse return;
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{}) catch return;
        defer parsed.deinit();

        if (parsed.value != .object) return;
        const params = parsed.value.object.get("params") orelse return;
        if (params != .object) return;
        const td = params.object.get("textDocument") orelse return;
        if (td != .object) return;
        const uri_val = td.object.get("uri") orelse return;
        const text_val = td.object.get("text") orelse return;
        if (uri_val != .string or text_val != .string) return;

        try self.workspace.openDocument(uri_val.string, text_val.string);
    }

    fn handleDidChange(self: *LSPServer, request: LSPRequest) !void {
        const raw = request.params orelse return;
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{}) catch return;
        defer parsed.deinit();

        if (parsed.value != .object) return;
        const params = parsed.value.object.get("params") orelse return;
        if (params != .object) return;
        const td = params.object.get("textDocument") orelse return;
        if (td != .object) return;
        const uri_val = td.object.get("uri") orelse return;
        if (uri_val != .string) return;

        const changes = params.object.get("contentChanges") orelse return;
        if (changes != .array or changes.array.items.len == 0) return;
        const last_change = changes.array.items[changes.array.items.len - 1];
        if (last_change != .object) return;
        const text_val = last_change.object.get("text") orelse return;
        if (text_val != .string) return;

        try self.workspace.openDocument(uri_val.string, text_val.string);
    }

    fn handleCompletion(self: *LSPServer, request: LSPRequest) ![]const u8 {
        // Provide completion items
        return try std.fmt.allocPrint(
            self.allocator,
            \\{{"jsonrpc":"2.0","id":{d},"result":[
            \\  {{"label":"let","kind":14}},
            \\  {{"label":"fn","kind":14}},
            \\  {{"label":"struct","kind":14}}
            \\]}}
        ,
            .{request.id},
        );
    }

    fn handleHover(self: *LSPServer, request: LSPRequest) ![]const u8 {
        // Provide hover information
        return try std.fmt.allocPrint(
            self.allocator,
            \\{{"jsonrpc":"2.0","id":{d},"result":{{"contents":"Type: int"}}}}
        ,
            .{request.id},
        );
    }

    fn handleDefinition(self: *LSPServer, request: LSPRequest) ![]const u8 {
        // Go to definition
        return try std.fmt.allocPrint(
            self.allocator,
            \\{{"jsonrpc":"2.0","id":{d},"result":null}}
        ,
            .{request.id},
        );
    }

    fn handleReferences(self: *LSPServer, request: LSPRequest) ![]const u8 {
        // Find references
        return try std.fmt.allocPrint(
            self.allocator,
            \\{{"jsonrpc":"2.0","id":{d},"result":[]}}
        ,
            .{request.id},
        );
    }

    fn handleFormatting(self: *LSPServer, request: LSPRequest) ![]const u8 {
        // Format document
        return try std.fmt.allocPrint(
            self.allocator,
            \\{{"jsonrpc":"2.0","id":{d},"result":[]}}
        ,
            .{request.id},
        );
    }

    fn handleShutdown(self: *LSPServer, request: LSPRequest) ![]const u8 {
        return try std.fmt.allocPrint(
            self.allocator,
            \\{{"jsonrpc":"2.0","id":{d},"result":null}}
        ,
            .{request.id},
        );
    }
};

/// LSP request
pub const LSPRequest = struct {
    id: i64,
    method: []const u8,
    params: ?[]const u8,
};

/// Server capabilities
pub const ServerCapabilities = struct {
    text_document_sync: TextDocumentSyncKind,
    completion_provider: bool,
    hover_provider: bool,
    definition_provider: bool,
    references_provider: bool,
    formatting_provider: bool,
    symbol_provider: bool,

    pub fn full() ServerCapabilities {
        return .{
            .text_document_sync = .Full,
            .completion_provider = true,
            .hover_provider = true,
            .definition_provider = true,
            .references_provider = true,
            .formatting_provider = true,
            .symbol_provider = true,
        };
    }
};

pub const TextDocumentSyncKind = enum {
    None,
    Full,
    Incremental,
};

/// Workspace managing open documents
pub const Workspace = struct {
    allocator: std.mem.Allocator,
    documents: std.StringHashMap(*Document),

    pub fn init(allocator: std.mem.Allocator) Workspace {
        return .{
            .allocator = allocator,
            .documents = std.StringHashMap(*Document).init(allocator),
        };
    }

    pub fn deinit(self: *Workspace) void {
        var doc_iter = self.documents.iterator();
        while (doc_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit();
        }
        self.documents.deinit();
    }

    pub fn openDocument(self: *Workspace, uri: []const u8, text: []const u8) !void {
        const doc = try Document.init(self.allocator, uri, text);
        errdefer doc.deinit();

        if (self.documents.fetchRemove(uri)) |prev| {
            self.allocator.free(prev.key);
            prev.value.deinit();
        }

        const owned_uri = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(owned_uri);
        try self.documents.put(owned_uri, doc);
    }

    pub fn closeDocument(self: *Workspace, uri: []const u8) !void {
        if (self.documents.fetchRemove(uri)) |kv| {
            self.allocator.free(kv.key);
            kv.value.deinit();
        }
    }

    pub fn updateDocument(self: *Workspace, uri: []const u8, text: []const u8) !void {
        if (self.documents.getPtr(uri)) |doc_ptr| {
            try doc_ptr.*.update(text);
        }
    }

    pub fn getDocument(self: *Workspace, uri: []const u8) ?*Document {
        return self.documents.get(uri);
    }
};

/// Document in the workspace
pub const Document = struct {
    allocator: std.mem.Allocator,
    uri: []const u8,
    text: []const u8,
    version: i64,
    ast_root: ?*ast.Program,
    diagnostics_list: std.ArrayList(diagnostics.Diagnostic),

    pub fn init(allocator: std.mem.Allocator, uri: []const u8, text: []const u8) !*Document {
        const doc = try allocator.create(Document);
        errdefer allocator.destroy(doc);

        const uri_copy = try allocator.dupe(u8, uri);
        errdefer allocator.free(uri_copy);

        const text_copy = try allocator.dupe(u8, text);
        errdefer allocator.free(text_copy);

        doc.* = .{
            .allocator = allocator,
            .uri = uri_copy,
            .text = text_copy,
            .version = 0,
            .ast_root = null,
            .diagnostics_list = std.ArrayList(diagnostics.Diagnostic).init(allocator),
        };
        errdefer doc.diagnostics_list.deinit();

        // Parse document
        try doc.parse();

        return doc;
    }

    pub fn deinit(self: *Document) void {
        self.allocator.free(self.uri);
        self.allocator.free(self.text);
        self.diagnostics_list.deinit();
        if (self.ast_root) |root| {
            _ = root;
            // Would free AST
        }
        self.allocator.destroy(self);
    }

    pub fn update(self: *Document, new_text: []const u8) !void {
        const dup = try self.allocator.dupe(u8, new_text);
        self.allocator.free(self.text);
        self.text = dup;
        self.version += 1;

        // Reparse
        try self.parse();
    }

    fn parse(self: *Document) !void {
        // Create lexer and parser
        var lex = lexer.Lexer.init(self.text);
        var tokens = std.ArrayList(lexer.Token).init(self.allocator);
        defer tokens.deinit();

        // Tokenize
        while (true) {
            const token = lex.nextToken();
            try tokens.append(token);
            if (token.type == .Eof) break;
        }

        // Parse (would need to implement)
        // var p = parser.Parser.init(self.allocator, tokens.items);
        // self.ast_root = try p.parse();
    }

    pub fn getDiagnostics(self: *Document) []diagnostics.Diagnostic {
        return self.diagnostics_list.items;
    }
};

/// Symbol information for document symbols
pub const SymbolInformation = struct {
    name: []const u8,
    kind: SymbolKind,
    location: Location,
    container_name: ?[]const u8,
};

pub const SymbolKind = enum(u8) {
    File = 1,
    Module = 2,
    Namespace = 3,
    Package = 4,
    Class = 5,
    Method = 6,
    Property = 7,
    Field = 8,
    Constructor = 9,
    Enum = 10,
    Interface = 11,
    Function = 12,
    Variable = 13,
    Constant = 14,
    String = 15,
    Number = 16,
    Boolean = 17,
    Array = 18,
};

/// Location in a document
pub const Location = struct {
    uri: []const u8,
    range: Range,
};

pub const Range = struct {
    start: Position,
    end: Position,
};

pub const Position = struct {
    line: u32,
    character: u32,
};

/// Completion item
pub const CompletionItem = struct {
    label: []const u8,
    kind: CompletionItemKind,
    detail: ?[]const u8,
    documentation: ?[]const u8,
    insert_text: ?[]const u8,
};

pub const CompletionItemKind = enum(u8) {
    Text = 1,
    Method = 2,
    Function = 3,
    Constructor = 4,
    Field = 5,
    Variable = 6,
    Class = 7,
    Interface = 8,
    Module = 9,
    Property = 10,
    Unit = 11,
    Value = 12,
    Enum = 13,
    Keyword = 14,
    Snippet = 15,
    Color = 16,
    File = 17,
    Reference = 18,
};
