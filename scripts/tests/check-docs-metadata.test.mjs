import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";

import { auditDocsMetadata } from "../check-docs-metadata.mjs";
import { generateDocsOgCards } from "../generate-docs-og.mjs";

function makeMinimalPng(width, height) {
  const buf = Buffer.alloc(24);
  buf.set([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], 0);
  buf.writeUInt32BE(13, 8);
  buf.write("IHDR", 12, "ascii");
  buf.writeUInt32BE(width, 16);
  buf.writeUInt32BE(height, 20);
  return buf;
}

function validPage({ description, imagePath = "/og.png", path, title }) {
  const url = `https://home-lang.org${path}`;
  const imageUrl = `https://home-lang.org${imagePath}`;
  const alt = `${title} — Home Programming Language`;
  return `<!doctype html>
<html>
<head>
  <title>${title} | Home</title>
  <meta content="${description}" name="description">
  <link href="${url}" rel="canonical">
  <meta content="website" property="og:type">
  <meta content="${url}" property="og:url">
  <meta content="${title}" property="og:title">
  <meta content="${description}" property="og:description">
  <meta content="${imageUrl}" property="og:image">
  <meta content="${alt}" property="og:image:alt">
  <meta content="summary_large_image" name="twitter:card">
  <meta content="${title}" name="twitter:title">
  <meta content="${description}" name="twitter:description">
  <meta content="${imageUrl}" name="twitter:image">
  <meta content="${alt}" name="twitter:image:alt">
</head>
</html>`;
}

function writeOgAsset(site, relPath, width = 1200, height = 630) {
  const fullPath = join(site, relPath.replace(/^\/+/, ""));
  mkdirSync(dirname(fullPath), { recursive: true });
  writeFileSync(fullPath, makeMinimalPng(width, height));
}

function withTemporarySite(run) {
  const temporary = mkdtempSync(join(tmpdir(), "home-doc-metadata-"));
  try {
    run(temporary);
  } finally {
    rmSync(temporary, { force: true, recursive: true });
  }
}

describe("documentation metadata policy", () => {
  test("accepts complete per-page metadata and 1200x630 OG assets regardless of attribute order", () => {
    withTemporarySite((site) => {
      mkdirSync(join(site, "docs"));
      writeOgAsset(site, "/og.png");
      writeOgAsset(site, "/og/docs.png");
      writeFileSync(
        join(site, "index.html"),
        validPage({ description: "Home page", imagePath: "/og.png", path: "/", title: "Home" }),
      );
      writeFileSync(
        join(site, "docs", "index.html"),
        validPage({
          description: "Documentation",
          imagePath: "/og/docs.png",
          path: "/docs",
          title: "Documentation",
        }),
      );

      const result = auditDocsMetadata(site);
      expect(result.violations).toEqual([]);
      expect(result.files).toHaveLength(2);
      expect(result.titles.size).toBe(2);
      expect(result.canonicals.size).toBe(2);
      expect(result.descriptions.size).toBe(2);
      expect(result.ogImages.size).toBe(2);
    });
  });

  test("rejects missing, inconsistent, and invalid OG asset metadata", () => {
    withTemporarySite((site) => {
      writeOgAsset(site, "/og/bad.png", 640, 320);
      const html = validPage({
        description: "Reference",
        imagePath: "/og/bad.png",
        path: "/docs/reference",
        title: "Reference",
      })
        .replace('<meta content="Reference" name="twitter:description">', "")
        .replace(
          '<meta content="https://home-lang.org/docs/reference" property="og:url">',
          '<meta content="https://home-lang.org/docs/other" property="og:url">',
        );
      writeFileSync(join(site, "index.html"), html);

      const messages = auditDocsMetadata(site).violations.map((violation) => violation.message);
      expect(messages).toContain("expected exactly one twitter:description, found 0");
      expect(messages).toContain("canonical link and og:url differ");
      expect(messages).toContain("og:image asset must be a 1200x630 PNG: og/bad.png");
    });
  });

  test("rejects duplicate page titles, canonical URLs, descriptions, and OG images", () => {
    withTemporarySite((site) => {
      mkdirSync(join(site, "copy"));
      const html = validPage({
        description: "Same",
        imagePath: "/og/missing.png",
        path: "/same",
        title: "Same",
      });
      writeFileSync(join(site, "index.html"), html);
      writeFileSync(join(site, "copy", "index.html"), html);

      const messages = auditDocsMetadata(site).violations.map((violation) => violation.message);
      expect(messages.some((message) => message.startsWith("title duplicates"))).toBe(true);
      expect(messages.some((message) => message.startsWith("canonical URL duplicates"))).toBe(
        true,
      );
      expect(messages.some((message) => message.startsWith("description duplicates"))).toBe(true);
      expect(messages.some((message) => message.startsWith("og:image duplicates"))).toBe(true);
      expect(
        messages.some((message) =>
          message.includes("og:image asset is missing from build output: og/missing.png"),
        ),
      ).toBe(true);
    });
  });

  test("generates unique per-page 1200x630 OG cards and passes auditDocsMetadata", () => {
    withTemporarySite((site) => {
      mkdirSync(join(site, "docs", "guide"), { recursive: true });
      writeOgAsset(site, "/og.png");
      writeFileSync(
        join(site, "index.html"),
        validPage({ description: "Home landing", path: "/", title: "Home" }),
      );
      writeFileSync(
        join(site, "docs", "guide", "index.html"),
        validPage({
          description: "Install and compile your first Home program.",
          path: "/docs/guide",
          title: "Getting Started",
        }),
      );

      const gen = generateDocsOgCards(site, { fallbackJs: true });
      expect(gen.pages).toBe(2);
      expect(gen.generated).toBe(1);

      const audit = auditDocsMetadata(site);
      expect(audit.violations).toEqual([]);
      expect(audit.ogImages.size).toBe(2);
    });
  });

  test("fails the command when generated HTML is absent", () => {
    withTemporarySite((site) => {
      const command = Bun.spawnSync([
        process.execPath,
        resolve(import.meta.dir, "../check-docs-metadata.mjs"),
        site,
      ]);

      expect(command.exitCode).toBe(1);
      expect(command.stderr.toString()).toContain(
        "contains no generated HTML; run `bun run build:docs` first",
      );
    });
  });
});
