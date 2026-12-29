// Overloads reached through `this`, inherited and declared by the class.
export class Panel extends HTMLElement {
  track(): Element | null {
    const link: HTMLAnchorElement | null = this.closest('a')
    return link || this.closest('media-panel') || this.querySelector('media-track')
  }

  read(key: 'size'): number
  read(key: string): string
  read(key: string): string | number {
    return key === 'size' ? this.childElementCount : key
  }

  label(): string {
    const size: number = this.read('size')
    // @ts-expect-error only `size` is a number
    const wrong: number = this.read('name')
    return this.read('name').repeat(size + wrong)
  }
}
