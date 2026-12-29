import { describe, expect, test } from "bun:test";
import zlib from "node:zlib";

// Real zstd CLI output of a package.json fixture (compressed with `zstd -19`).
const ZSTD_CLI_PACKAGE_JSON_B64 =
  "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";

const CORRUPT_UNKNOWN_SIZE_FRAME = Buffer.from([
  0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x58, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
]);

describe("Bun.zstd* and node:zlib zstd parity", () => {
  test("returns Buffer instances for sync and async APIs", async () => {
    const input = "hello zstd buffer return type";
    const cSync = Bun.zstdCompressSync(input);
    const cAsync = await Bun.zstdCompress(input);
    const dSync = Bun.zstdDecompressSync(cSync);
    const dAsync = await Bun.zstdDecompress(cAsync);

    expect(Buffer.isBuffer(cSync)).toBe(true);
    expect(Buffer.isBuffer(cAsync)).toBe(true);
    expect(Buffer.isBuffer(dSync)).toBe(true);
    expect(Buffer.isBuffer(dAsync)).toBe(true);
    expect(cSync instanceof Uint8Array).toBe(true);
    expect(dSync.toString()).toBe(input);
    expect(dAsync.toString()).toBe(input);
  });

  test("handles empty input for Bun.zstd* and node:zlib", async () => {
    const empty = new Uint8Array(0);
    const cSync = Bun.zstdCompressSync(empty);
    const cAsync = await Bun.zstdCompress("");
    expect(cSync.length).toBeGreaterThan(0);
    expect(Buffer.compare(cSync, cAsync)).toBe(0);

    expect(Bun.zstdDecompressSync(cSync).length).toBe(0);
    expect((await Bun.zstdDecompress(cAsync)).length).toBe(0);
    expect(Bun.zstdDecompressSync(empty).length).toBe(0);
    expect((await Bun.zstdDecompress(empty)).length).toBe(0);
    expect(zlib.zstdDecompressSync(Buffer.alloc(0)).length).toBe(0);
  });

  test("validates compression levels synchronously for sync and async calls", () => {
    const data = Buffer.from("level validation payload");
    for (const badLevel of [0, -1, 23, 100, NaN, Infinity, -Infinity]) {
      for (const fn of [
        () => Bun.zstdCompressSync(data, { level: badLevel }),
        () => Bun.zstdCompress(data, { level: badLevel }),
      ]) {
        let caught: any = null;
        try {
          fn();
        } catch (err) {
          caught = err;
        }
        expect(caught).toBeInstanceOf(TypeError);
        expect(caught.code).toBe("ERR_INVALID_ARG_TYPE");
        expect(caught.message).toBe("Compression level must be between 1 and 22");
      }
    }

    // Float truncation and numeric string coercion match Bun behavior.
    const cFloat = Bun.zstdCompressSync(data, { level: 1.5 });
    const cStr = Bun.zstdCompressSync(data, { level: "3" as any });
    expect(Bun.zstdDecompressSync(cFloat).toString()).toBe(data.toString());
    expect(Bun.zstdDecompressSync(cStr).toString()).toBe(data.toString());
  });

  test("round-trips across all levels 1..22 identically sync and async", async () => {
    const text = "The quick brown fox jumps over the lazy dog. ".repeat(200);
    const input = Buffer.from(text);

    for (let level = 1; level <= 22; level++) {
      const cSync = Bun.zstdCompressSync(input, { level });
      const cAsync = await Bun.zstdCompress(input, { level });
      expect(Buffer.compare(cSync, cAsync)).toBe(0);
      expect(cSync.length).toBeLessThan(input.length);

      const dSync = Bun.zstdDecompressSync(cSync);
      const dAsync = await Bun.zstdDecompress(cAsync);
      expect(dSync.toString()).toBe(text);
      expect(dAsync.toString()).toBe(text);
    }
  });

  test("decompresses real zstd CLI payload sync and async", async () => {
    const compressed = Buffer.from(ZSTD_CLI_PACKAGE_JSON_B64, "base64");
    const dSync = Bun.zstdDecompressSync(compressed);
    const dAsync = await Bun.zstdDecompress(compressed);
    expect(Buffer.compare(dSync, dAsync)).toBe(0);

    const pkg = JSON.parse(dSync.toString("utf8"));
    expect(pkg.name).toBe("bun");
    expect(pkg.version).toBe("1.2.14");
  });

  test("classifies invalid magic and corrupt frames consistently in Bun and node:zlib", async () => {
    // Non-zstd magic
    for (const badInput of ["not zstd data", new Uint8Array([0x28])]) {
      let syncErr: any = null;
      try {
        Bun.zstdDecompressSync(badInput);
      } catch (err) {
        syncErr = err;
      }
      expect(syncErr).toBeInstanceOf(Error);
      expect(syncErr.code).toBe("ERR_ZSTD");
      expect(syncErr.message).toBe("Decompression failed: InvalidZstdData");

      let asyncErr: any = null;
      try {
        await Bun.zstdDecompress(badInput);
      } catch (err) {
        asyncErr = err;
      }
      expect(asyncErr).toBeInstanceOf(Error);
      expect(asyncErr.code).toBe("ERR_ZSTD");
      expect(asyncErr.message).toBe("Decompression failed: InvalidZstdData");
    }

    // Corrupt frame with valid magic and unknown content size
    let corruptSyncErr: any = null;
    try {
      Bun.zstdDecompressSync(CORRUPT_UNKNOWN_SIZE_FRAME);
    } catch (err) {
      corruptSyncErr = err;
    }
    expect(corruptSyncErr).toBeInstanceOf(Error);
    expect(corruptSyncErr.code).toBe("ERR_ZSTD");
    expect(corruptSyncErr.message).toBe("Decompression failed: ZstdDecompressionError");

    let corruptAsyncErr: any = null;
    try {
      await Bun.zstdDecompress(CORRUPT_UNKNOWN_SIZE_FRAME);
    } catch (err) {
      corruptAsyncErr = err;
    }
    expect(corruptAsyncErr).toBeInstanceOf(Error);
    expect(corruptAsyncErr.code).toBe("ERR_ZSTD");
    expect(corruptAsyncErr.message).toBe("Decompression failed: ZstdDecompressionError");

    // node:zlib error codes and errno parity
    let zlibMagicErr: any = null;
    try {
      zlib.zstdDecompressSync(Buffer.from("not zstd data"));
    } catch (err) {
      zlibMagicErr = err;
    }
    expect(zlibMagicErr.code).toBe("ZSTD_error_prefix_unknown");
    expect(zlibMagicErr.errno).toBe(10);

    let zlibCorruptErr: any = null;
    try {
      zlib.zstdDecompressSync(CORRUPT_UNKNOWN_SIZE_FRAME);
    } catch (err) {
      zlibCorruptErr = err;
    }
    expect(zlibCorruptErr.code).toBe("ZSTD_error_corruption_detected");
    expect(zlibCorruptErr.errno).toBe(20);
  });

  test("rejects repeated corrupt unknown-size frames fast without buffer amplification", () => {
    const start = Date.now();
    let errors = 0;
    for (let i = 0; i < 2000; i++) {
      try {
        Bun.zstdDecompressSync(CORRUPT_UNKNOWN_SIZE_FRAME);
      } catch {
        errors++;
      }
    }
    const elapsedMs = Date.now() - start;
    expect(errors).toBe(2000);
    expect(elapsedMs).toBeLessThan(3000);
  });

  test("interoperates seamlessly between node:zlib and Bun.zstd*", async () => {
    const payload = "cross-api zstd interop payload ".repeat(150);

    const fromZlibSync = zlib.zstdCompressSync(payload);
    expect(Bun.zstdDecompressSync(fromZlibSync).toString()).toBe(payload);

    const fromZlibAsync = await new Promise<Buffer>((resolve, reject) => {
      zlib.zstdCompress(payload, { pledgedSrcSize: Buffer.byteLength(payload) }, (err, out) => {
        if (err) reject(err);
        else resolve(out);
      });
    });
    expect(Bun.zstdDecompressSync(fromZlibAsync).toString()).toBe(payload);
    expect((await Bun.zstdDecompress(fromZlibAsync)).toString()).toBe(payload);

    const fromBun = Bun.zstdCompressSync(payload, { level: 6 });
    expect(zlib.zstdDecompressSync(fromBun).toString()).toBe(payload);
  });

  test("fetch automatically decompresses Content-Encoding: zstd responses", async () => {
    const textPayload = "hello over zstd http ".repeat(100);
    const jsonPayload = { ok: true, codec: "zstd", items: [1, 2, 3, 4, 5] };
    const binaryPayload = new Uint8Array(256);
    for (let i = 0; i < binaryPayload.length; i++) binaryPayload[i] = i;

    const server = Bun.serve({
      port: 0,
      async fetch(req) {
        const url = new URL(req.url);
        if (url.pathname === "/text") {
          const body = await Bun.zstdCompress(textPayload, { level: 3 });
          return new Response(body, {
            headers: { "Content-Type": "text/plain", "Content-Encoding": "zstd" },
          });
        }
        if (url.pathname === "/json") {
          const body = Bun.zstdCompressSync(JSON.stringify(jsonPayload), { level: 5 });
          return new Response(body, {
            headers: { "Content-Type": "application/json", "Content-Encoding": "zstd" },
          });
        }
        if (url.pathname === "/binary") {
          const body = Bun.zstdCompressSync(binaryPayload, { level: 3 });
          return new Response(body, {
            headers: { "Content-Type": "application/octet-stream", "Content-Encoding": "zstd" },
          });
        }
        return new Response("not found", { status: 404 });
      },
    });

    try {
      const rText = await fetch(`http://127.0.0.1:${server.port}/text`, {
        headers: { "Accept-Encoding": "zstd" },
      });
      expect(rText.status).toBe(200);
      expect(await rText.text()).toBe(textPayload);

      const rJson = await fetch(`http://127.0.0.1:${server.port}/json`);
      expect(rJson.status).toBe(200);
      expect(await rJson.json()).toEqual(jsonPayload);

      const rBin = await fetch(`http://127.0.0.1:${server.port}/binary`);
      expect(rBin.status).toBe(200);
      const binOut = new Uint8Array(await rBin.arrayBuffer());
      expect(Buffer.compare(Buffer.from(binOut), Buffer.from(binaryPayload))).toBe(0);

      const rRaw = await fetch(`http://127.0.0.1:${server.port}/text`, {
        decompress: false,
      } as any);
      expect(rRaw.status).toBe(200);
      expect(rRaw.headers.get("content-encoding")).toBe("zstd");
      const rawBytes = new Uint8Array(await rRaw.arrayBuffer());
      expect(Bun.zstdDecompressSync(rawBytes).toString()).toBe(textPayload);
    } finally {
      server.stop(true);
    }
  });
});
