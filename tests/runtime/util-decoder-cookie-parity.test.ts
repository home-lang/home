import { describe, expect, test } from "bun:test";
import { StringDecoder } from "node:string_decoder";
import util from "node:util";

describe("node:util, node:string_decoder, and Bun.Cookie parity", () => {
  test("util.getSystemErrorName and getSystemErrorMap match platform libuv codes", () => {
    const map = util.getSystemErrorMap();
    expect(map.size).toBeGreaterThanOrEqual(80);
    expect(util.getSystemErrorName(-2)).toBe("ENOENT");
    expect(util.getSystemErrorName(-8)).toBe("ENOEXEC");
    expect(util.getSystemErrorName(-26)).toBe("ETXTBSY");
    expect(util.getSystemErrorName(-4095)).toBe("EOF");
    expect(util.getSystemErrorName(-4096)).toBe("Unknown system error -4096");
    if (process.platform === "darwin") {
      expect(util.getSystemErrorName(-45)).toBe("ENOTSUP");
      expect(util.getSystemErrorName(-44)).toBe("ESOCKTNOSUPPORT");
      expect(util.getSystemErrorName(-58)).toBe("ESHUTDOWN");
      expect(util.getSystemErrorName(-79)).toBe("EFTYPE");
      expect(util.getSystemErrorName(-84)).toBe("EOVERFLOW");
      expect(util.getSystemErrorName(-96)).toBe("ENODATA");
      expect(util.getSystemErrorName(-100)).toBe("EPROTO");
      expect(util.getSystemErrorName(-4023)).toBe("EUNATCH");
      expect(util.getSystemErrorName(-4028)).toBe("Unknown system error -4028");
      expect(util.getSystemErrorName(-4030)).toBe("EREMOTEIO");
      expect(util.getSystemErrorName(-4056)).toBe("ENONET");
    }
  });

  test("util.types recognizes AsyncGeneratorFunction in both isAsyncFunction and isGeneratorFunction", () => {
    async function asyncFn() {}
    function* genFn() {}
    async function* asyncGenFn() {}
    function normalFn() {}

    expect(util.types.isAsyncFunction(asyncFn)).toBe(true);
    expect(util.types.isAsyncFunction(asyncGenFn)).toBe(true);
    expect(util.types.isAsyncFunction(genFn)).toBe(false);
    expect(util.types.isAsyncFunction(normalFn)).toBe(false);
    expect(util.types.isAsyncFunction(asyncFn.bind(null))).toBe(false);

    expect(util.types.isGeneratorFunction(genFn)).toBe(true);
    expect(util.types.isGeneratorFunction(asyncGenFn)).toBe(true);
    expect(util.types.isGeneratorFunction(asyncFn)).toBe(false);
    expect(util.types.isGeneratorFunction(normalFn)).toBe(false);
    expect(util.types.isGeneratorFunction(genFn.bind(null))).toBe(false);
  });

  test("StringDecoder rejects oversized buffers with ERR_STRING_TOO_LONG and handles negative text offsets", () => {
    const decoder = new StringDecoder("utf8");
    expect(decoder.text(Buffer.from("hello world"), 6)).toBe("world");
    expect(decoder.text(Buffer.from("hello world"), -1)).toBe("");

    const big = Buffer.allocUnsafe(2 ** 31);
    for (const method of ["write", "end"] as const) {
      const dec = new StringDecoder("utf8");
      let code: string | undefined;
      try {
        dec[method](big);
      } catch (e: any) {
        code = e?.code;
      }
      expect(code).toBe("ERR_STRING_TOO_LONG");
    }
  });

  test("Bun.Cookie and Bun.CookieMap handle URL encoding/decoding, USVString surrogates, validation, and delete headers", () => {
    const c = new Bun.Cookie("foo,bar", "bar +baz;", { path: "" });
    expect(c.toString()).toBe("foo,bar=bar%20%2Bbaz%3B; SameSite=Lax");

    const sur = new Bun.Cookie("name", "hello\uD800goodbye");
    expect(sur.value).toBe("hello\uFFFDgoodbye");
    expect(sur.toString()).toBe("name=hello%EF%BF%BDgoodbye; Path=/; SameSite=Lax");
    sur.value = "x\uDFFFy";
    expect(sur.value).toBe("x\uFFFDy");

    expect(() => new Bun.Cookie("", "bar")).toThrow(/name is required/);
    expect(() => new Bun.Cookie("foo=bar", "bar")).toThrow(/Invalid cookie name: contains invalid characters/);
    expect(() => new Bun.Cookie("foo\u280a", "bar")).toThrow(/Invalid cookie name: contains invalid characters/);

    const mycookie = new Bun.Cookie("a", "b");
    expect(() => { mycookie.domain = "example.com; Path=/"; }).toThrow(/Invalid cookie domain: contains invalid characters/);
    expect(mycookie.domain).toBe(null);
    expect(() => { mycookie.path = "/bad\npath"; }).toThrow(/Invalid cookie path: contains invalid characters/);
    expect(mycookie.path).toBe("/");
    mycookie.name = "ignored";
    expect(mycookie.name).toBe("a");

    const map = new Bun.CookieMap("email=%20%22%2c%3b%2f; foo=\"bar\"");
    expect(map.get("email")).toBe(' ",;/');
    expect(map.get("foo")).toBe('"bar"');

    const map2 = new Bun.CookieMap();
    map2.set(new Bun.Cookie("name", "value", { domain: "example.com", path: "/foo" }));
    map2.delete({ name: "name", domain: "example.com", path: "/foo" });
    expect(map2.size).toBe(0);
    expect(map2.toSetCookieHeaders()).toEqual([
      "name=; Domain=example.com; Path=/foo; Expires=Thu, 01 Jan 1970 00:00:00 GMT; SameSite=Lax",
    ]);
  });
});
