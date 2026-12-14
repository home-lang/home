// Benchmarks Game: spectral-norm (eigenvalue power iteration)
// Default N = 1000 (pass argv[2] to override).

function a(i, j) {
  return 1.0 / (((i + j) * (i + j + 1)) / 2 + i + 1);
}

function au(u, v) {
  const n = u.length;
  for (let i = 0; i < n; i++) {
    let t = 0;
    for (let j = 0; j < n; j++) t += a(i, j) * u[j];
    v[i] = t;
  }
}

function atu(u, v) {
  const n = u.length;
  for (let i = 0; i < n; i++) {
    let t = 0;
    for (let j = 0; j < n; j++) t += a(j, i) * u[j];
    v[i] = t;
  }
}

function atau(u, v, w) {
  au(u, w);
  atu(w, v);
}

const n = Number.parseInt(process.argv[2] ?? "1000", 10);
const u = new Float64Array(n).fill(1);
const v = new Float64Array(n);
const w = new Float64Array(n);

for (let i = 0; i < 10; i++) {
  atau(u, v, w);
  atau(v, u, w);
}

let vBv = 0;
let vv = 0;
for (let i = 0; i < n; i++) {
  vBv += u[i] * v[i];
  vv += v[i] * v[i];
}
console.log(Math.sqrt(vBv / vv).toFixed(9));
