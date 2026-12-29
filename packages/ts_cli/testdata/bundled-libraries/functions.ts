// Callables where the library asks for a `Function`.
export function debounce<A extends unknown[]>(run: (...args: A) => void, wait: number): (...args: A) => void {
  let timer: ReturnType<typeof setTimeout> | undefined
  return (...args) => {
    clearTimeout(timer)
    timer = setTimeout(() => run(...args), wait)
  }
}

export const search = debounce((query: string, page: number) => query.repeat(page), 5)
search('a', 1)
// @ts-expect-error the page is missing
search('a')

export const pause = (ms: number): Promise<void> => new Promise(resolve => setTimeout(resolve, ms))

export function describe(callback: Function): string {
  return `${callback.name}/${callback.length}`
}
describe(() => 1)
describe(class {})
// @ts-expect-error a string is no function
describe('a')
