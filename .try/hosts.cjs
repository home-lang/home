const tls = require('tls'), https = require('https')
const seen = (name, f) => new Promise((done) => { const t = setTimeout(() => done(name + ' no answer in 10s'), 10000); f((said) => { clearTimeout(t); done(name + ' ' + said) }) })
;(async () => {
  for (const host of ['example.com', 'wrong.host.badssl.com', 'expired.badssl.com', 'self-signed.badssl.com', 'untrusted-root.badssl.com']) {
    console.log(await seen('tls   ' + host, (say) => { const s = tls.connect({ host, port: 443, servername: host }, () => { say('CONNECTED authorized=' + s.authorized + ' ' + s.getProtocol()); s.destroy() }); s.on('error', e => say('refused ' + (e.code || e.message))) }))
    console.log(await seen('https ' + host, (say) => { https.get('https://' + host + '/', (r) => { say('ANSWERED ' + r.statusCode); r.destroy() }).on('error', e => say('refused ' + (e.code || e.message))) }))
    console.log(await seen('fetch ' + host, (say) => { fetch('https://' + host + '/').then(r => say('ANSWERED ' + r.status), e => say('refused ' + (e.code || e.message))) }))
  }
  process.exit(0)
})()
