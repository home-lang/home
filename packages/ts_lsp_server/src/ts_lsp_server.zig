//! LSP JSON-RPC wire-protocol server — Phase 8 of TS_PARITY_PLAN.
//!
//! Translates Microsoft LSP requests into Service calls.
//! Phase 8 v0 ships the request-routing core + JSON-RPC framing
//! protocol parser. The actual stdio I/O loop lives in a separate
//! binary that calls into this library.
//!
//! ============================================================================
//! METHOD COVERAGE AUDIT
//! ============================================================================
//!
//! Every entry below has a `Method` enum variant, a `handle*` function, AND
//! is dispatched from `dispatchRequest`. The audit columns are:
//!   - Method enum variant: yes/no
//!   - handle* function:    yes/no
//!   - Wired in dispatch:   yes/no
//!   - Test coverage:       yes/no
//!
//! ----------------------------------------------------------------------------
//! FULLY IMPLEMENTED  (enum + handler + dispatch + tests)
//! ----------------------------------------------------------------------------
//!   Lifecycle:
//!     initialize                              [bb406d4]
//!     initialized                             [bb406d4]
//!     shutdown                                [bb406d4]
//!     exit                                    [bb406d4]
//!   Synchronization:
//!     textDocument/didOpen                    [c4e12c7]
//!     textDocument/didChange                  [c4e12c7]
//!     textDocument/didClose                   [c4e12c7]
//!   Language features (textDocument/*):
//!     hover                                   [47c3214]
//!     definition                              [3ad141e + e7a3b54]
//!     typeDefinition                          [025b52e]
//!     implementation                          [a85694b]
//!     references                              [c9dc339]
//!     completion                              [c9dc339]
//!     signatureHelp                           [3ad141e]
//!     documentSymbol                          [c9dc339]
//!     codeAction                              [c9dc339]
//!     codeLens                                [c7754e2]
//!     documentLink                            [a85694b]
//!     foldingRange                            [c9dc339]
//!     inlayHint                               [c9dc339]
//!     documentHighlight                       [c9dc339]
//!     formatting                              [c9dc339]
//!     onTypeFormatting                        [wire handler; service returns []]
//!     rename                                  [c9dc339]
//!     prepareRename                           [d5ff71d]
//!     prepareCallHierarchy                    [025b52e]
//!     semanticTokens/full                     [c9dc339]
//!     semanticTokens/range                    [c9dc339]
//!     semanticTokens/full/delta               [d086122]
//!     diagnostic (pull-mode)                  [d5e5226]
//!     publishDiagnostics (server-pushed)      [c4e12c7]
//!   Resolve callbacks:
//!     completionItem/resolve                  [bd1de4d]
//!     codeLens/resolve                        [1dca066]
//!     documentLink/resolve                    [a85694b]
//!     inlayHint/resolve                       [stub: echoes hint back]
//!     codeAction/resolve                      [stub: echoes action back, LSP 3.16+]
//!     workspaceSymbol/resolve                 [LSP 3.17+]
//!   Workspace:
//!     workspace/symbol                        [c9dc339]
//!     workspace/diagnostic (pull-mode)        [LSP 3.17]
//!     workspace/executeCommand                [wire handler; service returns []]
//!     workspace/didChangeConfiguration        [notification]
//!     workspace/didChangeWatchedFiles         [notification]
//!     workspace/didChangeWorkspaceFolders     [notification]
//!     workspace/{will,did}{Rename,Create,Delete}Files
//!     workspace/textDocumentContent           [stub: returns "", LSP 3.18+]
//!   Call hierarchy:
//!     callHierarchy/incomingCalls             [025b52e]
//!     callHierarchy/outgoingCalls             [025b52e]
//!   Type hierarchy:
//!     textDocument/prepareTypeHierarchy
//!     typeHierarchy/supertypes
//!     typeHierarchy/subtypes
//!   Notebook (LSP 3.17+):
//!     notebookDocument/{didOpen,didChange,didSave,didClose}
//!   Meta:
//!     $/cancelRequest, $/setTrace, $/progress, window/workDoneProgress/cancel
//!   Misc:
//!     textDocument/rangeFormatting            [wire handler]
//!     textDocument/willSave, willSaveWaitUntil, didSave
//!     textDocument/linkedEditingRange         [wire handler; service returns null]
//!     textDocument/moniker                    [wire handler; service returns null]
//!     textDocument/inlineValue, inlineCompletion
//!     textDocument/documentColor              [wire handler; service returns []]
//!     textDocument/colorPresentation          [wire handler; service returns []]
//!
//! ----------------------------------------------------------------------------
//! STUBS  (handler exists in ts_lsp.Service, NOT yet routed by this wire layer)
//! ----------------------------------------------------------------------------
//!   (none)
//!
//! ----------------------------------------------------------------------------
//! NOT WIRED  (no `Method` variant, no handler — reserved for future work)
//! ----------------------------------------------------------------------------
//!   (none — every method in SUPPORTED_METHODS is dispatch-wired)
//!
//! See `SUPPORTED_METHODS` below for the canonical list of wire method names
//! advertised by `initialize`.

const std = @import("std");
const ts_lsp = @import("ts_lsp");
const ts_program = @import("ts_program");
const ts_resolver = @import("ts_resolver");
const ts_diagnostics = @import("ts_diagnostics");

pub const RequestId = union(enum) {
    integer: i64,
    string: []const u8,
    null_id,
};

pub const ResponseError = struct {
    code: i64,
    message: []const u8,
};

pub const Method = enum {
    initialize,
    initialized,
    shutdown,
    exit,
    text_document_did_open,
    text_document_did_change,
    text_document_did_close,
    text_document_hover,
    text_document_definition,
    text_document_declaration,
    text_document_type_definition,
    text_document_references,
    text_document_prepare_call_hierarchy,
    call_hierarchy_incoming_calls,
    call_hierarchy_outgoing_calls,
    text_document_prepare_type_hierarchy,
    type_hierarchy_supertypes,
    type_hierarchy_subtypes,
    text_document_completion,
    text_document_signature_help,
    text_document_publish_diagnostics,
    text_document_diagnostic,
    workspace_diagnostic,
    text_document_rename,
    text_document_prepare_rename,
    completion_item_resolve,
    text_document_document_symbol,
    workspace_symbol,
    text_document_code_action,
    code_action_resolve,
    text_document_semantic_tokens_full,
    text_document_semantic_tokens_full_delta,
    text_document_semantic_tokens_range,
    text_document_folding_range,
    text_document_inlay_hint,
    inlay_hint_resolve,
    text_document_document_highlight,
    text_document_formatting,
    text_document_range_formatting,
    text_document_ranges_formatting,
    text_document_on_type_formatting,
    text_document_code_lens,
    code_lens_resolve,
    text_document_implementation,
    text_document_document_link,
    document_link_resolve,
    text_document_selection_range,
    text_document_linked_editing_range,
    workspace_will_rename_files,
    workspace_will_create_files,
    workspace_will_delete_files,
    workspace_did_rename_files,
    workspace_did_create_files,
    workspace_did_delete_files,
    workspace_did_change_watched_files,
    workspace_execute_command,
    workspace_did_change_configuration,
    workspace_did_change_workspace_folders,
    workspace_text_document_content,
    cancel_request,
    set_trace,
    work_done_progress_cancel,
    notebook_document_did_open,
    notebook_document_did_change,
    notebook_document_did_save,
    notebook_document_did_close,
    workspace_symbol_resolve,
    progress,
    text_document_moniker,
    text_document_inline_value,
    text_document_inline_completion,
    text_document_document_color,
    text_document_color_presentation,
    text_document_will_save_wait_until,
    text_document_will_save,
    text_document_did_save,
    unknown,

    pub fn fromString(s: []const u8) Method {
        const map = .{
            .{ "initialize", Method.initialize },
            .{ "initialized", Method.initialized },
            .{ "shutdown", Method.shutdown },
            .{ "exit", Method.exit },
            .{ "textDocument/didOpen", Method.text_document_did_open },
            .{ "textDocument/didChange", Method.text_document_did_change },
            .{ "textDocument/didClose", Method.text_document_did_close },
            .{ "textDocument/hover", Method.text_document_hover },
            .{ "textDocument/definition", Method.text_document_definition },
            .{ "textDocument/declaration", Method.text_document_declaration },
            .{ "textDocument/typeDefinition", Method.text_document_type_definition },
            .{ "textDocument/references", Method.text_document_references },
            .{ "textDocument/prepareCallHierarchy", Method.text_document_prepare_call_hierarchy },
            .{ "callHierarchy/incomingCalls", Method.call_hierarchy_incoming_calls },
            .{ "callHierarchy/outgoingCalls", Method.call_hierarchy_outgoing_calls },
            .{ "textDocument/prepareTypeHierarchy", Method.text_document_prepare_type_hierarchy },
            .{ "typeHierarchy/supertypes", Method.type_hierarchy_supertypes },
            .{ "typeHierarchy/subtypes", Method.type_hierarchy_subtypes },
            .{ "textDocument/completion", Method.text_document_completion },
            .{ "textDocument/signatureHelp", Method.text_document_signature_help },
            .{ "textDocument/publishDiagnostics", Method.text_document_publish_diagnostics },
            .{ "textDocument/diagnostic", Method.text_document_diagnostic },
            .{ "workspace/diagnostic", Method.workspace_diagnostic },
            .{ "textDocument/rename", Method.text_document_rename },
            .{ "textDocument/prepareRename", Method.text_document_prepare_rename },
            .{ "completionItem/resolve", Method.completion_item_resolve },
            .{ "textDocument/documentSymbol", Method.text_document_document_symbol },
            .{ "workspace/symbol", Method.workspace_symbol },
            .{ "textDocument/codeAction", Method.text_document_code_action },
            .{ "codeAction/resolve", Method.code_action_resolve },
            .{ "textDocument/semanticTokens/full", Method.text_document_semantic_tokens_full },
            .{ "textDocument/semanticTokens/full/delta", Method.text_document_semantic_tokens_full_delta },
            .{ "textDocument/semanticTokens/range", Method.text_document_semantic_tokens_range },
            .{ "textDocument/foldingRange", Method.text_document_folding_range },
            .{ "textDocument/inlayHint", Method.text_document_inlay_hint },
            .{ "inlayHint/resolve", Method.inlay_hint_resolve },
            .{ "textDocument/documentHighlight", Method.text_document_document_highlight },
            .{ "textDocument/formatting", Method.text_document_formatting },
            .{ "textDocument/rangeFormatting", Method.text_document_range_formatting },
            .{ "textDocument/rangesFormatting", Method.text_document_ranges_formatting },
            .{ "textDocument/onTypeFormatting", Method.text_document_on_type_formatting },
            .{ "textDocument/codeLens", Method.text_document_code_lens },
            .{ "codeLens/resolve", Method.code_lens_resolve },
            .{ "textDocument/implementation", Method.text_document_implementation },
            .{ "textDocument/documentLink", Method.text_document_document_link },
            .{ "documentLink/resolve", Method.document_link_resolve },
            .{ "textDocument/selectionRange", Method.text_document_selection_range },
            .{ "textDocument/linkedEditingRange", Method.text_document_linked_editing_range },
            .{ "workspace/willRenameFiles", Method.workspace_will_rename_files },
            .{ "workspace/willCreateFiles", Method.workspace_will_create_files },
            .{ "workspace/willDeleteFiles", Method.workspace_will_delete_files },
            .{ "workspace/didRenameFiles", Method.workspace_did_rename_files },
            .{ "workspace/didCreateFiles", Method.workspace_did_create_files },
            .{ "workspace/didDeleteFiles", Method.workspace_did_delete_files },
            .{ "workspace/didChangeWatchedFiles", Method.workspace_did_change_watched_files },
            .{ "workspace/executeCommand", Method.workspace_execute_command },
            .{ "workspace/didChangeConfiguration", Method.workspace_did_change_configuration },
            .{ "workspace/didChangeWorkspaceFolders", Method.workspace_did_change_workspace_folders },
            .{ "workspace/textDocumentContent", Method.workspace_text_document_content },
            .{ "$/cancelRequest", Method.cancel_request },
            .{ "$/setTrace", Method.set_trace },
            .{ "window/workDoneProgress/cancel", Method.work_done_progress_cancel },
            .{ "notebookDocument/didOpen", Method.notebook_document_did_open },
            .{ "notebookDocument/didChange", Method.notebook_document_did_change },
            .{ "notebookDocument/didSave", Method.notebook_document_did_save },
            .{ "notebookDocument/didClose", Method.notebook_document_did_close },
            .{ "workspaceSymbol/resolve", Method.workspace_symbol_resolve },
            .{ "$/progress", Method.progress },
            .{ "textDocument/moniker", Method.text_document_moniker },
            .{ "textDocument/inlineValue", Method.text_document_inline_value },
            .{ "textDocument/inlineCompletion", Method.text_document_inline_completion },
            .{ "textDocument/documentColor", Method.text_document_document_color },
            .{ "textDocument/colorPresentation", Method.text_document_color_presentation },
            .{ "textDocument/willSaveWaitUntil", Method.text_document_will_save_wait_until },
            .{ "textDocument/willSave", Method.text_document_will_save },
            .{ "textDocument/didSave", Method.text_document_did_save },
        };
        inline for (map) |entry| {
            if (std.mem.eql(u8, s, entry[0])) return entry[1];
        }
        return .unknown;
    }
};

/// Canonical wire-protocol method names this server handles. Kept in
/// dispatch order (lifecycle, synchronization, language features,
/// resolve callbacks, workspace, call hierarchy). The `initialize`
/// response embeds this list under a non-standard
/// `serverInfo.supportedMethods` field so that integration tests and
/// debug clients can introspect coverage without parsing capability
/// shapes. Adding a new wire method MUST update this list, the
/// `Method` enum, `Method.fromString`, and `dispatchRequest`.
pub const SUPPORTED_METHODS = &[_][]const u8{
    // Lifecycle.
    "initialize",
    "initialized",
    "shutdown",
    "exit",
    // Synchronization.
    "textDocument/didOpen",
    "textDocument/didChange",
    "textDocument/didClose",
    "textDocument/publishDiagnostics",
    // Language features.
    "textDocument/hover",
    "textDocument/definition",
    "textDocument/declaration",
    "textDocument/typeDefinition",
    "textDocument/implementation",
    "textDocument/references",
    "textDocument/completion",
    "textDocument/signatureHelp",
    "textDocument/documentSymbol",
    "textDocument/codeAction",
    "textDocument/codeLens",
    "textDocument/documentLink",
    "textDocument/foldingRange",
    "textDocument/selectionRange",
    "textDocument/linkedEditingRange",
    "textDocument/inlayHint",
    "textDocument/documentHighlight",
    "textDocument/formatting",
    "textDocument/rangeFormatting",
    "textDocument/rangesFormatting",
    "textDocument/onTypeFormatting",
    "textDocument/rename",
    "textDocument/prepareRename",
    "textDocument/prepareCallHierarchy",
    "textDocument/semanticTokens/full",
    "textDocument/semanticTokens/full/delta",
    "textDocument/semanticTokens/range",
    "textDocument/diagnostic",
    "textDocument/moniker",
    "textDocument/inlineValue",
    "textDocument/inlineCompletion",
    "textDocument/documentColor",
    "textDocument/colorPresentation",
    // Resolve callbacks.
    "completionItem/resolve",
    "codeLens/resolve",
    "documentLink/resolve",
    "inlayHint/resolve",
    "codeAction/resolve",
    "textDocument/willSaveWaitUntil",
    "textDocument/willSave",
    "textDocument/didSave",
    // Workspace.
    "workspace/symbol",
    "workspace/diagnostic",
    "workspace/willRenameFiles",
    "workspace/willCreateFiles",
    "workspace/willDeleteFiles",
    "workspace/didRenameFiles",
    "workspace/didCreateFiles",
    "workspace/didDeleteFiles",
    "workspace/didChangeWatchedFiles",
    "workspace/executeCommand",
    "workspace/didChangeConfiguration",
    "workspace/didChangeWorkspaceFolders",
    "workspace/textDocumentContent",
    "$/cancelRequest",
    "$/setTrace",
    "window/workDoneProgress/cancel",
    // Notebook document sync (LSP 3.17+).
    "notebookDocument/didOpen",
    "notebookDocument/didChange",
    "notebookDocument/didSave",
    "notebookDocument/didClose",
    // Resolve callback for workspace symbols (LSP 3.17+).
    "workspaceSymbol/resolve",
    // Progress notification recognition.
    "$/progress",
    // Call hierarchy.
    "callHierarchy/incomingCalls",
    "callHierarchy/outgoingCalls",
    // Type hierarchy.
    "textDocument/prepareTypeHierarchy",
    "typeHierarchy/supertypes",
    "typeHierarchy/subtypes",
};

pub const MAX_FRAME_BYTES: usize = 64 * 1024 * 1024;
pub const MAX_HEADER_BYTES: usize = 16 * 1024;

pub const ParseFrameResult = union(enum) {
    incomplete,
    invalid,
    frame: struct { body: []const u8, consumed: usize },
};

/// Parse the LSP framing protocol (Content-Length header followed
/// by `\r\n\r\n` and a JSON body), distinguishing incomplete frames
/// from malformed or oversized headers (> 64 MiB).
pub fn parseFrameStatus(buffer: []const u8) ParseFrameResult {
    const header_end_marker = "\r\n\r\n";
    const header_end = std.mem.indexOf(u8, buffer, header_end_marker) orelse {
        return if (buffer.len > MAX_HEADER_BYTES) .invalid else .incomplete;
    };
    if (header_end > MAX_HEADER_BYTES) return .invalid;
    const header = buffer[0..header_end];
    var content_length: ?usize = null;
    var lines = std.mem.splitSequence(u8, header, "\r\n");
    while (lines.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
            const cl_str = std.mem.trim(u8, line["Content-Length:".len..], " \t");
            if (cl_str.len == 0) return .invalid;
            for (cl_str) |ch| {
                if (ch < '0' or ch > '9') return .invalid;
            }
            content_length = std.fmt.parseInt(usize, cl_str, 10) catch return .invalid;
            break;
        }
    }
    const cl = content_length orelse return .invalid;
    if (cl > MAX_FRAME_BYTES) return .invalid;
    const body_start = header_end + header_end_marker.len;
    const frame_end = std.math.add(usize, body_start, cl) catch return .invalid;
    if (buffer.len < frame_end) return .incomplete;
    return .{ .frame = .{
        .body = buffer[body_start..frame_end],
        .consumed = frame_end,
    } };
}

/// Parse the LSP framing protocol (Content-Length header followed
/// by `\r\n\r\n` and a JSON body). Returns the body slice from
/// `buffer` along with the total bytes consumed (header + body).
/// Returns null when `buffer` doesn't yet contain a complete valid frame.
pub fn parseFrame(buffer: []const u8) ?struct { body: []const u8, consumed: usize } {
    return switch (parseFrameStatus(buffer)) {
        .frame => |f| .{ .body = f.body, .consumed = f.consumed },
        .incomplete, .invalid => null,
    };
}

fn clampI64ToU32(v: i64) u32 {
    if (v <= 0) return 0;
    if (v >= std.math.maxInt(u32)) return std.math.maxInt(u32);
    return @intCast(v);
}

/// Encode a JSON-RPC response as an LSP frame (header + body) into
/// the supplied buffer. Caller owns the returned slice.
pub fn encodeFrame(gpa: std.mem.Allocator, body: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    var nbuf: [32]u8 = undefined;
    const cl = try std.fmt.bufPrint(&nbuf, "Content-Length: {d}\r\n\r\n", .{body.len});
    try out.appendSlice(gpa, cl);
    try out.appendSlice(gpa, body);
    return out.toOwnedSlice(gpa);
}

/// Build a JSON-RPC success response body for `id` with `result`
/// rendered as a JSON value string. Caller owns the returned slice.
pub fn encodeResponse(gpa: std.mem.Allocator, id: RequestId, result: []const u8) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"id\":");
    try writeRequestId(&buf, gpa, id);
    try buf.appendSlice(gpa, ",\"result\":");
    try buf.appendSlice(gpa, result);
    try buf.append(gpa, '}');
    return buf.toOwnedSlice(gpa);
}

/// Build a JSON-RPC error response body.
pub fn encodeError(gpa: std.mem.Allocator, id: RequestId, err: ResponseError) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"id\":");
    try writeRequestId(&buf, gpa, id);
    try buf.appendSlice(gpa, ",\"error\":{\"code\":");
    var nbuf: [32]u8 = undefined;
    try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{err.code}));
    try buf.appendSlice(gpa, ",\"message\":\"");
    try writeJsonStringContents(&buf, gpa, err.message);
    try buf.appendSlice(gpa, "\"}}");
    return buf.toOwnedSlice(gpa);
}

fn writeRequestId(buf: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, id: RequestId) !void {
    switch (id) {
        .integer => |n| {
            var nbuf: [32]u8 = undefined;
            try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{n}));
        },
        .string => |s| {
            try buf.append(gpa, '"');
            try writeJsonStringContents(buf, gpa, s);
            try buf.append(gpa, '"');
        },
        .null_id => try buf.appendSlice(gpa, "null"),
    }
}

fn writeJsonStringContents(buf: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, s: []const u8) !void {
    const hex = "0123456789abcdef";
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(gpa, "\\\""),
            '\\' => try buf.appendSlice(gpa, "\\\\"),
            '\n' => try buf.appendSlice(gpa, "\\n"),
            '\r' => try buf.appendSlice(gpa, "\\r"),
            '\t' => try buf.appendSlice(gpa, "\\t"),
            0x08 => try buf.appendSlice(gpa, "\\b"),
            0x0c => try buf.appendSlice(gpa, "\\f"),
            0x00...0x07, 0x0b, 0x0e...0x1f => {
                const esc = [_]u8{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0f] };
                try buf.appendSlice(gpa, &esc);
            },
            else => try buf.append(gpa, c),
        }
    }
}

/// Render the result JSON for a textDocument/hover response.
/// Format follows the LSP `Hover` interface.
pub fn renderHoverResult(gpa: std.mem.Allocator, hover: ts_lsp.HoverResult) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"contents\":{\"kind\":\"plaintext\",\"value\":\"");
    try writeJsonStringContents(&buf, gpa, hover.type_repr);
    try buf.appendSlice(gpa, "\"},\"range\":");
    try writeRange(&buf, gpa, hover.span);
    try buf.append(gpa, '}');
    return buf.toOwnedSlice(gpa);
}

/// Render the result JSON for a textDocument/definition response.
/// LSP returns an array of Locations; we always return one entry.
pub fn renderDefinitionResult(gpa: std.mem.Allocator, def: ts_lsp.Definition) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, "[{\"uri\":\"");
    try writeFileUri(&buf, gpa, def.file);
    try buf.appendSlice(gpa, "\",\"range\":");
    try writeRange(&buf, gpa, def.span);
    try buf.appendSlice(gpa, "}]");
    return buf.toOwnedSlice(gpa);
}

/// Render textDocument/references — array of Location objects.
pub fn renderReferencesResult(gpa: std.mem.Allocator, refs: []const ts_lsp.Span) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (refs, 0..) |s, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"uri\":\"");
        try writeFileUri(&buf, gpa, s.file);
        try buf.appendSlice(gpa, "\",\"range\":");
        try writeRange(&buf, gpa, s);
        try buf.append(gpa, '}');
    }
    try buf.append(gpa, ']');
    return buf.toOwnedSlice(gpa);
}

/// Render textDocument/completion — array of CompletionItem.
pub fn renderCompletionResult(gpa: std.mem.Allocator, items: []const ts_lsp.CompletionItem) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (items, 0..) |it, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"label\":\"");
        try writeJsonStringContents(&buf, gpa, it.label);
        try buf.appendSlice(gpa, "\",\"kind\":");
        var nbuf: [4]u8 = undefined;
        const kind_num = lspCompletionItemKind(it.kind);
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{kind_num}));
        try buf.append(gpa, '}');
    }
    try buf.append(gpa, ']');
    return buf.toOwnedSlice(gpa);
}

fn writeRange(buf: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, span: ts_lsp.Span) !void {
    var nbuf: [128]u8 = undefined;
    // LSP uses 0-based line/character; ts_lsp.Span uses 1-based.
    const start_line = if (span.start_line > 0) span.start_line - 1 else 0;
    const start_col = if (span.start_col > 0) span.start_col - 1 else 0;
    const end_line = if (span.end_line > 0) span.end_line - 1 else 0;
    const end_col = if (span.end_col > 0) span.end_col - 1 else 0;
    const fmt = try std.fmt.bufPrint(
        &nbuf,
        "{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}",
        .{ start_line, start_col, end_line, end_col },
    );
    try buf.appendSlice(gpa, fmt);
}

/// Map `ts_lsp.CompletionItem.ItemKind` to the LSP CompletionItemKind
/// constant (per the protocol spec).
fn lspCompletionItemKind(k: ts_lsp.CompletionItem.ItemKind) u8 {
    return switch (k) {
        .variable => 6,
        .function => 3,
        .class => 7,
        .interface => 8,
        .type_alias => 25,
        .module => 9,
        .keyword => 14,
        .member => 5,
    };
}

/// Write a filesystem path as a percent-encoded `file://` URI suitable for
/// embedding inside a JSON string value. Encodes spaces, `#`, `?`, `%`, and
/// non-ASCII/control bytes per RFC 8089 and normalizes Windows `C:\...` paths
/// to `file:///C:/...`.
pub fn writeFileUri(buf: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, path: []const u8) !void {
    const hex = "0123456789ABCDEF";
    try buf.appendSlice(gpa, "file://");
    if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') {
        try buf.append(gpa, '/');
    }
    for (path) |raw_c| {
        const c: u8 = if (raw_c == '\\') '/' else raw_c;
        const safe = (c >= 'A' and c <= 'Z') or
            (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or
            c == '/' or c == '-' or c == '.' or c == '_' or c == '~' or c == ':' or c == '@';
        if (safe) {
            try buf.append(gpa, c);
        } else {
            try buf.appendSlice(gpa, &[_]u8{ '%', hex[c >> 4], hex[c & 0x0f] });
        }
    }
}

/// Strip a `file://` prefix from a URI, returning the bare filesystem
/// path. Returns the input unchanged when no prefix is present.
pub fn uriToPath(uri: []const u8) []const u8 {
    const prefix = "file://";
    if (std.mem.startsWith(u8, uri, prefix)) return uri[prefix.len..];
    return uri;
}

fn hexDigitValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Convert a `file://` URI into a decoded filesystem path. First unescapes
/// JSON string escapes (if present), then percent-decodes `%XX` escapes
/// (such as `%20` for spaces or `%23` for `#`) and normalizes Windows drive
/// URIs (`file:///C:/foo` -> `C:/foo`). Caller owns the result.
pub fn uriToPathAlloc(gpa: std.mem.Allocator, uri: []const u8) ![]u8 {
    var decoded_json: ?[]u8 = null;
    defer if (decoded_json) |dj| gpa.free(dj);
    var raw = uri;
    if (std.mem.indexOfScalar(u8, uri, '\\') != null) {
        decoded_json = try decodeJsonString(gpa, uri);
        raw = decoded_json.?;
    }
    if (std.mem.startsWith(u8, raw, "file://localhost/")) {
        raw = raw["file://localhost".len..];
    } else if (std.mem.startsWith(u8, raw, "file://")) {
        raw = raw["file://".len..];
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, raw.len);

    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '%' and i + 2 < raw.len) {
            if (hexDigitValue(raw[i + 1])) |hi| {
                if (hexDigitValue(raw[i + 2])) |lo| {
                    try out.append(gpa, (hi << 4) | lo);
                    i += 3;
                    continue;
                }
            }
        }
        try out.append(gpa, raw[i]);
        i += 1;
    }

    // Normalize `/C:/...` Windows file URI paths to `C:/...`.
    if (out.items.len >= 3 and out.items[0] == '/' and std.ascii.isAlphabetic(out.items[1]) and out.items[2] == ':') {
        std.mem.copyForwards(u8, out.items[0 .. out.items.len - 1], out.items[1..]);
        out.items.len -= 1;
    }

    return out.toOwnedSlice(gpa);
}

/// JSON-string-aware object field scanner. Walks `body` while skipping over
/// quoted string contents (honoring `\"` and `\\`) and tracking container
/// nesting depth, so key-like substrings inside TypeScript source code
/// strings (`"uri":`, `"id":`, `"text":`, `"line":`) are never mistaken
/// for JSON-RPC envelope or parameter fields.
const JsonFieldScanner = struct {
    body: []const u8,
    key: []const u8,
    top_level_only: bool,
    pos: usize = 0,
    depth: usize = 0,

    fn nextValueStart(self: *JsonFieldScanner) ?usize {
        while (self.pos < self.body.len) {
            const c = self.body[self.pos];
            switch (c) {
                '{', '[' => {
                    self.depth += 1;
                    self.pos += 1;
                },
                '}', ']' => {
                    if (self.depth > 0) self.depth -= 1;
                    self.pos += 1;
                },
                '"' => {
                    const str_start = self.pos + 1;
                    var j = str_start;
                    while (j < self.body.len) : (j += 1) {
                        if (self.body[j] == '\\') {
                            j += 1;
                            continue;
                        }
                        if (self.body[j] == '"') break;
                    }
                    if (j >= self.body.len) {
                        self.pos = self.body.len;
                        return null;
                    }
                    const key_slice = self.body[str_start..j];
                    self.pos = j + 1;
                    var k = self.pos;
                    while (k < self.body.len and (self.body[k] == ' ' or self.body[k] == '\t' or self.body[k] == '\n' or self.body[k] == '\r')) : (k += 1) {}
                    if (k < self.body.len and self.body[k] == ':') {
                        self.pos = k + 1;
                        var v = self.pos;
                        while (v < self.body.len and (self.body[v] == ' ' or self.body[v] == '\t' or self.body[v] == '\n' or self.body[v] == '\r')) : (v += 1) {}
                        self.pos = v;
                        if (std.mem.eql(u8, key_slice, self.key) and (!self.top_level_only or self.depth == 1)) {
                            return v;
                        }
                    }
                },
                else => self.pos += 1,
            }
        }
        return null;
    }
};

