#!/usr/bin/env python3
"""End-to-end verification suite for Blob/File/FormData bodies and content-type headers (#1153)."""

from __future__ import annotations

import json
import os
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HOME_BIN = Path(os.environ.get("HOME_BIN", str(ROOT / "zig-out" / "bin" / "home")))


def run_home(args: list[str], cwd: Path) -> subprocess.CompletedProcess[str]:
    proc = _run_process_group(
        [str(HOME_BIN), *args],
        cwd=str(cwd),
        text=True,
        capture_output=True,
        timeout=30,
    )
    if proc.returncode != 0:
        raise AssertionError(
            f"home {' '.join(args)} failed (rc={proc.returncode})\n"
            f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}"
        )
    return proc


def assert_eq(actual: object, expected: object, label: str) -> None:
    if actual != expected:
        raise AssertionError(f"{label}: expected {expected!r}, got {actual!r}")


CORE_PROBE_JS = r"""
const fd = new FormData();
fd.append('k', 'v');
const rFd = new Response(fd);
const parsedFd = await rFd.formData();

console.log(JSON.stringify({
  respBlob: await new Response(new Blob(['x'])).text(),
  respFile: await new Response(new File(['filex'], 'a.txt', { type: 'text/plain' })).text(),
  respStrCtHeader: new Response('hi').headers.get('content-type'),
  respStrBlobType: (await new Response('hi').blob()).type,
  respBlobTypedCt: new Response(new Blob(['x'], { type: 'application/json' })).headers.get('content-type'),
  respUspCt: new Response(new URLSearchParams('a=1')).headers.get('content-type'),
  respFdVal: parsedFd.get('k'),
  reqBlob: await new Request('http://example.com', { method: 'POST', body: new Blob(['x'], { type: 'text/custom' }) }).text(),
  reqBlobCt: new Request('http://example.com', { method: 'POST', body: new Blob(['x'], { type: 'text/custom' }) }).headers.get('content-type'),
  reqFile: await new Request('http://example.com', { method: 'POST', body: new File(['fx'], 'a.txt', { type: 'text/plain' }) }).text(),
  reqFileCt: new Request('http://example.com', { method: 'POST', body: new File(['fx'], 'a.txt', { type: 'text/plain' }) }).headers.get('content-type'),
  reqUspCt: new Request('http://example.com', { method: 'POST', body: new URLSearchParams('a=1') }).headers.get('content-type'),
  reqStrCt: new Request('http://example.com', { method: 'POST', body: 'hi' }).headers.get('content-type'),
  blobCssType: new Blob([], { type: 'text/css' }).type,
  blobJsonType: new Blob([], { type: 'application/json' }).type,
  blobCustomType: new Blob([], { type: 'text/custom' }).type,
}));
"""

