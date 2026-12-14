export const PLAYGROUND_EXAMPLES = [
  {
    id: "hello",
    title: "Hello World",
    code: `// Compile & run Home directly in WebAssembly!
fn main() {
    let name = "Home"
    let year = 2026
    print("Hello, \${name}!")
    print("Running compiled wasm32-wasi in \${year}")
}
`,
  },
  {
    id: "fibonacci",
    title: "Recursive Fibonacci",
    code: `// Recursive Fibonacci compiled to native WebAssembly i64 instructions
fn fib(n: int) -> int {
    if n <= 1 {
        return n
    }
    return fib(n - 1) + fib(n - 2)
}

fn main() {
    for i in 0..=10 {
        print("fib(\${i}) = \${fib(i)}")
    }
}
`,
  },
  {
    id: "primes",
    title: "Prime Counter",
    code: `// Count prime numbers up to 100
fn is_prime(n: int) -> bool {
    if n < 2 {
        return false
    }
    let mut d = 2
    while d * d <= n {
        if n % d == 0 {
            return false
        }
        d = d + 1
    }
    return true
}

fn main() {
    let mut count = 0
    for n in 2..=100 {
        if is_prime(n) {
            count = count + 1
        }
    }
    print("Primes up to 100: \${count}")
}
`,
  },
  {
    id: "collatz",
    title: "Collatz Sequence",
    code: `// Collatz steps using while, if/else, and break
fn collatz_steps(start: int) -> int {
    let mut n = start
    let mut steps = 0
    while n > 1 {
        if n % 2 == 0 {
            n = n / 2
        } else {
            n = 3 * n + 1
        }
        steps = steps + 1
    }
    return steps
}

fn main() {
    print("collatz(27) = \${collatz_steps(27)} steps")
    print("collatz(871) = \${collatz_steps(871)} steps")
}
`,
  },
  {
    id: "factorial",
    title: "Factorial & Control Flow",
    code: `fn factorial(n: int) -> int {
    let mut acc = 1
    for i in 2..=n {
        acc = acc * i
    }
    return acc
}

fn main() {
    for n in 1..=12 {
        print("\${n}! = \${factorial(n)}")
    }
}
`,
  },
];
