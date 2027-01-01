//! Start a child process.
//!
//! On macOS the kernel makes the child from scratch (`posix_spawn`). `fork`
//! copies the parent first: its whole address space, on a runtime that may hold
//! hundreds of megabytes, only for `exec` to throw the copy away. Elsewhere it
//! is still `fork`, whose child does nothing but system calls, since a lock
//! that another thread held is never released in the copy.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn posix_spawnattr_setsigdefault(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;

pub const Stdio = union(enum) {
    /// The parent's own.
    inherit,
    /// `/dev/null`.
    ignore,
    /// A descriptor of the parent's that becomes this one.
    fd: c_int,
};

pub const ExtraFd = struct { target: c_int, src: c_int };

pub const Options = struct {
    argv: []const [*:0]const u8,
    /// `NAME=value` pairs, or null for the parent's environment.
    env: ?[]const [*:0]const u8 = null,
    cwd: ?[:0]const u8 = null,
    stdio: [3]Stdio = .{ .inherit, .inherit, .inherit },
    extra_fds: []const ExtraFd = &.{},
    /// Run in a session of its own, which outlives the parent's.
    detached: bool = false,
};

pub const Started = union(enum) {
    pid: c.pid_t,
    /// Why there is no child.
    failed: c.E,
};

/// What `execvp` searches when there is no PATH.
const default_path = "/usr/bin:/bin";
/// Handlers that must not stay ignored in the child because the runtime ignores them.
const default_signals = [_]c.SIG{ .PIPE, .INT, .TERM, .HUP };

/// Everything `exec` needs, made before there is a child.
const Image = struct {
    argv: [*:null]const ?[*:0]const u8,
    /// The same program read by the shell, for a script without a `#!` line.
    /// Its second entry is the path that was found.
    shell_argv: [*:null]?[*:0]const u8,
    env: [*:null]const ?[*:0]const u8,
    /// Where the program may be, in order. Relative ones are below `cwd`.
    paths: []const [:0]const u8,
};

pub fn start(arena: std.mem.Allocator, options: Options) error{OutOfMemory}!Started {
    std.debug.assert(options.argv.len > 0);
    const image = try prepare(arena, options);
    if (image.paths.len == 0) return .{ .failed = .NOENT };
    return if (comptime builtin.os.tag == .macos) spawn(options, image) else fork(options, image);
}

fn prepare(arena: std.mem.Allocator, options: Options) error{OutOfMemory}!Image {
    const argv = try arena.allocSentinel(?[*:0]const u8, options.argv.len, null);
    for (options.argv, argv) |argument, *slot| slot.* = argument;
    const shell_argv = try arena.allocSentinel(?[*:0]const u8, options.argv.len + 1, null);
    shell_argv[0] = "/bin/sh";
    shell_argv[1] = null;
    for (options.argv[1..], shell_argv[2..]) |argument, *slot| slot.* = argument;

    var env: [*:null]const ?[*:0]const u8 = @ptrCast(c.environ);
    if (options.env) |pairs| {
        const own = try arena.allocSentinel(?[*:0]const u8, pairs.len, null);
        for (pairs, own) |pair, *slot| slot.* = pair;
        env = own.ptr;
    }
    return .{ .argv = argv.ptr, .shell_argv = shell_argv.ptr, .env = env, .paths = try candidates(arena, std.mem.span(options.argv[0]), env) };
}

fn pathOf(env: [*:null]const ?[*:0]const u8) []const u8 {
    var at: usize = 0;
    while (env[at]) |pair| : (at += 1) {
        const text = std.mem.span(pair);
        if (std.mem.startsWith(u8, text, "PATH=")) return text["PATH=".len..];
    }
    return default_path;
}

/// The places `execvp` would try for a program, in the child's PATH.
fn candidates(arena: std.mem.Allocator, program: [:0]const u8, env: [*:null]const ?[*:0]const u8) error{OutOfMemory}![]const [:0]const u8 {
    if (program.len == 0) return &.{};
    if (std.mem.indexOfScalar(u8, program, '/') != null) return try arena.dupe([:0]const u8, &.{program});
    var list: std.ArrayListUnmanaged([:0]const u8) = .empty;
    var directories = std.mem.splitScalar(u8, pathOf(env), ':');
    while (directories.next()) |directory| {
        const path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ if (directory.len == 0) "." else directory, program }, 0);
        // One that is not there needs no child to find that out.
        if (path[0] == '/' and c.access(path, c.F_OK) != 0) switch (std.posix.errno(-1)) {
            .NOENT, .NOTDIR => continue,
            else => {},
        };
        try list.append(arena, path);
    }
    return list.items;
}

