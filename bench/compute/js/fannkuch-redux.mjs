// Benchmarks Game: fannkuch-redux
// Default N = 10 (pass argv[2] to override).

function fannkuch(n) {
  const perm = new Int32Array(n);
  const perm1 = new Int32Array(n);
  const count = new Int32Array(n);
  for (let i = 0; i < n; i++) perm1[i] = i;

  let maxFlipsCount = 0;
  let permCount = 0;
  let checksum = 0;
  let r = n;

  while (true) {
    while (r !== 1) {
      count[r - 1] = r;
      r--;
    }
    for (let i = 0; i < n; i++) perm[i] = perm1[i];

    let flipsCount = 0;
    let k = perm[0];
    while (k !== 0) {
      const k2 = (k + 1) >> 1;
      for (let i = 0; i < k2; i++) {
        const tmp = perm[i];
        perm[i] = perm[k - i];
        perm[k - i] = tmp;
      }
      flipsCount++;
      k = perm[0];
    }

    if (flipsCount > maxFlipsCount) maxFlipsCount = flipsCount;
    checksum += permCount % 2 === 0 ? flipsCount : -flipsCount;

    while (true) {
      if (r === n) return [checksum, maxFlipsCount];
      const perm0 = perm1[0];
      let i = 0;
      while (i < r) {
        const j = i + 1;
        perm1[i] = perm1[j];
        i = j;
      }
      perm1[r] = perm0;
      count[r]--;
      if (count[r] > 0) break;
      r++;
    }
    permCount++;
  }
}

const n = Number.parseInt(process.argv[2] ?? "10", 10);
const [checksum, maxFlips] = fannkuch(n);
console.log(`${checksum} ${maxFlips}`);
