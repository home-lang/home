#!/usr/bin/env python3
"""End-to-end verification suite for Web class own properties, Event subclassing, and Bun.file Blob (#1146)."""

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


PROBE_JS = r"""
'use strict';
class E2 extends Event {}
const req = new Request('https://example.com/a', { method: 'POST', body: 'hi' });
const resp = new Response('hello', { status: 201, statusText: 'Created' });
const ws = new WritableStream();
const ts = new TransformStream();
const mc = new MessageChannel();
const bc = new BroadcastChannel('q');
const td = new TextDecoder();

function tryAssign(fn) {
  try { fn(); return false; } catch (e) { return e instanceof TypeError; }
}

const own = {
  Request: Object.getOwnPropertyNames(req),
  Response: Object.getOwnPropertyNames(resp),
  WritableStream: Object.getOwnPropertyNames(ws),
  TransformStream: Object.getOwnPropertyNames(ts),
  MessageChannel: Object.getOwnPropertyNames(mc),
  BroadcastChannel: Object.getOwnPropertyNames(bc),
  TextDecoder: Object.getOwnPropertyNames(td),
  performance: Object.getOwnPropertyNames(performance),
};

const ctors = {
  Request: req.constructor.name,
  Response: resp.constructor.name,
  WritableStream: ws.constructor.name,
  TransformStream: ts.constructor.name,
  MessageChannel: mc.constructor.name,
  BroadcastChannel: bc.constructor.name,
  TextDecoder: td.constructor.name,
  performance: performance.constructor.name,
};

const readonlyChecks = {
  respStatus: tryAssign(() => { resp.status = 500; }),
  reqMethod: tryAssign(() => { req.method = 'GET'; }),
  wsLocked: tryAssign(() => { ws.locked = true; }),
  tdEncoding: tryAssign(() => { td.encoding = 'ascii'; }),
  bcName: tryAssign(() => { bc.name = 'other'; }),
  tsReadable: tryAssign(() => { ts.readable = null; }),
  mcPort1: tryAssign(() => { mc.port1 = null; }),
};

const spreadEmpty = {
  Request: Object.keys({ ...req }).length === 0,
  Response: Object.keys({ ...resp }).length === 0,
  WritableStream: Object.keys({ ...ws }).length === 0,
  TransformStream: Object.keys({ ...ts }).length === 0,
  MessageChannel: Object.keys({ ...mc }).length === 0,
  BroadcastChannel: Object.keys({ ...bc }).length === 0,
  TextDecoder: Object.keys({ ...td }).length === 0,
};

const e2 = new E2('a');
const bunFile = Bun.file('/tmp/home-1146-probe.txt');

// Functional checks
const reqText = await req.clone().text();
const respText = await resp.clone().text();
const decoded = td.decode(new Uint8Array([104, 105]));
const chunks = [];
const ws2 = new WritableStream({ write(c) { chunks.push(c); } });
const writer = ws2.getWriter();
await writer.write('ok');
await writer.close();

let mcReceived = null;
const mcPromise = new Promise(resolve => {
  mc.port1.onmessage = ev => { mcReceived = ev.data; resolve(); };
});
mc.port2.postMessage('ping');
await mcPromise;

const bc2 = new BroadcastChannel('q');
let bcReceived = null;
const bcPromise = new Promise(resolve => {
  bc2.onmessage = ev => { bcReceived = ev.data; resolve(); };
});
bc.postMessage('hello-bc');
await bcPromise;
bc.close();
bc2.close();
mc.port1.close();
mc.port2.close();

performance.mark('m1');
const markCount = performance.getEntriesByName('m1').length;
performance.clearMarks('m1');

process.stdout.write(JSON.stringify({
  own,
  ctors,
  readonlyChecks,
  spreadEmpty,
  e2InstanceOfE2: e2 instanceof E2,
  e2InstanceOfEvent: e2 instanceof Event,
  e2Type: e2.type,
  bunFileInstanceOfBlob: bunFile instanceof Blob,
  func: {
    reqUrl: req.url,
    reqMethod: req.method,
    reqText,
    respStatus: resp.status,
    respOk: resp.ok,
    respText,
    decoded,
    wsChunks: chunks,
    mcReceived,
    bcReceived,
    markCount,
  },
}));
"""


def verify_mode(label: str, args: list[str], cwd: Path, allow_empty_perf: bool) -> None:
    res = run_home(args, cwd)
    data = json.loads(res.stdout)
    for cls in ("Request", "Response", "WritableStream", "TransformStream", "MessageChannel", "BroadcastChannel", "TextDecoder"):
        assert_eq(data["own"][cls], [], f"{label} {cls} own properties")
        assert_eq(data["ctors"][cls], cls, f"{label} {cls} constructor name")
        assert_eq(data["spreadEmpty"][cls], True, f"{label} {cls} spread empty")
    perf_own = data["own"]["performance"]
    if allow_empty_perf:
        assert perf_own in ([], ["now"]), f"{label} performance own: {perf_own!r}"
    else:
        assert_eq(perf_own, ["now"], f"{label} performance own properties")
    assert_eq(data["ctors"]["performance"], "Performance", f"{label} performance ctor")
    for k, ok in data["readonlyChecks"].items():
        assert_eq(ok, True, f"{label} readonly {k}")
    assert_eq(data["e2InstanceOfE2"], True, f"{label} E2 instanceof E2")
    assert_eq(data["e2InstanceOfEvent"], True, f"{label} E2 instanceof Event")
    assert_eq(data["e2Type"], "a", f"{label} E2.type")
    assert_eq(data["bunFileInstanceOfBlob"], True, f"{label} Bun.file instanceof Blob")
    assert_eq(
        data["func"],
        {
            "reqUrl": "https://example.com/a",
            "reqMethod": "POST",
            "reqText": "hi",
            "respStatus": 201,
            "respOk": True,
            "respText": "hello",
            "decoded": "hi",
            "wsChunks": ["ok"],
            "mcReceived": "ping",
            "bcReceived": "hello-bc",
            "markCount": 1,
        },
        f"{label} functional behavior",
    )


def main() -> int:
    if not HOME_BIN.exists():
        print(f"error: home binary not found at {HOME_BIN}", file=sys.stderr)
        return 1
    with tempfile.TemporaryDirectory(prefix="home-web-1146-") as td:
        d = Path(td)
        p = d / "probe.mjs"
        p.write_text(PROBE_JS, encoding="utf-8")
        # Mode 1: home run (slim runtime)
        verify_mode("home run", ["run", str(p)], d, allow_empty_perf=True)
        print("PASS home run")
        # Mode 2: home -e (app_host + compat runtime)
        verify_mode("home -e", ["-e", PROBE_JS], d, allow_empty_perf=False)
        print("PASS home -e")
        # Mode 3: direct script invocation (app_host + compat runtime)
        verify_mode("home direct", [str(p)], d, allow_empty_perf=False)
        print("PASS home direct")

    # Existing smoke regressions
    for rel in (
        "packages/runtime/test/tool_modules/performance_clock.mjs",
        "packages/runtime/test/tool_modules/bun_file_contract.mjs",
    ):
        run_home(["run", str(ROOT / rel)], ROOT)
        print(f"PASS {rel}")

    print("All #1146 Web class own property, Event, and Bun.file suites passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
