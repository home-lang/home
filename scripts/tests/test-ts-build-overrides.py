#!/usr/bin/env python3
"""Installed TypeScript 5.7.3/native 7.0.2 build emit-override controls.

No downloads. Run sequentially under the repository admission/memory guard.
Raw streams, commands, exits, complete file snapshots and captured bytes survive.
Only clock prefixes and fixture-root paths are normalized in ordinary streams.
Reference projects intentionally use independent exports: import JS source-map
segments have a separately recorded preexisting discrepancy (Goal 7).
"""
from pathlib import Path
import argparse
import copy
import importlib.util
import json
import re
import shutil
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group

spec = importlib.util.spec_from_file_location('solution', Path(__file__).with_name('test-ts-solution-build.py'))
s = importlib.util.module_from_spec(spec); spec.loader.exec_module(s)
c = s.c
CLOCK = re.compile(r'(?m)^\d{1,2}:\d{2}:\d{2}(?: [AP]M)? - ')
CORE = ('single', 'plain', 'chain', 'multi-roots', 'inherited')
FLAGS = [('--noEmit',), ('--noEmit', 'false'), ('--declaration', 'false'), ('--declaration',),
         ('--emitDeclarationOnly',), ('--sourceMap',), ('--declarationMap',),
         ('--sourceMap', 'false', '--declarationMap', 'false')]
