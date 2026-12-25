//! Public-C adapter for Home's CommonMark/GFM HTML and JS-callback renderers.
const std = @import("std");
const _tool_md_mod = @import("tool_markdown_parser");
const md = if (@hasDecl(_tool_md_mod, "tool_markdown_parser")) _tool_md_mod.tool_markdown_parser else _tool_md_mod;
const callback = @import("callback.zig");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const fs = @import("tool_fs.zig");

fn failure(ctx: *types.JSContextRef, object: *types.JSObject, err: anyerror) ?*types.JSValue {
    fs.set(ctx, object, "error", fs.text(ctx, @errorName(err)));
    return @ptrCast(object);
}

fn sourceText(ctx: *types.JSContextRef, value: ?*types.JSValue, allocator: std.mem.Allocator) ![]u8 {
    const string = api.JSValueToStringCopy(ctx, value, null) orelse return error.OutOfMemory;
    defer api.JSStringRelease(string);
    const length = api.JSStringGetLength(string);
    if (length == 0) return allocator.dupe(u8, "");
    const chars = try allocator.dupe(u16, api.JSStringGetCharactersPtr(string)[0..length]);
    for (chars) |*char| char.* = std.mem.nativeToLittle(u16, char.*);
    // JSC's UTF-8 CString conversion can stop at an unpaired surrogate. Bun's
    // Markdown input conversion replaces it and continues through the full text.
    return std.fmt.allocPrint(allocator, "{f}", .{std.unicode.fmtUtf16Le(chars)});
}

fn makeUtf8JsString(ctx: *types.JSContextRef, allocator: std.mem.Allocator, bytes: []const u8) !*types.JSValue {
    const normalized = if (std.unicode.utf8ValidateSlice(bytes))
        bytes
    else
        try std.fmt.allocPrint(allocator, "{f}", .{std.unicode.fmtUtf8(bytes)});
    const chars = try std.unicode.utf8ToUtf16LeAlloc(allocator, normalized);
    for (chars) |*char| char.* = std.mem.littleToNative(u16, char.*);
    const string = api.JSStringCreateWithCharacters(chars.ptr, chars.len) orelse return error.OutOfMemory;
    defer api.JSStringRelease(string);
    return api.JSValueMakeString(ctx, string) orelse return error.OutOfMemory;
}

fn extractInputBytes(
    c: *types.JSContextRef,
    arg: ?*types.JSValue,
    allocator: std.mem.Allocator,
    copy_typed_array: bool,
    exception: api.ExceptionRef,
) ![]const u8 {
    if (api.JSValueIsString(c, arg)) {
        return sourceText(c, arg, allocator);
    }
    const kind = api.JSValueGetTypedArrayType(c, arg, exception);
    if (kind == .kJSTypedArrayTypeNone or kind == .kJSTypedArrayTypeArrayBuffer) return error.UnsupportedInput;
    const object = api.JSValueToObject(c, arg, exception) orelse return error.UnsupportedInput;
    const length = api.JSObjectGetTypedArrayByteLength(c, object, exception);
    if (length == 0) return &.{};
    const offset = api.JSObjectGetTypedArrayByteOffset(c, object, exception);
    const raw = api.JSObjectGetTypedArrayBytesPtr(c, object, exception);
    const bytes: [*]const u8 = @ptrCast(raw orelse return error.UnsupportedInput);
    const slice = bytes[offset..][0..length];
    return if (copy_typed_array) try allocator.dupe(u8, slice) else slice;
}

fn render(ctx: ?*types.JSContextRef, function: ?*types.JSObject, this: ?*types.JSObject, count: usize, args: [*c]const ?*types.JSValue, exception: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    const result = api.JSObjectMake(c, null, null) orelse return null;
    api.JSValueProtect(c, @ptrCast(result));
    defer api.JSValueUnprotect(c, @ptrCast(result));
    if (count < 2 or args[0] == null or args[1] == null) return failure(c, result, error.InvalidArguments);
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const json = fs.string(c, args[1], allocator) orelse return failure(c, result, error.OutOfMemory);
    const options = std.json.parseFromSlice(md.Options, allocator, json, .{}) catch |err| return failure(c, result, err);
    defer options.deinit();
    const input = extractInputBytes(c, args[0], allocator, false, exception) catch |err| return failure(c, result, err);
    if (input.len > std.math.maxInt(u32)) return failure(c, result, error.InputTooLarge);
    const html = md.renderToHtmlWithOptions(input, allocator, options.value) catch |err| return failure(c, result, err);
    const value = makeUtf8JsString(c, allocator, html) catch |err| return failure(c, result, err);
    fs.set(c, result, "html", value);
    return @ptrCast(result);
}

