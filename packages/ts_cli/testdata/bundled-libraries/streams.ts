export const letters = new ReadableStream<string>({
  start(controller) {
    controller.enqueue('a')
    controller.close()
  },
})
export const wrongLetters = new ReadableStream<string>({
  start(controller) {
    // @ts-expect-error a stream of strings
    controller.enqueue(1)
  },
})
export const bytes = new ReadableStream<Uint8Array>({
  async pull(controller) {
    controller.enqueue(new Uint8Array(1))
  },
})
export const lengths = letters.pipeThrough(new TransformStream<string, number>({
  transform(text, controller) {
    controller.enqueue(text.length)
  },
}))
export const response = new Response(new ReadableStream({ start: controller => controller.enqueue('a') }))

export async function read(): Promise<number> {
  let total = 0
  for await (const text of letters) total += text.length
  for await (const chunk of response.body!) total += chunk.byteLength
  const reader = lengths.getReader()
  for (;;) {
    const { done, value } = await reader.read()
    if (done) break
    total += value
  }
  return total
}

export const buffer: ArrayBuffer = new Uint8Array(4).buffer
export const random = crypto.getRandomValues(new Uint8Array(4)).length
declare function send(data: ArrayBufferView<ArrayBuffer>): void
send(new Uint8Array(1))

const encoder = new TextEncoder()

export async function* chunks(parts: string[]): AsyncGenerator<Uint8Array> {
  for (const part of parts) yield encoder.encode(part)
}
export const encode = (text: string): Uint8Array => encoder.encode(text)
export const parts: Uint8Array[] = [encoder.encode('a'), new Uint8Array(2).fill(1)]
