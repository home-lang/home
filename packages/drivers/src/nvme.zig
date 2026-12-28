// Home Programming Language - NVMe Driver
// NVM Express driver for modern SSDs

const std = @import("std");
const pci = @import("pci.zig");
const dma = @import("dma.zig");
const sync = @import("sync.zig");
const block = @import("block.zig");

// ============================================================================
// NVMe Controller Registers
// ============================================================================

pub const NvmeRegs = extern struct {
    cap: u64, // Controller Capabilities
    vs: u32, // Version
    intms: u32, // Interrupt Mask Set
    intmc: u32, // Interrupt Mask Clear
    cc: u32, // Controller Configuration
    reserved1: u32,
    csts: u32, // Controller Status
    nssr: u32, // NVM Subsystem Reset
    aqa: u32, // Admin Queue Attributes
    asq: u64, // Admin Submission Queue Base Address
    acq: u64, // Admin Completion Queue Base Address
};

// Controller Capabilities bits
pub const CAP_MQES_MASK = 0xFFFF; // Maximum Queue Entries Supported
pub const CAP_CSS_NVM = 1 << 37; // NVM Command Set Supported

// Controller Configuration bits
pub const CC_ENABLE = 1 << 0;
pub const CC_CSS_NVM = 0 << 4;
pub const CC_MPS_SHIFT = 7;
pub const CC_IOSQES_SHIFT = 16;
pub const CC_IOCQES_SHIFT = 20;

// Controller Status bits
pub const CSTS_RDY = 1 << 0;
pub const CSTS_CFS = 1 << 1; // Controller Fatal Status

// Admin Command Opcodes
pub const ADMIN_CREATE_IO_SQ = 0x01;
pub const ADMIN_CREATE_IO_CQ = 0x05;
pub const ADMIN_IDENTIFY = 0x06;
pub const ADMIN_SET_FEATURES = 0x09;

// I/O Command Opcodes
pub const IO_READ = 0x02;
pub const IO_WRITE = 0x01;
pub const IO_FLUSH = 0x00;

// ============================================================================
// NVMe Command Structures
// ============================================================================

pub const NvmeCommand = extern struct {
    opcode: u8,
    flags: u8,
    command_id: u16,
    nsid: u32, // Namespace ID
    reserved: [2]u64,
    metadata: u64,
    prp1: u64, // Physical Region Page 1
    prp2: u64, // Physical Region Page 2
    cdw10: u32,
    cdw11: u32,
    cdw12: u32,
    cdw13: u32,
    cdw14: u32,
    cdw15: u32,

    pub fn init(opcode: u8, nsid: u32) NvmeCommand {
        var cmd = std.mem.zeroes(NvmeCommand);
        cmd.opcode = opcode;
        cmd.nsid = nsid;
        return cmd;
    }
};

pub const NvmeCompletion = extern struct {
    result: u32,
    reserved: u32,
    sq_head: u16, // Submission Queue Head
    sq_id: u16, // Submission Queue ID
    command_id: u16,
    status: u16,

    pub fn isError(self: NvmeCompletion) bool {
        return (self.status & 0xFFFE) != 0;
    }

    pub fn getStatus(self: NvmeCompletion) u16 {
        return (self.status >> 1) & 0x7FF;
    }
};

// ============================================================================
// NVMe Queue
// ============================================================================