/// Run each candidate with `run` until one starts, and say why if none does.
fn firstThatRuns(image: Image, context: anytype, comptime run: fn (@TypeOf(context), [*:0]const u8, [*:null]const ?[*:0]const u8) c.E) c.E {
    var failure: c.E = .NOENT;
    for (image.paths) |path| {
        var result = run(context, path.ptr, image.argv);
        if (result == .NOEXEC) {
            image.shell_argv[1] = path.ptr;
            result = run(context, "/bin/sh", image.shell_argv);
        }
        switch (result) {
            // Kept, unless a later directory has one that runs.
            .ACCES => failure = .ACCES,
            .NOENT, .NOTDIR => {},
            else => return result,
        }
    }
    return failure;
}

const Spawn = struct {
    pid: c.pid_t = -1,
    actions: *const c.posix_spawn_file_actions_t,
    attributes: *const c.posix_spawnattr_t,
    env: [*:null]const ?[*:0]const u8,

    fn run(self: *Spawn, path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c.E {
        while (true) {
            const result: c.E = @fromBackingInt(@intCast(c.posix_spawn(&self.pid, path, self.actions, self.attributes, @ptrCast(argv), @ptrCast(self.env))));
            if (result != .INTR) return result;
        }
    }
};

fn spawn(options: Options, image: Image) Started {
    if (options.cwd) |cwd| {
        // Or a missing directory would look like a missing program.
        var info: c.Stat = undefined;
        if (c.stat(cwd.ptr, &info) != 0) return .{ .failed = std.posix.errno(-1) };
        if (!c.S.ISDIR(info.mode)) return .{ .failed = .NOTDIR };
    }

    var attributes: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attributes) != 0) return .{ .failed = .NOMEM };
    defer _ = c.posix_spawnattr_destroy(&attributes);
    // Only what is asked for below reaches the child, whatever else is open.
    if (failureOf(c.posix_spawnattr_setflags(&attributes, .{ .SETSIGDEF = true, .CLOEXEC_DEFAULT = true, .SETSID = options.detached }))) |e| return .{ .failed = e };
    var signals: c.sigset_t = undefined;
    _ = c.sigemptyset(&signals);
    for (default_signals) |signal| _ = c.sigaddset(&signals, signal);
    if (failureOf(posix_spawnattr_setsigdefault(&attributes, &signals))) |e| return .{ .failed = e };

    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) return .{ .failed = .NOMEM };
    defer _ = c.posix_spawn_file_actions_destroy(&actions);
    for (options.stdio, 0..) |stdio, index| {
        const target: c_int = @intCast(index);
        if (failureOf(switch (stdio) {
            .inherit => keep(&actions, target),
            .ignore => c.posix_spawn_file_actions_addopen(&actions, target, "/dev/null", @bitCast(c.O{ .ACCMODE = if (index == 0) .RDONLY else .WRONLY }), 0),
            .fd => |fd| place(&actions, fd, target),
        })) |e| return .{ .failed = e };
    }
    for (options.extra_fds) |extra| {
        if (extra.target < 0 or extra.src < 0) continue;
        if (failureOf(place(&actions, extra.src, extra.target))) |e| return .{ .failed = e };
    }
    if (options.cwd) |cwd| if (failureOf(c.posix_spawn_file_actions_addchdir_np(&actions, cwd.ptr))) |e| return .{ .failed = e };

    var child: Spawn = .{ .actions = &actions, .attributes = &attributes, .env = image.env };
    const result = firstThatRuns(image, &child, Spawn.run);
    return if (result == .SUCCESS) .{ .pid = child.pid } else .{ .failed = result };
}

/// These return the error itself and leave `errno` alone.
fn failureOf(result: c_int) ?c.E {
    return if (result == 0) null else @fromBackingInt(@intCast(result));
}