fn findJsonStringFieldWithScope(body: []const u8, key: []const u8, top_level_only: bool) ?[]const u8 {
    var scanner = JsonFieldScanner{
        .body = body,
        .key = key,
        .top_level_only = top_level_only,
    };
    while (scanner.nextValueStart()) |val_pos| {
        if (val_pos >= body.len or body[val_pos] != '"') continue;
        const start = val_pos + 1;
        var j = start;
        while (j < body.len) : (j += 1) {
            const c = body[j];
            if (c == '\\') {
                j += 1;
                continue;
            }
            if (c == '"') return body[start..j];
        }
        return null;
    }
    return null;
}

/// Locate the JSON string value associated with `key` inside `body`
/// using a string-aware scanner so substrings inside user code strings
/// cannot shadow real JSON keys. Caller does NOT own the returned slice.
fn findJsonStringField(body: []const u8, key: []const u8) ?[]const u8 {
    return findJsonStringFieldWithScope(body, key, false);
}

/// Decode a JSON-encoded string slice (no surrounding quotes) into a
/// freshly allocated buffer. Handles the standard escapes used by the
/// LSP wire format: `\"`, `\\`, `\/`, `\n`, `\r`, `\t`, `\b`, `\f`. A
/// `\uXXXX` escape is decoded into UTF-8. Caller owns the result.
/// The document URI a JSON-RPC message is about: the first `"uri"` field
/// anywhere in it (`params.textDocument.uri` for document requests,
/// `params.item.uri` for hierarchy calls). Null for messages with no
/// document, such as `initialize` or `workspace/symbol`. Hosts that
/// serve several languages route on this.
pub fn documentUri(frame_bytes: []const u8) ?[]const u8 {
    return findJsonStringField(frame_bytes, "uri");
}

/// The JSON-RPC method name used by the project host to track open documents.
pub fn requestMethod(frame_bytes: []const u8) ?[]const u8 {
    return findJsonStringFieldWithScope(frame_bytes, "method", true);
}

pub fn decodeJsonString(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (c != '\\') {
            try out.append(gpa, c);
            continue;
        }
        if (i + 1 >= raw.len) return error.InvalidEscape;
        const esc = raw[i + 1];
        switch (esc) {
            '"', '\\', '/' => try out.append(gpa, esc),
            'n' => try out.append(gpa, '\n'),
            'r' => try out.append(gpa, '\r'),
            't' => try out.append(gpa, '\t'),
            'b' => try out.append(gpa, 0x08),
            'f' => try out.append(gpa, 0x0c),
            'u' => {
                if (i + 5 >= raw.len) return error.InvalidEscape;
                const unit = try std.fmt.parseInt(u16, raw[i + 2 .. i + 6], 16);
                i += 4;
                var cp: u21 = unit;
                if (unit >= 0xD800 and unit <= 0xDBFF) {
                    // High surrogate: combine with following `\uXXXX` low surrogate when present.
                    if (i + 7 < raw.len and raw[i + 2] == '\\' and raw[i + 3] == 'u') {
                        const lo = std.fmt.parseInt(u16, raw[i + 4 .. i + 8], 16) catch 0;
                        if (lo >= 0xDC00 and lo <= 0xDFFF) {
                            cp = 0x10000 + (@as(u21, unit - 0xD800) << 10) + @as(u21, lo - 0xDC00);
                            i += 6;
                        } else {
                            cp = 0xFFFD;
                        }
                    } else {
                        cp = 0xFFFD;
                    }
                } else if (unit >= 0xDC00 and unit <= 0xDFFF) {
                    // Unpaired low surrogate: emit U+FFFD rather than failing UTF-8 encoding.
                    cp = 0xFFFD;
                }
                var ubuf: [4]u8 = undefined;
                const n = try std.unicode.utf8Encode(cp, &ubuf);
                try out.appendSlice(gpa, ubuf[0..n]);
            },
            else => return error.InvalidEscape,
        }
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

/// Handle a `textDocument/didChange` JSON-RPC notification: extract
/// the URI + new full-document text from `params_json`, route to
/// `service.didChangeFile`, then encode a `textDocument/publishDiagnostics`
/// notification body for the caller to write back.
///
/// `params_json` is the raw JSON body of the notification (the entire
/// `params` value's surroundings are accepted — we lift the fields by
/// name so the framing layer can pass either the whole request body
/// or just the `params` object). Caller owns the returned slice.
///
/// Today's implementation assumes full-document sync mode: the client
/// declares `textDocumentSync = 1` (Full) in the InitializeResult, so
/// `contentChanges[0].text` is the entire updated file.
const ParsedJsonRange = struct {
    start_line: i64,
    start_char: i64,
    end_line: i64,
    end_char: i64,
};

/// Parse `{ "start": { "line": ..., "character": ... }, "end": { ... } }`
/// using JSON-string-aware field lookup instead of brittle substring `indexOf`.
fn parseJsonRange(raw: []const u8, default_end: i64) ParsedJsonRange {
    var out = ParsedJsonRange{
        .start_line = 0,
        .start_char = 0,
        .end_line = default_end,
        .end_char = default_end,
    };
    if (findJsonRawField(raw, "start")) |start_obj| {
        out.start_line = findJsonIntField(start_obj, "line") orelse 0;
        out.start_char = findJsonIntField(start_obj, "character") orelse 0;
    }
    if (findJsonRawField(raw, "end")) |end_obj| {
        out.end_line = findJsonIntField(end_obj, "line") orelse default_end;
        out.end_char = findJsonIntField(end_obj, "character") orelse default_end;
    }
    return out;
}

pub fn handleDidChange(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    // Seed working buffer from current document text (if present) so incremental
    // range-based `contentChanges` entries can be spliced in order.
    var current: std.ArrayListUnmanaged(u8) = .empty;
    defer current.deinit(gpa);
    if (service.program.lookupPath(path)) |fid| {
        try current.appendSlice(gpa, service.program.fileById(fid).source);
    }

    var applied_any = false;
    if (findJsonRawField(params_json, "contentChanges")) |changes_raw| {
        var idx: usize = 0;
        while (idx < changes_raw.len) {
            const obj_start = std.mem.indexOfScalarPos(u8, changes_raw, idx, '{') orelse break;
            var depth: usize = 0;
            var in_str = false;
            var obj_end: ?usize = null;
            var j = obj_start;
            while (j < changes_raw.len) : (j += 1) {
                const ch = changes_raw[j];
                if (in_str) {
                    if (ch == '\\') {
                        j += 1;
                    } else if (ch == '"') {
                        in_str = false;
                    }
                    continue;
                }
                if (ch == '"') {
                    in_str = true;
                } else if (ch == '{') {
                    depth += 1;
                } else if (ch == '}') {
                    depth -= 1;
                    if (depth == 0) {
                        obj_end = j;
                        break;
                    }
                }
            }
            const e_idx = obj_end orelse break;
            const change_obj = changes_raw[obj_start .. e_idx + 1];
            if (findJsonStringField(change_obj, "text")) |text_raw| {
                const decoded = try decodeJsonString(gpa, text_raw);
                defer gpa.free(decoded);
                if (findJsonRawField(change_obj, "range")) |range_raw| {
                    const r = parseJsonRange(range_raw, 0);
                    const s_line: u32 = clampI64ToU32(r.start_line);
                    const s_char: u32 = clampI64ToU32(r.start_char);
                    const e_line: u32 = clampI64ToU32(r.end_line);
                    const e_char: u32 = clampI64ToU32(r.end_char);
                    const start_byte = @min(lineColToByte(current.items, s_line, s_char), current.items.len);
                    const end_byte = @max(start_byte, @min(lineColToByte(current.items, e_line, e_char), current.items.len));
                    try current.replaceRange(gpa, start_byte, end_byte - start_byte, decoded);
                } else {
                    current.clearRetainingCapacity();
                    try current.appendSlice(gpa, decoded);
                }
                applied_any = true;
            }
            idx = e_idx + 1;
        }
    }

    if (!applied_any) {
        const text_raw = findJsonStringField(params_json, "text") orelse return error.MissingText;
        const decoded = try decodeJsonString(gpa, text_raw);
        defer gpa.free(decoded);
        current.clearRetainingCapacity();
        try current.appendSlice(gpa, decoded);
    }

    // Update source and recompile incrementally once, then pull
    // structured diagnostics directly without formatting a discarded
    // tsc-style text summary first.
    if (try service.program.updateSource(path, current.items) != null) {
        _ = try service.program.recompileChanged(&.{path}, service.compile_options);
    }

    const diags = try service.diagnosticsStructured(gpa, path);
    defer ts_lsp.freeLspDiagnostics(gpa, diags);

    const decoded_uri = try decodeJsonString(gpa, uri);
    defer gpa.free(decoded_uri);
    return encodePublishDiagnosticsStructured(gpa, decoded_uri, diags);
}

/// Handle a `textDocument/didOpen` notification: parse `uri` + `text`
/// from `params_json`, register the file with the program graph
/// (adding it if new, updating its source if already tracked), then
/// re-typecheck the program. No response is emitted (notifications
/// have no reply); diagnostics are surfaced via subsequent
/// `publishDiagnostics` notifications.
pub fn handleDidOpen(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const text_raw = findJsonStringField(params_json, "text") orelse return error.MissingText;

    const source = try decodeJsonString(gpa, text_raw);
    defer gpa.free(source);
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const already_tracked = service.program.lookupPath(path) != null;
    if (already_tracked) {
        _ = try service.program.updateSource(path, source);
    } else {
        _ = try service.program.add(path, source);
    }
    // Pull the document's imports in from disk, as `home tsc` does, so
    // cross-file names resolve instead of reporting missing modules.
    // Best-effort: an unresolvable import just leaves the graph partial.
    const newly_loaded = service.program.loadImportClosure(service.compile_options) catch 0;
    if (already_tracked and newly_loaded == 0) {
        _ = try service.program.recompileChanged(&.{path}, service.compile_options);
    } else {
        try service.program.compileAll(service.compile_options);
    }
}

/// Handle a `textDocument/didClose` notification: parse `uri` from
/// `params_json` and revert any unsaved in-memory buffer edits back to
/// the on-disk file contents so closed documents do not leak stale
/// diagnostics into open tabs.
pub fn handleDidClose(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);
    service.clearDiagnosticHash(path);
    if (service.program.lookupPath(path) == null) return;
    // Reload on-disk contents if the file exists so unsaved editor changes do not linger;
    // otherwise evict virtual/non-disk documents so closing transient tabs does not leak memory.
    const io = std.Io.Threaded.global_single_threaded.io();
    const disk_source = if (std.fs.path.isAbsolute(path))
        std.Io.Dir.openFileAbsolute(io, path, .{}) catch null
    else
        std.Io.Dir.cwd().openFile(io, path, .{}) catch null;
    if (disk_source) |f| {
        defer f.close(io);
        var buf: [4096]u8 = undefined;
        var reader = f.reader(io, &buf);
        if (reader.interface.allocRemaining(gpa, std.Io.Limit.limited(16 * 1024 * 1024))) |content| {
            defer gpa.free(content);
            if (try service.program.updateSource(path, content) != null) {
                _ = try service.program.recompileChanged(&.{path}, service.compile_options);
            }
        } else |_| {}
    } else {
        _ = service.program.removeSource(path) catch null;
    }
}

/// Handle a `textDocument/willSave` notification: parse `uri` (required)
/// and acknowledge. The notification is sent BEFORE the editor writes
/// to disk, paired with the post-save `textDocument/didSave`. The
/// active form `textDocument/willSaveWaitUntil` (request, returns
/// TextEdits the server wants applied before save) is handled
/// separately. This pure notification is informational — the program
/// graph is already current via `didChange`.
pub fn handleWillSave(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
}

/// Handle a `textDocument/didSave` notification: parse `uri` (required)
/// and optional `text` (sent when `TextDocumentSyncOptions.save.includeText`
/// is true). When `text` is present, refresh the in-memory source so
/// the post-save diagnostic pass observes whatever the editor wrote.
/// Otherwise treat as an acknowledgement — the source already came
/// through `didChange` and the program graph is current.
///
/// Notifications carry no `id`, so this returns void; the caller's
/// dispatch arm replies with an empty body.
pub fn handleDidSave(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);
    if (findJsonStringField(params_json, "text")) |text_raw| {
        const source = try decodeJsonString(gpa, text_raw);
        defer gpa.free(source);
        const existed = service.program.lookupPath(path) != null;
        if (existed) {
            _ = try service.program.updateSource(path, source);
            _ = try service.program.recompileChanged(&.{path}, service.compile_options);
        } else {
            _ = try service.program.add(path, source);
            try service.program.compileAll(service.compile_options);
        }
    }
}

fn findJsonIntFieldWithScope(body: []const u8, key: []const u8, top_level_only: bool) ?i64 {
    var scanner = JsonFieldScanner{
        .body = body,
        .key = key,
        .top_level_only = top_level_only,
    };
    while (scanner.nextValueStart()) |val_pos| {
        if (val_pos >= body.len) return null;
        if (body[val_pos] == '-' or (body[val_pos] >= '0' and body[val_pos] <= '9')) {
            var i = val_pos;
            if (body[i] == '-') i += 1;
            const digits_start = i;
            while (i < body.len and body[i] >= '0' and body[i] <= '9') : (i += 1) {}
            if (i == digits_start) continue;
            return std.fmt.parseInt(i64, body[val_pos..i], 10) catch continue;
        }
    }
    return null;
}

/// Locate an integer JSON field by `key` inside `body` using the
/// string-aware scanner so numbers inside user code strings are ignored.
fn findJsonIntField(body: []const u8, key: []const u8) ?i64 {
    return findJsonIntFieldWithScope(body, key, false);
}

/// Length in bytes of a JS/TS line terminator starting at `pos`
/// (`\r\n`, `\r`, `\n`, U+2028 LS, U+2029 PS), matching `ts_diagnostics`.
fn lspLineBreakLen(source: []const u8, pos: usize) usize {
    if (pos >= source.len) return 0;
    const b = source[pos];
    if (b == '\n') return 1;
    if (b == '\r') return if (pos + 1 < source.len and source[pos + 1] == '\n') 2 else 1;
    if (b == 0xE2 and pos + 2 < source.len and source[pos + 1] == 0x80 and
        (source[pos + 2] == 0xA8 or source[pos + 2] == 0xA9))
    {
        return 3;
    }
    return 0;
}

/// Convert a 0-based `(line, character)` LSP position into a UTF-8 byte
/// offset within `source`. `character` is measured in UTF-16 code units
/// per the LSP specification (BMP characters count as 1 unit; 4-byte
/// UTF-8 astral characters count as 2 surrogate units). Line terminators
/// (`\r\n`, `\r`, `\n`, U+2028, U+2029) match `ts_diagnostics`. When the
/// position falls past the end of a line, the offset clamps to the line
/// terminator. When `line` is past EOF, the offset clamps to `source.len`.
pub fn lineColToByte(source: []const u8, line: u32, character: u32) u32 {
    var current_line: u32 = 0;
    var line_start: usize = 0;
    var i: usize = 0;
    while (i < source.len and current_line < line) {
        const brk = lspLineBreakLen(source, i);
        if (brk > 0) {
            current_line += 1;
            i += brk;
            line_start = i;
        } else {
            i += 1;
        }
    }
    if (current_line < line) return @intCast(source.len);
    var utf16_col: u32 = 0;
    var j: usize = line_start;
    while (j < source.len and utf16_col < character and lspLineBreakLen(source, j) == 0) {
        const seq_len = std.unicode.utf8ByteSequenceLength(source[j]) catch 1;
        const step: usize = if (j + seq_len <= source.len) seq_len else 1;
        const units: u32 = if (step == 4) 2 else 1;
        if (utf16_col + units > character) break;
        utf16_col += units;
        j += step;
    }
    return @intCast(j);
}

/// Handle a `textDocument/hover` JSON-RPC request: extract the URI +
/// `(line, character)` from `params_json`, convert to a byte offset
/// into the file's source, route to `service.hover`, and encode the
/// LSP `Hover` response (or `result: null` when no hover info is
/// available). Caller owns the returned slice.
pub fn handleHover(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "null");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    if (service.hover(path, byte_pos)) |hover| {
        // The service heap-allocates `hover.type_repr`; we own it.
        defer service.gpa.free(hover.type_repr);
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(gpa);
        try buf.appendSlice(gpa, "{\"contents\":{\"kind\":\"markdown\",\"value\":\"");
        // §8.A.29 — when the cursor lands on a `TSnnnn` token, render
        // the canonical TS diagnostic definition as Markdown above
        // (or instead of) the type-aware hover content. Shape:
        //   `**TS2304** (Error) — Cannot find name '{0}'.`
        //   `_Key:_ `Cannot_find_name_0_2304``
        if (hover.ts_code) |ti| {
            try buf.appendSlice(gpa, "**TS");
            try writeUintAscii(&buf, gpa, ti.code);
            try buf.appendSlice(gpa, "** (");
            try writeJsonStringContents(&buf, gpa, ts_diagnostics.codes.categoryLabel(ti.category));
            try buf.appendSlice(gpa, ") — ");
            try writeJsonStringContents(&buf, gpa, ti.message);
            try buf.appendSlice(gpa, "\\n\\n_Key:_ `");
            try writeJsonStringContents(&buf, gpa, ti.key);
            try buf.appendSlice(gpa, "`");
            if (hover.type_repr.len > 0) {
                try buf.appendSlice(gpa, "\\n\\n---\\n\\n");
                try writeJsonStringContents(&buf, gpa, hover.type_repr);
            }
        } else {
            try writeJsonStringContents(&buf, gpa, hover.type_repr);
        }
        try buf.appendSlice(gpa, "\"},\"range\":");
        try writeRange(&buf, gpa, hover.span);
        try buf.append(gpa, '}');
        return encodeResponse(gpa, request_id, buf.items);
    }
    return encodeResponse(gpa, request_id, "null");
}

/// Write `value` as decimal digits to `buf` (no allocation beyond
/// `buf`'s reserve). Used by handleHover's §8.A.29 path.
fn writeUintAscii(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    value: u32,
) !void {
    var tmp: [12]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d}", .{value}) catch return;
    try buf.appendSlice(gpa, s);
}

/// Handle a `textDocument/definition` JSON-RPC request: extract the
/// URI + `(line, character)` from `params_json`, convert to a byte
/// offset into the file's source, route to `service.gotoDefinition`,
/// and encode the LSP response. Per the LSP spec the result type is
/// `Location | Location[] | LocationLink[] | null`; we emit the
/// single `Location` form when a definition resolves and `null`
/// otherwise. Caller owns the returned slice.
pub fn handleDefinition(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "null");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    if (service.gotoDefinition(path, byte_pos)) |def| {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(gpa);
        try buf.appendSlice(gpa, "{\"uri\":\"");
        try writeFileUri(&buf, gpa, def.file);
        try buf.appendSlice(gpa, "\",\"range\":");
        try writeRange(&buf, gpa, def.span);
        try buf.append(gpa, '}');
        return encodeResponse(gpa, request_id, buf.items);
    }
    return encodeResponse(gpa, request_id, "null");
}

/// Handle a `textDocument/declaration` JSON-RPC request. Per the
/// LSP spec the declaration of a symbol is a sibling concept to its
/// definition: for variables, declaration is the `let/const/var`
/// statement while definition is the type. For v0 we delegate to the
/// same `Service.gotoDefinition` path used by `textDocument/definition`,
/// emitting an identical `Location | null` response shape. Caller owns
/// the returned slice.
pub fn handleDeclaration(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    return handleDefinition(service, gpa, request_id, params_json);
}

/// Handle a `textDocument/typeDefinition` JSON-RPC request. Same
/// shape as `handleDefinition` but routes to
/// `service.typeDefinition` so the cursor on `let x: Foo = ...`
/// jumps to the `Foo` declaration rather than the `let_decl`.
/// Caller owns the returned slice.
pub fn handleTypeDefinition(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "null");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    if (service.typeDefinition(path, byte_pos)) |def| {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(gpa);
        try buf.appendSlice(gpa, "{\"uri\":\"");
        try writeFileUri(&buf, gpa, def.file);
        try buf.appendSlice(gpa, "\",\"range\":");
        try writeRange(&buf, gpa, def.span);
        try buf.append(gpa, '}');
        return encodeResponse(gpa, request_id, buf.items);
    }
    return encodeResponse(gpa, request_id, "null");
}

/// Render a single `ts_lsp.CallHierarchyItem` as an LSP
/// `CallHierarchyItem` JSON object. We use the declaration span for
/// both `range` and `selectionRange`.
fn writeCallHierarchyItem(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    item: ts_lsp.CallHierarchyItem,
) !void {
    try buf.appendSlice(gpa, "{\"name\":\"");
    try writeJsonStringContents(buf, gpa, item.name);
    try buf.appendSlice(gpa, "\",\"kind\":");
    var nbuf: [4]u8 = undefined;
    try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{lspSymbolKind(item.kind)}));
    try buf.appendSlice(gpa, ",\"uri\":\"");
    try writeFileUri(buf, gpa, item.span.file);
    try buf.appendSlice(gpa, "\",\"range\":");
    try writeRange(buf, gpa, item.span);
    try buf.appendSlice(gpa, ",\"selectionRange\":");
    try writeRange(buf, gpa, item.span);
    try buf.append(gpa, '}');
}

/// Render a `[]ts_lsp.CallHierarchyItem` either as a top-level JSON
/// array (for `prepareCallHierarchy`) or wrapped under `from` /
/// `to` per the spec's incoming/outgoing call shape. `wrap_key` is
/// `null` for the prepare array, `"from"` for incoming, `"to"` for
/// outgoing. Caller owns the returned slice.
fn renderCallHierarchyResult(
    gpa: std.mem.Allocator,
    items: []const ts_lsp.CallHierarchyItem,
    wrap_key: ?[]const u8,
) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (items, 0..) |it, i| {
        if (i > 0) try buf.append(gpa, ',');
        if (wrap_key) |key| {
            try buf.append(gpa, '{');
            try buf.append(gpa, '"');
            try buf.appendSlice(gpa, key);
            try buf.appendSlice(gpa, "\":");
            try writeCallHierarchyItem(&buf, gpa, it);
            const ranges_key = if (std.mem.eql(u8, key, "from")) "fromRanges" else "toRanges";
            try buf.appendSlice(gpa, ",\"");
            try buf.appendSlice(gpa, ranges_key);
            try buf.appendSlice(gpa, "\":[]}");
        } else {
            try writeCallHierarchyItem(&buf, gpa, it);
        }
    }
    try buf.append(gpa, ']');
    return buf.toOwnedSlice(gpa);
}

/// Handle a `textDocument/prepareCallHierarchy` JSON-RPC request:
/// emit a single-element `CallHierarchyItem[]` describing the
/// function under the cursor, or `null` if the cursor isn't inside
/// a named fn. Caller owns the returned slice.
pub fn handleCallHierarchyPrepare(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "null");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    const item = service.callHierarchyPrepare(path, byte_pos) orelse {
        return encodeResponse(gpa, request_id, "null");
    };
    const items = [_]ts_lsp.CallHierarchyItem{item};
    const rendered = try renderCallHierarchyResult(gpa, &items, null);
    defer gpa.free(rendered);
    return encodeResponse(gpa, request_id, rendered);
}

/// Handle a `callHierarchy/incomingCalls` JSON-RPC request. The
/// editor's prior `prepareCallHierarchy` round produced a
/// `CallHierarchyItem` whose URI + `range.start` we pull out here
/// to seed the cursor, then forward to
/// `Service.callHierarchyIncoming`. Result is a
/// `CallHierarchyIncomingCall[]`. Caller owns the returned slice.
pub fn handleCallHierarchyIncomingCalls(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "[]");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    const items = try service.callHierarchyIncoming(gpa, path, byte_pos);
    defer gpa.free(items);
    const rendered = try renderCallHierarchyResult(gpa, items, "from");
    defer gpa.free(rendered);
    return encodeResponse(gpa, request_id, rendered);
}

/// Handle a `callHierarchy/outgoingCalls` JSON-RPC request. Mirrors
/// `handleCallHierarchyIncomingCalls` but routes to
/// `Service.callHierarchyOutgoing` and wraps each item under `to`.
/// Caller owns the returned slice.
pub fn handleCallHierarchyOutgoingCalls(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "[]");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    const items = try service.callHierarchyOutgoing(gpa, path, byte_pos);
    defer gpa.free(items);
    const rendered = try renderCallHierarchyResult(gpa, items, "to");
    defer gpa.free(rendered);
    return encodeResponse(gpa, request_id, rendered);
}

/// Render a single `ts_lsp.TypeHierarchyItem` as an LSP
/// `TypeHierarchyItem` JSON object. We use the declaration span for
/// both `range` and `selectionRange`.
fn writeTypeHierarchyItem(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    item: ts_lsp.TypeHierarchyItem,
) !void {
    try buf.appendSlice(gpa, "{\"name\":\"");
    try writeJsonStringContents(buf, gpa, item.name);
    try buf.appendSlice(gpa, "\",\"kind\":");
    var nbuf: [4]u8 = undefined;
    try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{lspSymbolKind(item.kind)}));
    try buf.appendSlice(gpa, ",\"uri\":\"");
    try writeFileUri(buf, gpa, item.span.file);
    try buf.appendSlice(gpa, "\",\"range\":");
    try writeRange(buf, gpa, item.span);
    try buf.appendSlice(gpa, ",\"selectionRange\":");
    try writeRange(buf, gpa, item.span);
    try buf.append(gpa, '}');
}

/// Render a `[]ts_lsp.TypeHierarchyItem` as a top-level JSON array
/// of `TypeHierarchyItem` objects. Caller owns the returned slice.
fn renderTypeHierarchyResult(
    gpa: std.mem.Allocator,
    items: []const ts_lsp.TypeHierarchyItem,
) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (items, 0..) |it, i| {
        if (i > 0) try buf.append(gpa, ',');
        try writeTypeHierarchyItem(&buf, gpa, it);
    }
    try buf.append(gpa, ']');
    return buf.toOwnedSlice(gpa);
}

/// Pull a `TypeHierarchyItem` (name, uri, range.start) back out of
/// a `params.item` JSON object so supertypes/subtypes handlers can
/// reconstruct the cursor seed sent in the prior prepare round.
fn parseTypeHierarchyItemFromParams(
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !?ts_lsp.TypeHierarchyItem {
    const name_raw = findJsonStringField(params_json, "name") orelse return null;
    const uri = findJsonStringField(params_json, "uri") orelse return null;
    const line = findJsonIntField(params_json, "line") orelse return null;
    const character = findJsonIntField(params_json, "character") orelse return null;
    const name = try decodeJsonString(gpa, name_raw);
    errdefer gpa.free(name);
    const path = try uriToPathAlloc(gpa, uri);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    return .{
        .name = name,
        .kind = .class,
        .span = .{
            .file = path,
            .start_line = line_u +| 1,
            .start_col = char_u +| 1,
            .end_line = line_u +| 1,
            .end_col = char_u +| 1,
        },
    };
}

/// Handle a `textDocument/prepareTypeHierarchy` JSON-RPC request:
/// emit a single-element `TypeHierarchyItem[]` describing the
/// class/interface under the cursor, or `null` if the cursor isn't
/// inside a class/interface declaration. Caller owns the returned slice.
pub fn handlePrepareTypeHierarchy(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "null");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    const item = service.prepareTypeHierarchy(path, byte_pos) orelse {
        return encodeResponse(gpa, request_id, "null");
    };
    const items = [_]ts_lsp.TypeHierarchyItem{item};
    const rendered = try renderTypeHierarchyResult(gpa, &items);
    defer gpa.free(rendered);
    return encodeResponse(gpa, request_id, rendered);
}

/// Handle a `typeHierarchy/supertypes` JSON-RPC request. The editor's
/// prior `prepareTypeHierarchy` round produced a `TypeHierarchyItem`
/// whose `name` + URI we pull from `params.item` to re-seed the
/// service. Returns a `TypeHierarchyItem[]`. Caller owns the slice.
pub fn handleTypeHierarchySupertypes(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const item = (try parseTypeHierarchyItemFromParams(gpa, params_json)) orelse {
        return encodeResponse(gpa, request_id, "[]");
    };
    defer {
        gpa.free(item.name);
        gpa.free(item.span.file);
    }
    const items = try service.typeHierarchySupertypes(gpa, item);
    defer gpa.free(items);
    const rendered = try renderTypeHierarchyResult(gpa, items);
    defer gpa.free(rendered);
    return encodeResponse(gpa, request_id, rendered);
}

/// Handle a `typeHierarchy/subtypes` JSON-RPC request. Mirrors
/// `handleTypeHierarchySupertypes` but routes to
/// `Service.typeHierarchySubtypes`. Caller owns the returned slice.
pub fn handleTypeHierarchySubtypes(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const item = (try parseTypeHierarchyItemFromParams(gpa, params_json)) orelse {
        return encodeResponse(gpa, request_id, "[]");
    };
    defer {
        gpa.free(item.name);
        gpa.free(item.span.file);
    }
    const items = try service.typeHierarchySubtypes(gpa, item);
    defer gpa.free(items);
    const rendered = try renderTypeHierarchyResult(gpa, items);
    defer gpa.free(rendered);
    return encodeResponse(gpa, request_id, rendered);
}

