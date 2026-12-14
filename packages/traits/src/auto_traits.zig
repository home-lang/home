const std = @import("std");
const ast = @import("ast");

/// Auto-derived thread-safety marker traits (`Send` and `Sync`).
///
/// Rules match standard structural data-race-freedom semantics:
/// - Primitives (`i8..i128`, `u8..u128`, `int`, `f32`, `f64`, `bool`, `str`, `void`, `never`): `Send + Sync`.
/// - Raw pointers (`*T`, `*const T`, `*mut T`, `*volatile T`, `[*]T`) and non-atomic `Rc<T>`: opt out (`!Send`, `!Sync`).
/// - Unsynchronized interior mutability (`Cell<T>`, `RefCell<T>`, `UnsafeCell<T>`): `Send` if `T: Send`, always `!Sync`.
/// - `Atomic<T>`: `Send + Sync`.
/// - `Mutex<T>`: `Send` if `T: Send`, `Sync` if `T: Send`.
/// - `RwLock<T>`: `Send` if `T: Send`, `Sync` if `T: Send + Sync`.
/// - `Arc<T>`: `Send + Sync` iff `T: Send + Sync` (so `Arc<Mutex<T>>` is `Send + Sync` when `T: Send`, while `Arc<RefCell<T>>` is `!Send + !Sync`).
/// - `&T`: `Send` iff `T: Sync`; `Sync` iff `T: Sync`.
/// - `&mut T`: `Send` iff `T: Send`; `Sync` iff `T: Sync`.
/// - Containers (`Vec<T>`, `Option<T>`, `Result<T, E>`, tuples, arrays) and user-defined structs:
///   derived structurally over all fields/elements.
pub const AutoTrait = enum {
    Send,
    Sync,
};

pub fn isSend(type_name: []const u8, structs: ?*const std.StringHashMap(*const ast.StructDecl)) bool {
    return checkTrait(.Send, type_name, structs, 0);
}

pub fn isSync(type_name: []const u8, structs: ?*const std.StringHashMap(*const ast.StructDecl)) bool {
    return checkTrait(.Sync, type_name, structs, 0);
}

