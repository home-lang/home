import type { PickierConfig } from 'pickier'

const config: PickierConfig = {
  verbose: false,
  ignores: [
    '**/node_modules/**',
    '**/dist/**',
    '**/build/**',
    '**/out/**',
    '**/bin/**',
    '**/.git/**',
    '**/*.git/**',
    '**/coverage/**',
    '**/*.min.js',
    '**/bun.lock',
    '**/.claude/**',
    '**/.zed/**',
    '**/fixtures/**',
    '**/zig-out/**',
    '**/zig-cache/**',
    '**/.zig-cache/**',
    '**/pantry/**',
    '**/pantry_modules/**',
    '**/.pantry-zig-018/**',
    '**/.home-cache/**',
    '**/.test-cache/**',
    '**/_submodules/**',
    '**/bun-test-scratch/**',
    '**/storage/**',
    '**/file:/**',
    '**/.ts-cloud/**',
    '**/packages/runtime/upstream/**',
    '**/packages/ts_checker/src/libraries/**',
    '**/packages/runtime/test/**',
    '**/packages/bundler/test/upstream/**',
    '**/docs/docs/bun-port-evidence/**',
    '**/.survey/**',
  ],

  lint: {
    extensions: ['ts', 'js', 'md'],
    reporter: 'stylish',
    cache: false,
    maxWarnings: -1,
  },

  format: {
    extensions: ['ts', 'js', 'json', 'md', 'yaml', 'yml'],
    trimTrailingWhitespace: true,
    maxConsecutiveBlankLines: 1,
    finalNewline: 'one',
    indent: 2,
    quotes: 'single',
    semi: false,
  },

  rules: {
    noDebugger: 'error',
    noConsole: 'off',
  },

  pluginRules: {
    // TypeScript rules
    'ts/no-explicit-any': 'off',
    'ts/no-unused-vars': 'warn',
    'ts/no-top-level-await': 'off',

    // Disable rules with false positives
    'regexp/no-unused-capturing-group': 'off',
    'regexp/no-super-linear-backtracking': 'off',
    'style/brace-style': 'off',
    'style/max-statements-per-line': 'off',

    // Markdown rules
    'markdown/heading-increment': 'error',
    'markdown/no-trailing-spaces': 'error',
    'markdown/fenced-code-language': 'warn',
    'markdown/no-inline-html': 'off',
    'markdown/reference-links-images': 'off',
    'markdown/single-title': 'off',
    'markdown/blanks-around-fences': 'off',
    'markdown/no-duplicate-heading': 'off',
    'markdown/single-trailing-newline': 'off',
    'markdown/link-image-style': 'off',
    'markdown/no-reversed-links': 'off',
  },
}

export default config
