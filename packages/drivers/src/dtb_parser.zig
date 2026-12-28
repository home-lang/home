// Home Programming Language - Device Tree Blob (DTB) Parser
// For Raspberry Pi and other ARM systems

const std = @import("std");

// ============================================================================
// DTB Header
// ============================================================================

pub const DTBHeader = extern struct {
    magic: u32, // 0xd00dfeed (big endian)
    totalsize: u32, // Total size in bytes
    off_dt_struct: u32, // Offset to structure block
    off_dt_strings: u32, // Offset to strings block
    off_mem_rsvmap: u32, // Offset to memory reserve map
    version: u32, // Version
    last_comp_version: u32, // Last compatible version
    boot_cpuid_phys: u32, // Physical CPU ID of boot CPU
    size_dt_strings: u32, // Size of strings block
    size_dt_struct: u32, // Size of structure block
};

// Magic value (big endian)
pub const DTB_MAGIC = 0xD00DFEED;
pub const DTB_VERSION = 17;

// ============================================================================
// DTB Tokens
// ============================================================================

pub const DTBToken = enum(u32) {
    BeginNode = 0x00000001,
    EndNode = 0x00000002,
    Prop = 0x00000003,
    Nop = 0x00000004,
    End = 0x00000009,
};

// ============================================================================
// Memory Reservation Entry
// ============================================================================

pub const MemReserveEntry = extern struct {
    address: u64,
    size: u64,
};

// ============================================================================
// DTB Node
// ============================================================================

pub const DTBNode = struct {
    name: []const u8,
    properties: []DTBProperty,
    children: []*DTBNode,
    parent: ?*DTBNode,

    pub fn deinit(self: *DTBNode, allocator: std.mem.Allocator) void {
        for (self.children) |child| {
            child.deinit(allocator);
        }
        allocator.free(self.children);
        allocator.free(self.properties);
        allocator.destroy(self);
    }

    pub fn findProperty(self: *const DTBNode, name: []const u8) ?*const DTBProperty {
        for (self.properties) |*prop| {
            if (std.mem.eql(u8, prop.name, name)) {
                return prop;
            }
        }
        return null;
    }

    pub fn findChild(self: *const DTBNode, name: []const u8) ?*const DTBNode {
        for (self.children) |child| {
            if (std.mem.eql(u8, child.name, name)) {
                return child;
            }
        }
        return null;
    }

    pub fn getU32Property(self: *const DTBNode, name: []const u8) ?u32 {
        const prop = self.findProperty(name) orelse return null;
        return prop.getU32();
    }

    pub fn getU64Property(self: *const DTBNode, name: []const u8) ?u64 {
        const prop = self.findProperty(name) orelse return null;
        return prop.getU64();
    }

    pub fn getStringProperty(self: *const DTBNode, name: []const u8) ?[]const u8 {
        const prop = self.findProperty(name) orelse return null;
        return prop.getString();
    }
};

// ============================================================================
// DTB Property
// ============================================================================

pub const DTBProperty = struct {
    name: []const u8,
    value: []const u8,

    pub fn getU32(self: *const DTBProperty) ?u32 {
        if (self.value.len < 4) return null;
        return bigEndianToHost(u32, self.value[0..4]);
    }

    pub fn getU64(self: *const DTBProperty) ?u64 {
        if (self.value.len < 8) return null;
        return bigEndianToHost(u64, self.value[0..8]);
    }

    pub fn getString(self: *const DTBProperty) ?[]const u8 {
        // Find null terminator
        for (self.value, 0..) |byte, i| {
            if (byte == 0) {
                return self.value[0..i];
            }
        }
        return self.value;
    }

    pub fn getU32Array(self: *const DTBProperty, allocator: std.mem.Allocator) ![]u32 {
        const count = self.value.len / 4;
        const result = try allocator.alloc(u32, count);

        // Convert from big endian into owned slice without mutating ROM in-place
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const bytes = self.value[i * 4 .. (i + 1) * 4];
            result[i] = bigEndianToHost(u32, bytes[0..4]);
        }

        return result;
    }

    pub fn getU64Array(self: *const DTBProperty, allocator: std.mem.Allocator) ![]u64 {
        const count = self.value.len / 8;
        const result = try allocator.alloc(u64, count);

        var i: usize = 0;
        while (i < count) : (i += 1) {
            const bytes = self.value[i * 8 .. (i + 1) * 8];
            result[i] = bigEndianToHost(u64, bytes[0..8]);
        }

        return result;
    }

    pub fn isCompatible(self: *const DTBProperty, compat: []const u8) bool {
        // Compatible property can be multiple null-terminated strings
        var offset: usize = 0;
        while (offset < self.value.len) {
            _ = self.value[offset..];

            // Find next null terminator
            var end = offset;
            while (end < self.value.len and self.value[end] != 0) {
                end += 1;
            }

            const str = self.value[offset..end];
            if (std.mem.eql(u8, str, compat)) {
                return true;
            }

            offset = end + 1;
        }
        return false;
    }
};