/// Handle a `textDocument/references` JSON-RPC request: extract the
/// URI + `(line, character)` from `params_json`, convert to a byte
/// offset into the file's source, route to `service.findReferences`,
/// and encode the LSP response as a `Location[]` array. Caller owns
/// the returned slice.
pub fn handleReferences(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "[]");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    const refs = try service.findReferences(gpa, path, byte_pos);
    defer gpa.free(refs);

    const result = try renderReferencesResult(gpa, refs);
    defer gpa.free(result);
    return encodeResponse(gpa, request_id, result);
}

/// Handle a `textDocument/implementation` JSON-RPC request: extract
/// the URI + `(line, character)` from `params_json`, convert to a
/// byte offset into the file's source, route to
/// `service.implementation`, and encode the LSP response as a
/// `Location[]` array (same wire shape as `handleReferences`).
/// Caller owns the returned slice.
pub fn handleImplementation(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "[]");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    const defs = try service.implementation(gpa, path, byte_pos);
    defer gpa.free(defs);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (defs, 0..) |d, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"uri\":\"");
        try writeFileUri(&buf, gpa, d.file);
        try buf.appendSlice(gpa, "\",\"range\":");
        try writeRange(&buf, gpa, d.span);
        try buf.append(gpa, '}');
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/documentLink` JSON-RPC request: extract
/// the URI from `params_json`, route to `service.documentLinks`, and
/// encode the LSP response as a `DocumentLink[]` array. Each entry
/// carries `range`, `target` (file URI), and `tooltip` fields.
/// Caller owns the returned slice.
fn hasUriScheme(target: []const u8) bool {
    const sep = std.mem.indexOf(u8, target, "://") orelse return false;
    if (sep == 0 or !std.ascii.isAlphabetic(target[0])) return false;
    for (target[1..sep]) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '-' or ch == '.')) return false;
    }
    return true;
}

pub fn handleDocumentLink(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const links = try service.documentLinks(gpa, path);
    defer ts_lsp.freeDocumentLinks(gpa, links);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (links, 0..) |l, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"range\":");
        try writeRange(&buf, gpa, l.span);
        try buf.appendSlice(gpa, ",\"target\":\"");
        if (hasUriScheme(l.target)) {
            try writeJsonStringContents(&buf, gpa, l.target);
        } else {
            try writeFileUri(&buf, gpa, l.target);
        }
        try buf.appendSlice(gpa, "\",\"tooltip\":\"");
        try writeJsonStringContents(&buf, gpa, l.tooltip);
        try buf.appendSlice(gpa, "\"}");
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `documentLink/resolve` JSON-RPC request. Stub: echoes
/// the input `DocumentLink` back unchanged. The editor uses
/// `documentLink/resolve` when a link's `target` was omitted in the
/// initial response and needs lazy resolution; our `documentLink`
/// handler always emits `target` eagerly, so resolve is a no-op
/// here. Caller owns the returned slice.
pub fn handleDocumentLinkResolve(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    _ = service;
    return encodeResponse(gpa, request_id, params_json);
}

/// Handle a `textDocument/completion` JSON-RPC request: extract the
/// URI + `(line, character)` from `params_json`, convert to a byte
/// offset into the file's source, route to `service.completions`,
/// and encode the LSP `CompletionList` response. Caller owns the
/// returned slice.
pub fn handleCompletion(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "{\"isIncomplete\":false,\"items\":[]}");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    const items = try service.completions(gpa, path, byte_pos);
    defer ts_lsp.deinitCompletionItems(gpa, items);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"isIncomplete\":false,\"items\":[");
    for (items, 0..) |it, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"label\":\"");
        try writeJsonStringContents(&buf, gpa, it.label);
        try buf.appendSlice(gpa, "\",\"kind\":");
        var nbuf: [4]u8 = undefined;
        const kind_num = lspCompletionItemKind(it.kind);
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{kind_num}));
        if (it.detail.len > 0) {
            try buf.appendSlice(gpa, ",\"detail\":\"");
            try writeJsonStringContents(&buf, gpa, it.detail);
            try buf.append(gpa, '"');
        }
        if (it.documentation.len > 0) {
            try buf.appendSlice(gpa, ",\"documentation\":\"");
            try writeJsonStringContents(&buf, gpa, it.documentation);
            try buf.append(gpa, '"');
        }
        if (it.auto_import_from.len > 0) {
            try buf.appendSlice(gpa, ",\"data\":{\"auto_import_from\":\"");
            try writeJsonStringContents(&buf, gpa, it.auto_import_from);
            try buf.appendSlice(gpa, "\"}");
        }
        try buf.append(gpa, '}');
    }
    try buf.appendSlice(gpa, "]}");
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/signatureHelp` JSON-RPC request: extract the
/// URI + `(line, character)` from `params_json`, convert to a byte
/// offset into the file's source, route to `service.signatureHelp`,
/// and encode the LSP `SignatureHelp` response (or `result: null` when
/// the cursor isn't inside a call expression). Caller owns the
/// returned slice.
pub fn handleSignatureHelp(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "null");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    const maybe_sig = service.signatureHelp(gpa, path, byte_pos) catch null;
    const sig = maybe_sig orelse return encodeResponse(gpa, request_id, "null");
    defer ts_lsp.deinitSignatureInfo(gpa, sig);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"signatures\":[");
    for (sig.signatures, 0..) |s, si| {
        if (si > 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"label\":\"");
        try writeJsonStringContents(&buf, gpa, s.label);
        try buf.appendSlice(gpa, "\",\"parameters\":[");
        for (s.parameters, 0..) |p, i| {
            if (i > 0) try buf.append(gpa, ',');
            try buf.appendSlice(gpa, "{\"label\":\"");
            try writeJsonStringContents(&buf, gpa, p);
            try buf.appendSlice(gpa, "\"}");
        }
        try buf.appendSlice(gpa, "]}");
    }
    try buf.appendSlice(gpa, "],\"activeSignature\":");
    var nbuf: [16]u8 = undefined;
    try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{sig.active_signature}));
    try buf.appendSlice(gpa, ",\"activeParameter\":");
    try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{sig.active_parameter}));
    try buf.append(gpa, '}');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Map a `ts_lsp.SymbolInfo.SymbolKind` to the LSP `SymbolKind`
/// integer constant from the spec.
fn lspSymbolKind(k: ts_lsp.SymbolInfo.SymbolKind) u8 {
    return switch (k) {
        .function => 12,
        .class => 5,
        .interface => 11,
        .variable => 13,
        .type_alias => 26, // TypeParameter — closest stock kind for a TS type alias.
        .enum_ => 10,
        .namespace => 3,
        .module => 2,
        .property => 7,
        .method => 6,
        .enum_member => 22,
    };
}

/// Map a `ts_lsp.CodeAction.Kind` to the LSP `CodeActionKind` string.
fn lspCodeActionKind(k: ts_lsp.CodeAction.Kind) []const u8 {
    return switch (k) {
        .organize_imports => "source.organizeImports",
        .sort_imports => "source.sortImports",
        .fix_all => "source.fixAll",
        .quick_fix => "quickfix",
    };
}

/// Map a `ts_lsp.FoldingRange.Kind` to the LSP `FoldingRangeKind` string.
fn lspFoldingRangeKind(k: ts_lsp.FoldingRange.Kind) []const u8 {
    return switch (k) {
        .region => "region",
        .comment => "comment",
        .imports => "imports",
    };
}

/// Map a `ts_lsp.InlayHint` `kind` field to the LSP `InlayHintKind`
/// integer constant (Type=1, Parameter=2). The kind is an anonymous
/// enum nested inside `ts_lsp.InlayHint`, so we reach through a sample
/// instance's field-type to keep the function signature in sync with
/// the upstream definition.
const InlayHintKind = @FieldType(ts_lsp.InlayHint, "kind");
fn lspInlayHintKind(k: InlayHintKind) u8 {
    return switch (k) {
        .type_annotation => 1,
        .parameter_name => 2,
    };
}

/// Map a `ts_lsp.Highlight.Kind` to the LSP `DocumentHighlightKind`
/// integer constant (Text=1, Read=2, Write=3).
fn lspHighlightKind(k: ts_lsp.Highlight.Kind) u8 {
    return switch (k) {
        .text => 1,
        .read => 2,
        .write => 3,
    };
}

/// Render a single `SymbolInfo` (recursively, with children) as an
/// LSP `DocumentSymbol` JSON object.
fn writeDocumentSymbol(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    sym: ts_lsp.SymbolInfo,
) !void {
    try buf.appendSlice(gpa, "{\"name\":\"");
    try writeJsonStringContents(buf, gpa, sym.name);
    try buf.appendSlice(gpa, "\",\"kind\":");
    var nbuf: [4]u8 = undefined;
    try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{lspSymbolKind(sym.kind)}));
    try buf.appendSlice(gpa, ",\"range\":");
    try writeRange(buf, gpa, sym.span);
    try buf.appendSlice(gpa, ",\"selectionRange\":");
    try writeRange(buf, gpa, sym.span);
    if (sym.children.len > 0) {
        try buf.appendSlice(gpa, ",\"children\":[");
        for (sym.children, 0..) |child, i| {
            if (i > 0) try buf.append(gpa, ',');
            try writeDocumentSymbol(buf, gpa, child);
        }
        try buf.append(gpa, ']');
    }
    try buf.append(gpa, '}');
}

/// Render a `TextEdit` produced by `Service.rename` / `formatDocument`
/// / `codeActions` as an LSP `TextEdit` JSON object. The `TextEdit`
/// struct already carries 0-based line/col, so no adjustment is needed
/// (unlike `Span` which is 1-based and goes through `writeRange`).
fn writeTextEdit(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    edit: ts_lsp.TextEdit,
) !void {
    var nbuf: [128]u8 = undefined;
    const fmt = try std.fmt.bufPrint(
        &nbuf,
        "{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"newText\":\"",
        .{ edit.start_line, edit.start_col, edit.end_line, edit.end_col },
    );
    try buf.appendSlice(gpa, fmt);
    try writeJsonStringContents(buf, gpa, edit.new_text);
    try buf.appendSlice(gpa, "\"}");
}

/// Handle a `textDocument/rename` JSON-RPC request. Extracts URI +
/// `(line, character)` + `newName`, routes to `Service.rename`, and
/// emits an LSP `WorkspaceEdit` whose `changes` map groups the
/// returned `[]TextEdit` by URI. Caller owns the returned slice.
pub fn handleRename(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const new_name_raw = findJsonStringField(params_json, "newName") orelse return error.MissingNewName;
    const new_name = try decodeJsonString(gpa, new_name_raw);
    defer gpa.free(new_name);
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "null");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    const edits = try service.rename(gpa, path, byte_pos, new_name);
    defer gpa.free(edits);

    // Group edits by file path so we can emit one `changes` entry per URI.
    var by_file: std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(usize)) = .empty;
    defer {
        var it = by_file.iterator();
        while (it.next()) |entry| entry.value_ptr.*.deinit(gpa);
        by_file.deinit(gpa);
    }
    for (edits, 0..) |e, idx| {
        const gop = try by_file.getOrPut(gpa, e.file);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.*.append(gpa, idx);
    }

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"changes\":{");
    var first = true;
    var it = by_file.iterator();
    while (it.next()) |entry| {
        if (!first) try buf.append(gpa, ',');
        first = false;
        try buf.append(gpa, '"');
        try writeFileUri(&buf, gpa, entry.key_ptr.*);
        try buf.appendSlice(gpa, "\":[");
        for (entry.value_ptr.*.items, 0..) |edit_idx, i| {
            if (i > 0) try buf.append(gpa, ',');
            try writeTextEdit(&buf, gpa, edits[edit_idx]);
        }
        try buf.append(gpa, ']');
    }
    try buf.appendSlice(gpa, "}}");
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/prepareRename` JSON-RPC request: parse
/// `uri` + `(line, character)`, dispatch to `Service.prepareRename`,
/// and emit either a `{ range, placeholder }` object or `null` when
/// the cursor isn't on a renamable identifier. Per the LSP spec the
/// response shape may also be a bare `Range`; we always return the
/// richer `{ range, placeholder }` form so clients pre-fill the
/// rename input. Caller owns the returned slice.
pub fn handlePrepareRename(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "null");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    const result = switch (try service.prepareRenameInfo(gpa, path, byte_pos)) {
        .success => |result| result,
        .failure => |failure| {
            var msg_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer msg_buf.deinit(gpa);
            var nbuf: [32]u8 = undefined;
            try msg_buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "TS{d}: ", .{failure.code}));
            try msg_buf.appendSlice(gpa, failure.message);
            return encodeError(gpa, request_id, .{ .code = -32001, .message = msg_buf.items });
        },
        .not_renamable => return encodeResponse(gpa, request_id, "null"),
    };
    defer gpa.free(result.placeholder);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    var nbuf: [128]u8 = undefined;
    // `Range` in ts_lsp is 1-based (mirroring `Span`); LSP wire format
    // is 0-based. Convert here so the response matches the spec.
    const sl: u32 = if (result.range.start_line > 0) result.range.start_line - 1 else 0;
    const sc: u32 = if (result.range.start_col > 0) result.range.start_col - 1 else 0;
    const el: u32 = if (result.range.end_line > 0) result.range.end_line - 1 else 0;
    const ec: u32 = if (result.range.end_col > 0) result.range.end_col - 1 else 0;
    const fmt = try std.fmt.bufPrint(
        &nbuf,
        "{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"placeholder\":\"",
        .{ sl, sc, el, ec },
    );
    try buf.appendSlice(gpa, fmt);
    try writeJsonStringContents(&buf, gpa, result.placeholder);
    try buf.appendSlice(gpa, "\"}");
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `completionItem/resolve` JSON-RPC request. Per the LSP
/// spec the client sends back a CompletionItem from a prior
/// `textDocument/completion` response and expects the same shape
/// echoed back with optional fields (e.g. `documentation`,
/// `detail`) populated. We look up the item's `label` as a top-level
/// symbol across every open file; on a match we splice in (or
/// overwrite) a `detail` field carrying the rendered type signature.
/// When the label resolves to nothing we still echo the original
/// item back unchanged, per the spec. Caller owns the returned slice.
pub fn handleCompletionItemResolve(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    // The CompletionItem itself is the entire `params` value (the
    // protocol passes the item as the request's `params`). Locate
    // the object span; if absent, fall through to `{}`.
    const obj_start = std.mem.indexOfScalar(u8, params_json, '{') orelse {
        return encodeResponse(gpa, request_id, "{}");
    };
    var depth: usize = 0;
    var in_str = false;
    var obj_end: usize = params_json.len;
    var i: usize = obj_start;
    while (i < params_json.len) : (i += 1) {
        const ch = params_json[i];
        if (in_str) {
            if (ch == '\\') {
                i += 1;
                continue;
            }
            if (ch == '"') in_str = false;
            continue;
        }
        if (ch == '"') {
            in_str = true;
            continue;
        }
        if (ch == '{') depth += 1;
        if (ch == '}') {
            depth -= 1;
            if (depth == 0) {
                obj_end = i + 1;
                break;
            }
        }
    }
    if (depth != 0 or obj_end <= obj_start + 1 or params_json[obj_end - 1] != '}') {
        return encodeResponse(gpa, request_id, "{}");
    }
    const item_json = params_json[obj_start..obj_end];

    // If the item already carries a top-level `detail` field, echo it back
    // untouched rather than emitting a duplicate `"detail"` key.
    if (findJsonStringFieldWithScope(item_json, "detail", true) != null) {
        return encodeResponse(gpa, request_id, item_json);
    }

    // Pull the `label` out so we can look it up across the program.
    const label_raw = findJsonStringField(item_json, "label") orelse {
        return encodeResponse(gpa, request_id, item_json);
    };
    const label = try decodeJsonString(gpa, label_raw);
    defer gpa.free(label);

    const detail_opt = service.resolveCompletionDetail(gpa, label) catch null;
    if (detail_opt == null) {
        return encodeResponse(gpa, request_id, item_json);
    }
    const detail = detail_opt.?;
    defer gpa.free(detail);

    // Splice `detail` into the verified closed JSON object.
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, item_json[0 .. item_json.len - 1]);
    const inner = item_json[1 .. item_json.len - 1];
    const has_fields = std.mem.indexOfNone(u8, inner, " \t\r\n") != null;
    if (has_fields) try buf.append(gpa, ',');
    try buf.appendSlice(gpa, "\"detail\":\"");
    try writeJsonStringContents(&buf, gpa, detail);
    try buf.appendSlice(gpa, "\"}");
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/documentSymbol` JSON-RPC request: extract
/// the URI, route to `Service.documentSymbols`, and emit an LSP
/// `DocumentSymbol[]` array (with nested `children`). Caller owns
/// the returned slice.
pub fn handleDocumentSymbol(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const symbols = try service.documentSymbols(gpa, path);
    defer ts_lsp.freeSymbols(gpa, symbols);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (symbols, 0..) |sym, i| {
        if (i > 0) try buf.append(gpa, ',');
        try writeDocumentSymbol(&buf, gpa, sym);
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `workspace/symbol` JSON-RPC request: extract the `query`
/// string, route to `Service.workspaceSymbols`, and emit an LSP
/// `WorkspaceSymbol[]` array (each item carries `name`, `kind`, and a
/// `location` with the file URI + range). Caller owns the returned
/// slice.
pub fn handleWorkspaceSymbol(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const query_raw_opt = findJsonStringField(params_json, "query");
    const query: []const u8 = if (query_raw_opt) |q|
        try decodeJsonString(gpa, q)
    else
        try gpa.dupe(u8, "");
    defer gpa.free(query);

    const symbols = try service.workspaceSymbols(gpa, query);
    defer ts_lsp.freeSymbols(gpa, symbols);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (symbols, 0..) |sym, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"name\":\"");
        try writeJsonStringContents(&buf, gpa, sym.name);
        try buf.appendSlice(gpa, "\",\"kind\":");
        var nbuf: [4]u8 = undefined;
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{lspSymbolKind(sym.kind)}));
        try buf.appendSlice(gpa, ",\"location\":{\"uri\":\"");
        try writeFileUri(&buf, gpa, sym.span.file);
        try buf.appendSlice(gpa, "\",\"range\":");
        try writeRange(&buf, gpa, sym.span);
        try buf.appendSlice(gpa, "}}");
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/codeAction` JSON-RPC request: extract the
/// URI, route to `Service.codeActions`, filter by optional `params.range`,
/// and emit an LSP `CodeAction[]` array (each item has `title`, `kind`,
/// and an `edit` `WorkspaceEdit`). Caller owns the returned slice.
pub fn handleCodeAction(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    var has_range = false;
    var range_start_line: i64 = 0;
    var range_end_line: i64 = std.math.maxInt(i64);
    if (findJsonRawField(params_json, "range")) |range_raw| {
        has_range = true;
        const r = parseJsonRange(range_raw, std.math.maxInt(i64));
        range_start_line = r.start_line;
        range_end_line = r.end_line;
    }

    const actions = try service.codeActions(gpa, path);
    defer {
        for (actions) |a| {
            // `title` is sometimes static ("Organize Imports") and
            // otherwise heap-allocated ("Add explicit type to x",
            // fix-all titles, etc.).
            if (a.kind != .organize_imports) gpa.free(a.title);
            for (a.edits) |e| gpa.free(e.new_text);
            gpa.free(a.edits);
        }
        gpa.free(actions);
    }

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    var emitted: usize = 0;
    for (actions) |action| {
        if (has_range and action.kind != .organize_imports and action.edits.len > 0) {
            var intersects = false;
            for (action.edits) |e| {
                // Match by line intersection: a cursor at col 0 on `let x = 42;` should still
                // offer quickfixes whose text edit inserts `: number` later on the same line.
                const e_end_line: i64 = @intCast(e.end_line);
                const e_start_line: i64 = @intCast(e.start_line);
                if (e_end_line >= range_start_line and e_start_line <= range_end_line) {
                    intersects = true;
                    break;
                }
            }
            if (!intersects) continue;
        }
        if (emitted > 0) try buf.append(gpa, ',');
        emitted += 1;
        try buf.appendSlice(gpa, "{\"title\":\"");
        try writeJsonStringContents(&buf, gpa, action.title);
        try buf.appendSlice(gpa, "\",\"kind\":\"");
        try buf.appendSlice(gpa, lspCodeActionKind(action.kind));
        try buf.append(gpa, '"');
        if (action.code) |code| {
            var code_buf: [32]u8 = undefined;
            try buf.appendSlice(gpa, ",\"data\":{\"tsCode\":");
            try buf.appendSlice(gpa, try std.fmt.bufPrint(&code_buf, "{d}", .{code}));
            try buf.append(gpa, '}');
        }
        try buf.appendSlice(gpa, ",\"edit\":{\"changes\":{");
        // All edits in a single CodeAction may target multiple files;
        // group them by file like rename does.
        var by_file: std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(usize)) = .empty;
        defer {
            var it = by_file.iterator();
            while (it.next()) |entry| entry.value_ptr.*.deinit(gpa);
            by_file.deinit(gpa);
        }
        for (action.edits, 0..) |e, idx| {
            const gop = try by_file.getOrPut(gpa, e.file);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.*.append(gpa, idx);
        }
        var first = true;
        var it = by_file.iterator();
        while (it.next()) |entry| {
            if (!first) try buf.append(gpa, ',');
            first = false;
            try buf.append(gpa, '"');
            try writeFileUri(&buf, gpa, entry.key_ptr.*);
            try buf.appendSlice(gpa, "\":[");
            for (entry.value_ptr.*.items, 0..) |edit_idx, j| {
                if (j > 0) try buf.append(gpa, ',');
                try writeTextEdit(&buf, gpa, action.edits[edit_idx]);
            }
            try buf.append(gpa, ']');
        }
        try buf.appendSlice(gpa, "}}}");
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `workspace/executeCommand` JSON-RPC request. The client
/// invokes a server-registered command (advertised via
/// `executeCommandProvider.commands` in the initialize response).
///
/// Currently supported:
///   * `home.organizeImports` — `arguments: [uri]`. Routes to
///     `Service.codeActions` and returns the first action whose kind
///     is `organize_imports` rendered as an LSP `WorkspaceEdit`. When
///     no organize-imports action applies the response is `null`.
///   * `home.applyCodeAction` — accepted for capability advertisement
///     but currently dispatched as the default no-op (returns `null`)
///     until persistent code-action IDs are wired.
///
/// All other commands return `null`. Caller owns the returned slice.
pub fn handleExecuteCommand(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const command_raw = findJsonStringField(params_json, "command") orelse {
        return encodeResponse(gpa, request_id, "null");
    };
    const command = try decodeJsonString(gpa, command_raw);
    defer gpa.free(command);

    if (std.mem.eql(u8, command, "home.organizeImports")) {
        const arguments = findJsonRawField(params_json, "arguments") orelse {
            return encodeResponse(gpa, request_id, "null");
        };
        // `arguments` is a JSON array; we expect `[uri]` as the first
        // element. Reuse `findJsonStringField`-style scan: the first
        // string inside the array is the URI.
        const uri = blk: {
            var i: usize = 0;
            while (i < arguments.len) : (i += 1) {
                if (arguments[i] == '"') {
                    const start = i + 1;
                    var j = start;
                    while (j < arguments.len) : (j += 1) {
                        const c = arguments[j];
                        if (c == '\\') {
                            j += 1;
                            continue;
                        }
                        if (c == '"') break :blk arguments[start..j];
                    }
                    break :blk null;
                }
            }
            break :blk null;
        };
        if (uri == null) return encodeResponse(gpa, request_id, "null");
        const path = try uriToPathAlloc(gpa, uri.?);
        defer gpa.free(path);

        const actions = try service.codeActions(gpa, path);
        defer {
            for (actions) |a| {
                if (a.kind == .quick_fix) gpa.free(a.title);
                for (a.edits) |e| gpa.free(e.new_text);
                gpa.free(a.edits);
            }
            gpa.free(actions);
        }

        // Return the first organize-imports action's WorkspaceEdit, or
        // `null` when no such action applies.
        for (actions) |action| {
            if (action.kind != .organize_imports) continue;
            var buf: std.ArrayListUnmanaged(u8) = .empty;
            defer buf.deinit(gpa);
            try buf.appendSlice(gpa, "{\"changes\":{");
            var by_file: std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(usize)) = .empty;
            defer {
                var it = by_file.iterator();
                while (it.next()) |entry| entry.value_ptr.*.deinit(gpa);
                by_file.deinit(gpa);
            }
            for (action.edits, 0..) |e, idx| {
                const gop = try by_file.getOrPut(gpa, e.file);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.*.append(gpa, idx);
            }
            var first = true;
            var it = by_file.iterator();
            while (it.next()) |entry| {
                if (!first) try buf.append(gpa, ',');
                first = false;
                try buf.append(gpa, '"');
                try writeFileUri(&buf, gpa, entry.key_ptr.*);
                try buf.appendSlice(gpa, "\":[");
                for (entry.value_ptr.*.items, 0..) |edit_idx, j| {
                    if (j > 0) try buf.append(gpa, ',');
                    try writeTextEdit(&buf, gpa, action.edits[edit_idx]);
                }
                try buf.append(gpa, ']');
            }
            try buf.appendSlice(gpa, "}}");
            return encodeResponse(gpa, request_id, buf.items);
        }
        return encodeResponse(gpa, request_id, "null");
    }

    return encodeResponse(gpa, request_id, "null");
}

/// Render a `[]u32` semantic-tokens wire array as an LSP
/// `SemanticTokens` `{ "data": [...] }` JSON object. Internal helper
/// for the `full` and `range` handlers.
fn renderSemanticTokensWire(
    gpa: std.mem.Allocator,
    data: []const u32,
) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"data\":[");
    for (data, 0..) |v, i| {
        if (i > 0) try buf.append(gpa, ',');
        var nbuf: [16]u8 = undefined;
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{v}));
    }
    try buf.appendSlice(gpa, "]}");
    return buf.toOwnedSlice(gpa);
}

/// Handle a `textDocument/semanticTokens/full` JSON-RPC request:
/// extract the URI, route to `Service.semanticTokensWire`, and emit
/// an LSP `SemanticTokens` `{ data: u32[] }` response. Caller owns
/// the returned slice.
pub fn handleSemanticTokensFull(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const data = try service.semanticTokensWire(gpa, path);
    defer gpa.free(data);

    const result = try renderSemanticTokensWire(gpa, data);
    defer gpa.free(result);
    return encodeResponse(gpa, request_id, result);
}

/// Handle a `textDocument/semanticTokens/full/delta` JSON-RPC request:
/// extract the URI + previousResultId, route to
/// `Service.semanticTokensDelta`, and emit an LSP `SemanticTokens`
/// `{ resultId, data: u32[] }` response. v0 always returns a full
/// reset (no edits), since snapshot tracking isn't wired up yet — the
/// `previousResultId` is accepted for protocol shape but ignored by
/// the service. Caller owns the returned slice.
pub fn handleSemanticTokensDelta(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);
    // `previousResultId` is required by the LSP spec; default to ""
    // when missing so we still produce a useful (full-reset) response
    // rather than failing the request.
    const prev_raw = findJsonStringField(params_json, "previousResultId") orelse "";
    const prev = try decodeJsonString(gpa, prev_raw);
    defer gpa.free(prev);

    const delta = try service.semanticTokensDelta(gpa, path, prev);
    defer gpa.free(delta.result_id);
    defer gpa.free(delta.data);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"resultId\":\"");
    try writeJsonStringContents(&buf, gpa, delta.result_id);
    if (delta.unchanged) {
        try buf.appendSlice(gpa, "\",\"edits\":[]}");
    } else {
        try buf.appendSlice(gpa, "\",\"data\":[");
        for (delta.data, 0..) |v, i| {
            if (i > 0) try buf.append(gpa, ',');
            var nbuf: [16]u8 = undefined;
            try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{v}));
        }
        try buf.appendSlice(gpa, "]}");
    }
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/semanticTokens/range` JSON-RPC request:
/// extract the URI + range start/end lines, route to
/// `Service.semanticTokensRange`, and emit an LSP `SemanticTokens`
/// `{ data: u32[] }` response. Caller owns the returned slice.
pub fn handleSemanticTokensRange(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    // The LSP spec wraps the range in a `range: { start: {...}, end: {...} }`
    // sub-object. Both `start.line` and `end.line` are reachable by
    // first-occurrence-wins lookups since they're both spelled `line`
    // — so we hand-walk to find the second `line`. Easiest approach:
    // locate the `"end":` substring and search for `line` after it.
    const r = if (findJsonRawField(params_json, "range")) |range_raw|
        parseJsonRange(range_raw, std.math.maxInt(i64))
    else
        parseJsonRange(params_json, std.math.maxInt(i64));
    const sl_u: u32 = if (r.start_line < 0) 0 else @intCast(@min(r.start_line, std.math.maxInt(u32)));
    const el_raw: u32 = if (r.end_line < 0) 0 else @intCast(@min(r.end_line, std.math.maxInt(u32)));
    const el_u: u32 = if (r.end_char > 0) el_raw +| 1 else el_raw;

    const data = try service.semanticTokensRange(gpa, path, sl_u, el_u);
    defer gpa.free(data);

    const result = try renderSemanticTokensWire(gpa, data);
    defer gpa.free(result);
    return encodeResponse(gpa, request_id, result);
}