fn extractLanguage(src_text: []const u8, info_beg: u32) []const u8 {
    var lang_end: u32 = info_beg;
    while (lang_end < src_text.len) {
        const ch = src_text[lang_end];
        if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') break;
        lang_end += 1;
    }
    if (lang_end > info_beg) return src_text[info_beg..lang_end];
    return "";
}

const CapiCallbackRenderer = struct {
    ctx: *types.JSContextRef,
    allocator: std.mem.Allocator,
    src_text: []const u8,
    stack: std.ArrayListUnmanaged(StackEntry) = .empty,
    callbacks: Callbacks = .{},
    heading_tracker: md.helpers.HeadingIdTracker,
    thrown_exception: ?*types.JSValue = null,

    const Callbacks = struct {
        heading: ?*types.JSObject = null,
        paragraph: ?*types.JSObject = null,
        blockquote: ?*types.JSObject = null,
        code: ?*types.JSObject = null,
        list: ?*types.JSObject = null,
        listItem: ?*types.JSObject = null,
        hr: ?*types.JSObject = null,
        table: ?*types.JSObject = null,
        thead: ?*types.JSObject = null,
        tbody: ?*types.JSObject = null,
        tr: ?*types.JSObject = null,
        th: ?*types.JSObject = null,
        td: ?*types.JSObject = null,
        html: ?*types.JSObject = null,
        strong: ?*types.JSObject = null,
        emphasis: ?*types.JSObject = null,
        link: ?*types.JSObject = null,
        image: ?*types.JSObject = null,
        codespan: ?*types.JSObject = null,
        strikethrough: ?*types.JSObject = null,
        text: ?*types.JSObject = null,
    };

    const StackEntry = struct {
        buffer: std.ArrayListUnmanaged(u8) = .empty,
        block_type: md.BlockType = .doc,
        data: u32 = 0,
        flags: u32 = 0,
        child_index: u32 = 0,
        detail: md.SpanDetail = .{},
    };

    fn init(ctx: *types.JSContextRef, allocator: std.mem.Allocator, src_text: []const u8, heading_ids: bool) !CapiCallbackRenderer {
        var self: CapiCallbackRenderer = .{
            .ctx = ctx,
            .allocator = allocator,
            .src_text = src_text,
            .heading_tracker = md.helpers.HeadingIdTracker.init(heading_ids),
        };
        try self.stack.append(allocator, .{});
        return self;
    }

    fn deinit(self: *CapiCallbackRenderer) void {
        const cb_names = .{
            "heading", "paragraph", "blockquote", "code", "list", "listItem", "hr",
            "table", "thead", "tbody", "tr", "th", "td", "html",
            "strong", "emphasis", "link", "image", "codespan", "strikethrough", "text",
        };
        inline for (cb_names) |cb_name| {
            if (@field(self.callbacks, cb_name)) |cb| {
                api.JSValueUnprotect(self.ctx, @ptrCast(cb));
                @field(self.callbacks, cb_name) = null;
            }
        }
        for (self.stack.items) |*entry| {
            entry.buffer.deinit(self.allocator);
        }
        self.stack.deinit(self.allocator);
        self.heading_tracker.deinit(self.allocator);
    }

    fn getCallableProp(self: *CapiCallbackRenderer, obj: *types.JSObject, name: [*:0]const u8) md.JSError!?*types.JSObject {
        const key = api.JSStringCreateWithUTF8CString(name) orelse return error.OutOfMemory;
        defer api.JSStringRelease(key);
        var exc: ?*types.JSValue = null;
        const val = api.JSObjectGetProperty(self.ctx, obj, key, &exc);
        if (exc) |thrown| {
            self.thrown_exception = thrown;
            api.JSValueProtect(self.ctx, thrown);
            return error.JSError;
        }
        const v = val orelse return null;
        if (!api.JSValueIsObject(self.ctx, v)) return null;
        const fn_obj = api.JSValueToObject(self.ctx, v, null) orelse return null;
        if (!api.JSObjectIsFunction(self.ctx, fn_obj)) return null;
        return fn_obj;
    }

    fn extractCallbacks(self: *CapiCallbackRenderer, cb_val: ?*types.JSValue) md.JSError!void {
        const v = cb_val orelse return;
        if (api.JSValueIsUndefined(self.ctx, v) or api.JSValueIsNull(self.ctx, v) or !api.JSValueIsObject(self.ctx, v)) return;
        const obj = api.JSValueToObject(self.ctx, v, null) orelse return;
        const cb_names = .{
            "heading", "paragraph", "blockquote", "code", "list", "listItem", "hr",
            "table", "thead", "tbody", "tr", "th", "td", "html",
            "strong", "emphasis", "link", "image", "codespan", "strikethrough", "text",
        };
        inline for (cb_names) |cb_name| {
            const cb = try self.getCallableProp(obj, cb_name);
            if (cb) |fn_obj| api.JSValueProtect(self.ctx, @ptrCast(fn_obj));
            @field(self.callbacks, cb_name) = cb;
        }
    }

    fn renderer(self: *CapiCallbackRenderer) md.Renderer {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: md.Renderer.VTable = .{
        .enterBlock = enterBlockImpl,
        .leaveBlock = leaveBlockImpl,
        .enterSpan = enterSpanImpl,
        .leaveSpan = leaveSpanImpl,
        .text = textImpl,
    };

    fn appendToTop(self: *CapiCallbackRenderer, data: []const u8) error{OutOfMemory}!void {
        if (self.stack.items.len == 0) return;
        const top = &self.stack.items[self.stack.items.len - 1];
        try top.buffer.appendSlice(self.allocator, data);
    }

    fn invokeJsCallback(self: *CapiCallbackRenderer, fn_obj: *types.JSObject, argc: usize, argv: [*c]const ?*types.JSValue) md.JSError!?*types.JSValue {
        var exc: ?*types.JSValue = null;
        const res = api.JSObjectCallAsFunction(self.ctx, fn_obj, null, argc, argv, &exc);
        if (exc) |thrown| {
            self.thrown_exception = thrown;
            api.JSValueProtect(self.ctx, thrown);
            return error.JSError;
        }
        return res;
    }

    fn appendJsReturn(self: *CapiCallbackRenderer, res: ?*types.JSValue) md.JSError!void {
        const v = res orelse return;
        if (api.JSValueIsUndefined(self.ctx, v) or api.JSValueIsNull(self.ctx, v)) return;
        api.JSValueProtect(self.ctx, v);
        defer api.JSValueUnprotect(self.ctx, v);
        const text_bytes = sourceText(self.ctx, v, self.allocator) catch return error.OutOfMemory;
        try self.appendToTop(text_bytes);
    }

    fn popAndCallback(self: *CapiCallbackRenderer, cb_opt: ?*types.JSObject, meta: ?*types.JSObject) md.JSError!void {
        defer if (meta) |m| api.JSValueUnprotect(self.ctx, @ptrCast(m));
        if (self.stack.items.len <= 1) return;
        var entry = self.stack.pop() orelse return;
        defer entry.buffer.deinit(self.allocator);
        const children = entry.buffer.items;
        const fn_obj = cb_opt orelse {
            try self.appendToTop(children);
            return;
        };
        const children_js = makeUtf8JsString(self.ctx, self.allocator, children) catch return error.OutOfMemory;
        api.JSValueProtect(self.ctx, children_js);
        defer api.JSValueUnprotect(self.ctx, children_js);
        if (meta) |m| {
            const argv = [_]?*types.JSValue{ children_js, @ptrCast(m) };
            const res = try self.invokeJsCallback(fn_obj, 2, &argv);
            try self.appendJsReturn(res);
        } else {
            const argv = [_]?*types.JSValue{children_js};
            const res = try self.invokeJsCallback(fn_obj, 1, &argv);
            try self.appendJsReturn(res);
        }
    }

    fn enterBlockImpl(ptr: *anyopaque, block_type: md.BlockType, data: u32, flags: u32) md.JSError!void {
        const self: *CapiCallbackRenderer = @ptrCast(@alignCast(ptr));
        if (block_type == .doc) return;
        if (block_type == .h) {
            self.heading_tracker.enterHeading();
        }
        var child_index: u32 = 0;
        if (block_type == .li and self.stack.items.len > 0) {
            const parent = &self.stack.items[self.stack.items.len - 1];
            child_index = parent.child_index;
            parent.child_index += 1;
        }
        try self.stack.append(self.allocator, .{
            .block_type = block_type,
            .data = data,
            .flags = flags,
            .child_index = child_index,
        });
    }

    fn leaveBlockImpl(ptr: *anyopaque, block_type: md.BlockType, _: u32) md.JSError!void {
        const self: *CapiCallbackRenderer = @ptrCast(@alignCast(ptr));
        if (block_type == .doc) return;
        const cb = self.getBlockCallback(block_type);
        const saved = if (self.stack.items.len > 1) self.stack.items[self.stack.items.len - 1] else StackEntry{};
        const meta = try self.createBlockMeta(block_type, saved.data, saved.flags);
        try self.popAndCallback(cb, meta);
        if (block_type == .h) {
            self.heading_tracker.clearAfterHeading();
        }
    }

    fn enterSpanImpl(ptr: *anyopaque, _: md.SpanType, detail: md.SpanDetail) md.JSError!void {
        const self: *CapiCallbackRenderer = @ptrCast(@alignCast(ptr));
        try self.stack.append(self.allocator, .{ .detail = detail });
    }

    fn leaveSpanImpl(ptr: *anyopaque, span_type: md.SpanType) md.JSError!void {
        const self: *CapiCallbackRenderer = @ptrCast(@alignCast(ptr));
        const cb = self.getSpanCallback(span_type);
        const detail = if (self.stack.items.len > 1) self.stack.items[self.stack.items.len - 1].detail else md.SpanDetail{};
        const meta = try self.createSpanMeta(span_type, detail);
        try self.popAndCallback(cb, meta);
    }

    fn callTextCallback(self: *CapiCallbackRenderer, content: []const u8) md.JSError!void {
        if (self.callbacks.text) |fn_obj| {
            const text_js = makeUtf8JsString(self.ctx, self.allocator, content) catch return error.OutOfMemory;
            api.JSValueProtect(self.ctx, text_js);
            defer api.JSValueUnprotect(self.ctx, text_js);
            const argv = [_]?*types.JSValue{text_js};
            const res = try self.invokeJsCallback(fn_obj, 1, &argv);
            try self.appendJsReturn(res);
        } else {
            try self.appendToTop(content);
        }
    }

    fn textImpl(ptr: *anyopaque, text_type: md.TextType, content: []const u8) md.JSError!void {
        const self: *CapiCallbackRenderer = @ptrCast(@alignCast(ptr));
        self.heading_tracker.trackText(text_type, content, self.allocator);
        switch (text_type) {
            .null_char => try self.appendToTop("\xEF\xBF\xBD"),
            .br, .softbr => try self.appendToTop("\n"),
            .entity => {
                var buf: [8]u8 = undefined;
                const decoded = md.helpers.decodeEntityToUtf8(content, &buf) orelse content;
                try self.callTextCallback(decoded);
            },
            else => try self.callTextCallback(content),
        }
    }

    fn getBlockCallback(self: *CapiCallbackRenderer, block_type: md.BlockType) ?*types.JSObject {
        return switch (block_type) {
            .h => self.callbacks.heading,
            .p => self.callbacks.paragraph,
            .quote => self.callbacks.blockquote,
            .code => self.callbacks.code,
            .ul, .ol => self.callbacks.list,
            .li => self.callbacks.listItem,
            .hr => self.callbacks.hr,
            .table => self.callbacks.table,
            .thead => self.callbacks.thead,
            .tbody => self.callbacks.tbody,
            .tr => self.callbacks.tr,
            .th => self.callbacks.th,
            .td => self.callbacks.td,
            .html => self.callbacks.html,
            .doc => null,
        };
    }

    fn getSpanCallback(self: *CapiCallbackRenderer, span_type: md.SpanType) ?*types.JSObject {
        return switch (span_type) {
            .em => self.callbacks.emphasis,
            .strong => self.callbacks.strong,
            .a => self.callbacks.link,
            .img => self.callbacks.image,
            .code => self.callbacks.codespan,
            .del => self.callbacks.strikethrough,
            else => null,
        };
    }

    fn countListDepth(self: *CapiCallbackRenderer) u32 {
        var depth: u32 = 0;
        const len = self.stack.items.len;
        if (len < 2) return 0;
        for (self.stack.items[0 .. len - 1]) |entry| {
            if (entry.block_type == .ul or entry.block_type == .ol) depth += 1;
        }
        return depth;
    }

    fn parentList(self: *CapiCallbackRenderer) ?*const StackEntry {
        const len = self.stack.items.len;
        if (len < 2) return null;
        const parent = &self.stack.items[len - 2];
        if (parent.block_type == .ul or parent.block_type == .ol) return parent;
        return null;
    }

    /// Returns a JSValueProtect'd meta object (caller must unprotect via popAndCallback).
    fn createBlockMeta(self: *CapiCallbackRenderer, block_type: md.BlockType, data: u32, flags: u32) md.JSError!?*types.JSObject {
        const c = self.ctx;
        switch (block_type) {
            .h => {
                const slug = self.heading_tracker.leaveHeading(self.allocator);
                const obj = api.JSObjectMake(c, null, null) orelse return error.OutOfMemory;
                api.JSValueProtect(c, @ptrCast(obj));
                errdefer api.JSValueUnprotect(c, @ptrCast(obj));
                fs.set(c, obj, "level", api.JSValueMakeNumber(c, @floatFromInt(data)));
                if (slug) |s| {
                    const id_val = makeUtf8JsString(c, self.allocator, s) catch return error.OutOfMemory;
                    fs.set(c, obj, "id", id_val);
                }
                return obj;
            },
            .ol => {
                const obj = api.JSObjectMake(c, null, null) orelse return error.OutOfMemory;
                api.JSValueProtect(c, @ptrCast(obj));
                fs.set(c, obj, "ordered", api.JSValueMakeBoolean(c, true));
                fs.set(c, obj, "start", api.JSValueMakeNumber(c, @floatFromInt(data)));
                fs.set(c, obj, "depth", api.JSValueMakeNumber(c, @floatFromInt(self.countListDepth())));
                return obj;
            },
            .ul => {
                const obj = api.JSObjectMake(c, null, null) orelse return error.OutOfMemory;
                api.JSValueProtect(c, @ptrCast(obj));
                fs.set(c, obj, "ordered", api.JSValueMakeBoolean(c, false));
                fs.set(c, obj, "start", api.JSValueMakeUndefined(c));
                fs.set(c, obj, "depth", api.JSValueMakeNumber(c, @floatFromInt(self.countListDepth())));
                return obj;
            },
            .code => {
                if (flags & md.BLOCK_FENCED_CODE != 0) {
                    const lang = extractLanguage(self.src_text, data);
                    if (lang.len > 0) {
                        const obj = api.JSObjectMake(c, null, null) orelse return error.OutOfMemory;
                        api.JSValueProtect(c, @ptrCast(obj));
                        errdefer api.JSValueUnprotect(c, @ptrCast(obj));
                        const lang_val = makeUtf8JsString(c, self.allocator, lang) catch return error.OutOfMemory;
                        fs.set(c, obj, "language", lang_val);
                        return obj;
                    }
                }
                return null;
            },
            .th, .td => {
                const obj = api.JSObjectMake(c, null, null) orelse return error.OutOfMemory;
                api.JSValueProtect(c, @ptrCast(obj));
                errdefer api.JSValueUnprotect(c, @ptrCast(obj));
                const alignment = md.types.alignmentFromData(data);
                const align_val = if (md.types.alignmentName(alignment)) |align_str|
                    makeUtf8JsString(c, self.allocator, align_str) catch return error.OutOfMemory
                else
                    api.JSValueMakeUndefined(c);
                fs.set(c, obj, "align", align_val);
                return obj;
            },
            .li => {
                const obj = api.JSObjectMake(c, null, null) orelse return error.OutOfMemory;
                api.JSValueProtect(c, @ptrCast(obj));
                const len = self.stack.items.len;
                const item_index = if (len > 1) self.stack.items[len - 1].child_index else 0;
                const parent = self.parentList();
                const is_ordered = parent != null and parent.?.block_type == .ol;
                const enclosing = self.countListDepth();
                const depth: u32 = if (enclosing > 0) enclosing - 1 else 0;
                const task_mark = md.types.taskMarkFromData(data);

                const start_val = if (is_ordered)
                    api.JSValueMakeNumber(c, @floatFromInt(parent.?.data))
                else
                    api.JSValueMakeUndefined(c);
                const checked_val = if (task_mark != 0)
                    api.JSValueMakeBoolean(c, md.types.isTaskChecked(task_mark))
                else
                    api.JSValueMakeUndefined(c);

                fs.set(c, obj, "index", api.JSValueMakeNumber(c, @floatFromInt(item_index)));
                fs.set(c, obj, "depth", api.JSValueMakeNumber(c, @floatFromInt(depth)));
                fs.set(c, obj, "ordered", api.JSValueMakeBoolean(c, is_ordered));
                fs.set(c, obj, "start", start_val);
                fs.set(c, obj, "checked", checked_val);
                return obj;
            },
            else => return null,
        }
    }

    /// Returns a JSValueProtect'd meta object (caller must unprotect via popAndCallback).
    fn createSpanMeta(self: *CapiCallbackRenderer, span_type: md.SpanType, detail: md.SpanDetail) md.JSError!?*types.JSObject {
        const c = self.ctx;
        switch (span_type) {
            .a => {
                const obj = api.JSObjectMake(c, null, null) orelse return error.OutOfMemory;
                api.JSValueProtect(c, @ptrCast(obj));
                errdefer api.JSValueUnprotect(c, @ptrCast(obj));
                const href_val = makeUtf8JsString(c, self.allocator, detail.href) catch return error.OutOfMemory;
                api.JSValueProtect(c, href_val);
                defer api.JSValueUnprotect(c, href_val);
                const title_val = if (detail.title.len > 0)
                    makeUtf8JsString(c, self.allocator, detail.title) catch return error.OutOfMemory
                else
                    api.JSValueMakeUndefined(c);
                fs.set(c, obj, "href", href_val);
                fs.set(c, obj, "title", title_val);
                return obj;
            },
            .img => {
                const obj = api.JSObjectMake(c, null, null) orelse return error.OutOfMemory;
                api.JSValueProtect(c, @ptrCast(obj));
                errdefer api.JSValueUnprotect(c, @ptrCast(obj));
                const src_val = makeUtf8JsString(c, self.allocator, detail.href) catch return error.OutOfMemory;
                fs.set(c, obj, "src", src_val);
                if (detail.title.len > 0) {
                    const title_val = makeUtf8JsString(c, self.allocator, detail.title) catch return error.OutOfMemory;
                    fs.set(c, obj, "title", title_val);
                }
                return obj;
            },
            else => return null,
        }
    }
};

fn renderCallbacks(ctx: ?*types.JSContextRef, function: ?*types.JSObject, this: ?*types.JSObject, count: usize, args: [*c]const ?*types.JSValue, exception: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    const result = api.JSObjectMake(c, null, null) orelse return null;
    api.JSValueProtect(c, @ptrCast(result));
    defer api.JSValueUnprotect(c, @ptrCast(result));
    if (count < 3 or args[0] == null or args[2] == null) return failure(c, result, error.InvalidArguments);
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const json = fs.string(c, args[2], allocator) orelse return failure(c, result, error.OutOfMemory);
    const options = std.json.parseFromSlice(md.Options, allocator, json, .{}) catch |err| return failure(c, result, err);
    defer options.deinit();
    // Copy TypedArray bytes into arena so callbacks that transfer/detach the input buffer stay memory-safe.
    const input = extractInputBytes(c, args[0], allocator, true, exception) catch |err| return failure(c, result, err);
    if (input.len > std.math.maxInt(u32)) return failure(c, result, error.InputTooLarge);

    var cb_renderer = CapiCallbackRenderer.init(c, allocator, input, options.value.heading_ids) catch |err| return failure(c, result, err);
    defer cb_renderer.deinit();

    cb_renderer.extractCallbacks(args[1]) catch |err| {
        if (cb_renderer.thrown_exception) |thrown| {
            defer api.JSValueUnprotect(c, thrown);
            if (exception != null) exception[0] = thrown;
            return null;
        }
        return failure(c, result, err);
    };

    md.renderWithRenderer(input, allocator, options.value, cb_renderer.renderer()) catch |err| {
        if (cb_renderer.thrown_exception) |thrown| {
            defer api.JSValueUnprotect(c, thrown);
            if (exception != null) exception[0] = thrown;
            return null;
        }
        return failure(c, result, err);
    };

    const out_slice = if (cb_renderer.stack.items.len > 0) cb_renderer.stack.items[0].buffer.items else "";
    const value = makeUtf8JsString(c, allocator, out_slice) catch |err| return failure(c, result, err);
    fs.set(c, result, "text", value);
    return @ptrCast(result);
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_render_markdown", render);
    callback.registerCallback(ctx, global, "__home_tool_render_markdown_callbacks", renderCallbacks);
}
