const mb = () => Math.round(process.memoryUsage().rss / 1048576);
for (const tail of ["", "\u2019", "\u{1F600}"]) {
  const text = "word ".repeat(4000) + tail; const t = performance.now(), m = mb();
  const re = /word/g; let n = 0; while (re.exec(text)) n++;
  const a = performance.now(); for (let i = 0; i < 300; i++) /word/.test(text);
  console.log(JSON.stringify(tail), n, "exec", (a - t).toFixed(1), "ms  test x300", (performance.now() - a).toFixed(1), "ms  +", mb() - m, "MB");
}