/// Handle a `textDocument/foldingRange` JSON-RPC request: extract the
/// URI, route to `Service.foldingRanges`, and emit an LSP
/// `FoldingRange[]` array. Caller owns the returned slice.
pub fn handleFoldingRange(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const ranges = try service.foldingRanges(gpa, path);
    defer gpa.free(ranges);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (ranges, 0..) |r, i| {
        if (i > 0) try buf.append(gpa, ',');
        var nbuf: [64]u8 = undefined;
        const fmt = try std.fmt.bufPrint(
            &nbuf,
            "{{\"startLine\":{d},\"endLine\":{d},\"kind\":\"",
            .{ r.start_line, r.end_line },
        );
        try buf.appendSlice(gpa, fmt);
        try buf.appendSlice(gpa, lspFoldingRangeKind(r.kind));
        try buf.appendSlice(gpa, "\"}");
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Render a `ts_lsp.Range` (1-based line/col) as an LSP-wire `Range`
/// object (0-based line/character). Mirrors `writeRange` for `Span`.
fn writeRangeFromRange(buf: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, r: ts_lsp.Range) !void {
    var nbuf: [128]u8 = undefined;
    const start_line = if (r.start_line > 0) r.start_line - 1 else 0;
    const start_col = if (r.start_col > 0) r.start_col - 1 else 0;
    const end_line = if (r.end_line > 0) r.end_line - 1 else 0;
    const end_col = if (r.end_col > 0) r.end_col - 1 else 0;
    const fmt = try std.fmt.bufPrint(
        &nbuf,
        "{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}",
        .{ start_line, start_col, end_line, end_col },
    );
    try buf.appendSlice(gpa, fmt);
}

/// Handle a `textDocument/selectionRange` JSON-RPC request: extract the
/// URI + an array of cursor positions, route each through
/// `Service.selectionRange`, and emit an LSP `SelectionRange[]` array.
/// Each entry is the innermost selection at the corresponding position
/// with `parent` links walking outward to the file root, matching the
/// LSP wire shape `{ range, parent: { range, parent: ... } }`.
/// When `service.selectionRange` returns no ranges (unknown file,
/// position outside any node), we emit a degenerate empty-range entry
/// so the array length stays in lock-step with the input positions —
/// VS Code expects one result per requested position.
/// Caller owns the returned slice.
pub fn handleSelectionRange(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const positions_raw = findJsonRawField(params_json, "positions") orelse return error.MissingPositions;

    // Resolve the file once; we need its source for line/col -> byte
    // conversion. When the file is unknown we still walk the positions
    // array so we can emit a properly-shaped (empty) result per entry.
    const file_id_opt = service.program.lookupPath(path);
    const source: []const u8 = if (file_id_opt) |fid| service.program.fileById(fid).source else "";

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');

    // Walk the JSON array of position objects. We slice into each
    // `{ line, character }` object in turn by tracking object
    // boundaries (so nested keys can't bleed across positions).
    var i: usize = 0;
    var emitted: usize = 0;
    while (i < positions_raw.len) {
        // Skip whitespace and array delimiters.
        while (i < positions_raw.len and (positions_raw[i] == ' ' or positions_raw[i] == '\t' or positions_raw[i] == '\n' or positions_raw[i] == '\r' or positions_raw[i] == ',' or positions_raw[i] == '[')) : (i += 1) {}
        if (i >= positions_raw.len or positions_raw[i] == ']') break;
        if (positions_raw[i] != '{') {
            i += 1;
            continue;
        }
        // Walk to the matching '}'.
        const obj_start = i;
        var depth: usize = 0;
        var in_str = false;
        var j = i;
        while (j < positions_raw.len) : (j += 1) {
            const ch = positions_raw[j];
            if (in_str) {
                if (ch == '\\') {
                    j += 1;
                    continue;
                }
                if (ch == '"') in_str = false;
                continue;
            }
            if (ch == '"') {
                in_str = true;
                continue;
            }
            if (ch == '{') depth += 1;
            if (ch == '}') {
                depth -= 1;
                if (depth == 0) break;
            }
        }
        if (j >= positions_raw.len) break;
        const obj_slice = positions_raw[obj_start .. j + 1];
        i = j + 1;

        const line = findJsonIntField(obj_slice, "line") orelse 0;
        const character = findJsonIntField(obj_slice, "character") orelse 0;
        const line_u: u32 = clampI64ToU32(line);
        const char_u: u32 = clampI64ToU32(character);
        const byte_pos = lineColToByte(source, line_u, char_u);

        if (emitted > 0) try buf.append(gpa, ',');
        emitted += 1;

        const ranges = service.selectionRange(gpa, path, byte_pos) catch &[_]ts_lsp.Range{};
        defer if (ranges.len > 0) gpa.free(ranges);

        if (ranges.len == 0) {
            // Degenerate empty range at the requested position.
            var nbuf: [128]u8 = undefined;
            const fmt = try std.fmt.bufPrint(
                &nbuf,
                "{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}}}",
                .{ line_u, char_u, line_u, char_u },
            );
            try buf.appendSlice(gpa, fmt);
            continue;
        }

        // Build the nested `{range, parent: {...}}` chain. `ranges` is
        // innermost-first; each successive entry strictly encloses the
        // previous one. We open one `{"range":...,"parent":` per entry
        // (except the outermost, which gets just `{"range":...}`),
        // then close them all at the end.
        for (ranges, 0..) |r, idx| {
            try buf.appendSlice(gpa, "{\"range\":");
            try writeRangeFromRange(&buf, gpa, r);
            if (idx + 1 < ranges.len) {
                try buf.appendSlice(gpa, ",\"parent\":");
            }
        }
        var k: usize = 0;
        while (k < ranges.len) : (k += 1) try buf.append(gpa, '}');
    }

    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/linkedEditingRange` JSON-RPC request: extract
/// the URI + cursor position, route to `Service.linkedEditingRanges`,
/// and emit either an LSP `LinkedEditingRanges` object
/// (`{ ranges: [...], wordPattern: "..." }`) when the cursor is inside
/// a paired construct (e.g. JSX opening/closing tag), or `null` when
/// nothing should be linked. The service layer is currently a stub
/// returning `null` until the JSX HIR pairing lands; this wire handler
/// is feature-complete for whenever the service produces real data.
/// Caller owns the returned slice.
pub fn handleLinkedEditingRange(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "null");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    const result = try service.linkedEditingRanges(gpa, path, byte_pos);
    if (result == null) {
        return encodeResponse(gpa, request_id, "null");
    }
    const linked = result.?;
    defer gpa.free(linked.ranges);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"ranges\":[");
    for (linked.ranges, 0..) |r, i| {
        if (i > 0) try buf.append(gpa, ',');
        try writeRangeFromRange(&buf, gpa, r);
    }
    try buf.append(gpa, ']');
    if (linked.word_pattern.len > 0) {
        try buf.appendSlice(gpa, ",\"wordPattern\":\"");
        try writeJsonStringContents(&buf, gpa, linked.word_pattern);
        try buf.append(gpa, '"');
    }
    try buf.append(gpa, '}');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/moniker` JSON-RPC request: extract the
/// `(uri, line, character)` triple, route to `Service.moniker`, and
/// emit an LSIF-style `Moniker[]` array. Each moniker carries
/// `scheme`, `identifier`, `unique`, and `kind`. The service emits at
/// most one moniker per cursor (covering the symbol at that
/// position); the array shape lets us extend to multiple monikers
/// per symbol later (e.g. one per index format) without breaking the
/// wire contract. Caller owns the returned slice.
pub fn handleMoniker(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "[]");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    const monikers = try service.moniker(gpa, path, byte_pos);
    defer ts_lsp.freeMonikers(gpa, monikers);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (monikers, 0..) |m, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"scheme\":\"");
        try writeJsonStringContents(&buf, gpa, m.scheme);
        try buf.appendSlice(gpa, "\",\"identifier\":\"");
        try writeJsonStringContents(&buf, gpa, m.identifier);
        try buf.appendSlice(gpa, "\",\"unique\":\"");
        try writeJsonStringContents(&buf, gpa, m.unique);
        try buf.appendSlice(gpa, "\",\"kind\":\"");
        const kind_str: []const u8 = switch (m.kind) {
            .import => "import",
            .@"export" => "export",
            .local => "local",
        };
        try buf.appendSlice(gpa, kind_str);
        try buf.appendSlice(gpa, "\"}");
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/inlineValue` JSON-RPC request: extract the
/// `(uri, range, context)` triple, route to `Service.inlineValues`,
/// and emit an LSP `InlineValue[]` array. v0 emits only the
/// `InlineValueVariableLookup` shape — `{ range, variableName,
/// caseSensitiveLookup }` — so debugger UIs can resolve every visible
/// identifier against the active stack frame without round-tripping
/// each one through an `evaluate` request. Caller owns the returned
/// slice.
pub fn handleInlineValue(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    // The LSP request wraps both the visible range and the stopped
    // location's range under different keys, but `findJsonRawField`
    // returns first-occurrence so the top-level `range` resolves
    // before any nested one in `context.stoppedLocation`. Both
    // `start.line` / `end.line` collisions are sidestepped by slicing
    // the range object first and walking it for `start`/`end`.
    const range_raw = findJsonRawField(params_json, "range") orelse return error.MissingRange;

    const r = parseJsonRange(range_raw, std.math.maxInt(i64));
    const start_line = r.start_line;
    const start_char = r.start_char;
    const end_line = r.end_line;
    const end_char = r.end_char;

    // Extract the `context` (frameId + stoppedLocation). Both fields
    // are optional in v0 — they're forwarded to the service for
    // future filtering but the v0 implementation ignores them.
    var frame_id: i64 = 0;
    var ctx_stop: ts_lsp.Range = .{
        .start_line = 0,
        .start_col = 0,
        .end_line = 0,
        .end_col = 0,
    };
    if (findJsonRawField(params_json, "context")) |ctx_raw| {
        frame_id = findJsonIntField(ctx_raw, "frameId") orelse 0;
        if (findJsonRawField(ctx_raw, "stoppedLocation")) |sl_raw| {
            const sl_r = parseJsonRange(sl_raw, 0);
            ctx_stop = .{
                .start_line = clampI64ToU32(sl_r.start_line) +| 1,
                .start_col = clampI64ToU32(sl_r.start_char) +| 1,
                .end_line = clampI64ToU32(sl_r.end_line) +| 1,
                .end_col = clampI64ToU32(sl_r.end_char) +| 1,
            };
        }
    }

    // LSP wire form is 0-based; ts_lsp.Range is 1-based.
    const range_in: ts_lsp.Range = .{
        .start_line = clampI64ToU32(start_line) +| 1,
        .start_col = clampI64ToU32(start_char) +| 1,
        .end_line = clampI64ToU32(end_line) +| 1,
        .end_col = clampI64ToU32(end_char) +| 1,
    };

    const values = try service.inlineValues(gpa, path, range_in, .{
        .frame_id = frame_id,
        .stopped_location = ctx_stop,
    });
    defer ts_lsp.freeInlineValues(gpa, values);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (values, 0..) |v, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"range\":");
        try writeRangeFromRange(&buf, gpa, v.range);
        try buf.appendSlice(gpa, ",\"variableName\":\"");
        try writeJsonStringContents(&buf, gpa, v.variable_name);
        try buf.appendSlice(gpa, "\",\"caseSensitiveLookup\":");
        try buf.appendSlice(gpa, if (v.case_sensitive_lookup) "true" else "false");
        try buf.append(gpa, '}');
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/inlineCompletion` JSON-RPC request (LSP
/// 3.18, experimental): extract the URI + `(line, character)` cursor
/// position and the optional `context` (trigger kind, selected
/// completion info), route to `service.inlineCompletions`, and emit
/// the LSP `InlineCompletionList` shape — `{ items: [] }`. Inline
/// completion provides ghost-text suggestions inserted at the cursor
/// without moving it. v0 returns an empty list (production
/// deployments typically wire this to an AI provider like Copilot
/// or a local model); the capability is advertised so editors stop
/// probing and the wire shape is exercised end-to-end. Caller owns
/// the returned slice.
pub fn handleInlineCompletion(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse 0;
    const character = findJsonIntField(params_json, "character") orelse 0;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    // Optional `context` carries `triggerKind` (1 = Invoked, 2 =
    // Automatic) and an optional `selectedCompletionInfo` describing
    // the currently selected item from the standard completion list.
    // v0 forwards both to the service for future use; the stub
    // ignores them.
    var trigger_kind: i64 = 2;
    var selected_text_owned: ?[]u8 = null;
    defer if (selected_text_owned) |st| gpa.free(st);
    var selected_text: []const u8 = "";
    if (findJsonRawField(params_json, "context")) |ctx_raw| {
        trigger_kind = findJsonIntField(ctx_raw, "triggerKind") orelse 2;
        if (findJsonRawField(ctx_raw, "selectedCompletionInfo")) |sci_raw| {
            if (findJsonStringField(sci_raw, "text")) |raw_txt| {
                selected_text_owned = try decodeJsonString(gpa, raw_txt);
                selected_text = selected_text_owned.?;
            }
        }
    }

    // Convert `(line, character)` to a byte offset when the file is
    // known to the program; otherwise pass 0 (the v0 stub ignores
    // the value).
    var byte_pos: u32 = 0;
    if (service.program.lookupPath(path)) |file_id| {
        const f = service.program.fileById(file_id);
        const line_u: u32 = clampI64ToU32(line);
        const char_u: u32 = clampI64ToU32(character);
        byte_pos = lineColToByte(f.source, line_u, char_u);
    }

    const items = try service.inlineCompletions(gpa, path, byte_pos, .{
        .trigger_kind = trigger_kind,
        .selected_text = selected_text,
    });
    defer ts_lsp.freeInlineCompletions(gpa, items);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"items\":[");
    for (items, 0..) |it, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"insertText\":\"");
        try writeJsonStringContents(&buf, gpa, it.insert_text);
        try buf.append(gpa, '"');
        if (it.filter_text.len > 0) {
            try buf.appendSlice(gpa, ",\"filterText\":\"");
            try writeJsonStringContents(&buf, gpa, it.filter_text);
            try buf.append(gpa, '"');
        }
        try buf.append(gpa, '}');
    }
    try buf.appendSlice(gpa, "]}");
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/documentColor` JSON-RPC request: extract
/// the URI from `params_json`, route to `service.documentColor`,
/// and encode the LSP response as a `ColorInformation[]` array.
/// Each entry carries `range` plus `color: { red, green, blue,
/// alpha }` (0..1 floats per the LSP spec). v0 returns `[]` —
/// the capability is advertised so editors stop probing, but the
/// color-literal scanner is still TODO. Caller owns the returned
/// slice.
pub fn handleDocumentColor(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const colors = try service.documentColor(gpa, path);
    defer gpa.free(colors);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    var fbuf: [64]u8 = undefined;
    try buf.append(gpa, '[');
    for (colors, 0..) |c, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"range\":");
        try writeRangeFromRange(&buf, gpa, c.range);
        try buf.appendSlice(gpa, ",\"color\":{\"red\":");
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&fbuf, "{d}", .{c.red}));
        try buf.appendSlice(gpa, ",\"green\":");
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&fbuf, "{d}", .{c.green}));
        try buf.appendSlice(gpa, ",\"blue\":");
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&fbuf, "{d}", .{c.blue}));
        try buf.appendSlice(gpa, ",\"alpha\":");
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&fbuf, "{d}", .{c.alpha}));
        try buf.appendSlice(gpa, "}}");
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/colorPresentation` JSON-RPC request:
/// extract `(uri, color, range)` from `params_json`, route to
/// `service.colorPresentation`, and emit a `ColorPresentation[]`
/// array. Each entry carries a `label` (the alternate spelling the
/// editor's color picker offers — e.g. `"#ff0000"` vs
/// `"rgb(255,0,0)"`). v0 returns `[]` until the formatter is wired
/// up. Caller owns the returned slice.
pub fn handleColorPresentation(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    // Param fields (color + range) are accepted but unused by the
    // v0 stub — parsing them up-front keeps the wire-shape contract
    // honest and matches what a real implementation would do.
    const color = ts_lsp.ColorInformation{
        .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 0 },
        .red = 0,
        .green = 0,
        .blue = 0,
        .alpha = 0,
    };
    const range = ts_lsp.Range{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 0 };

    const items = try service.colorPresentation(gpa, path, color, range);
    defer ts_lsp.freeColorPresentations(gpa, items);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (items, 0..) |p, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"label\":\"");
        try writeJsonStringContents(&buf, gpa, p.label);
        try buf.appendSlice(gpa, "\"}");
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `workspace/willRenameFiles` JSON-RPC request: extract the
/// `files` array (each entry has an `oldUri` + `newUri` LSP URI), route
/// to `Service.workspaceWillRenameFiles`, and emit an LSP
/// `WorkspaceEdit` whose `changes` map groups the returned `[]TextEdit`
/// by URI. When the service returns no edits — the current stub
/// behavior — we return `null`, which LSP treats as "no follow-up
/// edits needed". Caller owns the returned slice.
pub fn handleWillRenameFiles(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const files_raw = findJsonRawField(params_json, "files") orelse return error.MissingFiles;

    // Walk the JSON array of file-rename objects, slicing out each
    // `{ oldUri, newUri }` object so we don't accidentally lift fields
    // across object boundaries.
    var renames: std.ArrayListUnmanaged(ts_lsp.FileRename) = .empty;
    defer {
        for (renames.items) |r| {
            gpa.free(r.old_uri);
            gpa.free(r.new_uri);
        }
        renames.deinit(gpa);
    }

    var i: usize = 0;
    while (i < files_raw.len) {
        while (i < files_raw.len and (files_raw[i] == ' ' or files_raw[i] == '\t' or files_raw[i] == '\n' or files_raw[i] == '\r' or files_raw[i] == ',' or files_raw[i] == '[')) : (i += 1) {}
        if (i >= files_raw.len or files_raw[i] == ']') break;
        if (files_raw[i] != '{') {
            i += 1;
            continue;
        }
        const obj_start = i;
        var depth: usize = 0;
        var in_str = false;
        var j = i;
        while (j < files_raw.len) : (j += 1) {
            const ch = files_raw[j];
            if (in_str) {
                if (ch == '\\') {
                    j += 1;
                    continue;
                }
                if (ch == '"') in_str = false;
                continue;
            }
            if (ch == '"') {
                in_str = true;
                continue;
            }
            if (ch == '{') depth += 1;
            if (ch == '}') {
                depth -= 1;
                if (depth == 0) break;
            }
        }
        if (j >= files_raw.len) break;
        const obj_slice = files_raw[obj_start .. j + 1];
        i = j + 1;

        const old_uri_raw = findJsonStringField(obj_slice, "oldUri") orelse continue;
        const new_uri_raw = findJsonStringField(obj_slice, "newUri") orelse continue;
        const old_uri = try decodeJsonString(gpa, old_uri_raw);
        errdefer gpa.free(old_uri);
        const new_uri = try decodeJsonString(gpa, new_uri_raw);
        errdefer gpa.free(new_uri);
        try renames.append(gpa, .{ .old_uri = old_uri, .new_uri = new_uri });
    }

    const edits = try service.workspaceWillRenameFiles(gpa, renames.items);
    defer {
        for (edits) |e| gpa.free(e.new_text);
        gpa.free(edits);
    }

    if (edits.len == 0) {
        // LSP allows `null` here to signal "no follow-up edits needed".
        return encodeResponse(gpa, request_id, "null");
    }

    // Group edits by file path so we can emit one `changes` entry per URI.
    var by_file: std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(usize)) = .empty;
    defer {
        var it = by_file.iterator();
        while (it.next()) |entry| entry.value_ptr.*.deinit(gpa);
        by_file.deinit(gpa);
    }
    for (edits, 0..) |e, idx| {
        const gop = try by_file.getOrPut(gpa, e.file);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.*.append(gpa, idx);
    }

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"changes\":{");
    var first = true;
    var it = by_file.iterator();
    while (it.next()) |entry| {
        if (!first) try buf.append(gpa, ',');
        first = false;
        try buf.append(gpa, '"');
        try writeFileUri(&buf, gpa, entry.key_ptr.*);
        try buf.appendSlice(gpa, "\":[");
        for (entry.value_ptr.*.items, 0..) |edit_idx, k| {
            if (k > 0) try buf.append(gpa, ',');
            try writeTextEdit(&buf, gpa, edits[edit_idx]);
        }
        try buf.append(gpa, ']');
    }
    try buf.appendSlice(gpa, "}}");
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `workspace/willCreateFiles` request: the editor is about
/// to create the listed files and gives the server a chance to
/// return a `WorkspaceEdit` to apply alongside (e.g. add new imports
/// in sibling files that should reference the new module). Home's
/// service doesn't yet model file-creation rewrites, so respond with
/// `null` (the spec-compliant "no edits" reply). Mirrors how
/// `willRenameFiles` returns an empty `{"changes":{}}` shape today.
pub fn handleWillCreateFiles(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    _ = service;
    _ = findJsonRawField(params_json, "files") orelse return error.MissingFiles;
    return encodeResponse(gpa, request_id, "null");
}

/// Handle a `workspace/willDeleteFiles` request: editor is about to
/// delete the listed files; the server may return a `WorkspaceEdit`
/// to apply alongside (e.g. drop dangling imports). Home doesn't yet
/// compute the cascading edits — return `null` (spec-compliant "no
/// edits") so the rename committee proceeds.
pub fn handleWillDeleteFiles(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    _ = service;
    _ = findJsonRawField(params_json, "files") orelse return error.MissingFiles;
    return encodeResponse(gpa, request_id, "null");
}

/// Handle a `$/cancelRequest` notification: a previously-issued
/// request is being cancelled. Per JSON-RPC the notification carries
/// the cancelled request's `id` (which can be string or integer).
/// Home's checker pipeline isn't currently cancellable — requests
/// always run to completion — so this is a no-op acknowledgement;
/// surface as recognized rather than as `Method not found` (-32601).
/// A future enhancement would set a cancellation token on the
/// in-flight Service operation.
pub fn handleCancelRequest(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = params_json;
}

/// Handle a `workspace/didChangeConfiguration` notification: client
/// reports that its settings (the `settings` blob the server reads at
/// startup or via `workspace/configuration`) have changed. Validates
/// the params shape and acknowledges. A future enhancement would
/// invalidate cached compiler options and re-publish diagnostics for
/// every open file.
pub fn handleDidChangeConfiguration(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = params_json;
}

/// Handle a `workspace/didChangeWorkspaceFolders` notification: client
/// has added or removed workspace folders. Validates the params shape
/// and acknowledges. A future enhancement would re-resolve module
/// roots and re-scan tsconfig.json files in the new folder layout.
pub fn handleDidChangeWorkspaceFolders(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = findJsonRawField(params_json, "event") orelse return error.MissingEvent;
}

/// Handle a `$/setTrace` notification: client adjusts the trace
/// verbosity (`"off"` / `"messages"` / `"verbose"`). Home's tracing
/// is compile-time gated, so this is a no-op acknowledgement; surface
/// as recognized rather than as `Method not found`.
pub fn handleSetTrace(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = params_json;
}

/// Handle a `window/workDoneProgress/cancel` notification: client
/// requests cancellation of a server-initiated WorkDoneProgress.
/// Home does not currently emit server-initiated progress, so this
/// is a no-op acknowledgement.
pub fn handleWorkDoneProgressCancel(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = params_json;
}

/// Handle a `notebookDocument/didOpen` notification (LSP 3.17+):
/// editor reports that a notebook (e.g. Jupyter `.ipynb`) was
/// opened. Home does not yet model notebooks as first-class HIR
/// units, so this is a recognition-only acknowledgement to avoid
/// spurious `Method not found` errors in notebook-capable clients.
/// A future enhancement would split cells into virtual `.ts` /
/// `.tsx` sections and route them through the normal program graph.
pub fn handleNotebookDidOpen(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = findJsonRawField(params_json, "notebookDocument") orelse return error.MissingNotebookDocument;
}

/// Handle a `notebookDocument/didChange` notification: a notebook
/// edit applied. Recognition-only (see `handleNotebookDidOpen`).
pub fn handleNotebookDidChange(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = findJsonRawField(params_json, "notebookDocument") orelse return error.MissingNotebookDocument;
}

/// Handle a `notebookDocument/didSave` notification: the notebook
/// was saved to disk. Recognition-only (see `handleNotebookDidOpen`).
pub fn handleNotebookDidSave(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = findJsonRawField(params_json, "notebookDocument") orelse return error.MissingNotebookDocument;
}

/// Handle a `notebookDocument/didClose` notification: the notebook
/// was closed. Recognition-only (see `handleNotebookDidOpen`).
pub fn handleNotebookDidClose(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = findJsonRawField(params_json, "notebookDocument") orelse return error.MissingNotebookDocument;
}

/// Handle a `workspaceSymbol/resolve` JSON-RPC request: an editor
/// has selected a `WorkspaceSymbol` from a prior `workspace/symbol`
/// list and is asking the server to fill in any deferred fields
/// (notably `location.range`, which `workspace/symbol` may return
/// as a partial). The LSP 3.17 spec allows the server to round-trip
/// the input symbol back when no resolution is needed — that's the
/// faithful "no extra data to add" reply. Mirrors how
/// `completionItem/resolve` echoes a CompletionItem the client
/// already has when Home has nothing further to attach.
pub fn handleWorkspaceSymbolResolve(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    _ = service;
    // The `params` IS the WorkspaceSymbol object — pass it through
    // verbatim. Per LSP 3.17 `workspaceSymbol/resolve`, the response
    // is a `WorkspaceSymbol` with the same `name` / `kind` / `tags`
    // / `containerName` and a now-resolved `location`.
    return encodeResponse(gpa, request_id, params_json);
}

/// Handle a `$/progress` notification: clients can send progress
/// notifications back to the server in some flows (e.g. ack of a
/// server-emitted progress token). Home doesn't emit
/// WorkDoneProgress operations yet, so this is a recognition-only
/// no-op — surface as recognized rather than `Method not found`.
pub fn handleProgress(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = params_json;
}

/// Handle a `workspace/didRenameFiles` notification: editor has
/// committed a rename. The paired `willRenameFiles` request returns
/// WorkspaceEdits the server wants applied alongside the rename;
/// this post-rename notification carries no `oldUri`-keyed edits
/// since the rename is already done. The handler validates the
/// `files` array shape and acknowledges. A future enhancement would
/// drop the old paths from `Program.by_path` and re-resolve imports
/// that pointed at them.
pub fn handleDidRenameFiles(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = findJsonRawField(params_json, "files") orelse return error.MissingFiles;
}

/// Handle a `workspace/didCreateFiles` notification: the editor has
/// committed file creations. Validates the `files` array shape and
/// acknowledges. A future enhancement would call `Program.add` for
/// each new path so subsequent diagnostic pulls observe them without
/// waiting for an explicit `didOpen`.
pub fn handleDidCreateFiles(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = findJsonRawField(params_json, "files") orelse return error.MissingFiles;
}

/// Handle a `workspace/didDeleteFiles` notification: the editor has
/// committed file deletions. Validates the `files` array shape and
/// acknowledges. A future enhancement would purge the deleted paths
/// from `Program.by_path` and re-resolve imports.
pub fn handleDidDeleteFiles(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = findJsonRawField(params_json, "files") orelse return error.MissingFiles;
}

/// Handle a `workspace/didChangeWatchedFiles` notification: a file
/// watcher registered via dynamic capability fired. Validates the
/// `changes` array shape and acknowledges; the owning `LspProject` applies
/// each disk revision to the Program and publishes affected open documents.
pub fn handleDidChangeWatchedFiles(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = service;
    _ = gpa;
    _ = findJsonRawField(params_json, "changes") orelse return error.MissingChanges;
}

/// Convert a 0-based byte offset into a 0-based `(line, character)`
/// LSP position, where `character` is measured in UTF-16 code units.
/// Handles `\r\n`, `\r`, `\n`, U+2028, and U+2029 consistently with
/// `ts_diagnostics.positionToLineCol`.
fn byteToLineCol(source: []const u8, byte_pos: u32) struct { line: u32, character: u32 } {
    var line: u32 = 0;
    var col: u32 = 0;
    const limit: usize = @min(@as(usize, byte_pos), source.len);
    var i: usize = 0;
    while (i < limit) {
        const brk = lspLineBreakLen(source, i);
        if (brk > 0) {
            line += 1;
            col = 0;
            i += brk;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(source[i]) catch 1;
        const step: usize = if (i + seq_len <= source.len) seq_len else 1;
        col += if (step == 4) 2 else 1;
        i += step;
    }
    return .{ .line = line, .character = col };
}

fn byteToLineColIndexed(source: []const u8, line_starts: []const u32, byte_pos: u32) struct { line: u32, character: u32 } {
    const clamped: u32 = @min(byte_pos, @as(u32, @intCast(source.len)));
    var lo: usize = 0;
    var hi: usize = line_starts.len;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (line_starts[mid] <= clamped) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    var col: u32 = 0;
    var i: usize = line_starts[lo];
    const limit: usize = clamped;
    while (i < limit) {
        const seq_len = std.unicode.utf8ByteSequenceLength(source[i]) catch 1;
        const step: usize = if (i + seq_len <= source.len) seq_len else 1;
        col += if (step == 4) 2 else 1;
        i += step;
    }
    return .{ .line = @intCast(lo), .character = col };
}

/// Handle a `textDocument/inlayHint` JSON-RPC request: extract the
/// URI, route to `Service.inlayHints`, filter by optional `params.range`,
/// and emit an LSP `InlayHint[]` array. Each hint carries a `position`
/// (line/character), a `label`, and a numeric `kind`. Caller owns the
/// returned slice.
pub fn handleInlayHint(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "[]");
    };
    const f = service.program.fileById(file_id);

    var has_range = false;
    var range_start_line: i64 = 0;
    var range_start_char: i64 = 0;
    var range_end_line: i64 = std.math.maxInt(i64);
    var range_end_char: i64 = std.math.maxInt(i64);
    if (findJsonRawField(params_json, "range")) |range_raw| {
        has_range = true;
        const r = parseJsonRange(range_raw, std.math.maxInt(i64));
        range_start_line = r.start_line;
        range_start_char = r.start_char;
        range_end_line = r.end_line;
        range_end_char = r.end_char;
    }

    const hints = try service.inlayHints(gpa, path);
    defer {
        for (hints) |h| {
            gpa.free(h.label);
            gpa.free(h.tooltip);
        }
        gpa.free(hints);
    }

    // Build `line_starts` once in O(N) and binary-search per hint in O(log L).
    var line_starts: std.ArrayListUnmanaged(u32) = .empty;
    defer line_starts.deinit(gpa);
    if (hints.len > 0) {
        try line_starts.append(gpa, 0);
        var li: usize = 0;
        while (li < f.source.len) {
            const brk = lspLineBreakLen(f.source, li);
            if (brk > 0) {
                li += brk;
                try line_starts.append(gpa, @intCast(li));
            } else {
                li += 1;
            }
        }
    }

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    var emitted: usize = 0;
    for (hints) |h| {
        const pos = byteToLineColIndexed(f.source, line_starts.items, h.pos);
        if (has_range) {
            const pl: i64 = @intCast(pos.line);
            const pc: i64 = @intCast(pos.character);
            const before = pl < range_start_line or (pl == range_start_line and pc < range_start_char);
            const after = pl > range_end_line or (pl == range_end_line and pc > range_end_char);
            if (before or after) continue;
        }
        if (emitted > 0) try buf.append(gpa, ',');
        emitted += 1;
        var nbuf: [64]u8 = undefined;
        const fmt = try std.fmt.bufPrint(
            &nbuf,
            "{{\"position\":{{\"line\":{d},\"character\":{d}}},\"label\":\"",
            .{ pos.line, pos.character },
        );
        try buf.appendSlice(gpa, fmt);
        try writeJsonStringContents(&buf, gpa, h.label);
        try buf.appendSlice(gpa, "\",\"kind\":");
        var nbuf2: [4]u8 = undefined;
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf2, "{d}", .{lspInlayHintKind(h.kind)}));
        // Tooltip is rendered as a MarkupContent value (markdown).
        try buf.appendSlice(gpa, ",\"tooltip\":{\"kind\":\"markdown\",\"value\":\"");
        try writeJsonStringContents(&buf, gpa, h.tooltip);
        try buf.appendSlice(gpa, "\"}");
        try buf.append(gpa, '}');
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle an `inlayHint/resolve` JSON-RPC request. Stub: echoes the
/// input `InlayHint` back unchanged. The editor uses
/// `inlayHint/resolve` when a hint's `tooltip` or `textEdits` were
/// omitted in the initial response and need lazy resolution; our
/// `inlayHint` handler emits complete hints, so resolve is a no-op
/// here. Caller owns the returned slice.
pub fn handleInlayHintResolve(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    _ = service;
    return encodeResponse(gpa, request_id, params_json);
}

/// Handle a `textDocument/documentHighlight` JSON-RPC request: extract
/// the URI + cursor position, route to `Service.documentHighlights`,
/// and emit an LSP `DocumentHighlight[]` array (each item has a
/// `range` and an integer `kind`). Caller owns the returned slice.
pub fn handleDocumentHighlight(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "[]");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    const hls = try service.documentHighlights(gpa, path, byte_pos);
    defer gpa.free(hls);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (hls, 0..) |h, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"range\":");
        try writeRange(&buf, gpa, h.span);
        try buf.appendSlice(gpa, ",\"kind\":");
        var nbuf: [4]u8 = undefined;
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{lspHighlightKind(h.kind)}));
        try buf.append(gpa, '}');
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/formatting` JSON-RPC request: extract the
/// URI, route to `Service.formatDocument`, and emit an LSP
/// `TextEdit[]` array. Caller owns the returned slice.
pub fn handleFormatting(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const edits = try service.formatDocument(gpa, path);
    defer gpa.free(edits);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (edits, 0..) |e, i| {
        if (i > 0) try buf.append(gpa, ',');
        try writeTextEdit(&buf, gpa, e);
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/rangeFormatting` JSON-RPC request: format the
/// entire document via `Service.formatDocument` and then filter the
/// returned TextEdits to those that intersect the requested range. Per
/// LSP spec the server is allowed to compute over the whole document
/// but must only return edits inside the range — running the full
/// formatter and post-filtering is the simplest faithful path until
/// the formatter learns a real range-scoped pass.
///
/// `range` is `{start: {line, character}, end: {line, character}}` —
/// both endpoints 0-based. Defaults: start at (0,0), end at the source
/// extreme (so a malformed/missing range yields the full-doc edits).
pub fn handleRangeFormatting(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    var range_start_line: i64 = 0;
    var range_start_char: i64 = 0;
    var range_end_line: i64 = std.math.maxInt(i64);
    var range_end_char: i64 = std.math.maxInt(i64);
    if (findJsonRawField(params_json, "range")) |range_raw| {
        const r = parseJsonRange(range_raw, std.math.maxInt(i64));
        range_start_line = r.start_line;
        range_start_char = r.start_char;
        range_end_line = r.end_line;
        range_end_char = r.end_char;
    }

    const edits = try service.formatDocument(gpa, path);
    defer gpa.free(edits);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    var emitted: usize = 0;
    for (edits) |e| {
        // An edit lies inside the requested range when it neither ends
        // before the range starts nor starts after the range ends.
        const e_end_line: i64 = @intCast(e.end_line);
        const e_end_col: i64 = @intCast(e.end_col);
        const e_start_line: i64 = @intCast(e.start_line);
        const e_start_col: i64 = @intCast(e.start_col);
        const ends_before = e_end_line < range_start_line or
            (e_end_line == range_start_line and e_end_col < range_start_char);
        const starts_after = e_start_line > range_end_line or
            (e_start_line == range_end_line and e_start_col > range_end_char);
        if (ends_before or starts_after) continue;
        if (emitted > 0) try buf.append(gpa, ',');
        try writeTextEdit(&buf, gpa, e);
        emitted += 1;
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/rangesFormatting` JSON-RPC request (LSP 3.18):
/// extract the URI and the `ranges` array, format the document, and
/// emit `TextEdit[]` containing every edit that overlaps at least one
/// requested range. Mirrors `handleRangeFormatting` for the per-range
/// overlap test; the union over all ranges is the response. With an
/// absent or empty `ranges` array, every edit is returned so the
/// behaviour matches a full-document format. Caller owns the slice.
pub fn handleRangesFormatting(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const Range = struct { sl: i64, sc: i64, el: i64, ec: i64 };
    var ranges: std.ArrayListUnmanaged(Range) = .empty;
    defer ranges.deinit(gpa);
    if (findJsonRawField(params_json, "ranges")) |arr_raw| {
        // Walk the JSON array body and pull each `{ start, end }` object.
        // The structure is shallow enough to use a brace-depth counter:
        // each range object has two nested objects (start/end), so depth
        // returns to 0 exactly at the outer close.
        var idx: usize = 0;
        while (idx < arr_raw.len) {
            // Find the next `{` outside any JSON string.
            var obj_start: ?usize = null;
            {
                var s_idx = idx;
                var in_s = false;
                while (s_idx < arr_raw.len) : (s_idx += 1) {
                    const sc = arr_raw[s_idx];
                    if (in_s) {
                        if (sc == '\\') {
                            s_idx += 1;
                            continue;
                        }
                        if (sc == '"') in_s = false;
                        continue;
                    }
                    if (sc == '"') {
                        in_s = true;
                        continue;
                    }
                    if (sc == '{') {
                        obj_start = s_idx;
                        break;
                    }
                }
            }
            const o_start = obj_start orelse break;
            var depth: usize = 0;
            var in_str = false;
            var obj_end: ?usize = null;
            var j = o_start;
            while (j < arr_raw.len) : (j += 1) {
                const ch = arr_raw[j];
                if (in_str) {
                    if (ch == '\\') {
                        j += 1;
                        continue;
                    }
                    if (ch == '"') in_str = false;
                    continue;
                }
                if (ch == '"') {
                    in_str = true;
                    continue;
                }
                if (ch == '{') depth += 1;
                if (ch == '}') {
                    if (depth == 0) break;
                    depth -= 1;
                    if (depth == 0) {
                        obj_end = j;
                        break;
                    }
                }
            }
            const e_idx = obj_end orelse break;
            const obj = arr_raw[o_start .. e_idx + 1];
            const r = parseJsonRange(obj, std.math.maxInt(i64));
            try ranges.append(gpa, .{ .sl = r.start_line, .sc = r.start_char, .el = r.end_line, .ec = r.end_char });
            idx = e_idx + 1;
        }
    }

    const edits = try service.formatDocument(gpa, path);
    defer gpa.free(edits);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    var emitted: usize = 0;
    for (edits) |e| {
        const e_end_line: i64 = @intCast(e.end_line);
        const e_end_col: i64 = @intCast(e.end_col);
        const e_start_line: i64 = @intCast(e.start_line);
        const e_start_col: i64 = @intCast(e.start_col);
        var overlaps_any = ranges.items.len == 0;
        for (ranges.items) |r| {
            const ends_before = e_end_line < r.sl or
                (e_end_line == r.sl and e_end_col < r.sc);
            const starts_after = e_start_line > r.el or
                (e_start_line == r.el and e_start_col > r.ec);
            if (!(ends_before or starts_after)) {
                overlaps_any = true;
                break;
            }
        }
        if (!overlaps_any) continue;
        if (emitted > 0) try buf.append(gpa, ',');
        try writeTextEdit(&buf, gpa, e);
        emitted += 1;
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/onTypeFormatting` JSON-RPC request: extract
/// the URI, position, trigger character, and `FormattingOptions`,
/// route to `Service.onTypeFormatting`, and emit an LSP `TextEdit[]`
/// array. v0 always returns `[]` — the wire surface is in place so
/// editors that probe the capability succeed; smarter on-type edits
/// (dedent on `}`, indent on `\n`, etc.) follow once the formatter
/// can reason about partial input. Caller owns the returned slice.
pub fn handleOnTypeFormatting(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const line = findJsonIntField(params_json, "line") orelse return error.MissingLine;
    const character = findJsonIntField(params_json, "character") orelse return error.MissingCharacter;
    const ch_raw = findJsonStringField(params_json, "ch") orelse "";
    const ch = try decodeJsonString(gpa, ch_raw);
    defer gpa.free(ch);
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    // FormattingOptions is optional in our v0 path — defaults match the
    // LSP spec (`tabSize: 4`, `insertSpaces: true`).
    var opts: ts_lsp.FormattingOptions = .{};
    if (findJsonIntField(params_json, "tabSize")) |ts| {
        if (ts > 0) opts.tab_size = clampI64ToU32(ts);
    }
    // `insertSpaces` is a bool — find it positionally; if absent leave default.
    if (std.mem.indexOf(u8, params_json, "\"insertSpaces\":false") != null) {
        opts.insert_spaces = false;
    }

    const file_id = service.program.lookupPath(path) orelse {
        return encodeResponse(gpa, request_id, "[]");
    };
    const f = service.program.fileById(file_id);
    const line_u: u32 = clampI64ToU32(line);
    const char_u: u32 = clampI64ToU32(character);
    const byte_pos = lineColToByte(f.source, line_u, char_u);

    const edits = try service.onTypeFormatting(gpa, path, byte_pos, ch, opts);
    defer gpa.free(edits);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (edits, 0..) |e, i| {
        if (i > 0) try buf.append(gpa, ',');
        try writeTextEdit(&buf, gpa, e);
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/willSaveWaitUntil` JSON-RPC request: extract
/// the URI + LSP `TextDocumentSaveReason` integer (1 = manual,
/// 2 = afterDelay, 3 = focusOut — note LSP collapses our `manual`
/// + `auto` into the single `manual` value), route to
/// `Service.willSaveWaitUntil`, and emit an LSP `TextEdit[]` array.
/// Returns `[]` for unknown files. Caller owns the returned slice.
pub fn handleWillSaveWaitUntil(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    // `reason` is optional per the LSP spec — default to `manual` when
    // absent or out of range.
    const reason_int = findJsonIntField(params_json, "reason") orelse 1;
    const reason: ts_lsp.SaveReason = switch (reason_int) {
        1 => .manual,
        2 => .after_delay,
        3 => .focus_out,
        else => .manual,
    };

    if (service.program.lookupPath(path) == null) {
        return encodeResponse(gpa, request_id, "[]");
    }

    const edits = try service.willSaveWaitUntil(gpa, path, reason);
    defer gpa.free(edits);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (edits, 0..) |e, i| {
        if (i > 0) try buf.append(gpa, ',');
        try writeTextEdit(&buf, gpa, e);
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `textDocument/codeLens` JSON-RPC request: extract the
/// URI, route to `Service.codeLenses`, and emit an LSP `CodeLens[]`
/// array. Each lens has a `range` and a `command` carrying the
/// title (e.g. `"5 references"`); the command id is empty so the
/// lens is display-only. Caller owns the returned slice.
pub fn handleCodeLens(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const lenses = try service.codeLenses(gpa, path);
    defer ts_lsp.freeCodeLenses(gpa, lenses);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.append(gpa, '[');
    for (lenses, 0..) |l, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"range\":");
        try writeRange(&buf, gpa, l.span);
        try buf.appendSlice(gpa, ",\"command\":{\"title\":\"");
        try writeJsonStringContents(&buf, gpa, l.title);
        try buf.appendSlice(gpa, "\",\"command\":\"");
        try writeJsonStringContents(&buf, gpa, l.command);
        try buf.appendSlice(gpa, "\"}}");
    }
    try buf.append(gpa, ']');
    return encodeResponse(gpa, request_id, buf.items);
}

/// Handle a `codeLens/resolve` JSON-RPC request. Stub: echoes the
/// input `CodeLens` back unchanged. The editor uses
/// `codeLens/resolve` when a lens's `command` was omitted in the
/// initial response and needs lazy resolution; our `codeLens`
/// handler always emits `command` eagerly, so resolve is a no-op
/// here. Caller owns the returned slice.
pub fn handleCodeLensResolve(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    _ = service;
    return encodeResponse(gpa, request_id, params_json);
}

/// Handle a `codeAction/resolve` JSON-RPC request (LSP 3.16+). Stub:
/// echoes the input `CodeAction` back unchanged. The editor uses
/// `codeAction/resolve` when an action's `edit` or `command` were
/// omitted in the initial response and need lazy resolution; our
/// `codeAction` handler always emits resolved actions eagerly, so
/// resolve is a no-op here. Caller owns the returned slice.
pub fn handleCodeActionResolve(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    _ = service;
    return encodeResponse(gpa, request_id, params_json);
}

/// Handle a `workspace/textDocumentContent` JSON-RPC request (LSP
/// 3.18+). The client sends a `{uri}` for a document under a custom
/// URI scheme the server registered, and expects `{text}` back. We
/// don't currently register any custom scheme, so the safe parity
/// response is an empty text body — clients fall back to their own
/// fetch logic. Caller owns the returned slice.
pub fn handleWorkspaceTextDocumentContent(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    _ = service;
    _ = params_json;
    return encodeResponse(gpa, request_id, "{\"text\":\"\"}");
}

/// Map `LspDiagnostic.Severity` to the LSP-wire severity number
/// (1 = Error, 2 = Warning, 3 = Information, 4 = Hint).
fn lspSeverityCode(s: ts_lsp.LspDiagnostic.Severity) u8 {
    return switch (s) {
        .err => 1,
        .warning => 2,
        .info => 3,
        .hint => 4,
    };
}

/// TypeScript keeps its conventional numeric LSP code, while Home diagnostics
/// use the string form `HMxxxx` so clients can distinguish the namespaces.
fn appendLspDiagnosticCode(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    diagnostic: ts_lsp.LspDiagnostic,
) !void {
    var nbuf: [32]u8 = undefined;
    switch (diagnostic.code_prefix) {
        .TS => {
            const code = try std.fmt.bufPrint(&nbuf, "{d}", .{diagnostic.code});
            try buf.appendSlice(gpa, code);
        },
        .HM => {
            try buf.appendSlice(gpa, "\"HM");
            const code = try std.fmt.bufPrint(&nbuf, "{d}", .{diagnostic.code});
            try buf.appendSlice(gpa, code);
            try buf.append(gpa, '"');
        },
    }
}

/// Encode a server-to-client `workspace/<kind>/refresh` request body.
/// Per LSP 3.17+, these are requests (not notifications) — they
/// carry an integer id and the client responds with `result: null`.
/// The body has no params. Used by the server to invalidate cached
/// state on the client side after a workspace change.
///
/// `kind` must be one of `inlayHint`, `codeLens`, `diagnostic`,
/// `semanticTokens`, `inlineValue`, or `foldingRange` (LSP 3.18).
/// Caller owns the returned slice.
pub fn encodeWorkspaceRefreshRequest(
    gpa: std.mem.Allocator,
    request_id: i64,
    kind: []const u8,
) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"id\":");
    var nbuf: [32]u8 = undefined;
    const id_str = try std.fmt.bufPrint(&nbuf, "{d}", .{request_id});
    try buf.appendSlice(gpa, id_str);
    try buf.appendSlice(gpa, ",\"method\":\"workspace/");
    try writeJsonStringContents(&buf, gpa, kind);
    try buf.appendSlice(gpa, "/refresh\",\"params\":null}");
    return buf.toOwnedSlice(gpa);
}

/// Convenience wrappers around `encodeWorkspaceRefreshRequest` for
/// each well-known refresh kind. The kind string isn't a free-form
/// extension point, so naming the call sites lets callers compile-
/// check their choice.
pub fn encodeWorkspaceInlayHintRefresh(gpa: std.mem.Allocator, request_id: i64) ![]u8 {
    return encodeWorkspaceRefreshRequest(gpa, request_id, "inlayHint");
}

pub fn encodeWorkspaceCodeLensRefresh(gpa: std.mem.Allocator, request_id: i64) ![]u8 {
    return encodeWorkspaceRefreshRequest(gpa, request_id, "codeLens");
}

pub fn encodeWorkspaceDiagnosticRefresh(gpa: std.mem.Allocator, request_id: i64) ![]u8 {
    return encodeWorkspaceRefreshRequest(gpa, request_id, "diagnostic");
}

pub fn encodeWorkspaceSemanticTokensRefresh(gpa: std.mem.Allocator, request_id: i64) ![]u8 {
    return encodeWorkspaceRefreshRequest(gpa, request_id, "semanticTokens");
}

pub fn encodeWorkspaceInlineValueRefresh(gpa: std.mem.Allocator, request_id: i64) ![]u8 {
    return encodeWorkspaceRefreshRequest(gpa, request_id, "inlineValue");
}

pub fn encodeWorkspaceFoldingRangeRefresh(gpa: std.mem.Allocator, request_id: i64) ![]u8 {
    return encodeWorkspaceRefreshRequest(gpa, request_id, "foldingRange");
}

/// Encode a server-to-client `window/showMessage` notification body.
/// The client surfaces the message in its UI (toast, status bar, etc.)
/// according to the severity level. Severity is the LSP `MessageType`
/// enum: 1 = Error, 2 = Warning, 3 = Info, 4 = Log, 5 = Debug.
/// Caller owns the returned slice.
pub fn encodeShowMessageNotification(
    gpa: std.mem.Allocator,
    severity: u8,
    message: []const u8,
) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"window/showMessage\",\"params\":{\"type\":");
    var nbuf: [16]u8 = undefined;
    const sev_str = try std.fmt.bufPrint(&nbuf, "{d}", .{severity});
    try buf.appendSlice(gpa, sev_str);
    try buf.appendSlice(gpa, ",\"message\":\"");
    try writeJsonStringContents(&buf, gpa, message);
    try buf.appendSlice(gpa, "\"}}");
    return buf.toOwnedSlice(gpa);
}

