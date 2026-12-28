#!/usr/bin/env python3
"""Differential qualification for imported-consumer V3 source maps and declaration maps.

Run sequentially under the repository memory guard; no SDK downloads.
Captures raw streams, full directory snapshots, SHA-256 digests, build-info summaries,
and decoded V3 VLQ segments across ordinary compilation (--project and direct CLI),
--build (single-project and cross-project references), map companion options
(sourceRoot, mapRoot, inlineSources, inlineSourceMap, verbatimModuleSyntax),
and --watch (--project --watch and --build --watch).

Control file scripts/tests/test-ts-consumer-maps-controls.json contains ONLY
classic (5.7.3) vs native (7.0.2) SDK differences generated via --controls-only,
never Home-derived waivers.
"""
from __future__ import annotations

from pathlib import Path
import argparse
import base64
import copy
import importlib.util
import json
import selectors
import shutil
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group
import urllib.parse

spec = importlib.util.spec_from_file_location('inline_maps', Path(__file__).with_name('test-ts-inline-source-map.py'))
im = importlib.util.module_from_spec(spec)
spec.loader.exec_module(im)
nc, w = im.nc, im.w

CONTROL = Path(__file__).with_name('test-ts-consumer-maps-controls.json')
KEYS = ('sourceMap', 'inlineSourceMap', 'inlineSources', 'sourceRoot', 'mapRoot', 'declarationMap', 'verbatimModuleSyntax')
B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'


def decode_vlq_mappings(mappings: str) -> list[list[int]]:
    state = [0, 0, 0, 0, 0]
    out: list[list[int]] = []
    for gen_line, line in enumerate(mappings.split(';')):
        if not line:
            continue
        gen_col = 0
        for seg in line.split(','):
            if not seg:
                continue
            vals: list[int] = []
            i = 0
            while i < len(seg):
                shift = 0
                value = 0
                while True:
                    digit = B64.index(seg[i])
                    i += 1
                    cont = digit & 32
                    value += (digit & 31) << shift
                    shift += 5
                    if not cont:
                        break
                neg = value & 1
                value >>= 1
                vals.append(-value if neg else value)
            gen_col += vals[0]
            if len(vals) == 1:
                out.append([gen_line, gen_col])
            else:
                for k in range(1, len(vals)):
                    state[k] += vals[k]
                entry = [gen_line, gen_col, state[1], state[2], state[3]]
                if len(vals) > 4:
                    entry.append(state[4])
                out.append(entry)
    return out


def dep_source(seed_expr: str = '3', extra_comment: bool = False) -> str:
    prefix = '// upstream revision\n' if extra_comment else ''
    return (
        f'{prefix}'
        'export interface Item {\n'
        '  readonly tag: string;\n'
        '  count: number;\n'
        '}\n'
        'export class Base {\n'
        '  baseCount: number = 10;\n'
        '}\n'
        f'export const seed: number = {seed_expr};\n'
        'export const bonus: number = 4;\n'
        'export const flag: boolean = true;\n'
        'export function add(a: number, b: number): number {\n'
        '  return a + b;\n'
        '}\n'
        'const defaultOffset: number = 7;\n'
        'export default defaultOffset;\n'
    )


def reexport_source(dep_spec: str = './dep') -> str:
    return (
        f"export * from '{dep_spec}';\n"
        f"export * as depNs from '{dep_spec}';\n"
        f"export {{ seed as renamedSeed, type Item as ReexportedItem }} from '{dep_spec}';\n"
    )


