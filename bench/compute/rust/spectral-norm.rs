use std::env;

#[inline]
fn eval_a(i: usize, j: usize) -> f64 {
    1.0 / (((i + j) * (i + j + 1)) / 2 + i + 1) as f64
}

fn eval_au(u: &[f64], v: &mut [f64]) {
    let n = u.len();
    for i in 0..n {
        let mut t = 0.0;
        for j in 0..n {
            t += eval_a(i, j) * u[j];
        }
        v[i] = t;
    }
}

fn eval_atu(u: &[f64], v: &mut [f64]) {
    let n = u.len();
    for i in 0..n {
        let mut t = 0.0;
        for j in 0..n {
            t += eval_a(j, i) * u[j];
        }
        v[i] = t;
    }
}

fn eval_atau(u: &[f64], v: &mut [f64], w: &mut [f64]) {
    eval_au(u, w);
    eval_atu(w, v);
}

fn main() {
    let n: usize = env::args().nth(1).and_then(|s| s.parse().ok()).unwrap_or(1000);
    let mut u = vec![1.0f64; n];
    let mut v = vec![0.0f64; n];
    let mut w = vec![0.0f64; n];

    for _ in 0..10 {
        eval_atau(&u, &mut v, &mut w);
        eval_atau(&v, &mut u, &mut w);
    }

    let (mut vbv, mut vv) = (0.0, 0.0);
    for i in 0..n {
        vbv += u[i] * v[i];
        vv += v[i] * v[i];
    }
    println!("{:.9}", (vbv / vv).sqrt());
}
