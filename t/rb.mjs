const row = i => `<div class="flex items-center gap-2 px-${i % 9}" data-id="${i}" @click="open(${i})">Row ${i} – text &amp; more</div>\n`
let page = ''; for (let i = 0; i < 6500; i++) page += row(i)
let ascii = page.replaceAll('–', '-')
const time = (name, fn, n = 3) => { let best = 1e9; for (let i = 0; i < n; i++) { const t = performance.now(); fn(); best = Math.min(best, performance.now() - t) } console.log(name.padEnd(34), best.toFixed(2)) }
console.log('page', page.length)
for (const [k, p] of [['wide', page], ['ascii', ascii]]) {
  time(k + ' replace /none/g', () => p.replace(/@nothing-here\b/g, ''))
  time(k + ' replace fn none', () => p.replace(/<script\b[^>]*>([\s\S]*?)<\/script>/gi, m => m))
  time(k + ' replace 6500 string', () => p.replace(/data-id/g, 'data-x'))
  time(k + ' replace 6500 fn', () => p.replace(/class="([^"]*)"/g, (m, c) => 'c' + c.length))
  time(k + ' replaceAll string', () => p.replaceAll('data-id', 'data-x'))
  time(k + ' exec loop 6500', () => { const r = /class="([^"]*)"/g; let m, n = 0; while ((m = r.exec(p))) n += m[1].length; return n })
  time(k + ' matchAll 6500', () => { let n = 0; for (const m of p.matchAll(/class="([^"]*)"/g)) n += m[1].length; return n })
  time(k + ' match g', () => p.match(/class="[^"]*"/g).length)
  time(k + ' test none', () => /@nothing-here\b/.test(p))
  time(k + ' split lines', () => p.split('\n').length)
  time(k + ' split/map/join', () => p.split('\n').map(x => x.trim()).join('\n').length)
  time(k + ' indexOf loop', () => { let i = 0, n = 0; while ((i = p.indexOf('class=', i)) >= 0) { n++; i++ } return n })
  time(k + ' slice 6500', () => { let n = 0; for (let i = 0; i < 6500; i++) n += p.slice(i * 90, i * 90 + 40).length; return n })
  time(k + ' includes none x20', () => { let n = 0; for (let i = 0; i < 20; i++) n += p.includes('@nothing-here') ? 1 : 0; return n })
}
