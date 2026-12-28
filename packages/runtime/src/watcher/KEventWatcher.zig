const KEventWatcher = @This();

pub const EventListIndex = u32;

// Everything being watched
eventlist_index: EventListIndex = 0,

fd: bun.FD.Optional = .none,

const changelist_count = 128;

pub fn init(this: *KEventWatcher, _: []const u8) !void {
    const fd = std.c.kqueue();
    if (fd < 0) return error.KQueueError;
    this.fd = .init(.fromNative(fd));
}

pub fn stop(this: *KEventWatcher) void {
    if (this.fd.take()) |fd| {
        fd.close();
    }
}

pub fn watchEventFromKEvent(kevent: KEvent) Watcher.Event {
    return .{
        .op = .{
            .delete = (kevent.fflags & std.c.NOTE.DELETE) > 0,
            .metadata = (kevent.fflags & std.c.NOTE.ATTRIB) > 0,
            .rename = (kevent.fflags & (std.c.NOTE.RENAME | std.c.NOTE.LINK)) > 0,
            .write = (kevent.fflags & std.c.NOTE.WRITE) > 0,
        },
        .index = @truncate(kevent.udata),
    };
}

pub fn watchLoopCycle(this: *Watcher) bun.sys.Maybe(void) {
    const fd: bun.FD = this.platform.fd.unwrap() orelse
        @panic("KEventWatcher has an invalid file descriptor");

    // not initialized each time
    var changelist_array: [changelist_count]KEvent = undefined;
    @memset(&changelist_array, std.mem.zeroes(KEvent));
    var changelist = &changelist_array;

    defer Output.flush();

    var count: c_int = 0;
    while (true) {
        count = std.posix.system.kevent(
            fd.native(),
            changelist,
            0,
            changelist,
            changelist_count,
            null, // timeout
        );
        if (count < 0) {
            if (bun.sys.Maybe(void).errnoSysFd(count, .kevent, fd)) |err| {
                if (err.getErrno() == .INTR) continue;
                return err;
            }
            return .{ .err = bun.sys.Error.fromCode(.INVAL, .kevent) };
        }
        break;
    }

    // Give the events more time to coalesce
    if (count < changelist_count / 2) {
        const remain = changelist_count - count;
        const extra = std.posix.system.kevent(
            fd.native(),
            changelist[@intCast(count)..].ptr,
            0,
            changelist[@intCast(count)..].ptr,
            remain,
            &.{ .sec = 0, .nsec = 100_000 }, // 0.0001 seconds
        );

        if (extra > 0) {
            count = @min(count + extra, changelist_count);
        }
    }

    var changes = changelist[0..@intCast(@max(0, count))];
    var watchevents = this.watch_events[0..changes.len];
    var out_len: usize = 0;
    if (changes.len > 0) {
        watchevents[0] = watchEventFromKEvent(changes[0]);
        out_len = 1;
        var prev_event = changes[0];
        for (changes[1..]) |event| {
            if (prev_event.udata == event.udata) {
                const new = watchEventFromKEvent(event);
                watchevents[out_len - 1].merge(new);
                continue;
            }

            watchevents[out_len] = watchEventFromKEvent(event);
            prev_event = event;
            out_len += 1;
        }

        watchevents = watchevents[0..out_len];
    }

    this.mutex.lock();
    defer this.mutex.unlock();
    if (this.running) {
        this.writeTraceEvents(watchevents, this.changed_filepaths[0..watchevents.len]);
        this.onFileUpdate(this.ctx, watchevents, this.changed_filepaths[0..watchevents.len], this.watchlist);
    }

    return .success;
}

const std = @import("std");
const KEvent = std.c.Kevent;

const bun = @import("bun");
const Output = bun.Output;
const Watcher = bun.Watcher;
