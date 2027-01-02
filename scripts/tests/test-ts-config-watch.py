#!/usr/bin/env python3
"""Exact installed-SDK controls for live project configuration reload in watch mode.

Run sequentially under the repository memory guard. Uses installed TypeScript
5.7.3 and native 7.0.2, without downloading dependencies. Retains raw streams,
source/output bytes, timestamps and build-info for every revision.
"""
from __future__ import annotations
import argparse
import importlib.util
import json
import os
from pathlib import Path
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

spec = importlib.util.spec_from_file_location('emit_controls', Path(__file__).with_name('test-ts-no-emit-on-error-integration.py'))
controls = importlib.util.module_from_spec(spec)
spec.loader.exec_module(controls)
GOOD, BAD, OTHER = controls.GOOD, controls.BAD, controls.OTHER
snapshot, digest, save, info_names = controls.snapshot, controls.digest, controls.save, controls.info_names
CASES = ('root-options', 'inherit', 'inherit-cli', 'inherit-cli-off', 'paths-roots',
         'broken-root', 'missing-base', 'replace-base')


def publish(path: Path, content: str) -> None:
    data = content.encode()
    if path.exists() and path.read_bytes() == data:
        return
    temporary = path.with_name(path.name + '.tmp')
    temporary.write_bytes(data)
    os.replace(temporary, path)


CHANGED = 'File change detected. Starting incremental compilation...\n'
END = 'Watching for file changes.\n'


def is_reference_stream(payload: str, stale: str, expected: str) -> bool:
    """Whether a reference compiler printed `expected`, allowing for late events.

    Several file events can follow one publication. TypeScript then repeats a
    complete cycle, and the last ones for the previous state may only appear
    after the next edit. Every byte of each cycle is still compared.
    """
    cycles = [cycle + END for cycle in payload.split(END)[:-1]]
    if not cycles or ''.join(cycles) != payload:
        return False
    first = cycles.index(expected) if expected in cycles else len(cycles)
    later = expected.replace('Starting compilation in watch mode...\n', CHANGED)
    return first < len(cycles) <= 8 and all(cycle == stale for cycle in cycles[:first]) and all(cycle == later for cycle in cycles[first + 1:])


def wait(process: subprocess.Popen, selector: selectors.BaseSelector, quiet: bool = False, done=None) -> dict:
    chunks = {'stdout': b'', 'stderr': b''}
    deadline = time.monotonic() + (2 if quiet else 30)
    settled = None
    while time.monotonic() < deadline:
        for key, _ in selector.select(.05):
            data = os.read(key.fileobj.fileno(), 65536)
            if data:
                chunks[key.data] += data
                settled = None
        if process.poll() is not None:
            return {**{k: v.decode() for k, v in chunks.items()}, 'exit': process.returncode}
        if not quiet and b'Watching for file changes.' in chunks['stdout']:
            settled = settled or time.monotonic()
            waited = time.monotonic() - settled
            # Without `done`, or long after it should have held, take what came.
            if waited > .6 and (done is None or waited > 8 or done(chunks['stdout'].decode())):
                return {k: v.decode() for k, v in chunks.items()}
    return {**{k: v.decode() for k, v in chunks.items()}, **({} if quiet else {'timeout': True})}


