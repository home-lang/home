// VirtIO Network Driver
// Virtual network device for QEMU/KVM and other virtualization platforms

const std = @import("std");
const builtin = @import("builtin");

/// Optional platform hook to translate kernel virtual addresses to DMA physical addresses.
pub var dma_virt_to_phys: ?*const fn (usize) u64 = null;

fn virtToPhys(virt_addr: usize) u64 {
    if (dma_virt_to_phys) |translator| {
        return translator(virt_addr);
    }
    return @intCast(virt_addr);
}

/// Hardware write memory barrier ensuring descriptor/ring writes are visible to the NIC
/// before updating the available ring index.
fn dmaWriteBarrier() void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile ("dmb ishst" ::: .{ .memory = true }),
        .riscv64, .riscv32 => asm volatile ("fence w, w" ::: .{ .memory = true }),
        .x86_64, .x86 => asm volatile ("sfence" ::: .{ .memory = true }),
        else => std.atomic.compilerFence(.seq_cst),
    }
}

/// Hardware read memory barrier ensuring reads of used ring entries happen after
/// observing the device's updated `used.idx`.
fn dmaReadBarrier() void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile ("dmb ishld" ::: .{ .memory = true }),
        .riscv64, .riscv32 => asm volatile ("fence r, r" ::: .{ .memory = true }),
        .x86_64, .x86 => asm volatile ("lfence" ::: .{ .memory = true }),
        else => std.atomic.compilerFence(.seq_cst),
    }
}

/// VirtIO Net Feature Bits
pub const Feature = struct {
    pub const CSUM: u64 = 1 << 0; // Checksum offload
    pub const GUEST_CSUM: u64 = 1 << 1; // Guest handles checksums
    pub const CTRL_GUEST_OFFLOADS: u64 = 1 << 2;
    pub const MTU: u64 = 1 << 3; // MTU configuration
    pub const MAC: u64 = 1 << 5; // MAC address configuration
    pub const GUEST_TSO4: u64 = 1 << 7; // Guest can receive TSOv4
    pub const GUEST_TSO6: u64 = 1 << 8; // Guest can receive TSOv6
    pub const GUEST_ECN: u64 = 1 << 9; // Guest can receive ECN
    pub const GUEST_UFO: u64 = 1 << 10; // Guest can receive UFO
    pub const HOST_TSO4: u64 = 1 << 11; // Host can receive TSOv4
    pub const HOST_TSO6: u64 = 1 << 12; // Host can receive TSOv6
    pub const HOST_ECN: u64 = 1 << 13; // Host can receive ECN
    pub const HOST_UFO: u64 = 1 << 14; // Host can receive UFO
    pub const MRG_RXBUF: u64 = 1 << 15; // Merge receive buffers
    pub const STATUS: u64 = 1 << 16; // Configuration status available
    pub const CTRL_VQ: u64 = 1 << 17; // Control channel available
    pub const CTRL_RX: u64 = 1 << 18; // Control channel RX mode
    pub const CTRL_VLAN: u64 = 1 << 19; // Control channel VLAN filtering
    pub const GUEST_ANNOUNCE: u64 = 1 << 21; // Guest can send gratuitous ARP
    pub const MQ: u64 = 1 << 22; // Multiple queue pairs
    pub const CTRL_MAC_ADDR: u64 = 1 << 23; // MAC address control
};

/// VirtIO Net Configuration
pub const Config = extern struct {
    mac: [6]u8,
    status: u16,
    max_virtqueue_pairs: u16,
    mtu: u16,

    pub fn getMacAddress(self: *const Config) [6]u8 {
        return self.mac;
    }

    pub fn isLinkUp(self: *const Config) bool {
        return (self.status & 1) != 0;
    }
};

/// VirtIO Net Header
pub const Header = extern struct {
    flags: u8,
    gso_type: u8,
    hdr_len: u16,
    gso_size: u16,
    csum_start: u16,
    csum_offset: u16,
    num_buffers: u16, // Only if MRG_RXBUF

    pub const GSO_NONE: u8 = 0;
    pub const GSO_TCPV4: u8 = 1;
    pub const GSO_UDP: u8 = 3;
    pub const GSO_TCPV6: u8 = 4;
    pub const GSO_ECN: u8 = 0x80;

    pub fn init() Header {
        return .{
            .flags = 0,
            .gso_type = GSO_NONE,
            .hdr_len = 0,
            .gso_size = 0,
            .csum_start = 0,
            .csum_offset = 0,
            .num_buffers = 0,
        };
    }
};

