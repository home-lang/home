#!/usr/bin/env bash

# Benchmark Home vs Zig
# Compares compilation time and runtime performance

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
ZIG="${ZIG:-$PROJECT_ROOT/pantry/.bin/zig}"

echo "🏃 Home vs Zig Benchmark Suite"
echo "================================"
echo ""

# Colors
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Create benchmark programs
mkdir -p "$SCRIPT_DIR/programs"

# 1. Hello World
cat > "$SCRIPT_DIR/programs/hello.home" << 'EOF'
fn main() {
    print("Hello, World!")
}
EOF

cat > "$SCRIPT_DIR/programs/hello.zig" << 'EOF'
const std = @import("std");
pub fn main() void {
    std.debug.print("Hello, World!\n", .{});
}
EOF

# 2. Fibonacci (recursive)
cat > "$SCRIPT_DIR/programs/fib_recursive.home" << 'EOF'
fn fib(n: int) -> int {
    if n <= 1 {
        return n
    }
    return fib(n - 1) + fib(n - 2)
}

fn main() {
    let result = fib(30)
    print(result)
}
EOF

cat > "$SCRIPT_DIR/programs/fib_recursive.zig" << 'EOF'
const std = @import("std");

fn fib(n: i64) i64 {
    if (n <= 1) return n;
    return fib(n - 1) + fib(n - 2);
}

pub fn main() void {
    const result = fib(30);
    std.debug.print("{d}\n", .{result});
}
EOF

# 3. Fibonacci (iterative)
cat > "$SCRIPT_DIR/programs/fib_iterative.home" << 'EOF'
fn fib(n: int) -> int {
    if n <= 1 {
        return n
    }

    let mut a = 0
    let mut b = 1
    let mut i = 2

    while i <= n {
        let tmp = a + b
        a = b
        b = tmp
        i = i + 1
    }

    return b
}

fn main() {
    let result = fib(10000)
    print(result)
}
EOF

cat > "$SCRIPT_DIR/programs/fib_iterative.zig" << 'EOF'
const std = @import("std");

fn fib(n: i64) i64 {
    if (n <= 1) return n;

    var a: i64 = 0;
    var b: i64 = 1;
    var i: i64 = 2;

    while (i <= n) : (i += 1) {
        const tmp = a + b;
        a = b;
        b = tmp;
    }

    return b;
}

pub fn main() void {
    const result = fib(10000);
    std.debug.print("{d}\n", .{result});
}
EOF

# 4. String manipulation
cat > "$SCRIPT_DIR/programs/strings.home" << 'EOF'
fn main() {
    let s1 = "Hello"
    let s2 = "World"
    print(s1)
    print(s2)
}
EOF

cat > "$SCRIPT_DIR/programs/strings.zig" << 'EOF'
const std = @import("std");

pub fn main() void {
    const s1 = "Hello";
    const s2 = "World";
    std.debug.print("{s}\n", .{s1});
    std.debug.print("{s}\n", .{s2});
}
EOF

# 5. Array operations
cat > "$SCRIPT_DIR/programs/arrays.home" << 'EOF'
fn sum(arr: [5]int) -> int {
    let mut total = 0
    let mut i = 0
    while i < 5 {
        total = total + arr[i]
        i = i + 1
    }
    return total
}

fn main() {
    let numbers = [1, 2, 3, 4, 5]
    let result = sum(numbers)
    print(result)
}
EOF

cat > "$SCRIPT_DIR/programs/arrays.zig" << 'EOF'
const std = @import("std");

fn sum(arr: [5]i64) i64 {
    var total: i64 = 0;
    for (arr) |n| {
        total += n;
    }
    return total;
}

pub fn main() void {
    const numbers = [_]i64{1, 2, 3, 4, 5};
    const result = sum(numbers);
    std.debug.print("{d}\n", .{result});
}
EOF

echo "📝 Benchmark Programs Created"
echo ""

# Compilation Time Benchmarks
echo "${BLUE}═══════════════════════════════════════${NC}"
echo "${BLUE}  Compilation Time Benchmarks${NC}"
echo "${BLUE}═══════════════════════════════════════${NC}"
echo ""

PROGRAMS=("hello" "fib_recursive" "fib_iterative" "strings" "arrays")

echo "| Program | Home (ms) | Zig (ms) | Speedup |"
echo "|---------|----------|----------|---------|"

HOME_BIN="${HOME_BIN:-$PROJECT_ROOT/zig-out/bin/home}"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