// ============================================================================
// DTB Parser
// ============================================================================

pub const DTBParser = struct {
    data: []const u8,
    header: *const DTBHeader,
    strings: []const u8,
    allocator: std.mem.Allocator,

    const max_depth: u32 = 64;

    pub fn init(dtb_addr: u64, allocator: std.mem.Allocator) !DTBParser {
        if (dtb_addr == 0) return error.InvalidDTBAddress;
        const header: *const DTBHeader = @ptrFromInt(dtb_addr);

        // Verify magic
        const magic = bigEndianToHost(u32, @as(*const [4]u8, @ptrCast(&header.magic)));
        if (magic != DTB_MAGIC) {
            return error.InvalidDTBMagic;
        }

        const totalsize = bigEndianToHost(u32, @as(*const [4]u8, @ptrCast(&header.totalsize)));
        if (totalsize < @sizeOf(DTBHeader)) return error.InvalidDTBHeader;

        const off_dt_struct = bigEndianToHost(u32, @as(*const [4]u8, @ptrCast(&header.off_dt_struct)));
        const size_dt_struct = bigEndianToHost(u32, @as(*const [4]u8, @ptrCast(&header.size_dt_struct)));
        const off_dt_strings = bigEndianToHost(u32, @as(*const [4]u8, @ptrCast(&header.off_dt_strings)));
        const size_dt_strings = bigEndianToHost(u32, @as(*const [4]u8, @ptrCast(&header.size_dt_strings)));
        const off_mem_rsvmap = bigEndianToHost(u32, @as(*const [4]u8, @ptrCast(&header.off_mem_rsvmap)));

        // Validate all header offsets and sizes with overflow-checked arithmetic
        const struct_end = std.math.add(u32, off_dt_struct, size_dt_struct) catch return error.InvalidDTBHeader;
        if (off_dt_struct > totalsize or struct_end > totalsize) return error.InvalidDTBHeader;
        if ((off_dt_struct & 3) != 0) return error.InvalidDTBHeader;

        const strings_end = std.math.add(u32, off_dt_strings, size_dt_strings) catch return error.InvalidDTBHeader;
        if (off_dt_strings > totalsize or strings_end > totalsize) return error.InvalidDTBHeader;

        if (off_mem_rsvmap > totalsize or (off_mem_rsvmap & 7) != 0) return error.InvalidDTBHeader;

        const data: [*]const u8 = @ptrFromInt(dtb_addr);

        return .{
            .data = data[0..totalsize],
            .header = header,
            .strings = data[off_dt_strings..strings_end],
            .allocator = allocator,
        };
    }

    pub fn getMemoryReservations(self: *const DTBParser) []const MemReserveEntry {
        const off_mem_rsvmap: usize = bigEndianToHost(u32, @as(*const [4]u8, @ptrCast(&self.header.off_mem_rsvmap)));
        if (off_mem_rsvmap + @sizeOf(MemReserveEntry) > self.data.len) return &[_]MemReserveEntry{};
        const max_entries = (self.data.len - off_mem_rsvmap) / @sizeOf(MemReserveEntry);
        const entries: [*]const MemReserveEntry = @ptrCast(@alignCast(&self.data[off_mem_rsvmap]));

        // Count entries until we find the null entry (bounded by DTB totalsize)
        var count: usize = 0;
        while (count < max_entries) : (count += 1) {
            const addr = bigEndianToHost(u64, @as(*const [8]u8, @ptrCast(&entries[count].address)));
            const size = bigEndianToHost(u64, @as(*const [8]u8, @ptrCast(&entries[count].size)));

            if (addr == 0 and size == 0) break;
        }

        return entries[0..count];
    }

    pub fn parseRoot(self: *DTBParser) !*DTBNode {
        const off_dt_struct = bigEndianToHost(u32, @as(*const [4]u8, @ptrCast(&self.header.off_dt_struct)));
        var offset = off_dt_struct;

        return try self.parseNode(&offset, null, 0);
    }

    fn parseNode(self: *DTBParser, offset: *u32, parent: ?*DTBNode, depth: u32) !*DTBNode {
        if (depth >= max_depth) return error.MaxDepthExceeded;

        // Expect BeginNode token
        const token = try self.readU32(offset);
        if (token != @intFromEnum(DTBToken.BeginNode)) {
            return error.ExpectedBeginNode;
        }

        // Read node name
        const name = try self.readString(offset);

        // Align to 4 bytes with bounds check
        offset.* = try alignForwardChecked(offset.*, 4);
        if (offset.* > self.data.len) return error.UnexpectedEOF;

        // Heap-allocate the node upfront so children receive a stable parent pointer
        const node = try self.allocator.create(DTBNode);
        errdefer self.allocator.destroy(node);
        node.* = .{
            .name = name,
            .properties = &[_]DTBProperty{},
            .children = &[_]*DTBNode{},
            .parent = parent,
        };

        var properties: std.ArrayList(DTBProperty) = .empty;
        errdefer properties.deinit(self.allocator);
        var children: std.ArrayList(*DTBNode) = .empty;
        errdefer {
            for (children.items) |child| child.deinit(self.allocator);
            children.deinit(self.allocator);
        }

        // Parse properties and child nodes without clobbering parent properties
        while (true) {
            const next_token = try self.readU32(offset);

            if (next_token == @intFromEnum(DTBToken.Prop)) {
                const prop = try self.parseProperty(offset);
                try properties.append(self.allocator, prop);
            } else if (next_token == @intFromEnum(DTBToken.BeginNode)) {
                // Rewind to re-read BeginNode in parseNode
                offset.* -= 4;
                const child = try self.parseNode(offset, node, depth + 1);
                errdefer child.deinit(self.allocator);
                try children.append(self.allocator, child);
            } else if (next_token == @intFromEnum(DTBToken.EndNode)) {
                break;
            } else if (next_token == @intFromEnum(DTBToken.Nop)) {
                continue;
            } else {
                return error.UnexpectedToken;
            }
        }

        node.properties = try properties.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(node.properties);
        node.children = try children.toOwnedSlice(self.allocator);
        return node;
    }

    fn parseProperty(self: *DTBParser, offset: *u32) !DTBProperty {
        const len = try self.readU32(offset);
        const nameoff = try self.readU32(offset);

        const name = try self.getString(nameoff);
        const start: usize = offset.*;
        const end = std.math.add(usize, start, len) catch return error.InvalidPropertyLength;
        if (end > self.data.len) return error.UnexpectedEOF;
        const value = self.data[start..end];

        const end_u32 = std.math.cast(u32, end) orelse return error.UnexpectedEOF;
        const aligned = try alignForwardChecked(end_u32, 4);
        if (aligned > self.data.len) return error.UnexpectedEOF;
        offset.* = aligned;

        return DTBProperty{
            .name = name,
            .value = value,
        };
    }

    fn readU32(self: *const DTBParser, offset: *u32) !u32 {
        const start: usize = offset.*;
        const end = std.math.add(usize, start, 4) catch return error.UnexpectedEOF;
        if (end > self.data.len) return error.UnexpectedEOF;
        const value = bigEndianToHost(u32, self.data[start..][0..4]);
        offset.* = @intCast(end);
        return value;
    }

    fn readString(self: *const DTBParser, offset: *u32) ![]const u8 {
        const start: usize = offset.*;
        if (start >= self.data.len) return error.UnexpectedEOF;
        const rel_nul = std.mem.indexOfScalar(u8, self.data[start..], 0) orelse return error.UnterminatedString;
        const end = start + rel_nul;
        offset.* = @intCast(end + 1); // Skip null terminator
        return self.data[start..end];
    }

    fn getString(self: *const DTBParser, nameoff: u32) ![]const u8 {
        const start: usize = nameoff;
        if (start >= self.strings.len) return error.InvalidStringOffset;
        const rel_nul = std.mem.indexOfScalar(u8, self.strings[start..], 0) orelse return error.UnterminatedString;
        return self.strings[start .. start + rel_nul];
    }

    /// Find node by path (e.g., "/soc/gpio@7e200000")
    pub fn findNodeByPath(_: *DTBParser, root: *const DTBNode, path: []const u8) ?*const DTBNode {
        if (path.len == 0 or path[0] != '/') return null;

        var current = root;
        var offset: usize = 1; // Skip leading '/'

        while (offset < path.len) {
            // Find next '/'
            var end = offset;
            while (end < path.len and path[end] != '/') {
                end += 1;
            }

            const component = path[offset..end];
            current = current.findChild(component) orelse return null;

            offset = end + 1;
        }

        return current;
    }

    /// Find all nodes with a specific compatible string
    pub fn findCompatibleNodes(self: *DTBParser, root: *const DTBNode, compat: []const u8, results: *std.ArrayList(*const DTBNode)) !void {
        // Check if this node matches
        if (root.findProperty("compatible")) |prop| {
            if (prop.isCompatible(compat)) {
                try results.append(root);
            }
        }

        // Recursively check children
        for (root.children) |child| {
            try self.findCompatibleNodes(child, compat, results);
        }
    }
};

