//! The standard-library declarations of the pinned TypeScript release, for
//! projects without a usable TypeScript of their own. `library_graph.zon`
//! names every file; `library_graph.inputs.json` records their hashes.
const std = @import("std");
const graph = @import("library_graph.zon");

/// No host file system holds these files, so they are served from a reserved
/// absolute directory, as the pinned compiler does with `bundled:///libs`.
pub const directory = "/.typescript/lib";

const sources = blk: {
    @setEvalBranchQuota(100_000);
    var entries: [graph.nodes.len]struct { []const u8, []const u8 } = undefined;
    for (0..graph.nodes.len) |index| {
        const file: []const u8 = graph.nodes[index].file;
        entries[index] = .{ file, @embedFile("libraries/" ++ file) };
    }
    break :blk std.StaticStringMap([]const u8).initComptime(entries);
};

/// The declarations behind a path in `directory`, or null for any other path.
pub fn source(path: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, path, directory ++ "/")) return null;
    return sources.get(path[directory.len + 1 ..]);
}

test "bundled libraries match the recorded release" {
    const Inputs = struct { libraries: std.json.ArrayHashMap(struct { sha256: []const u8 }) };
    const parsed = try std.json.parseFromSlice(Inputs, std.testing.allocator, @embedFile("library_graph.inputs.json"), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const recorded = parsed.value.libraries.map;
    try std.testing.expectEqual(sources.keys().len, recorded.count());
    for (recorded.keys(), recorded.values()) |name, entry| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(sources.get(name).?, &digest, .{});
        try std.testing.expectEqualStrings(entry.sha256, &std.fmt.bytesToHex(digest, .lower));
    }
}

test "bundled libraries are found only in their own directory" {
    try std.testing.expect(source(directory ++ "/lib.dom.d.ts") != null);
    try std.testing.expect(source(directory ++ "/lib.missing.d.ts") == null);
    try std.testing.expect(source("/project/lib.dom.d.ts") == null);
}
