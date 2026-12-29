//! Public-C runtime surface for Home-executed repository tools.
//!
//! This module intentionally stays inside the small engine-independent leaf:
//! TypeScript parsing/emission belongs to Home, while JavaScript execution is
//! supplied at link time by zig-js or system JavaScriptCore.

const is_windows = @import("builtin").os.tag == .windows;

/// Windows runs scripts and packaged apps on its own Win32 host, which brings
/// its own console, process, fs, spawn, HTTP and event loop. The modules below
/// that need POSIX descriptors are left out of that build.
pub const win_host = if (is_windows) @import("tool_app_host_win.zig") else struct {};

pub const Engine = @import("engine.zig").Engine;
pub const console = if (is_windows) struct {} else @import("console.zig");
pub const process = if (is_windows) struct {} else @import("process.zig");
pub const tty = if (is_windows) struct {} else @import("tool_tty.zig");
pub const crypto = @import("tool_crypto.zig");
pub const bun_hash = @import("tool_bun_hash.zig");
pub const source_map = @import("tool_source_map.zig");
pub const buffer_native = if (is_windows) struct {} else @import("tool_buffer_native.zig");
pub const tls_native = if (is_windows) struct {} else @import("tool_tls_native.zig");
pub const gzip = @import("tool_gzip.zig");
pub const performance = if (is_windows) struct {} else @import("tool_performance.zig");
pub const timers = if (is_windows) struct {} else @import("tool_timers.zig");
pub const async_context = if (is_windows) struct {} else @import("tool_async_context.zig");
pub const os = if (is_windows) struct {} else @import("tool_os.zig");
pub const dns = if (is_windows) struct {} else @import("tool_dns.zig");
pub const sockets = if (is_windows) struct {} else @import("tool_sockets.zig");
pub const tls = if (is_windows) struct {} else @import("tool_tls_engine.zig");
pub const vm = if (is_windows) struct {} else @import("tool_vm.zig");
pub const inspector = if (is_windows) struct {} else @import("tool_inspector.zig");
pub const glob = @import("tool_glob.zig");
pub const markdown = @import("tool_markdown.zig");
pub const fs = if (is_windows) struct {} else @import("tool_fs.zig");
pub const util_types = @import("tool_util_types.zig");
pub const spawn = if (is_windows) struct {} else @import("tool_spawn.zig");
pub const sqlite = @import("tool_sqlite.zig");
pub const sqlite_js_source = @import("minified_js").tool_sqlite;
pub const host = if (is_windows) struct {} else @import("tool_host.zig");
pub const app_host = if (is_windows) struct {} else @import("tool_app_host.zig");
pub const builtins = if (is_windows) struct {} else @import("tool_builtins.zig");
pub const ffi = if (is_windows) struct {} else @import("tool_ffi.zig");
pub const yaml = @import("tool_yaml.zig");
pub const modules = @import("tool_modules.zig");
pub const rejections = @import("tool_rejections.zig");
pub const evaluate = @import("evaluate.zig");
pub const extern_fns = @import("extern_fns.zig");
pub const opaques = @import("opaques.zig");
