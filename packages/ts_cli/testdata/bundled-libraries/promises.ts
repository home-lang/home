export function load(ready: boolean): Promise<string> {
  return new Promise((resolve, reject) => {
    if (!ready) {
      reject(new Error('not ready'))
      return
    }
    resolve('loaded')
  })
}

export async function wait(values: number[]): Promise<string> {
  values.forEach((value) => {
    if (value) return
  })
  return new Promise<string>((resolve) => {
    if (values.length) return
    resolve('done')
  })
}

export async function race(): Promise<string> {
  return await Promise.race([load(true), new Promise<never>((_, reject) => reject(new Error('timeout')))])
}

export async function all(): Promise<number> {
  const [text, count] = await Promise.all([load(true), Promise.resolve(1)])
  return text.length + count
}

// @ts-expect-error resolves with a string
export const wrong: Promise<string> = new Promise<string>(resolve => resolve(1))

interface Check { status: string, duration?: number }

async function within<T>(work: Promise<T>, limit: number): Promise<T> {
  return Promise.race([work, new Promise<never>((_, reject) => setTimeout(() => reject(new Error('late')), limit))])
}

export async function run(check: () => Promise<Check>): Promise<Check> {
  const result = await within(check(), 5)
  return { ...result, duration: result.duration || 1 }
}

// A literal argument keeps its type when the expected type asks for it.
export const ready: Promise<'ready'> = Promise.resolve('ready')
export const event = (): Promise<{ kind: 'start', at: number }> => Promise.resolve({ kind: 'start', at: 1 })
export const names: Set<'a' | 'b'> = new Set(['a'])
// @ts-expect-error 'stop' is not 'ready'
export const wrongLiteral: Promise<'ready'> = Promise.resolve('stop')

// Two library methods that return different promises, awaited directly.
export async function readBody(response: Response): Promise<string[]> {
  const blob = await response.blob()
  const text = await response.text()
  // @ts-expect-error `text` is a string
  const wrong: number = text
  return text.split('\n').slice(blob.size + wrong)
}

// `Awaited` in the library's signatures unwraps what the arguments turn out to be.
export async function limited(send: () => Promise<Response>, limit: number): Promise<Response> {
  const late = new Promise<never>((_, reject) => { setTimeout(() => reject(new Error('late')), limit) })
  const response = await Promise.race([send(), late])
  return response
}
export function settle(value: string | null | Promise<string | null>): Promise<string | null> {
  return Promise.resolve(value)
}
// @ts-expect-error resolves with a string
export const wrongSettled: Promise<number> = Promise.resolve(load(true))

export function words(text: string): number {
  let count = 0
  for (const match of text.matchAll(/\w+/g)) count += match[0].length
  return count
}