/// VirtIO Net Control Commands
pub const CtrlCommand = struct {
    pub const RX = struct {
        pub const PROMISC: u8 = 0;
        pub const ALLMULTI: u8 = 1;
        pub const ALLUNI: u8 = 2;
        pub const NOMULTI: u8 = 3;
        pub const NOUNI: u8 = 4;
        pub const NOBCAST: u8 = 5;
    };

    pub const MAC = struct {
        pub const TABLE_SET: u8 = 0;
        pub const ADDR_SET: u8 = 1;
    };

    pub const VLAN = struct {
        pub const ADD: u8 = 0;
        pub const DEL: u8 = 1;
    };

    pub const ANNOUNCE = struct {
        pub const ACK: u8 = 0;
    };

    pub const MQ = struct {
        pub const VQ_PAIRS_SET: u8 = 0;
        pub const VQ_PAIRS_MIN: u16 = 1;
        pub const VQ_PAIRS_MAX: u16 = 0x8000;
    };
};

/// VirtQueue descriptor for virtio-net
pub const Descriptor = extern struct {
    addr: u64,
    len: u32,
    flags: u16,
    next: u16,

    pub const FLAG_NEXT: u16 = 1;
    pub const FLAG_WRITE: u16 = 2;
    pub const FLAG_INDIRECT: u16 = 4;
};

/// VirtQueue available ring
pub const Available = extern struct {
    flags: u16,
    idx: u16,
    // ring follows (u16 array)
    // used_event follows ring

    pub const FLAG_NO_INTERRUPT: u16 = 1;
};

/// VirtQueue used ring element
pub const UsedElement = extern struct {
    id: u32,
    len: u32,
};

/// VirtQueue used ring
pub const Used = extern struct {
    flags: u16,
    idx: u16,
    // ring follows (UsedElement array)
    // avail_event follows ring

    pub const FLAG_NO_NOTIFY: u16 = 1;
};