fn checkTrait(
    trait_kind: AutoTrait,
    raw_name: []const u8,
    structs: ?*const std.StringHashMap(*const ast.StructDecl),
    depth: usize,
) bool {
    if (depth > 32) return true; // Guard recursive nominal structs
    const t = std.mem.trim(u8, raw_name, " \t\r\n");
    if (t.len == 0) return true;

    // Raw pointers always opt out of both Send and Sync.
    if (t[0] == '*' or std.mem.startsWith(u8, t, "[*]") or std.mem.eql(u8, t, "RawPtr")) {
        return false;
    }

    // Mutable reference `&mut T`
    if (std.mem.startsWith(u8, t, "&mut ")) {
        const inner = std.mem.trim(u8, t[5..], " \t\r\n");
        return switch (trait_kind) {
            .Send => checkTrait(.Send, inner, structs, depth + 1),
            .Sync => checkTrait(.Sync, inner, structs, depth + 1),
        };
    }

    // Shared reference `&T`: `&T: Send` iff `T: Sync`; `&T: Sync` iff `T: Sync`.
    if (t[0] == '&') {
        const inner = std.mem.trim(u8, t[1..], " \t\r\n");
        return checkTrait(.Sync, inner, structs, depth + 1);
    }

    // Optional shorthand `?T`
    if (t[0] == '?') {
        return checkTrait(trait_kind, t[1..], structs, depth + 1);
    }

    // Slice `[]T`
    if (std.mem.startsWith(u8, t, "[]")) {
        return checkTrait(trait_kind, t[2..], structs, depth + 1);
    }

    // Fixed-size array `[N]T` or `[T]` / `[T; N]`
    if (t[0] == '[' and t[t.len - 1] == ']') {
        const inner = std.mem.trim(u8, t[1 .. t.len - 1], " \t\r\n");
        const elem = if (std.mem.indexOfScalar(u8, inner, ';')) |semi|
            inner[0..semi]
        else
            inner;
        return checkTrait(trait_kind, elem, structs, depth + 1);
    }
    if (t[0] == '[') {
        if (std.mem.indexOfScalar(u8, t, ']')) |close| {
            return checkTrait(trait_kind, t[close + 1 ..], structs, depth + 1);
        }
    }

    // Tuple `(A, B, ...)`
    if (t[0] == '(' and t[t.len - 1] == ')') {
        const inner = std.mem.trim(u8, t[1 .. t.len - 1], " \t\r\n");
        if (inner.len == 0) return true;
        var iter = TopLevelSplit.init(inner, ',');
        while (iter.next()) |elem| {
            if (!checkTrait(trait_kind, elem, structs, depth + 1)) return false;
        }
        return true;
    }

    // Generic wrappers `Name<Args...>`
    if (std.mem.indexOfScalar(u8, t, '<')) |lt| {
        if (t[t.len - 1] == '>') {
            const base = std.mem.trim(u8, t[0..lt], " \t\r\n");
            const args_raw = std.mem.trim(u8, t[lt + 1 .. t.len - 1], " \t\r\n");

            // Non-atomic RC opts out of Send and Sync.
            if (std.mem.eql(u8, base, "Rc") or std.mem.eql(u8, base, "Weak")) {
                return false;
            }
            // Unsynchronized interior mutability: Send if T: Send, never Sync.
            if (std.mem.eql(u8, base, "Cell") or std.mem.eql(u8, base, "RefCell") or std.mem.eql(u8, base, "UnsafeCell")) {
                return switch (trait_kind) {
                    .Send => checkTrait(.Send, args_raw, structs, depth + 1),
                    .Sync => false,
                };
            }
            // Atomic<T>: always Send + Sync.
            if (std.mem.eql(u8, base, "Atomic")) {
                return true;
            }
            // Mutex<T>: Send if T: Send, Sync if T: Send.
            if (std.mem.eql(u8, base, "Mutex")) {
                return checkTrait(.Send, args_raw, structs, depth + 1);
            }
            // RwLock<T>: Send if T: Send, Sync if T: Send + Sync.
            if (std.mem.eql(u8, base, "RwLock")) {
                return switch (trait_kind) {
                    .Send => checkTrait(.Send, args_raw, structs, depth + 1),
                    .Sync => checkTrait(.Send, args_raw, structs, depth + 1) and
                        checkTrait(.Sync, args_raw, structs, depth + 1),
                };
            }
            // Arc<T>: Send + Sync iff T: Send + Sync.
            if (std.mem.eql(u8, base, "Arc")) {
                return checkTrait(.Send, args_raw, structs, depth + 1) and
                    checkTrait(.Sync, args_raw, structs, depth + 1);
            }
            // JoinHandle<T>, Sender<T>, Receiver<T>, Channel<T>
            if (std.mem.eql(u8, base, "JoinHandle") or
                std.mem.eql(u8, base, "Sender") or
                std.mem.eql(u8, base, "Receiver") or
                std.mem.eql(u8, base, "Channel"))
            {
                return checkTrait(.Send, args_raw, structs, depth + 1);
            }

            // Structural containers (Vec, Option, Result, HashMap, Map, Box, etc.)
            var iter = TopLevelSplit.init(args_raw, ',');
            while (iter.next()) |arg| {
                if (!checkTrait(trait_kind, arg, structs, depth + 1)) return false;
            }
            return true;
        }
    }

    // Known non-Send / non-Sync nominal names without type args
    if (std.mem.eql(u8, t, "Rc") or std.mem.eql(u8, t, "Weak")) return false;
    if (std.mem.eql(u8, t, "Cell") or std.mem.eql(u8, t, "RefCell") or std.mem.eql(u8, t, "UnsafeCell")) {
        return trait_kind == .Send;
    }

    // User-defined struct: derive structurally from all field types.
    if (structs) |map| {
        if (map.get(t)) |decl| {
            for (decl.fields) |field| {
                if (!checkTrait(trait_kind, field.type_name, structs, depth + 1)) return false;
            }
            return true;
        }
    }

    // Primitives and opaque nominal values default to Send + Sync.
    return true;
}

