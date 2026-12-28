// Home Programming Language - USB Mass Storage Class Driver
// USB flash drives, external hard drives, etc.

const Basics = @import("basics");
const usb = @import("usb.zig");
const block = @import("../block.zig");
const sync = @import("sync");

// ============================================================================
// Mass Storage Subclass and Protocol
// ============================================================================

pub const MassStorageSubclass = enum(u8) {
    SCSI = 0x06, // SCSI transparent command set
    _,
};

pub const MassStorageProtocol = enum(u8) {
    CBI = 0x00, // Control/Bulk/Interrupt
    CB = 0x01, // Control/Bulk
    BBB = 0x50, // Bulk-Only Transport
    UAS = 0x62, // USB Attached SCSI
    _,
};

// ============================================================================
// Bulk-Only Transport (BBB)
// ============================================================================

pub const CommandBlockWrapper = extern struct {
    d_cbw_signature: u32 align(1),
    d_cbw_tag: u32 align(1),
    d_cbw_data_transfer_length: u32 align(1),
    bm_cbw_flags: u8,
    b_cbw_lun: u8,
    b_cbw_cb_length: u8,
    cbwcb: [16]u8,

    pub const WIRE_SIZE = 31;
    pub const SIGNATURE = 0x43425355; // "USBC"
    pub const FLAG_DATA_IN = 0x80;

    pub fn init(tag: u32, data_length: u32, flags: u8, lun: u8, cb_length: u8) CommandBlockWrapper {
        return .{
            .d_cbw_signature = SIGNATURE,
            .d_cbw_tag = tag,
            .d_cbw_data_transfer_length = data_length,
            .bm_cbw_flags = flags,
            .b_cbw_lun = lun,
            .b_cbw_cb_length = cb_length,
            .cbwcb = @splat(0),
        };
    }

    pub fn toWireBytes(self: *const CommandBlockWrapper) [WIRE_SIZE]u8 {
        var buf: [WIRE_SIZE]u8 = undefined;
        Basics.mem.writeInt(u32, buf[0..4], self.d_cbw_signature, .little);
        Basics.mem.writeInt(u32, buf[4..8], self.d_cbw_tag, .little);
        Basics.mem.writeInt(u32, buf[8..12], self.d_cbw_data_transfer_length, .little);
        buf[12] = self.bm_cbw_flags;
        buf[13] = self.b_cbw_lun;
        buf[14] = self.b_cbw_cb_length;
        @memcpy(buf[15..31], &self.cbwcb);
        return buf;
    }
};

pub const CommandStatusWrapper = extern struct {
    d_csw_signature: u32 align(1),
    d_csw_tag: u32 align(1),
    d_csw_data_residue: u32 align(1),
    b_csw_status: u8,

    pub const WIRE_SIZE = 13;
    pub const SIGNATURE = 0x53425355; // "USBS"

    pub const STATUS_PASSED = 0x00;
    pub const STATUS_FAILED = 0x01;
    pub const STATUS_PHASE_ERROR = 0x02;

    pub fn fromWireBytes(buf: *const [WIRE_SIZE]u8) CommandStatusWrapper {
        return .{
            .d_csw_signature = Basics.mem.readInt(u32, buf[0..4], .little),
            .d_csw_tag = Basics.mem.readInt(u32, buf[4..8], .little),
            .d_csw_data_residue = Basics.mem.readInt(u32, buf[8..12], .little),
            .b_csw_status = buf[12],
        };
    }

    pub fn isValid(self: *const CommandStatusWrapper, expected_tag: u32) bool {
        return self.d_csw_signature == SIGNATURE and self.d_csw_tag == expected_tag;
    }

    pub fn isPassed(self: *const CommandStatusWrapper) bool {
        return self.b_csw_status == STATUS_PASSED;
    }
};

comptime {
    if (@sizeOf(CommandBlockWrapper) != CommandBlockWrapper.WIRE_SIZE) {
        @compileError("CommandBlockWrapper must be exactly 31 bytes per USB BBB specification");
    }
    if (@sizeOf(CommandStatusWrapper) != CommandStatusWrapper.WIRE_SIZE) {
        @compileError("CommandStatusWrapper must be exactly 13 bytes per USB BBB specification");
    }
}

// ============================================================================
// SCSI Commands
// ============================================================================

pub const ScsiOpcode = enum(u8) {
    TestUnitReady = 0x00,
    RequestSense = 0x03,
    Inquiry = 0x12,
    ReadCapacity10 = 0x25,
    Read10 = 0x28,
    Write10 = 0x2A,
    ReadCapacity16 = 0x9E,
    Read16 = 0x88,
    Write16 = 0x8A,
    _,
};