/// VirtIO Net Queue
pub const Queue = struct {
    memory: []align(4096) u8,
    descriptors: []Descriptor,
    available: *volatile Available,
    used: *volatile Used,
    queue_size: u16,
    last_used_idx: u16,
    free_head: u16,
    num_free: u16,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, queue_size: u16) !Queue {
        if (queue_size == 0) return error.InvalidQueueSize;
        const desc_size = @sizeOf(Descriptor) * @as(usize, queue_size);
        const avail_size = @sizeOf(Available) + (@sizeOf(u16) * @as(usize, queue_size)) + @sizeOf(u16);
        const used_offset = std.mem.alignForward(usize, desc_size + avail_size, 4);
        const used_size = @sizeOf(Used) + (@sizeOf(UsedElement) * @as(usize, queue_size)) + @sizeOf(u16);

        // Allocate aligned memory for queue and zero-initialize ring headers
        const total_size = used_offset + used_size;
        const memory = try allocator.alignedAlloc(u8, .fromByteUnits(4096), total_size);
        @memset(memory, 0);

        const descriptors = @as([*]Descriptor, @ptrCast(@alignCast(memory.ptr)))[0..queue_size];
        const available = @as(*volatile Available, @ptrCast(@alignCast(&memory[desc_size])));
        const used = @as(*volatile Used, @ptrCast(@alignCast(&memory[used_offset])));

        // Initialize descriptor chain
        for (0..queue_size) |i| {
            descriptors[i].next = @intCast((i + 1) % queue_size);
        }

        return Queue{
            .memory = memory,
            .descriptors = descriptors,
            .available = available,
            .used = used,
            .queue_size = queue_size,
            .last_used_idx = 0,
            .free_head = 0,
            .num_free = queue_size,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Queue) void {
        self.allocator.free(self.memory);
    }

    pub fn reclaimChain(self: *Queue, head_idx: u16) void {
        if (head_idx >= self.queue_size) return;
        var idx = head_idx;
        var count: u16 = 0;
        while (count < self.queue_size) : (count += 1) {
            const desc = &self.descriptors[idx];
            const has_next = (desc.flags & Descriptor.FLAG_NEXT) != 0;
            const next_idx = desc.next;
            desc.flags = 0;
            desc.next = self.free_head;
            self.free_head = idx;
            self.num_free += 1;
            if (!has_next or next_idx >= self.queue_size) break;
            idx = next_idx;
        }
    }

    pub fn addBuffer(self: *Queue, addr: u64, len: u32, writable: bool) !u16 {
        if (self.num_free == 0) {
            return error.QueueFull;
        }

        const desc_idx = self.free_head;
        const desc = &self.descriptors[desc_idx];

        desc.addr = addr;
        desc.len = len;
        desc.flags = if (writable) Descriptor.FLAG_WRITE else 0;

        self.free_head = desc.next;
        self.num_free -= 1;

        return desc_idx;
    }

    pub fn addBufferChain(self: *Queue, buffers: []const Buffer) !u16 {
        if (buffers.len == 0) return error.InvalidBuffer;
        if (self.num_free < buffers.len) {
            return error.QueueFull;
        }

        const head = self.free_head;
        var prev_idx: u16 = undefined;

        for (buffers, 0..) |buf, i| {
            const desc_idx = self.free_head;
            const desc = &self.descriptors[desc_idx];

            desc.addr = buf.addr;
            desc.len = buf.len;
            desc.flags = if (buf.writable) Descriptor.FLAG_WRITE else 0;

            if (i > 0) {
                self.descriptors[prev_idx].flags |= Descriptor.FLAG_NEXT;
            }

            prev_idx = desc_idx;
            self.free_head = desc.next;
            self.num_free -= 1;
        }

        return head;
    }

    pub fn submit(self: *Queue, desc_idx: u16) void {
        const avail_idx = self.available.idx;
        const ring = @as([*]volatile u16, @ptrFromInt(@intFromPtr(self.available) + @sizeOf(Available)));
        ring[avail_idx % self.queue_size] = desc_idx;

        // Hardware DMA write barrier before exposing descriptor to device
        dmaWriteBarrier();

        self.available.idx = avail_idx +% 1;
    }

    pub const Buffer = struct {
        addr: u64,
        len: u32,
        writable: bool,
    };
};

