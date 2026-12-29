import { Base } from './base'
import { Media } from './media'

export class Player extends Media {
  run(): string | undefined {
    this.style.color = 'red'
    this.classList.add('playing')
    return this.shadowRoot?.querySelector('div')?.id
  }
}

export class Chapter extends Base {
  announce(): HTMLDivElement | null {
    this.dispatchEvent(new CustomEvent('chapter', { bubbles: true, detail: 1 }))
    return this.closest('div')
  }
}

customElements.define('home-player', Player)
document.body.appendChild(new Player())
export const element: HTMLElement = new Chapter()
export const source = new Player().src

// @ts-expect-error `src` may be null
export const wrongSource: string = new Player().src
// @ts-expect-error no such member
new Player().missing

export class View {
  el: HTMLElement | null = null

  render(): void {
    this.el = document.createElement('div')
    this.el.id = 'view'
    document.querySelectorAll('a').forEach(link => link.href)
    for (const link of document.querySelectorAll('a')) link.href
  }
}

const socket = new WebSocket('ws://localhost')
socket.onmessage = event => event.data
socket.addEventListener('close', event => event.code)
export const opened = typeof window === 'undefined' ? 0 : window.innerWidth

// Only the overloads whose constraint `HTMLElement` meets take part.
export const card = document.querySelector<HTMLElement>('.card')
document.body.querySelectorAll<HTMLInputElement>('input').forEach((input) => { input.value = '' })
export function code(error: globalThis.MediaError | null): number | undefined {
  return error?.code
}