// ============================================================================
// Helper Functions
// ============================================================================

/// Convert big-endian bytes to host endian
fn bigEndianToHost(comptime T: type, bytes: *const [@sizeOf(T)]u8) T {
    var result: T = 0;
    comptime var i = 0;
    inline while (i < @sizeOf(T)) : (i += 1) {
        result = (result << 8) | bytes[i];
    }
    return result;
}

/// Align value forward to alignment
fn alignForward(value: u32, alignment: u32) u32 {
    return (value + alignment - 1) & ~(alignment - 1);
}

/// Overflow-checked align forward
fn alignForwardChecked(value: u32, alignment: u32) !u32 {
    const added = std.math.add(u32, value, alignment - 1) catch return error.Overflow;
    return added & ~(alignment - 1);
}

/// Parse reg property (address/size cells)
pub fn parseReg(allocator: std.mem.Allocator, prop: *const DTBProperty, address_cells: u32, size_cells: u32) ![]RegEntry {
    if (address_cells < 1 or address_cells > 2 or size_cells < 1 or size_cells > 2) {
        return error.InvalidCellCount;
    }
    const total_cells = try std.math.add(usize, address_cells, size_cells);
    const entry_size = try std.math.mul(usize, total_cells, 4);
    if (entry_size == 0) return error.InvalidCellCount;
    const count = prop.value.len / entry_size;

    var entries = try allocator.alloc(RegEntry, count);

    var i: usize = 0;
    while (i < count) : (i += 1) {
        const base_offset = i * entry_size;

        // Read address
        var address: u64 = 0;
        var j: u32 = 0;
        while (j < address_cells) : (j += 1) {
            const offset = base_offset + @as(usize, j) * 4;
            const val = bigEndianToHost(u32, prop.value[offset .. offset + 4][0..4]);
            address = (address << 32) | val;
        }

        // Read size
        var size: u64 = 0;
        j = 0;
        while (j < size_cells) : (j += 1) {
            const offset = base_offset + @as(usize, address_cells + j) * 4;
            const val = bigEndianToHost(u32, prop.value[offset .. offset + 4][0..4]);
            size = (size << 32) | val;
        }

        entries[i] = .{ .address = address, .size = size };
    }

    return entries;
}

