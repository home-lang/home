#!/usr/bin/env python3
"""Exact CLI, build and repeated-watch controls for whole-program output suppression.

Uses installed TypeScript 5.7.3 and native 7.0.2; never downloads a compiler.
Run under scripts/run-bounded.pl, with the repository's admission guard.
Raw streams, inputs, emitted bytes, timestamps and build-info are retained.
Only watch clock decorations/blank separators are excluded from comparisons.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import selectors
import shutil
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group
import time


GOOD = 'export const x: number = 1;\n'
BAD = 'export const x: number = "wrong";\n'
OTHER = 'export const y: number = 2;\n'
SYNTAX = 'export const x = ;\n'
GLOBALS = ('Array', 'Boolean', 'CallableFunction', 'Function', 'IArguments',
           'NewableFunction', 'Number', 'Object', 'RegExp', 'String')
GLOBAL_DECLS = ''.join(f'interface {name}{"<T>" if name == "Array" else ""} {{}}\n'
                       for name in GLOBALS)
OPTIONS = {"strict": True, "noEmitOnError": True, "target": "ESNext", "module": "ESNext"}
MAPS = {"declaration": True, "sourceMap": True, "declarationMap": True}


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def save(path: Path, value: object) -> None:
    path.write_text(json.dumps(value, indent=2) + '\n')


def snapshot(directory: Path) -> dict:
    return {str(p.relative_to(directory)): {"sha256": digest(p), "mtime_ns": p.stat().st_mtime_ns}
            for p in directory.rglob('*') if p.is_file()}


def diagnostics(kind: str, engine: str, directory: Path) -> str:
    semantic = "main.ts(1,14): error TS2322: Type 'string' is not assignable to type 'number'.\n"
    if kind == 'semantic':
        return semantic
    if kind in ('syntax', 'syntax-multi'):
        result = 'main.ts(1,18): error TS1109: Expression expected.\n'
        # Classic continues semantic checking of the other source. Native and
        # Home stop at the syntax phase. Keep the complete versioned streams.
        if kind == 'syntax-multi' and engine == 'classic':
            result += semantic.replace('main.ts', 'other.ts')
        return result
    if kind == 'options':
        lines = (directory / 'tsconfig.json').read_text().splitlines()
        line = next(i + 1 for i, text in enumerate(lines) if '"declarationMap"' in text)
        return (f"tsconfig.json({line},5): error TS5069: Option 'declarationMap' cannot be specified "
                "without specifying option 'declaration' or option 'composite'.\n")
    if kind in ('missing', 'missing-main'):
        name = 'main.ts' if kind == 'missing-main' else 'missing.ts'
        return (f"error TS6053: File '{directory / name}' not found.\n"
                "  The file is in the program because:\n    Part of 'files' list in tsconfig.json\n")
    if kind == 'global':
        return ''.join(f"error TS2318: Cannot find global type '{name}'.\n" for name in GLOBALS)
    if kind == 'collision':
        return f"error TS5055: Cannot write file '{directory / 'main.js'}' because it would overwrite input file.\n"
    assert kind == 'clean', kind
    return ''


def setup(directory: Path, options: dict, files: dict, inherited: bool | None = None) -> set[str]:
    directory.mkdir(parents=True)
    config = {"compilerOptions": {**OPTIONS, **options}, "files": list(files)}
    if inherited is not None:
        save(directory / 'base.json', {"compilerOptions": {"noEmitOnError": inherited}})
        config['extends'] = './base.json'
        if 'noEmitOnError' not in options:
            del config['compilerOptions']['noEmitOnError']
    save(directory / 'tsconfig.json', config)
    for name, source in files.items():
        if source is not None:
            p = directory / name
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(source)
    return set(snapshot(directory)) | set(files)


def emitted(directory: Path, inputs: set[str]) -> dict[str, str]:
    return {name: (directory / name).read_bytes().decode('utf-8') for name in sorted(snapshot(directory))
            if name not in inputs and not name.endswith('.tsbuildinfo')}


def watch_payload(raw: str) -> str:
    # These are the exact clock prefixes printed by the installed controls.
    lines = [re.sub(r'^\d{1,2}:\d{2}:\d{2}(?: [AP]M)? - ', '', line)
             for line in raw.splitlines()]
    return '\n'.join(line for line in lines if line) + '\n'


def wait_cycle(process: subprocess.Popen, selector: selectors.BaseSelector) -> dict:
    chunks = {'stdout': b'', 'stderr': b''}
    deadline = time.monotonic() + 30
    settled = None
    while time.monotonic() < deadline:
        for key, _ in selector.select(.05):
            chunk = os.read(key.fileobj.fileno(), 65536)
            if chunk:
                chunks[key.data] += chunk
                settled = None
        if b'Watching for file changes.' in chunks['stdout']:
            # Home's initial summary precedes writes. Wait for the cycle's
            # writes to finish before hashing inputs or starting the next edit.
            settled = settled or time.monotonic()
            if time.monotonic() - settled >= .4:
                return {k: v.decode() for k, v in chunks.items()}
        if process.poll() is not None:
            raise AssertionError(('watch exited', process.returncode, chunks))
    raise AssertionError(('watch timeout', chunks))


def info_names(info: dict, key: str) -> set[str]:
    ids = []
    for entry in info.get(key, []):
        if key == 'root' and isinstance(entry, list):
            ids.extend(range(entry[0], entry[1] + 1))
        else:
            ids.append(entry[0] if isinstance(entry, list) else entry)
    return {Path(info['fileNames'][i - 1]).name for i in ids}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('home', 'classic', 'native', 'output'):
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--mode', choices=('project', 'build', 'watch', 'all'), default='all')
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True, exist_ok=False)
    compilers = {name: getattr(args, name).resolve() for name in ('home', 'classic', 'native')}
    report = {'compilers': {}, 'observations': [], 'failures': [], 'passed': False}
    for name, exe in compilers.items():
        result = _run_process_group([str(exe), '--version'], capture_output=True, text=True, timeout=15)
        report['compilers'][name] = {'path': str(exe), 'sha256': digest(exe),
                                     'version': result.stdout, 'stderr': result.stderr, 'exit': result.returncode}
        assert result.returncode == 0 and not result.stderr, result
        if name != 'home':
            assert result.stdout.strip() == ('Version 5.7.3' if name == 'classic' else 'Version 7.0.2'), result
    report['compilers']['classic']['implementation_sha256'] = digest(compilers['classic'].parent.parent / 'lib/_tsc.js')
    save(root / 'summary.json', report)

    def check(condition: bool, label: str) -> None:
        if not condition:
            report['failures'].append(label)

    def record(directory: Path, inputs: set[str], before: dict, run: dict, metadata: dict) -> dict:
        after = snapshot(directory)
        capture = root / 'captures' / Path(metadata['mode']) / metadata['case'] / metadata['engine'] / metadata.get('phase', 'run')
        capture.mkdir(parents=True)
        for name in after:
            target = capture / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(directory / name, target)
        row = {**metadata, **run, 'cwd': str(directory), 'before': before, 'after': after,
               'capture': str(capture.relative_to(root))}
        save(capture / 'run.json', row)
        report['observations'].append(row)
        for name in inputs:
            if (metadata['mode'] == 'build' and metadata['case'] == 'collision-ordinary'
                    and metadata['engine'] != 'home' and name == 'main.js'):
                # Both installed solution builders touch the blocked input
                # while advancing output timestamps after a partial emit.
                # Require unchanged bytes there; Home preserves its timestamp
                # as well. This exception is only for this measured control.
                check(before[name]['sha256'] == after[name]['sha256'] and
                      after[name]['mtime_ns'] > before[name]['mtime_ns'],
                      f'{metadata}: reference collision input bytes/timestamp')
            else:
                check(before.get(name) == after.get(name), f'{metadata}: modified input {name}')
        save(root / 'summary.json', report)
        return after

    # name, options, files, diagnostic kind, emitted source stems, CLI flags,
    # inherited noEmitOnError, pre-existing outputs to preserve on failure.
    cases = [
        ('valid', {}, {'main.ts': GOOD, 'other.ts': OTHER}, 'clean', ['main', 'other'], [], None, False),
        ('semantic', {}, {'main.ts': BAD, 'other.ts': OTHER}, 'semantic', [], [], None, False),
        ('syntax-multi', {}, {'main.ts': SYNTAX, 'other.ts': BAD}, 'syntax-multi', [], [], None, False),
        ('maps-valid', MAPS, {'main.ts': GOOD, 'other.ts': OTHER}, 'clean', ['main', 'other'], [], None, False),
        ('maps-relocated', {**MAPS, 'rootDir': '.', 'outDir': 'out', 'declarationDir': 'types'}, {'src/main.ts': GOOD}, 'clean', ['src/main'], [], None, False),
        ('maps-inline-unicode', {**MAPS, 'inlineSources': True}, {'main.ts': 'export const x: string = "😀";\r\nexport const y: number = 2;\r\n'}, 'clean', ['main'], [], None, False),
        ('maps-error-retains', MAPS, {'main.ts': BAD, 'other.ts': OTHER}, 'semantic', [], [], None, True),
        ('declaration-only', {'declaration': True, 'emitDeclarationOnly': True}, {'main.ts': GOOD}, 'clean', ['main'], [], None, False),
        ('declaration-only-error', {'declaration': True, 'emitDeclarationOnly': True}, {'main.ts': BAD, 'other.ts': OTHER}, 'semantic', [], [], None, False),
        ('options', {'declarationMap': True}, {'main.ts': GOOD, 'other.ts': OTHER}, 'options', [], [], None, False),
        ('missing', {}, {'main.ts': GOOD, 'missing.ts': None}, 'missing', [], [], None, False),
        ('global-multi', {'noLib': True}, {'main.ts': GOOD, 'other.ts': OTHER}, 'global', [], [], None, False),
        ('global-provided', {'noLib': True}, {'main.ts': GOOD, 'globals.d.ts': GLOBAL_DECLS}, 'clean', ['main'], [], None, False),
        ('collision', {'allowJs': True}, {'main.js': 'export const x = 1;\n', 'other.ts': OTHER}, 'collision', [], [], None, False),
        ('collision-ordinary', {'allowJs': True, 'noEmitOnError': False}, {'main.js': 'export const x = 1;\n', 'other.ts': OTHER}, 'collision', ['other'], [], None, False),
        ('ordinary', {'noEmitOnError': False}, {'main.ts': BAD, 'other.ts': OTHER}, 'semantic', ['main', 'other'], [], None, False),
        ('no-emit-error', {'noEmit': True}, {'main.ts': BAD, 'other.ts': OTHER}, 'semantic', [], [], None, False),
        ('no-emit-clean', {'noEmit': True}, {'main.ts': GOOD}, 'clean', [], [], None, False),
        ('inherit-on', {}, {'main.ts': BAD}, 'semantic', [], [], True, False),
        ('child-disable', {'noEmitOnError': False}, {'main.ts': BAD}, 'semantic', ['main'], [], True, False),
        ('child-enable', {'noEmitOnError': True}, {'main.ts': BAD}, 'semantic', [], [], False, False),
        ('cli-enable', {'noEmitOnError': False}, {'main.ts': BAD}, 'semantic', [], ['--noEmitOnError', 'true'], None, False),
        ('cli-disable', {}, {'main.ts': BAD}, 'semantic', ['main'], ['--noEmitOnError', 'false'], True, False),
    ]
    modes = ('project', 'build') if args.mode == 'all' else (() if args.mode == 'watch' else (args.mode,))
    for mode in modes:
        for case, options, files, kind, stems, flags, inherited, stale in cases:
            # --build intentionally rejects ordinary compiler overrides.
            if mode == 'build' and flags:
                continue
            outputs = {}
            for engine, exe in compilers.items():
                directory = root / mode / case / engine
                inputs = setup(directory, options, files, inherited)
                if stale:
                    for name in ('main.js', 'main.js.map', 'main.d.ts', 'main.d.ts.map'):
                        (directory / name).write_text('retained ' + name + '\n')
                before = snapshot(directory)
                command = [str(exe), '-p' if mode == 'project' else '--build', 'tsconfig.json', '--pretty', 'false', *flags]
                result = _run_process_group(command, cwd=directory, capture_output=True, timeout=45)
                stdout, stderr = result.stdout.decode(), result.stderr.decode()
                label = f'{mode}/{case}/{engine}'
                after = record(directory, inputs, before, {'command': command, 'exit': result.returncode,
                    'stdout': stdout, 'stderr': stderr}, {'mode': mode, 'case': case, 'engine': engine})
                expected_exit = 0 if kind == 'clean' else (2 if stems and kind != 'collision' else 1)
                if mode == 'build' and engine == 'classic' and kind == 'semantic' and stems:
                    expected_exit = 1  # 5.7's builder exits 1 after emitting; native 7/Home exit 2.
                if options.get('noEmit') and kind != 'clean' and mode == 'project' and engine != 'native':
                    expected_exit = 2  # The installed classic/native versions differ here.
                check(result.returncode == expected_exit, f'{label}: exit {result.returncode}, expected {expected_exit}')
                check(stdout == diagnostics(kind, engine, directory) and stderr == '', f'{label}: complete diagnostic streams')
                expected = []
                for stem in stems:
                    js_stem = str(Path(options.get('outDir', '.')) / stem)
                    dts_stem = str(Path(options.get('declarationDir', options.get('outDir', '.'))) / stem)
                    if not options.get('emitDeclarationOnly'):
                        expected += [js_stem + '.js']
                        if options.get('sourceMap'):
                            expected += [js_stem + '.js.map']
                    if options.get('declaration'):
                        expected += [dts_stem + '.d.ts']
                        if options.get('declarationMap'):
                            expected += [dts_stem + '.d.ts.map']
                if stale:
                    expected = ['main.js', 'main.js.map', 'main.d.ts', 'main.d.ts.map']
                    for name in expected:
                        check(before[name] == after.get(name), f'{label}: rewrote retained {name}')
                outputs[engine] = emitted(directory, inputs)
                check(sorted(outputs[engine]) == sorted(expected), f'{label}: output selection {list(outputs[engine])}, expected {sorted(expected)}')
                info_paths = [name for name in after if name.endswith('.tsbuildinfo')]
                info_path = str(Path(options.get('outDir', '.')) / 'tsconfig.tsbuildinfo')
                check(info_paths == ([info_path] if mode == 'build' else []), f'{label}: build-info selection {info_paths}')
                if mode == 'build':
                    info = json.loads((directory / info_path).read_text())
                    check(bool(info.get('errors') or info.get('semanticErrors')) == (kind != 'clean'), f'{label}: build-info error state')
            check(outputs['home'] == outputs['classic'] == outputs['native'], f'{mode}/{case}: exact emitted bytes differ')
            save(root / 'summary.json', report)
            print(mode, case, 'checked', flush=True)

    if args.mode in ('all', 'watch'):
        for case in ('incremental', 'maps', 'collision', 'options', 'global', 'cli-enable', 'cli-disable', 'no-emit'):
            phase_outputs = {}
            for engine, exe in compilers.items():
                directory = root / 'watch' / case / engine
                options, files, flags = {}, {'main.ts': BAD, 'other.ts': OTHER}, []
                if case == 'incremental':
                    options['composite'] = True
                elif case == 'maps':
                    options.update(MAPS)
                elif case == 'collision':
                    options['allowJs'] = True
                    files = {'main.js': 'export const x = 1;\n', 'other.ts': OTHER}
                elif case == 'options':
                    options['declarationMap'] = True
                    files['main.ts'] = GOOD
                elif case == 'global':
                    options['noLib'] = True
                    files['main.ts'] = GOOD
                elif case == 'cli-enable':
                    options['noEmitOnError'] = False
                    flags = ['--noEmitOnError', 'true']
                elif case == 'cli-disable':
                    flags = ['--noEmitOnError', 'false']
                elif case == 'no-emit':
                    options['noEmit'] = True
                inputs = setup(directory, options, files, True if case == 'cli-disable' else None)
                phases = ['initial', 'corrected', 'changed-error', 'recovered']
                if case in ('incremental', 'maps'):
                    phases += ['syntax-error', 'syntax-recovered', 'missing-root', 'restored']
                if case in ('collision', 'options', 'global'):
                    phases = ['initial', 'changed', 'changed-again']
                command = [str(exe), '-p', 'tsconfig.json', '--watch', '--pretty', 'false', '--preserveWatchOutput', *flags]
                process = subprocess.Popen(command, cwd=directory, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                           start_new_session=True, bufsize=0)
                selector = selectors.DefaultSelector()
                selector.register(process.stdout, selectors.EVENT_READ, 'stdout')
                selector.register(process.stderr, selectors.EVENT_READ, 'stderr')
                previous_outputs = {}
                try:
                    for phase in phases:
                        source = directory / 'main.ts'
                        if phase in ('corrected', 'recovered', 'syntax-recovered', 'restored'):
                            source.write_text(GOOD)
                        elif phase == 'changed-error':
                            source.write_text(BAD)
                        elif phase == 'syntax-error':
                            source.write_text(SYNTAX)
                        elif phase == 'missing-root':
                            source.unlink()
                        elif phase in ('changed', 'changed-again'):
                            (directory / 'other.ts').write_text(OTHER.replace('2', '3' if phase == 'changed' else '4'))
                        before = snapshot(directory)
                        run = wait_cycle(process, selector)
                        after = record(directory, inputs, before, {**run, 'command': command, 'alive': process.poll() is None},
                                       {'mode': 'watch', 'case': case, 'engine': engine, 'phase': phase})
                        label = f'watch/{case}/{engine}/{phase}'
                        kind = {'collision': 'collision', 'options': 'options', 'global': 'global'}.get(case, 'clean')
                        if case not in ('collision', 'options', 'global'):
                            kind = ('semantic' if phase in ('initial', 'changed-error') else
                                    'syntax' if phase == 'syntax-error' else 'missing-main' if phase == 'missing-root' else 'clean')
                        diag = diagnostics(kind, engine, directory)
                        count = diag.count('error TS')
                        start = ('Starting compilation in watch mode...' if phase == 'initial' else
                                 'File change detected. Starting incremental compilation...')
                        expected = start + '\n' + diag + f'Found {count} error{"" if count == 1 else "s"}. Watching for file changes.\n'
                        # The native SDK can receive multiple filesystem
                        # notifications for one write. Compare every complete
                        # cycle exactly, retaining all raw output as evidence.
                        repeats = (1, 2, 3) if engine == 'native' else (1,)
                        check(any(watch_payload(run['stdout']) == expected * n for n in repeats) and not run['stderr'], f'{label}: complete watch streams')
                        out = emitted(directory, inputs)
                        suppress = kind != 'clean' and case != 'cli-disable'
                        if suppress or case == 'no-emit':
                            check(out == previous_outputs, f'{label}: suppressed output bytes/selection changed')
                            for name in out:
                                check(before.get(name) == after.get(name), f'{label}: suppressed output timestamp changed: {name}')
                        else:
                            suffixes = ['.js', '.d.ts'] if case == 'incremental' else ['.js', '.d.ts', '.js.map', '.d.ts.map'] if case == 'maps' else ['.js']
                            check(sorted(out) == sorted(stem + suffix for stem in ('main', 'other') for suffix in suffixes), f'{label}: output selection')
                        check(('tsconfig.tsbuildinfo' in after) == (case == 'incremental'), f'{label}: build-info presence')
                        if case == 'incremental':
                            info = json.loads((directory / 'tsconfig.tsbuildinfo').read_text())
                            roots = {'other.ts'} if phase == 'missing-root' else {'main.ts', 'other.ts'}
                            check(info_names(info, 'root') == roots, f'{label}: build-info roots')
                            pending = ({'main.ts', 'other.ts'} if phase == 'initial' else {'main.ts'}
                                       if phase == 'changed-error' or (phase == 'syntax-error' and engine != 'native') else set())
                            check(info_names(info, 'affectedFilesPendingEmit') == pending, f'{label}: pending emit')
                            records = [d for entry in info.get('semanticDiagnosticsPerFile', [])
                                       if isinstance(entry, list) for d in entry[1]]
                            codes = [d['code'] for d in records]
                            check(codes == ([2322] if kind == 'semantic' else []), f'{label}: persisted diagnostics {codes}')
                            expected_errors = kind != 'clean' if engine == 'home' else kind in ('syntax', 'missing-main')
                            check(bool(info.get('errors')) == expected_errors, f'{label}: build-info errors')
                            signatures = info_names(info, 'emitSignatures')
                            wanted = {'main.ts', 'other.ts'} if phase == 'initial' else {'main.ts'} if phase == 'syntax-error' and engine == 'classic' else set()
                            check(signatures == wanted, f'{label}: retained emit signatures')
                        phase_outputs.setdefault(phase, {})[engine] = out
                        previous_outputs = out
                        save(root / 'summary.json', report)
                        print('watch', case, engine, phase, 'checked', flush=True)
                finally:
                    process.terminate()
                    try:
                        process.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()
                    selector.close()
                    process.stdout.close()
                    process.stderr.close()
            for phase, outputs in phase_outputs.items():
                check(outputs['home'] == outputs['classic'] == outputs['native'], f'watch/{case}/{phase}: exact emitted bytes differ')
            save(root / 'summary.json', report)
    report['passed'] = not report['failures']
    save(root / 'summary.json', report)
    if report['failures']:
        raise SystemExit('\n'.join(report['failures']))
    print(f"All {len(report['observations'])} integration observations passed")


if __name__ == '__main__':
    main()
