//! Slim public-C runtime surface for standalone Home applications (`home-app`).
//!
//! Deliberately excludes Home's TypeScript compiler (`ts_driver`, `hir`,
//! `ts_checker`, `ts_emit`, `tool_modules`) so shipped desktop and CLI
//! binaries stay compact (~4.5–5 MB) while retaining full native OS I/O,
//! SQLite, HTTP/1.1, TLS 1.3 fetch, async subprocess pipes, crypto, and
//! compression capabilities across macOS, Linux, and Windows.

const builtin = @import("builtin");

pub const Engine = @import("engine.zig").Engine;
pub const crypto = @import("tool_crypto.zig");
pub const gzip = @import("tool_gzip.zig");
pub const glob = @import("tool_glob.zig");
pub const markdown = @import("tool_markdown.zig");
pub const sqlite = @import("tool_sqlite.zig");
pub const util_types = @import("tool_util_types.zig");
pub const yaml = @import("tool_yaml.zig");
pub const rejections = @import("tool_rejections.zig");
pub const evaluate = @import("evaluate.zig");
pub const extern_fns = @import("extern_fns.zig");
pub const opaques = @import("opaques.zig");

pub const sqlite_js_source = @import("minified_js").tool_sqlite;

pub const win_host = if (builtin.os.tag == .windows) @import("tool_app_host_win.zig") else struct {};

pub const console = if (builtin.os.tag != .windows) @import("console.zig") else struct {};
pub const process = if (builtin.os.tag != .windows) @import("process.zig") else struct {};
pub const tty = if (builtin.os.tag != .windows) @import("tool_tty.zig") else struct {};
pub const performance = if (builtin.os.tag != .windows) @import("tool_performance.zig") else struct {};
pub const timers = if (builtin.os.tag != .windows) @import("tool_timers.zig") else struct {};
pub const async_context = if (builtin.os.tag != .windows) @import("tool_async_context.zig") else struct {};
pub const os = if (builtin.os.tag != .windows) @import("tool_os.zig") else struct {};
pub const dns = if (builtin.os.tag != .windows) @import("tool_dns.zig") else struct {};
pub const vm = if (builtin.os.tag != .windows) @import("tool_vm.zig") else struct {};
pub const fs = if (builtin.os.tag != .windows) @import("tool_fs.zig") else struct {};
pub const spawn = if (builtin.os.tag != .windows) @import("tool_spawn.zig") else struct {};
pub const sockets = if (builtin.os.tag != .windows) @import("tool_sockets.zig") else struct {};
pub const host = if (builtin.os.tag != .windows) @import("tool_host.zig") else struct {};
pub const app_host = if (builtin.os.tag != .windows) @import("tool_app_host.zig") else struct {};
pub const builtins = if (builtin.os.tag != .windows) @import("tool_builtins.zig") else struct {};