def expected_diagnostics(case: str, phase: str, engine: str, directory: Path) -> str:
    if case in ('inherit', 'inherit-cli', 'inherit-cli-off') or (case == 'root-options' and phase in ('initial', 'ordinary', 'suppress', 'noemit')):
        return "main.ts(1,14): error TS2322: Type 'string' is not assignable to type 'number'.\n"
    if case == 'root-options' and phase == 'option-error':
        lines = (directory / 'tsconfig.json').read_text().splitlines()
        # Classic TypeScript reports both keys; TypeScript 7 and Home only the first.
        keys = ('declaration', 'declarationMap') if engine == 'classic' else ('declaration',)
        return ''.join(f"tsconfig.json({next(i + 1 for i, line in enumerate(lines) if chr(34) + key + chr(34) + ':' in line)},5): error TS5069: Option 'declarationMap' cannot be specified without specifying option 'declaration' or option 'composite'.\n" for key in keys)
    if case in ('broken-root', 'missing-base') and phase == 'malformed':
        path = 'tsconfig.json' if case == 'broken-root' else 'base.json'
        result = f'{path}(1,20): error TS1109: Expression expected.\n'
        if case == 'broken-root':
            result += f"{path}(1,20): error TS5024: Compiler option 'compilerOptions' requires a value of type object.\n"
        if engine != 'classic':
            result += f"{path}(1,21): error TS1328: Property value can only be string literal, numeric literal, 'true', 'false', 'null', object literal or array literal.\n"
        return result + f"{path}(1,21): error TS1005: '}}' expected.\n"
    if case == 'missing-base' and phase == 'malformed-options':
        column = len('{"compilerOptions":{"noEmit":true}') + 1
        return f"base.json(1,{column}): error TS1005: '}}' expected.\n"
    if case in ('broken-root', 'missing-base') and phase == 'deleted':
        path = 'tsconfig.json' if case == 'broken-root' else 'base.json'
        return f"error TS5083: Cannot read file '{directory / path}'.\n"
    return ''


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('home', 'classic', 'native', 'output'):
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--case', choices=CASES, action='append')
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True, exist_ok=False)
    shutil.copyfile(__file__, root / 'runner.py')
    report = {'compilers': {}, 'observations': [], 'failures': [], 'passed': False}
    engines = {name: getattr(args, name).resolve() for name in ('home', 'classic', 'native')}
    for name, exe in engines.items():
        version = _run_process_group([str(exe), '--version'], capture_output=True, text=True, timeout=15)
        assert version.returncode == 0 and not version.stderr
        if name != 'home':
            assert version.stdout.strip() == ('Version 5.7.3' if name == 'classic' else 'Version 7.0.2')
        report['compilers'][name] = {'path': str(exe), 'sha256': digest(exe), 'version': version.stdout}
    report['compilers']['classic']['implementation_sha256'] = digest(engines['classic'].parent.parent / 'lib/_tsc.js')

    def check(value: bool, label: str) -> None:
        if not value:
            report['failures'].append(label)

    for case in args.case or CASES:
        compared = {}
        for engine, exe in engines.items():
            directory = root / case / engine
            directory.mkdir(parents=True)
            options = {'strict': True, 'target': 'ESNext', 'module': 'ESNext', 'noEmitOnError': True,
                       'incremental': True, 'declaration': True}
            config = {'compilerOptions': options, 'files': ['main.ts', 'other.ts']}
            base = {'compilerOptions': {'noEmitOnError': True}}
            if case.startswith('inherit') or case in ('missing-base', 'replace-base'):
                config['extends'] = './base.json'
                del options['noEmitOnError']
            if case == 'paths-roots':
                options.update({'rootDir': '.', 'outDir': 'out-a', 'declarationDir': 'types-a',
                                'sourceMap': True, 'declarationMap': True})
                config['files'] = ['main.ts']
            source = BAD if case.startswith('inherit') or case == 'root-options' else GOOD
            publish(directory / 'main.ts', source)
            publish(directory / 'other.ts', OTHER)
            if case == 'replace-base':
                publish(directory / 'second.json', json.dumps({'compilerOptions': {'noEmitOnError': False}}))

            def save_config() -> None:
                publish(directory / 'tsconfig.json', json.dumps(config, indent=2) + '\n')
                if 'extends' in config:
                    publish(directory / 'base.json', json.dumps(base, indent=2) + '\n')

            save_config()
            inputs = set(snapshot(directory))
            phases = {
                'root-options': ['initial', 'ordinary', 'suppress', 'noemit', 'clean', 'resume', 'option-error', 'option-recover'],
                'inherit': ['initial', 'base-off', 'base-on', 'child-off', 'child-on'],
                'inherit-cli': ['initial', 'base-off', 'base-on', 'child-off', 'child-on'],
                'inherit-cli-off': ['initial', 'base-off', 'base-on', 'child-off', 'child-on'],
                'paths-roots': ['initial', 'relocate', 'add-root', 'remove-root', 'retired-source', 'move-info'],
                'broken-root': ['initial', 'malformed', 'repaired', 'deleted', 'restored'],
                'missing-base': ['initial', 'deleted', 'restored', 'malformed', 'malformed-options', 'repaired'],
                'replace-base': ['initial', 'replace', 'retired-base', 'active-base', 'repeated-replace', 'retired-second'],
            }[case]
            flags = ['--noEmitOnError', 'true'] if case == 'inherit-cli' else ['--noEmitOnError', 'false'] if case == 'inherit-cli-off' else []
            command = [str(exe), '-p', 'tsconfig.json', '--watch', '--pretty', 'false', '--preserveWatchOutput', *flags]
            initial_before = snapshot(directory)
            process = subprocess.Popen(command, cwd=directory, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                       start_new_session=True, bufsize=0)
            selector = selectors.DefaultSelector()
            selector.register(process.stdout, selectors.EVENT_READ, 'stdout')
            selector.register(process.stderr, selectors.EVENT_READ, 'stderr')
            previous_outputs = {}
            stale_stream = ''
            expected_files = set()
            try:
                for phase in phases:
                    # The watcher may rebuild immediately after publication.
                    before = initial_before if phase == 'initial' else snapshot(directory)
                    if phase == 'ordinary': options['noEmitOnError'] = False
                    if phase == 'suppress': options['noEmitOnError'] = True
                    if phase == 'noemit': options['noEmit'] = True
                    if phase == 'clean': publish(directory / 'main.ts', GOOD)
                    if phase == 'resume': options['noEmit'] = False
                    if phase == 'option-error': options.update({'declaration': False, 'declarationMap': True})
                    if phase == 'option-recover': options['declaration'] = True
                    if phase.startswith('base-'): base['compilerOptions']['noEmitOnError'] = phase == 'base-on'
                    if phase.startswith('child-'): options['noEmitOnError'] = phase == 'child-on'
                    if phase == 'relocate': options.update({'outDir': 'out-b', 'declarationDir': 'types-b'})
                    if phase == 'add-root': config['files'] = ['main.ts', 'other.ts']
                    if phase == 'remove-root': config['files'] = ['other.ts']
                    if phase == 'retired-source': publish(directory / 'main.ts', BAD)
                    if phase == 'move-info': options['tsBuildInfoFile'] = 'state/build.tsbuildinfo'
                    if phase == 'replace': config['extends'] = './second.json'
                    if phase == 'retired-base': publish(directory / 'base.json', '{"compilerOptions":{"noEmit":true}}')
                    if phase == 'active-base': publish(directory / 'second.json', '{"compilerOptions":{"noEmitOnError":true}}')
                    if phase == 'repeated-replace': config['extends'] = './base.json'; base['compilerOptions'] = {'noEmitOnError': True}
                    if phase == 'retired-second': publish(directory / 'second.json', '{"compilerOptions":{"noEmit":true}}')
                    quiet = phase in ('retired-source', 'retired-base', 'retired-second')
                    if phase in ('malformed', 'malformed-options', 'deleted'):
                        path = directory / ('base.json' if case == 'missing-base' else 'tsconfig.json')
                        if phase == 'deleted': path.unlink()
                        else: publish(path, '{"compilerOptions":{"noEmit":true}' if phase == 'malformed-options' else '{"compilerOptions": ')
                    elif phase != 'initial' and not quiet and phase not in ('active-base', 'clean'):
                        save_config()
                    authored_before = snapshot(directory)
                    diag = expected_diagnostics(case, phase, engine, directory)
                    count = diag.count('error TS')
                    if quiet:
                        expected_stream = ''
                    elif case == 'broken-root' and phase == 'deleted':
                        expected_stream = diag + ('' if engine == 'classic' else 'Found 1 error. ' + END)
                    else:
                        header = 'Starting compilation in watch mode...\n' if phase == 'initial' else CHANGED
                        expected_stream = header + diag + f'Found {count} error{"" if count == 1 else "s"}. ' + END
                    matches = lambda text: is_reference_stream(controls.watch_payload(text), stale_stream, expected_stream)
                    run = wait(process, selector, quiet, matches if engine != 'home' else None)
                    after = snapshot(directory)
                    label = f'{case}/{engine}/{phase}'
                    capture = root / 'captures' / case / engine / phase
                    capture.mkdir(parents=True)
                    for name in after:
                        target = capture / name
                        target.parent.mkdir(parents=True, exist_ok=True)
                        shutil.copyfile(directory / name, target)
                    row = {'case': case, 'engine': engine, 'phase': phase, 'cwd': str(directory), 'command': command,
                           **run, 'before': before, 'authored_before': authored_before, 'after': after, 'capture': str(capture.relative_to(root))}
                    save(capture / 'run.json', row)
                    report['observations'].append(row)
                    for name in inputs:
                        check(authored_before.get(name) == after.get(name), f'{label}: modified input {name}')
                    check(not run['stderr'] and not run.get('timeout'), f'{label}: stderr/timeout')
                    payload = controls.watch_payload(run['stdout']) if run['stdout'] else ''
                    # Home prints each cycle exactly once.
                    check(payload == expected_stream or (engine != 'home' and not quiet and matches(run['stdout'])), f'{label}: complete watch stream')
                    if not quiet:
                        stale_stream = expected_stream.replace('Starting compilation in watch mode...\n', CHANGED)
                    terminal = case == 'broken-root' and phase == 'deleted' and engine == 'classic'
                    check(run.get('exit') == (1 if terminal else None), f'{label}: process lifetime/status')
                    suppressed = (case == 'inherit-cli' or (case == 'inherit' and phase in ('initial', 'base-on', 'child-on')) or
                                  (case == 'root-options' and phase in ('initial', 'suppress', 'noemit', 'clean', 'option-error')) or
                                  (case == 'broken-root' and phase == 'deleted'))
                    outputs = controls.emitted(directory, inputs)
                    if suppressed or quiet:
                        check(outputs == previous_outputs, f'{label}: retained output bytes/file set')
                        for name in outputs:
                            check(before.get(name) == after.get(name), f'{label}: retained output timestamp {name}')
                    if not suppressed and not quiet:
                        for filename in config['files']:
                            stem = Path(filename).stem
                            js_dir = options.get('outDir', '.')
                            dts_dir = options.get('declarationDir', js_dir)
                            expected_files.add(str(Path(js_dir) / (stem + '.js')))
                            if options.get('declaration'):
                                expected_files.add(str(Path(dts_dir) / (stem + '.d.ts')))
                            if options.get('sourceMap'):
                                expected_files.add(str(Path(js_dir) / (stem + '.js.map')))
                            if options.get('declarationMap'):
                                expected_files.add(str(Path(dts_dir) / (stem + '.d.ts.map')))
                    check(set(outputs) == expected_files, f'{label}: output selection {list(outputs)} expected {sorted(expected_files)}')
                    infos = sorted(name for name in after if name.endswith('.tsbuildinfo'))
                    if case == 'broken-root' and phase in ('malformed', 'deleted'):
                        for name in infos:
                            check(before.get(name) == after.get(name), f'{label}: retained build-info bytes/timestamp {name}')
                    active_info = options.get('tsBuildInfoFile', str(Path(options.get('outDir', '.')) / 'tsconfig.tsbuildinfo'))
                    if not (case == 'broken-root' and phase in ('malformed', 'deleted')):
                        check(active_info in infos, f'{label}: current build-info missing')
                        if active_info in infos:
                            info = json.loads((directory / active_info).read_text())
                            roots = {Path(name).name for name in config['files']}
                            check(info_names(info, 'root') == roots, f'{label}: build-info roots')
                            pending = info_names(info, 'affectedFilesPendingEmit')
                            wanted_pending = roots if suppressed or (case == 'root-options' and phase == 'clean') else set()
                            check(pending == wanted_pending, f'{label}: pending outputs {pending}, expected {wanted_pending}')
                            records = [d for entry in info.get('semanticDiagnosticsPerFile', []) if isinstance(entry, list) for d in entry[1]]
                            check([d['code'] for d in records] == ([2322] if 'TS2322' in diag else []), f'{label}: saved semantic diagnostics')
                            expected_errors = bool(diag) if engine == 'home' else bool(diag) and 'TS2322' not in diag
                            check(bool(info.get('errors')) == expected_errors, f'{label}: build-info errors')
                    if case == 'broken-root' and phase == 'malformed' and engine == 'classic':
                        for stem in ('main', 'other'):
                            symbol = 'x' if stem == 'main' else 'y'
                            value = '1' if stem == 'main' else '2'
                            expected_js = f'"use strict";\nObject.defineProperty(exports, "__esModule", {{ value: true }});\nexports.{symbol} = void 0;\nexports.{symbol} = {value};\n'
                            check(outputs[stem + '.js'] == expected_js, f'{label}: classic default CommonJS/ES5 bytes')
                    compared.setdefault(phase, {})[engine] = {'outputs': outputs, 'infos': infos}
                    previous_outputs = outputs
                    save(root / 'summary.json', report)
                    print(label, 'checked', flush=True)
                    if 'exit' in run or run.get('timeout'):
                        break
            finally:
                if process.poll() is None:
                    process.terminate()
                try: process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
                selector.close()
                process.stdout.close()
                process.stderr.close()
        for phase, rows in compared.items():
            if set(rows) != set(engines):
                check(case == 'broken-root' and phase == 'restored' and set(rows) == {'home', 'native'}, f'{case}/{phase}: incomplete controls')
                if set(rows) == {'home', 'native'}:
                    check(rows['home'] == rows['native'], f'{case}/{phase}: exact restored outputs/build-info selection')
                continue
            check(rows['home']['infos'] == rows['classic']['infos'] == rows['native']['infos'], f'{case}/{phase}: build-info file selection')
            if case == 'broken-root' and phase == 'malformed':
                check(rows['home']['outputs'] == rows['native']['outputs'], f'{case}/{phase}: native-default emitted bytes')
                for name, content in rows['home']['outputs'].items():
                    if not name.endswith('.js'):
                        check(content == rows['classic']['outputs'][name], f'{case}/{phase}: retained declaration {name}')
            else:
                check(rows['home']['outputs'] == rows['classic']['outputs'] == rows['native']['outputs'], f'{case}/{phase}: exact emitted bytes')
        save(root / 'summary.json', report)
    report['passed'] = not report['failures']
    save(root / 'summary.json', report)
    if report['failures']:
        raise SystemExit('\n'.join(report['failures']))
    print(f"All {len(report['observations'])} configuration-watch observations passed")


if __name__ == '__main__':
    main()
