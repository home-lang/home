function fib(n: number): number {
  if (n <= 1) {
    return n;
  }
  return fib(n - 1) + fib(n - 2);
}

function fibIter(n: number): number {
  let a: number = 0;
  let b: number = 1;
  for (let i: number = 0; i < n; i++) {
    const next: number = a + b;
    a = b;
    b = next;
  }
  return a;
}

console.log(fib(25));
console.log(fibIter(40));
