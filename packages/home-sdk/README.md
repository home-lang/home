# @home-lang/home

Versioned npm distributable package and native binary manifest for the [Home programming language](https://github.com/home-lang/home).

## Contract

- Publishes `@home-lang/home` (never the private repository root, VS Code extension, or GitHub Action package).
- Ships `release-manifest.json` recording the exact release tag, 40-character Git source SHA, and SHA-256 checksums for every platform archive in the release matrix.
- Provides a typed TypeScript/ESM entrypoint (`resolveHostTarget`, `readReleaseManifest`, `verifyReleaseManifest`, `resolveHomeBinary`, `runHome`) and a `home` CLI wrapper.
