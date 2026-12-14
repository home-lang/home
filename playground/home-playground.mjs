// Home Browser Playground Runtime
// Loads the wasm32-freestanding Home compiler (`home-compiler.wasm`), compiles
// Home source code into a runnable WASI WebAssembly module, and executes it
// with WASI preview1 stdout capture.

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder("utf-8");

export class HomeWasmCompiler {
  constructor(instance) {
    this.instance = instance;
    this.exports = instance.exports;
  }

  static async fromBytes(bytes) {
    const { instance } = await WebAssembly.instantiate(bytes, {});
    return new HomeWasmCompiler(instance);
  }

  static async fromUrl(url) {
    const response = await fetch(url);
    if (!response.ok) {
      throw new Error(`Failed to fetch compiler WASM (${response.status}): ${url}`);
    }
    const bytes = new Uint8Array(await response.arrayBuffer());
    return HomeWasmCompiler.fromBytes(bytes);
  }

  readSlice(ptr, len) {
    if (!len) return new Uint8Array(0);
    return new Uint8Array(this.exports.memory.buffer, ptr >>> 0, len >>> 0).slice();
  }

  readString(ptr, len) {
    return textDecoder.decode(this.readSlice(ptr, len));
  }

  compile(source) {
    const t0 = performance.now();
    const encoded = textEncoder.encode(source);
    const ptr = encoded.length > 0 ? this.exports.alloc(encoded.length) : 0;
    if (encoded.length > 0 && ptr === 0) {
      return {
        ok: false,
        error: "Compiler WASM out of memory",
        wasm: new Uint8Array(0),
        wat: "",
        ast: "",
        compileMs: performance.now() - t0,
      };
    }

    try {
      if (encoded.length > 0) {
        new Uint8Array(this.exports.memory.buffer, ptr >>> 0, encoded.length).set(encoded);
      }
      const rc = this.exports.compile_home(ptr, encoded.length);
      const compileMs = performance.now() - t0;

      if (rc !== 0) {
        const errMsg = this.readString(this.exports.get_error_ptr(), this.exports.get_error_len());
        return {
          ok: false,
          error: errMsg || `Compilation failed with code ${rc}`,
          wasm: new Uint8Array(0),
          wat: "",
          ast: "",
          compileMs,
        };
      }

      const wasm = this.readSlice(this.exports.get_wasm_ptr(), this.exports.get_wasm_len());
      const wat = this.readString(this.exports.get_wat_ptr(), this.exports.get_wat_len());
      const ast = this.readString(this.exports.get_ast_ptr(), this.exports.get_ast_len());

      return { ok: true, wasm, wat, ast, compileMs };
    } finally {
      if (encoded.length > 0 && ptr !== 0) {
        this.exports.free(ptr, encoded.length);
      }
    }
  }
}

/**
 * Execute a compiled Home WASI WebAssembly module in-process with stdout capture.
 */
export async function runHomeWasm(wasmBytes) {
  const t0 = performance.now();
  const chunks = [];
  let memory = null;

  const imports = {
    wasi_snapshot_preview1: {
      fd_write(fd, iovsPtr, iovsLen, nwrittenPtr) {
        if (!memory) return 8; // EBADF
        const view = new DataView(memory.buffer);
        let total = 0;
        for (let i = 0; i < iovsLen; i++) {
          const bufPtr = view.getUint32(iovsPtr + i * 8, true);
          const bufLen = view.getUint32(iovsPtr + i * 8 + 4, true);
          if (fd === 1 || fd === 2) {
            const bytes = new Uint8Array(memory.buffer, bufPtr, bufLen);
            chunks.push(textDecoder.decode(bytes));
          }
          total += bufLen;
        }
        view.setUint32(nwrittenPtr, total, true);
        return 0;
      },
    },
  };

  const { instance } = await WebAssembly.instantiate(wasmBytes, imports);
  memory = instance.exports.memory;

  if (typeof instance.exports._start === "function") {
    instance.exports._start();
  }

  return {
    stdout: chunks.join(""),
    exports: instance.exports,
    runMs: performance.now() - t0,
  };
}

export function formatWasmHex(bytes, maxBytes = 2048) {
  const limit = Math.min(bytes.length, maxBytes);
  const lines = [];
  for (let i = 0; i < limit; i += 16) {
    const addr = i.toString(16).padStart(6, "0");
    const slice = bytes.subarray(i, Math.min(i + 16, limit));
    const hex = Array.from(slice, (b) => b.toString(16).padStart(2, "0")).join(" ");
    const ascii = Array.from(slice, (b) => (b >= 32 && b < 127 ? String.fromCharCode(b) : ".")).join("");
    lines.push(`${addr}  ${hex.padEnd(47, " ")}  ${ascii}`);
  }
  if (bytes.length > maxBytes) {
    lines.push(`... (${bytes.length - maxBytes} more bytes)`);
  }
  return lines.join("\n");
}

export function encodeShareCode(source) {
  const bytes = textEncoder.encode(source);
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replaceAll(/=+$/g, "");
}

export function decodeShareCode(encoded) {
  const padded = encoded.replaceAll("-", "+").replaceAll("_", "/");
  const mod = padded.length % 4;
  const base64 = mod === 0 ? padded : padded + "=".repeat(4 - mod);
  const binary = atob(base64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return textDecoder.decode(bytes);
}