pub const NvmeQueue = struct {
    submission: []NvmeCommand,
    completion: []volatile NvmeCompletion,
    doorbell_base: u64,
    dstrd: u6 = 0,
    sq_tail: u16,
    cq_head: u16,
    queue_id: u16,
    phase: u8,
    lock: sync.Spinlock,
    allocator: std.mem.Allocator,
    sq_buffer: dma.DmaBufferInfo,
    cq_buffer: dma.DmaBufferInfo,

    pub fn init(
        allocator: std.mem.Allocator,
        doorbell_base: u64,
        queue_id: u16,
        queue_depth: u16,
    ) !*NvmeQueue {
        const queue = try allocator.create(NvmeQueue);
        errdefer allocator.destroy(queue);

        // Allocate submission queue
        const sq_buffer = try dma.allocateBuffer(
            allocator,
            @sizeOf(NvmeCommand) * queue_depth,
            4096,
        );
        errdefer dma.freeBuffer(sq_buffer);

        // Allocate completion queue
        const cq_buffer = try dma.allocateBuffer(
            allocator,
            @sizeOf(NvmeCompletion) * queue_depth,
            4096,
        );
        errdefer dma.freeBuffer(cq_buffer);

        queue.* = .{
            .submission = @as([*]NvmeCommand, @ptrFromInt(sq_buffer.virtual_addr))[0..queue_depth],
            .completion = @as([*]volatile NvmeCompletion, @ptrFromInt(cq_buffer.virtual_addr))[0..queue_depth],
            .doorbell_base = doorbell_base,
            .sq_tail = 0,
            .cq_head = 0,
            .queue_id = queue_id,
            .phase = 1,
            .lock = sync.Spinlock.init(),
            .allocator = allocator,
            .sq_buffer = sq_buffer,
            .cq_buffer = cq_buffer,
        };

        return queue;
    }

    pub fn deinit(self: *NvmeQueue) void {
        dma.freeBuffer(self.sq_buffer);
        dma.freeBuffer(self.cq_buffer);
        self.allocator.destroy(self);
    }

    pub fn submitCommand(self: *NvmeQueue, cmd: NvmeCommand) u16 {
        self.lock.acquire();
        defer self.lock.release();

        const command_id = self.sq_tail;
        var tagged_cmd = cmd;
        tagged_cmd.command_id = command_id;
        self.submission[self.sq_tail] = tagged_cmd;
        self.sq_tail = (self.sq_tail + 1) % @as(u16, @intCast(self.submission.len));

        // Ring submission doorbell
        self.ringSubmissionDoorbell();

        return command_id;
    }

    pub fn pollCompletion(self: *NvmeQueue, command_id: u16) ?NvmeCompletion {
        const entry: *const volatile NvmeCompletion = &self.completion[self.cq_head];
        const status = entry.status;
        // NVMe CQE DW3 Phase Tag (P) is bit 0 of the 16-bit status field.
        const status_phase: u8 = @intCast(status & 1);

        if (status_phase != self.phase) {
            return null; // Not ready
        }

        if (entry.command_id != command_id) {
            return null; // Not our command
        }

        const result = entry.*;
        self.cq_head = (self.cq_head + 1) % @as(u16, @intCast(self.completion.len));

        // Check if we wrapped around
        if (self.cq_head == 0) {
            self.phase ^= 1;
        }

        // Ring completion doorbell
        self.ringCompletionDoorbell();

        return result;
    }

    fn ringSubmissionDoorbell(self: *NvmeQueue) void {
        const stride: u64 = @as(u64, 4) << self.dstrd;
        const doorbell_addr = self.doorbell_base + (@as(u64, self.queue_id) * 2 * stride);
        const doorbell: *volatile u32 = @ptrFromInt(doorbell_addr);
        doorbell.* = self.sq_tail;
    }

    fn ringCompletionDoorbell(self: *NvmeQueue) void {
        const stride: u64 = @as(u64, 4) << self.dstrd;
        const doorbell_addr = self.doorbell_base + ((@as(u64, self.queue_id) * 2 + 1) * stride);
        const doorbell: *volatile u32 = @ptrFromInt(doorbell_addr);
        doorbell.* = self.cq_head;
    }
};

// ============================================================================
// NVMe Namespace
// ============================================================================

