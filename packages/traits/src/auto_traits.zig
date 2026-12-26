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
    var visited = VisitedStack{};
    return checkTrait(.Send, type_name, structs, null, &visited, 0);
}

pub fn isSync(type_name: []const u8, structs: ?*const std.StringHashMap(*const ast.StructDecl)) bool {
    var visited = VisitedStack{};
    return checkTrait(.Sync, type_name, structs, null, &visited, 0);
}

pub fn isSendWithEnums(
    type_name: []const u8,
    structs: ?*const std.StringHashMap(*const ast.StructDecl),
    enums: ?*const std.StringHashMap(*const ast.EnumDecl),
) bool {
    var visited = VisitedStack{};
    return checkTrait(.Send, type_name, structs, enums, &visited, 0);
}

pub fn isSyncWithEnums(
    type_name: []const u8,
    structs: ?*const std.StringHashMap(*const ast.StructDecl),
    enums: ?*const std.StringHashMap(*const ast.EnumDecl),
) bool {
    var visited = VisitedStack{};
    return checkTrait(.Sync, type_name, structs, enums, &visited, 0);
}

const VisitedEntry = struct {
    trait_kind: AutoTrait,
    name: []const u8,
};

const VisitedStack = struct {
    entries: [64]VisitedEntry = undefined,
    len: usize = 0,

    fn contains(self: *const VisitedStack, trait_kind: AutoTrait, name: []const u8) bool {
        for (self.entries[0..self.len]) |e| {
            if (e.trait_kind == trait_kind and std.mem.eql(u8, e.name, name)) return true;
        }
        return false;
    }

    fn push(self: *VisitedStack, trait_kind: AutoTrait, name: []const u8) bool {
        if (self.len >= self.entries.len) return false;
        self.entries[self.len] = .{ .trait_kind = trait_kind, .name = name };
        self.len += 1;
        return true;
    }

    fn pop(self: *VisitedStack) void {
        if (self.len > 0) self.len -= 1;
    }
};

fn substituteTypeParamNames(
    field_type: []const u8,
    type_params: []const ast.GenericParam,
    arg_list: []const []const u8,
    buf: []u8,
) ?[]const u8 {
    // Token-aware substitution: replace identifier tokens matching any type param
    // (including inside nested `Cell<T>`, `&T`, `Vec<T>`, tuples, etc.).
    // Returns `null` on buffer truncation so callers fail closed instead of
    // checking unsubstituted text.
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < field_type.len) {
        const c = field_type[i];
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = i;
            while (i < field_type.len and (std.ascii.isAlphanumeric(field_type[i]) or field_type[i] == '_')) : (i += 1) {}
            const ident = field_type[start..i];
            var replacement = ident;
            for (type_params, 0..) |tp, idx| {
                if (idx < arg_list.len and std.mem.eql(u8, ident, tp.name)) {
                    replacement = arg_list[idx];
                    break;
                }
            }
            if (out_len + replacement.len > buf.len) return null;
            @memcpy(buf[out_len .. out_len + replacement.len], replacement);
            out_len += replacement.len;
        } else {
            if (out_len + 1 > buf.len) return null;
            buf[out_len] = c;
            out_len += 1;
            i += 1;
        }
    }
    return buf[0..out_len];
}

fn substituteInferredEnumParams(
    payload_type: []const u8,
    arg_list: []const []const u8,
    structs: ?*const std.StringHashMap(*const ast.StructDecl),
    enums: ?*const std.StringHashMap(*const ast.EnumDecl),
    buf: []u8,
) ?[]const u8 {
    // `EnumDecl` does not yet carry an explicit `type_params` slice; map distinct
    // single-letter uppercase type parameter identifiers (e.g. `T`, `U`, `E`) in order
    // to concrete `arg_list` entries so generic enum payloads like `Cell<T>` resolve properly.
    var seen: [16][]const u8 = undefined;
    var seen_len: usize = 0;
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < payload_type.len) {
        const c = payload_type[i];
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = i;
            while (i < payload_type.len and (std.ascii.isAlphanumeric(payload_type[i]) or payload_type[i] == '_')) : (i += 1) {}
            const ident = payload_type[start..i];
            var replacement = ident;
            const is_known_type = isBuiltinSendSyncPrimitive(ident) or
                isKnownSafeGenericContainer(ident) or
                (structs != null and structs.?.contains(ident)) or
                (enums != null and enums.?.contains(ident));
            if (!is_known_type and ident.len == 1 and std.ascii.isUpper(ident[0])) {
                var idx: ?usize = null;
                for (seen[0..seen_len], 0..) |s, si| {
                    if (std.mem.eql(u8, s, ident)) {
                        idx = si;
                        break;
                    }
                }
                if (idx == null) {
                    if (seen_len >= seen.len) return null;
                    seen[seen_len] = ident;
                    idx = seen_len;
                    seen_len += 1;
                }
                if (idx.? >= arg_list.len) return null;
                replacement = arg_list[idx.?];
            }
            if (out_len + replacement.len > buf.len) return null;
            @memcpy(buf[out_len .. out_len + replacement.len], replacement);
            out_len += replacement.len;
        } else {
            if (out_len + 1 > buf.len) return null;
            buf[out_len] = c;
            out_len += 1;
            i += 1;
        }
    }
    return buf[0..out_len];
}