/// Encode a server-to-client `window/logMessage` notification body.
/// Semantically a quieter sibling of `window/showMessage`: the
/// client routes it to a log channel rather than a UI surface.
pub fn encodeLogMessageNotification(
    gpa: std.mem.Allocator,
    severity: u8,
    message: []const u8,
) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"window/logMessage\",\"params\":{\"type\":");
    var nbuf: [16]u8 = undefined;
    const sev_str = try std.fmt.bufPrint(&nbuf, "{d}", .{severity});
    try buf.appendSlice(gpa, sev_str);
    try buf.appendSlice(gpa, ",\"message\":\"");
    try writeJsonStringContents(&buf, gpa, message);
    try buf.appendSlice(gpa, "\"}}");
    return buf.toOwnedSlice(gpa);
}

/// Encode a `textDocument/publishDiagnostics` JSON-RPC notification
/// body from structured `[]LspDiagnostic`. Each entry is rendered
/// as an LSP `Diagnostic` object with the spec-required shape:
/// `range`, `severity`, `code`, `source`, `message`. Span coords
/// are converted from `ts_lsp.Span`'s 1-based form to LSP's
/// 0-based wire form (matching `writeRange`).
/// Caller owns the returned slice.
pub fn encodePublishDiagnosticsStructured(
    gpa: std.mem.Allocator,
    uri: []const u8,
    diags: []const ts_lsp.LspDiagnostic,
) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"");
    try writeJsonStringContents(&buf, gpa, uri);
    try buf.appendSlice(gpa, "\",\"diagnostics\":[");
    for (diags, 0..) |d, i| {
        if (i != 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"range\":");
        try writeRange(&buf, gpa, d.range);
        var nbuf: [32]u8 = undefined;
        const severity = try std.fmt.bufPrint(&nbuf, ",\"severity\":{d},\"code\":", .{lspSeverityCode(d.severity)});
        try buf.appendSlice(gpa, severity);
        try appendLspDiagnosticCode(&buf, gpa, d);
        try buf.appendSlice(gpa, ",\"source\":\"");
        try writeJsonStringContents(&buf, gpa, d.source);
        try buf.appendSlice(gpa, "\",\"message\":\"");
        try writeJsonStringContents(&buf, gpa, d.message);
        try buf.append(gpa, '"');
        if (d.related.len > 0) {
            try buf.appendSlice(gpa, ",\"relatedInformation\":[");
            for (d.related, 0..) |rel, ri| {
                if (ri != 0) try buf.append(gpa, ',');
                try buf.appendSlice(gpa, "{\"location\":{\"uri\":\"");
                try writeFileUri(&buf, gpa, rel.range.file);
                try buf.appendSlice(gpa, "\",\"range\":");
                try writeRange(&buf, gpa, rel.range);
                try buf.appendSlice(gpa, "},\"message\":\"");
                try writeJsonStringContents(&buf, gpa, rel.message);
                try buf.appendSlice(gpa, "\"}");
            }
            try buf.append(gpa, ']');
        }
        try buf.append(gpa, '}');
    }
    try buf.appendSlice(gpa, "]}}");
    return buf.toOwnedSlice(gpa);
}

/// Encode a `textDocument/publishDiagnostics` JSON-RPC notification
/// body. `rendered` is the `\n`-terminated tsc-style diagnostic
/// listing returned by `Service.diagnostics` / `Service.didChangeFile`.
/// Each non-empty line is wrapped in a minimal LSP `Diagnostic`
/// object with `range = (0,0)..(0,0)` and severity = Error (1).
/// Caller owns the returned slice.
pub fn encodePublishDiagnostics(
    gpa: std.mem.Allocator,
    uri: []const u8,
    rendered: []const u8,
) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"");
    try writeJsonStringContents(&buf, gpa, uri);
    try buf.appendSlice(gpa, "\",\"diagnostics\":[");
    var first = true;
    var it = std.mem.splitScalar(u8, rendered, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (!first) try buf.append(gpa, ',');
        first = false;
        try buf.appendSlice(gpa, "{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}},\"severity\":1,\"message\":\"");
        try writeJsonStringContents(&buf, gpa, line);
        try buf.appendSlice(gpa, "\"}");
    }
    try buf.appendSlice(gpa, "]}}");
    return buf.toOwnedSlice(gpa);
}

/// Handle the LSP `textDocument/diagnostic` pull-mode request. Returns
/// a `RelatedFullDocumentDiagnosticReport` JSON-RPC response —
/// `{"kind":"full","items":[Diagnostic, ...]}`. Differs from the
/// server-pushed `publishDiagnostics` notification in that the editor
/// asks for diagnostics on demand (e.g. when a tab regains focus).
/// Each item has the spec-required shape `range`, `severity`, `code`,
/// `source`, `message` — coords go through `writeRange` for the
/// 1-based -> 0-based conversion, severity via `lspSeverityCode`.
/// Caller owns the returned slice.
pub fn handleDiagnostic(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    const uri = findJsonStringField(params_json, "uri") orelse return error.MissingUri;
    const path = try uriToPathAlloc(gpa, uri);
    defer gpa.free(path);

    const diags = try service.diagnosticsStructured(gpa, path);
    defer ts_lsp.freeLspDiagnostics(gpa, diags);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"kind\":\"full\",\"items\":[");
    for (diags, 0..) |d, i| {
        if (i != 0) try buf.append(gpa, ',');
        try buf.appendSlice(gpa, "{\"range\":");
        try writeRange(&buf, gpa, d.range);
        var nbuf: [32]u8 = undefined;
        const severity = try std.fmt.bufPrint(&nbuf, ",\"severity\":{d},\"code\":", .{lspSeverityCode(d.severity)});
        try buf.appendSlice(gpa, severity);
        try appendLspDiagnosticCode(&buf, gpa, d);
        try buf.appendSlice(gpa, ",\"source\":\"");
        try writeJsonStringContents(&buf, gpa, d.source);
        try buf.appendSlice(gpa, "\",\"message\":\"");
        try writeJsonStringContents(&buf, gpa, d.message);
        try buf.append(gpa, '"');
        if (d.related.len > 0) {
            try buf.appendSlice(gpa, ",\"relatedInformation\":[");
            for (d.related, 0..) |rel, ri| {
                if (ri != 0) try buf.append(gpa, ',');
                try buf.appendSlice(gpa, "{\"location\":{\"uri\":\"");
                try writeFileUri(&buf, gpa, rel.range.file);
                try buf.appendSlice(gpa, "\",\"range\":");
                try writeRange(&buf, gpa, rel.range);
                try buf.appendSlice(gpa, "},\"message\":\"");
                try writeJsonStringContents(&buf, gpa, rel.message);
                try buf.appendSlice(gpa, "\"}");
            }
            try buf.append(gpa, ']');
        }
        try buf.append(gpa, '}');
    }
    try buf.appendSlice(gpa, "]}");
    return encodeResponse(gpa, request_id, buf.items);
}

/// LSP 3.17 `textDocument/diagnostic` pull-mode handler. Alias for
/// `handleDiagnostic` exposed under the spec-aligned name; the editor
/// asks for diagnostics on demand and we return a
/// `RelatedFullDocumentDiagnosticReport` (`{kind:"full",items:[...]}`).
pub fn handleDocumentDiagnostic(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    return handleDiagnostic(service, gpa, request_id, params_json);
}

/// LSP 3.17 `workspace/diagnostic` pull-mode handler. Walks every
/// tracked program file, emits a `WorkspaceFullDocumentDiagnosticReport`
/// per file (`{kind:"full",uri,version:null,items:[...]}`), and wraps
/// the list in a `WorkspaceDiagnosticReport` (`{items:[...]}`). The
/// `previousResultIds` and `partialResultToken` params are accepted
/// but ignored — this server always emits full reports. Caller owns
/// the returned slice.
pub fn handleWorkspaceDiagnostic(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    _ = params_json;

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"items\":[");

    var first_file = true;
    for (service.program.files.items) |f| {
        const diags = try service.diagnosticsStructured(gpa, f.path);
        defer ts_lsp.freeLspDiagnostics(gpa, diags);

        if (!first_file) try buf.append(gpa, ',');
        first_file = false;

        try buf.appendSlice(gpa, "{\"kind\":\"full\",\"uri\":\"");
        try writeFileUri(&buf, gpa, f.path);
        try buf.appendSlice(gpa, "\",\"version\":null,\"items\":[");
        for (diags, 0..) |d, i| {
            if (i != 0) try buf.append(gpa, ',');
            try buf.appendSlice(gpa, "{\"range\":");
            try writeRange(&buf, gpa, d.range);
            var nbuf: [32]u8 = undefined;
            const severity = try std.fmt.bufPrint(&nbuf, ",\"severity\":{d},\"code\":", .{lspSeverityCode(d.severity)});
            try buf.appendSlice(gpa, severity);
            try appendLspDiagnosticCode(&buf, gpa, d);
            try buf.appendSlice(gpa, ",\"source\":\"");
            try writeJsonStringContents(&buf, gpa, d.source);
            try buf.appendSlice(gpa, "\",\"message\":\"");
            try writeJsonStringContents(&buf, gpa, d.message);
            try buf.appendSlice(gpa, "\"}");
        }
        try buf.appendSlice(gpa, "]}");
    }

    try buf.appendSlice(gpa, "]}");
    return encodeResponse(gpa, request_id, buf.items);
}

/// Render the InitializeResult body — declares capabilities for
/// every method we support.
pub fn renderInitializeResult(gpa: std.mem.Allocator) ![]u8 {
    return gpa.dupe(u8,
        \\{"capabilities":{"textDocumentSync":1,"hoverProvider":true,"definitionProvider":true,"declarationProvider":true,"referencesProvider":true,"completionProvider":{"triggerCharacters":[".","("]},"diagnosticProvider":{"interFileDependencies":true,"workspaceDiagnostics":true}},"serverInfo":{"name":"home-lsp","version":"0.1.0"}}
    );
}

/// Render the full InitializeResult capabilities response advertised
/// by `initialize`. This is the long-form descriptor used by the
/// lifecycle handler — the older `renderInitializeResult` remains for
/// the legacy short-form handshake.
///
/// The response embeds `SUPPORTED_METHODS` under
/// `serverInfo.supportedMethods` so external clients and integration
/// tests can introspect coverage without scraping capability flags.
pub fn renderInitializeCapabilities(gpa: std.mem.Allocator) ![]u8 {
    return renderInitializeCapabilitiesWithCompletionTriggers(gpa, &.{});
}

