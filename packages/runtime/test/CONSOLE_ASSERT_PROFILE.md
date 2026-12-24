# Console assertions

`home-tool-console-assert-smoke` compares the stdout and stderr bytes of real
child processes with a checked-in oracle recorded from Bun 1.4.4.

Home follows Bun, which differs from Node in ways the oracle records:

- A message replaces the `Assertion failed` text instead of being appended to it.
- The assertion is written directly; `console.warn` is neither read nor called.
- `%s` with a Symbol, and `%d` or `%i` with a BigInt or Symbol, throw a `TypeError`.

Objects, collections, functions, `%o` and `%O` go through the same formatter as
`console.log`. Text is written as UTF-8 with unpaired surrogates replaced by
U+FFFD, and embedded NUL bytes are kept.

A thrown `TypeError` is recorded by name only, because its message comes from the
engine. To record the oracle again after a Bun update:

```sh
python3 packages/runtime/test/tool_console_assert_fixture.py "$(command -v bun)" \
  packages/runtime/test/tool_modules/console_assert.cjs --bun --generate
```