HTTP_PROBE_JS = r"""
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const tmpFile = path.join(os.tmpdir(), `home-1153-${process.pid}.txt`);
fs.writeFileSync(tmpFile, 'file-body-1153');

const server = Bun.serve({
  port: 0,
  async fetch(req) {
    const u = new URL(req.url);
    if (u.pathname === '/echo') {
      return new Response(await req.text(), { headers: { 'x-req-ct': req.headers.get('content-type') || '' } });
    }
    if (u.pathname === '/blob') return new Response(new Blob(['blob-served'], { type: 'text/plain' }));
    if (u.pathname === '/file') return new Response(new File(['file-served'], 'f.txt', { type: 'text/plain' }));
    if (u.pathname === '/str') return new Response('str-served');
    if (u.pathname === '/bytes') return new Response(new Uint8Array([65, 66, 67]));
    return new Response('ok');
  },
});
try {
  const base = `http://127.0.0.1:${server.port}`;
  const f1 = await fetch(`${base}/echo`, { method: 'POST', body: new Blob(['bx'], { type: 'text/x-blob' }) });
  const f2 = await fetch(`${base}/echo`, { method: 'POST', body: new File(['fx'], 'a.txt', { type: 'text/plain' }) });
  const f3 = await fetch(`${base}/echo`, { method: 'POST', body: Bun.file(tmpFile) });
  const f4 = await fetch(`${base}/echo`, { method: 'POST', body: new URLSearchParams('a=1') });
  const s1 = await fetch(`${base}/blob`);
  const s2 = await fetch(`${base}/file`);
  const s3 = await fetch(`${base}/str`);
  const s4 = await fetch(`${base}/bytes`);
  console.log(JSON.stringify({
    fetchBlob: [await f1.text(), f1.headers.get('x-req-ct')],
    fetchFile: [await f2.text(), f2.headers.get('x-req-ct')],
    fetchBunFile: await f3.text(),
    fetchUsp: [await f4.text(), f4.headers.get('x-req-ct')],
    serveBlob: [await s1.text(), s1.headers.get('content-type')],
    serveFile: [await s2.text(), s2.headers.get('content-type')],
    serveStr: [await s3.text(), s3.headers.get('content-type')],
    serveBytes: [await s4.text(), s4.headers.get('content-type')],
  }));
} finally {
  server.stop(true);
  try { fs.unlinkSync(tmpFile); } catch {}
}
"""


def main() -> int:
    if not HOME_BIN.exists():
        print(f"error: home binary not found at {HOME_BIN}", file=sys.stderr)
        return 1

    expected_core = {
        "respBlob": "x",
        "respFile": "filex",
        "respStrCtHeader": None,
        "respStrBlobType": "text/plain;charset=utf-8",
        "respBlobTypedCt": "application/json;charset=utf-8",
        "respUspCt": "application/x-www-form-urlencoded;charset=UTF-8",
        "respFdVal": "v",
        "reqBlob": "x",
        "reqBlobCt": "text/custom",
        "reqFile": "fx",
        "reqFileCt": "text/plain;charset=utf-8",
        "reqUspCt": "application/x-www-form-urlencoded;charset=UTF-8",
        "reqStrCt": None,
        "blobCssType": "text/css;charset=utf-8",
        "blobJsonType": "application/json;charset=utf-8",
        "blobCustomType": "text/custom",
    }

    with tempfile.TemporaryDirectory(prefix="home-1153-") as td:
        d = Path(td)
        core_path = d / "core.mjs"
        core_path.write_text(CORE_PROBE_JS, encoding="utf-8")

        # Verify in both `home run` (slim) and `home <script>` (app_host)
        for label, args in [("home run", ["run", str(core_path)]), ("home direct", [str(core_path)])]:
            res = run_home(args, d)
            data = json.loads(res.stdout.strip().splitlines()[-1])
            for k, exp in expected_core.items():
                assert_eq(data[k], exp, f"{label} {k}")
            print(f"PASS {label} core")

        http_path = d / "http.mjs"
        http_path.write_text(HTTP_PROBE_JS, encoding="utf-8")
        res_http = run_home([str(http_path)], d)
        http_data = json.loads(res_http.stdout.strip().splitlines()[-1])
        expected_http = {
            "fetchBlob": ["bx", "text/x-blob"],
            "fetchFile": ["fx", "text/plain;charset=utf-8"],
            "fetchBunFile": "file-body-1153",
            "fetchUsp": ["a=1", "application/x-www-form-urlencoded;charset=UTF-8"],
            "serveBlob": ["blob-served", "text/plain;charset=utf-8"],
            "serveFile": ["file-served", "text/plain;charset=utf-8"],
            "serveStr": ["str-served", "text/plain;charset=utf-8"],
            "serveBytes": ["ABC", "application/octet-stream"],
        }
        for k, exp in expected_http.items():
            assert_eq(http_data[k], exp, f"http {k}")
        print("PASS fetch and Bun.serve Blob/File/String/Bytes")

    print("All #1153 Blob, File, FormData, and content-type suites passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
