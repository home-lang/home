import { describe, expect, mock, test } from 'bun:test'
import * as childProcess from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { ReadStream, WriteStream } from 'node:tty'
import { pathToFileURL } from 'node:url'
import { PassThrough } from 'node:stream'

describe('Bun.markdown.render, mock.module, tty.ReadStream, and dynamic JSON import', () => {
  test('Bun.markdown.render invokes callbacks with headings, lists, tasklists, links, images, and entities', () => {
    const md = [
      '## Hello &amp; World',
      '',
      '- [x] done **item**',
      '- [ ] todo [docs](https://example.com "Title")',
      '',
      '![alt](pic.png)',
    ].join('\n')

    const listItemMetas: any[] = []
    const out = Bun.markdown.render(
      md,
      {
        heading: (children: string, meta: any) => `<h${meta.level} id="${meta.id}">${children}</h${meta.level}>`,
        paragraph: (children: string) => `<p>${children}</p>`,
        strong: (children: string) => `<b>${children}</b>`,
        link: (children: string, meta: any) => `<a href="${meta.href}" title="${meta.title}">${children}</a>`,
        image: () => null,
        list: (children: string, meta: any) => (meta.ordered ? `<ol>${children}</ol>` : `<ul>${children}</ul>`),
        listItem: (children: string, meta: any) => {
          listItemMetas.push(meta)
          return `<li data-checked="${String(meta.checked)}">${children}</li>`
        },
      },
      { headings: { ids: true }, tasklists: true },
    )

    expect(out).toContain('<h2 id="hello-world">Hello & World</h2>')
    expect(out).toContain('<b>item</b>')
    expect(out).toContain('<a href="https://example.com" title="Title">docs</a>')
    expect(out).not.toContain('pic.png')
    expect(listItemMetas.length).toBe(2)
    expect(Object.keys(listItemMetas[0])).toEqual(['index', 'depth', 'ordered', 'start', 'checked'])
    expect(listItemMetas[0].checked).toBe(true)
    expect(listItemMetas[1].checked).toBe(false)
  })

  test('node:tty exports both ReadStream and WriteStream constructors safe for instanceof', () => {
    expect(typeof ReadStream).toBe('function')
    expect(typeof WriteStream).toBe('function')
    const pt = new PassThrough()
    expect(pt instanceof ReadStream).toBe(false)
    expect(pt instanceof WriteStream).toBe(false)
  })

  test('dynamic import() loads .json files and respects require.cache eviction on rewrite', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-dyn-json-'))
    try {
      const jsonFile = path.join(dir, '.appconfig.json')
      fs.writeFileSync(jsonFile, JSON.stringify({ source: 'dotfile-v1', port: 3000 }))
      const first = await import(pathToFileURL(jsonFile).href)
      expect(first.default).toEqual({ source: 'dotfile-v1', port: 3000 })
      expect(first.source).toBe('dotfile-v1')

      // Evict from require.cache and rewrite (mirrors bunfig importFreshConfiguration)
      const canonical = fs.realpathSync(jsonFile)
      delete require.cache[canonical]
      delete require.cache[jsonFile]
      fs.writeFileSync(jsonFile, JSON.stringify({ source: 'dotfile-v2', port: 4000 }))
      const second = await import(pathToFileURL(canonical).href)
      expect(second.default).toEqual({ source: 'dotfile-v2', port: 4000 })
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('mock.module replaces and restores live exports for both relative modules and node:* builtins', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-mock-mod-'))
    try {
      const helperPath = path.join(dir, 'helper.ts')
      const consumerPath = path.join(dir, 'consumer.ts')
      fs.writeFileSync(helperPath, 'export function compute(): string { return "real-helper"; }\n')
      fs.writeFileSync(
        consumerPath,
        'import { compute } from "./helper";\nimport { execSync } from "node:child_process";\nexport function runBoth() { return `${compute()}|${String(execSync("echo hi")).trim()}`; }\n',
      )

      const consumer = await import(pathToFileURL(consumerPath).href)
      const realChildSnapshot = { ...childProcess }
      const helperMod = await import(pathToFileURL(helperPath).href)
      const realHelperSnapshot = { ...helperMod }

      mock.module(helperPath, () => ({ compute: () => 'mocked-helper' }))
      mock.module('node:child_process', () => ({ ...realChildSnapshot, execSync: () => 'mocked-exec' }))
      try {
        expect(consumer.runBoth()).toBe('mocked-helper|mocked-exec')
      } finally {
        mock.module(helperPath, () => realHelperSnapshot)
        mock.module('node:child_process', () => realChildSnapshot)
      }
      expect(consumer.runBoth()).toBe('real-helper|hi')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('mock.module preserves virtual unresolved module exports across dynamic import()', async () => {
    mock.module('virtual-uninstalled-host-api', () => ({
      window: { createOutputChannel: (name: string) => ({ name }) },
      CodeActionKind: { QuickFix: 'quickfix' },
    }))
    const mod = await import('virtual-uninstalled-host-api')
    expect(mod.window.createOutputChannel('Pickier')).toEqual({ name: 'Pickier' })
    expect(mod.CodeActionKind.QuickFix).toBe('quickfix')

    // Re-mocking updates subsequent dynamic imports
    mock.module('virtual-uninstalled-host-api', () => ({
      window: { createOutputChannel: (name: string) => ({ name: `v2:${name}` }) },
      CodeActionKind: { QuickFix: 'quickfix-v2' },
    }))
    const mod2 = await import('virtual-uninstalled-host-api')
    expect(mod2.window.createOutputChannel('Pickier')).toEqual({ name: 'v2:Pickier' })
    expect(mod2.CodeActionKind.QuickFix).toBe('quickfix-v2')
  })
})
