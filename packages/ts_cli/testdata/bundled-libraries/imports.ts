import { inferredCounts, inferredNames } from './collections'
import type { Events, Loader, Settings, Track } from './shapes'
import { BaseTrack, Emitter, Store } from './shapes'

// The importer's own `Map` is not the one in `Store`.
export class Map {
  store = new Store()

  total(): number {
    let total = 0
    for (const size of this.store.sizes.values()) total += size
    return total + (this.store.sizes.get('a') ?? 0)
  }
}

export function read(store: Store): void {
  // Each of these would pass if the type arrived as `any`.
  // @ts-expect-error a Map
  const sizes: number = store.sizes
  // @ts-expect-error a Set
  const names: number = store.names
  // @ts-expect-error a Uint8Array
  const bytes: number = store.bytes
  // @ts-expect-error a Date
  const created: number = store.created
  // @ts-expect-error an HTMLDivElement
  const root: number = store.root
  // @ts-expect-error a ReadableStream
  const input: number = store.input
  void [sizes, names, bytes, created, root, input]
}

inferredCounts.set('ready', 2)
// @ts-expect-error a number
inferredCounts.set('ready', 'wrong')
// @ts-expect-error a string
inferredNames.add(1)

export class Player {
  private readonly events = new Emitter<Events>()
  constructor(private readonly settings: Settings) {}

  start(): boolean {
    this.events.on('visible', value => value.valueOf())
    this.events.emit('ready')
    this.events.emit('visible', true)
    // @ts-expect-error a boolean
    this.events.emit('visible', 1)
    this.events.emit('mounted', this.settings.host ?? null)
    const keys = typeof this.settings.keyboard === 'object' ? this.settings.keyboard : {}
    return keys.global ?? false
  }
}

declare const loose: Emitter<any>
loose.emit('anything', 1, 'two')

// A promise from another file is the same type as one written here.
export class FileTrack extends BaseTrack {
  readonly name = 'file'
  protected async open(): Promise<void> {}
  async play(): Promise<void> {
    await this.open()
  }
}

export const loader: Loader = {
  kind(): 'audio' { return 'audio' },
  async load(): Promise<FileTrack> { return new FileTrack() },
}
export const named: Pick<Track, 'name'> = new FileTrack()
export const loaded: Promise<Track> = loader.load('a')
