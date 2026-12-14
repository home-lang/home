#!/usr/bin/env bun

import { spawnSync } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, relative, resolve, sep } from "node:path";
import { deflateSync } from "node:zlib";

const SITE_ORIGIN = "https://home-lang.org";
const OG_WIDTH = 1200;
const OG_HEIGHT = 630;

function normalizedRelativePath(root, file) {
  return relative(root, file).split(sep).join("/");
}

function htmlFilesBelow(directory) {
  const files = [];
  if (!existsSync(directory)) return files;

  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    const fullPath = resolve(directory, entry.name);
    if (entry.isDirectory()) {
      files.push(...htmlFilesBelow(fullPath));
    } else if (entry.isFile() && entry.name.endsWith(".html")) {
      files.push(fullPath);
    }
  }

  return files;
}

function decodeHtml(text) {
  return text.replaceAll(/&(#x[0-9a-f]+|#\d+|amp|apos|gt|lt|quot);/gi, (_entity, code) => {
    const normalized = code.toLowerCase();
    if (normalized === "amp") return "&";
    if (normalized === "apos") return "'";
    if (normalized === "gt") return ">";
    if (normalized === "lt") return "<";
    if (normalized === "quot") return '"';
    if (normalized.startsWith("#x")) {
      return String.fromCodePoint(Number.parseInt(normalized.slice(2), 16));
    }
    return String.fromCodePoint(Number.parseInt(normalized.slice(1), 10));
  });
}

function escapeHtmlAttr(text) {
  return text
    .replaceAll("&", "&amp;")
    .replaceAll('"', "&quot;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;");
}

function parseAttributes(tag) {
  const attributes = new Map();
  const pattern = /\b([A-Za-z_:][-A-Za-z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)')/g;
  for (const match of tag.matchAll(pattern)) {
    attributes.set(match[1].toLowerCase(), match[2] ?? match[3] ?? "");
  }
  return attributes;
}

function firstMetaContent(html, selector, expected) {
  const pattern = /<meta\b[^>]*>/gi;
  for (const match of html.matchAll(pattern)) {
    const attrs = parseAttributes(match[0]);
    if (attrs.get(selector)?.toLowerCase() === expected) {
      return decodeHtml(attrs.get("content") ?? "")
        .replaceAll(/\s+/g, " ")
        .trim();
    }
  }
  return "";
}

function firstCanonicalHref(html) {
  const pattern = /<link\b[^>]*>/gi;
  for (const match of html.matchAll(pattern)) {
    const attrs = parseAttributes(match[0]);
    const rel = (attrs.get("rel") ?? "").toLowerCase().split(/\s+/);
    if (rel.includes("canonical")) {
      return decodeHtml(attrs.get("href") ?? "").trim();
    }
  }
  return "";
}

function firstTitleText(html) {
  const match = html.match(/<title\b[^>]*>([\s\S]*?)<\/title>/i);
  if (!match) return "";
  return decodeHtml(match[1]).replaceAll(/\s+/g, " ").trim();
}

function deriveEyebrow(pathname) {
  const clean = pathname.replace(/^\/+|\/+$/g, "");
  if (!clean) return "";
  const parts = clean.split("/");
  const section = parts[0] === "docs" ? (parts[1] ?? "docs") : parts[0];
  const labels = {
    advanced: "Advanced",
    "bun-port-evidence": "Parity Evidence",
    docs: "Documentation",
    features: "Features",
    guide: "Guide",
    reference: "Reference",
    "ts-evidence": "TypeScript Evidence",
    "use-cases": "Use Cases",
  };
  if (labels[section]) return labels[section];
  if (section.startsWith("PARITY")) return "Parity";
  if (section.startsWith("TS_")) return "TypeScript";
  return "Documentation";
}

function ogRelPathForCanonical(pathname, fallbackDisplay) {
  let clean = pathname.replace(/^\/+|\/+$/g, "");
  if (!clean) return "og.png";
  clean = clean
    .replace(/\.html$/i, "")
    .replace(/\/index$/i, "")
    .replace(/[^A-Za-z0-9/._-]/g, "-");
  if (!clean) {
    clean = fallbackDisplay
      .replace(/\/index\.html$/i, "")
      .replace(/\.html$/i, "")
      .replace(/[^A-Za-z0-9/._-]/g, "-");
  }
  return `og/${clean}.png`;
}

function replaceOrInsertMeta(html, selector, key, value) {
  const escaped = escapeHtmlAttr(value);
  const newTag = `<meta ${selector}="${key}" content="${escaped}">`;
  const pattern = /<meta\b[^>]*>/gi;
  let replaced = false;
  const updated = html.replace(pattern, (tag) => {
    const attrs = parseAttributes(tag);
    if (attrs.get(selector)?.toLowerCase() === key.toLowerCase()) {
      replaced = true;
      return newTag;
    }
    return tag;
  });

  if (replaced) return updated;
  return updated.replace(/<\/head>/i, `  ${newTag}\n</head>`);
}

// CRC32 table for fallback PNG chunk encoding
const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let i = 0; i < 256; i++) {
    let c = i;
    for (let k = 0; k < 8; k++) {
      c = (c & 1) !== 0 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    }
    table[i] = c >>> 0;
  }
  return table;
})();

