// Benchmarks Game style regex-redux on deterministic synthetic DNA sequence
// Default sequence length = 200_000 bases (pass argv[2] to override).

const len = Number.parseInt(process.argv[2] ?? "200000", 10);
const alphabet = "acgt";
let seed = 42;
const chunks = [];
for (let i = 0; i < len; i += 60) {
  const width = Math.min(60, len - i);
  let line = "";
  for (let j = 0; j < width; j++) {
    seed = (seed * 3877 + 29573) % 139968;
    line += alphabet[seed & 3];
  }
  chunks.push(line);
}
const raw = `>ONE synthetic\n${chunks.join("\n")}\n`;
const cleaned = raw.replace(/>.*\n|\n/g, "");

const variants = [
  /agggtaaa|tttaccct/gi,
  /[cgt]gggtaaa|tttaccc[acg]/gi,
  /a[act]ggtaaa|tttacc[agt]t/gi,
  /ag[act]gtaaa|tttac[agt]ct/gi,
  /agg[act]taaa|ttta[agt]cct/gi,
  /aggg[acg]aaa|ttt[cgt]ccct/gi,
  /agggt[cgt]aa|tt[acg]accct/gi,
  /agggta[cgt]a|t[acg]taccct/gi,
  /agggtaa[cgt]|[acg]ttaccct/gi,
];

let matches = 0;
for (const re of variants) {
  const found = cleaned.match(re);
  if (found) matches += found.length;
}

const replaced = cleaned
  .replace(/tHa[Nt]/g, "<4>")
  .replace(/aND|caN|Ha[DS]|waS/g, "<3>")
  .replace(/a[NSt]|BY/g, "<2>")
  .replace(/<[^>]*>/g, "|")
  .replace(/\|[^|][^|]*\|/g, "-");

console.log(`${raw.length} ${cleaned.length} ${matches} ${replaced.length}`);
