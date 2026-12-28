#!/usr/bin/env python3
"""Repeated solution --build controls, using installed compilers without downloads.

Retains every invocation's full streams, inputs, emitted bytes, timestamps and
build-info. Home follows native 7.0.2 for build exit and downstream selection;
classic 5.7.3 differences are checked explicitly. Run under run-admitted.sh.
"""
from __future__ import annotations
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group
import importlib.util

spec = importlib.util.spec_from_file_location('solution_watch', Path(__file__).with_name('test-ts-solution-watch.py'))
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
c, w = s.c, s.w
CASES = s.CASES + ('cache-refresh',)


def diagnostics(case, phase, previous, engine, directory):
    effective = previous if phase in ('unchanged', 'final-unchanged', 'restart') else phase
    # Ordinary stop-build invocations do not replay diagnostics from consumers
    # they never visited. Watch mode retains those diagnostics in memory.
    result = s.diagnostics(case, effective, 'home' if case == 'graph' else engine, directory)
    if case == 'retained-stop' and effective in ('upstream-error', 'sibling'):
        result = ''.join(line + '\n' for line in result.splitlines() if not line.startswith('app/'))
    return result


def expected_exit(case, phase, effective, engine, diag, changed_info):
    if not diag: return 0
    if engine != 'classic':
        # Native preserves the emitted-error status even if another project
        # suppresses its outputs; error-api exercises the mixed outcome.
        if case.startswith('error-api') and effective in ('error-api', 'consumer-fix'): return 2
        return 2 if effective in ('emit-errors', 'base-off') else 1
    # Classic buildWorker counts successful invalidated projects, including
    # timestamp-only work. This differs from native's skipped-emission status.
    errors = {line.split('/')[0] for line in diag.splitlines()}
    return 2 if any(name.split('/')[0] not in errors for name in changed_info) else 1


