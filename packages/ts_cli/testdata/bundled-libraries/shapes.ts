// What `imports.ts` reads from another file. Library types have to arrive
// there as themselves, also those left to inference.
export interface Settings {
  host?: HTMLElement
  keyboard?: boolean | Keys
}

export interface Keys {
  global?: boolean
  bindings?: Record<string, string | ((store: Store) => void)>
}

export interface Events {
  ready: () => void
  visible: (value: boolean) => void
  mounted: (host: HTMLElement | null) => void
}

export class Emitter<T extends { [K in keyof T]: (...args: any[]) => void }> {
  private readonly handlers = new Map<keyof T, Set<T[keyof T]>>()

  on<K extends keyof T>(event: K, handler: T[K]): void {
    const known = this.handlers.get(event) ?? new Set<T[keyof T]>()
    this.handlers.set(event, known.add(handler))
  }

  emit<K extends keyof T>(event: K, ...args: Parameters<T[K]>): void {
    this.handlers.get(event)?.forEach(handler => handler(...args))
  }
}

export class Store {
  sizes: Map<string, number> = new Map()
  names = new Set<string>()
  bytes = new Uint8Array(8)
  created = new Date()
  root = document.createElement('div')
  input: ReadableStream<string> | null = null
}

export interface Track {
  readonly name: string
  play(): Promise<void>
}

export abstract class BaseTrack implements Track {
  abstract readonly name: string
  abstract play(): Promise<void>
  protected abstract open(): Promise<void>
}

export interface Loader {
  kind(source: string): 'audio' | 'video'
  load(source: string): Promise<Track>
}

// Spreading an interface whose members are declared in a library file.
export function reply(init: ResponseInit & { status?: 200 }): Response {
  const copy = { ...init, status: init.status ?? 200 }
  // @ts-expect-error `status` is a number
  const wrong: string = copy.status
  return new Response(wrong, copy)
}