pub const ScsiInquiryData = extern struct {
    peripheral: u8,
    removable: u8,
    version: u8,
    response_data_format: u8,
    additional_length: u8,
    sccs: u8,
    bque: u8,
    cmd_que: u8,
    vendor_id: [8]u8,
    product_id: [16]u8,
    product_revision: [4]u8,
};

pub const ScsiCapacity10 = extern struct {
    last_lba: u32,
    block_size: u32,

    pub fn getLastLba(self: *const ScsiCapacity10) u32 {
        return @byteSwap(self.last_lba);
    }

    pub fn getBlockSize(self: *const ScsiCapacity10) u32 {
        return @byteSwap(self.block_size);
    }
};

// ============================================================================
// USB Mass Storage Device
// ============================================================================

pub const UsbMassStorage = struct {
    device: *usb.UsbDevice,
    bulk_in_endpoint: u8,
    bulk_out_endpoint: u8,
    lun: u8,
    tag_counter: u32,
    block_size: u32,
    block_count: u64,
    block_device: block.BlockDevice,
    allocator: Basics.Allocator,
    mutex: sync.Mutex,

    const vtable = block.BlockDevice.VTable{
        .read = read,
        .write = write,
        .flush = flush,
        .getBlockSize = getBlockSize,
        .getBlockCount = getBlockCount,
    };

    pub fn init(allocator: Basics.Allocator, device: *usb.UsbDevice, bulk_in: u8, bulk_out: u8) !*UsbMassStorage {
        const storage = try allocator.create(UsbMassStorage);
        errdefer allocator.destroy(storage);

        storage.* = .{
            .device = device,
            .bulk_in_endpoint = bulk_in,
            .bulk_out_endpoint = bulk_out,
            .lun = 0,
            .tag_counter = 1,
            .block_size = 512,
            .block_count = 0,
            .block_device = .{
                .name = "usb-storage",
                .vtable = &vtable,
            },
            .allocator = allocator,
            .mutex = sync.Mutex.init(),
        };

        try storage.initialize();

        return storage;
    }

    pub fn deinit(self: *UsbMassStorage) void {
        self.allocator.destroy(self);
    }

    fn initialize(self: *UsbMassStorage) !void {
        // Read capacity
        var capacity_data: ScsiCapacity10 = undefined;
        try self.readCapacity10(&capacity_data);

        const block_size = capacity_data.getBlockSize();
        if (block_size == 0) return error.InvalidBlockSize;

        // Widen to u64 before + 1 so last_lba == maxInt(u32) (>= 2 TB) doesn't overflow u32.
        self.block_count = @as(u64, capacity_data.getLastLba()) + 1;
        self.block_size = block_size;
    }

    fn waitForUrb(urb: *usb.Urb) !void {
        const max_spins: u64 = 100_000_000;
        var spins: u64 = 0;
        while (@atomicLoad(@TypeOf(urb.status), &urb.status, .acquire) == .Pending) {
            spins += 1;
            if (spins >= max_spins) return error.UrbTimeout;
            asm volatile ("pause");
        }
    }

    fn sendCommand(self: *UsbMassStorage, cbw: *CommandBlockWrapper, data_buffer: ?[]u8, data_in: bool) !CommandStatusWrapper {
        self.mutex.lock();
        defer self.mutex.unlock();

        // Allocate command tag under mutex protection to prevent concurrent tag races
        const tag = self.tag_counter;
        self.tag_counter +%= 1;
        cbw.d_cbw_tag = tag;

        // Send exact 31-byte CBW wire frame
        var cbw_wire = cbw.toWireBytes();
        var cbw_urb = usb.Urb.init(self.device, self.bulk_out_endpoint, .Bulk, .Out, &cbw_wire);
        try self.device.controller.submitUrb(&cbw_urb);

        try waitForUrb(&cbw_urb);
        if (@atomicLoad(@TypeOf(cbw_urb.status), &cbw_urb.status, .acquire) != .Completed) {
            return error.CommandFailed;
        }

        // Data phase (if present)
        if (data_buffer) |buffer| {
            const direction: usb.EndpointDirection = if (data_in) .In else .Out;
            const endpoint = if (data_in) self.bulk_in_endpoint else self.bulk_out_endpoint;

            var data_urb = usb.Urb.init(self.device, endpoint, .Bulk, direction, buffer);
            try self.device.controller.submitUrb(&data_urb);

            try waitForUrb(&data_urb);
            if (@atomicLoad(@TypeOf(data_urb.status), &data_urb.status, .acquire) != .Completed) {
                return error.DataPhaseFailed;
            }
        }

        // Receive exact 13-byte CSW wire frame
        var csw_wire: [CommandStatusWrapper.WIRE_SIZE]u8 = @splat(0);
        var csw_urb = usb.Urb.init(self.device, self.bulk_in_endpoint, .Bulk, .In, &csw_wire);
        try self.device.controller.submitUrb(&csw_urb);

        try waitForUrb(&csw_urb);
        if (@atomicLoad(@TypeOf(csw_urb.status), &csw_urb.status, .acquire) != .Completed) {
            return error.StatusPhaseFailed;
        }

        const csw = CommandStatusWrapper.fromWireBytes(&csw_wire);
        if (!csw.isValid(tag)) {
            return error.InvalidCSW;
        }

        return csw;
    }

    pub fn inquiry(self: *UsbMassStorage, data: *ScsiInquiryData) !void {
        var cbw = CommandBlockWrapper.init(
            0, // Assigned under mutex in sendCommand
            @sizeOf(ScsiInquiryData),
            CommandBlockWrapper.FLAG_DATA_IN,
            self.lun,
            6,
        );

        cbw.cbwcb[0] = @intFromEnum(ScsiOpcode.Inquiry);
        cbw.cbwcb[4] = @sizeOf(ScsiInquiryData);

        var buffer: [@sizeOf(ScsiInquiryData)]u8 = undefined;
        const csw = try self.sendCommand(&cbw, &buffer, true);

        if (!csw.isPassed()) {
            return error.InquiryFailed;
        }

        @memcpy(Basics.mem.asBytes(data), &buffer);
    }

    pub fn testUnitReady(self: *UsbMassStorage) !bool {
        var cbw = CommandBlockWrapper.init(
            0, // Assigned under mutex in sendCommand
            0,
            0,
            self.lun,
            6,
        );

        cbw.cbwcb[0] = @intFromEnum(ScsiOpcode.TestUnitReady);

        const csw = try self.sendCommand(&cbw, null, false);
        return csw.isPassed();
    }

    pub fn readCapacity10(self: *UsbMassStorage, capacity: *ScsiCapacity10) !void {
        var cbw = CommandBlockWrapper.init(
            0, // Assigned under mutex in sendCommand
            @sizeOf(ScsiCapacity10),
            CommandBlockWrapper.FLAG_DATA_IN,
            self.lun,
            10,
        );

        cbw.cbwcb[0] = @intFromEnum(ScsiOpcode.ReadCapacity10);

        var buffer: [@sizeOf(ScsiCapacity10)]u8 = undefined;
        const csw = try self.sendCommand(&cbw, &buffer, true);

        if (!csw.isPassed()) {
            return error.ReadCapacityFailed;
        }

        @memcpy(Basics.mem.asBytes(capacity), &buffer);
    }

    pub fn readBlocks(self: *UsbMassStorage, lba: u32, num_blocks: u16, buffer: []u8) !void {
        if (self.block_size == 0) return error.InvalidBlockSize;
        const transfer_size_u64 = @as(u64, num_blocks) * @as(u64, self.block_size);
        const transfer_size = Basics.math.cast(u32, transfer_size_u64) orelse return error.TransferTooLarge;
        if (buffer.len < transfer_size) {
            return error.BufferTooSmall;
        }

        var cbw = CommandBlockWrapper.init(
            0, // Assigned under mutex in sendCommand
            transfer_size,
            CommandBlockWrapper.FLAG_DATA_IN,
            self.lun,
            10,
        );

        cbw.cbwcb[0] = @intFromEnum(ScsiOpcode.Read10);
        cbw.cbwcb[2] = @truncate((lba >> 24) & 0xFF);
        cbw.cbwcb[3] = @truncate((lba >> 16) & 0xFF);
        cbw.cbwcb[4] = @truncate((lba >> 8) & 0xFF);
        cbw.cbwcb[5] = @truncate(lba & 0xFF);
        cbw.cbwcb[7] = @truncate((num_blocks >> 8) & 0xFF);
        cbw.cbwcb[8] = @truncate(num_blocks & 0xFF);

        const csw = try self.sendCommand(&cbw, buffer[0..transfer_size], true);

        if (!csw.isPassed()) {
            return error.ReadFailed;
        }
    }

    pub fn writeBlocks(self: *UsbMassStorage, lba: u32, num_blocks: u16, buffer: []const u8) !void {
        if (self.block_size == 0) return error.InvalidBlockSize;
        const transfer_size_u64 = @as(u64, num_blocks) * @as(u64, self.block_size);
        const transfer_size = Basics.math.cast(u32, transfer_size_u64) orelse return error.TransferTooLarge;
        if (buffer.len < transfer_size) {
            return error.BufferTooSmall;
        }

        var cbw = CommandBlockWrapper.init(
            0, // Assigned under mutex in sendCommand
            transfer_size,
            0, // OUT
            self.lun,
            10,
        );

        cbw.cbwcb[0] = @intFromEnum(ScsiOpcode.Write10);
        cbw.cbwcb[2] = @truncate((lba >> 24) & 0xFF);
        cbw.cbwcb[3] = @truncate((lba >> 16) & 0xFF);
        cbw.cbwcb[4] = @truncate((lba >> 8) & 0xFF);
        cbw.cbwcb[5] = @truncate(lba & 0xFF);
        cbw.cbwcb[7] = @truncate((num_blocks >> 8) & 0xFF);
        cbw.cbwcb[8] = @truncate(num_blocks & 0xFF);

        // Cast away const for URB (URB system needs refactoring)
        const mutable_buffer = @constCast(buffer[0..transfer_size]);
        const csw = try self.sendCommand(&cbw, mutable_buffer, false);

        if (!csw.isPassed()) {
            return error.WriteFailed;
        }
    }

    // Block device interface implementation
    fn read(device: *block.BlockDevice, lba: u64, buffer: []u8) !usize {
        const self: *UsbMassStorage = @fieldParentPtr("block_device", device);
        if (self.block_size == 0) return error.InvalidBlockSize;
        const lba32 = Basics.math.cast(u32, lba) orelse return error.LbaOutOfRange;

        const num_blocks: u16 = @intCast(@min(buffer.len / self.block_size, 65535));
        try self.readBlocks(lba32, num_blocks, buffer);

        return @as(usize, num_blocks) * @as(usize, self.block_size);
    }

    fn write(device: *block.BlockDevice, lba: u64, buffer: []const u8) !usize {
        const self: *UsbMassStorage = @fieldParentPtr("block_device", device);
        if (self.block_size == 0) return error.InvalidBlockSize;
        const lba32 = Basics.math.cast(u32, lba) orelse return error.LbaOutOfRange;

        const num_blocks: u16 = @intCast(@min(buffer.len / self.block_size, 65535));
        try self.writeBlocks(lba32, num_blocks, buffer);

        return @as(usize, num_blocks) * @as(usize, self.block_size);
    }

    fn flush(device: *block.BlockDevice) !void {
        _ = device;
        // No-op for USB mass storage
    }

    fn getBlockSize(device: *block.BlockDevice) u32 {
        const self: *UsbMassStorage = @fieldParentPtr("block_device", device);
        return self.block_size;
    }

    fn getBlockCount(device: *block.BlockDevice) u64 {
        const self: *UsbMassStorage = @fieldParentPtr("block_device", device);
        return self.block_count;
    }
};