def info_summary(directory, previous_records, check, label):
    result = {}
    for path in sorted(directory.rglob('*.tsbuildinfo')):
        info = json.loads(path.read_text()); info = info.get('program', info)
        names = info.get('fileNames', [])
        def identity(index):
            name = names[index - 1]
            # Native stores embedded standard libraries as bare lib.* names.
            if Path(name).name.startswith('lib.') and '/' not in name: return None
            absolute = (path.parent / name).resolve()
            return str(absolute.relative_to(directory)) if absolute.is_relative_to(directory) else None
        roots = []
        for value in info.get('root', []): roots.extend(range(value[0], value[1] + 1) if isinstance(value, list) else [value])
        semantic = []
        for value in info.get('semanticDiagnosticsPerFile', []):
            if isinstance(value, list):
                for d in value[1]:
                    start = d.get('start', d.get('pos'))
                    semantic.append((identity(value[0]), d['code'], start, d.get('length', d.get('end', 0) - (start or 0))))
        pending = sorted(identity(value[0] if isinstance(value, list) else value) for value in info.get('affectedFilesPendingEmit', []))
        project = path.relative_to(directory).parts[0]
        identities = [identity(index) for index in range(1, len(names) + 1)]
        local = sorted(name for name in identities if name is not None)
        check(all(not name.endswith('.ts') or name.endswith('.d.ts') or name.startswith(project + '/') for name in local), label + ': declaration boundary ' + str(path.relative_to(directory)))
        records = {}
        changes = {}
        for index in roots:
            values = info['fileInfos']
            value = values[index - 1] if isinstance(values, list) else values[str(index - 1)]
            record = {'version': value} if isinstance(value, str) else {k: value.get(k) for k in ('version', 'signature')}
            name = identity(index)
            key = (str(path.relative_to(directory)), name)
            old = previous_records.get(key)
            changes[name] = {k: None if old is None else old.get(k) != record.get(k) for k in ('version', 'signature')}
            check(bool(record.get('version')), label + ': stored source version ' + name)
            records[name] = record
            previous_records[key] = record
        emit_signatures = sorted(identity(value[0] if isinstance(value, list) else value) for value in info.get('emitSignatures', []))
        result[str(path.relative_to(directory))] = {'signature_present': {name: record.get('signature') is not None for name, record in records.items()}, 'changes': changes, 'missing_emit_signatures': emit_signatures, 'roots': sorted(identity(index) for index in roots), 'files': local,
                                                  'diagnostics': sorted(semantic), 'pending': pending}
        check(bool(info.get('errors', False)) == (bool(semantic) and directory.name == 'home'), label + ': stored error flag ' + project)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('home', 'classic', 'native', 'output'): parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--case', choices=CASES, action='append')
    args = parser.parse_args()
    root = args.output.resolve(); root.mkdir(parents=True, exist_ok=False)
    shutil.copyfile(__file__, root / 'runner.py')
    report = {'compilers': {}, 'observations': [], 'failures': [], 'passed': False,
              'version_differences': ['Home targets native 7.0.2 error exit status; classic 5.7.3 counts successful invalidated projects.',
                'Classic propagates timestamp-only build-info updates through the chain; native and Home update only the direct consumer.',
                'SDK build-info schemas, library lists and hashes differ; project file identities, roots, diagnostics/spans and pending emission are compared.']}
    engines = {name: getattr(args, name).resolve() for name in ('home', 'classic', 'native')}
    def check(ok, label):
        if not ok: report['failures'].append(label)
    for engine, exe in engines.items():
        version = _run_process_group([str(exe), '--version'], capture_output=True, text=True, timeout=15)
        assert version.returncode == 0 and not version.stderr
        if engine != 'home': assert version.stdout.strip() == ('Version 5.7.3' if engine == 'classic' else 'Version 7.0.2')
        report['compilers'][engine] = {'path': str(exe), 'sha256': c.digest(exe), 'version': version.stdout}
    report['compilers']['classic']['implementation_sha256'] = c.digest(engines['classic'].parent.parent / 'lib/_tsc.js')
    for case in args.case or CASES:
        compared = {}
        for engine, exe in engines.items():
            directory = root / case / engine; directory.mkdir(parents=True)
            def put(name, value):
                path = directory / name; path.parent.mkdir(parents=True, exist_ok=True)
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
            command = [str(exe), '--build', *(['app', 'spare'] if case == 'multi-roots' else ['tsconfig.json']), '--pretty', 'false']
            stop_errors = case in ('stop-errors', 'cold-stop', 'retained-stop', 'blocked-edit', 'cold-blocked-edit', 'error-api-stop')
            if stop_errors: command.append('--stopBuildOnErrors')
            phases = ['initial', 'force', 'same-source'] if case == 'cache-refresh' else list(s.phases_for(case))
            phases.insert(1, 'unchanged'); phases.append('final-unchanged')
            previous = 'initial'
            previous_records = {}
            for phase in phases:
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
                if phase == 'same-source': (directory / 'lib/index.ts').write_text('export const value: number = 1;\n')
                before = c.snapshot(directory)
                run_command = command + (['--force'] if phase == 'force' else [])
                run = _run_process_group(run_command, cwd=directory, capture_output=True, text=True, timeout=30)
                after = c.snapshot(directory)
                capture = root / 'captures' / case / engine / phase; capture.mkdir(parents=True)
                for name in after:
                    dest = capture / name; dest.parent.mkdir(parents=True, exist_ok=True); shutil.copyfile(directory / name, dest)
                row = {'case': case, 'engine': engine, 'phase': phase, 'cwd': str(directory), 'command': run_command,
                       'before': before, 'after': after, 'capture': str(capture.relative_to(root)),
                       'stdout': run.stdout, 'stderr': run.stderr, 'exit': run.returncode}
                label = f'{case}/{engine}/{phase}'
                if phase == 'same-source':
                    old_source = report['observations'][-1]['after']['lib/index.ts']
                    current_source = before['lib/index.ts']
                    check(old_source['sha256'] == current_source['sha256'] and old_source['mtime_ns'] != current_source['mtime_ns'], label + ': identical authored bytes with a newer timestamp')
                diag = diagnostics(case, phase, previous, engine, directory)
                effective = previous if phase in ('unchanged', 'final-unchanged', 'restart') else phase
                check(run.stdout == diag and not run.stderr, label + ': exact diagnostic streams')
                info_changes = sorted(name for name in after if name.endswith('.tsbuildinfo') and before.get(name) != after[name])
                check(run.returncode == expected_exit(case, phase, effective, engine, diag, info_changes), label + ': exit status')
                for name in before:
                    if not s.is_output(name) and not name.endswith('.tsbuildinfo'):
                        check(before[name] == after.get(name), label + ': authored input ' + name)
                outputs = {name: (directory / name).read_bytes() for name in after if s.is_output(name)}
                for project in projects:
                    errors = f'{project}/index.ts(' in diag
                    blocked = stop_errors and project in ('app', 'leaf') and 'lib/index.ts(' in diag
                    options = {**base['compilerOptions'], **configs[project]['compilerOptions']}
                    suppressed = errors and options.get('noEmitOnError', False) or blocked
                    if suppressed:
                        for name in set(before) | set(after):
                            if name.startswith(project + '/') and s.is_output(name):
                                check(before.get(name) == after.get(name), label + ': suppressed output ' + name)
                    if phase in ('unchanged', 'final-unchanged', 'restart') and not diag:
                        for name in after:
                            if name.startswith(project + '/') and (s.is_output(name) or name.endswith('.tsbuildinfo')):
                                check(before.get(name) == after[name], label + ': clean restart skips ' + name)
                summaries = info_summary(directory, previous_records, check, label)
                changed_outputs = sorted(name for name in outputs if before.get(name) != after.get(name))
                comparison = {'outputs': outputs, 'info': summaries, 'info_changes': info_changes, 'changed_outputs': changed_outputs}
                compared[(engine, phase)] = comparison
                if engine != 'home':
                    home = compared[('home', phase)]
                    check(home['outputs'] == outputs, label + ': exact emitted bytes and cumulative file set vs Home')
                    check(home['info'] == summaries, label + ': build-info identities diagnostics spans pending vs Home')
                    if engine == 'native':
                        check(home['info_changes'] == info_changes, label + ': build-info timestamp selection vs Home')
                        check(home['changed_outputs'] == changed_outputs, label + ': emitted/untouched timestamp selection vs Home')
                    else:
                        expected_changes = home['info_changes']
                        if case == 'chain' and phase in ('implementation', 'upstream-error', 'sibling', 'emit-errors', 'recover'):
                            expected_changes = sorted(set(expected_changes) | {'leaf/dist/tsconfig.tsbuildinfo'})
                        check(expected_changes == info_changes, label + ': classic build-info timestamp selection vs Home')
                row.update(build_info=summaries, build_info_changes=info_changes, changed_outputs=changed_outputs)
                c.save(capture / 'run.json', row); report['observations'].append(row)
                c.save(root / 'report.json', report)
                print(label, 'checked', flush=True)
                if phase not in ('unchanged', 'final-unchanged', 'restart'): previous = phase
    report['passed'] = not report['failures']; c.save(root / 'report.json', report)
    print(json.dumps({'passed': report['passed'], 'observations': len(report['observations']), 'failures': report['failures']}, indent=2))
    raise SystemExit(0 if report['passed'] else 1)


if __name__ == '__main__': main()
