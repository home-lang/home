import { describe, expect, test } from 'bun:test'
import { getArch, getDownloadUrl, getPlatform } from './index.ts'

describe('Setup Home Action', () => {
  test('maps Node platforms to release artifact OS names', () => {
    expect(getPlatform('darwin')).toBe('darwin')
    expect(getPlatform('linux')).toBe('linux')
    expect(getPlatform('win32')).toBe('windows')
  })

  test('maps Node architectures to release artifact arch names', () => {
    expect(getArch('x64')).toBe('x64')
    expect(getArch('arm64')).toBe('arm64')
  })

  test('constructs canonical GitHub release URLs matching release.yml and install.sh', () => {
    expect(getDownloadUrl('0.1.0', 'darwin', 'arm64')).toBe(
      'https://github.com/home-lang/home/releases/download/v0.1.0/home-darwin-arm64.tar.gz',
    )
    expect(getDownloadUrl('v0.2.3', 'linux', 'x64')).toBe(
      'https://github.com/home-lang/home/releases/download/v0.2.3/home-linux-x64.tar.gz',
    )
    expect(getDownloadUrl('0.2.3', 'windows', 'x64')).toBe(
      'https://github.com/home-lang/home/releases/download/v0.2.3/home-windows-x64.zip',
    )
  })
})