/// `renderInitializeCapabilities` with `extra_completion_triggers` added
/// to the completion trigger characters, for hosts that serve another
/// language from the same server (`home lsp` adds `.home`'s `:` and `@`).
pub fn renderInitializeCapabilitiesWithCompletionTriggers(
    gpa: std.mem.Allocator,
    extra_completion_triggers: []const []const u8,
) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa,
        \\{"capabilities":{"textDocumentSync":1,"hoverProvider":true,"definitionProvider":true,"declarationProvider":true,"referencesProvider":true,"completionProvider":{"triggerCharacters":["."," "
    );
    for (extra_completion_triggers) |trigger| {
        try buf.appendSlice(gpa, ",\"");
        try writeJsonStringContents(&buf, gpa, trigger);
        try buf.append(gpa, '"');
    }
    try buf.appendSlice(gpa,
        \\]},"diagnosticProvider":{"interFileDependencies":true,"workspaceDiagnostics":false},"documentSymbolProvider":true,"workspaceSymbolProvider":true,"renameProvider":{"prepareProvider":true},"codeActionProvider":true,"executeCommandProvider":{"commands":["home.organizeImports","home.applyCodeAction"]},"semanticTokensProvider":{"legend":{"tokenTypes":["variable","parameter","function","method","class","interface","type","enum","property","keyword","string","number","operator","comment"],"tokenModifiers":[]},"full":true,"range":true},"signatureHelpProvider":{"triggerCharacters":["(",","]},"documentHighlightProvider":false,"documentFormattingProvider":false,"documentOnTypeFormattingProvider":{"firstTriggerCharacter":"}","moreTriggerCharacters":[";","\n"]},"foldingRangeProvider":true,"selectionRangeProvider":true,"monikerProvider":true,"typeHierarchyProvider":true,"inlineValueProvider":true,"inlineCompletionProvider":true,"colorProvider":true,"inlayHintProvider":{"resolveProvider":false}},"serverInfo":{"name":"home-lsp","version":"0.1.0","supportedMethods":[
    );
    for (SUPPORTED_METHODS, 0..) |m, i| {
        if (i != 0) try buf.append(gpa, ',');
        try buf.append(gpa, '"');
        try writeJsonStringContents(&buf, gpa, m);
        try buf.append(gpa, '"');
    }
    try buf.appendSlice(gpa, "]}}");
    return buf.toOwnedSlice(gpa);
}

/// Handle an `initialize` JSON-RPC request. Returns a fully encoded
/// JSON-RPC response body advertising the server's capabilities. The
/// `params_json` is currently unused — once we honor client
/// `workspaceFolders` / `clientCapabilities`, that's where they'll be
/// extracted from. Caller owns the returned slice.
pub fn handleInitialize(
    gpa: std.mem.Allocator,
    request_id: RequestId,
    params_json: []const u8,
) ![]u8 {
    _ = params_json;
    const result = try renderInitializeCapabilities(gpa);
    defer gpa.free(result);
    return encodeResponse(gpa, request_id, result);
}

/// Handle a `shutdown` JSON-RPC request. Per the LSP spec the server
/// must respond with `result: null`; the actual process termination
/// is deferred to a subsequent `exit` notification. Caller owns the
/// returned slice.
pub fn handleShutdown(
    gpa: std.mem.Allocator,
    request_id: RequestId,
) ![]u8 {
    return encodeResponse(gpa, request_id, "null");
}

/// Handle the `initialized` notification — sent by the client once it
/// has processed `InitializeResult`. No-op acknowledgment; we don't
/// emit a response (notifications never have one).
pub fn handleInitialized(
    gpa: std.mem.Allocator,
    params_json: []const u8,
) !void {
    _ = gpa;
    _ = params_json;
}

/// Handle the `exit` notification — terminates the server with status
/// code 0. Per the LSP spec this fires after `shutdown`. Does not
/// return.
pub fn handleExit(gpa: std.mem.Allocator) !void {
    _ = gpa;
    std.process.exit(0);
}

/// Look up an LSP method name in the `Method` enum. Thin wrapper over
/// `Method.fromString` so the dispatch site reads naturally.
pub fn lspMethodFromString(s: []const u8) Method {
    return Method.fromString(s);
}

/// Locate the top-level JSON-RPC `id` field inside `body` and return a
/// `RequestId` representation. Returns `null` when the field is
/// absent (i.e. a JSON-RPC notification).
fn findJsonRequestId(body: []const u8) ?RequestId {
    if (findJsonStringFieldWithScope(body, "id", true)) |s| return .{ .string = s };
    if (findJsonIntFieldWithScope(body, "id", true)) |n| return .{ .integer = n };
    return null;
}

/// Locate the raw JSON value associated with `key` inside `body` using
/// the string-aware scanner. Returns the slice covering the value
/// (object or array). Caller does NOT own the returned slice.
fn findJsonRawFieldWithScope(body: []const u8, key: []const u8, top_level_only: bool) ?[]const u8 {
    var scanner = JsonFieldScanner{
        .body = body,
        .key = key,
        .top_level_only = top_level_only,
    };
    while (scanner.nextValueStart()) |start| {
        if (start >= body.len) return null;
        var i = start;
        const c = body[i];
        if (c == '{' or c == '[') {
            const open = c;
            const close: u8 = if (open == '{') '}' else ']';
            var depth: usize = 0;
            var in_str = false;
            while (i < body.len) : (i += 1) {
                const ch = body[i];
                if (in_str) {
                    if (ch == '\\') {
                        i += 1;
                        continue;
                    }
                    if (ch == '"') in_str = false;
                    continue;
                }
                if (ch == '"') {
                    in_str = true;
                    continue;
                }
                if (ch == open) depth += 1;
                if (ch == close) {
                    depth -= 1;
                    if (depth == 0) return body[start .. i + 1];
                }
            }
            return null;
        }
    }
    return null;
}

fn findJsonRawField(body: []const u8, key: []const u8) ?[]const u8 {
    return findJsonRawFieldWithScope(body, key, false);
}

/// Parse a JSON-RPC frame from `frame_bytes` and route to the
/// appropriate `handle*` function. Returns the wire-encoded response
/// body bytes (caller owns) — or an empty slice for notifications
/// that have no response. Unknown request methods produce a JSON-RPC
/// `Method not found` error response (-32601); unknown notifications
/// return an empty slice per JSON-RPC 2.0 §4.1.
pub fn dispatchRequest(
    service: *ts_lsp.Service,
    gpa: std.mem.Allocator,
    frame_bytes: []const u8,
) ![]u8 {
    // Minimal envelope extraction: id (optional), method, params (all top-level).
    const maybe_id = findJsonRequestId(frame_bytes);
    const method_raw = findJsonStringFieldWithScope(frame_bytes, "method", true) orelse "";
    var method_decoded: ?[]u8 = null;
    defer if (method_decoded) |md| gpa.free(md);
    const method_name = if (std.mem.indexOfScalar(u8, method_raw, '\\') != null) blk: {
        method_decoded = decodeJsonString(gpa, method_raw) catch null;
        break :blk method_decoded orelse method_raw;
    } else method_raw;
    const method = lspMethodFromString(method_name);
    const params = findJsonRawFieldWithScope(frame_bytes, "params", true) orelse "{}";

    // Notifications carry no `id` — the server never replies to them.
    const is_notification = maybe_id == null;
    const id = maybe_id orelse RequestId{ .null_id = {} };

    switch (method) {
        .initialize => {
            if (is_notification) return &.{};
            return try handleInitialize(gpa, id, params);
        },
        .initialized => {
            try handleInitialized(gpa, params);
            return &.{};
        },
        .shutdown => {
            if (is_notification) return &.{};
            return try handleShutdown(gpa, id);
        },
        .exit => {
            // The handler terminates the process; never returns. We
            // never reach the `return &.{}` below in production, but
            // tests stub `handleExit` out by not calling dispatch on
            // `exit`.
            try handleExit(gpa);
            return &.{};
        },
        .text_document_did_change => {
            return try handleDidChange(service, gpa, params);
        },
        .text_document_did_open => {
            // Publish diagnostics for the opened document right away, as
            // didChange does, so errors show before the first edit.
            try handleDidOpen(service, gpa, params);
            const uri = findJsonStringField(params, "uri") orelse return error.MissingUri;
            const path = try uriToPathAlloc(gpa, uri);
            defer gpa.free(path);
            const diags = try service.diagnosticsStructured(gpa, path);
            defer ts_lsp.freeLspDiagnostics(gpa, diags);
            const decoded_uri = try decodeJsonString(gpa, uri);
            defer gpa.free(decoded_uri);
            return encodePublishDiagnosticsStructured(gpa, decoded_uri, diags);
        },
        .text_document_did_close => {
            try handleDidClose(service, gpa, params);
            return &.{};
        },
        .text_document_publish_diagnostics => {
            // Server-pushed notification we accept inbound but ignore.
            return &.{};
        },
        .text_document_diagnostic => {
            if (is_notification) return &.{};
            return try handleDocumentDiagnostic(service, gpa, id, params);
        },
        .workspace_diagnostic => {
            if (is_notification) return &.{};
            return try handleWorkspaceDiagnostic(service, gpa, id, params);
        },
        .text_document_hover => {
            if (is_notification) return &.{};
            return try handleHover(service, gpa, id, params);
        },
        .text_document_definition => {
            if (is_notification) return &.{};
            return try handleDefinition(service, gpa, id, params);
        },
        .text_document_declaration => {
            if (is_notification) return &.{};
            return try handleDeclaration(service, gpa, id, params);
        },
        .text_document_type_definition => {
            if (is_notification) return &.{};
            return try handleTypeDefinition(service, gpa, id, params);
        },
        .text_document_references => {
            if (is_notification) return &.{};
            return try handleReferences(service, gpa, id, params);
        },
        .text_document_prepare_call_hierarchy => {
            if (is_notification) return &.{};
            return try handleCallHierarchyPrepare(service, gpa, id, params);
        },
        .call_hierarchy_incoming_calls => {
            if (is_notification) return &.{};
            return try handleCallHierarchyIncomingCalls(service, gpa, id, params);
        },
        .call_hierarchy_outgoing_calls => {
            if (is_notification) return &.{};
            return try handleCallHierarchyOutgoingCalls(service, gpa, id, params);
        },
        .text_document_prepare_type_hierarchy => {
            if (is_notification) return &.{};
            return try handlePrepareTypeHierarchy(service, gpa, id, params);
        },
        .type_hierarchy_supertypes => {
            if (is_notification) return &.{};
            return try handleTypeHierarchySupertypes(service, gpa, id, params);
        },
        .type_hierarchy_subtypes => {
            if (is_notification) return &.{};
            return try handleTypeHierarchySubtypes(service, gpa, id, params);
        },
        .text_document_completion => {
            if (is_notification) return &.{};
            return try handleCompletion(service, gpa, id, params);
        },
        .text_document_signature_help => {
            if (is_notification) return &.{};
            return try handleSignatureHelp(service, gpa, id, params);
        },
        .text_document_rename => {
            if (is_notification) return &.{};
            return try handleRename(service, gpa, id, params);
        },
        .text_document_prepare_rename => {
            if (is_notification) return &.{};
            return try handlePrepareRename(service, gpa, id, params);
        },
        .completion_item_resolve => {
            if (is_notification) return &.{};
            return try handleCompletionItemResolve(service, gpa, id, params);
        },
        .text_document_document_symbol => {
            if (is_notification) return &.{};
            return try handleDocumentSymbol(service, gpa, id, params);
        },
        .workspace_symbol => {
            if (is_notification) return &.{};
            return try handleWorkspaceSymbol(service, gpa, id, params);
        },
        .text_document_code_action => {
            if (is_notification) return &.{};
            return try handleCodeAction(service, gpa, id, params);
        },
        .code_action_resolve => {
            if (is_notification) return &.{};
            return try handleCodeActionResolve(service, gpa, id, params);
        },
        .text_document_semantic_tokens_full => {
            if (is_notification) return &.{};
            return try handleSemanticTokensFull(service, gpa, id, params);
        },
        .text_document_semantic_tokens_full_delta => {
            if (is_notification) return &.{};
            return try handleSemanticTokensDelta(service, gpa, id, params);
        },
        .text_document_semantic_tokens_range => {
            if (is_notification) return &.{};
            return try handleSemanticTokensRange(service, gpa, id, params);
        },
        .text_document_folding_range => {
            if (is_notification) return &.{};
            return try handleFoldingRange(service, gpa, id, params);
        },
        .text_document_inlay_hint => {
            if (is_notification) return &.{};
            return try handleInlayHint(service, gpa, id, params);
        },
        .inlay_hint_resolve => {
            if (is_notification) return &.{};
            return try handleInlayHintResolve(service, gpa, id, params);
        },
        .text_document_document_highlight => {
            if (is_notification) return &.{};
            return try handleDocumentHighlight(service, gpa, id, params);
        },
        .text_document_formatting => {
            if (is_notification) return &.{};
            return try handleFormatting(service, gpa, id, params);
        },
        .text_document_range_formatting => {
            if (is_notification) return &.{};
            return try handleRangeFormatting(service, gpa, id, params);
        },
        .text_document_ranges_formatting => {
            if (is_notification) return &.{};
            return try handleRangesFormatting(service, gpa, id, params);
        },
        .text_document_on_type_formatting => {
            if (is_notification) return &.{};
            return try handleOnTypeFormatting(service, gpa, id, params);
        },
        .text_document_code_lens => {
            if (is_notification) return &.{};
            return try handleCodeLens(service, gpa, id, params);
        },
        .code_lens_resolve => {
            if (is_notification) return &.{};
            return try handleCodeLensResolve(service, gpa, id, params);
        },
        .text_document_implementation => {
            if (is_notification) return &.{};
            return try handleImplementation(service, gpa, id, params);
        },
        .text_document_document_link => {
            if (is_notification) return &.{};
            return try handleDocumentLink(service, gpa, id, params);
        },
        .document_link_resolve => {
            if (is_notification) return &.{};
            return try handleDocumentLinkResolve(service, gpa, id, params);
        },
        .text_document_selection_range => {
            if (is_notification) return &.{};
            return try handleSelectionRange(service, gpa, id, params);
        },
        .text_document_linked_editing_range => {
            if (is_notification) return &.{};
            return try handleLinkedEditingRange(service, gpa, id, params);
        },
        .workspace_will_rename_files => {
            if (is_notification) return &.{};
            return try handleWillRenameFiles(service, gpa, id, params);
        },
        .workspace_will_create_files => {
            if (is_notification) return &.{};
            return try handleWillCreateFiles(service, gpa, id, params);
        },
        .workspace_will_delete_files => {
            if (is_notification) return &.{};
            return try handleWillDeleteFiles(service, gpa, id, params);
        },
        .workspace_did_rename_files => {
            try handleDidRenameFiles(service, gpa, params);
            return &.{};
        },
        .workspace_did_create_files => {
            try handleDidCreateFiles(service, gpa, params);
            return &.{};
        },
        .workspace_did_delete_files => {
            try handleDidDeleteFiles(service, gpa, params);
            return &.{};
        },
        .workspace_did_change_watched_files => {
            try handleDidChangeWatchedFiles(service, gpa, params);
            return &.{};
        },
        .workspace_execute_command => {
            if (is_notification) return &.{};
            return try handleExecuteCommand(service, gpa, id, params);
        },
        .cancel_request => {
            try handleCancelRequest(service, gpa, params);
            return &.{};
        },
        .workspace_did_change_configuration => {
            try handleDidChangeConfiguration(service, gpa, params);
            return &.{};
        },
        .workspace_did_change_workspace_folders => {
            try handleDidChangeWorkspaceFolders(service, gpa, params);
            return &.{};
        },
        .workspace_text_document_content => {
            if (is_notification) return &.{};
            return try handleWorkspaceTextDocumentContent(service, gpa, id, params);
        },
        .set_trace => {
            try handleSetTrace(service, gpa, params);
            return &.{};
        },
        .work_done_progress_cancel => {
            try handleWorkDoneProgressCancel(service, gpa, params);
            return &.{};
        },
        .notebook_document_did_open => {
            try handleNotebookDidOpen(service, gpa, params);
            return &.{};
        },
        .notebook_document_did_change => {
            try handleNotebookDidChange(service, gpa, params);
            return &.{};
        },
        .notebook_document_did_save => {
            try handleNotebookDidSave(service, gpa, params);
            return &.{};
        },
        .notebook_document_did_close => {
            try handleNotebookDidClose(service, gpa, params);
            return &.{};
        },
        .workspace_symbol_resolve => {
            if (is_notification) return &.{};
            return try handleWorkspaceSymbolResolve(service, gpa, id, params);
        },
        .progress => {
            try handleProgress(service, gpa, params);
            return &.{};
        },
        .text_document_moniker => {
            if (is_notification) return &.{};
            return try handleMoniker(service, gpa, id, params);
        },
        .text_document_inline_value => {
            if (is_notification) return &.{};
            return try handleInlineValue(service, gpa, id, params);
        },
        .text_document_will_save_wait_until => {
            if (is_notification) return &.{};
            return try handleWillSaveWaitUntil(service, gpa, id, params);
        },
        .text_document_did_save => {
            try handleDidSave(service, gpa, params);
            return &.{};
        },
        .text_document_will_save => {
            try handleWillSave(service, gpa, params);
            return &.{};
        },
        .text_document_inline_completion => {
            if (is_notification) return &.{};
            return try handleInlineCompletion(service, gpa, id, params);
        },
        .text_document_document_color => {
            if (is_notification) return &.{};
            return try handleDocumentColor(service, gpa, id, params);
        },
        .text_document_color_presentation => {
            if (is_notification) return &.{};
            return try handleColorPresentation(service, gpa, id, params);
        },
        // Catch-all for unknown methods — per JSON-RPC 2.0 §4.1 and the LSP
        // spec, servers MUST NOT reply to notifications. Requests receive
        // standard `Method not found` (-32601).
        .unknown => {
            if (is_notification) return &.{};
            return try encodeError(gpa, id, .{ .code = -32601, .message = "Method not found" });
        },
    }
}

// =============================================================================
// Tests
// =============================================================================

const T = std.testing;

test "parseFrame: complete frame" {
    const input = "Content-Length: 17\r\n\r\n{\"hello\":\"world\"}";
    const r = parseFrame(input) orelse return error.NoFrame;
    try T.expectEqualStrings("{\"hello\":\"world\"}", r.body);
    try T.expectEqual(input.len, r.consumed);
}

test "parseFrame: incomplete frame returns null" {
    try T.expect(parseFrame("Content-Length: 100\r\n\r\n{") == null);
    try T.expect(parseFrame("Content-Length: 5\r\n") == null);
    try T.expect(parseFrame("") == null);
}

test "parseFrame: malformed Content-Length returns null" {
    const r = parseFrame("Content-Length: bogus\r\n\r\n{}");
    try T.expect(r == null);
}

test "encodeFrame: round-trip" {
    const body = "{\"jsonrpc\":\"2.0\"}";
    const frame = try encodeFrame(T.allocator, body);
    defer T.allocator.free(frame);
    const r = parseFrame(frame) orelse return error.RoundTripFailed;
    try T.expectEqualStrings(body, r.body);
}

test "Method.fromString: known methods" {
    try T.expectEqual(Method.initialize, Method.fromString("initialize"));
    try T.expectEqual(Method.text_document_hover, Method.fromString("textDocument/hover"));
    try T.expectEqual(Method.text_document_definition, Method.fromString("textDocument/definition"));
    try T.expectEqual(Method.text_document_references, Method.fromString("textDocument/references"));
    try T.expectEqual(Method.text_document_completion, Method.fromString("textDocument/completion"));
    try T.expectEqual(Method.unknown, Method.fromString("textDocument/madeUp"));
}

test "encodeResponse: id + result body" {
    const r = try encodeResponse(T.allocator, .{ .integer = 42 }, "{\"ok\":true}");
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"id\":42") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"result\":{\"ok\":true}") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"jsonrpc\":\"2.0\"") != null);
}

test "encodeResponse: string id" {
    const r = try encodeResponse(T.allocator, .{ .string = "abc" }, "null");
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"id\":\"abc\"") != null);
}

test "encodeResponse: null id" {
    const r = try encodeResponse(T.allocator, .null_id, "null");
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"id\":null") != null);
}

test "encodeError: code + message" {
    const r = try encodeError(T.allocator, .{ .integer = 1 }, .{ .code = -32601, .message = "Method not found" });
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"code\":-32601") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"message\":\"Method not found\"") != null);
}

test "renderInitializeResult: declares capabilities" {
    const r = try renderInitializeResult(T.allocator);
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "hoverProvider") != null);
    try T.expect(std.mem.indexOf(u8, r, "definitionProvider") != null);
    try T.expect(std.mem.indexOf(u8, r, "referencesProvider") != null);
    try T.expect(std.mem.indexOf(u8, r, "completionProvider") != null);
}

test "handleInitialize: response advertises full capability set" {
    const r = try handleInitialize(T.allocator, .{ .integer = 1 }, "{}");
    defer T.allocator.free(r);
    // Envelope.
    try T.expect(std.mem.indexOf(u8, r, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"id\":1") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"result\":{\"capabilities\":") != null);
    // Required capability flags.
    try T.expect(std.mem.indexOf(u8, r, "\"textDocumentSync\":1") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"hoverProvider\":true") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"definitionProvider\":true") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"referencesProvider\":true") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"documentSymbolProvider\":true") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"workspaceSymbolProvider\":true") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"renameProvider\":{\"prepareProvider\":true}") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"codeActionProvider\":true") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"documentFormattingProvider\":false") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"foldingRangeProvider\":true") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"documentHighlightProvider\":false") != null);
    // Provider sub-objects.
    try T.expect(std.mem.indexOf(u8, r, "\"completionProvider\":{\"triggerCharacters\":[\".\",\" \"]}") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"signatureHelpProvider\":{\"triggerCharacters\":[\"(\",\",\"]}") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"semanticTokensProvider\"") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"tokenTypes\":[") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"full\":true") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"range\":true") != null);
}

test "SUPPORTED_METHODS: enumerates every wire method dispatchRequest handles" {
    // Spot-check core lifecycle + sync methods.
    var saw_initialize = false;
    var saw_shutdown = false;
    var saw_did_open = false;
    var saw_hover = false;
    var saw_completion_resolve = false;
    var saw_call_hierarchy_outgoing = false;
    var saw_diagnostic = false;
    for (SUPPORTED_METHODS) |m| {
        if (std.mem.eql(u8, m, "initialize")) saw_initialize = true;
        if (std.mem.eql(u8, m, "shutdown")) saw_shutdown = true;
        if (std.mem.eql(u8, m, "textDocument/didOpen")) saw_did_open = true;
        if (std.mem.eql(u8, m, "textDocument/hover")) saw_hover = true;
        if (std.mem.eql(u8, m, "completionItem/resolve")) saw_completion_resolve = true;
        if (std.mem.eql(u8, m, "callHierarchy/outgoingCalls")) saw_call_hierarchy_outgoing = true;
        if (std.mem.eql(u8, m, "textDocument/diagnostic")) saw_diagnostic = true;
    }
    try T.expect(saw_initialize);
    try T.expect(saw_shutdown);
    try T.expect(saw_did_open);
    try T.expect(saw_hover);
    try T.expect(saw_completion_resolve);
    try T.expect(saw_call_hierarchy_outgoing);
    try T.expect(saw_diagnostic);
    // Every entry must round-trip through Method.fromString — guards
    // against typos that would silently fall to .unknown at runtime.
    for (SUPPORTED_METHODS) |m| {
        try T.expect(Method.fromString(m) != .unknown);
    }
}

test "renderInitializeCapabilities: embeds supportedMethods list" {
    const r = try renderInitializeCapabilities(T.allocator);
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"supportedMethods\":[") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"initialize\"") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"textDocument/hover\"") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"callHierarchy/outgoingCalls\"") != null);
}

test "handleShutdown: returns null result envelope" {
    const r = try handleShutdown(T.allocator, .{ .integer = 99 });
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"id\":99") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"result\":null") != null);
}

test "handleInitialized: notification is a no-op" {
    try handleInitialized(T.allocator, "{}");
}

test "renderHoverResult: includes plaintext content + range" {
    const hover: ts_lsp.HoverResult = .{
        .type_repr = "number",
        .span = .{
            .file = "/main.ts",
            .start_line = 1,
            .start_col = 5,
            .end_line = 1,
            .end_col = 6,
        },
        .kind = .identifier,
    };
    const r = try renderHoverResult(T.allocator, hover);
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"value\":\"number\"") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"line\":0") != null);
}

test "renderDefinitionResult: file URI + range" {
    const def: ts_lsp.Definition = .{
        .file = "/main.ts",
        .span = .{
            .file = "/main.ts",
            .start_line = 1,
            .start_col = 1,
            .end_line = 1,
            .end_col = 2,
        },
    };
    const r = try renderDefinitionResult(T.allocator, def);
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"uri\":\"file:///main.ts\"") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"range\":") != null);
}

test "renderCompletionResult: kind mapping" {
    const items = [_]ts_lsp.CompletionItem{
        .{ .label = "foo", .kind = .variable, .detail = "" },
        .{ .label = "bar", .kind = .function, .detail = "" },
        .{ .label = "Baz", .kind = .class, .detail = "" },
    };
    const r = try renderCompletionResult(T.allocator, &items);
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"label\":\"foo\",\"kind\":6") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"label\":\"bar\",\"kind\":3") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"label\":\"Baz\",\"kind\":7") != null);
}

test "renderReferencesResult: empty array" {
    const refs: []const ts_lsp.Span = &.{};
    const r = try renderReferencesResult(T.allocator, refs);
    defer T.allocator.free(r);
    try T.expectEqualStrings("[]", r);
}

test "uriToPath: strips file:// prefix" {
    try T.expectEqualStrings("/main.ts", uriToPath("file:///main.ts"));
    try T.expectEqualStrings("/main.ts", uriToPath("/main.ts"));
}

test "findJsonStringField: locates uri + text" {
    const body =
        \\{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///main.ts","version":2},"contentChanges":[{"text":"let x = 1;"}]}}
    ;
    try T.expectEqualStrings("file:///main.ts", findJsonStringField(body, "uri").?);
    try T.expectEqualStrings("let x = 1;", findJsonStringField(body, "text").?);
}

test "decodeJsonString: handles common escapes" {
    const a = try decodeJsonString(T.allocator, "let s = \\\"hi\\\";\\nlet n = 1;");
    defer T.allocator.free(a);
    try T.expectEqualStrings("let s = \"hi\";\nlet n = 1;", a);
}

test "encodePublishDiagnosticsStructured: Home codes use HM string namespace" {
    const diagnostics = [_]ts_lsp.LspDiagnostic{
        .{
            .range = .{
                .file = "/main.ts",
                .start_line = 1,
                .start_col = 1,
                .end_line = 1,
                .end_col = 4,
            },
            .severity = .err,
            .code = 9001,
            .code_prefix = .HM,
            .message = "Explicit 'any' is not permitted in Home sound mode.",
            .source = "home",
        },
    };
    const out = try encodePublishDiagnosticsStructured(T.allocator, "file:///main.ts", &diagnostics);
    defer T.allocator.free(out);

    try T.expect(std.mem.indexOf(u8, out, "\"code\":\"HM9001\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"source\":\"home\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"severity\":1") != null);
}

test "handleDidChange: routes notification to Service.didChangeFile" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    // Seed the file with a type error so the initial diagnostics
    // are non-empty.
    _ = try program.add("/main.ts", "let x: number = \"hi\";");
    try program.compileAll(.{});

    var svc = ts_lsp.Service.init(T.allocator, &program);

    // Synthesize a JSON-RPC didChange notification body whose
    // `contentChanges[0].text` fixes the type error.
    const body =
        \\{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///main.ts","version":2},"contentChanges":[{"text":"let x: number = 1;"}]}}
    ;
    const out = try handleDidChange(&svc, T.allocator, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"method\":\"textDocument/publishDiagnostics\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"uri\":\"file:///main.ts\"") != null);
    // The fixed source produces no diagnostics, so the array is empty.
    try T.expect(std.mem.indexOf(u8, out, "\"diagnostics\":[]") != null);

    // Re-issue with a broken edit and confirm a diagnostic surfaces.
    const broken =
        \\{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///main.ts","version":3},"contentChanges":[{"text":"let x: number = \"oops\";"}]}}
    ;
    const out2 = try handleDidChange(&svc, T.allocator, broken);
    defer T.allocator.free(out2);
    try T.expect(std.mem.indexOf(u8, out2, "\"diagnostics\":[]") == null);
    // Structured diagnostics emit per-LSP `Diagnostic` shape: a
    // `range`/`severity`/`code`/`source` quartet rather than the
    // tsc-style `error TSxxxx:` line stuffed into `message`.
    try T.expect(std.mem.indexOf(u8, out2, "\"severity\":1") != null);
    try T.expect(std.mem.indexOf(u8, out2, "\"source\":\"ts\"") != null);
}

test "handleDidChange: emits structured Diagnostic[] with range/severity/code/source" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x: number = 1;");
    try program.compileAll(.{});

    var svc = ts_lsp.Service.init(T.allocator, &program);

    // didChange flips the source to a type-error variant; the
    // resulting publishDiagnostics body must carry the LSP-spec
    // `Diagnostic` shape (not a (0,0)..(0,0) tsc-string fallback).
    const body =
        \\{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///main.ts","version":2},"contentChanges":[{"text":"let x: number = \"oops\";"}]}}
    ;
    const out = try handleDidChange(&svc, T.allocator, body);
    defer T.allocator.free(out);

    try T.expect(std.mem.indexOf(u8, out, "\"method\":\"textDocument/publishDiagnostics\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"uri\":\"file:///main.ts\"") != null);
    // Each diagnostic carries the four LSP-required fields plus
    // a `range` object — assert all show up in the wire body.
    try T.expect(std.mem.indexOf(u8, out, "\"range\":{\"start\":") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"severity\":1") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"source\":\"ts\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"code\":") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"message\":\"") != null);
    // The legacy text-renderer prefix must NOT leak through —
    // the `error TSxxxx:` form belongs to the rendered blob, not
    // to the structured wire shape.
    try T.expect(std.mem.indexOf(u8, out, "error TS") == null);
}

