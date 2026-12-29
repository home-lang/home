// Guards and assignments that a program using the browser library relies on.
declare global {
  interface Window {
    player?: { version: number }
  }
}

interface Remote extends EventTarget {
  state: string
}

declare function connect(): Remote | null

type Settings = { quality?: string, autoplay?: boolean }

export class Controls {
  private media: HTMLVideoElement | HTMLAudioElement | null = null
  private readonly listeners = new Map<string, Set<(value: number) => void>>()

  poster(): string {
    return this.media instanceof HTMLVideoElement ? this.media.poster : ''
  }

  ensure(): string {
    if (!this.media) this.media = document.createElement('video')
    return this.media.src
  }

  emit(name: string, value: number): void {
    this.listeners.get(name)?.forEach(listener => listener(value))
  }

  watch(): void {
    let remote: Remote | null = null
    const update = (): void => {
      const next = connect()
      if (!next) return
      remote = next
      remote.addEventListener('change', update)
    }
    update()
  }
}

export function quality(settings?: Settings): string | undefined {
  const present = settings ? settings : {}
  return (settings ?? {}).quality ?? present.quality
}

export const version = window.player?.version ?? 0

// `instanceof` narrows to what an annotation of the same name means.
export function stamp(value: string | Date | (() => Date)): number {
  if (value instanceof Date) return value.getTime()
  return value instanceof Function ? value().getTime() : value.length
}

export function label(value: unknown): string {
  return value instanceof Function ? value.name : String(value)
}

// @ts-expect-error `media` may be null
export const missing: string = document.querySelector('video').poster