/// Leave a descriptor open in the child, if it is open here.
fn keep(actions: *c.posix_spawn_file_actions_t, fd: c_int) c_int {
    if (c.fcntl(fd, c.F.GETFD) < 0) return 0;
    return c.posix_spawn_file_actions_addinherit_np(actions, fd);
}

fn place(actions: *c.posix_spawn_file_actions_t, from: c_int, to: c_int) c_int {
    return if (from == to) keep(actions, to) else c.posix_spawn_file_actions_adddup2(actions, from, to);
}

const Exec = struct {
    env: [*:null]const ?[*:0]const u8,

    fn run(self: Exec, path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c.E {
        return std.posix.errno(execve(path, argv, self.env));
    }
};

fn fork(options: Options, image: Image) Started {
    // Closed by a successful `exec`, or else it says why there was none.
    var report: [2]c_int = undefined;
    if (c.pipe(&report) != 0) return .{ .failed = std.posix.errno(-1) };
    for (report) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));

    const pid = c.fork();
    if (pid < 0) {
        const failure = std.posix.errno(-1);
        for (report) |fd| _ = c.close(fd);
        return .{ .failed = failure };
    }
    if (pid == 0) {
        var failure: i32 = @backingInt(becomeChild(options, image));
        _ = c.write(report[1], @ptrCast(&failure), @sizeOf(i32));
        c._exit(127);
    }

    _ = c.close(report[1]);
    var failure: i32 = 0;
    const bytes = std.mem.asBytes(&failure);
    var got: usize = 0;
    while (got < bytes.len) {
        const count = c.read(report[0], bytes[got..].ptr, bytes.len - got);
        if (count > 0) got += @intCast(count) else if (count == 0 or std.posix.errno(count) != .INTR) break;
    }
    _ = c.close(report[0]);
    if (got < bytes.len) return .{ .pid = pid };
    var status: c_int = 0;
    while (c.waitpid(pid, &status, 0) < 0 and std.posix.errno(-1) == .INTR) {}
    return .{ .failed = @fromBackingInt(@intCast(@as(@typeInfo(c.E).@"enum".tag_type, @intCast(failure)))) };
}

/// In the child: system calls only. Returns if the program could not be run.
fn becomeChild(options: Options, image: Image) c.E {
    if (options.detached) _ = c.setsid();
    const action: c.Sigaction = .{ .handler = .{ .handler = c.SIG.DFL }, .mask = std.mem.zeroes(c.sigset_t), .flags = 0 };
    for (default_signals) |signal| _ = c.sigaction(signal, &action, null);
    for (options.stdio, 0..) |stdio, index| {
        const target: c_int = @intCast(index);
        switch (stdio) {
            .inherit => _ = c.fcntl(target, c.F.SETFD, @as(c_int, 0)),
            .ignore => {
                const null_device = c.open("/dev/null", .{ .ACCMODE = if (index == 0) .RDONLY else .WRONLY }, @as(c_uint, 0));
                if (null_device < 0 or null_device == target) continue;
                _ = c.dup2(null_device, target);
                _ = c.close(null_device);
            },
            .fd => |fd| placeHere(fd, target),
        }
    }
    for (options.extra_fds) |extra| {
        if (extra.target >= 0 and extra.src >= 0) placeHere(extra.src, extra.target);
    }
    if (options.cwd) |cwd| if (c.chdir(cwd.ptr) != 0) return std.posix.errno(-1);
    return firstThatRuns(image, Exec{ .env = image.env }, Exec.run);
}

fn placeHere(from: c_int, to: c_int) void {
    if (from == to) _ = c.fcntl(to, c.F.SETFD, @as(c_int, 0)) else _ = c.dup2(from, to);
}

const testing = std.testing;

const Output = struct { text: [512]u8 = undefined, len: usize = 0, status: c_int = 0 };

fn outputOf(arena: std.mem.Allocator, options: Options) !Output {
    var pipe: [2]c_int = undefined;
    try testing.expectEqual(0, c.pipe(&pipe));
    for (pipe) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    var all = options;
    all.stdio = .{ .ignore, .{ .fd = pipe[1] }, .ignore };
    const started = try start(arena, all);
    _ = c.close(pipe[1]);
    defer _ = c.close(pipe[0]);
    var output: Output = .{};
    while (true) {
        const count = c.read(pipe[0], output.text[output.len..].ptr, output.text.len - output.len);
        if (count <= 0) break;
        output.len += @intCast(count);
    }
    _ = c.waitpid(started.pid, &output.status, 0);
    return output;
}

