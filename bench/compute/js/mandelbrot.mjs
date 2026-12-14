// Benchmarks Game: mandelbrot (2D escape-time bitmap with FNV-1a checksum)
// Default N = 1600 (pass argv[2] to override).

const n = Number.parseInt(process.argv[2] ?? "1600", 10);
const inv = 2.0 / n;
let hash = 2166136261;

for (let y = 0; y < n; y++) {
  const ci = y * inv - 1.0;
  let byteAcc = 0;
  let bitNum = 0;
  for (let x = 0; x < n; x++) {
    const cr = x * inv - 1.5;
    let zr = 0;
    let zi = 0;
    let tr = 0;
    let ti = 0;
    let iter = 0;
    while (iter < 50 && tr + ti <= 4.0) {
      zi = 2.0 * zr * zi + ci;
      zr = tr - ti + cr;
      tr = zr * zr;
      ti = zi * zi;
      iter++;
    }
    byteAcc = (byteAcc << 1) | (tr + ti <= 4.0 ? 1 : 0);
    bitNum++;
    if (bitNum === 8) {
      hash ^= byteAcc;
      hash = Math.imul(hash, 16777619) >>> 0;
      byteAcc = 0;
      bitNum = 0;
    } else if (x === n - 1) {
      byteAcc <<= 8 - (n & 7);
      hash ^= byteAcc;
      hash = Math.imul(hash, 16777619) >>> 0;
      byteAcc = 0;
      bitNum = 0;
    }
  }
}

console.log(`${n} ${hash.toString(16).padStart(8, "0")}`);