def consumer_source(dep_spec: str = './dep', reexport_spec: str = './reexport', multiplier: int = 1) -> str:
    extra_term = f' + {multiplier}' if multiplier > 1 else ''
    return (
        f"import defaultOffset, {{ add, Base, seed as startSeed, bonus, flag, type Item }} from '{dep_spec}';\n"
        f"import * as barrel from '{reexport_spec}';\n"
        'export type Pair = [Item, barrel.ReexportedItem];\n'
        'export interface Summary extends Item {\n'
        '  readonly total: number;\n'
        '}\n'
        'export const summary: { tag: string; count: number; total: number } = {\n'
        "  tag: 'ok',\n"
        '  count: startSeed,\n'
        f'  total: add(defaultOffset, barrel.renamedSeed){extra_term},\n'
        '};\n'
        'export const choose: (item: Item) => number = (item: Item): number =>\n'
        '  flag ? item.count + startSeed : -defaultOffset;\n'
        'export function compute(input: Item, extra: number = barrel.depNs.seed): number {\n'
        '  const local: number = add(input.count, extra);\n'
        '  return local;\n'
        '}\n'
        'export class ConsumerBox extends Base implements Item {\n'
        "  tag: string = 'box';\n"
        '  count: number = startSeed;\n'
        '  read(): number {\n'
        '    return add(this.count, this.baseCount);\n'
        '  }\n'
        '}\n'
        "const exportedDefault: Summary = { tag: 'def', count: startSeed, total: defaultOffset };\n"
        'export { exportedDefault as namedSummary, type Summary as PublicSummary };\n'
        'export default exportedDefault;\n'
    )


def types_only_source(dep_spec: str = './dep') -> str:
    return (
        f"import {{ type Item }} from '{dep_spec}';\n"
        'export interface PureConsumer extends Item {\n'
        '  readonly label: string;\n'
        '}\n'
        f"export {{ type Item as PureItem }} from '{dep_spec}';\n"
    )