/// VirtIO Net Device
pub const Device = struct {
    config: *volatile Config,
    rx_queue: Queue,
    tx_queue: Queue,
    rx_buffers: []?[]u8,
    tx_buffers: []?[]u8,
    ctrl_queue: ?Queue,
    features: u64,
    mac_address: [6]u8,
    allocator: std.mem.Allocator,

    pub const RX_BUFFER_SIZE: usize = @sizeOf(Header) + 2048;

    pub fn init(
        allocator: std.mem.Allocator,
        config_base: usize,
        features: u64,
    ) !Device {
        const config = @as(*volatile Config, @ptrFromInt(config_base));

        var rx_queue = try Queue.init(allocator, 256);
        errdefer rx_queue.deinit();
        var tx_queue = try Queue.init(allocator, 256);
        errdefer tx_queue.deinit();
        const rx_buffers = try allocator.alloc(?[]u8, rx_queue.queue_size);
        errdefer {
            for (rx_buffers) |maybe_buf| {
                if (maybe_buf) |buf| allocator.free(buf);
            }
            allocator.free(rx_buffers);
        }
        @memset(rx_buffers, null);

        const tx_buffers = try allocator.alloc(?[]u8, tx_queue.queue_size);
        errdefer allocator.free(tx_buffers);
        @memset(tx_buffers, null);

        const ctrl_queue = if ((features & Feature.CTRL_VQ) != 0)
            try Queue.init(allocator, 64)
        else
            null;
        errdefer if (ctrl_queue) |*q| {
            var q_mut = q.*;
            q_mut.deinit();
        };

        // Pre-populate RX ring with writable DMA buffers so the NIC can receive packets immediately
        var i: u16 = 0;
        while (i < rx_queue.queue_size) : (i += 1) {
            const rx_buf = try allocator.alloc(u8, RX_BUFFER_SIZE);
            errdefer allocator.free(rx_buf);
            const desc_idx = try rx_queue.addBuffer(
                virtToPhys(@intFromPtr(rx_buf.ptr)),
                @intCast(rx_buf.len),
                true,
            );
            rx_buffers[desc_idx] = rx_buf;
            rx_queue.submit(desc_idx);
        }

        var dev = Device{
            .config = config,
            .rx_queue = rx_queue,
            .tx_queue = tx_queue,
            .rx_buffers = rx_buffers,
            .tx_buffers = tx_buffers,
            .ctrl_queue = ctrl_queue,
            .features = features,
            .mac_address = config.mac,
            .allocator = allocator,
        };
        dev.notifyRx();
        return dev;
    }

    pub fn deinit(self: *Device) void {
        for (self.rx_buffers) |maybe_buf| {
            if (maybe_buf) |buf| self.allocator.free(buf);
        }
        self.allocator.free(self.rx_buffers);
        for (self.tx_buffers) |maybe_buf| {
            if (maybe_buf) |buf| self.allocator.free(buf);
        }
        self.allocator.free(self.tx_buffers);
        self.rx_queue.deinit();
        self.tx_queue.deinit();
        if (self.ctrl_queue) |*q| {
            q.deinit();
        }
    }

    /// Reclaim completed TX descriptors and free their DMA buffers safely after NIC completion.
    pub fn reclaimTx(self: *Device) void {
        const ring = @as([*]const volatile UsedElement, @ptrFromInt(@intFromPtr(self.tx_queue.used) + @sizeOf(Used)));
        const used_idx = self.tx_queue.used.idx;
        dmaReadBarrier();
        while (self.tx_queue.last_used_idx != used_idx) {
            const elem = ring[self.tx_queue.last_used_idx % self.tx_queue.queue_size];
            self.tx_queue.last_used_idx +%= 1;

            if (elem.id < self.tx_queue.queue_size) {
                const desc_id: u16 = @intCast(elem.id);
                if (self.tx_buffers[desc_id]) |buf| {
                    self.allocator.free(buf);
                    self.tx_buffers[desc_id] = null;
                }
                self.tx_queue.reclaimChain(desc_id);
            }
        }
    }

    /// Send a packet (retains DMA buffer until device marks it used in TX ring)
    pub fn sendPacket(self: *Device, data: []const u8) !void {
        self.reclaimTx();

        // Allocate buffer for header + data; ownership transfers to tx_buffers until completion
        const buffer = try self.allocator.alloc(u8, @sizeOf(Header) + data.len);
        errdefer self.allocator.free(buffer);

        // Write header
        const header = Header.init();
        @memcpy(buffer[0..@sizeOf(Header)], std.mem.asBytes(&header));

        // Write data
        @memcpy(buffer[@sizeOf(Header)..], data);

        // Add to TX queue using physical DMA address
        const buffers = [_]Queue.Buffer{
            .{
                .addr = virtToPhys(@intFromPtr(buffer.ptr)),
                .len = @intCast(buffer.len),
                .writable = false,
            },
        };

        const desc_idx = try self.tx_queue.addBufferChain(&buffers);
        if (self.tx_buffers[desc_idx]) |stale| {
            self.allocator.free(stale);
        }
        self.tx_buffers[desc_idx] = buffer;
        self.tx_queue.submit(desc_idx);

        // Notify device (implementation specific)
        self.notifyTx();
    }

    /// Receive a packet and re-post the RX descriptor so the RX ring never exhausts.
    pub fn receivePacket(self: *Device, buffer: []u8) !usize {
        // Check if there are any used buffers
        const used_idx = self.rx_queue.used.idx;
        if (self.rx_queue.last_used_idx == used_idx) {
            return error.NoPackets;
        }
        // Hardware DMA read barrier after observing used.idx before reading ring element
        dmaReadBarrier();

        const ring = @as([*]const volatile UsedElement, @ptrFromInt(@intFromPtr(self.rx_queue.used) + @sizeOf(Used)));
        const elem = ring[self.rx_queue.last_used_idx % self.rx_queue.queue_size];

        self.rx_queue.last_used_idx +%= 1;

        if (elem.id >= self.rx_queue.queue_size) {
            return error.InvalidDescriptor;
        }

        const desc_id: u16 = @intCast(elem.id);
        const desc = &self.rx_queue.descriptors[desc_id];

        // Always re-post the RX descriptor back to the available ring and notify the NIC
        // before returning (on both success and error paths) to prevent RX ring exhaustion.
        defer {
            desc.flags = Descriptor.FLAG_WRITE;
            self.rx_queue.submit(desc_id);
            self.notifyRx();
        }

        // Validate length against header and descriptor capacity
        if (elem.len < @sizeOf(Header)) {
            return error.PacketTooSmall;
        }
        if (elem.len > desc.len) {
            return error.InvalidPacketLength;
        }

        const packet_len = elem.len - @sizeOf(Header);
        if (packet_len > buffer.len) {
            return error.BufferTooSmall;
        }

        // Copy packet data (skipping header) from the virtual RX buffer
        if (self.rx_buffers[desc_id]) |rx_buf| {
            if (elem.len > rx_buf.len) return error.InvalidPacketLength;
            @memcpy(buffer[0..packet_len], rx_buf[@sizeOf(Header)..elem.len]);
        } else {
            const packet_data = @as([*]const u8, @ptrFromInt(desc.addr))[@sizeOf(Header)..elem.len];
            @memcpy(buffer[0..packet_len], packet_data);
        }

        return packet_len;
    }

    /// Set MAC address
    pub fn setMacAddress(self: *Device, mac: [6]u8) !void {
        if ((self.features & Feature.CTRL_MAC_ADDR) == 0) {
            return error.NotSupported;
        }

        self.mac_address = mac;
        @memcpy(&self.config.mac, &mac);
    }

    /// Enable promiscuous mode
    pub fn setPromiscuous(self: *Device, enabled: bool) !void {
        if ((self.features & Feature.CTRL_RX) == 0) {
            return error.NotSupported;
        }

        // Send control command (implementation specific)
        _ = enabled;
    }

    /// Get link status
    pub fn isLinkUp(self: *Device) bool {
        if ((self.features & Feature.STATUS) == 0) {
            return true; // Assume up if status not available
        }

        return self.config.isLinkUp();
    }

    /// Get MTU
    pub fn getMtu(self: *Device) u16 {
        if ((self.features & Feature.MTU) != 0) {
            return self.config.mtu;
        }
        return 1500; // Default Ethernet MTU
    }

    /// Notify device about TX
    fn notifyTx(self: *Device) void {
        _ = self;
        // Write to notify register (implementation specific)
        // This would typically write to a PCI register
    }

    /// Notify device about RX
    fn notifyRx(self: *Device) void {
        _ = self;
        // Write to notify register (implementation specific)
    }
};

/// Statistics
pub const Statistics = struct {
    tx_packets: u64,
    tx_bytes: u64,
    tx_errors: u64,
    rx_packets: u64,
    rx_bytes: u64,
    rx_errors: u64,
    rx_dropped: u64,

    pub fn init() Statistics {
        return .{
            .tx_packets = 0,
            .tx_bytes = 0,
            .tx_errors = 0,
            .rx_packets = 0,
            .rx_bytes = 0,
            .rx_errors = 0,
            .rx_dropped = 0,
        };
    }
};

test "virtio-net header" {
    const testing = std.testing;

    const header = Header.init();
    try testing.expectEqual(@as(u8, Header.GSO_NONE), header.gso_type);
    try testing.expectEqual(@as(u8, 0), header.flags);
}

test "virtio-net config" {
    const testing = std.testing;

    var config = Config{
        .mac = [_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 },
        .status = 1,
        .max_virtqueue_pairs = 1,
        .mtu = 1500,
    };

    try testing.expect(config.isLinkUp());

    const mac = config.getMacAddress();
    try testing.expectEqual(@as(u8, 0x52), mac[0]);
    try testing.expectEqual(@as(u8, 0x54), mac[1]);
}