const TopLevelSplit = struct {
    src: []const u8,
    delim: u8,
    pos: usize = 0,

    fn init(src: []const u8, delim: u8) TopLevelSplit {
        return .{ .src = src, .delim = delim };
    }

    fn next(self: *TopLevelSplit) ?[]const u8 {
        if (self.pos > self.src.len) return null;
        if (self.pos == self.src.len) {
            self.pos += 1;
            return null;
        }
        const start = self.pos;
        var angle: usize = 0;
        var paren: usize = 0;
        var bracket: usize = 0;
        while (self.pos < self.src.len) : (self.pos += 1) {
            switch (self.src[self.pos]) {
                '<' => angle += 1,
                '>' => if (angle > 0) {
                    angle -= 1;
                },
                '(' => paren += 1,
                ')' => if (paren > 0) {
                    paren -= 1;
                },
                '[' => bracket += 1,
                ']' => if (bracket > 0) {
                    bracket -= 1;
                },
                else => |ch| {
                    if (ch == self.delim and angle == 0 and paren == 0 and bracket == 0) {
                        const part = std.mem.trim(u8, self.src[start..self.pos], " \t\r\n");
                        self.pos += 1;
                        return part;
                    }
                },
            }
        }
        const tail = std.mem.trim(u8, self.src[start..self.pos], " \t\r\n");
        self.pos = self.src.len + 1;
        return if (tail.len > 0) tail else null;
    }
};

test "auto_traits: Send/Sync structural derivation and opt-outs" {
    const T = std.testing;

    // Primitives are Send + Sync
    try T.expect(isSend("i64", null));
    try T.expect(isSync("i64", null));
    try T.expect(isSend("string", null));
    try T.expect(isSync("bool", null));

    // Raw pointers and Rc opt out
    try T.expect(!isSend("*u8", null));
    try T.expect(!isSync("*u8", null));
    try T.expect(!isSend("*mut i32", null));
    try T.expect(!isSend("Rc<i32>", null));
    try T.expect(!isSync("Rc<i32>", null));

    // RefCell is Send (if T: Send) but not Sync
    try T.expect(isSend("RefCell<i32>", null));
    try T.expect(!isSync("RefCell<i32>", null));

    // Arc<Mutex<T>> is Send + Sync when T: Send; Arc<RefCell<T>> is neither; Arc<Mutex<*u8>> is neither
    try T.expect(isSend("Arc<Mutex<i64>>", null));
    try T.expect(isSync("Arc<Mutex<i64>>", null));
    try T.expect(!isSend("Arc<RefCell<i64>>", null));
    try T.expect(!isSync("Arc<RefCell<i64>>", null));
    try T.expect(!isSend("Arc<Mutex<*u8>>", null));
    try T.expect(!isSend("Arc<Mutex<Rc<i32>>>", null));

    // Shared reference &T is Send iff T: Sync
    try T.expect(isSend("&i32", null));
    try T.expect(!isSend("&RefCell<i32>", null));
    try T.expect(!isSend("&Rc<i32>", null));
    try T.expect(isSend("&Atomic<u64>", null));
    try T.expect(isSend("&Mutex<i32>", null));

    // Containers derive structurally
    try T.expect(isSend("Vec<Arc<Mutex<i32>>>", null));
    try T.expect(!isSend("Vec<Rc<i32>>", null));
    try T.expect(!isSend("Option<*u8>", null));
    try T.expect(!isSend("(i32, *mut u8)", null));
}