STAGES = [('initial', []), ('noemit', ['--noEmit']), ('noemit-current', ['--noEmit', 'true']),
          ('noemit-dry', ['--noEmit', 'false', '--dry']), ('emit', ['--noEmit', 'false']),
          ('declaration-only', ['--emitDeclarationOnly']), ('declaration-current', ['--emitDeclarationOnly', 'true']),
          ('error', ['--emitDeclarationOnly', 'true']), ('retained', ['--emitDeclarationOnly', 'true']),
          ('recover', ['--emitDeclarationOnly', 'true']), ('return-js', ['--emitDeclarationOnly', 'false']),
          ('maps-on', ['--sourceMap', '--declarationMap']), ('maps-current', ['--sourceMap', 'true', '--declarationMap', 'true']),
          ('maps-off', ['--sourceMap', 'false', '--declarationMap', 'false']), ('declaration-off', ['--declaration', 'false']),
          ('declaration-on', ['--declaration', 'true']),
          ('last-wins', ['--noEmit', 'true', '--noEmit', 'false', '--emitDeclarationOnly', 'true', '--emitDeclarationOnly', 'false', '--sourceMap', 'true', '--sourceMap', 'false', '--declarationMap', 'true', '--declarationMap', 'false', '--declaration', 'false', '--declaration', 'true']),
          ('forced', ['--sourceMap', 'true', '--declarationMap', 'true', '--force']),
          ('dry-clean', ['--clean', '--dry', '--sourceMap', 'false', '--declarationMap', 'false']),
          ('clean', ['--clean', '--sourceMap', 'false', '--declarationMap', 'false']),
          ('rebuild', ['--sourceMap', 'false', '--declarationMap', 'false']), ('forbidden', ['--noEmitOnError', 'false'])]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('home', 'classic', 'native', 'output'): parser.add_argument('--'+name, type=Path, required=True)
    parser.add_argument('--case', action='append')
    args = parser.parse_args()
    root = args.output.resolve(); root.mkdir(parents=True, exist_ok=False)
    shutil.copyfile(__file__, root/'runner.py')
    engines = {name: getattr(args, name).resolve() for name in ('home', 'classic', 'native')}
    report = {'passed': False, 'observations': [], 'failures': [], 'compilers': {}, 'version_differences': [
        'Home targets native build exit policy; classic counts successful project operations.',
        'Classic reports source diagnostics alongside invalid emitDeclarationOnly options; native reports configuration diagnostics first. Classic propagates timestamp-only updates through a dependency chain.',
        'Classic omits pending emit lists on cold TS6310 consumer records; native retains the pending roots. Both re-report the error and recover without a success-shaped record.',
        'Build-info schemas, hashes and library lists are versioned. Nonincremental SDK records omit full per-file diagnostic state; raw records remain captured.']}
    def check(ok, label):
        if not ok: report['failures'].append(label)
    for name, exe in engines.items():
        p = _run_process_group([str(exe), '--version'], capture_output=True, text=True, timeout=15)
        assert p.returncode == 0 and not p.stderr
        if name != 'home': assert p.stdout.strip() == ('Version 5.7.3' if name == 'classic' else 'Version 7.0.2')
        report['compilers'][name] = {'path': str(exe), 'sha256': c.digest(exe), 'version': p.stdout}
    report['compilers']['classic']['implementation_sha256'] = c.digest(engines['classic'].parent.parent/'lib/_tsc.js')
    cases = [(case, case, STAGES) for case in CORE]
    for kind in ('single', 'plain', 'chain'):
        for i, flags in enumerate(FLAGS):
            cases.append((f'cold-{kind}-{i}', kind, [('initial', list(flags)), ('current', list(flags)), ('recover-options', ['--noEmit', 'false', '--declaration', 'true', '--emitDeclarationOnly', 'false', '--sourceMap', 'false', '--declarationMap', 'false'])]))
    for name, flags in [('noemit',['--noEmit']), ('declaration',['--declaration','false']), ('only',['--emitDeclarationOnly']), ('maps',['--sourceMap','false','--declarationMap','false']), ('full',['--sourceMap','true','--declarationMap','true'])]:
        cases.append(('clean-'+name, 'chain', [('initial',['--sourceMap','true','--declarationMap','true']), ('clean-dry',['--clean','--dry',*flags]), ('clean',['--clean',*flags]), ('empty-clean-dry',['--clean','--dry',*flags]), ('rebuild',['--sourceMap','false','--declarationMap','false'])]))
    cases.append(('cold-imports', 'chain', [('initial',['--noEmit']), ('current',['--noEmit']), ('recover-options',['--noEmit','false'])]))
    for case, kind, stages in cases:
        if args.case and case not in args.case: continue
        for engine, exe in engines.items():
            d = root/case/engine; d.mkdir(parents=True)
            def put(name, value):
                path = d/name; path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(value if isinstance(value, str) else json.dumps(value, indent=2)+'\n')
            projects = ['lib', 'app', 'leaf', 'spare'] if kind in ('chain', 'multi-roots') else ['lib']
            options = {'strict': True, 'target': 'ESNext', 'module': 'ESNext', 'noEmitOnError': True, 'outDir': 'dist'}
            if kind != 'plain': options['composite'] = True
            if kind == 'inherited':
                base = dict(options, noEmit=True, emitDeclarationOnly=True, sourceMap=True, declarationMap=True)
                del base['outDir']; put('base.json', {'compilerOptions': base})
            for project in projects:
                cfg = {'compilerOptions': dict(options), 'files': ['index.ts']}
                if kind == 'inherited': cfg = {'extends': '../base.json', 'compilerOptions': {'outDir': 'dist'}, 'files': ['index.ts']}
                if project in ('app', 'leaf'): cfg['references'] = [{'path': '../'+('lib' if project == 'app' else 'app')}]
                put(project+'/tsconfig.json', cfg)
                source = 'export const value: number = 1;\n'
                if case == 'cold-imports' and project == 'app': source = 'import { value } from "../lib/index";\nexport const result: number = value;\n'
                if case == 'cold-imports' and project == 'leaf': source = 'import { result } from "../app/index";\nexport const final: number = result;\n'
                put(project+'/index.ts', source)
            put('tsconfig.json', {'files': [], 'references': [{'path': './leaf'}, {'path': './spare'}] if len(projects)>1 else [{'path': './lib'}]})
            put('lib/dist/unrelated.js', '// another tool owns this\n')
            records = {}
            for phase, flags in stages:
                if phase == 'error': put('lib/index.ts', 'export const value: number = "bad";\n')
                if phase == 'recover': put('lib/index.ts', 'export const value: number = 2;\n')
                command = [str(exe), '--build', *(['leaf', 'spare'] if kind == 'multi-roots' else ['tsconfig.json']), '--pretty', 'false', *flags]
                before = c.snapshot(d)
                p = _run_process_group(command, cwd=d, capture_output=True, text=True, timeout=30)
                after = c.snapshot(d); capture = root/'captures'/case/engine/phase; capture.mkdir(parents=True)
                for name in after:
                    dest = capture/name; dest.parent.mkdir(parents=True, exist_ok=True); shutil.copyfile(d/name, dest)
                row = {'case': case, 'kind': kind, 'engine': engine, 'phase': phase, 'command': command, 'cwd': str(d), 'stdout': p.stdout, 'stderr': p.stderr, 'exit': p.returncode, 'before': before, 'after': after, 'capture': str(capture.relative_to(root))}
                label = f'{case}/{engine}/{phase}'
                check(not p.stderr, label+': stderr')
                if '--dry' in flags or phase == 'forbidden': check(before == after, label+': no file or timestamp writes')
                for name, value in before.items():
                    if name.endswith(('/index.ts', '.json', '/unrelated.js')): check(value == after.get(name), label+': authored/unrelated '+name)
                row['changed'] = sorted(name for name in set(before)|set(after) if before.get(name) != after.get(name))
                row['normalized_stdout'] = CLOCK.sub('', p.stdout).replace(str(d), '<ROOT>')
                row['build_info'] = summarize(d)
                row['raw_root_records'] = validate_records(d, records, engine, check, label)
                report['observations'].append(row); c.save(capture/'run.json', row); c.save(root/'report.json', report)
                print(label, 'checked', flush=True)
    indexed = {(r['case'], r['engine'], r['phase']): r for r in report['observations']}
    for row in report['observations']:
        if row['engine'] == 'native': continue
        case, engine, phase = row['case'], row['engine'], row['phase']; native = indexed[case, 'native', phase]; label = f'{case}/{engine}/{phase}'
        expected_stream = native['normalized_stdout']
        if engine == 'classic' and phase == 'empty-clean-dry' and not expected_stream:
            expected_stream = 'A non-dry build would delete the following files: \n\n'
        if engine == 'classic' and case == 'plain' and phase in ('error','retained'):
            expected_stream = "lib/index.ts(1,14): error TS2322: Type 'string' is not assignable to type 'number'.\n" + expected_stream
        check(row['normalized_stdout'] == expected_stream, label+': complete versioned stream')
        if engine == 'home': check(row['exit'] == native['exit'], label+': native exit')
        else:
            errors = {line.split('/')[0] for line in row['stdout'].splitlines() if re.match(r'\w+/(?:index.ts|tsconfig.json)\(', line)}
            if phase == 'forbidden': expected = 1
            elif errors: expected = 2 if any(n.endswith('.tsbuildinfo') and n.split('/')[0] not in errors for n in row['changed']) else 1
            else: expected = 0
            check(row['exit'] == expected, label+': classic exit')
        outputs = lambda r: {n:v['sha256'] for n,v in r['after'].items() if n.endswith(('.js','.d.ts','.map'))}
        check(outputs(row) == outputs(native), label+': exact emitted bytes and file set')
        expected_changes = native['changed']
        if engine == 'classic' and case in ('chain','multi-roots') and phase in ('error','retained','recover','return-js'):
            expected_changes = sorted(set(expected_changes) | {'leaf/dist/tsconfig.tsbuildinfo'})
        check(row['changed'] == expected_changes, label+': exact versioned output/build-info timestamp selection')
        expected_info = copy.deepcopy(native['build_info'])
        if engine == 'classic' and case in ('cold-chain-0','cold-imports') and phase in ('initial','current'):
            for project in ('app','leaf'):
                expected_info[project+'/dist/tsconfig.tsbuildinfo']['pending'] = []
                expected_info[project+'/dist/tsconfig.tsbuildinfo']['missing_emit_signatures'] = []
        if row['kind'] != 'plain': check(row['build_info'] == expected_info, label+': logical versioned build-info state')
    report['passed'] = not report['failures']; c.save(root/'report.json', report)
    print(json.dumps({'passed': report['passed'], 'observations': len(report['observations']), 'failures': report['failures']}, indent=2))
    raise SystemExit(0 if report['passed'] else 1)