pub const RegEntry = struct {
    address: u64,
    size: u64,
};

// ============================================================================
// Common Device Tree Queries
// ============================================================================

/// Get memory nodes
pub fn getMemoryInfo(parser: *DTBParser, root: *const DTBNode) ![]RegEntry {
    const memory = root.findChild("memory") orelse return error.NoMemoryNode;

    const reg_prop = memory.findProperty("reg") orelse return error.NoRegProperty;

    // Memory nodes typically use #address-cells=2, #size-cells=1 or 2
    const address_cells = root.getU32Property("#address-cells") orelse 2;
    const size_cells = root.getU32Property("#size-cells") orelse 1;

    return parseReg(parser.allocator, reg_prop, address_cells, size_cells);
}

/// Get chosen node (bootargs, stdout, etc.)
pub fn getChosenNode(root: *const DTBNode) ?*const DTBNode {
    return root.findChild("chosen");
}

/// Get boot arguments
pub fn getBootArgs(root: *const DTBNode) ?[]const u8 {
    const chosen = getChosenNode(root) orelse return null;
    return chosen.getStringProperty("bootargs");
}

/// Get CPU nodes
pub fn getCPUNodes(parser: *DTBParser, root: *const DTBNode) ![]const *const DTBNode {
    const cpus = root.findChild("cpus") orelse return error.NoCPUsNode;

    var cpu_list = std.ArrayList(*const DTBNode).init(parser.allocator);
    errdefer cpu_list.deinit();

    for (cpus.children) |child| {
        if (std.mem.startsWith(u8, child.name, "cpu@")) {
            try cpu_list.append(child);
        }
    }

    return cpu_list.toOwnedSlice();
}

// ============================================================================
// Tests
// ============================================================================

test "DTB header size" {
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(DTBHeader));
}

test "DTB magic value" {
    try std.testing.expectEqual(@as(u32, 0xD00DFEED), DTB_MAGIC);
}

test "Memory reserve entry size" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(MemReserveEntry));
}

test "Big endian conversion" {
    const bytes = [_]u8{ 0x12, 0x34, 0x56, 0x78 };
    const value = bigEndianToHost(u32, &bytes);
    try std.testing.expectEqual(@as(u32, 0x12345678), value);
}

test "Align forward" {
    try std.testing.expectEqual(@as(u32, 4), alignForward(1, 4));
    try std.testing.expectEqual(@as(u32, 8), alignForward(5, 4));
    try std.testing.expectEqual(@as(u32, 12), alignForward(12, 4));
}