pub const NvmeNamespace = struct {
    id: u32,
    block_size: u32,
    block_count: u64,
    controller: *NvmeController,

    const HOST_PAGE_SIZE: usize = 4096;

    /// Populate cmd.prp1 and cmd.prp2 (allocating a PRP list if xfer > 2 pages).
    /// Caller must free returned prp_list_buf if non-null.
    fn setupPrps(
        allocator: std.mem.Allocator,
        cmd: *NvmeCommand,
        dma_buf: dma.DmaBufferInfo,
        xfer: usize,
    ) !?dma.DmaBufferInfo {
        cmd.prp1 = dma_buf.physical_addr;
        if (xfer <= HOST_PAGE_SIZE) {
            cmd.prp2 = 0;
            return null;
        }
        if (xfer <= HOST_PAGE_SIZE * 2) {
            cmd.prp2 = dma_buf.physical_addr + HOST_PAGE_SIZE;
            return null;
        }

        // More than 2 pages: build a PRP list in a single 4 KiB page (up to 512 entries).
        const num_pages = (xfer + HOST_PAGE_SIZE - 1) / HOST_PAGE_SIZE;
        const extra_pages = num_pages - 1;
        if (extra_pages > HOST_PAGE_SIZE / @sizeOf(u64)) {
            return error.TransferTooLarge;
        }
        const prp_list_buf = try dma.allocateBuffer(allocator, HOST_PAGE_SIZE, HOST_PAGE_SIZE);
        const prp_entries: [*]u64 = @ptrFromInt(prp_list_buf.virtual_addr);
        var page_idx: usize = 0;
        while (page_idx < extra_pages) : (page_idx += 1) {
            prp_entries[page_idx] = dma_buf.physical_addr + (@as(u64, page_idx + 1) * HOST_PAGE_SIZE);
        }
        cmd.prp2 = prp_list_buf.physical_addr;
        return prp_list_buf;
    }

    pub fn read(self: *NvmeNamespace, lba: u64, count: u32, buffer: []u8) !void {
        if (count == 0) return error.InvalidBlockCount;
        if (self.block_size == 0) return error.InvalidBlockSize;

        const total_xfer = std.math.mul(usize, @as(usize, count), @as(usize, self.block_size)) catch
            return error.TransferTooLarge;
        if (buffer.len < total_xfer) {
            return error.BufferTooSmall;
        }

        // Chunk transfers to at most one 4 KiB page per command when block_size <= 4096,
        // or 1 block per command with PRP2 / PRP list when block_size > 4096.
        const max_blocks_per_cmd: u32 = @max(@as(u32, 1), @as(u32, @intCast(HOST_PAGE_SIZE)) / self.block_size);
        var remaining: u32 = count;
        var cur_lba: u64 = lba;
        var buf_offset: usize = 0;

        while (remaining > 0) {
            const chunk: u32 = @min(remaining, max_blocks_per_cmd);
            const xfer: usize = @as(usize, chunk) * @as(usize, self.block_size);

            const dma_buf = try dma.allocateBuffer(
                self.controller.allocator,
                xfer,
                HOST_PAGE_SIZE,
            );
            defer dma.freeBuffer(dma_buf);

            var cmd = NvmeCommand.init(IO_READ, self.id);
            const prp_list = try setupPrps(self.controller.allocator, &cmd, dma_buf, xfer);
            defer if (prp_list) |p| dma.freeBuffer(p);

            cmd.cdw10 = @intCast(cur_lba & 0xFFFFFFFF);
            cmd.cdw11 = @intCast(cur_lba >> 32);
            cmd.cdw12 = chunk - 1; // 0-based (chunk >= 1)

            // Execute with retry
            _ = try self.controller.executeCommandWithRetry(self.controller.io_queue, cmd);

            const src: [*]const u8 = @ptrFromInt(dma_buf.virtual_addr);
            @memcpy(buffer[buf_offset .. buf_offset + xfer], src[0..xfer]);

            remaining -= chunk;
            cur_lba += chunk;
            buf_offset += xfer;
        }
    }

    pub fn write(self: *NvmeNamespace, lba: u64, count: u32, buffer: []const u8) !void {
        if (count == 0) return error.InvalidBlockCount;
        if (self.block_size == 0) return error.InvalidBlockSize;

        const total_xfer = std.math.mul(usize, @as(usize, count), @as(usize, self.block_size)) catch
            return error.TransferTooLarge;
        if (buffer.len < total_xfer) {
            return error.BufferTooSmall;
        }

        const max_blocks_per_cmd: u32 = @max(@as(u32, 1), @as(u32, @intCast(HOST_PAGE_SIZE)) / self.block_size);
        var remaining: u32 = count;
        var cur_lba: u64 = lba;
        var buf_offset: usize = 0;

        while (remaining > 0) {
            const chunk: u32 = @min(remaining, max_blocks_per_cmd);
            const xfer: usize = @as(usize, chunk) * @as(usize, self.block_size);

            const dma_buf = try dma.allocateBuffer(
                self.controller.allocator,
                xfer,
                HOST_PAGE_SIZE,
            );
            defer dma.freeBuffer(dma_buf);

            // Copy chunk data to DMA buffer
            const dest: [*]u8 = @ptrFromInt(dma_buf.virtual_addr);
            @memcpy(dest[0..xfer], buffer[buf_offset .. buf_offset + xfer]);

            var cmd = NvmeCommand.init(IO_WRITE, self.id);
            const prp_list = try setupPrps(self.controller.allocator, &cmd, dma_buf, xfer);
            defer if (prp_list) |p| dma.freeBuffer(p);

            cmd.cdw10 = @intCast(cur_lba & 0xFFFFFFFF);
            cmd.cdw11 = @intCast(cur_lba >> 32);
            cmd.cdw12 = chunk - 1; // 0-based (chunk >= 1)

            // Execute with retry
            _ = try self.controller.executeCommandWithRetry(self.controller.io_queue, cmd);

            remaining -= chunk;
            cur_lba += chunk;
            buf_offset += xfer;
        }
    }
};