def canonical(text: str, directory: Path) -> str:
    return text.replace(urllib.parse.quote(str(directory), safe='/:@'), '<ROOT>').replace(str(directory), '<ROOT>')


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('home', 'classic', 'native', 'output'):
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--controls-only', action='store_true')
    parser.add_argument('--watch', action='store_true')
    parser.add_argument('--case', action='append')
    args = parser.parse_args()

    root = args.output.resolve()
    root.mkdir(parents=True, exist_ok=False)
    shutil.copyfile(__file__, root / 'runner.py')

    engines = {
        k: getattr(args, k).resolve()
        for k in (('classic', 'native') if args.controls_only else ('home', 'classic', 'native'))
    }
    report = {
        'passed': False,
        'compilers': {},
        'observations': [],
        'failures': [],
        'version_differences': [
            'Native 7.0.2 diagnostics, exits, and V3 source-map/declaration-map segments are Home policy; classic 5.7.3 differences are pinned strictly from SDK-only controls.',
            'Only fixture absolute roots and watch clock/complete duplicate SDK cycles are normalized; raw streams, bytes, and decoded V3 VLQ segments are retained.',
            'Home nonincremental build records retain full validated state with homeIncremental=false; SDK nonincremental records are minimal.',
            'Home retains established declaration signatures only and preserves byte-identical outputs during active watch.',
        ],
    }

    def check(ok: bool, label: str) -> None:
        if not ok:
            report['failures'].append(label)

    for engine, exe in engines.items():
        r = _run_process_group([str(exe), '--version'], capture_output=True, text=True, timeout=15)
        assert r.returncode == 0 and not r.stderr
        if engine != 'home':
            assert r.stdout.strip() == 'Version ' + {'classic': '5.7.3', 'native': '7.0.2'}[engine]
        report['compilers'][engine] = {'path': str(exe), 'sha256': im.digest(exe), 'version': r.stdout}
    report['compilers']['classic']['implementation_sha256'] = im.digest(engines['classic'].parent.parent / 'lib/_tsc.js')

    def record(case: str, mode: str, engine: str, phase: str, d: Path, cmd: list[str], before: dict, authored: dict, run: dict) -> None:
        after = im.snapshot(d)
        capture = root / 'captures' / case / engine / phase
        shutil.copytree(d, capture)
        label = '/'.join((case, engine, phase))
        row = {
            'case': case,
            'mode': mode,
            'engine': engine,
            'phase': phase,
            'cwd': str(d),
            'command': cmd,
            'before': before,
            'authored_before': authored,
            'after': after,
            'capture': str(capture.relative_to(root)),
            **run,
        }
        row['changed'] = sorted(
            n for n in set(before) | set(after)
            if before.get(n) != after.get(n) and n.endswith(('.js', '.d.ts', '.map', '.tsbuildinfo'))
        )
        row['info'] = {str(p.relative_to(d)): json.loads(p.read_text()) for p in d.rglob('*.tsbuildinfo')}
        summary = nc.summarize(d)
        for info_name, summary_rec in summary.items():
            if summary_rec.get('schema') == 'nonincremental':
                continue
            raw_info = row['info'][info_name]
            raw_prog = raw_info.get('program', raw_info)
            opts = raw_prog.get('options', {})
            if not (opts.get('declaration') or opts.get('composite')) or opts.get('noEmit'):
                continue
            pending_decl_ids = {
                v[0] if isinstance(v, list) else v
                for v in raw_prog.get('affectedFilesPendingEmit', [])
                if not isinstance(v, list) or (v[1] & 16)
            } | {
                v[0] if isinstance(v, list) else v
                for v in raw_prog.get('emitSignatures', [])
            }
            root_ids: list[int] = []
            for val in raw_prog.get('root', []):
                root_ids.extend(range(val[0], val[1] + 1) if isinstance(val, list) else [val])
            file_names = raw_prog.get('fileNames', [])
            file_infos = raw_prog['fileInfos']
            for idx in root_ids:
                abs_src = ((d / info_name).parent / file_names[idx - 1]).resolve()
                if not abs_src.is_relative_to(d):
                    continue
                rel_src = str(abs_src.relative_to(d))
                fi_entry = file_infos[idx - 1] if isinstance(file_infos, list) else file_infos[str(idx - 1)]
                if isinstance(fi_entry, str) and idx not in pending_decl_ids:
                    parts = Path(rel_src).parts
                    proj = parts[0] if parts[0] in ('lib', 'app') else ''
                    dts_rel = (Path(proj) / 'types' / Path(*parts[2:]).with_suffix('.d.ts')) if proj else (Path('types') / Path(*parts[1:]).with_suffix('.d.ts'))
                    dts_file = d / dts_rel
                    check(
                        dts_file.exists() and dts_file.read_text().split('//# sourceMappingURL=')[0] == abs_src.read_text(),
                        label + ': compressed bare-string signature owns identical declaration body ' + rel_src,
                    )
                    summary_rec['signature_present'][rel_src] = True
        row['build_info'] = summary
        row['map_options'] = {
            n: {k: v for k, v in info.get('options', {}).items() if k in KEYS}
            for n, info in row['info'].items()
        }
        row['normalized_stdout'] = canonical(
            nc.c.watch_payload(run['stdout']) if args.watch else nc.o.CLOCK.sub('', run['stdout']),
            d,
        )
        check(not run['stderr'], label + ': stderr')
        if args.watch:
            check(run.get('exit') is None and not run.get('timeout'), label + ': live complete watch cycle')
            prefix = (
                'Starting compilation in watch mode...\n'
                if phase == 'initial' or phase.startswith('restart-')
                else 'File change detected. Starting incremental compilation...\n'
            )
            payload = row['normalized_stdout']
            change = 'File change detected. Starting incremental compilation...\n'
            cycle = payload.split(change)[0] if prefix != change else change + payload[len(change):].split(change)[0]
            check(payload.startswith(prefix) and cycle.endswith('Watching for file changes.\n'), label + ': framed watch stream')
            repeated = change + cycle[len(prefix):]
            check(payload in [cycle + repeated * i for i in range(1 if engine == 'home' else 3)], label + ': duplicate cycle policy')
            row['normalized_stdout'] = cycle

        for n, v in authored.items():
            if n.endswith('.json') or n.endswith('unrelated.js') or (n.endswith('.ts') and not n.endswith('.d.ts')):
                check(after.get(n) == v, label + ': authored/untouched ' + n)
        if '--dry' in cmd:
            check(before == after, label + ': dry writes')

        row['outputs'] = {}
        row['maps'] = {}
        row['decoded_maps'] = {}
        for n in after:
            if not n.endswith(('.js', '.d.ts', '.map')) or n.endswith('unrelated.js'):
                continue
            text = (d / n).read_text()
            row['outputs'][n] = canonical(text, d)
            sm = None
            encoded = ''
            body = ''
            if n.endswith('.map'):
                sm = json.loads(text)
            elif '//# sourceMappingURL=data:application/json;base64,' in text:
                body, encoded = text.rsplit('//# sourceMappingURL=data:application/json;base64,', 1)
                sm = json.loads(base64.b64decode(encoded, validate=True))
                check(body.endswith('\n'), label + ': inline separator ' + n)
            if sm is None:
                continue
            js_source_for_check = (d / n.removesuffix('.map')).read_text() if n.endswith('.js.map') and (d / n.removesuffix('.map')).exists() else (body if not n.endswith('.map') else '')
            js_body_lines = [ln for ln in js_source_for_check.splitlines() if not ln.startswith('//# sourceMappingURL=')]
            is_erased_js_module = (n.endswith(('.js', '.js.map')) and js_body_lines == ['export {};'])
            mappings_ok = (sm['mappings'] == '') if is_erased_js_module else bool(sm['mappings'])
            check(sm['version'] == 3 and mappings_ok and bool(sm['sources']), label + ': real V3 map ' + n)
            check(sm['file'] == Path(n.removesuffix('.map')).name, label + ': map generated filename ' + n)
            if n.endswith('.d.ts.map'):
                check('sourcesContent' not in sm, label + ': declaration map embeds no source')
            if 'sourcesContent' in sm and n in row['changed']:
                authored_sources = [(d / x).read_text() for x in authored if x.endswith('.ts') and not x.endswith('.d.ts')]
                check(all(s in authored_sources for s in sm['sourcesContent']), label + ': current embedded source ' + n)
            segments = decode_vlq_mappings(sm['mappings'])
            check(
                all(len(seg) >= 5 and all(v >= 0 for v in seg) for seg in segments),
                label + ': valid decoded V3 VLQ segments ' + n,
            )
            canonical_sm = json.loads(canonical(json.dumps(sm), d))
            row['maps'][n] = canonical_sm
            row['decoded_maps'][n] = {'segment_count': len(segments), 'segments': segments}
            if not n.endswith('.map'):
                decoded = base64.b64decode(encoded, validate=True).decode()
                row['outputs'][n] = (
                    canonical(body, d)
                    + '//# sourceMappingURL=data:application/json;base64,'
                    + base64.b64encode(canonical(decoded, d).encode()).decode()
                )

        for n, info in row['info'].items():
            check(info['version'] == {'home': '5.6.0', 'classic': '5.7.3', 'native': '7.0.2'}[engine], label + ': versioned state')
            roots = row['build_info'].get(n, {}).get('roots', [])
            own_error = any(source + '(' in row['stdout'] for source in roots)
            if n.startswith(('lib/', 'app/')):
                own_error = own_error or n.split('/')[0] + '/tsconfig.json(' in row['stdout']
            if len(row['info']) == 1:
                own_error = own_error or 'error TS' in row['stdout']
            if engine == 'home' and n in row['changed'] and own_error:
                check(
                    bool(info.get('errors'))
                    or any(isinstance(v, list) for v in info.get('semanticDiagnosticsPerFile', []))
                    or bool(info.get('emitDiagnosticsPerFile')),
                    label + ': retained error state',
                )

        report['observations'].append(row)
        (capture / 'run.json').write_text(json.dumps(row, indent=2) + '\n')
        (root / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
        print(label + ' captured', flush=True)

    cases = [
        ('plain-project', 'project', 'plain'),
        ('incremental-project', 'project', 'incremental'),
        ('composite-project', 'project', 'composite'),
        ('references-build', 'build', 'references'),
        ('plain-build', 'build', 'plain'),
        ('noemit-project', 'project', 'noemit'),
        ('nocheck-build', 'build', 'nocheck'),
        ('direct', 'direct', 'incremental'),
    ]
    if args.watch:
        cases = [(mode + '-' + flag, mode, flag) for mode in ('project', 'build') for flag in ('config', 'override')]

    for case, mode, kind in cases:
        if args.case and case not in args.case:
            continue
        is_split_refs = (kind == 'references') or (args.watch and mode == 'build')
        for engine, exe in engines.items():
            d = root / case / engine
            d.mkdir(parents=True)

            def put(name: str, value: object) -> None:
                p = d / name
                p.parent.mkdir(parents=True, exist_ok=True)
                w.publish(p, value if isinstance(value, str) else json.dumps(value, indent=2) + '\n')

            co: dict[str, object] = {
                'strict': True,
                'target': 'ESNext',
                'module': 'ESNext',
                'noEmitOnError': True,
                'sourceMap': True,
                'declaration': True,
                'declarationMap': True,
                'sourceRoot': '',
                'mapRoot': '',
                'inlineSources': False,
            }
            if kind != 'plain':
                co['incremental'] = True
            if kind in ('composite', 'references') or (args.watch and mode == 'build'):
                co['composite'] = True
            if kind == 'noemit':
                co['noEmit'] = True
            if kind == 'nocheck':
                co['noCheck'] = True

            def save_base() -> None:
                put('base.json', {'compilerOptions': co})

            src_dir = 'src space'
            dep_rel = f'{src_dir}/dep.ts'
            reexport_rel = f'{src_dir}/reexport.ts'
            consumer_rel = f'{src_dir}/consumer.ts'
            types_rel = f'{src_dir}/types_only.ts'

            if mode == 'direct':
                put(dep_rel, dep_source())
                put(reexport_rel, reexport_source())
                put(consumer_rel, consumer_source())
                put(types_rel, types_only_source())
            elif is_split_refs:
                save_base()
                lib_cfg = {
                    'extends': '../base.json',
                    'compilerOptions': {'outDir': 'dist', 'rootDir': src_dir, 'declarationDir': 'types'},
                    'files': [dep_rel, reexport_rel],
                }
                app_cfg = {
                    'extends': '../base.json',
                    'compilerOptions': {'outDir': 'dist', 'rootDir': src_dir, 'declarationDir': 'types'},
                    'references': [{'path': '../lib'}],
                    'files': [consumer_rel, types_rel],
                }
                put('lib/tsconfig.json', lib_cfg)
                put('lib/' + dep_rel, dep_source())
                put('lib/' + reexport_rel, reexport_source())
                put('app/tsconfig.json', app_cfg)
                put('app/' + consumer_rel, consumer_source('../../lib/' + src_dir + '/dep', '../../lib/' + src_dir + '/reexport'))
                put('app/' + types_rel, types_only_source('../../lib/' + src_dir + '/dep'))
                put('tsconfig.json', {'files': [], 'references': [{'path': './app'}]})
            else:
                save_base()
                lib_cfg = {
                    'extends': '../base.json',
                    'compilerOptions': {'outDir': 'dist', 'rootDir': src_dir, 'declarationDir': 'types'},
                    'files': [dep_rel, reexport_rel, consumer_rel, types_rel],
                }
                put('lib/tsconfig.json', lib_cfg)
                put('lib/' + dep_rel, dep_source())
                put('lib/' + reexport_rel, reexport_source())
                put('lib/' + consumer_rel, consumer_source())
                put('lib/' + types_rel, types_only_source())
                put('tsconfig.json', {'files': [], 'references': [{'path': './lib'}]})

            put('lib/dist/unrelated.js', '// another tool owns this\n')

            command = [str(exe)]
            if mode == 'direct':
                command += [
                    dep_rel, reexport_rel, consumer_rel, types_rel,
                    '--target', 'ESNext', '--module', 'ESNext', '--strict', '--noEmitOnError',
                    '--declaration', '--declarationMap', '--sourceMap',
                    '--outDir', 'dist', '--declarationDir', 'types',
                    '--incremental', '--tsBuildInfoFile', 'state.tsbuildinfo',
                ]
                if engine != 'classic':
                    command += ['--ignoreConfig']
            else:
                command += ['--build' if mode == 'build' else '--project', 'tsconfig.json' if mode == 'build' else 'lib']
            command += ['--pretty', 'false']

            values: dict[str, object] = {
                'sourceRoot': '',
                'mapRoot': '',
                'inlineSources': False,
                'sourceMap': True,
                'inlineSourceMap': False,
                'verbatimModuleSyntax': False,
            }

            def flags(vals: dict[str, object]) -> list[str]:
                return [
                    part
                    for k, v in vals.items()
                    if v != ''
                    for part in ('--' + k, str(v).lower() if isinstance(v, bool) else str(v))
                ]

            stages: list[tuple[str, dict[str, object] | None]] = [
                ('initial', None),
                ('inline-sources', {'inlineSources': True}),
                ('current', {}),
                ('verbatim-on', {'verbatimModuleSyntax': True}),
                ('verbatim-off', {'verbatimModuleSyntax': False, 'inlineSources': False}),
                ('source-relative', {'sourceRoot': '../source space'}),
                ('map-relative', {'sourceRoot': '', 'mapRoot': '../maps space', 'inlineSources': True}),
                ('map-url', {'mapRoot': 'https://example.test/maps'}),
                ('inline-map', {'mapRoot': '', 'sourceMap': False, 'inlineSourceMap': True, 'sourceRoot': 'https://example.test/src', 'inlineSources': True}),
                ('external-restore', {'sourceMap': True, 'inlineSourceMap': False, 'sourceRoot': '', 'inlineSources': False}),
                ('upstream-shift', {}),
                ('consumer-edit', {}),
                ('error', {}),
                ('retained', {}),
                ('recover', {}),
                ('declarations', {}),
                ('return-js', {}),
            ]
            if mode == 'build':
                stages += [('dry', {}), ('force', {}), ('clean-dry', {}), ('clean', {}), ('rebuild', {})]
            if args.watch:
                stages = [
                    ('initial', None),
                    ('upstream-shift', {}),
                    ('consumer-edit', {}),
                    ('verbatim-on', {'verbatimModuleSyntax': True}),
                    ('map-companions', {'verbatimModuleSyntax': False, 'inlineSources': True, 'sourceRoot': '../source space', 'mapRoot': '../maps space'}),
                    ('error', {}),
                    ('recover', {}),
                    ('inline-map', {'mapRoot': '', 'sourceRoot': '', 'sourceMap': False, 'inlineSourceMap': True}),
                    ('restart-on', {}),
                    ('restart-off', {}),
                ]

            dep_target = dep_rel if mode == 'direct' else 'lib/' + dep_rel
            consumer_target = consumer_rel if mode == 'direct' else ('app/' if is_split_refs else 'lib/') + consumer_rel
            dep_imp = '../../lib/' + src_dir + '/dep' if is_split_refs else './dep'
            reexp_imp = '../../lib/' + src_dir + '/reexport' if is_split_refs else './reexport'

            process = selector = None

            def stop() -> None:
                if process is None:
                    return
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
                selector.close()
                process.stdout.close()
                process.stderr.close()

            shifted = False
            edited_consumer = False
            try:
                for phase, changes in stages:
                    before = im.snapshot(d)
                    if phase == 'upstream-shift':
                        shifted = True
                        put(dep_target, dep_source('5', extra_comment=True))
                    elif phase == 'consumer-edit':
                        edited_consumer = True
                        put(consumer_target, consumer_source(dep_imp, reexp_imp, multiplier=2))
                    elif phase == 'error':
                        put(dep_target, dep_source('"bad"', extra_comment=shifted))
                    elif phase == 'recover':
                        put(dep_target, dep_source('5' if shifted else '3', extra_comment=shifted))
                        if edited_consumer:
                            put(consumer_target, consumer_source(dep_imp, reexp_imp, multiplier=2))

                    if changes is not None:
                        values.update(changes)
                    selected = flags(values) if changes is not None else []
                    if mode == 'project' and not args.watch and changes:
                        co.update(values)
                        if values['sourceRoot']:
                            co['sourceRoot'] = 'inherited/source'
                        if values['mapRoot']:
                            co['mapRoot'] = 'inherited/maps'
                        co['inlineSources'] = not bool(values['inlineSources'])
                        save_base()
                    if mode == 'build' or args.watch:
                        if changes:
                            co.update(changes)
                            save_base()
                        selected = []
                    if phase == 'declarations':
                        selected += ['--emitDeclarationOnly']
                    if phase == 'return-js':
                        selected += ['--emitDeclarationOnly', 'false']
                    selected += {
                        'dry': ['--dry'],
                        'force': ['--force'],
                        'clean-dry': ['--clean', '--dry'],
                        'clean': ['--clean'],
                    }.get(phase, [])

                    if args.watch:
                        if phase.startswith('restart-'):
                            stop()
                            process = None
                        if process is None:
                            override: list[str] = []
                            if kind == 'override' and mode == 'project':
                                override = ['--inlineSources', 'false', '--sourceRoot', 'override/source', '--mapRoot', 'override/maps']
                            if kind == 'override' and mode == 'build':
                                override = ['--sourceMap', 'true', '--inlineSourceMap', 'false']
                            if phase == 'restart-on' and mode == 'project':
                                override = ['--inlineSources', 'true', '--sourceRoot', 'restart/source']
                            if phase == 'restart-off' and mode == 'project':
                                override = ['--inlineSources', 'false']
                            cmd = command + ['--watch', '--preserveWatchOutput', *override]
                            authored = im.snapshot(d)
                            process = subprocess.Popen(
                                cmd, cwd=d, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0, start_new_session=True,
                            )
                            selector = selectors.DefaultSelector()
                            selector.register(process.stdout, selectors.EVENT_READ, 'stdout')
                            selector.register(process.stderr, selectors.EVENT_READ, 'stderr')
                        else:
                            authored = im.snapshot(d)
                        record(case, mode, engine, phase, d, cmd, before, authored, w.wait(process, selector))
                    else:
                        cmd = command + selected
                        authored = im.snapshot(d)
                        run = _run_process_group(cmd, cwd=d, capture_output=True, text=True, timeout=30)
                        record(case, mode, engine, phase, d, cmd, before, authored, {'stdout': run.stdout, 'stderr': run.stderr, 'exit': run.returncode})
            finally:
                stop()

    indexed = {(r['case'], r['engine'], r['phase']): r for r in report['observations']}
    comparable = ('normalized_stdout', 'exit', 'changed', 'build_info', 'map_options', 'outputs', 'maps', 'decoded_maps')
    differences = {}
    for row in report['observations']:
        if row['engine'] != 'classic':
            continue
        native = indexed[row['case'], 'native', row['phase']]
        diff = {k: row.get(k) for k in comparable if row.get(k) != native.get(k)}
        if diff:
            differences[row['case'] + '/' + row['phase']] = diff

    if args.controls_only:
        (root / 'reference-differences.json').write_text(json.dumps(differences, indent=2) + '\n')
    else:
        controls = json.loads(CONTROL.read_text())['watch' if args.watch else 'matrix']
        shutil.copyfile(CONTROL, root / CONTROL.name)
        for k, v in differences.items():
            check(v == controls.get(k), k + ': pinned SDK difference')
        expected_plain_roots = sorted([
            f'lib/{src_dir}/consumer.ts',
            f'lib/{src_dir}/dep.ts',
            f'lib/{src_dir}/reexport.ts',
            f'lib/{src_dir}/types_only.ts',
        ])
        for row in report['observations']:
            if row['engine'] == 'native':
                continue
            case, engine, phase = (row[k] for k in ('case', 'engine', 'phase'))
            label = '/'.join((case, engine, phase))
            native = indexed[case, 'native', phase]
            expected = copy.deepcopy(native)
            if engine == 'classic':
                expected.update(controls.get(case + '/' + phase, {}))
            for key in ('normalized_stdout', 'exit', 'outputs', 'maps', 'decoded_maps'):
                check(row.get(key) == expected.get(key), label + ': ' + key)
            if engine == 'home':
                if args.watch and (row['mode'] == 'build' or (phase != 'initial' and not phase.startswith('restart-'))):
                    retained = [
                        n for n in expected['changed']
                        if n.endswith(('.js', '.d.ts', '.map'))
                        and n in row['before']
                        and row['before'][n] == row['after'].get(n)
                        and n in native['before']
                        and native['before'][n]['sha256'] == native['after'].get(n, {}).get('sha256')
                    ]
                    expected['changed'] = [n for n in expected['changed'] if n not in retained]
                    row['retained_identical_outputs'] = retained
                for n, info in expected['build_info'].items():
                    if info.get('schema') == 'nonincremental':
                        actual = row['build_info'].get(n, {})
                        check(row['info'].get(n, {}).get('homeIncremental') is False, label + ': nonincremental ownership')
                        check(
                            actual.get('roots') == expected_plain_roots and actual.get('check_pending') == info.get('check_pending'),
                            label + ': retained roots/validation',
                        )
                        expected['build_info'][n] = actual
                        expected['map_options'][n] = row['map_options'].get(n, {})
                    elif case == 'noemit-project':
                        info['signature_present'] = {k: False for k in info.get('signature_present', {})}
            for key in ('changed', 'build_info', 'map_options'):
                check(row[key] == expected[key], label + ': ' + key)

    report['passed'] = not report['failures']
    (root / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps({'passed': report['passed'], 'observations': len(report['observations']), 'failures': report['failures']}, indent=2))
    raise SystemExit(0 if report['passed'] else 1)


if __name__ == '__main__':
    main()
