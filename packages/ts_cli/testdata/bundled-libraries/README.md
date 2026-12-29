# Bundled libraries

A project without its own TypeScript is checked with the library files that
`home tsc` carries. TypeScript 7.0.2 accepts these files as they are: every
`@ts-expect-error` marks a line that must be an error, so both a false error and
a missed one make the check fail.

`zig build test-tsc-streams` checks a copy of this folder with an empty
`node_modules/typescript` in it; without that, `home tsc` would use the
TypeScript installed for this repository.
