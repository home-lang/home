#!/usr/bin/env python3
"""Copy the pinned, released TypeScript libraries and generate their metadata.

The inputs are declarations and the pinned compiler option map. No compiler
runtime is copied into Home. Run with --check to verify the committed files
without changing them.
"""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import re
import tarfile

VERSION = "7.0.2"
COMMIT = "2bd066d87f5bafd315be9f40889d0a60b9e58e0b"
OPTION_MAP_BLOB = "787522a056f10f6fdd8147d825412c8c8e70f664"
LICENSE_SHA = "a7d00bfd54525bc694b6e32f64c7ebcf5e6b7ae3657be5cc12767bce74654a47"
PACKAGE_INTEGRITY = "sha512-gowzar9MwS/aRWp6f3a4KUqzRjAZjOsmGNCM6LcTgXum+dBfgsBVMN+AgvOCCbguXyick6LJhpBszxMebJ8syA=="


def canonical_legal_text(data: bytes) -> bytes:
    lines = data.replace(b"\r\n", b"\n").split(b"\n")
    return b"\n".join(line.rstrip(b" \t") for line in lines).rstrip(b"\n") + b"\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-package", type=Path, required=True)
    parser.add_argument("--reference-archive", type=Path, required=True)
    parser.add_argument("--option-map", type=Path, required=True)
    parser.add_argument("--output", type=Path, default=Path(__file__).resolve().parents[1] / "packages/ts_checker/src")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    package = args.reference_package
    info = json.loads((package / "package.json").read_text())
    assert info["version"] == VERSION and info["gitHead"] == COMMIT
    license_data = (package / "LICENSE").read_bytes()
    assert hashlib.sha256(license_data).hexdigest() == LICENSE_SHA
    option_data = args.option_map.read_bytes()
    assert hashlib.sha1(b"blob " + str(len(option_data)).encode() + b"\0" + option_data).hexdigest() == OPTION_MAP_BLOB
    option_text = option_data.decode()
    start = option_text.index("var LibMap =")
    end = option_text.index("\n})", start)
    pairs = re.findall(r'\{Key: "([^"]+)", Value: "([^"]+)"\}', option_text[start:end])
    aliases = dict(pairs)
    assert len(pairs) == len(aliases) == 107
    libraries = {p.name: p for p in sorted((package / "lib").glob("lib*.d.ts"))}
    assert len(libraries) == 108 and all(file in libraries for file in aliases.values())
    archive = args.reference_archive.read_bytes()
    assert "sha512-" + base64.b64encode(hashlib.sha512(archive).digest()).decode() == PACKAGE_INTEGRITY
    with tarfile.open(args.reference_archive) as bundle:
        assert bundle.extractfile("package/LICENSE").read() == license_data
        for name, path in libraries.items():
            assert bundle.extractfile("package/lib/" + name).read() == path.read_bytes(), name
    names = list(libraries)
    indexes = {name: index for index, name in enumerate(names)}
    refs = {}
    for name, path in libraries.items():
        referenced = re.findall(r'^/// <reference lib="([^"]+)"\s*/>', path.read_text(), re.M)
        assert all(ref.lower() in aliases for ref in referenced), name
        refs[name] = [aliases[ref.lower()] for ref in referenced]
    closures = {}
    for name in names:
        seen = set()
        pending = [name]
        while pending:
            current = pending.pop()
            if current in seen:
                continue
            seen.add(current)
            pending.extend(refs[current])
        closures[name] = seen
    # Full filenames accepted by GetLibFileName are precisely LibMap values.
    # Convenience files such as lib.es6.d.ts are resolved inputs, not options.
    options = {**aliases, **{file: file for file in aliases.values()}}
    words = (len(names) + 63) // 64
    allowed_values = ", ".join("'" + name + "'" for name, _ in pairs)
    lines = [".{", f"    .version = 1,", f"    .reference_version = {json.dumps(VERSION)},",
             f"    .reference_commit = {json.dumps(COMMIT)},",
             f"    .allowed_values = {json.dumps(allowed_values)},", "    .nodes = .{"]
    for name in names:
        bits = [0] * words
        for included in closures[name]:
            index = indexes[included]
            bits[index // 64] |= 1 << (index % 64)
        text = ", ".join(f"0x{word:016x}" for word in bits)
        lines.append(f"        .{{ .file = {json.dumps(name)}, .closure = .{{ {text} }} }},")
    lines.extend(["    },", "    .options = .{"])
    for key, file in sorted(options.items()):
        lines.append(f"        .{{ .name = {json.dumps(key)}, .file_index = {indexes[file]}, .compiler_option = {str(key in aliases).lower()} }},")
    lines.extend(["    },", "}", ""])
    manifest = dict(version=1, referenceVersion=VERSION, referenceCommit=COMMIT,
                    optionMap=dict(path="internal/tsoptions/enummaps.go", gitBlob=OPTION_MAP_BLOB,
                                   sha256=hashlib.sha256(option_data).hexdigest()),
                    packageIntegrity=PACKAGE_INTEGRITY,
                    licenseSHA256=LICENSE_SHA,
                    libraries={name: dict(sha256=hashlib.sha256(path.read_bytes()).hexdigest(), references=refs[name])
                               for name, path in libraries.items()})
    outputs = {
        "library_graph.zon": "\n".join(lines).encode(),
        "library_graph.LICENSE": license_data,
        "library_graph.NOTICE": (
            "TypeScript standard-library declarations, dependency and compiler-option metadata\n"
            "Copyright (c) Microsoft Corporation. All rights reserved.\n"
            "Derived from TypeScript 7.0.2 declarations and TypeScript-Go option mappings\n"
            f"at https://github.com/microsoft/typescript-go/tree/{COMMIT}.\n"
            "Licensed under Apache-2.0; see library_graph.LICENSE.\n"
            "The declarations in libraries/ are unmodified copies; the graph retains option names,\n"
            "file names and declared dependency relationships.\n"
        ).encode(),
    }
    legal_sources = {"LICENSE": LICENSE_SHA}
    for notice_name in ("NOTICE", "NOTICE.txt"):
        notice = package / notice_name
        if not notice.exists():
            continue
        with tarfile.open(args.reference_archive) as bundle:
            original_notice = bundle.extractfile("package/" + notice_name).read()
        assert notice.read_bytes() == original_notice
        outputs["library_graph.NOTICE"] += b"\n" + original_notice
        legal_sources[notice_name] = hashlib.sha256(original_notice).hexdigest()
    for name in ("library_graph.LICENSE", "library_graph.NOTICE"):
        original = outputs[name]
        outputs[name] = canonical_legal_text(original)
        assert original.split() == outputs[name].split(), name
    manifest["legalText"] = dict(
        normalization="LF line endings, no trailing horizontal whitespace, one final newline",
        sourceSHA256=legal_sources,
        outputSHA256={name: hashlib.sha256(outputs[name]).hexdigest()
                      for name in ("library_graph.LICENSE", "library_graph.NOTICE")},
    )
    outputs["library_graph.inputs.json"] = (json.dumps(manifest, indent=2) + "\n").encode()
    outputs.update({"libraries/" + name: path.read_bytes() for name, path in libraries.items()})
    if args.check:
        committed = {"libraries/" + p.name for p in (args.output / "libraries").iterdir()}
        assert committed <= outputs.keys(), committed - outputs.keys()
    else:
        (args.output / "libraries").mkdir(exist_ok=True)
    for name, data in outputs.items():
        path = args.output / name
        if args.check:
            assert path.read_bytes() == data, name
        else:
            path.write_bytes(data)
    print(json.dumps(dict(libraries=len(names), options=len(options), referenceEdges=sum(map(len, refs.values())), checked=args.check)))


if __name__ == "__main__":
    main()
