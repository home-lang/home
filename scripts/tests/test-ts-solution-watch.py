#!/usr/bin/env python3
"""Maintained solution --build --watch controls against installed TS 5.7.3/7.0.2.

Run sequentially under the repository memory guard; no compiler downloads.
Retains complete streams, authored inputs, output bytes, timestamps and build-info.
Clock decorations and repeated COMPLETE native watch cycles are the only stream
normalizations. Reference graph retirement has explicit versioned expectations.
"""
from __future__ import annotations
import argparse
import importlib.util
import json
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


def module(name, filename):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(filename))
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


c = module('emit_controls', 'test-ts-no-emit-on-error-integration.py')
w = module('watch_controls', 'test-ts-config-watch.py')
CASES = ('output-import', 'source-import', 'stop-errors', 'cold-error', 'cold-stop',
         'retained-errors', 'retained-stop', 'configuration', 'multi-roots', 'chain',
         'blocked-edit', 'cold-blocked-edit', 'error-api', 'error-api-stop', 'inherited-composite', 'graph')
CORE = ['initial', 'implementation', 'api', 'consumer-fix', 'upstream-error', 'sibling', 'emit-errors', 'recover']
START = 'Starting compilation in watch mode...\n'
CHANGE = 'File change detected. Starting incremental compilation...\n'


def phases_for(case):
    if case == 'cold-blocked-edit': return ['initial', 'edit-blocked', 'release']
    if case == 'blocked-edit': return ['initial', 'block', 'edit-blocked', 'release']
    if case.startswith('error-api'): return ['initial', 'error-api', 'consumer-fix', 'recover']
    if case == 'inherited-composite': return CORE[:4]
    if case == 'graph': return ['initial', 'remove-reference', 'retired-source', 'restore-reference', 'graph-recover', 'graph-error']
    if case.startswith('cold'): return ['initial', 'cold-fix', 'cold-error-again', 'sibling', 'cold-recover', 'restart', 'after-restart']
    if case.startswith('retained'): return ['initial', 'api', 'upstream-error', 'sibling', 'recover', 'consumer-fix']
    if case == 'configuration': return ['initial', 'config-error', 'base-off', 'base-on', 'config-recover', 'relocate', 'add-root', 'remove-root', 'retired-source', 'move-info']
    if case == 'chain': return CORE[:4] + ['leaf-fix'] + CORE[4:]
    if case == 'multi-roots': return CORE + ['unselected-config']
    return CORE


def diagnostics(case, phase, engine, directory):
    # These are the complete installed control streams, including cached errors
    # in projects skipped by --stopBuildOnErrors.
    result = []
    lib_bad = ((case.startswith('cold') and phase in ('initial', 'cold-error-again', 'sibling', 'after-restart', 'edit-blocked')) or
               (case == 'blocked-edit' and phase in ('block', 'edit-blocked')) or
               (case == 'configuration' and phase in ('config-error', 'base-off', 'base-on')) or
               (case == 'graph' and (phase == 'graph-error' or phase == 'restore-reference' and engine == 'home')))
    lib_number_bad = phase in ('upstream-error', 'sibling', 'emit-errors') and case not in ('configuration', 'blocked-edit', 'cold-blocked-edit', 'graph') and not case.startswith('cold')
    if case.startswith('error-api'): lib_number_bad = phase in ('error-api', 'consumer-fix')
    if lib_bad: result.append("lib/index.ts(1,14): error TS2322: Type 'string' is not assignable to type 'number'.\n")
    if lib_number_bad: result.append("lib/index.ts(1,14): error TS2322: Type 'number' is not assignable to type 'string'.\n")
    if case == 'cold-error' and phase == 'initial':
        result.append(f"app/index.ts(1,23): error TS6305: Output file '{directory}/lib/dist/index.d.ts' has not been built from source file '{directory}/lib/index.ts'.\n")
    if phase == 'api' or (case.startswith('retained') and phase in ('upstream-error', 'sibling', 'recover')) or (case == 'error-api' and phase == 'error-api'):
        result.append("app/index.ts(2,14): error TS2322: Type 'string' is not assignable to type 'number'.\n")
    if case == 'chain' and phase == 'consumer-fix': result.append("leaf/index.ts(2,14): error TS2322: Type 'string' is not assignable to type 'number'.\n")
    return ''.join(result)


