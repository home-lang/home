import { Base } from './base'

export abstract class Media extends Base {
  static get observedAttributes(): string[] {
    return ['src']
  }

  protected handlers = new Map<string, number>()

  constructor() {
    super()
    this.attachShadow({ mode: 'open' })
  }

  connectedCallback(): void {
    this.addEventListener('click', event => event.clientX)
    this.toggleAttribute('ready', true)
  }

  get src(): string | null {
    return this.getAttribute('src')
  }
}
