const base = 'http://127.0.0.1:' + process.env.HARNESS_PORT
const begun = performance.now()
let have = {}
async function run() {
  void import(process.env.MAIN)
  for (let i = 0; i < 400; i++) { if (await fetch(base + '/health').then(r => r.ok, () => false)) break; await new Promise(r => setTimeout(r, 25)) }
  console.log('PAGE up', Math.round(performance.now() - begun))
  for (const p of process.env.PAGES.split(',')) { const t = performance.now(); const r = await fetch(base + p, process.env.ROUTER ? { headers: { 'X-STX-Router': 'true', ...have } } : {}); if (process.env.ROUTER && r.headers.get('x-stx-layout')) have = { 'X-STX-Have-Layout': r.headers.get('x-stx-layout'), 'X-STX-Have-Layout-Group': r.headers.get('x-stx-layout-group') || '' }; const b = await r.text(); if (process.env.SAVE) (await import('node:fs')).writeFileSync(process.env.SAVE + '-' + (globalThis.saved = (globalThis.saved ?? 0) + 1) + '.html', b); console.log('PAGE', p, r.status, b.length, Math.round(performance.now() - t), Math.round(process.memoryUsage().rss / 1048576) + 'MB') }
  process.exit(0)
}
void run().catch(e => { console.log('PAGE error', e?.stack); process.exit(1) })
