const std = @import("std");
const DocParser = @import("parser.zig").DocParser;
const DocItem = DocParser.DocItem;

/// HTML documentation generator
///
/// Generates static HTML documentation with:
/// - Navigation sidebar
/// - Search functionality
/// - Syntax highlighting
/// - Responsive design
/// - Dark/light mode support
pub const HTMLGenerator = struct {
    allocator: std.mem.Allocator,
    output_dir: []const u8,
    title: []const u8,
    theme: Theme,

    pub const Theme = enum {
        light,
        dark,
        auto,
    };

    pub fn init(allocator: std.mem.Allocator, output_dir: []const u8, title: []const u8) HTMLGenerator {
        return .{
            .allocator = allocator,
            .output_dir = output_dir,
            .title = title,
            .theme = .auto,
        };
    }

    /// Generate complete documentation site
    pub fn generate(self: *HTMLGenerator, items: []const DocItem) !void {
        // Create output directory
        try std.fs.cwd().makePath(self.output_dir);

        // Generate index page
        try self.generateIndex(items);

        // Generate individual pages
        for (items) |item| {
            try self.generateItemPage(item, items);
        }

        // Generate search index
        try self.generateSearchIndex(items);

        // Copy static assets
        try self.copyAssets();
    }

    fn writeEscapedHtml(writer: anytype, text: []const u8) !void {
        for (text) |c| {
            switch (c) {
                '&' => try writer.writeAll("&amp;"),
                '<' => try writer.writeAll("&lt;"),
                '>' => try writer.writeAll("&gt;"),
                '"' => try writer.writeAll("&quot;"),
                '\'' => try writer.writeAll("&#39;"),
                else => try writer.writeByte(c),
            }
        }
    }

    fn writeEscapedJson(writer: anytype, text: []const u8) !void {
        for (text) |c| {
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

    fn sanitizeFilename(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        var out = std.ArrayList(u8).init(allocator);
        errdefer out.deinit();
        var replaced = false;
        for (name) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') {
                try out.append(c);
            } else {
                try out.append('_');
                replaced = true;
            }
        }
        if (out.items.len == 0) try out.appendSlice("item");
        // Append a short hash suffix whenever characters were replaced so
        // distinct identifiers like `foo.bar` and `foo_bar` never collide.
        if (replaced) {
            var h: u32 = 2166136261;
            for (name) |b| {
                h ^= b;
                h *%= 16777619;
            }
            try out.writer().print("_{x:0>8}", .{h});
        }
        return out.toOwnedSlice();
    }

    fn generateIndex(self: *HTMLGenerator, items: []const DocItem) !void {
        const path = try std.fs.path.join(self.allocator, &.{ self.output_dir, "index.html" });
        defer self.allocator.free(path);

        const file = try std.fs.cwd().createFile(path, .{});
        defer file.close();

        const writer = file.writer();

        try self.writeHeader(writer, "Home", null);

        try writer.writeAll("<main>\n<h1>");
        try writeEscapedHtml(writer, self.title);
        try writer.writeAll("</h1>\n");

        // Group by kind (all ItemKind variants)
        try self.writeSection(writer, "Modules", items, .module);
        try self.writeSection(writer, "Functions", items, .function);
        try self.writeSection(writer, "Types", items, .struct_type);
        try self.writeSection(writer, "Enums", items, .enum_type);
        try self.writeSection(writer, "Traits", items, .trait_type);
        try self.writeSection(writer, "Type Aliases", items, .type_alias);
        try self.writeSection(writer, "Constants", items, .constant);

        try writer.writeAll("</main>\n");
        try self.writeFooter(writer);
    }

    fn writeSection(
        self: *HTMLGenerator,
        writer: anytype,
        title: []const u8,
        items: []const DocItem,
        kind: DocItem.ItemKind,
    ) !void {
        var has_items = false;
        for (items) |item| {
            if (item.kind == kind) {
                has_items = true;
                break;
            }
        }

        if (!has_items) return;

        try writer.writeAll("<section>\n<h2>");
        try writeEscapedHtml(writer, title);
        try writer.writeAll("</h2>\n<ul class=\"item-list\">\n");

        for (items) |item| {
            if (item.kind == kind) {
                const safe_name = try sanitizeFilename(self.allocator, item.name);
                defer self.allocator.free(safe_name);
                try writer.writeAll("<li>\n  <a href=\"");
                try writeEscapedHtml(writer, safe_name);
                try writer.writeAll(".html\">");
                try writeEscapedHtml(writer, item.name);
                try writer.writeAll("</a>\n  <p>");
                try writeEscapedHtml(writer, item.description);
                try writer.writeAll("</p>\n</li>\n");
            }
        }

        try writer.writeAll("</ul>\n</section>\n");
    }

    fn generateItemPage(self: *HTMLGenerator, item: DocItem, all_items: []const DocItem) !void {
        _ = all_items;

        const safe_name = try sanitizeFilename(self.allocator, item.name);
        defer self.allocator.free(safe_name);

        const filename = try std.fmt.allocPrint(self.allocator, "{s}.html", .{safe_name});
        defer self.allocator.free(filename);

        const path = try std.fs.path.join(self.allocator, &.{ self.output_dir, filename });
        defer self.allocator.free(path);

        const file = try std.fs.cwd().createFile(path, .{});
        defer file.close();

        const writer = file.writer();

        try self.writeHeader(writer, item.name, item.signature);

        try writer.writeAll("<main>\n<h1>");
        try writeEscapedHtml(writer, item.name);
        try writer.writeAll("</h1>\n");

        if (item.signature) |sig| {
            try writer.writeAll("<pre class=\"signature\"><code>");
            try writeEscapedHtml(writer, sig);
            try writer.writeAll("</code></pre>\n");
        }

        try writer.writeAll("<div class=\"description\">");
        try writeEscapedHtml(writer, item.description);
        try writer.writeAll("</div>\n");

        // Parameters
        if (item.params.len > 0) {
            try writer.writeAll("<h2>Parameters</h2>\n<dl class=\"params\">\n");
            for (item.params) |param| {
                try writer.writeAll("<dt><code>");
                try writeEscapedHtml(writer, param.name);
                try writer.writeAll("</code>");
                if (param.type_name) |type_name| {
                    try writer.writeAll(": <span class=\"type\">");
                    try writeEscapedHtml(writer, type_name);
                    try writer.writeAll("</span>");
                }
                try writer.writeAll("</dt>\n<dd>");
                try writeEscapedHtml(writer, param.description);
                try writer.writeAll("</dd>\n");
            }
            try writer.writeAll("</dl>\n");
        }

        // Return value
        if (item.returns) |returns| {
            try writer.writeAll("<h2>Returns</h2>\n<p>");
            try writeEscapedHtml(writer, returns);
            try writer.writeAll("</p>\n");
        }

        // Examples
        if (item.examples.len > 0) {
            try writer.writeAll("<h2>Examples</h2>\n");
            for (item.examples) |example| {
                if (example.description) |desc| {
                    try writer.writeAll("<p>");
                    try writeEscapedHtml(writer, desc);
                    try writer.writeAll("</p>\n");
                }
                try writer.writeAll("<pre><code class=\"language-home\">");
                try writeEscapedHtml(writer, example.code);
                try writer.writeAll("</code></pre>\n");
            }
        }

        // Tags
        if (item.tags.count() > 0) {
            try writer.writeAll("<h2>Additional Information</h2>\n<dl>\n");
            var tag_it = item.tags.iterator();
            while (tag_it.next()) |entry| {
                try writer.writeAll("<dt>");
                try writeEscapedHtml(writer, entry.key_ptr.*);
                try writer.writeAll("</dt>\n<dd>");
                try writeEscapedHtml(writer, entry.value_ptr.*);
                try writer.writeAll("</dd>\n");
            }
            try writer.writeAll("</dl>\n");
        }

        try writer.writeAll("</main>\n");
        try self.writeFooter(writer);
    }

    fn writeHeader(self: *HTMLGenerator, writer: anytype, page_title: []const u8, subtitle: ?[]const u8) !void {
        try writer.writeAll(
            \\<!DOCTYPE html>
            \\<html lang="en">
            \\<head>
            \\  <meta charset="UTF-8">
            \\  <meta name="viewport" content="width=device-width, initial-scale=1.0">
            \\  <title>
        );
        try writeEscapedHtml(writer, page_title);
        try writer.writeAll(" - ");
        try writeEscapedHtml(writer, self.title);
        try writer.writeAll(
            \\</title>
            \\  <link rel="stylesheet" href="style.css">
            \\  <script src="search.js" defer></script>
            \\</head>
            \\<body>
            \\<nav class="sidebar">
            \\  <div class="logo">
            \\    <h1>
        );
        try writeEscapedHtml(writer, self.title);
        try writer.writeAll(
            \\</h1>
            \\  </div>
            \\  <input type="search" id="search" placeholder="Search...">
            \\  <div id="search-results"></div>
            \\</nav>
            \\<div class="content">
            \\
        );

        if (subtitle) |sub| {
            try writer.writeAll("<div class=\"subtitle\">");
            try writeEscapedHtml(writer, sub);
            try writer.writeAll("</div>\n");
        }
    }

    fn writeFooter(self: *HTMLGenerator, writer: anytype) !void {
        _ = self;
        try writer.writeAll(
            \\</div>
            \\</body>
            \\</html>
            \\
        );
    }

    fn generateSearchIndex(self: *HTMLGenerator, items: []const DocItem) !void {
        const path = try std.fs.path.join(self.allocator, &.{ self.output_dir, "search-index.json" });
        defer self.allocator.free(path);

        const file = try std.fs.cwd().createFile(path, .{});
        defer file.close();

        const writer = file.writer();

        try writer.writeAll("[\n");
        for (items, 0..) |item, i| {
            const safe_name = try sanitizeFilename(self.allocator, item.name);
            defer self.allocator.free(safe_name);

            if (i > 0) try writer.writeAll(",\n");
            try writer.writeAll("  {\n    \"name\": \"");
            try writeEscapedJson(writer, item.name);
            try writer.writeAll("\",\n    \"kind\": \"");
            try writeEscapedJson(writer, @tagName(item.kind));
            try writer.writeAll("\",\n    \"description\": \"");
            try writeEscapedJson(writer, item.description);
            try writer.writeAll("\",\n    \"url\": \"");
            try writeEscapedJson(writer, safe_name);
            try writer.writeAll(".html\"\n  }");
        }
        try writer.writeAll("\n]\n");
    }

    fn copyAssets(self: *HTMLGenerator) !void {
        // Copy CSS
        try self.writeCSS();
        // Copy JavaScript
        try self.writeJS();
    }

    fn writeCSS(self: *HTMLGenerator) !void {
        const path = try std.fs.path.join(self.allocator, &.{ self.output_dir, "style.css" });
        defer self.allocator.free(path);

        const file = try std.fs.cwd().createFile(path, .{});
        defer file.close();

        try file.writeAll(
            \\:root {
            \\  --bg-color: #ffffff;
            \\  --text-color: #24292e;
            \\  --sidebar-bg: #f6f8fa;
            \\  --border-color: #e1e4e8;
            \\  --link-color: #0366d6;
            \\  --code-bg: #f6f8fa;
            \\}
            \\
            \\@media (prefers-color-scheme: dark) {
            \\  :root {
            \\    --bg-color: #0d1117;
            \\    --text-color: #c9d1d9;
            \\    --sidebar-bg: #161b22;
            \\    --border-color: #30363d;
            \\    --link-color: #58a6ff;
            \\    --code-bg: #161b22;
            \\  }
            \\}
            \\
            \\* {
            \\  margin: 0;
            \\  padding: 0;
            \\  box-sizing: border-box;
            \\}
            \\
            \\body {
            \\  font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
            \\  background: var(--bg-color);
            \\  color: var(--text-color);
            \\  display: flex;
            \\  min-height: 100vh;
            \\}
            \\
            \\.sidebar {
            \\  width: 300px;
            \\  background: var(--sidebar-bg);
            \\  border-right: 1px solid var(--border-color);
            \\  padding: 20px;
            \\  position: fixed;
            \\  height: 100vh;
            \\  overflow-y: auto;
            \\}
            \\
            \\.content {
            \\  margin-left: 300px;
            \\  padding: 40px;
            \\  max-width: 900px;
            \\  width: 100%;
            \\}
            \\
            \\h1 { font-size: 2em; margin-bottom: 0.5em; }
            \\h2 { font-size: 1.5em; margin-top: 1.5em; margin-bottom: 0.5em; }
            \\
            \\pre {
            \\  background: var(--code-bg);
            \\  padding: 15px;
            \\  border-radius: 6px;
            \\  overflow-x: auto;
            \\}
            \\
            \\code {
            \\  font-family: "SF Mono", Monaco, monospace;
            \\  font-size: 0.9em;
            \\}
            \\
            \\a {
            \\  color: var(--link-color);
            \\  text-decoration: none;
            \\}
            \\
            \\a:hover {
            \\  text-decoration: underline;
            \\}
            \\
            \\.signature {
            \\  margin: 20px 0;
            \\}
            \\
            \\.params dt {
            \\  font-weight: 600;
            \\  margin-top: 10px;
            \\}
            \\
            \\.params dd {
            \\  margin-left: 20px;
            \\  margin-bottom: 10px;
            \\}
            \\
        );
    }

    fn writeJS(self: *HTMLGenerator) !void {
        const path = try std.fs.path.join(self.allocator, &.{ self.output_dir, "search.js" });
        defer self.allocator.free(path);

        const file = try std.fs.cwd().createFile(path, .{});
        defer file.close();

        try file.writeAll(
            \\let searchIndex = [];
            \\
            \\fetch('search-index.json')
            \\  .then(r => r.json())
            \\  .then(data => {
            \\    searchIndex = data;
            \\    setupSearch();
            \\  });
            \\
            \\function setupSearch() {
            \\  const searchInput = document.getElementById('search');
            \\  const resultsDiv = document.getElementById('search-results');
            \\
            \\  searchInput.addEventListener('input', (e) => {
            \\    const query = e.target.value.toLowerCase();
            \\    if (!query) {
            \\      resultsDiv.innerHTML = '';
            \\      return;
            \\    }
            \\
            \\    const results = searchIndex.filter(item =>
            \\      item.name.toLowerCase().includes(query) ||
            \\      item.description.toLowerCase().includes(query)
            \\    ).slice(0, 10);
            \\
            \\    resultsDiv.textContent = '';
            \\    for (const item of results) {
            \\      const card = document.createElement('div');
            \\      card.className = 'search-result';
            \\      const link = document.createElement('a');
            \\      link.href = item.url;
            \\      const title = document.createElement('strong');
            \\      title.textContent = item.name;
            \\      const kind = document.createElement('span');
            \\      kind.className = 'kind';
            \\      kind.textContent = item.kind;
            \\      const desc = document.createElement('p');
            \\      desc.textContent = item.description.slice(0, 100) + '...';
            \\      link.append(title, kind, desc);
            \\      card.append(link);
            \\      resultsDiv.append(card);
            \\    }
            \\  });
            \\}
            \\
        );
    }
};