def is_output(name):
    return name.endswith(('.js', '.d.ts', '.map'))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('home', 'classic', 'native', 'output'): parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--case', choices=CASES, action='append')
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True, exist_ok=False)
    shutil.copyfile(__file__, root / 'runner.py')
    report = {'compilers': {}, 'observations': [], 'failures': [], 'passed': False,
              'version_differences': [
                  'Classic 5.7.3 retains stale project state on graph restoration and does not observe subsequent source edits within 30-second windows; Home reloads retired projects from current inputs.',
                  'Native 7.0.2 graph removal prints a change header but does not finish within the 30 second observation; later graph phases are not claimed.',
                  'Home preserves identical emitted bytes and timestamps. SDKs sometimes rewrite identical non-suppressed JS/maps.',
                  'Build-info schema, library lists and hashes are version-specific; root identities, diagnostic codes/spans and pending emission are checked separately.']}
    engines = {name: getattr(args, name).resolve() for name in ('home', 'classic', 'native')}
    for name, exe in engines.items():
        version = _run_process_group([str(exe), '--version'], capture_output=True, text=True, timeout=15)
        assert version.returncode == 0 and not version.stderr
        if name != 'home': assert version.stdout.strip() == ('Version 5.7.3' if name == 'classic' else 'Version 7.0.2')
        report['compilers'][name] = {'path': str(exe), 'sha256': c.digest(exe), 'version': version.stdout}
    report['compilers']['classic']['implementation_sha256'] = c.digest(engines['classic'].parent.parent / 'lib/_tsc.js')

    def check(ok, label):
        if not ok: report['failures'].append(label)

    # Invalid combinations must terminate before opening a watcher or deleting
    # outputs. These controls need no fixture project.
    for flag, pair in (('clean', "'clean' and 'watch'"), ('dry', "'watch' and 'dry'")):
        for engine, exe in engines.items():
            directory = root / 'invalid-options' / flag / engine
            directory.mkdir(parents=True)
            command = [str(exe), '--build', '--watch', '--' + flag, '--pretty', 'false']
            result = _run_process_group(command, cwd=directory, capture_output=True, text=True, timeout=15)
            row = {'case': 'invalid-options', 'engine': engine, 'phase': flag, 'command': command,
                   'stdout': result.stdout, 'stderr': result.stderr, 'exit': result.returncode}
            c.save(directory / 'run.json', row)
            report['observations'].append(row)
            check(result.returncode == 1 and not result.stderr and result.stdout == f"error TS6370: Options {pair} cannot be combined.\n", f'invalid-options/{flag}/{engine}: complete diagnostic and exit')

    for case in args.case or CASES:
        compared = {}
        compared_info_changes = {}
        for engine, exe in engines.items():
            directory = root / case / engine
            directory.mkdir(parents=True)

            def put(name, value):
                path = directory / name
                path.parent.mkdir(parents=True, exist_ok=True)
                w.publish(path, value if isinstance(value, str) else json.dumps(value, indent=2) + '\n')

            options = {'composite': True, 'strict': True, 'target': 'ESNext', 'module': 'ESNext', 'noEmitOnError': True}
            projects = ['lib', 'app', 'spare'] + (['leaf'] if case == 'chain' else [])
            configs = {p: {'compilerOptions': dict(options, outDir='dist'), 'files': ['index.ts']} for p in projects}
            configs['app']['references'] = [{'path': '../lib'}]
            if case == 'chain': configs['leaf']['references'] = [{'path': '../app'}]
            solution = {'files': [], 'references': [{'path': './leaf' if case == 'chain' else './app'}, {'path': './spare'}]}
            base = {'compilerOptions': {'noEmitOnError': True}}
            if case in ('configuration', 'inherited-composite'):
                key = 'noEmitOnError' if case == 'configuration' else 'composite'
                base = {'compilerOptions': {key: True}}
                for config in configs.values():
                    config['extends'] = '../base.json'
                    del config['compilerOptions'][key]
                put('base.json', base)
            if case == 'configuration': configs['lib']['compilerOptions'].update(sourceMap=True, declarationMap=True)
            if case.startswith('error-api'): configs['lib']['compilerOptions']['noEmitOnError'] = False
            put('tsconfig.json', solution)
            for project, config in configs.items(): put(project + '/tsconfig.json', config)
            put('lib/index.ts', 'export const value: number = "wrong";\n' if case.startswith('cold') else 'export const value: number = 1;\n')
            imp = '../lib/dist/index' if case == 'output-import' else '../lib/index'

            def app(typ, expression='value'): put('app/index.ts', f'import {{ value }} from "{imp}";\nexport const result: {typ} = {expression};\n')
            def leaf(typ): put('leaf/index.ts', f'import {{ result }} from "../app/index";\nexport const final: {typ} = result;\n')
            app('number')
            put('spare/index.ts', 'export const spare: number = 1;\n')
            if case == 'chain': leaf('number')
            command = [str(exe), '--build', *(['app', 'spare'] if case == 'multi-roots' else ['tsconfig.json']), '--watch', '--pretty', 'false', '--preserveWatchOutput']
            stop_errors = case in ('stop-errors', 'cold-stop', 'retained-stop', 'blocked-edit', 'cold-blocked-edit', 'error-api-stop')
            if stop_errors: command.append('--stopBuildOnErrors')
            process = selector = None
            expected_files = set()

            def stop():
                if process.poll() is None: process.terminate()
                try: process.wait(timeout=3)
                except subprocess.TimeoutExpired: process.kill(); process.wait()
                selector.close(); process.stdout.close(); process.stderr.close()

            try:
                for phase in phases_for(case):
                    # Snapshot outputs before publishing the edit: a fast watcher
                    # can finish rebuilding before a post-publication snapshot.
                    before = c.snapshot(directory)
                    if phase in ('implementation', 'cold-fix', 'cold-recover', 'release', 'graph-recover'): put('lib/index.ts', 'export const value: number = 2;\n')
                    if phase in ('cold-error-again', 'after-restart', 'config-error', 'block', 'graph-error'): put('lib/index.ts', 'export const value: number = "wrong";\n')
                    if phase == 'config-recover': put('lib/index.ts', 'export const value: number = 3;\n')
                    if phase == 'api': put('lib/index.ts', 'export const value: string = "ok";\n')
                    if phase == 'consumer-fix': app('string')
                    if phase == 'leaf-fix': leaf('string')
                    if phase == 'edit-blocked': app('number', 'value + 1')
                    if phase in ('upstream-error', 'error-api'): put('lib/index.ts', 'export const value: string = 3;\n')
                    if phase == 'sibling': put('spare/index.ts', 'export const spare: number = 2;\n')
                    if phase == 'emit-errors': configs['lib']['compilerOptions']['noEmitOnError'] = False; put('lib/tsconfig.json', configs['lib'])
                    if phase == 'recover': put('lib/index.ts', 'export const value: string = "fixed";\n')
                    if phase in ('base-off', 'base-on'): base['compilerOptions']['noEmitOnError'] = phase == 'base-on'; put('base.json', base)
                    if phase == 'relocate': configs['lib']['compilerOptions'].update(outDir='bin', declarationDir='types'); put('lib/tsconfig.json', configs['lib'])
                    if phase == 'add-root':
                        put('lib/other.ts', 'export const extra: number = 7;\n')
                        configs['lib']['files'].append('other.ts'); put('lib/tsconfig.json', configs['lib'])
                    if phase == 'remove-root': configs['lib']['files'] = ['index.ts']; put('lib/tsconfig.json', configs['lib'])
                    if phase == 'retired-source': put('lib/index.ts' if case == 'graph' else 'lib/other.ts', 'export const value: number = "wrong";\n' if case == 'graph' else 'export const extra: number = "wrong";\n')
                    if phase == 'move-info': configs['lib']['compilerOptions']['tsBuildInfoFile'] = 'state/cache.tsbuildinfo'; put('lib/tsconfig.json', configs['lib'])
                    if phase == 'unselected-config': put('tsconfig.json', '{"compilerOptions": ')
                    if phase == 'remove-reference': solution['references'] = [{'path': './spare'}]; put('tsconfig.json', solution)
                    if phase == 'restore-reference': solution['references'] = [{'path': './app'}, {'path': './spare'}]; put('tsconfig.json', solution)
                    if phase == 'restart': stop(); process = None
                    authored_before = c.snapshot(directory)
                    if process is None:
                        process = subprocess.Popen(command, cwd=directory, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0, start_new_session=True)
                        selector = selectors.DefaultSelector()
                        selector.register(process.stdout, selectors.EVENT_READ, 'stdout'); selector.register(process.stderr, selectors.EVENT_READ, 'stderr')
                    quiet = phase in ('retired-source', 'unselected-config')
                    run = w.wait(process, selector, quiet)
                    after = c.snapshot(directory)
                    capture = root / 'captures' / case / engine / phase
                    capture.mkdir(parents=True)
                    for name in after:
                        dest = capture / name; dest.parent.mkdir(parents=True, exist_ok=True); shutil.copyfile(directory / name, dest)
                    row = {'case': case, 'engine': engine, 'phase': phase, 'cwd': str(directory), 'command': command,
                           'before': before, 'authored_before': authored_before, 'after': after, 'capture': str(capture.relative_to(root)), **run}
                    c.save(capture / 'run.json', row); report['observations'].append(row)
                    label = f'{case}/{engine}/{phase}'
                    check(run.get('exit') is None and process.poll() is None, label + ': watch lifetime')
                    check(not run['stderr'], label + ': stderr')
                    for name in authored_before:
                        if not is_output(name) and not name.endswith('.tsbuildinfo'): check(authored_before[name] == after.get(name), label + ': authored input ' + name)
                    payload = c.watch_payload(run['stdout']) if run['stdout'] else ''
                    if case == 'graph' and engine == 'classic' and phase in ('graph-recover', 'graph-error'):
                        check(run.get('timeout') and not payload, label + ': bounded classic retired watcher behavior')
                        for name in after:
                            if is_output(name) or name.endswith('.tsbuildinfo'):
                                check(before.get(name) == after[name], label + ': stale reference artifacts ' + name)
                        row['build_info'] = validate_build_info(directory, configs, projects, case, phase, engine, '', stop_errors, check, label)
                        c.save(root / 'report.json', report)
                        continue
                    if case == 'graph' and engine == 'native' and phase == 'remove-reference':
                        check(run.get('timeout') and payload == CHANGE, label + ': bounded native graph behavior')
                        for name in after:
                            if is_output(name) or name.endswith('.tsbuildinfo'):
                                check(before.get(name) == after[name], label + ': incomplete graph artifacts ' + name)
                        c.save(root / 'report.json', report)
                        break
                    check(not run.get('timeout'), label + ': timeout')
                    diag = diagnostics(case, phase, engine, directory)
                    count = diag.count('error TS')
                    body = diag + f'Found {count} error{"" if count == 1 else "s"}. Watching for file changes.\n'
                    header = START if phase in ('initial', 'restart') else CHANGE
                    expected = '' if quiet else header + body
                    allowed = [expected]
                    if engine != 'home' and not quiet: allowed += [expected + (CHANGE + body) * n for n in (1, 2)]
                    check(payload in allowed, label + ': complete stream')
                    outputs = {name: (directory / name).read_bytes() for name in after if is_output(name)}
                    if case == 'graph' and engine == 'home' and phase in ('graph-recover', 'graph-error'):
                        check(outputs.get('lib/dist/index.js') == b'export const value = 2;\n', label + ': current restored reference output')
                    for project in projects:
                        errors = f'{project}/index.ts(' in diag
                        blocked = stop_errors and project in ('app', 'leaf') and 'lib/index.ts(' in diag
                        effective = {**base['compilerOptions'], **configs[project]['compilerOptions']}
                        suppressed = errors and effective.get('noEmitOnError', False) or blocked
                        if suppressed or quiet or phase == 'restart':
                            for name in outputs:
                                if name.startswith(project + '/'):
                                    check(before.get(name) == after[name], label + ': retained output ' + name)
                        if not suppressed and not quiet:
                            for filename in configs[project]['files']:
                                stem = Path(filename).stem
                                js_dir = project + '/' + effective['outDir']
                                dts_dir = project + '/' + effective.get('declarationDir', effective['outDir'])
                                expected_files.update((f'{js_dir}/{stem}.js', f'{dts_dir}/{stem}.d.ts'))
                                if effective.get('sourceMap'): expected_files.add(f'{js_dir}/{stem}.js.map')
                                if effective.get('declarationMap'): expected_files.add(f'{dts_dir}/{stem}.d.ts.map')
                        # An unrelated sibling is never checked/emitted except
                        # for its own source edit or the shared config revision.
                        unchanged = project == 'spare' and phase not in ('initial', 'sibling', 'base-off', 'base-on')
                        unchanged |= phase == 'restart' or quiet
                        unchanged |= project == 'leaf' and phase in ('implementation', 'upstream-error', 'sibling', 'emit-errors', 'recover')
                        if unchanged:
                            for name in after:
                                if name.startswith(project + '/') and (is_output(name) or name.endswith('.tsbuildinfo')):
                                    check(before.get(name) == after[name], label + ': untouched project ' + name)
                    check(set(outputs) == expected_files, label + ': cumulative output file set')
                    # Check exact bytes against both independently executed SDKs.
                    previous = compared.setdefault(phase, outputs)
                    check(outputs == previous, label + ': exact emitted bytes vs other engines')
                    info_changes = sorted(name for name in after if name.endswith('.tsbuildinfo') and before.get(name) != after[name])
                    if not (case == 'graph' and phase == 'restore-reference'):
                        expected_changes = compared_info_changes.setdefault(phase, info_changes)
                        check(info_changes == expected_changes, label + ': dependency build-info timestamp selection')
                    row['build_info_changes'] = info_changes
                    row['build_info'] = validate_build_info(directory, configs, projects, case, phase, engine, diag, stop_errors, check, label)
                    print(label, 'checked', flush=True)
                    c.save(root / 'report.json', report)
                    if process.poll() is not None: break
            finally:
                if process is not None: stop()
    report['passed'] = not report['failures']
    c.save(root / 'report.json', report)
    print(json.dumps({'passed': report['passed'], 'observations': len(report['observations']), 'failures': report['failures']}, indent=2))
    raise SystemExit(0 if report['passed'] else 1)


