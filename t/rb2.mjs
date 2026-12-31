const row = i => `<div class="flex items-center gap-2 px-${i % 9}" data-id="${i}" @click="open(${i})">Row ${i} - text &amp; more</div>\n`
const time = (name, fn, n = 2) => { let best = 1e9; for (let i = 0; i < n; i++) { const t = performance.now(); fn(); best = Math.min(best, performance.now() - t) } console.log(name.padEnd(34), best.toFixed(2)) }
for (const n of [400, 1600]) { let p = ''; for (let i = 0; i < n; i++) p += row(i)
  time(p.length + ' split(/\\n/)', () => p.split(/\n/).length)
  time(p.length + ' split(/\\s+/)', () => p.split(/\s+/).length)
  time(p.length + ' split none', () => p.split(/@@nothing/).length)
  time(p.length + ' search none', () => p.search(/@@nothing/)) }