fn isAtomicPrimitive(name: []const u8) bool {
    const t = std.mem.trim(u8, name, " \t\r\n");
    return std.mem.eql(u8, t, "bool") or
        std.mem.eql(u8, t, "i8") or std.mem.eql(u8, t, "i16") or std.mem.eql(u8, t, "i32") or std.mem.eql(u8, t, "i64") or std.mem.eql(u8, t, "isize") or std.mem.eql(u8, t, "int") or
        std.mem.eql(u8, t, "u8") or std.mem.eql(u8, t, "u16") or std.mem.eql(u8, t, "u32") or std.mem.eql(u8, t, "u64") or std.mem.eql(u8, t, "usize") or std.mem.eql(u8, t, "uint");
}

fn isBuiltinSendSyncPrimitive(t: []const u8) bool {
    return isAtomicPrimitive(t) or
        std.mem.eql(u8, t, "i128") or std.mem.eql(u8, t, "u128") or
        std.mem.eql(u8, t, "f32") or std.mem.eql(u8, t, "f64") or std.mem.eql(u8, t, "float") or
        std.mem.eql(u8, t, "str") or std.mem.eql(u8, t, "string") or std.mem.eql(u8, t, "String") or
        std.mem.eql(u8, t, "char") or std.mem.eql(u8, t, "void") or std.mem.eql(u8, t, "never") or
        std.mem.eql(u8, t, "()");
}

fn isKnownSafeGenericContainer(base: []const u8) bool {
    return std.mem.eql(u8, base, "Vec") or
        std.mem.eql(u8, base, "Option") or
        std.mem.eql(u8, base, "Result") or
        std.mem.eql(u8, base, "HashMap") or
        std.mem.eql(u8, base, "Map") or
        std.mem.eql(u8, base, "HashSet") or
        std.mem.eql(u8, base, "Set") or
        std.mem.eql(u8, base, "Box") or
        std.mem.eql(u8, base, "List") or
        std.mem.eql(u8, base, "Slice") or
        std.mem.eql(u8, base, "Deque") or
        std.mem.eql(u8, base, "Array") or
        std.mem.eql(u8, base, "Future") or
        std.mem.eql(u8, base, "Promise");
}