// ============================================================================
// Mass Storage Initialization
// ============================================================================

pub fn initMassStorage(allocator: Basics.Allocator, device: *usb.UsbDevice, bulk_in: u8, bulk_out: u8) !*UsbMassStorage {
    const storage = try UsbMassStorage.init(allocator, device, bulk_in, bulk_out);
    errdefer storage.deinit();

    // Test if device is ready
    const ready = try storage.testUnitReady();
    if (!ready) {
        // Device not ready (maybe no media inserted)
        return error.DeviceNotReady;
    }

    // Get device info
    var inquiry_data: ScsiInquiryData = undefined;
    try storage.inquiry(&inquiry_data);

    // Initialization complete - device ready for block operations
    // Registration with block layer is done by the block device manager
    Basics.debug.print("USB Mass Storage: Device initialized\n", .{});
    return storage;
}

// ============================================================================
// Tests
// ============================================================================

test "CBW structure" {
    const cbw = CommandBlockWrapper.init(1, 512, CommandBlockWrapper.FLAG_DATA_IN, 0, 10);

    try Basics.testing.expectEqual(@as(u32, CommandBlockWrapper.SIGNATURE), cbw.d_cbw_signature);
    try Basics.testing.expectEqual(@as(u32, 1), cbw.d_cbw_tag);
    try Basics.testing.expectEqual(@as(u32, 512), cbw.d_cbw_data_transfer_length);
}

test "CSW validation" {
    const csw = CommandStatusWrapper{
        .d_csw_signature = CommandStatusWrapper.SIGNATURE,
        .d_csw_tag = 42,
        .d_csw_data_residue = 0,
        .b_csw_status = CommandStatusWrapper.STATUS_PASSED,
    };

    try Basics.testing.expect(csw.isValid(42));
    try Basics.testing.expect(!csw.isValid(43));
    try Basics.testing.expect(csw.isPassed());
}

test "SCSI capacity" {
    const capacity = ScsiCapacity10{
        .last_lba = @byteSwap(@as(u32, 1000)),
        .block_size = @byteSwap(@as(u32, 512)),
    };

    try Basics.testing.expectEqual(@as(u32, 1000), capacity.getLastLba());
    try Basics.testing.expectEqual(@as(u32, 512), capacity.getBlockSize());
}
