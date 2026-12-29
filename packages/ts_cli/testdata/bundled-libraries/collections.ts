declare const numbers: number[]
export const kept: number[] = numbers.filter(Boolean)
export const texts: string[] = numbers.map(String)
export const parsed: number[] = ['1'].map(Number)
export const counts: Map<string, number> = new Map([['a', 1]])
export const characters: string[] = Array.from('text')
export const mapped: number[] = Array.from('text', character => character.length)

export function sum(values: Iterable<number>): number {
  let total = 0
  for (const value of values) total += value
  return total
}
sum(counts.values())

export function query(params: URLSearchParams): string[] {
  const names: string[] = []
  for (const [name, value] of params) names.push(name + value)
  return names
}

// Each element is one tuple or the other.
declare const pairs: readonly [readonly ['a', 1], readonly ['b', 2]]
for (const [name, value] of pairs) {
  const known: 'a' | 'b' = name
  // @ts-expect-error a number
  const text: string = value
  known + text
}

interface Matches extends Array<string> { index?: number }
declare const matches: Matches
export const lengthsOf: number[] = matches.map(match => match.length)
// @ts-expect-error strings, not numbers
export const wrongMatches: number[] = matches.slice(1)

// The expected type gives an empty collection its literals.
export const sides: Set<'left' | 'right'> = new Set()
export class Flags<T> {
  private keys: Set<keyof T> | null = null
  private names: Set<'a' | 'b'> | null = null
  add(key: keyof T) {
    if (!this.keys) this.keys = new Set()
    this.keys.add(key)
    if (!this.names) this.names = new Set()
    this.names.add('a')
  }
}

// The element type of a parameter comes from the iterable passed for it.
export interface Region { lines: { points: number[] }[] }
export function scale(regions: Map<string, Region>, by: number): Region[] {
  return Array.from(regions.values()).map(region => ({
    lines: region.lines.map(line => ({ points: line.points.map(point => point * by) })),
  }))
}
export const keys: string[] = Array.from(new Map([['a', 1]]).keys())
// @ts-expect-error numbers, not strings
export const wrongValues: string[] = Array.from(new Map([['a', 1]]).values())

// `this` fits a member of its own class, optional or not.
export class Branch {
  parent?: Branch
  children: Branch[] = []
  add(child: Branch): this {
    child.parent = this
    this.children.push(child)
    return this
  }
}

// The empty fallback adds no elements of its own.
export function owners(log: { entries?: Array<{ owner: string }> }) {
  for (const entry of log.entries ?? []) entry.owner.trim()
  return (log.entries ?? []).map(entry => entry.owner)
}
export class Leaf {
  private parent?: Leaf
  protected twin?: Leaf
  visit(callback: (leaf: Leaf) => void): Leaf | undefined {
    callback(this)
    return this.parent ?? this.twin
  }
}

// Imported by imports.ts, which has to see the inferred arguments.
export const inferredCounts = new Map([['ready', 1]])
export const inferredNames = new Set(['a'])

// An array and a dictionary in one union have the elements of both.
type Json = string | number | null | Json[] | { [key: string]: Json }
export function leaves(tree: Json[] | { [key: string]: Json }): string[] {
  return Object.entries(tree).flatMap(([key, value]) =>
    typeof value === 'object' && value !== null ? leaves(value) : [`${key}=${value}`])
}

export class Bag extends Set<number> {
  total(): number {
    return Array.from(this).reduce((sum, value) => sum + value, 0)
  }
}
