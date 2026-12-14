// Sound-typed hot-loop module for hybrid AOT + JIT execution (#815).
// `sumSquares` and `fib` fit the AOT subset (HM9101 [AOT]);
// `formatDynamic` uses dynamic JS constructs and stays on the JIT (HM9102 [JIT]).

export function sumSquares(n: number): number {
  let acc: number = 0;
  for (let i: number = 1; i <= n; i++) {
    acc = acc + i * i;
  }
  return acc;
}

export function fib(n: number): number {
  if (n <= 1) {
    return n;
  }
  return fib(n - 1) + fib(n - 2);
}

export function mixHash(a: number, b: number): number {
  return a * 31 + b * 17 + 7;
}

export function formatDynamic(x: any): string {
  return eval("String(" + x + ")");
}
