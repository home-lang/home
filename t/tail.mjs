// Calls of every shape in tail position, 300 times each, against the same call elsewhere.
const seen = {}, note = (n, ok) => { if (!ok) seen[n] = (seen[n] ?? 0) + 1 }
const eq = (a, b) => JSON.stringify(a) === JSON.stringify(b)
const f = {
  rest: (...a) => a, rest2: (x, ...a) => [x, a], def: (a, b = 7) => [a, b], pat: ({ length }, [q] = [3]) => [length, q],
  args: function () { return [...arguments] }, gen: function* (a) { yield a }, asy: async a => a, loop: n => { let s = 0; for (let i = 0; i < n; i++) s += i; return s },
  thr: a => { throw new Error('x' + a) }, cls: a => new (class { v = a })().v, clo: a => (() => a)(), tag: (s, ...v) => s.raw.length + v.length, nt: function () { return new.target === undefined },
}
class B { constructor(...a) { this.a = a } m(...a) { return [this.a, a] } get g() { return (...a) => a } static s(...a) { return a } }
class D extends B { m(...a) { return super.m(...a) } }
const run = g => g(), b = new B(1, 2), d = new D(3)
for (let i = 0; i < 300; i++) {
  for (const n of ['rest', 'rest2', 'def', 'pat', 'args', 'cls', 'clo', 'nt']) { const g = f[n], w = g([i], [2]); note(n, eq(run(() => g([i], [2])), w)); note(n + ' method', eq(run(() => f[n]([i], [2])), w)) }
  note('loop', run(() => f.loop(50)) === 1225); note('gen', eq([...run(() => f.gen(i))], [i])); note('async', run(() => f.asy(i)) instanceof Promise)
  try { run(() => f.thr(i)); note('throw', false) } catch (e) { note('throw', e.message === 'x' + i) }
  note('class method', eq(run(() => b.m(i, 1)), [[1, 2], [i, 1]])); note('super', eq(run(() => d.m(i)), [[3], [i]])); note('getter', eq(run(() => b.g(i, 2)), [i, 2])); note('static', eq(run(() => B.s(i)), [i]))
  note('tag', run(() => f.tag`a${i}b`) === 3); note('bound', eq(run(() => f.rest.bind(null, 1)(i)), [1, i])); note('Reflect', eq(run(() => Reflect.apply(f.rest, null, [i, 2])), [i, 2])); note('spread', eq(run(() => f.rest(...[i, 2])), [i, 2]))
  note('nested', eq(run(() => run(() => f.rest2(i, 2, 3))), [i, [2, 3]]))
}
console.log(Object.keys(seen).length ? 'WRONG ' + JSON.stringify(seen) : 'all right')
