// Types that an expression gets from where it stands.
interface Entry { ready: boolean, label: string }

export function visit(entries: Entry[], keep: (entry: Entry) => boolean = entry => entry.ready): Entry[] {
  return entries.filter(keep)
}

export class Cache {
  private readonly owners: WeakMap<object, string> = new WeakMap()
  private readonly byLabel: Map<string, Entry>

  constructor(entries: Entry[]) {
    this.byLabel = new Map(entries.map(entry => [entry.label, entry]))
  }

  owner(key: object): string | undefined {
    return this.owners.get(key) ?? this.byLabel.get('')?.label
  }
}

declare function size(): Promise<number>
declare function title(): Promise<string>

export async function both(): Promise<string> {
  const [count, text] = await Promise.all([size(), title()])
  return text.repeat(count)
}

export async function counted(): Promise<{ count: number }> {
  return { count: await size() }
}

export function escape(text: string): string {
  return text.replace(/[<>]/g, match => `&#${match.charCodeAt(0)};`)
}

export function media(sound: boolean): number {
  return document.createElement(sound ? 'audio' : 'video').currentTime
}

export function headers(token?: string): Record<string, string> {
  return { accept: 'text/html', ...(token && { authorization: token }) }
}

export function city(address?: Record<string, unknown>): unknown {
  const known = address ?? {}
  return known.city
}

export function property<T>(key: keyof T): PropertyKey {
  return key
}