def validate_records(directory, previous, engine, check, label):
    records = {}
    for path in sorted(directory.rglob('*.tsbuildinfo')):
        info = json.loads(path.read_text()); info = info.get('program', info)
        if 'fileInfos' not in info: continue
        project = path.relative_to(directory).parts[0]
        inputs = {(path.parent/name).resolve() for name in info.get('fileNames', [])}
        for source in inputs:
            if source.is_relative_to(directory) and source.suffix == '.ts' and not source.name.endswith('.d.ts'):
                check(source.is_relative_to(directory/project), label+': referenced implementation excluded '+str(source.relative_to(directory)))
        root_source = directory/project/'index.ts'
        if project in ('app','leaf') and root_source.exists() and 'import ' in root_source.read_text():
            declaration = directory/('lib' if project=='app' else 'app')/'dist/index.d.ts'
            if declaration.exists():check(declaration in inputs,label+': referenced declaration admitted '+project)
        roots = []
        for value in info.get('root', []): roots.extend(range(value[0], value[1]+1) if isinstance(value, list) else [value])
        for index in roots:
            source = (path.parent/info['fileNames'][index-1]).resolve()
            if not source.is_relative_to(directory): continue
            name = str(source.relative_to(directory)); key = str(path.relative_to(directory))+':'+name
            values = info['fileInfos']; value = values[index-1] if isinstance(values, list) else values[str(index-1)]
            value = {'version': value} if isinstance(value, str) else value
            record = {'version': value.get('version'), 'signature': value.get('signature'), 'authored_sha256': c.digest(source)}
            check(bool(record['version']), label+': retained source hash '+name)
            old = previous.get(key)
            if old:
                check((old['version'] != record['version']) == (old['authored_sha256'] != record['authored_sha256']), label+': source version transition '+name)
            if engine == 'home' and record['signature']:
                output = source.parent/'dist'/(source.stem+'.d.ts')
                check(output.exists(), label+': established signature has output '+name)
                if output.exists():
                    import hashlib
                    check(record['signature'] == hashlib.sha1(output.read_bytes()).hexdigest(), label+': signature owns actual declaration '+name)
            records[key] = record; previous[key] = record
    return records