function crc32(buffer) {
  let c = 0xffffffff;
  for (let i = 0; i < buffer.length; i++) {
    c = CRC_TABLE[(c ^ buffer[i]) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) >>> 0;
}

function pngChunk(type, data) {
  const typeBytes = Buffer.from(type, "ascii");
  const length = Buffer.alloc(4);
  length.writeUInt32BE(data.length, 0);
  const crcBuf = Buffer.alloc(4);
  const combined = Buffer.concat([typeBytes, data]);
  crcBuf.writeUInt32BE(crc32(combined), 0);
  return Buffer.concat([length, combined, crcBuf]);
}

function encodeRgbPng(width, height, rgb) {
  const stride = width * 3;
  const raw = Buffer.alloc((stride + 1) * height);
  for (let y = 0; y < height; y++) {
    const rowStart = y * (stride + 1);
    raw[rowStart] = 0; // filter type: None
    rgb.copy(raw, rowStart + 1, y * stride, (y + 1) * stride);
  }

  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 2; // color type: Truecolor RGB
  ihdr[10] = 0;
  ihdr[11] = 0;
  ihdr[12] = 0;

  const idat = deflateSync(raw, { level: 6 });
  const signature = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  return Buffer.concat([
    signature,
    pngChunk("IHDR", ihdr),
    pngChunk("IDAT", idat),
    pngChunk("IEND", Buffer.alloc(0)),
  ]);
}

function renderFallbackCardPng(card) {
  const rgb = Buffer.alloc(OG_WIDTH * OG_HEIGHT * 3);
  // Deterministic subtle accent variation per card path while preserving brand palette (#fdfcfb + #c2410c)
  let hash = 2166136261;
  for (let i = 0; i < card.footerLeft.length; i++) {
    hash ^= card.footerLeft.charCodeAt(i);
    hash = Math.imul(hash, 16777619) >>> 0;
  }
  const glowCx = 940 + (hash % 140);
  const glowCy = 180 + ((hash >>> 8) % 100);

  for (let y = 0; y < OG_HEIGHT; y++) {
    for (let x = 0; x < OG_WIDTH; x++) {
      const idx = (y * OG_WIDTH + x) * 3;
      if (y < 8) {
        rgb[idx] = 194;
        rgb[idx + 1] = 65;
        rgb[idx + 2] = 12;
        continue;
      }
      if (y >= 518 && y <= 519 && x >= 76 && x <= OG_WIDTH - 76) {
        rgb[idx] = 231;
        rgb[idx + 1] = 229;
        rgb[idx + 2] = 228;
        continue;
      }
      const dx = x - glowCx;
      const dy = y - glowCy;
      const dist = Math.sqrt(dx * dx + dy * dy);
      const t = Math.max(0, 1 - dist / 520) * 0.14;
      rgb[idx] = Math.round(253 * (1 - t) + 244 * t);
      rgb[idx + 1] = Math.round(252 * (1 - t) + 96 * t);
      rgb[idx + 2] = Math.round(251 * (1 - t) + 32 * t);
    }
  }

  mkdirSync(dirname(card.outputPath), { recursive: true });
  writeFileSync(card.outputPath, encodeRgbPng(OG_WIDTH, OG_HEIGHT, rgb));
}

function renderCardsWithSwift(cards, bannerPath) {
  if (process.platform !== "darwin") return false;
  const swiftScript = resolve(import.meta.dir, "render-og-cards.swift");
  if (!existsSync(swiftScript)) return false;

  const workDir = mkdtempSync(join(tmpdir(), "home-og-"));
  try {
    const manifestPath = join(workDir, "manifest.json");
    writeFileSync(
      manifestPath,
      JSON.stringify({ bannerPath: existsSync(bannerPath) ? bannerPath : null, cards }),
    );
    const result = spawnSync("/usr/bin/swift", [swiftScript, manifestPath], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
      timeout: 120_000,
    });
    return result.status === 0;
  } finally {
    rmSync(workDir, { force: true, recursive: true });
  }
}

