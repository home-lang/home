class Box<T> {
  private value: T
  constructor(value: T) {
    this.value = value
  }

  get(): T {
    return this.value
  }
}
class Lazy<T> {
  constructor(private make: (context: { size: number }) => T) {}
  get(): T {
    return this.make({ size: 1 })
  }
}

export const box: Box<string> = new Box('a')
export const explicit: Box<string> = new Box<string>('a')
export const lazy: Lazy<number> = new Lazy(context => context.size)
export const size: number = new Lazy(context => context.size).get()
// @ts-expect-error a box of a string
export const wrongBox: Box<number> = new Box<string>('a')

class Other<T> {
  private value!: T
}
// @ts-expect-error each class has its own private property
export const other: Box<string> = new Other<string>()

// The value has the type that the path leads to.
type At<T, P> = P extends readonly []
  ? T
  : P extends readonly [infer Key extends keyof T, ...infer Rest] ? At<T[Key], Rest> : never
declare function set<T, const P extends readonly string[]>(target: T, path: P, value: At<T, P>): void
declare const tree: { a: { b: { c: 'leaf' } } }
set(tree, ['a', 'b', 'c'], 'leaf')
set(tree, ['a', 'b'], { c: 'leaf' })
// @ts-expect-error not the leaf
set(tree, ['a', 'b', 'c'], 'other')

// A name that a loop or a pattern declares hides an annotated outer one.
export const index: string = 'outer'
export function shadow(limit: number, point: { index: number }): number {
  let total = index.length
  for (let index = 0; index < limit; index++) total += index
  {
    const { index } = point
    total += index
  }
  return total
}