test "a child gets its arguments, environment, directory and descriptors" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const script = "echo \"$1 $NAME $(pwd -P)\"; read line <&7; echo \"$line\"; [ -t 0 ] || cat; (echo x >&9) 2>/dev/null || echo closed";
    var extra: [2]c_int = undefined;
    try testing.expectEqual(0, c.pipe(&extra));
    defer _ = c.close(extra[0]);
    _ = c.write(extra[1], "from seven\n", 11);
    _ = c.close(extra[1]);
    const output = try outputOf(arena, .{
        .argv = &.{ "sh", "-c", script, "sh", "one" },
        .env = &.{ "NAME=two", "PATH=/nowhere:/bin" },
        .cwd = "/usr/bin",
        .extra_fds = &.{.{ .target = 7, .src = extra[0] }},
    });
    try testing.expectEqualStrings("one two /usr/bin\nfrom seven\nclosed\n", output.text[0..output.len]);
    try testing.expectEqual(0, output.status);

    const inherited = try outputOf(arena, .{ .argv = &.{ "sh", "-c", "echo ${HOME:+home}" } });
    try testing.expectEqualStrings("home\n", inherited.text[0..inherited.len]);
}

test "a program is found as execvp finds it" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "refused");
    try tmp.dir.createDirPath(io, "bin");
    // No `#!` line, so the shell runs it.
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/tool", .data = "echo \"plain $0 $1\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "refused/tool", .data = "echo refused\n" });
    const tool = try std.fmt.allocPrintSentinel(arena, "{s}/bin/tool", .{dir}, 0);
    try testing.expectEqual(0, c.chmod(tool, 0o755));
    const cwd = try arena.dupeSentinel(u8, dir, 0);

    // One that may not be run does not hide the next.
    const path = try std.fmt.allocPrintSentinel(arena, "PATH={s}/refused:{s}/bin", .{ dir, dir }, 0);
    const found = try outputOf(arena, .{ .argv = &.{ "tool", "a b" }, .env = &.{path} });
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "plain {s} a b\n", .{tool}), found.text[0..found.len]);

    // Relative to the directory the child runs in.
    const relative = try outputOf(arena, .{ .argv = &.{ "./bin/tool", "c" }, .cwd = cwd });
    try testing.expectEqualStrings("plain ./bin/tool c\n", relative.text[0..relative.len]);
    const in_path = try outputOf(arena, .{ .argv = &.{ "tool", "d" }, .env = &.{"PATH=bin"}, .cwd = cwd });
    try testing.expectEqualStrings("plain bin/tool d\n", in_path.text[0..in_path.len]);

    const only_refused = try std.fmt.allocPrintSentinel(arena, "PATH={s}/refused", .{dir}, 0);
    try testing.expectEqual(Started{ .failed = .ACCES }, try start(arena, .{ .argv = &.{"tool"}, .env = &.{only_refused} }));
    try testing.expectEqual(Started{ .failed = .NOENT }, try start(arena, .{ .argv = &.{"no-such-program"} }));
    try testing.expectEqual(Started{ .failed = .NOENT }, try start(arena, .{ .argv = &.{"/no/such/program"} }));
    try testing.expectEqual(Started{ .failed = .NOENT }, try start(arena, .{ .argv = &.{""} }));
    try testing.expectEqual(Started{ .failed = .NOENT }, try start(arena, .{ .argv = &.{"sh"}, .cwd = "/no/such/directory" }));
    try testing.expectEqual(Started{ .failed = .NOTDIR }, try start(arena, .{ .argv = &.{"sh"}, .cwd = tool }));
}

test "a detached child leads a session of its own" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    for ([_]bool{ true, false }) |detached| {
        const output = try outputOf(state.allocator(), .{ .argv = &.{ "sh", "-c", "[ $(ps -o pgid= -p $$) = $$ ] && echo leads || echo follows" }, .detached = detached });
        try testing.expectEqualStrings(if (detached) "leads\n" else "follows\n", output.text[0..output.len]);
    }
}
