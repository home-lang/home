import { Session } from 'node:inspector'
import { writeFileSync } from 'node:fs'
const paths = (process.env.PAGES || '/').split(',')
async function run() {
void import(process.env.MAIN)
const base = 'http://127.0.0.1:' + process.env.HARNESS_PORT
const s = new Session(); s.connect(); const post = (m, p) => new Promise((ok, no) => s.post(m, p, (e, r) => e ? no(e) : ok(r)))
for (let i = 0; i < 100; i++) { if (await fetch(base + '/health').then(r => r.ok, () => false)) break; await new Promise(r => setTimeout(r, 50)) }
const start = async () => { await post('Profiler.enable'); await post('Profiler.setSamplingInterval', { interval: +(process.env.IV||20000) }); await post('Profiler.start') }
const from = +(process.env.FROM || 0); let k = 0
for (const p of paths) { if (k++ === from) await start(); const t = performance.now(); const r = await fetch(base + p); const b = await r.text(); if (process.env.SAVE) writeFileSync(process.env.SAVE + '/' + k + '.html', b); console.log('PAGE', p, r.status, b.length, Math.round(performance.now() - t)) }
const { profile } = await post('Profiler.stop'); writeFileSync(process.env.OUT, JSON.stringify(profile)); console.log('PAGE done', profile.nodes.length, profile.samples.length); process.exit(0)
}
void run().catch(e => { console.log('PAGE error', e?.stack); process.exit(1) })