export function generateDocsOgCards(directory, options = {}) {
  const root = resolve(directory);
  const files = htmlFilesBelow(root).sort();
  const repoRoot = resolve(import.meta.dir, "..");
  const bannerPath = options.bannerPath ?? resolve(repoRoot, ".github/art/banner.jpg");
  const cardsToRender = [];
  const usedOgRelPaths = new Set();

  for (const file of files) {
    const display = normalizedRelativePath(root, file);
    const html = readFileSync(file, "utf8");
    const rawTitle =
      firstMetaContent(html, "property", "og:title") ||
      firstTitleText(html).replace(/\s*\|\s*Home$/, "") ||
      "Home";
    const description =
      firstMetaContent(html, "property", "og:description") ||
      firstMetaContent(html, "name", "description") ||
      "A modern programming language for systems, apps, and games.";
    const canonical =
      firstMetaContent(html, "property", "og:url") || firstCanonicalHref(html) || `${SITE_ORIGIN}/`;

    let pathname = "/";
    try {
      pathname = new URL(canonical).pathname || "/";
    } catch {
      pathname = "/";
    }

    let relOgPath = ogRelPathForCanonical(pathname, display);
    if (usedOgRelPaths.has(relOgPath)) {
      const stem = relOgPath.replace(/\.png$/i, "");
      let suffix = 2;
      while (usedOgRelPaths.has(`${stem}-${suffix}.png`)) suffix++;
      relOgPath = `${stem}-${suffix}.png`;
    }
    usedOgRelPaths.add(relOgPath);

    const outputPath = resolve(root, relOgPath);
    const ogUrl = `${SITE_ORIGIN}/${relOgPath}`;
    const altText =
      pathname === "/"
        ? "Home programming language — Systems code that reads like TypeScript"
        : `${rawTitle} — Home Programming Language`;

    if (relOgPath !== "og.png" || !existsSync(outputPath)) {
      cardsToRender.push({
        description,
        eyebrow: deriveEyebrow(pathname),
        footerLeft: pathname === "/" ? "home build main.home -o app" : pathname,
        footerRight: "home-lang.org",
        outputPath,
        title: rawTitle,
      });
    }

    let nextHtml = html;
    nextHtml = replaceOrInsertMeta(nextHtml, "property", "og:image", ogUrl);
    nextHtml = replaceOrInsertMeta(nextHtml, "property", "og:image:width", String(OG_WIDTH));
    nextHtml = replaceOrInsertMeta(nextHtml, "property", "og:image:height", String(OG_HEIGHT));
    nextHtml = replaceOrInsertMeta(nextHtml, "property", "og:image:type", "image/png");
    nextHtml = replaceOrInsertMeta(nextHtml, "property", "og:image:alt", altText);
    nextHtml = replaceOrInsertMeta(nextHtml, "name", "twitter:image", ogUrl);
    nextHtml = replaceOrInsertMeta(nextHtml, "name", "twitter:image:alt", altText);

    if (nextHtml !== html) {
      writeFileSync(file, nextHtml, "utf8");
    }
  }

  let renderer = "none";
  if (cardsToRender.length > 0) {
    const useSwift = options.fallbackJs !== true && renderCardsWithSwift(cardsToRender, bannerPath);
    if (useSwift) {
      renderer = "swift-coregraphics";
    } else {
      renderer = "js-png";
      for (const card of cardsToRender) {
        renderFallbackCardPng(card);
      }
    }
  }

  return {
    generated: cardsToRender.length,
    pages: files.length,
    renderer,
  };
}

if (import.meta.main) {
  const args = process.argv.slice(2);
  let targetDir = resolve(import.meta.dir, "../dist/.bunpress");
  let fallbackJs = false;

  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--dir" && args[i + 1]) {
      targetDir = resolve(args[i + 1]);
      i++;
    } else if (args[i] === "--fallback-js") {
      fallbackJs = true;
    } else if (!args[i].startsWith("-")) {
      targetDir = resolve(args[i]);
    }
  }

  const result = generateDocsOgCards(targetDir, { fallbackJs });
  console.log(
    `Generated ${result.generated} per-page OG cards across ${result.pages} pages (renderer: ${result.renderer}).`,
  );
}