// ============================================================================
// NVMe Controller
// ============================================================================

pub const NvmeController = struct {
    pci_device: *pci.PciDevice,
    regs: *volatile NvmeRegs,
    admin_queue: *NvmeQueue,
    io_queue: *NvmeQueue,
    namespaces: std.ArrayList(*NvmeNamespace),
    allocator: std.mem.Allocator,
    error_count: u32 = 0,
    last_error: ?anyerror = null,

    // Error handling constants
    pub const COMMAND_TIMEOUT_MS: u64 = 30_000; // 30 seconds
    pub const MAX_RETRIES: u8 = 3;
    pub const ERROR_THRESHOLD: u32 = 10;

    pub fn init(allocator: std.mem.Allocator, pci_device: *pci.PciDevice) !*NvmeController {
        const controller = try allocator.create(NvmeController);
        errdefer allocator.destroy(controller);

        // Enable PCI bus mastering
        try pci_device.enableBusMastering();

        // Map BAR0 (controller registers)
        const bar0 = pci_device.getBar(0);
        const regs: *volatile NvmeRegs = @ptrFromInt(bar0);

        controller.* = .{
            .pci_device = pci_device,
            .regs = regs,
            .admin_queue = undefined,
            .io_queue = undefined,
            .namespaces = std.ArrayList(*NvmeNamespace).init(allocator),
            .allocator = allocator,
        };

        try controller.reset();
        try controller.initializeQueues();
        try controller.identifyNamespaces();

        return controller;
    }

    pub fn deinit(self: *NvmeController) void {
        for (self.namespaces.items) |ns| {
            self.allocator.destroy(ns);
        }
        self.namespaces.deinit();
        self.admin_queue.deinit();
        self.io_queue.deinit();
        self.allocator.destroy(self);
    }

    fn reset(self: *NvmeController) !void {
        // Disable controller
        self.regs.cc &= ~CC_ENABLE;

        // Wait for controller to be ready (CSTS.RDY = 0)
        var timeout: u32 = 0;
        while ((self.regs.csts & CSTS_RDY) != 0) : (timeout += 1) {
            if (timeout > 1000000) return error.Timeout;
        }

        // Check for fatal status
        if ((self.regs.csts & CSTS_CFS) != 0) {
            return error.ControllerFatalStatus;
        }

        // Reset error counter on successful reset
        self.error_count = 0;
        self.last_error = null;
    }

    /// Record an error and potentially trigger controller reset
    fn recordError(self: *NvmeController, err: anyerror) anyerror {
        self.error_count += 1;
        self.last_error = err;

        // If we've hit the error threshold, reset the controller
        if (self.error_count >= ERROR_THRESHOLD) {
            // Try to reset the controller
            self.reset() catch {
                // Reset failed, can't recover
                return error.ControllerResetFailed;
            };

            // Re-initialize after reset
            self.initializeQueues() catch {
                return error.InitializationFailed;
            };
        }

        return err;
    }

    /// Wait for command completion with timeout
    fn waitForCompletion(_: *NvmeController, queue: *NvmeQueue, command_id: u16) !NvmeCompletion {
        // Approximate 30 seconds worth of iterations
        const timeout_iterations: u64 = 30_000_000_000;
        var iterations: u64 = 0;

        while (iterations < timeout_iterations) : (iterations += 1) {
            if (queue.pollCompletion(command_id)) |completion| {
                // Check for errors
                if (completion.isError()) {
                    const status = completion.getStatus();
                    // Classify the error
                    if (status >= 0x200) { // Media errors
                        return error.MediaError;
                    } else if (status >= 0x100) { // Command-specific errors
                        return error.CommandError;
                    } else { // Generic errors
                        return error.IoError;
                    }
                }
                return completion;
            }

            // Small delay to avoid spinning too fast
            if (iterations % 1000 == 0) {
                asm volatile ("pause");
            }
        }

        return error.CommandTimeout;
    }

    /// Execute command with retry logic
    fn executeCommandWithRetry(self: *NvmeController, queue: *NvmeQueue, cmd: NvmeCommand) !NvmeCompletion {
        var attempt: u8 = 0;
        var last_err: ?anyerror = null;

        while (attempt < MAX_RETRIES) : (attempt += 1) {
            // Submit command
            const command_id = queue.submitCommand(cmd);

            // Wait for completion
            const result = self.waitForCompletion(queue, command_id);

            if (result) |completion| {
                // Success! Reset error counter
                self.error_count = 0;
                self.last_error = null;
                return completion;
            } else |err| {
                last_err = err;

                // Wait a bit before retry
                var delay: u32 = 0;
                while (delay < 10000) : (delay += 1) {
                    asm volatile ("pause");
                }
            }
        }

        // All retries failed, record the error
        return self.recordError(last_err orelse error.UnknownError);
    }

    fn initializeQueues(self: *NvmeController) !void {
        const queue_depth: u16 = 64;
        const dstrd: u6 = @intCast((self.regs.cap >> 32) & 0xF);
        const doorbell_base = @intFromPtr(self.regs) + 0x1000;

        // Create admin queue
        self.admin_queue = try NvmeQueue.init(
            self.allocator,
            doorbell_base,
            0,
            queue_depth,
        );
        self.admin_queue.dstrd = dstrd;

        // Set admin queue physical DMA addresses
        self.regs.aqa = (queue_depth - 1) | ((@as(u32, queue_depth - 1)) << 16);
        self.regs.asq = self.admin_queue.sq_buffer.physical_addr;
        self.regs.acq = self.admin_queue.cq_buffer.physical_addr;

        // Configure and enable controller (MPS = 0 -> 4 KiB host page size)
        self.regs.cc = CC_ENABLE | CC_CSS_NVM | (0 << CC_MPS_SHIFT) | (6 << CC_IOSQES_SHIFT) | (4 << CC_IOCQES_SHIFT);

        // Wait for controller to be ready
        var timeout: u32 = 0;
        while ((self.regs.csts & CSTS_RDY) == 0) : (timeout += 1) {
            if (timeout > 1000000) return error.Timeout;
        }

        // Allocate I/O queue backing memory before submitting CREATE_IO_CQ/SQ commands
        self.io_queue = try NvmeQueue.init(
            self.allocator,
            doorbell_base,
            1,
            queue_depth,
        );
        errdefer self.io_queue.deinit();
        self.io_queue.dstrd = dstrd;

        // Create I/O completion queue
        try self.createIoCompletionQueue(1, queue_depth);

        // Create I/O submission queue
        try self.createIoSubmissionQueue(1, 1, queue_depth);
    }

    fn createIoCompletionQueue(self: *NvmeController, queue_id: u16, queue_size: u16) !void {
        var cmd = NvmeCommand.init(ADMIN_CREATE_IO_CQ, 0);
        cmd.prp1 = self.io_queue.cq_buffer.physical_addr;
        cmd.cdw10 = (@as(u32, queue_size - 1) << 16) | queue_id;
        cmd.cdw11 = 0x01; // Physically contiguous

        const command_id = self.admin_queue.submitCommand(cmd);

        var timeout: u32 = 0;
        while (timeout < 1_000_000) : (timeout += 1) {
            if (self.admin_queue.pollCompletion(command_id)) |completion| {
                if (completion.isError()) {
                    return error.CreateQueueFailed;
                }
                return;
            }
            asm volatile ("pause");
        }

        return error.Timeout;
    }

    fn createIoSubmissionQueue(self: *NvmeController, queue_id: u16, cq_id: u16, queue_size: u16) !void {
        var cmd = NvmeCommand.init(ADMIN_CREATE_IO_SQ, 0);
        cmd.prp1 = self.io_queue.sq_buffer.physical_addr;
        cmd.cdw10 = (@as(u32, queue_size - 1) << 16) | queue_id;
        cmd.cdw11 = (@as(u32, cq_id) << 16) | 0x01; // Physically contiguous

        const command_id = self.admin_queue.submitCommand(cmd);

        var timeout: u32 = 0;
        while (timeout < 1_000_000) : (timeout += 1) {
            if (self.admin_queue.pollCompletion(command_id)) |completion| {
                if (completion.isError()) {
                    return error.CreateQueueFailed;
                }
                return;
            }
            asm volatile ("pause");
        }

        return error.Timeout;
    }

    /// Identify Controller structure (4096 bytes, only key fields)
    const IdentifyController = extern struct {
        vid: u16, // PCI Vendor ID
        ssvid: u16, // PCI Subsystem Vendor ID
        sn: [20]u8, // Serial Number
        mn: [40]u8, // Model Number
        fr: [8]u8, // Firmware Revision
        rab: u8, // Recommended Arbitration Burst
        ieee: [3]u8, // IEEE OUI Identifier
        cmic: u8, // Controller Multi-Path I/O and Namespace Sharing
        mdts: u8, // Maximum Data Transfer Size
        cntlid: u16, // Controller ID
        ver: u32, // Version
        rtd3r: u32, // RTD3 Resume Latency
        rtd3e: u32, // RTD3 Entry Latency
        oaes: u32, // Optional Async Events Supported
        ctratt: u32, // Controller Attributes
        reserved: [156]u8,
        oacs: u16, // Optional Admin Command Support
        acl: u8, // Abort Command Limit
        aerl: u8, // Async Event Request Limit
        frmw: u8, // Firmware Updates
        lpa: u8, // Log Page Attributes
        elpe: u8, // Error Log Page Entries
        npss: u8, // Number of Power States Supported
        avscc: u8, // Admin Vendor Specific Command Config
        apsta: u8, // Autonomous Power State Transition Attributes
        wctemp: u16, // Warning Composite Temperature Threshold
        cctemp: u16, // Critical Composite Temperature Threshold
        mtfa: u16, // Max Time for Firmware Activation
        hmpre: u32, // Host Memory Buffer Preferred Size
        hmmin: u32, // Host Memory Buffer Minimum Size
        tnvmcap: [16]u8, // Total NVM Capacity
        unvmcap: [16]u8, // Unallocated NVM Capacity
        rpmbs: u32, // Replay Protected Memory Block Support
        edstt: u16, // Extended Device Self-test Time
        dsto: u8, // Device Self-test Options
        fwug: u8, // Firmware Update Granularity
        kas: u16, // Keep Alive Support
        hctma: u16, // Host Controlled Thermal Management Attributes
        mntmt: u16, // Minimum Thermal Management Temperature
        mxtmt: u16, // Maximum Thermal Management Temperature
        sanicap: u32, // Sanitize Capabilities
        reserved2: [180]u8,
        sqes: u8, // Submission Queue Entry Size
        cqes: u8, // Completion Queue Entry Size
        maxcmd: u16, // Maximum Outstanding Commands
        nn: u32, // Number of Namespaces
        // ... rest of structure to 4096 bytes
    };

    /// Identify Namespace structure (4096 bytes, only key fields)
    const IdentifyNamespace = extern struct {
        nsze: u64, // Namespace Size (in blocks)
        ncap: u64, // Namespace Capacity (in blocks)
        nuse: u64, // Namespace Utilization (in blocks)
        nsfeat: u8, // Namespace Features
        nlbaf: u8, // Number of LBA Formats
        flbas: u8, // Formatted LBA Size
        mc: u8, // Metadata Capabilities
        dpc: u8, // Data Protection Capabilities
        dps: u8, // Data Protection Settings
        nmic: u8, // Namespace Multi-path I/O and Namespace Sharing
        rescap: u8, // Reservation Capabilities
        fpi: u8, // Format Progress Indicator
        dlfeat: u8, // Deallocate Logical Block Features
        nawun: u16, // Namespace Atomic Write Unit Normal
        nawupf: u16, // Namespace Atomic Write Unit Power Fail
        nacwu: u16, // Namespace Atomic Compare & Write Unit
        nabsn: u16, // Namespace Atomic Boundary Size Normal
        nabo: u16, // Namespace Atomic Boundary Offset
        nabspf: u16, // Namespace Atomic Boundary Size Power Fail
        noiob: u16, // Namespace Optimal IO Boundary
        nvmcap: [16]u8, // NVM Capacity
        reserved: [40]u8,
        nguid: [16]u8, // Namespace Globally Unique Identifier
        eui64: [8]u8, // IEEE Extended Unique Identifier
        lbaf: [16]LbaFormat, // LBA Format Support (up to 16 formats)
        // ... rest of structure to 4096 bytes
    };

    const LbaFormat = extern struct {
        ms: u16, // Metadata Size
        lbads: u8, // LBA Data Size (power of 2)
        rp: u8, // Relative Performance
    };

    fn identifyNamespaces(self: *NvmeController) !void {
        // Allocate DMA buffer for identify data (4096 bytes)
        const identify_buf = try dma.allocateBuffer(self.allocator, 4096, 4096);
        defer dma.freeBuffer(identify_buf);

        // First, identify the controller to get number of namespaces
        var cmd = NvmeCommand.init(ADMIN_IDENTIFY, 0);
        cmd.prp1 = identify_buf.physical_addr;
        cmd.cdw10 = 0x01; // CNS = 1 (Identify Controller)

        _ = try self.executeCommandWithRetry(self.admin_queue, cmd);

        // Parse controller identify data
        const ctrl_id: *const IdentifyController = @ptrFromInt(identify_buf.virtual_addr);
        const num_namespaces = ctrl_id.nn;

        // If no namespaces reported, try at least NS 1
        const max_ns = if (num_namespaces == 0) 1 else @min(num_namespaces, 16);

        // Enumerate namespaces
        var ns_id: u32 = 1;
        while (ns_id <= max_ns) : (ns_id += 1) {
            // Identify namespace
            cmd = NvmeCommand.init(ADMIN_IDENTIFY, ns_id);
            cmd.prp1 = identify_buf.physical_addr;
            cmd.cdw10 = 0x00; // CNS = 0 (Identify Namespace)

            const result = self.executeCommandWithRetry(self.admin_queue, cmd);
            if (result) |_| {
                const ns_id_data: *const IdentifyNamespace = @ptrFromInt(identify_buf.virtual_addr);

                // Check if namespace is valid (has size > 0)
                if (ns_id_data.nsze == 0) continue;

                // Get LBA format and validate lbads is within NVMe spec bounds (512B..64KiB)
                const lba_format_idx = ns_id_data.flbas & 0x0F;
                const lba_format = ns_id_data.lbaf[lba_format_idx];
                if (lba_format.lbads < 9 or lba_format.lbads > 16) continue;
                const block_size: u32 = @as(u32, 1) << @intCast(lba_format.lbads);

                // Create namespace
                const ns = try self.allocator.create(NvmeNamespace);
                ns.* = .{
                    .id = ns_id,
                    .block_size = block_size,
                    .block_count = ns_id_data.nsze,
                    .controller = self,
                };

                try self.namespaces.append(ns);
            } else |_| {
                // Namespace doesn't exist, skip
                continue;
            }
        }

        // If no namespaces found, create a default one
        if (self.namespaces.items.len == 0) {
            const ns = try self.allocator.create(NvmeNamespace);
            ns.* = .{
                .id = 1,
                .block_size = 512,
                .block_count = 1024 * 1024 * 2, // 1GB fallback
                .controller = self,
            };
            try self.namespaces.append(ns);
        }
    }

    pub fn getNamespace(self: *NvmeController, id: u32) ?*NvmeNamespace {
        for (self.namespaces.items) |ns| {
            if (ns.id == id) return ns;
        }
        return null;
    }
};