def validate_build_info(directory, configs, projects, case, phase, engine, diag, stop_errors, check, label):
    summaries = {}
    for project in projects:
        config = configs[project]
        options = config['compilerOptions']
        path = directory / project / options.get('tsBuildInfoFile', options['outDir'] + '/tsconfig.tsbuildinfo')
        initial_blocked = case == 'cold-stop' and phase == 'initial' or case == 'cold-blocked-edit' and phase in ('initial', 'edit-blocked')
        if project == 'app' and initial_blocked:
            check(not path.exists(), label + ': blocked consumer has no build-info')
            continue
        check(path.exists(), label + ': build-info exists ' + project)
        if not path.exists(): continue
        info = json.loads(path.read_text())
        info = info.get('program', info)
        names = info.get('fileNames', [])
        def identity(index): return str((path.parent / names[index - 1]).resolve().relative_to(directory))
        roots = []
        for value in info.get('root', []): roots.extend(range(value[0], value[1] + 1) if isinstance(value, list) else [value])
        root_names = sorted(identity(index) for index in roots)
        expected_roots = sorted(project + '/' + name for name in config['files'])
        check(root_names == expected_roots, label + ': build-info roots ' + project)
        # Referenced implementations must never enter the consumer Program.
        # The boundary is its dependency's emitted declaration, including after
        # declarationDir changes. Missing cold output is represented by TS6305.
        if project in ('app', 'leaf'):
            dependency = 'lib' if project == 'app' else 'app'
            identities = {(path.parent / name).resolve() for name in names}
            check(directory / dependency / 'index.ts' not in identities, label + ': reference source excluded ' + project)
            dependency_options = configs[dependency]['compilerOptions']
            declaration = directory / dependency / dependency_options.get('declarationDir', dependency_options['outDir']) / 'index.d.ts'
            if declaration.exists():
                check(declaration in identities, label + ': reference declaration admitted ' + project)
        semantic = []
        for entry in info.get('semanticDiagnosticsPerFile', []):
            if isinstance(entry, list):
                for diagnostic in entry[1]: semantic.append({'file': identity(entry[0]), **diagnostic})
        expected_codes = [6305] if project == 'app' and case == 'cold-error' and phase == 'initial' else [2322] if f'{project}/index.ts(' in diag else []
        # Classic's graph restoration deliberately keeps the old clean record.
        check(sorted(d['code'] for d in semantic) == expected_codes, label + ': build-info diagnostics ' + project)
        for diagnostic in semantic:
            source = (directory / project / 'index.ts').read_text()
            start = 22 if diagnostic['code'] == 6305 else source.index({'lib': 'value:', 'app': 'result:', 'leaf': 'final:'}[project])
            length = 14 if diagnostic['code'] == 6305 else {'lib': 5, 'app': 6, 'leaf': 5}[project]
            actual_start = diagnostic.get('pos') if engine == 'native' else diagnostic.get('start')
            actual_length = diagnostic.get('end', 0) - diagnostic.get('pos', 0) if engine == 'native' else diagnostic.get('length')
            check(actual_start == start and actual_length == length, label + ': build-info diagnostic span ' + project)
        check(bool(info.get('errors', False)) == (bool(expected_codes) and engine == 'home'), label + ': build-info error flag ' + project)
        pending = info.get('affectedFilesPendingEmit', [])
        pending_names = sorted(identity(value[0] if isinstance(value, list) else value) for value in pending)
        inherited = case == 'configuration' and phase != 'base-off'
        no_emit_on_error = options.get('noEmitOnError', inherited)
        check(pending_names == (expected_roots if expected_codes and no_emit_on_error else []), label + ': pending emission ' + project)
        summaries[project] = {'path': str(path.relative_to(directory)), 'roots': root_names, 'diagnostics': semantic, 'pending': pending_names}
    return summaries


if __name__ == '__main__': main()
