import { describe, expect, test } from 'bun:test'

describe('Wave 15 TypeScript fixes: TSX sanitizer and qualified-name keywords', () => {
  test('TSX transpiler preserves escaped backticks and backslashes after braces, generics, and self-closing tags', () => {
    const transpiler = new Bun.Transpiler({ loader: 'tsx' })
    const tsx = `
      function wrap<T>(v: T): T { return v }
      const id = <T,>(v: T) => \`a\\\\b\`
      export function DetailsView({ code }: { code: string }) {
        const s = wrap<string>('hello\\\\n')
        const icon = <Icon title="trailing\\" alt='single\\' />
        const markdown = \`\\\`\\\`\\\`sh\\n\${code}\\n\\\`\\\`\\\`\`
        return <div>{icon}{s}{id(markdown)} \\ tail</div>
      }
    `
    const out = transpiler.transformSync(tsx)
    expect(out).toContain('\\`\\`\\`sh\\n${code}\\n\\`\\`\\`')
    expect(out).toContain('tail')
  })

  test('TS parser accepts strict/reserved keywords as qualified type-name members', () => {
    const transpiler = new Bun.Transpiler({ loader: 'ts' })
    const ts = `
      export enum TreeNodeType {
        static = 0,
        param = 1,
      }
      export interface StaticNode {
        type: TreeNodeType.static
      }
      export function makeStatic(): StaticNode {
        return { type: TreeNodeType.static }
      }
    `
    const out = transpiler.transformSync(ts)
    expect(out).toContain('TreeNodeType.static')
  })
})