fn checkTrait(
    trait_kind: AutoTrait,
    raw_name: []const u8,
    structs: ?*const std.StringHashMap(*const ast.StructDecl),
    enums: ?*const std.StringHashMap(*const ast.EnumDecl),
    visited: *VisitedStack,
    depth: usize,
) bool {
    // Fail closed on excessive non-cyclic nesting depth or empty type arguments
    // (never unsoundly certify `Mutex<>`, `Arc<>`, or missing types as Send/Sync).
    if (depth > 32) return false;
    const t = std.mem.trim(u8, raw_name, " \t\r\n");
    if (t.len == 0) return false;

    // Raw pointers always opt out of both Send and Sync.
    if (t[0] == '*' or std.mem.startsWith(u8, t, "[*]") or std.mem.eql(u8, t, "RawPtr")) {
        return false;
    }

    // Mutable reference `&mut T`
    if (std.mem.startsWith(u8, t, "&mut ")) {
        const inner = std.mem.trim(u8, t[5..], " \t\r\n");
        return switch (trait_kind) {
            .Send => checkTrait(.Send, inner, structs, enums, visited, depth + 1),
            .Sync => checkTrait(.Sync, inner, structs, enums, visited, depth + 1),
        };
    }

    // Shared reference `&T`: `&T: Send` iff `T: Sync`; `&T: Sync` iff `T: Sync`.
    if (t[0] == '&') {
        const inner = std.mem.trim(u8, t[1..], " \t\r\n");
        return checkTrait(.Sync, inner, structs, enums, visited, depth + 1);
    }

    // Optional shorthand `?T`
    if (t[0] == '?') {
        return checkTrait(trait_kind, t[1..], structs, enums, visited, depth + 1);
    }

    // Slice `[]T`
    if (std.mem.startsWith(u8, t, "[]")) {
        return checkTrait(trait_kind, t[2..], structs, enums, visited, depth + 1);
    }

    // Fixed-size array `[N]T` or `[T]` / `[T; N]`
    if (t[0] == '[' and t[t.len - 1] == ']') {
        const inner = std.mem.trim(u8, t[1 .. t.len - 1], " \t\r\n");
        const elem = if (std.mem.indexOfScalar(u8, inner, ';')) |semi|
            inner[0..semi]
        else
            inner;
        return checkTrait(trait_kind, elem, structs, enums, visited, depth + 1);
    }
    if (t[0] == '[') {
        if (std.mem.indexOfScalar(u8, t, ']')) |close| {
            return checkTrait(trait_kind, t[close + 1 ..], structs, enums, visited, depth + 1);
        }
    }

    // Tuple `(A, B, ...)`
    if (t[0] == '(' and t[t.len - 1] == ')') {
        const inner = std.mem.trim(u8, t[1 .. t.len - 1], " \t\r\n");
        if (inner.len == 0) return true;
        var iter = TopLevelSplit.init(inner, ',');
        while (iter.next()) |elem| {
            if (!checkTrait(trait_kind, elem, structs, enums, visited, depth + 1)) return false;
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
                    .Send => checkTrait(.Send, args_raw, structs, enums, visited, depth + 1),
                    .Sync => false,
                };
            }
            // Atomic<T>: Send + Sync ONLY for scalar atomic primitives (not `Atomic<Rc<T>>` / `Atomic<*u8>`).
            if (std.mem.eql(u8, base, "Atomic")) {
                return isAtomicPrimitive(args_raw);
            }
            // Mutex<T>: Send if T: Send, Sync if T: Send.
            if (std.mem.eql(u8, base, "Mutex")) {
                return checkTrait(.Send, args_raw, structs, enums, visited, depth + 1);
            }
            // RwLock<T>: Send if T: Send, Sync if T: Send + Sync.
            if (std.mem.eql(u8, base, "RwLock")) {
                return switch (trait_kind) {
                    .Send => checkTrait(.Send, args_raw, structs, enums, visited, depth + 1),
                    .Sync => checkTrait(.Send, args_raw, structs, enums, visited, depth + 1) and
                        checkTrait(.Sync, args_raw, structs, enums, visited, depth + 1),
                };
            }
            // Arc<T>: Send + Sync iff T: Send + Sync.
            if (std.mem.eql(u8, base, "Arc")) {
                return checkTrait(.Send, args_raw, structs, enums, visited, depth + 1) and
                    checkTrait(.Sync, args_raw, structs, enums, visited, depth + 1);
            }
            // Single-consumer / non-Sync channel endpoints: Send if T: Send, always !Sync.
            if (std.mem.eql(u8, base, "Receiver") or std.mem.eql(u8, base, "Sender")) {
                return switch (trait_kind) {
                    .Send => checkTrait(.Send, args_raw, structs, enums, visited, depth + 1),
                    .Sync => false,
                };
            }
            // JoinHandle<T>, Channel<T>: Send + Sync iff T: Send.
            if (std.mem.eql(u8, base, "JoinHandle") or std.mem.eql(u8, base, "Channel")) {
                return checkTrait(.Send, args_raw, structs, enums, visited, depth + 1);
            }

            // User-defined generic struct: inspect actual struct fields (not just type arguments!)
            // so `UnsafeWrap<i32>` containing a `*u8` field is rejected.
            // Key visited cycle check on (trait_kind, full instantiated type `t`) so
            // `Send` coinduction never short-circuits `Sync` checks on `&Self`.
            if (structs) |map| {
                if (map.get(base)) |decl| {
                    if (visited.contains(trait_kind, t)) return true;
                    if (!visited.push(trait_kind, t)) return false;
                    defer visited.pop();

                    // Collect concrete type arguments for parameter substitution
                    var arg_list: [16][]const u8 = undefined;
                    var arg_count: usize = 0;
                    var a_it = TopLevelSplit.init(args_raw, ',');
                    while (a_it.next()) |arg| {
                        if (arg_count < arg_list.len) {
                            arg_list[arg_count] = arg;
                            arg_count += 1;
                        }
                    }

                    for (decl.fields) |field| {
                        var sub_buf: [512]u8 = undefined;
                        const resolved_field = substituteTypeParamNames(
                            field.type_name,
                            decl.type_params,
                            arg_list[0..arg_count],
                            &sub_buf,
                        ) orelse return false;
                        if (!checkTrait(trait_kind, resolved_field, structs, enums, visited, depth + 1)) return false;
                    }
                    return true;
                }
            }

            // User-defined generic enum: substitute type params into variant payload types.
            if (enums) |emap| {
                if (emap.get(base)) |edecl| {
                    if (visited.contains(trait_kind, t)) return true;
                    if (!visited.push(trait_kind, t)) return false;
                    defer visited.pop();

                    var arg_list: [16][]const u8 = undefined;
                    var arg_count: usize = 0;
                    var a_it = TopLevelSplit.init(args_raw, ',');
                    while (a_it.next()) |arg| {
                        if (arg_count < arg_list.len) {
                            arg_list[arg_count] = arg;
                            arg_count += 1;
                        }
                    }

                    for (edecl.variants) |variant| {
                        if (variant.data_type) |payload_ty| {
                            var sub_buf: [512]u8 = undefined;
                            const resolved = substituteInferredEnumParams(
                                payload_ty,
                                arg_list[0..arg_count],
                                structs,
                                enums,
                                &sub_buf,
                            ) orelse return false;
                            if (!checkTrait(trait_kind, resolved, structs, enums, visited, depth + 1)) return false;
                        }
                    }
                    return true;
                }
            }

            // Known safe structural containers (Vec, Option, Result, HashMap, Box, etc.)
            if (isKnownSafeGenericContainer(base)) {
                if (args_raw.len == 0) return false;
                var iter = TopLevelSplit.init(args_raw, ',');
                var saw_arg = false;
                while (iter.next()) |arg| {
                    saw_arg = true;
                    if (!checkTrait(trait_kind, arg, structs, enums, visited, depth + 1)) return false;
                }
                return saw_arg;
            }

            // Unknown generic nominal type: fail closed so unverified generic wrappers aren't certified Send/Sync.
            return false;
        }
    }

    // Bare unparameterized wrappers fail closed since their inner `T` is unknown
    // (e.g. bare `Cell`/`RefCell`/`UnsafeCell`/`Sender`/`Receiver`/`Rc`/`Weak` could wrap `!Send`).
    if (std.mem.eql(u8, t, "Rc") or std.mem.eql(u8, t, "Weak") or
        std.mem.eql(u8, t, "Cell") or std.mem.eql(u8, t, "RefCell") or std.mem.eql(u8, t, "UnsafeCell") or
        std.mem.eql(u8, t, "Receiver") or std.mem.eql(u8, t, "Sender") or
        std.mem.eql(u8, t, "Mutex") or std.mem.eql(u8, t, "RwLock") or std.mem.eql(u8, t, "Arc"))
    {
        return false;
    }

    // Known Send + Sync primitives
    if (isBuiltinSendSyncPrimitive(t)) return true;

    // User-defined struct: derive structurally from all field types with (trait, name) cycle detection.
    if (structs) |map| {
        if (map.get(t)) |decl| {
            if (visited.contains(trait_kind, t)) return true;
            if (!visited.push(trait_kind, t)) return false;
            defer visited.pop();
            for (decl.fields) |field| {
                if (!checkTrait(trait_kind, field.type_name, structs, enums, visited, depth + 1)) return false;
            }
            return true;
        }
    }

    // User-defined enum: derive structurally from all variant payload types.
    if (enums) |emap| {
        if (emap.get(t)) |edecl| {
            if (visited.contains(trait_kind, t)) return true;
            if (!visited.push(trait_kind, t)) return false;
            defer visited.pop();
            for (edecl.variants) |variant| {
                if (variant.data_type) |payload_ty| {
                    if (!checkTrait(trait_kind, payload_ty, structs, enums, visited, depth + 1)) return false;
                }
            }
            return true;
        }
    }

    // Unknown nominal types fail closed (unless declared in `structs`/`enums`).
    return false;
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