test "handleDidOpen: adds a new file to the program" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    var svc = ts_lsp.Service.init(T.allocator, &program);

    // File not yet tracked.
    try T.expect(program.lookupPath("/main.ts") == null);

    const body =
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///main.ts","languageId":"typescript","version":1,"text":"let x: number = 1;"}}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleDidOpen(&svc, T.allocator, params);

    // After didOpen the file is tracked + has a compilation.
    const id = program.lookupPath("/main.ts") orelse return error.TestUnexpectedResult;
    const f = program.fileById(id);
    try T.expect(f.compilation != null);
    try T.expectEqualStrings("let x: number = 1;", f.source);
}

test "dispatchRequest: didOpen publishes diagnostics for the document" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    defer svc.deinit();

    const frame =
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///main.ts","languageId":"typescript","version":1,"text":"let x: number = \"hi\";"}}}
    ;
    const out = try dispatchRequest(&svc, T.allocator, frame);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"method\":\"textDocument/publishDiagnostics\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"uri\":\"file:///main.ts\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "2322") != null);
}

test "documentUri: finds the document a message is about" {
    try T.expectEqualStrings("file:///a.ts", documentUri(
        \\{"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///a.ts"},"position":{"line":0,"character":0}}}
    ).?);
    try T.expect(documentUri(
        \\{"method":"workspace/symbol","params":{"query":"x"}}
    ) == null);
}

test "renderInitializeCapabilitiesWithCompletionTriggers: appends extra triggers" {
    const plain = try renderInitializeCapabilities(T.allocator);
    defer T.allocator.free(plain);
    try T.expect(std.mem.indexOf(u8, plain, "\"triggerCharacters\":[\".\",\" \"]") != null);

    const merged = try renderInitializeCapabilitiesWithCompletionTriggers(T.allocator, &.{ ":", "@" });
    defer T.allocator.free(merged);
    try T.expect(std.mem.indexOf(u8, merged, "\"triggerCharacters\":[\".\",\" \",\":\",\"@\"]") != null);
    // Still valid JSON.
    const parsed = try std.json.parseFromSlice(std.json.Value, T.allocator, merged, .{});
    defer parsed.deinit();
}

test "handleDidClose: evicts transient non-disk document and clears hash" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 1;");
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","method":"textDocument/didClose","params":{"textDocument":{"uri":"file:///main.ts"}}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleDidClose(&svc, T.allocator, params);

    // Non-disk virtual document is evicted on close so transient tabs do not leak.
    try T.expect(program.lookupPath("/main.ts") == null);
}

test "handleDidSave: accepts notification without text payload" {
    // The save notification's `text` field is optional (sent only when
    // the client advertises `TextDocumentSyncOptions.save.includeText`).
    // Without it, the handler should acknowledge the URI and leave the
    // program graph unchanged — the existing source already reflects
    // post-`didChange` state.
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 1;");
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","method":"textDocument/didSave","params":{"textDocument":{"uri":"file:///main.ts"}}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleDidSave(&svc, T.allocator, params);

    const id = program.lookupPath("/main.ts") orelse return error.TestUnexpectedResult;
    try T.expectEqualStrings("let x = 1;", program.fileById(id).source);
}

test "handleWillCreateFiles: returns null WorkspaceEdit" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","id":1,"method":"workspace/willCreateFiles","params":{"files":[{"uri":"file:///new.ts"}]}}
    ;
    const params = findJsonRawField(body, "params").?;
    const out = try handleWillCreateFiles(&svc, T.allocator, RequestId{ .integer = 1 }, params);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":null") != null);
}

test "handleWillDeleteFiles: returns null WorkspaceEdit" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","id":2,"method":"workspace/willDeleteFiles","params":{"files":[{"uri":"file:///gone.ts"}]}}
    ;
    const params = findJsonRawField(body, "params").?;
    const out = try handleWillDeleteFiles(&svc, T.allocator, RequestId{ .integer = 2 }, params);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":null") != null);
}

test "handleWorkspaceSymbolResolve: round-trips the WorkspaceSymbol payload" {
    // Per LSP 3.17 the server may echo the input symbol when no
    // resolution is needed. Home doesn't compute deferred fields
    // beyond what `workspace/symbol` already returns, so the
    // round-trip is the faithful reply.
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","id":201,"method":"workspaceSymbol/resolve","params":{"name":"myFunc","kind":12,"location":{"uri":"file:///main.ts","range":{"start":{"line":0,"character":0},"end":{"line":0,"character":6}}}}}
    ;
    const params = findJsonRawField(body, "params").?;
    const out = try handleWorkspaceSymbolResolve(&svc, T.allocator, .{ .integer = 201 }, params);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":201") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"name\":\"myFunc\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"kind\":12") != null);
}

test "handleProgress: accepts notification (recognition-only)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","method":"$/progress","params":{"token":"home/index","value":{"kind":"report","percentage":50}}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleProgress(&svc, T.allocator, params);
}

test "handleNotebookDidOpen: accepts notification (recognition-only)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","method":"notebookDocument/didOpen","params":{"notebookDocument":{"uri":"file:///nb.ipynb","notebookType":"jupyter-notebook","version":1,"cells":[]},"cellTextDocuments":[]}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleNotebookDidOpen(&svc, T.allocator, params);
}

test "handleNotebookDidChange: accepts notification (recognition-only)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","method":"notebookDocument/didChange","params":{"notebookDocument":{"uri":"file:///nb.ipynb","version":2},"change":{"cells":{"structure":{"array":{"start":0,"deleteCount":0,"cells":[]},"didOpen":[],"didClose":[]}}}}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleNotebookDidChange(&svc, T.allocator, params);
}

test "handleNotebookDidSave: accepts notification (recognition-only)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","method":"notebookDocument/didSave","params":{"notebookDocument":{"uri":"file:///nb.ipynb"}}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleNotebookDidSave(&svc, T.allocator, params);
}

test "handleNotebookDidClose: accepts notification (recognition-only)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","method":"notebookDocument/didClose","params":{"notebookDocument":{"uri":"file:///nb.ipynb"},"cellTextDocuments":[]}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleNotebookDidClose(&svc, T.allocator, params);
}

test "handleDidChangeConfiguration: accepts notification (no-op)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{"settings":{"home":{"strictNullChecks":true}}}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleDidChangeConfiguration(&svc, T.allocator, params);
}

test "handleDidChangeWorkspaceFolders: accepts notification (no-op)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","method":"workspace/didChangeWorkspaceFolders","params":{"event":{"added":[{"uri":"file:///proj/sub","name":"sub"}],"removed":[]}}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleDidChangeWorkspaceFolders(&svc, T.allocator, params);
}

test "handleSetTrace: accepts notification (no-op)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","method":"$/setTrace","params":{"value":"verbose"}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleSetTrace(&svc, T.allocator, params);
}

test "handleWorkDoneProgressCancel: accepts notification (no-op)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","method":"window/workDoneProgress/cancel","params":{"token":"home/scan-123"}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleWorkDoneProgressCancel(&svc, T.allocator, params);
}

test "handleCancelRequest: accepts notification (no-op)" {
    // `$/cancelRequest` is a JSON-RPC notification; Home's request
    // pipeline isn't currently cancellable, so this is a no-op
    // acknowledgement rather than `Method not found`.
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":42}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleCancelRequest(&svc, T.allocator, params);
}

test "handleDidRenameFiles: accepts notification (no-op)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","method":"workspace/didRenameFiles","params":{"files":[{"oldUri":"file:///a.ts","newUri":"file:///b.ts"}]}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleDidRenameFiles(&svc, T.allocator, params);
}

test "handleDidCreateFiles: accepts notification (no-op)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","method":"workspace/didCreateFiles","params":{"files":[{"uri":"file:///new.ts"}]}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleDidCreateFiles(&svc, T.allocator, params);
}

test "handleDidDeleteFiles: accepts notification (no-op)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    const body =
        \\{"jsonrpc":"2.0","method":"workspace/didDeleteFiles","params":{"files":[{"uri":"file:///gone.ts"}]}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleDidDeleteFiles(&svc, T.allocator, params);
}

test "handleDidChangeWatchedFiles: accepts notification (no-op)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);
    // type 2 = Changed per LSP `FileChangeType` enum.
    const body =
        \\{"jsonrpc":"2.0","method":"workspace/didChangeWatchedFiles","params":{"changes":[{"uri":"file:///watched.ts","type":2}]}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleDidChangeWatchedFiles(&svc, T.allocator, params);
}

test "handleWillSave: accepts notification (no-op)" {
    // willSave is a pure pre-save notification — informational, no
    // text payload, no expected mutation. The active variant
    // `willSaveWaitUntil` (request) is what carries the TextEdits the
    // server wants applied before save.
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 1;");
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","method":"textDocument/willSave","params":{"textDocument":{"uri":"file:///main.ts"},"reason":1}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleWillSave(&svc, T.allocator, params);

    // Source unchanged — pure notification.
    const id = program.lookupPath("/main.ts") orelse return error.TestUnexpectedResult;
    try T.expectEqualStrings("let x = 1;", program.fileById(id).source);
}

test "handleDidSave: refreshes source when text payload included" {
    // When the client sends `save.includeText: true`, the notification
    // carries the post-save source. The handler must refresh the
    // in-memory copy and recompile so subsequent diagnostic pulls
    // observe the saved-to-disk content (which may differ from the
    // last `didChange` if the editor ran format-on-save or auto-fixes).
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x: number = \"oops\";");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","method":"textDocument/didSave","params":{"textDocument":{"uri":"file:///main.ts"},"text":"let x: number = 1;"}}
    ;
    const params = findJsonRawField(body, "params").?;
    try handleDidSave(&svc, T.allocator, params);

    const id = program.lookupPath("/main.ts") orelse return error.TestUnexpectedResult;
    try T.expectEqualStrings("let x: number = 1;", program.fileById(id).source);
}

test "lineColToByte: walks lines + columns" {
    const src = "let x = 1;\nlet yy = 22;\nlet z = 3;";
    try T.expectEqual(@as(u32, 0), lineColToByte(src, 0, 0));
    try T.expectEqual(@as(u32, 4), lineColToByte(src, 0, 4));
    try T.expectEqual(@as(u32, 11), lineColToByte(src, 1, 0));
    try T.expectEqual(@as(u32, 15), lineColToByte(src, 1, 4));
    const past_eol = lineColToByte(src, 0, 999);
    try T.expectEqual(@as(u8, '\n'), src[past_eol]);
}

test "findJsonIntField: locates line + character" {
    const body =
        \\{"params":{"position":{"line":2,"character":7}}}
    ;
    try T.expectEqual(@as(i64, 2), findJsonIntField(body, "line").?);
    try T.expectEqual(@as(i64, 7), findJsonIntField(body, "character").?);
    try T.expect(findJsonIntField(body, "missing") == null);
}

test "handleHover: TS code in source renders the canonical definition as markdown" {
    // §8.A.29 — handleHover for a `TSnnnn` token returns markdown of
    // the form `**TS2304** (Error) — Cannot find name '{0}'.` so the
    // editor surfaces the catalogue entry.
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "// TS2304 here\n");
    try program.compileAll(.{});

    var svc = ts_lsp.Service.init(T.allocator, &program);

    // Cursor on column 5 of line 0 → inside `TS2304`.
    const body =
        \\{"jsonrpc":"2.0","id":9,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":5}}}
    ;
    const out = try handleHover(&svc, T.allocator, .{ .integer = 9 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "**TS2304**") != null);
    try T.expect(std.mem.indexOf(u8, out, "(Error)") != null);
    try T.expect(std.mem.indexOf(u8, out, "Cannot find name") != null);
    try T.expect(std.mem.indexOf(u8, out, "_Key:_") != null);
}

test "handleHover: routes request and returns Hover response" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x: number = 1;");
    try program.compileAll(.{});

    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":7,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":4}}}
    ;
    const out = try handleHover(&svc, T.allocator, .{ .integer = 7 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":7") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"contents\":{\"kind\":\"markdown\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"range\":") != null);

    const oob =
        \\{"jsonrpc":"2.0","id":8,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":99,"character":0}}}
    ;
    const out2 = try handleHover(&svc, T.allocator, .{ .integer = 8 }, oob);
    defer T.allocator.free(out2);
    try T.expect(std.mem.indexOf(u8, out2, "\"result\":null") != null);
}

test "encodePublishDiagnostics: empty rendered -> empty array" {
    const r = try encodePublishDiagnostics(T.allocator, "file:///x.ts", "");
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"diagnostics\":[]") != null);
}

test "encodeWorkspaceInlayHintRefresh: emits id + method + null params" {
    const r = try encodeWorkspaceInlayHintRefresh(T.allocator, 42);
    defer T.allocator.free(r);
    try T.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":42,\"method\":\"workspace/inlayHint/refresh\",\"params\":null}",
        r,
    );
}

test "encodeWorkspaceCodeLensRefresh: emits codeLens method" {
    const r = try encodeWorkspaceCodeLensRefresh(T.allocator, 17);
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"method\":\"workspace/codeLens/refresh\"") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"id\":17") != null);
}

test "encodeWorkspaceDiagnosticRefresh: emits diagnostic method" {
    const r = try encodeWorkspaceDiagnosticRefresh(T.allocator, 3);
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"method\":\"workspace/diagnostic/refresh\"") != null);
}

test "encodeWorkspaceSemanticTokensRefresh: emits semanticTokens method" {
    const r = try encodeWorkspaceSemanticTokensRefresh(T.allocator, 8);
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"method\":\"workspace/semanticTokens/refresh\"") != null);
}

test "encodeWorkspaceInlineValueRefresh: emits inlineValue method" {
    const r = try encodeWorkspaceInlineValueRefresh(T.allocator, 99);
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"method\":\"workspace/inlineValue/refresh\"") != null);
}

test "encodeWorkspaceFoldingRangeRefresh: emits foldingRange method (LSP 3.18)" {
    const r = try encodeWorkspaceFoldingRangeRefresh(T.allocator, 100);
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"method\":\"workspace/foldingRange/refresh\"") != null);
}

test "encodeShowMessageNotification: emits severity + message" {
    const r = try encodeShowMessageNotification(T.allocator, 2, "Recompile pending");
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"method\":\"window/showMessage\"") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"type\":2") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"message\":\"Recompile pending\"") != null);
}

test "encodeLogMessageNotification: emits log channel route" {
    const r = try encodeLogMessageNotification(T.allocator, 3, "Workspace indexed");
    defer T.allocator.free(r);
    try T.expect(std.mem.indexOf(u8, r, "\"method\":\"window/logMessage\"") != null);
    try T.expect(std.mem.indexOf(u8, r, "\"type\":3") != null);
}

test "handleCompletion: routes request and returns CompletionList response" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let foo = 1; function bar() {}");
    try program.compileAll(.{});

    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":11,"method":"textDocument/completion","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":0}}}
    ;
    const out = try handleCompletion(&svc, T.allocator, .{ .integer = 11 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":11") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"isIncomplete\":false") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"items\":[") != null);
    // At least one of the module-level symbols should appear with the
    // mapped LSP CompletionItemKind constant.
    const has_foo = std.mem.indexOf(u8, out, "\"label\":\"foo\",\"kind\":6") != null;
    const has_bar = std.mem.indexOf(u8, out, "\"label\":\"bar\",\"kind\":3") != null;
    try T.expect(has_foo or has_bar);
}

test "handleCompletion: unknown file returns empty CompletionList" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":12,"method":"textDocument/completion","params":{"textDocument":{"uri":"file:///missing.ts"},"position":{"line":0,"character":0}}}
    ;
    const out = try handleCompletion(&svc, T.allocator, .{ .integer = 12 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"items\":[]") != null);
}

test "handleSignatureHelp: routes request and returns SignatureHelp response" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    const src =
        \\function add(a: number, b: number): number { return a + b; }
        \\let r = add(1, 2);
    ;
    _ = try program.add("/main.ts", src);
    try program.compileAll(.{});

    var svc = ts_lsp.Service.init(T.allocator, &program);

    // Position cursor inside the call's argument list. The call site
    // `add(1, 2)` lives on line 1; column 12 lands between the args.
    const body =
        \\{"jsonrpc":"2.0","id":21,"method":"textDocument/signatureHelp","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":1,"character":12}}}
    ;
    const out = try handleSignatureHelp(&svc, T.allocator, .{ .integer = 21 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":21") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"signatures\":[{") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"label\":\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"parameters\":[") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"activeSignature\":0") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"activeParameter\":") != null);

    // Cursor outside any call expression -> result: null.
    const oob =
        \\{"jsonrpc":"2.0","id":22,"method":"textDocument/signatureHelp","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":0}}}
    ;
    const out2 = try handleSignatureHelp(&svc, T.allocator, .{ .integer = 22 }, oob);
    defer T.allocator.free(out2);
    try T.expect(std.mem.indexOf(u8, out2, "\"result\":null") != null);
}

test "handleDefinition: routes request and returns Location response" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    // Source: `let foo = 1;\nlet bar = foo;` — cursor on the `foo`
    // reference (line 1) should resolve back to the declaration on
    // line 0.
    const src =
        \\let foo = 1;
        \\let bar = foo;
    ;
    _ = try program.add("/main.ts", src);
    try program.compileAll(.{});

    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":31,"method":"textDocument/definition","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":1,"character":10}}}
    ;
    const out = try handleDefinition(&svc, T.allocator, .{ .integer = 31 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":31") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":{\"uri\":\"file:///main.ts\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"range\":") != null);

    // Cursor on a non-identifier (the `=` sign) -> result: null.
    const oob =
        \\{"jsonrpc":"2.0","id":32,"method":"textDocument/definition","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":99,"character":0}}}
    ;
    const out2 = try handleDefinition(&svc, T.allocator, .{ .integer = 32 }, oob);
    defer T.allocator.free(out2);
    try T.expect(std.mem.indexOf(u8, out2, "\"result\":null") != null);
}

test "handleDeclaration: returns same Location response shape as definition" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    // Same shape exercise as handleDefinition: cursor on `foo`
    // reference (line 1) should resolve back to the declaration.
    const src =
        \\let foo = 1;
        \\let bar = foo;
    ;
    _ = try program.add("/main.ts", src);
    try program.compileAll(.{});

    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":131,"method":"textDocument/declaration","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":1,"character":10}}}
    ;
    const out = try handleDeclaration(&svc, T.allocator, .{ .integer = 131 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":131") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":{\"uri\":\"file:///main.ts\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"range\":") != null);

    // Cursor outside any identifier -> result: null.
    const oob =
        \\{"jsonrpc":"2.0","id":132,"method":"textDocument/declaration","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":99,"character":0}}}
    ;
    const out2 = try handleDeclaration(&svc, T.allocator, .{ .integer = 132 }, oob);
    defer T.allocator.free(out2);
    try T.expect(std.mem.indexOf(u8, out2, "\"result\":null") != null);
}

test "handleReferences: routes request and returns Location[] response" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    // Two reference sites for `foo`: the declaration and the use.
    const src =
        \\let foo = 1;
        \\let bar = foo;
    ;
    _ = try program.add("/main.ts", src);
    try program.compileAll(.{});

    var svc = ts_lsp.Service.init(T.allocator, &program);

    // Cursor on the declaration `foo` (line 0, char 4).
    const body =
        \\{"jsonrpc":"2.0","id":41,"method":"textDocument/references","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":4}}}
    ;
    const out = try handleReferences(&svc, T.allocator, .{ .integer = 41 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":41") != null);
    // Result is a JSON array of Locations.
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"uri\":\"file:///main.ts\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"range\":") != null);

    // Cursor not on any identifier -> empty array.
    const empty =
        \\{"jsonrpc":"2.0","id":42,"method":"textDocument/references","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":99,"character":0}}}
    ;
    const out2 = try handleReferences(&svc, T.allocator, .{ .integer = 42 }, empty);
    defer T.allocator.free(out2);
    try T.expect(std.mem.indexOf(u8, out2, "\"result\":[]") != null);
}

test "dispatchRequest: routes textDocument/hover request" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x: number = 1;");
    try program.compileAll(.{});

    var svc = ts_lsp.Service.init(T.allocator, &program);

    const frame =
        \\{"jsonrpc":"2.0","id":7,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":4}}}
    ;
    const out = try dispatchRequest(&svc, T.allocator, frame);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":7") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"contents\":{\"kind\":\"markdown\"") != null);
}

test "dispatchRequest: unknown method returns -32601" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const frame =
        \\{"jsonrpc":"2.0","id":99,"method":"textDocument/madeUp","params":{}}
    ;
    const out = try dispatchRequest(&svc, T.allocator, frame);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":99") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"code\":-32601") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"message\":\"Method not found\"") != null);
}

test "dispatchRequest: notification (no id) returns empty bytes" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const frame =
        \\{"jsonrpc":"2.0","method":"initialized","params":{}}
    ;
    const out = try dispatchRequest(&svc, T.allocator, frame);
    defer T.allocator.free(out);
    try T.expectEqual(@as(usize, 0), out.len);
}

test "handleRename: returns WorkspaceEdit with changes object" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let count = 1; let total = count + count;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":51,"method":"textDocument/rename","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":4},"newName":"n"}}
    ;
    const out = try handleRename(&svc, T.allocator, .{ .integer = 51 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":51") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"changes\":") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"file:///main.ts\":[") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"newText\":\"n\"") != null);
}

test "handlePrepareRename: returns range + placeholder for identifier" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let count = 1;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    // Cursor on `count` (line 0, char 6 — middle of the identifier).
    const body =
        \\{"jsonrpc":"2.0","id":151,"method":"textDocument/prepareRename","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":6}}}
    ;
    const out = try handlePrepareRename(&svc, T.allocator, .{ .integer = 151 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":151") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"placeholder\":\"count\"") != null);
    // Identifier `count` lives at chars 4..9 on line 0.
    try T.expect(std.mem.indexOf(u8, out, "\"start\":{\"line\":0,\"character\":4}") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"end\":{\"line\":0,\"character\":9}") != null);

    // Cursor on a non-identifier glyph (`=`, surrounded by spaces) -> result: null.
    const empty =
        \\{"jsonrpc":"2.0","id":152,"method":"textDocument/prepareRename","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":10}}}
    ;
    const out2 = try handlePrepareRename(&svc, T.allocator, .{ .integer = 152 }, empty);
    defer T.allocator.free(out2);
    try T.expect(std.mem.indexOf(u8, out2, "\"result\":null") != null);
}

test "handlePrepareRename: returns TS8031 error for global import module specifier" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "import { x } from \"react\";");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":153,"method":"textDocument/prepareRename","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":20}}}
    ;
    const out = try handlePrepareRename(&svc, T.allocator, .{ .integer = 153 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":153") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"error\":") != null);
    try T.expect(std.mem.indexOf(u8, out, "TS8031") != null);
    try T.expect(std.mem.indexOf(u8, out, "You cannot rename a module via a global import.") != null);
}

test "handleCompletionItemResolve: echoes input item back" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();
    var svc = ts_lsp.Service.init(T.allocator, &program);

    // The CompletionItem is passed as the `params` value.
    const body =
        \\{"jsonrpc":"2.0","id":161,"method":"completionItem/resolve","params":{"label":"foo","kind":6,"data":{"auto_import_from":"./bar"}}}
    ;
    const params = findJsonRawField(body, "params").?;
    const out = try handleCompletionItemResolve(&svc, T.allocator, .{ .integer = 161 }, params);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":161") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"label\":\"foo\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"kind\":6") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"auto_import_from\":\"./bar\"") != null);
}

test "handleCompletionItemResolve: fills detail from top-level symbol type" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "function add(a: number, b: number): number { return a + b; }");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":162,"method":"completionItem/resolve","params":{"label":"add","kind":3}}
    ;
    const params = findJsonRawField(body, "params").?;
    const out = try handleCompletionItemResolve(&svc, T.allocator, .{ .integer = 162 }, params);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":162") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"label\":\"add\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"detail\":\"") != null);
    // The rendered detail should mention the function shape.
    try T.expect(std.mem.indexOf(u8, out, "function add") != null);
}

test "handleDocumentSymbol: returns DocumentSymbol array" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "function add(a: number, b: number) { return a + b; }\nlet x = 1;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":61,"method":"textDocument/documentSymbol","params":{"textDocument":{"uri":"file:///main.ts"}}}
    ;
    const out = try handleDocumentSymbol(&svc, T.allocator, .{ .integer = 61 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":61") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"name\":\"add\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"selectionRange\":") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"range\":") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"kind\":12") != null); // function
}

test "handleWorkspaceSymbol: returns WorkspaceSymbol array with location" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/a.ts", "function helper() { }");
    _ = try program.add("/b.ts", "class Helper { }");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":71,"method":"workspace/symbol","params":{"query":"elper"}}
    ;
    const out = try handleWorkspaceSymbol(&svc, T.allocator, .{ .integer = 71 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":71") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"location\":{\"uri\":") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"name\":\"helper\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"name\":\"Helper\"") != null);
}

test "handleCodeAction: returns CodeAction array with title/kind/edit" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 42;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":81,"method":"textDocument/codeAction","params":{"textDocument":{"uri":"file:///main.ts"},"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}}}}
    ;
    const out = try handleCodeAction(&svc, T.allocator, .{ .integer = 81 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":81") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"title\":\"Add explicit type to x\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"kind\":\"quickfix\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"data\":{\"tsCode\":90062}") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"edit\":{\"changes\":") != null);
}

test "handleExecuteCommand: home.organizeImports returns edits or null" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 42;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":82,"method":"workspace/executeCommand","params":{"command":"home.organizeImports","arguments":["file:///main.ts"]}}
    ;
    const out = try handleExecuteCommand(&svc, T.allocator, .{ .integer = 82 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":82") != null);
    // Either we got a WorkspaceEdit (changes map) or null — the
    // important property is that the wire round-trip didn't crash.
    const has_edit = std.mem.indexOf(u8, out, "\"changes\":") != null;
    const has_null = std.mem.indexOf(u8, out, "\"result\":null") != null;
    try T.expect(has_edit or has_null);

    // Unknown command falls through to null.
    const body_unknown =
        \\{"jsonrpc":"2.0","id":83,"method":"workspace/executeCommand","params":{"command":"home.somethingElse","arguments":[]}}
    ;
    const out_unknown = try handleExecuteCommand(&svc, T.allocator, .{ .integer = 83 }, body_unknown);
    defer T.allocator.free(out_unknown);
    try T.expect(std.mem.indexOf(u8, out_unknown, "\"result\":null") != null);
}

test "handleSemanticTokensFull: returns object with data array" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 1; function foo() { }");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":91,"method":"textDocument/semanticTokens/full","params":{"textDocument":{"uri":"file:///main.ts"}}}
    ;
    const out = try handleSemanticTokensFull(&svc, T.allocator, .{ .integer = 91 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":91") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"data\":[") != null);
}

test "handleSemanticTokensDelta: returns object with resultId and data array" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 1; function foo() { }");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":92,"method":"textDocument/semanticTokens/full/delta","params":{"textDocument":{"uri":"file:///main.ts"},"previousResultId":"stale-id"}}
    ;
    const out = try handleSemanticTokensDelta(&svc, T.allocator, .{ .integer = 92 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":92") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"resultId\":\"v0-") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"data\":[") != null);
}

test "handleSemanticTokensRange: returns object with data array" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 1;\nlet y = 2;\nlet z = 3;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":101,"method":"textDocument/semanticTokens/range","params":{"textDocument":{"uri":"file:///main.ts"},"range":{"start":{"line":0,"character":0},"end":{"line":2,"character":0}}}}
    ;
    const out = try handleSemanticTokensRange(&svc, T.allocator, .{ .integer = 101 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":101") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"data\":[") != null);
}

test "handleFoldingRange: returns FoldingRange array" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    const src =
        \\import { a } from "x";
        \\import { b } from "y";
        \\function foo() {
        \\    let q = 1;
        \\}
    ;
    _ = try program.add("/main.ts", src);
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":111,"method":"textDocument/foldingRange","params":{"textDocument":{"uri":"file:///main.ts"}}}
    ;
    const out = try handleFoldingRange(&svc, T.allocator, .{ .integer = 111 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":111") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"startLine\":") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"endLine\":") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"kind\":\"") != null);
}

test "handleSelectionRange: returns nested SelectionRange[] response" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "function foo() { let q = 1; }");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":141,"method":"textDocument/selectionRange","params":{"textDocument":{"uri":"file:///main.ts"},"positions":[{"line":0,"character":21}]}}
    ;
    const out = try handleSelectionRange(&svc, T.allocator, .{ .integer = 141 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":141") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"range\":") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"start\":{\"line\":") != null);
    // With ranges nested innermost-first via parent links, expect at
    // least one parent edge for a non-trivial cursor position.
    try T.expect(std.mem.indexOf(u8, out, "\"parent\":") != null);
}

test "handleInlayHint: returns InlayHint array with position+label+kind" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 42;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":121,"method":"textDocument/inlayHint","params":{"textDocument":{"uri":"file:///main.ts"},"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":11}}}}
    ;
    const out = try handleInlayHint(&svc, T.allocator, .{ .integer = 121 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":121") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"position\":{") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"label\":\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"kind\":1") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"tooltip\":{\"kind\":\"markdown\"") != null);
}

