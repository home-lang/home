import { describe, expect, test } from "bun:test";
import * as zlib from "node:zlib";

describe("Bun.JSONL, Bun.JSONC, and node:zlib Gunzip streaming parity", () => {
  test("Bun.JSONL metadata, partial results, incomplete streaming, offsets, BOM, and 4GB guard", () => {
    expect(Object.prototype.toString.call(Bun.JSONL)).toBe("[object JSONL]");
    expect(Bun.JSONL.parse('{"a":1}\n{"b":2}\n')).toStrictEqual([{ a: 1 }, { b: 2 }]);
    expect(Bun.JSONL.parse(42 as unknown as string)).toStrictEqual([42]);
    expect(Bun.JSONL.parse('{"a":1}\n{bad}\n{"c":3}\n')).toStrictEqual([{ a: 1 }]);
    expect(Bun.JSONL.parse('{"a":1}\n{"partial":')).toStrictEqual([{ a: 1 }]);
    expect(() => Bun.JSONL.parse("{bad}\n")).toThrow(SyntaxError);
    expect(() => Bun.JSONL.parse(undefined as any)).toThrow(TypeError);
    expect(() => Bun.JSONL.parse(null as any)).toThrow(TypeError);

    const inc = Bun.JSONL.parseChunk('{"a":1}\n{"b":');
    expect(Object.keys(inc)).toStrictEqual(["values", "read", "done", "error"]);
    expect(inc).toStrictEqual({ values: [{ a: 1 }], read: 7, done: false, error: null });

    const errRes = Bun.JSONL.parseChunk('{"a":1}\nBAD\n');
    expect(errRes.values).toStrictEqual([{ a: 1 }]);
    expect(errRes.read).toBe(7);
    expect(errRes.done).toBe(false);
    expect(errRes.error).toBeInstanceOf(SyntaxError);

    const enc = new TextEncoder();
    const buf = enc.encode('{"a":1}\n{"b":2}\n{"c":3}\n');
    const win = Bun.JSONL.parseChunk(buf, 8, 16);
    expect(win).toStrictEqual({ values: [{ b: 2 }], read: 15, done: true, error: null });

    const bom = new Uint8Array([0xef, 0xbb, 0xbf, ...enc.encode('{"a":1}\n')]);
    expect(Bun.JSONL.parseChunk(bom)).toStrictEqual({ values: [{ a: 1 }], read: 10, done: true, error: null });

    const sameLine = Bun.JSONL.parseChunk('{"a":1} {"b":2}');
    expect(sameLine.values).toStrictEqual([{ a: 1 }]);
    expect(sameLine.read).toBe(7);
    expect(sameLine.done).toBe(false);
    expect(sameLine.error).toBeInstanceOf(SyntaxError);

    const huge = new Uint8Array(4 * 1024 * 1024 * 1024);
    expect(() => Bun.JSONL.parse(huge)).toThrow();
  });

  test("Bun.JSONC handles comments, trailing commas, and deep nesting RangeError in linear time", () => {
    const parsed = Bun.JSONC.parse(`{
      // line comment
      "name": "home",
      /* block comment */
      "list": [1, 2, 3, /* trailing */ ],
    }`);
    expect(parsed).toEqual({ name: "home", list: [1, 2, 3] });

    const depth = 200_000;
    const deepArr = "[".repeat(depth) + "]".repeat(depth);
    expect(() => Bun.JSONC.parse(deepArr)).toThrow(RangeError);
    const deepObj = '{"a":'.repeat(depth) + "1" + "}".repeat(depth);
    expect(() => Bun.JSONC.parse(deepObj)).toThrow(RangeError);

    const dup = "{" + '"a":1,'.repeat(40_000) + '"a":1}';
    expect(Bun.JSONC.parse(dup)).toEqual({ a: 1 });
  });

  test("node:zlib 1-byte streaming gzip/gunzip + flush completes rapidly with exact bytesWritten", async () => {
    const payload = "abcdefghijklmnopqrstuvwxyz".repeat(2);
    const payloadBuf = Buffer.from(payload);

    function writeOneByteAtATime(target: zlib.Zlib, buf: Buffer): Promise<void> {
      return new Promise(resolve => {
        let i = 0;
        const step = () => {
          if (i < buf.length) {
            target.write(Buffer.from([buf[i++]]), () => {
              target.flush(() => step());
            });
          } else {
            target.end(() => resolve());
          }
        };
        step();
      });
    }

    const t0 = performance.now();
    const gz = zlib.createGzip();
    const compChunks: Buffer[] = [];
    gz.on("data", c => compChunks.push(c));
    const gzDone = new Promise<void>(r => gz.on("end", () => r()));
    await writeOneByteAtATime(gz, payloadBuf);
    await gzDone;
    expect(gz.bytesWritten).toBe(payloadBuf.length);
    const compressed = Buffer.concat(compChunks);

    const gunz = zlib.createGunzip();
    const decChunks: Buffer[] = [];
    gunz.on("data", c => decChunks.push(c));
    const gunzDone = new Promise<void>(r => gunz.on("end", () => r()));
    await writeOneByteAtATime(gunz, compressed);
    await gunzDone;
    expect(gunz.bytesWritten).toBe(compressed.length);
    expect(Buffer.concat(decChunks).toString()).toBe(payload);
    expect(performance.now() - t0).toBeLessThan(3000);
  });
});