def summarize(directory):
    result = {}
    for path in sorted(directory.rglob('*.tsbuildinfo')):
        info = json.loads(path.read_text()); info = info.get('program', info)
        if 'fileInfos' not in info:
            result[str(path.relative_to(directory))] = {'schema': 'nonincremental'}; continue
        names = info.get('fileNames', [])
        def identity(index):
            absolute = (path.parent/names[index-1]).resolve()
            return str(absolute.relative_to(directory)) if absolute.is_relative_to(directory) else None
        roots = []
        for value in info.get('root', []): roots.extend(range(value[0], value[1]+1) if isinstance(value, list) else [value])
        semantic = []
        for value in info.get('semanticDiagnosticsPerFile', []):
            if isinstance(value, list):
                for diag in value[1]:
                    start = diag.get('start', diag.get('pos')); semantic.append([identity(value[0]), diag['code'], start, diag.get('length', diag.get('end', 0)-(start or 0))])
        values = info['fileInfos']
        record = lambda index: values[index-1] if isinstance(values, list) else values[str(index-1)]
        result[str(path.relative_to(directory))] = {'roots': sorted(identity(i) for i in roots), 'diagnostics': sorted(semantic),
            'pending': sorted(identity(v[0] if isinstance(v, list) else v) for v in info.get('affectedFilesPendingEmit', [])),
            'missing_emit_signatures': sorted(identity(v[0] if isinstance(v, list) else v) for v in info.get('emitSignatures', [])),
            'signature_present': {identity(i): isinstance(record(i), dict) and bool(record(i).get('signature')) for i in roots}}
    return result


if __name__ == '__main__': main()