// ============================================================================
// Block Device Integration
// ============================================================================

const NvmeBlockDevice = struct {
    namespace: *NvmeNamespace,

    pub fn read(ctx: *anyopaque, lba: u64, count: u32, buffer: []u8) !usize {
        const self = @as(*NvmeBlockDevice, @ptrCast(@alignCast(ctx)));
        try self.namespace.read(lba, count, buffer);
        return count * self.namespace.block_size;
    }

    pub fn write(ctx: *anyopaque, lba: u64, count: u32, buffer: []const u8) !usize {
        const self = @as(*NvmeBlockDevice, @ptrCast(@alignCast(ctx)));
        try self.namespace.write(lba, count, buffer);
        return count * self.namespace.block_size;
    }
};

pub fn registerBlockDevice(allocator: std.mem.Allocator, ns: *NvmeNamespace) !*block.BlockDevice {
    const nvme_dev = try allocator.create(NvmeBlockDevice);
    nvme_dev.* = .{ .namespace = ns };

    const dev = try block.BlockDevice.init(
        allocator,
        ns.block_size,
        ns.block_count,
    );

    dev.ops = .{
        .read = NvmeBlockDevice.read,
        .write = NvmeBlockDevice.write,
        .context = nvme_dev,
    };

    return dev;
}

// ============================================================================
// Tests
// ============================================================================

test "nvme command structure" {
    const cmd = NvmeCommand.init(IO_READ, 1);
    try std.testing.expectEqual(IO_READ, cmd.opcode);
    try std.testing.expectEqual(@as(u32, 1), cmd.nsid);
}

test "nvme completion status" {
    var completion: NvmeCompletion = undefined;
    completion.status = 0x0000; // Success
    try std.testing.expect(!completion.isError());
}
