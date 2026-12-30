# Home Monotonic Quality Ratchets

Inspired by Blood's `tools/ratchets/` TSV discipline (RFC 0003 Wave 2), every
`.tsv` file in this directory defines monotonic upper bounds on code-health
counts (for example, raw `@ptrCast` occurrences, `TODO` markers, or deprecated
helpers in a specific directory).

## Format

Each non-comment, non-empty line is tab-separated with four columns:

```tsv
metric_name	max_count	target_path	regex_pattern
```

- `metric_name`: stable identifier printed in CI output.
- `max_count`: non-negative integer upper bound. CI fails if the live count exceeds `max_count`.
- `target_path`: workspace-relative file or directory to scan.
- `regex_pattern`: JavaScript regular expression counted per match across scanned text files.

## Updating Ratchets

- **Counts going down**: tighten `max_count` in the same PR so improvements lock in permanently.
- **Counts going up**: avoid raising `max_count` without an explicit rationale in the commit message.

Run locally with:

```sh
bun scripts/check-ratchets.mjs
bun scripts/check-ratchets.mjs --self-test
```
