use std::env;

fn main() {
    let n: usize = env::args().nth(1).and_then(|s| s.parse().ok()).unwrap_or(1600);
    let inv = 2.0 / n as f64;
    let mut hash: u32 = 2166136261;

    for y in 0..n {
        let ci = y as f64 * inv - 1.0;
        let mut byte_acc: u32 = 0;
        let mut bit_num = 0;
        for x in 0..n {
            let cr = x as f64 * inv - 1.5;
            let (mut zr, mut zi, mut tr, mut ti) = (0.0, 0.0, 0.0, 0.0);
            let mut iter = 0;
            while iter < 50 && tr + ti <= 4.0 {
                zi = 2.0 * zr * zi + ci;
                zr = tr - ti + cr;
                tr = zr * zr;
                ti = zi * zi;
                iter += 1;
            }
            byte_acc = (byte_acc << 1) | if tr + ti <= 4.0 { 1 } else { 0 };
            bit_num += 1;
            if bit_num == 8 {
                hash ^= byte_acc;
                hash = hash.wrapping_mul(16777619);
                byte_acc = 0;
                bit_num = 0;
            } else if x == n - 1 {
                byte_acc <<= 8 - (n & 7);
                hash ^= byte_acc;
                hash = hash.wrapping_mul(16777619);
                byte_acc = 0;
                bit_num = 0;
            }
        }
    }
    println!("{} {:08x}", n, hash);
}
