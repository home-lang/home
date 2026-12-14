// Benchmarks Game: n-body simulation (5 planets, symplectic Euler integration)
// Default N = 500_000 steps (pass argv[2] to override).

const PI = 3.141592653589793;
const SOLAR_MASS = 4 * PI * PI;
const DAYS_PER_YEAR = 365.24;

function createBodies() {
  return [
    { x: 0, y: 0, z: 0, vx: 0, vy: 0, vz: 0, mass: SOLAR_MASS },
    {
      x: 4.8414314424647209,
      y: -1.16032004402742839,
      z: -1.03622044471123109e-1,
      vx: 1.66007664274403694e-3 * DAYS_PER_YEAR,
      vy: 7.69901118419740425e-3 * DAYS_PER_YEAR,
      vz: -6.90460016972063023e-5 * DAYS_PER_YEAR,
      mass: 9.54791938424326609e-4 * SOLAR_MASS,
    },
    {
      x: 8.34336671824457987,
      y: 4.12479856412430479,
      z: -4.03523417114321381e-1,
      vx: -2.76742510726862411e-3 * DAYS_PER_YEAR,
      vy: 4.99852801234917238e-3 * DAYS_PER_YEAR,
      vz: 2.30417297573763929e-5 * DAYS_PER_YEAR,
      mass: 2.85885980666130812e-4 * SOLAR_MASS,
    },
    {
      x: 1.2894369562139131e1,
      y: -1.51111514016986312e1,
      z: -2.23307578892655734e-1,
      vx: 2.96460137564761618e-3 * DAYS_PER_YEAR,
      vy: 2.3784717395948095e-3 * DAYS_PER_YEAR,
      vz: -2.96589568540237556e-5 * DAYS_PER_YEAR,
      mass: 4.36624404335156298e-5 * SOLAR_MASS,
    },
    {
      x: 1.53796971148509165e1,
      y: -2.59193146099879641e1,
      z: 1.79258772950371181e-1,
      vx: 2.68067772490389322e-3 * DAYS_PER_YEAR,
      vy: 1.62824170038242295e-3 * DAYS_PER_YEAR,
      vz: -9.5159225451971587e-5 * DAYS_PER_YEAR,
      mass: 5.15138902046611451e-5 * SOLAR_MASS,
    },
  ];
}

function offsetMomentum(bodies) {
  let px = 0;
  let py = 0;
  let pz = 0;
  for (let i = 0; i < bodies.length; i++) {
    const b = bodies[i];
    px += b.vx * b.mass;
    py += b.vy * b.mass;
    pz += b.vz * b.mass;
  }
  bodies[0].vx = -px / SOLAR_MASS;
  bodies[0].vy = -py / SOLAR_MASS;
  bodies[0].vz = -pz / SOLAR_MASS;
}

function advance(bodies, dt) {
  const len = bodies.length;
  for (let i = 0; i < len; i++) {
    const bi = bodies[i];
    for (let j = i + 1; j < len; j++) {
      const bj = bodies[j];
      const dx = bi.x - bj.x;
      const dy = bi.y - bj.y;
      const dz = bi.z - bj.z;
      const d2 = dx * dx + dy * dy + dz * dz;
      const mag = dt / (d2 * Math.sqrt(d2));
      const mi = bj.mass * mag;
      const mj = bi.mass * mag;
      bi.vx -= dx * mi;
      bi.vy -= dy * mi;
      bi.vz -= dz * mi;
      bj.vx += dx * mj;
      bj.vy += dy * mj;
      bj.vz += dz * mj;
    }
  }
  for (let i = 0; i < len; i++) {
    const b = bodies[i];
    b.x += dt * b.vx;
    b.y += dt * b.vy;
    b.z += dt * b.vz;
  }
}

function energy(bodies) {
  let e = 0;
  const len = bodies.length;
  for (let i = 0; i < len; i++) {
    const bi = bodies[i];
    e += 0.5 * bi.mass * (bi.vx * bi.vx + bi.vy * bi.vy + bi.vz * bi.vz);
    for (let j = i + 1; j < len; j++) {
      const bj = bodies[j];
      const dx = bi.x - bj.x;
      const dy = bi.y - bj.y;
      const dz = bi.z - bj.z;
      e -= (bi.mass * bj.mass) / Math.sqrt(dx * dx + dy * dy + dz * dz);
    }
  }
  return e;
}

const n = Number.parseInt(process.argv[2] ?? "500000", 10);
const bodies = createBodies();
offsetMomentum(bodies);
const e0 = energy(bodies);
for (let i = 0; i < n; i++) advance(bodies, 0.01);
const e1 = energy(bodies);
console.log(`${e0.toFixed(9)} ${e1.toFixed(9)}`);