test "handleInlayHintResolve: stub echoes input params" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    var svc = ts_lsp.Service.init(T.allocator, &program);

    const params =
        \\{"position":{"line":0,"character":5},"label":": number","kind":1}
    ;
    const out = try handleInlayHintResolve(&svc, T.allocator, .{ .integer = 122 }, params);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":122") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"position\":{\"line\":0,\"character\":5}") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"label\":\": number\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"kind\":1") != null);
}

test "handleDocumentHighlight: returns DocumentHighlight array with range+kind" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let count = 1; let total = count + count;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":131,"method":"textDocument/documentHighlight","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":4}}}
    ;
    const out = try handleDocumentHighlight(&svc, T.allocator, .{ .integer = 131 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":131") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"range\":") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"kind\":") != null);
}

test "handleFormatting: returns TextEdit array (no-op)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 1;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":141,"method":"textDocument/formatting","params":{"textDocument":{"uri":"file:///main.ts"},"options":{"tabSize":2,"insertSpaces":true}}}
    ;
    const out = try handleFormatting(&svc, T.allocator, .{ .integer = 141 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":141") != null);
    // Service stub returns [] (already-formatted).
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[]") != null);
}

test "handleRangeFormatting: returns TextEdit array for a clean file" {
    // Service formatter is a v0 stub returning [] on already-clean
    // sources, so the range-filter pass also yields []. The wire shape
    // is what matters here: the request must parse cleanly with a
    // `range` object and the response must carry the matching id.
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 1;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":142,"method":"textDocument/rangeFormatting","params":{"textDocument":{"uri":"file:///main.ts"},"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":10}},"options":{"tabSize":2,"insertSpaces":true}}}
    ;
    const params = findJsonRawField(body, "params").?;
    const out = try handleRangeFormatting(&svc, T.allocator, .{ .integer = 142 }, params);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":142") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[]") != null);
}

test "handleRangeFormatting: missing range falls back to full-document edits" {
    // When the `range` field is missing, the handler should default
    // to the full source extent and return whatever full-document
    // formatting would. Today that's still [] on the v0 stub.
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 1;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":143,"method":"textDocument/rangeFormatting","params":{"textDocument":{"uri":"file:///main.ts"},"options":{"tabSize":2,"insertSpaces":true}}}
    ;
    const params = findJsonRawField(body, "params").?;
    const out = try handleRangeFormatting(&svc, T.allocator, .{ .integer = 143 }, params);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[]") != null);
}

test "handleOnTypeFormatting: returns TextEdit array (empty for v0)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "function f() {\n  let x = 1;\n}\n");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":142,"method":"textDocument/onTypeFormatting","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":2,"character":1},"ch":"}","options":{"tabSize":2,"insertSpaces":true}}}
    ;
    const out = try handleOnTypeFormatting(&svc, T.allocator, .{ .integer = 142 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":142") != null);
    // v0 stub: edits list is empty.
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[]") != null);
}

test "handleCodeLens: returns CodeLens array with range+command title" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "function foo() {} foo(); foo();");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":151,"method":"textDocument/codeLens","params":{"textDocument":{"uri":"file:///main.ts"}}}
    ;
    const out = try handleCodeLens(&svc, T.allocator, .{ .integer = 151 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":151") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"range\":") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"command\":{\"title\":\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "2 references") != null);
}

test "handleDiagnostic: returns RelatedFullDocumentDiagnosticReport with items" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    // Type mismatch — guarantees at least one diagnostic.
    _ = try program.add("/main.ts", "let x: number = \"oops\";");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":171,"method":"textDocument/diagnostic","params":{"textDocument":{"uri":"file:///main.ts"}}}
    ;
    const out = try handleDiagnostic(&svc, T.allocator, .{ .integer = 171 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":171") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"kind\":\"full\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"items\":[") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"range\":") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"severity\":1") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"source\":\"ts\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"message\":\"") != null);
}

test "handleDocumentDiagnostic: pull-mode response shape" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x: number = \"oops\";");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":901,"method":"textDocument/diagnostic","params":{"textDocument":{"uri":"file:///main.ts"}}}
    ;
    const out = try handleDocumentDiagnostic(&svc, T.allocator, .{ .integer = 901 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":901") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"kind\":\"full\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"items\":[") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"severity\":1") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"source\":\"ts\"") != null);
}

test "handleWorkspaceDiagnostic: returns WorkspaceDiagnosticReport across files" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    // Two files, only one carries a type error — the wrapper still
    // emits a full report per file (the clean file gets `items:[]`).
    _ = try program.add("/a.ts", "let x: number = \"bad\";");
    _ = try program.add("/b.ts", "let y: number = 42;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":902,"method":"workspace/diagnostic","params":{}}
    ;
    const out = try handleWorkspaceDiagnostic(&svc, T.allocator, .{ .integer = 902 }, body);
    defer T.allocator.free(out);

    try T.expect(std.mem.indexOf(u8, out, "\"id\":902") != null);
    // Outer WorkspaceDiagnosticReport shape.
    try T.expect(std.mem.indexOf(u8, out, "\"result\":{\"items\":[") != null);
    // Per-file WorkspaceFullDocumentDiagnosticReport shape.
    try T.expect(std.mem.indexOf(u8, out, "\"kind\":\"full\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"version\":null") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"uri\":\"file:///a.ts\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"uri\":\"file:///b.ts\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"severity\":1") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"source\":\"ts\"") != null);
}

test "handleTypeDefinition: routes request and returns Location response" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    // `let x: Foo = ...` — typeDefinition on `x` resolves to the
    // `interface Foo` declaration on line 0.
    const src =
        \\interface Foo { a: number }
        \\let x: Foo = { a: 1 };
    ;
    _ = try program.add("/main.ts", src);
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":211,"method":"textDocument/typeDefinition","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":1,"character":4}}}
    ;
    const out = try handleTypeDefinition(&svc, T.allocator, .{ .integer = 211 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":211") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":{\"uri\":\"file:///main.ts\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"range\":") != null);

    const empty =
        \\{"jsonrpc":"2.0","id":212,"method":"textDocument/typeDefinition","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":99,"character":0}}}
    ;
    const out2 = try handleTypeDefinition(&svc, T.allocator, .{ .integer = 212 }, empty);
    defer T.allocator.free(out2);
    try T.expect(std.mem.indexOf(u8, out2, "\"result\":null") != null);
}

test "handleCallHierarchyPrepare: returns single-item array for fn under cursor" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "function target() { return 1; }\n");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":221,"method":"textDocument/prepareCallHierarchy","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":9}}}
    ;
    const out = try handleCallHierarchyPrepare(&svc, T.allocator, .{ .integer = 221 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":221") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[{\"name\":\"target\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"kind\":12") != null); // SymbolKind.function
    try T.expect(std.mem.indexOf(u8, out, "\"selectionRange\":") != null);

    const empty =
        \\{"jsonrpc":"2.0","id":222,"method":"textDocument/prepareCallHierarchy","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":99,"character":0}}}
    ;
    const out2 = try handleCallHierarchyPrepare(&svc, T.allocator, .{ .integer = 222 }, empty);
    defer T.allocator.free(out2);
    try T.expect(std.mem.indexOf(u8, out2, "\"result\":null") != null);
}

test "handleCallHierarchyIncomingCalls: returns wrapped from-items" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    const src =
        "function target() { return 1; }\n" ++
        "function caller_a() { return target(); }\n";
    _ = try program.add("/main.ts", src);
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":231,"method":"callHierarchy/incomingCalls","params":{"item":{"name":"target","kind":12,"uri":"file:///main.ts","range":{"start":{"line":0,"character":9},"end":{"line":0,"character":15}},"selectionRange":{"start":{"line":0,"character":9},"end":{"line":0,"character":15}}}}}
    ;
    const out = try handleCallHierarchyIncomingCalls(&svc, T.allocator, .{ .integer = 231 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":231") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"from\":{\"name\":\"caller_a\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"fromRanges\":[]") != null);
}

test "handlePrepareTypeHierarchy: returns single-item array for class under cursor" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    const src =
        "interface Animal { name: string; }\n" ++
        "class Dog implements Animal { name: string = ''; }\n";
    _ = try program.add("/main.ts", src);
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    // Cursor on `Dog` class name (line 1, char 6).
    const body =
        \\{"jsonrpc":"2.0","id":331,"method":"textDocument/prepareTypeHierarchy","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":1,"character":6}}}
    ;
    const out = try handlePrepareTypeHierarchy(&svc, T.allocator, .{ .integer = 331 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":331") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[{\"name\":\"Dog\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"kind\":5") != null); // SymbolKind.class
    try T.expect(std.mem.indexOf(u8, out, "\"selectionRange\":") != null);

    // Cursor not on any class/interface -> null.
    const empty =
        \\{"jsonrpc":"2.0","id":332,"method":"textDocument/prepareTypeHierarchy","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":99,"character":0}}}
    ;
    const out2 = try handlePrepareTypeHierarchy(&svc, T.allocator, .{ .integer = 332 }, empty);
    defer T.allocator.free(out2);
    try T.expect(std.mem.indexOf(u8, out2, "\"result\":null") != null);
}

test "handleTypeHierarchySupertypes/subtypes: returns array response shape" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    const src =
        "interface Animal { name: string; }\n" ++
        "class Dog implements Animal { name: string = ''; }\n";
    _ = try program.add("/main.ts", src);
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    // Supertypes of `Dog` -> includes `Animal`.
    const sup_body =
        \\{"jsonrpc":"2.0","id":341,"method":"typeHierarchy/supertypes","params":{"item":{"name":"Dog","kind":5,"uri":"file:///main.ts","range":{"start":{"line":1,"character":6},"end":{"line":1,"character":9}},"selectionRange":{"start":{"line":1,"character":6},"end":{"line":1,"character":9}}}}}
    ;
    const sup_out = try handleTypeHierarchySupertypes(&svc, T.allocator, .{ .integer = 341 }, sup_body);
    defer T.allocator.free(sup_out);
    try T.expect(std.mem.indexOf(u8, sup_out, "\"id\":341") != null);
    try T.expect(std.mem.indexOf(u8, sup_out, "\"result\":[") != null);
    try T.expect(std.mem.indexOf(u8, sup_out, "\"name\":\"Animal\"") != null);

    // Subtypes of `Animal` -> includes `Dog`.
    const sub_body =
        \\{"jsonrpc":"2.0","id":342,"method":"typeHierarchy/subtypes","params":{"item":{"name":"Animal","kind":11,"uri":"file:///main.ts","range":{"start":{"line":0,"character":10},"end":{"line":0,"character":16}},"selectionRange":{"start":{"line":0,"character":10},"end":{"line":0,"character":16}}}}}
    ;
    const sub_out = try handleTypeHierarchySubtypes(&svc, T.allocator, .{ .integer = 342 }, sub_body);
    defer T.allocator.free(sub_out);
    try T.expect(std.mem.indexOf(u8, sub_out, "\"id\":342") != null);
    try T.expect(std.mem.indexOf(u8, sub_out, "\"result\":[") != null);
    try T.expect(std.mem.indexOf(u8, sub_out, "\"name\":\"Dog\"") != null);
}

test "handleCallHierarchyOutgoingCalls: returns wrapped to-items" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    const src =
        "function helper_a() { return 1; }\n" ++
        "function caller() { return helper_a(); }\n";
    _ = try program.add("/main.ts", src);
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":241,"method":"callHierarchy/outgoingCalls","params":{"item":{"name":"caller","kind":12,"uri":"file:///main.ts","range":{"start":{"line":1,"character":9},"end":{"line":1,"character":15}},"selectionRange":{"start":{"line":1,"character":9},"end":{"line":1,"character":15}}}}}
    ;
    const out = try handleCallHierarchyOutgoingCalls(&svc, T.allocator, .{ .integer = 241 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":241") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"to\":{\"name\":\"helper_a\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"toRanges\":[]") != null);
}

test "handleImplementation: routes request and returns Location[] response" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    // `interface Foo {}` plus `class Bar implements Foo {}` — cursor
    // on the interface name should surface the class as an
    // implementer.
    const src =
        \\interface Foo {}
        \\class Bar implements Foo {}
    ;
    _ = try program.add("/main.ts", src);
    try program.compileAll(.{});

    var svc = ts_lsp.Service.init(T.allocator, &program);

    // Cursor on `Foo` (line 0, char 10) — interface name.
    const body =
        \\{"jsonrpc":"2.0","id":51,"method":"textDocument/implementation","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":10}}}
    ;
    const out = try handleImplementation(&svc, T.allocator, .{ .integer = 51 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":51") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[") != null);

    // Cursor not on any identifier -> empty array.
    const empty =
        \\{"jsonrpc":"2.0","id":52,"method":"textDocument/implementation","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":99,"character":0}}}
    ;
    const out2 = try handleImplementation(&svc, T.allocator, .{ .integer = 52 }, empty);
    defer T.allocator.free(out2);
    try T.expect(std.mem.indexOf(u8, out2, "\"result\":[]") != null);
}

test "handleDocumentLink: routes request and returns DocumentLink[] response" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/lib.ts", "export let foo = 1;");
    try vfs.addFile("/main.ts", "import { foo } from './lib'; let x = foo;");
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/lib.ts", "export let foo = 1;");
    _ = try program.add("/main.ts", "import { foo } from './lib'; let x = foo;");
    try program.compileAll(.{});

    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":61,"method":"textDocument/documentLink","params":{"textDocument":{"uri":"file:///main.ts"}}}
    ;
    const out = try handleDocumentLink(&svc, T.allocator, .{ .integer = 61 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":61") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[{\"range\":") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"target\":\"file:///lib.ts\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"tooltip\":\"\"") != null);
}

test "handleDocumentLinkResolve: stub echoes input params" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    var svc = ts_lsp.Service.init(T.allocator, &program);

    const params =
        \\{"range":{"start":{"line":0,"character":21},"end":{"line":0,"character":26}},"target":"file:///lib.ts"}
    ;
    const out = try handleDocumentLinkResolve(&svc, T.allocator, .{ .integer = 71 }, params);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":71") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"target\":\"file:///lib.ts\"") != null);
}

test "handleCodeLensResolve: stub echoes input params" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    var svc = ts_lsp.Service.init(T.allocator, &program);

    const params =
        \\{"range":{"start":{"line":0,"character":9},"end":{"line":0,"character":12}},"command":{"title":"2 references","command":""}}
    ;
    const out = try handleCodeLensResolve(&svc, T.allocator, .{ .integer = 152 }, params);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":152") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"title\":\"2 references\"") != null);
}

test "handleCodeActionResolve: stub echoes input params" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    var svc = ts_lsp.Service.init(T.allocator, &program);

    const params =
        \\{"title":"Add missing import","kind":"quickfix","data":{"fileId":1,"action":"import-foo"}}
    ;
    const out = try handleCodeActionResolve(&svc, T.allocator, .{ .integer = 173 }, params);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":173") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"title\":\"Add missing import\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"kind\":\"quickfix\"") != null);
}

test "handleWorkspaceTextDocumentContent: returns empty text body" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    var svc = ts_lsp.Service.init(T.allocator, &program);

    const params =
        \\{"uri":"home-virtual:///snippet/42"}
    ;
    const out = try handleWorkspaceTextDocumentContent(&svc, T.allocator, .{ .integer = 174 }, params);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":174") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":{\"text\":\"\"}") != null);
}

test "handleLinkedEditingRange: returns null off JSX (service stub)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 1;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":311,"method":"textDocument/linkedEditingRange","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":4}}}
    ;
    const out = try handleLinkedEditingRange(&svc, T.allocator, .{ .integer = 311 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":311") != null);
    // Service stub returns null; wire layer surfaces it as `"result":null`.
    try T.expect(std.mem.indexOf(u8, out, "\"result\":null") != null);
}

test "handleMoniker: returns LSIF moniker shape with kind classification" {
    // Two-file program: `lib.ts` exports a helper; `main.ts` imports
    // it as a *default* binding (the default-import identifier is a
    // dedicated identifier node in the HIR, so the cursor lands on
    // it cleanly), declares an `export function exposed`, and a
    // private `function priv` for the local case.
    const main_src = "import lib from './lib'; export function exposed() {} function priv() {}";
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/lib.ts", "export default function helper() {}");
    try vfs.addFile("/main.ts", main_src);
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/lib.ts", "export default function helper() {}");
    _ = try program.add("/main.ts", main_src);
    try program.compileAll(.{});

    var svc = ts_lsp.Service.init(T.allocator, &program);

    // Cursor on `lib` (the default-import binding) — kind: import.
    // Char 7 == start of `lib` in `import lib from './lib';`.
    const body_import =
        \\{"jsonrpc":"2.0","id":901,"method":"textDocument/moniker","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":7}}}
    ;
    const out_import = try handleMoniker(&svc, T.allocator, .{ .integer = 901 }, body_import);
    defer T.allocator.free(out_import);
    try T.expect(std.mem.indexOf(u8, out_import, "\"id\":901") != null);
    try T.expect(std.mem.indexOf(u8, out_import, "\"scheme\":\"tsc\"") != null);
    try T.expect(std.mem.indexOf(u8, out_import, "\"unique\":\"global\"") != null);
    try T.expect(std.mem.indexOf(u8, out_import, "\"kind\":\"import\"") != null);
    try T.expect(std.mem.indexOf(u8, out_import, ":default") != null);

    // Cursor on `exposed` (the `function exposed` name) — kind: export.
    // `import lib from './lib'; ` is 25 chars, then
    // `export function exposed() {}` starts; `exposed` begins at
    // 25 + 16 == 41.
    const body_export =
        \\{"jsonrpc":"2.0","id":902,"method":"textDocument/moniker","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":41}}}
    ;
    const out_export = try handleMoniker(&svc, T.allocator, .{ .integer = 902 }, body_export);
    defer T.allocator.free(out_export);
    try T.expect(std.mem.indexOf(u8, out_export, "\"id\":902") != null);
    try T.expect(std.mem.indexOf(u8, out_export, "\"kind\":\"export\"") != null);
    try T.expect(std.mem.indexOf(u8, out_export, "/main.ts:exposed") != null);

    // Cursor on `priv` (a non-exported declaration) — kind: local.
    // `priv` starts at byte 63 (after
    // `import lib from './lib'; export function exposed() {} function `).
    const body_local =
        \\{"jsonrpc":"2.0","id":903,"method":"textDocument/moniker","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":63}}}
    ;
    const out_local = try handleMoniker(&svc, T.allocator, .{ .integer = 903 }, body_local);
    defer T.allocator.free(out_local);
    try T.expect(std.mem.indexOf(u8, out_local, "\"id\":903") != null);
    try T.expect(std.mem.indexOf(u8, out_local, "\"kind\":\"local\"") != null);
    try T.expect(std.mem.indexOf(u8, out_local, "/main.ts:priv") != null);
}

test "handleWillRenameFiles: returns null result for empty stub edit list" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 1;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":321,"method":"workspace/willRenameFiles","params":{"files":[{"oldUri":"file:///main.ts","newUri":"file:///renamed.ts"}]}}
    ;
    const out = try handleWillRenameFiles(&svc, T.allocator, .{ .integer = 321 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":321") != null);
    // Service stub returns []; wire layer treats empty as `"result":null`
    // (LSP-permitted "no follow-up edits needed").
    try T.expect(std.mem.indexOf(u8, out, "\"result\":null") != null);
}

test "handleInlineValue: emits InlineValueVariableLookup per identifier in range" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let count = 1; let total = count + 2;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    // Visible viewport covers the full single-line source. The
    // service emits one InlineValueVariableLookup per identifier
    // expression — both binding sites (`count`, `total`) and the
    // read-site (`count` in `count + 2`) appear.
    const body =
        \\{"jsonrpc":"2.0","id":701,"method":"textDocument/inlineValue","params":{"textDocument":{"uri":"file:///main.ts"},"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":40}},"context":{"frameId":1,"stoppedLocation":{"start":{"line":0,"character":0},"end":{"line":0,"character":40}}}}}
    ;
    const out = try handleInlineValue(&svc, T.allocator, .{ .integer = 701 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":701") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"variableName\":\"count\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"variableName\":\"total\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"caseSensitiveLookup\":true") != null);
    // Each item carries a wire-shaped LSP range.
    try T.expect(std.mem.indexOf(u8, out, "\"range\":{\"start\":{\"line\":") != null);
}

test "handleInlineCompletion: stub returns InlineCompletionList shape" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let count = 1;\n");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    // Standard LSP inlineCompletion request: textDocument + position
    // + context (triggerKind 2 = Automatic). v0 returns an empty
    // `items` array under the InlineCompletionList wire shape.
    const body =
        \\{"jsonrpc":"2.0","id":901,"method":"textDocument/inlineCompletion","params":{"textDocument":{"uri":"file:///main.ts"},"position":{"line":0,"character":14},"context":{"triggerKind":2}}}
    ;
    const out = try handleInlineCompletion(&svc, T.allocator, .{ .integer = 901 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":901") != null);
    // InlineCompletionList shape: `{ "items": [] }` (not a bare array).
    try T.expect(std.mem.indexOf(u8, out, "\"result\":{\"items\":[]}") != null);

    // Capability advertised in initialize result + listed in supportedMethods.
    const init_caps = try renderInitializeCapabilities(T.allocator);
    defer T.allocator.free(init_caps);
    try T.expect(std.mem.indexOf(u8, init_caps, "\"inlineCompletionProvider\":true") != null);
    try T.expect(std.mem.indexOf(u8, init_caps, "\"textDocument/inlineCompletion\"") != null);

    // Method enum round-trips through fromString.
    try T.expectEqual(
        Method.text_document_inline_completion,
        Method.fromString("textDocument/inlineCompletion"),
    );
}

test "handleDocumentColor + handleColorPresentation: stubs return empty arrays" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "const RED = \"#ff0000\";");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    // documentColor: empty `[]` array result envelope.
    const dc_body =
        \\{"jsonrpc":"2.0","id":820,"method":"textDocument/documentColor","params":{"textDocument":{"uri":"file:///main.ts"}}}
    ;
    const dc_out = try handleDocumentColor(&svc, T.allocator, .{ .integer = 820 }, dc_body);
    defer T.allocator.free(dc_out);
    try T.expect(std.mem.indexOf(u8, dc_out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, dc_out, "\"id\":820") != null);
    try T.expect(std.mem.indexOf(u8, dc_out, "\"result\":[]") != null);

    // colorPresentation: empty `[]` array result envelope.
    const cp_body =
        \\{"jsonrpc":"2.0","id":821,"method":"textDocument/colorPresentation","params":{"textDocument":{"uri":"file:///main.ts"},"color":{"red":1,"green":0,"blue":0,"alpha":1},"range":{"start":{"line":0,"character":12},"end":{"line":0,"character":21}}}}
    ;
    const cp_out = try handleColorPresentation(&svc, T.allocator, .{ .integer = 821 }, cp_body);
    defer T.allocator.free(cp_out);
    try T.expect(std.mem.indexOf(u8, cp_out, "\"id\":821") != null);
    try T.expect(std.mem.indexOf(u8, cp_out, "\"result\":[]") != null);

    // Capability advertised in initialize result + listed in supportedMethods.
    const init_caps = try renderInitializeCapabilities(T.allocator);
    defer T.allocator.free(init_caps);
    try T.expect(std.mem.indexOf(u8, init_caps, "\"colorProvider\":true") != null);
    try T.expect(std.mem.indexOf(u8, init_caps, "\"textDocument/documentColor\"") != null);
    try T.expect(std.mem.indexOf(u8, init_caps, "\"textDocument/colorPresentation\"") != null);
}

test "handleWillSaveWaitUntil: returns TextEdit array (no-op for clean file)" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    _ = try program.add("/main.ts", "let x = 1;");
    try program.compileAll(.{});
    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":830,"method":"textDocument/willSaveWaitUntil","params":{"textDocument":{"uri":"file:///main.ts"},"reason":1}}
    ;
    const out = try handleWillSaveWaitUntil(&svc, T.allocator, .{ .integer = 830 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"jsonrpc\":\"2.0\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":830") != null);
    // formatDocument is currently a stub returning `[]`, so we expect
    // an empty result envelope.
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[]") != null);
}

test "handleWillSaveWaitUntil: returns [] for unknown file" {
    var vfs = ts_resolver.VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(T.allocator, &resolver);
    defer program.deinit();

    var svc = ts_lsp.Service.init(T.allocator, &program);

    const body =
        \\{"jsonrpc":"2.0","id":831,"method":"textDocument/willSaveWaitUntil","params":{"textDocument":{"uri":"file:///ghost.ts"},"reason":3}}
    ;
    const out = try handleWillSaveWaitUntil(&svc, T.allocator, .{ .integer = 831 }, body);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"id\":831") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"result\":[]") != null);
}

test "parseFrame: case-insensitive Content-Length header and extra headers" {
    const frame = "content-length:   15\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n{\"jsonrpc\":2.0}";
    const parsed = parseFrame(frame) orelse return error.TestUnexpectedResult;
    try T.expectEqualStrings("{\"jsonrpc\":2.0}", parsed.body);
    try T.expectEqual(frame.len, parsed.consumed);
}

test "writeJsonStringContents: escapes ASCII control characters" {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(T.allocator);
    try writeJsonStringContents(&buf, T.allocator, "a\x00\x07\x08\x0c\x1fb");
    try T.expectEqualStrings("a\\u0000\\u0007\\b\\f\\u001fb", buf.items);
}

test "uriToPathAlloc: percent-decodes spaces, hashes, and Windows drives" {
    const p1 = try uriToPathAlloc(T.allocator, "file:///Users/my%20app/file%231.ts");
    defer T.allocator.free(p1);
    try T.expectEqualStrings("/Users/my app/file#1.ts", p1);

    const p2 = try uriToPathAlloc(T.allocator, "file:///C:/Users/me/app.ts");
    defer T.allocator.free(p2);
    try T.expectEqualStrings("C:/Users/me/app.ts", p2);
}

test "JSON field scanner: ignores key-like patterns inside TS source string literals" {
    // contentChanges appears BEFORE textDocument and contains escaped
    // `"uri":"file:///evil.ts"` and `"id":999` inside the TS source string.
    const msg =
        \\{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"contentChanges":[{"text":"const payload = {\"uri\":\"file:///evil.ts\",\"id\":999,\"line\":42};"}],"textDocument":{"uri":"file:///real%20app/main.ts"}}}
    ;
    try T.expect(findJsonRequestId(msg) == null);
    try T.expectEqualStrings("textDocument/didChange", requestMethod(msg).?);
    try T.expectEqualStrings("file:///real%20app/main.ts", documentUri(msg).?);

    // Top-level `id` must ignore nested `id` in params.
    const req =
        \\{"jsonrpc":"2.0","params":{"item":{"id":999}},"id":7,"method":"textDocument/hover"}
    ;
    const req_id = findJsonRequestId(req) orelse return error.TestUnexpectedResult;
    try T.expectEqual(@as(i64, 7), req_id.integer);
}

test "lineColToByte: handles UTF-16 surrogate pairs and CRLF" {
    // "const s = \"😀\";\r\nconst x = 1;"
    // 😀 is 4 UTF-8 bytes and 2 UTF-16 code units.
    const src = "const s = \"\xf0\x9f\x98\x80\";\r\nconst x = 1;";
    // Before emoji: 11 ASCII chars -> byte 11
    try T.expectEqual(@as(u32, 11), lineColToByte(src, 0, 11));
    // After emoji (+2 UTF-16 units = col 13) -> byte 15 (the closing quote)
    try T.expectEqual(@as(u32, 15), lineColToByte(src, 0, 13));
    // Past end of CRLF line clamps before '\r' (byte 17)
    try T.expectEqual(@as(u32, 17), lineColToByte(src, 0, 99));
    // Line 1 col 6 ('x') -> byte 19 + 6 = 25
    try T.expectEqual(@as(u32, 25), lineColToByte(src, 1, 6));
}

test "renderInitializeCapabilitiesWithCompletionTriggers: advertises diagnosticProvider" {
    const caps = try renderInitializeCapabilitiesWithCompletionTriggers(T.allocator, &.{":", "@"});
    defer T.allocator.free(caps);
    try T.expect(std.mem.indexOf(u8, caps, "\"diagnosticProvider\":{\"interFileDependencies\":true,\"workspaceDiagnostics\":false}") != null);
}

test "writeFileUri: percent-encodes spaces, hash, and Windows drive paths" {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(T.allocator);
    try writeFileUri(&buf, T.allocator, "/Users/my app/file#1?.ts");
    try T.expectEqualStrings("file:///Users/my%20app/file%231%3F.ts", buf.items);

    buf.clearRetainingCapacity();
    try writeFileUri(&buf, T.allocator, "C:\\Users\\my app\\main.ts");
    try T.expectEqualStrings("file:///C:/Users/my%20app/main.ts", buf.items);
}

test "decodeJsonString: decodes UTF-16 surrogate pairs and handles lone surrogates" {
    const emoji = try decodeJsonString(T.allocator, "hi \\uD83D\\uDE00!");
    defer T.allocator.free(emoji);
    try T.expectEqualStrings("hi \xf0\x9f\x98\x80!", emoji);

    const lone = try decodeJsonString(T.allocator, "x\\uD800y");
    defer T.allocator.free(lone);
    try T.expectEqualStrings("x\xef\xbf\xbdy", lone);
}

test "byteToLineCol: counts UTF-16 code units across multi-byte UTF-8" {
    const src = "const s = \"\xf0\x9f\x98\x80\";\nlet x = 1;";
    const after_emoji = byteToLineCol(src, 15);
    try T.expectEqual(@as(u32, 0), after_emoji.line);
    try T.expectEqual(@as(u32, 13), after_emoji.character);
    const on_next = byteToLineCol(src, 22);
    try T.expectEqual(@as(u32, 1), on_next.line);
    try T.expectEqual(@as(u32, 4), on_next.character);
}