for prog in "${PROGRAMS[@]}"; do
    # Home compilation time
    if [ -x "$HOME_BIN" ] && hyperfine --warmup 3 --runs 10 \
        "$HOME_BIN build $SCRIPT_DIR/programs/${prog}.home -o $WORK_DIR/home_${prog}" \
        --style none --export-json "$WORK_DIR/home_bench.json" >/dev/null 2>&1; then
        HOME_TIME=$(jq -r '.results[0].mean * 1000' "$WORK_DIR/home_bench.json")
    else
        HOME_TIME="N/A"
    fi

    # Zig compilation time
    if [ -x "$ZIG" ] && hyperfine --warmup 3 --runs 10 \
        "$ZIG build-exe $SCRIPT_DIR/programs/${prog}.zig -femit-bin=$WORK_DIR/zig_${prog} -O ReleaseFast" \
        --style none --export-json "$WORK_DIR/zig_bench.json" >/dev/null 2>&1; then
        ZIG_TIME=$(jq -r '.results[0].mean * 1000' "$WORK_DIR/zig_bench.json")
    else
        ZIG_TIME="N/A"
    fi

    if [ "$HOME_TIME" != "N/A" ] && [ "$ZIG_TIME" != "N/A" ]; then
        SPEEDUP=$(echo "scale=2; $ZIG_TIME / $HOME_TIME" | bc)
        printf "| %-11s | %8.2f | %8.2f | %6.2fx |\n" "$prog" "$HOME_TIME" "$ZIG_TIME" "$SPEEDUP"
    else
        printf "| %-11s | %8s | %8s | %7s |\n" "$prog" "$HOME_TIME" "$ZIG_TIME" "N/A"
    fi
done

echo ""
echo "${BLUE}═══════════════════════════════════════${NC}"
echo "${BLUE}  Runtime Performance Benchmarks${NC}"
echo "${BLUE}═══════════════════════════════════════${NC}"
echo ""

echo "| Program | Home (µs) | Zig (µs) | Ratio |"
echo "|---------|----------|----------|-------|"

for prog in "${PROGRAMS[@]}"; do
    # Build first
    if [ -x "$HOME_BIN" ]; then
        "$HOME_BIN" build "$SCRIPT_DIR/programs/${prog}.home" -o "$WORK_DIR/home_${prog}" 2>/dev/null || true
    fi
    if [ -x "$ZIG" ]; then
        "$ZIG" build-exe "$SCRIPT_DIR/programs/${prog}.zig" -femit-bin="$WORK_DIR/zig_${prog}" -O ReleaseFast 2>/dev/null || true
    fi

    # Home runtime
    if [ -x "$WORK_DIR/home_${prog}" ] && hyperfine --warmup 5 --runs 20 \
        "$WORK_DIR/home_${prog}" \
        --style none --export-json "$WORK_DIR/home_runtime.json" >/dev/null 2>&1; then
        HOME_RUNTIME=$(jq -r '.results[0].mean * 1000000' "$WORK_DIR/home_runtime.json")
    else
        HOME_RUNTIME="N/A"
    fi

    # Zig runtime
    if [ -x "$WORK_DIR/zig_${prog}" ] && hyperfine --warmup 5 --runs 20 \
        "$WORK_DIR/zig_${prog}" \
        --style none --export-json "$WORK_DIR/zig_runtime.json" >/dev/null 2>&1; then
        ZIG_RUNTIME=$(jq -r '.results[0].mean * 1000000' "$WORK_DIR/zig_runtime.json")
    else
        ZIG_RUNTIME="N/A"
    fi

    if [ "$HOME_RUNTIME" != "N/A" ] && [ "$ZIG_RUNTIME" != "N/A" ]; then
        RATIO=$(echo "scale=2; $HOME_RUNTIME / $ZIG_RUNTIME" | bc)
        printf "| %-11s | %8.2f | %8.2f | %5.2fx |\n" "$prog" "$HOME_RUNTIME" "$ZIG_RUNTIME" "$RATIO"
    else
        printf "| %-11s | %8s | %8s | %5s |\n" "$prog" "$HOME_RUNTIME" "$ZIG_RUNTIME" "N/A"
    fi
done

echo ""
echo "${GREEN}✅ Benchmark Complete!${NC}"
echo ""
echo "${YELLOW}Note: Requires hyperfine and jq to be installed${NC}"
echo "${YELLOW}  Install with: brew install hyperfine jq (macOS)${NC}"
echo ""
