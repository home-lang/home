#!/usr/bin/env python3
"""Differential qualification for invalid and cyclic configuration/reference graph diagnostics.

Run sequentially under the repository memory guard; no SDK downloads.
Captures raw streams, exits, full directory snapshots, SHA-256 digests, and build-info
summaries across ordinary compilation (--project), solution builds (--build, --verbose,
--dry, --clean, --clean --dry, --force), and live --watch (--project --watch and
--build --watch).

Control file scripts/tests/test-ts-graph-diagnostics-controls.json contains ONLY
classic (5.7.3) vs native (7.0.2) SDK differences generated via --controls-only,
never Home-derived waivers.
"""
from __future__ import annotations

from pathlib import Path
import argparse
import copy
import importlib.util
import json
import os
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

CONTROL = Path(__file__).with_name('test-ts-graph-diagnostics-controls.json')
NATIVE_PANIC_PHASES = {
    ('extends-and-references-types', 'ref-num-path-project'),
    ('extends-and-references-types', 'ref-num-path-build'),
}
NATIVE_SELF_REDIRECT_PHASES = {
    ('reference-cycles', 'self-project'),
    ('reference-cycles', 'sibling-2cycle-project-app'),
}


def canonical(text: str, directory: Path) -> str:
    real = str(directory.resolve())
    raw = str(directory)
    return (
        text.replace(urllib.parse.quote(real, safe='/:@'), '<ROOT>')
        .replace(urllib.parse.quote(raw, safe='/:@'), '<ROOT>')
        .replace(real, '<ROOT>')
        .replace(raw, '<ROOT>')
    )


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
            'Native 7.0.2 diagnostics, locations, and exits (including exit code 4 on TS6202 reference cycles) are Home policy; classic 5.7.3 differences are pinned strictly from SDK-only controls.',
            'Only fixture absolute roots and watch clock/complete duplicate SDK cycles are normalized; raw streams, exits, and output bytes are retained.',
            'Native 7.0.2 prints an unformatted {0} placeholder on TS18000 circular extends diagnostics; Home emits the full cycle chain pinned from classic 5.7.3 controls while matching native exits, files, and build-info state.',
            'Native 7.0.2 panics in Go parseProjectReference on non-string references[].path values, and under ordinary --project misclassifies cyclic self-referenced roots as external redirects (roots=[]); both native behaviors are asserted while Home matches classic 5.7.3 controls.',
            'Home nonincremental build records retain full validated state with homeIncremental=false; SDK nonincremental records are minimal. Home retains established declaration signatures only, conservatively retains pending semantic markers on own-config errors, and preserves byte-identical outputs during active watch.',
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

    def record(
        case: str,
        mode: str,
        engine: str,
        phase: str,
        d: Path,
        cmd: list[str],
        before: dict,
        authored: dict,
        run: dict,
    ) -> None:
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
        row['info'] = {str(p.relative_to(d)): json.loads(p.read_text()) for p in sorted(d.rglob('*.tsbuildinfo'))}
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
                    summary_rec['signature_present'][rel_src] = True
        row['build_info'] = summary
        row['normalized_stdout'] = canonical(
            nc.c.watch_payload(run['stdout']) if args.watch else nc.o.CLOCK.sub('', run['stdout']),
            d,
        )
        is_native_panic = engine == 'native' and (case, phase) in NATIVE_PANIC_PHASES
        if is_native_panic:
            check(
                run.get('exit') == 2
                and 'panic: interface conversion:' in run.get('stderr', '')
                and 'parseProjectReference' in run.get('stderr', ''),
                label + ': known native Go panic on non-string references[].path',
            )
        else:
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
            check(payload in [cycle + repeated * i for i in range(1 if engine == 'home' else 4)], label + ': duplicate cycle policy')
            row['normalized_stdout'] = cycle

        for n, v in authored.items():
            if n.endswith('.json') or n.endswith('unrelated.js') or (n.endswith('.ts') and not n.endswith('.d.ts')):
                check(after.get(n) == v, label + ': authored/untouched ' + n)
        if '--dry' in cmd:
            check(before == after, label + ': dry writes')

        row['outputs'] = {}
        for n in sorted(after):
            if not n.endswith(('.js', '.d.ts', '.map')) or n.endswith('unrelated.js'):
                continue
            row['outputs'][n] = canonical((d / n).read_text(), d)

        for n, info in row['info'].items():
            check(info['version'] == {'home': '5.6.0', 'classic': '5.7.3', 'native': '7.0.2'}[engine], label + ': versioned state')
            roots = row['build_info'].get(n, {}).get('roots', [])
            own_error = any(source + '(' in row['stdout'] for source in roots)
            proj_prefix = n.split('/')[0]
            subprojects = ('lib', 'app', 'mid', 'leaf', 'spare', 'a', 'b', 'c', 'sub', 'noemit_lib')
            if proj_prefix in subprojects:
                own_error = own_error or proj_prefix + '/tsconfig.json(' in row['stdout']
            elif len(row['info']) == 1 and n != 'shared.tsbuildinfo':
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

    base_co = {
        'strict': True,
        'target': 'ESNext',
        'module': 'ESNext',
        'outDir': 'dist',
        'incremental': True,
        'noEmitOnError': True,
    }
    emit_co = {
        'strict': True,
        'target': 'ESNext',
        'module': 'ESNext',
        'outDir': 'dist',
        'incremental': True,
        'noEmitOnError': False,
    }
    comp_co = {
        'composite': True,
        'strict': True,
        'target': 'ESNext',
        'module': 'ESNext',
        'outDir': 'dist',
        'noEmitOnError': True,
    }
    non_comp_co = {
        'strict': True,
        'target': 'ESNext',
        'module': 'ESNext',
        'outDir': 'dist',
    }

    def build_matrix_cases() -> list[tuple[str, list[tuple[str, str, list[str], dict[str, object] | None, bool]]]]:
        """Each stage is (phase, mode, cli_args, files_update, reset_dir)."""
        cases: list[tuple[str, list[tuple[str, str, list[str], dict[str, object] | None, bool]]]] = []

        # 1. extends-self-and-chain-cycles (13 phases)
        self_files = {
            'tsconfig.json': {'extends': './tsconfig.json', 'compilerOptions': base_co, 'files': ['index.ts']},
            'index.ts': 'export const x: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        chain_files = {
            'tsconfig.json': {'extends': './a.json', 'compilerOptions': comp_co, 'files': ['index.ts']},
            'a.json': {'extends': './b.json'},
            'b.json': {'extends': './a.json'},
            'index.ts': 'export const x: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        emit_cycle_files = {
            'tsconfig.json': {'extends': './tsconfig.json', 'compilerOptions': emit_co, 'files': ['index.ts']},
            'index.ts': 'export const x: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        cases.append((
            'extends-self-and-chain-cycles',
            [
                ('self-project', 'project', ['-p', 'tsconfig.json', '--pretty', 'false'], self_files, True),
                ('self-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], self_files, True),
                ('self-build-verbose', 'build', ['-b', 'tsconfig.json', '--verbose', '--pretty', 'false'], self_files, True),
                ('self-build-dry', 'build', ['-b', 'tsconfig.json', '--dry', '--pretty', 'false'], self_files, True),
                ('self-build-clean', 'build', ['-b', 'tsconfig.json', '--clean', '--pretty', 'false'], self_files, True),
                ('chain-project', 'project', ['-p', 'tsconfig.json', '--pretty', 'false'], chain_files, True),
                ('chain-warm-project', 'project', ['-p', 'tsconfig.json', '--pretty', 'false'], None, False),
                ('chain-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], chain_files, True),
                ('chain-warm-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], None, False),
                ('chain-recover-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], {'b.json': {'compilerOptions': {'declarationMap': True}}}, False),
                ('chain-current-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], None, False),
                ('emit-cycle-project', 'project', ['-p', 'tsconfig.json', '--pretty', 'false'], emit_cycle_files, True),
                ('emit-cycle-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], emit_cycle_files, True),
            ],
        ))

        # 2. extends-array-and-missing (16 phases)
        arr_cycle_files = {
            'tsconfig.json': {'extends': ['./ok.json', './a.json'], 'compilerOptions': emit_co, 'files': ['index.ts']},
            'ok.json': {'compilerOptions': {'declaration': True}},
            'a.json': {'extends': './b.json'},
            'b.json': {'extends': './a.json'},
            'index.ts': 'export const x: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        missing_rel_files = {
            'tsconfig.json': {'extends': './missing.json', 'compilerOptions': base_co, 'files': ['index.ts']},
            'index.ts': 'export const x: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        nested_missing_files = {
            'tsconfig.json': {'extends': './sub/a.json', 'compilerOptions': base_co, 'files': ['index.ts']},
            'sub/a.json': {'extends': './missing.json'},
            'index.ts': 'export const x: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        variants_files = {
            'noext.json': {'extends': './missing', 'compilerOptions': emit_co, 'files': ['index.ts']},
            'slashdir.json': {'extends': './missing-dir/', 'compilerOptions': emit_co, 'files': ['index.ts']},
            'pkg.json': {'extends': '@missing-scope/tsconfig/base.json', 'compilerOptions': base_co, 'files': ['index.ts']},
            'arrpkg.json': {'extends': ['./ok.json', '@missing/pkg/base.json'], 'compilerOptions': emit_co, 'files': ['index.ts']},
            'nestedpkg.json': {'extends': './sub/a.json', 'compilerOptions': emit_co, 'files': ['index.ts']},
            'sub/a.json': {'extends': '@missing/pkg/base.json'},
            'ok.json': {'compilerOptions': {'declaration': True}},
            'index.ts': 'export const x: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        cases.append((
            'extends-array-and-missing',
            [
                ('array-cycle-project', 'project', ['-p', 'tsconfig.json', '--pretty', 'false'], arr_cycle_files, True),
                ('array-cycle-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], arr_cycle_files, True),
                ('array-cycle-dry', 'build', ['-b', 'tsconfig.json', '--dry', '--pretty', 'false'], arr_cycle_files, True),
                ('missing-rel-project', 'project', ['-p', 'tsconfig.json', '--pretty', 'false'], missing_rel_files, True),
                ('missing-rel-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], missing_rel_files, True),
                ('missing-rel-dry', 'build', ['-b', 'tsconfig.json', '--dry', '--pretty', 'false'], missing_rel_files, True),
                ('missing-rel-clean', 'build', ['-b', 'tsconfig.json', '--clean', '--pretty', 'false'], missing_rel_files, True),
                ('nested-missing-project', 'project', ['-p', 'tsconfig.json', '--pretty', 'false'], nested_missing_files, True),
                ('nested-missing-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], nested_missing_files, True),
                ('noext-project', 'project', ['-p', 'noext.json', '--pretty', 'false'], variants_files, True),
                ('noext-build', 'build', ['-b', 'noext.json', '--pretty', 'false'], variants_files, True),
                ('slashdir-project', 'project', ['-p', 'slashdir.json', '--pretty', 'false'], variants_files, True),
                ('pkg-project', 'project', ['-p', 'pkg.json', '--pretty', 'false'], variants_files, True),
                ('pkg-build', 'build', ['-b', 'pkg.json', '--pretty', 'false'], variants_files, True),
                ('array-pkg-build', 'build', ['-b', 'arrpkg.json', '--pretty', 'false'], variants_files, True),
                ('nested-pkg-build', 'build', ['-b', 'nestedpkg.json', '--pretty', 'false'], variants_files, True),
            ],
        ))

        # 3. extends-and-references-types (12 phases)
        types_files = {
            'ext-num.json': {'extends': 123, 'compilerOptions': base_co, 'files': ['index.ts']},
            'ext-arr.json': {'extends': ['./ok.json', 456], 'compilerOptions': emit_co, 'files': ['index.ts']},
            'ok.json': {'compilerOptions': {'declaration': True}},
            'not-array.json': {'compilerOptions': base_co, 'files': ['index.ts'], 'references': './lib'},
            'elem-num.json': {'compilerOptions': base_co, 'files': ['index.ts'], 'references': [123]},
            'no-path.json': {'compilerOptions': base_co, 'files': ['index.ts'], 'references': [{}]},
            'num-path.json': {'compilerOptions': base_co, 'files': ['index.ts'], 'references': [{'path': 123}]},
            'index.ts': 'export const x: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        cases.append((
            'extends-and-references-types',
            [
                ('ext-num-project', 'project', ['-p', 'ext-num.json', '--pretty', 'false'], types_files, True),
                ('ext-num-build', 'build', ['-b', 'ext-num.json', '--pretty', 'false'], types_files, True),
                ('ext-arr-num-project', 'project', ['-p', 'ext-arr.json', '--pretty', 'false'], types_files, True),
                ('ext-arr-num-build', 'build', ['-b', 'ext-arr.json', '--pretty', 'false'], types_files, True),
                ('ref-not-array-project', 'project', ['-p', 'not-array.json', '--pretty', 'false'], types_files, True),
                ('ref-not-array-build', 'build', ['-b', 'not-array.json', '--pretty', 'false'], types_files, True),
                ('ref-elem-num-project', 'project', ['-p', 'elem-num.json', '--pretty', 'false'], types_files, True),
                ('ref-elem-num-build', 'build', ['-b', 'elem-num.json', '--pretty', 'false'], types_files, True),
                ('ref-no-path-project', 'project', ['-p', 'no-path.json', '--pretty', 'false'], types_files, True),
                ('ref-no-path-build', 'build', ['-b', 'no-path.json', '--pretty', 'false'], types_files, True),
                ('ref-num-path-project', 'project', ['-p', 'num-path.json', '--pretty', 'false'], types_files, True),
                ('ref-num-path-build', 'build', ['-b', 'num-path.json', '--pretty', 'false'], types_files, True),
            ],
        ))

        # 4. reference-cycles (17 phases)
        ref_self_files = {
            'tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '.'}]},
            'index.ts': 'export const x: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        ref_sibling_files = {
            'tsconfig.json': {'files': [], 'references': [{'path': './spare'}, {'path': './app'}]},
            'spare/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts']},
            'spare/index.ts': 'export const s: number = 1;\n',
            'app/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../lib'}]},
            'app/index.ts': 'export const a: number = 1;\n',
            'lib/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../app'}]},
            'lib/index.ts': 'export const l: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        ref_ring_files = {
            'tsconfig.json': {'files': [], 'references': [{'path': './a'}]},
            'a/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../b'}]},
            'a/index.ts': 'export const a: number = 1;\n',
            'b/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../c'}]},
            'b/index.ts': 'export const b: number = 1;\n',
            'c/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../a'}]},
            'c/index.ts': 'export const c: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        cases.append((
            'reference-cycles',
            [
                ('self-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], ref_self_files, True),
                ('self-verbose', 'build', ['-b', 'tsconfig.json', '--verbose', '--pretty', 'false'], ref_self_files, True),
                ('self-dry', 'build', ['-b', 'tsconfig.json', '--dry', '--pretty', 'false'], ref_self_files, True),
                ('self-clean', 'build', ['-b', 'tsconfig.json', '--clean', '--pretty', 'false'], ref_self_files, True),
                ('self-force', 'build', ['-b', 'tsconfig.json', '--force', '--pretty', 'false'], ref_self_files, True),
                ('self-project', 'project', ['-p', 'tsconfig.json', '--pretty', 'false'], ref_self_files, True),
                ('sibling-2cycle-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], ref_sibling_files, True),
                ('sibling-2cycle-verbose', 'build', ['-b', 'tsconfig.json', '--verbose', '--pretty', 'false'], ref_sibling_files, True),
                ('sibling-2cycle-dry', 'build', ['-b', 'tsconfig.json', '--dry', '--pretty', 'false'], ref_sibling_files, True),
                ('sibling-2cycle-clean', 'build', ['-b', 'tsconfig.json', '--clean', '--pretty', 'false'], ref_sibling_files, True),
                ('sibling-2cycle-clean-dry', 'build', ['-b', 'tsconfig.json', '--clean', '--dry', '--pretty', 'false'], ref_sibling_files, True),
                ('sibling-2cycle-project-app', 'project', ['-p', 'app/tsconfig.json', '--pretty', 'false'], ref_sibling_files, True),
                ('ring-3cycle-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], ref_ring_files, True),
                ('ring-3cycle-verbose', 'build', ['-b', 'tsconfig.json', '--verbose', '--pretty', 'false'], ref_ring_files, True),
                ('ring-3cycle-dry', 'build', ['-b', 'tsconfig.json', '--dry', '--pretty', 'false'], ref_ring_files, True),
                ('ring-3cycle-recover', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], {'c/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts']}}, False),
                ('ring-3cycle-current', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], None, False),
            ],
        ))

        # 5. reference-missing-and-configs (16 phases)
        missing_root_files = {
            'existing-dir/placeholder.ts': 'export const p: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        sol_missing_files = {
            'tsconfig.json': {'files': [], 'references': [{'path': './missing'}, {'path': './spare'}]},
            'spare/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts']},
            'spare/index.ts': 'export const s: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        cons_missing_files = {
            'tsconfig.json': {'files': [], 'references': [{'path': './app'}, {'path': './spare'}]},
            'app/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../missing'}]},
            'app/index.ts': 'export const a: number = 1;\n',
            'spare/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts']},
            'spare/index.ts': 'export const s: number = 1;\n',
            'app-custom.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': './sub/missing.custom.json'}]},
            'index.ts': 'export const rootA: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        cases.append((
            'reference-missing-and-configs',
            [
                ('missing-root-build-dir', 'build', ['-b', 'missing-dir', '--pretty', 'false'], missing_root_files, True),
                ('missing-root-build-json', 'build', ['-b', 'missing.json', '--pretty', 'false'], missing_root_files, True),
                ('missing-root-dry', 'build', ['-b', 'missing-dir', '--dry', '--pretty', 'false'], missing_root_files, True),
                ('missing-root-clean', 'build', ['-b', 'missing-dir', '--clean', '--pretty', 'false'], missing_root_files, True),
                ('missing-root-project-dir', 'project', ['-p', 'missing-dir', '--pretty', 'false'], missing_root_files, True),
                ('missing-root-project-json', 'project', ['-p', 'missing.json', '--pretty', 'false'], missing_root_files, True),
                ('existing-dir-no-tsconfig-project', 'project', ['-p', 'existing-dir', '--pretty', 'false'], missing_root_files, True),
                ('solution-missing-ref-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], sol_missing_files, True),
                ('solution-missing-ref-verbose', 'build', ['-b', 'tsconfig.json', '--verbose', '--pretty', 'false'], sol_missing_files, True),
                ('solution-missing-ref-dry', 'build', ['-b', 'tsconfig.json', '--dry', '--pretty', 'false'], sol_missing_files, True),
                ('solution-missing-ref-clean', 'build', ['-b', 'tsconfig.json', '--clean', '--pretty', 'false'], sol_missing_files, True),
                ('solution-missing-ref-project', 'project', ['-p', 'tsconfig.json', '--pretty', 'false'], sol_missing_files, True),
                ('consumer-missing-ref-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], cons_missing_files, True),
                ('consumer-missing-ref-project', 'project', ['-p', 'app/tsconfig.json', '--pretty', 'false'], cons_missing_files, True),
                ('custom-json-missing-build', 'build', ['-b', 'app-custom.json', '--pretty', 'false'], cons_missing_files, True),
                ('custom-json-missing-project', 'project', ['-p', 'app-custom.json', '--pretty', 'false'], cons_missing_files, True),
            ],
        ))

        # 6. reference-settings-and-collisions (20 phases)
        sol_noncomp_files = {
            'tsconfig.json': {'files': [], 'references': [{'path': './lib'}]},
            'lib/tsconfig.json': {'compilerOptions': non_comp_co, 'files': ['index.ts']},
            'lib/index.ts': 'export const l: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        cons_noncomp_files = {
            'tsconfig.json': {'files': [], 'references': [{'path': './app'}]},
            'app/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../lib'}]},
            'app/index.ts': 'export const a: number = 1;\n',
            'lib/tsconfig.json': {'compilerOptions': non_comp_co, 'files': ['index.ts']},
            'lib/index.ts': 'export const l: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        sol_noemit_files = {
            'tsconfig.json': {'files': [], 'references': [{'path': './lib'}]},
            'lib/tsconfig.json': {'compilerOptions': {**comp_co, 'noEmit': True}, 'files': ['index.ts']},
            'lib/index.ts': 'export const l: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        cons_noemit_files = {
            'tsconfig.json': {'files': [], 'references': [{'path': './app'}]},
            'app/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../lib'}]},
            'app/index.ts': 'export const a: number = 1;\n',
            'lib/tsconfig.json': {'compilerOptions': {**comp_co, 'noEmit': True}, 'files': ['index.ts']},
            'lib/index.ts': 'export const l: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        trans_noemit_files = {
            'tsconfig.json': {'files': [], 'references': [{'path': './app'}]},
            'app/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../mid'}]},
            'app/index.ts': 'export const a: number = 1;\n',
            'mid/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../leaf'}]},
            'mid/index.ts': 'export const m: number = 1;\n',
            'leaf/tsconfig.json': {'compilerOptions': {**comp_co, 'noEmit': True}, 'files': ['index.ts']},
            'leaf/index.ts': 'export const l: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        decl_false_files = {
            'tsconfig.json': {'files': [], 'references': [{'path': './app'}]},
            'app/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../lib'}]},
            'app/index.ts': 'export const a: number = 1;\n',
            'lib/tsconfig.json': {'compilerOptions': {**comp_co, 'declaration': False}, 'files': ['index.ts']},
            'lib/index.ts': 'export const l: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        bi_collision_files = {
            'tsconfig.json': {'files': [], 'references': [{'path': './app'}]},
            'app/tsconfig.json': {'compilerOptions': {**comp_co, 'tsBuildInfoFile': '../shared.tsbuildinfo'}, 'files': ['index.ts'], 'references': [{'path': '../lib'}]},
            'app/index.ts': 'export const a: number = 1;\n',
            'lib/tsconfig.json': {'compilerOptions': {**comp_co, 'tsBuildInfoFile': '../shared.tsbuildinfo'}, 'files': ['index.ts']},
            'lib/index.ts': 'export const l: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        cases.append((
            'reference-settings-and-collisions',
            [
                ('solution-noncomp-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], sol_noncomp_files, True),
                ('solution-noncomp-project', 'project', ['-p', 'tsconfig.json', '--pretty', 'false'], sol_noncomp_files, True),
                ('consumer-noncomp-dry', 'build', ['-b', 'tsconfig.json', '--dry', '--pretty', 'false'], cons_noncomp_files, True),
                ('consumer-noncomp-clean', 'build', ['-b', 'tsconfig.json', '--clean', '--pretty', 'false'], cons_noncomp_files, True),
                ('consumer-noncomp-project', 'project', ['-p', 'app/tsconfig.json', '--pretty', 'false'], cons_noncomp_files, True),
                ('consumer-noncomp-cold-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], cons_noncomp_files, True),
                ('consumer-noncomp-warm-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], None, False),
                ('consumer-noncomp-recover', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], {'lib/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts']}}, False),
                ('consumer-noncomp-current', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], None, False),
                ('solution-noemit-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], sol_noemit_files, True),
                ('consumer-noemit-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], cons_noemit_files, True),
                ('consumer-noemit-project', 'project', ['-p', 'app/tsconfig.json', '--pretty', 'false'], cons_noemit_files, True),
                ('transitive-noemit-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], trans_noemit_files, True),
                ('transitive-noemit-project', 'project', ['-p', 'app/tsconfig.json', '--pretty', 'false'], trans_noemit_files, True),
                ('decl-false-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], decl_false_files, True),
                ('decl-false-project-lib', 'project', ['-p', 'lib/tsconfig.json', '--pretty', 'false'], decl_false_files, True),
                ('buildinfo-collision-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], bi_collision_files, True),
                ('buildinfo-collision-verbose', 'build', ['-b', 'tsconfig.json', '--verbose', '--pretty', 'false'], bi_collision_files, True),
                ('buildinfo-collision-dry', 'build', ['-b', 'tsconfig.json', '--dry', '--pretty', 'false'], bi_collision_files, True),
                ('buildinfo-collision-project', 'project', ['-p', 'app/tsconfig.json', '--pretty', 'false'], bi_collision_files, True),
            ],
        ))

        # 7. container-and-empty-configs (12 phases)
        container_files = {
            'malformed.json': '{"files": [], "references": [{"path": "./lib"}]',
            'badopt.json': {'files': [], 'compilerOptions': {'unknownRootOption': True}, 'references': [{'path': './lib'}]},
            'extcycle.json': {'extends': './extcycle.json', 'files': [], 'references': [{'path': './lib'}]},
            'extmissing.json': {'extends': './nope.json', 'files': [], 'references': [{'path': './lib'}]},
            'emptyfiles.json': {'files': [], 'compilerOptions': comp_co},
            'noinputs.json': {'compilerOptions': comp_co, 'include': ['nonexistent/**/*.ts']},
            'lib/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts']},
            'lib/index.ts': 'export const l: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        ref_malformed_lib_files = {
            'tsconfig.json': {'files': [], 'references': [{'path': './app'}]},
            'app/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../lib'}]},
            'app/index.ts': 'export const a: number = 1;\n',
            'lib/tsconfig.json': '{"compilerOptions": {"composite": true}, "files": ["index.ts"]',
            'lib/index.ts': 'export const l: number = 1;\n',
            'unrelated.js': '// external tool artifact\n',
        }
        cases.append((
            'container-and-empty-configs',
            [
                ('container-malformed-build', 'build', ['-b', 'malformed.json', '--pretty', 'false'], container_files, True),
                ('container-badopt-build', 'build', ['-b', 'badopt.json', '--pretty', 'false'], container_files, True),
                ('container-badopt-project', 'project', ['-p', 'badopt.json', '--pretty', 'false'], container_files, True),
                ('container-extcycle-build', 'build', ['-b', 'extcycle.json', '--pretty', 'false'], container_files, True),
                ('container-extmissing-build', 'build', ['-b', 'extmissing.json', '--pretty', 'false'], container_files, True),
                ('empty-files-build', 'build', ['-b', 'emptyfiles.json', '--pretty', 'false'], container_files, True),
                ('empty-files-project', 'project', ['-p', 'emptyfiles.json', '--pretty', 'false'], container_files, True),
                ('no-inputs-build', 'build', ['-b', 'noinputs.json', '--pretty', 'false'], container_files, True),
                ('no-inputs-project', 'project', ['-p', 'noinputs.json', '--pretty', 'false'], container_files, True),
                ('ref-malformed-lib-build', 'build', ['-b', 'tsconfig.json', '--pretty', 'false'], ref_malformed_lib_files, True),
                ('ref-malformed-lib-dry', 'build', ['-b', 'tsconfig.json', '--dry', '--pretty', 'false'], ref_malformed_lib_files, True),
                ('ref-malformed-lib-project-app', 'project', ['-p', 'app/tsconfig.json', '--pretty', 'false'], ref_malformed_lib_files, True),
            ],
        ))
        return cases

    def build_watch_cases() -> list[tuple[str, str, list[str], dict[str, object], list[tuple[str, dict[str, object]]]]]:
        return [
            (
                'project-watch-extends-graph',
                'project',
                ['--project', 'tsconfig.json', '--watch', '--preserveWatchOutput', '--pretty', 'false'],
                {
                    'tsconfig.json': {
                        'extends': './base.json',
                        'compilerOptions': {
                            'strict': True,
                            'target': 'ESNext',
                            'module': 'ESNext',
                            'declaration': True,
                            'outDir': 'dist',
                            'incremental': True,
                            'noEmitOnError': True,
                        },
                        'files': ['index.ts'],
                    },
                    'base.json': {'extends': './tsconfig.json'},
                    'a.json': {'extends': './base.json'},
                    'index.ts': 'export const x: number = 1;\n',
                    'unrelated.js': '// external tool artifact\n',
                },
                [
                    ('recover-initial', {'base.json': {'compilerOptions': {'sourceMap': True}}}),
                    ('live-cycle', {'base.json': {'extends': './a.json', 'compilerOptions': {'sourceMap': True}}}),
                    ('source-while-cyclic', {'index.ts': 'export const x: number = 2;\n'}),
                    ('missing-rel-json', {'base.json': {'extends': './missing.json', 'compilerOptions': {'sourceMap': True}}}),
                    ('missing-pkg', {'base.json': {'extends': '@missing-scope/tsconfig/base.json', 'compilerOptions': {'sourceMap': True}}}),
                    ('recover-all', {'base.json': {'compilerOptions': {'sourceMap': True}}}),
                ],
            ),
            (
                'build-watch-reference-cycle',
                'build',
                ['--build', 'tsconfig.json', '--watch', '--preserveWatchOutput', '--pretty', 'false'],
                {
                    'tsconfig.json': {'files': [], 'references': [{'path': './spare'}, {'path': './app'}]},
                    'spare/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts']},
                    'spare/index.ts': 'export const s: number = 1;\n',
                    'app/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../lib'}]},
                    'app/index.ts': 'import { l } from "../lib/index";\nexport const a: number = l;\n',
                    'lib/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../app'}]},
                    'lib/index.ts': 'export const l: number = 1;\n',
                    'unrelated.js': '// external tool artifact\n',
                },
                [
                    ('recover-cold', {'lib/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts']}}),
                    ('live-cycle', {'lib/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../app'}]}}),
                    ('edit-while-cyclic', {'lib/index.ts': 'export const l: number = 2;\n'}),
                    ('recover-live', {'lib/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts']}}),
                ],
            ),
            (
                'build-watch-reference-validation',
                'build',
                ['--build', 'tsconfig.json', '--watch', '--preserveWatchOutput', '--pretty', 'false'],
                {
                    'tsconfig.json': {'files': [], 'references': [{'path': './app'}, {'path': './noemit_lib'}]},
                    'app/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../lib'}]},
                    'app/index.ts': 'import { l } from "../lib/index";\nexport const a: number = l;\n',
                    'app/app-base.json': {'extends': './tsconfig.json'},
                    'lib/tsconfig.json': {'compilerOptions': non_comp_co, 'files': ['index.ts']},
                    'lib/index.ts': 'export const l: number = 1;\n',
                    'noemit_lib/tsconfig.json': {'compilerOptions': {**comp_co, 'noEmit': True}, 'files': ['index.ts']},
                    'noemit_lib/index.ts': 'export const n: number = 1;\n',
                    'unrelated.js': '// external tool artifact\n',
                },
                [
                    ('fix-composite', {'lib/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts']}}),
                    ('add-noemit-ref', {'app/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../lib'}, {'path': '../noemit_lib'}]}}),
                    ('remove-noemit-ref', {'app/tsconfig.json': {'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../lib'}]}}),
                    ('extends-cycle-in-project', {'app/tsconfig.json': {'extends': './app-base.json', 'compilerOptions': comp_co, 'files': ['index.ts'], 'references': [{'path': '../lib'}]}}),
                    ('recover-extends', {'app/app-base.json': {'compilerOptions': {'declarationMap': True}}}),
                ],
            ),
        ]

    if args.watch:
        for case, mode, cli_args, initial_files, steps in build_watch_cases():
            if args.case and case not in args.case:
                continue
            for engine, exe in engines.items():
                d = root / case / engine
                d.mkdir(parents=True)

                def put(name: str, value: object) -> None:
                    p = d / name
                    p.parent.mkdir(parents=True, exist_ok=True)
                    w.publish(p, value if isinstance(value, str) else json.dumps(value, indent=2) + '\n')

                for rel, val in initial_files.items():
                    put(rel, val)

                cmd = [str(exe), *cli_args]
                env = {**os.environ, 'NO_COLOR': '1'}
                process = selector = None

                def stop() -> None:
                    if process is None:
                        return
                    if process.poll() is None:
                        process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()
                    selector.close()
                    process.stdout.close()
                    process.stderr.close()

                try:
                    before = im.snapshot(d)
                    authored = im.snapshot(d)
                    process = subprocess.Popen(
                        cmd, cwd=d, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0, start_new_session=True, env=env,
                    )
                    selector = selectors.DefaultSelector()
                    selector.register(process.stdout, selectors.EVENT_READ, 'stdout')
                    selector.register(process.stderr, selectors.EVENT_READ, 'stderr')
                    record(case, mode, engine, 'initial', d, cmd, before, authored, w.wait(process, selector))
                    for phase, edits in steps:
                        before = im.snapshot(d)
                        for rel, val in edits.items():
                            put(rel, val)
                        authored = im.snapshot(d)
                        record(case, mode, engine, phase, d, cmd, before, authored, w.wait(process, selector))
                finally:
                    stop()
    else:
        for case, stages in build_matrix_cases():
            if args.case and case not in args.case:
                continue
            for engine, exe in engines.items():
                d = root / case / engine
                d.mkdir(parents=True)

                def reset_and_populate(files: dict[str, object]) -> None:
                    for child in list(d.iterdir()):
                        if child.is_dir():
                            shutil.rmtree(child)
                        else:
                            child.unlink()
                    for rel, val in files.items():
                        p = d / rel
                        p.parent.mkdir(parents=True, exist_ok=True)
                        w.publish(p, val if isinstance(val, str) else json.dumps(val, indent=2) + '\n')

                for phase, mode, cli_args, files_update, reset_dir in stages:
                    if reset_dir:
                        assert files_update is not None
                        reset_and_populate(files_update)
                        before = im.snapshot(d)
                    else:
                        before = im.snapshot(d)
                        if files_update:
                            for rel, val in files_update.items():
                                p = d / rel
                                p.parent.mkdir(parents=True, exist_ok=True)
                                w.publish(p, val if isinstance(val, str) else json.dumps(val, indent=2) + '\n')
                    authored = im.snapshot(d)
                    cmd = [str(exe), *cli_args]
                    run = _run_process_group(
                        cmd,
                        cwd=d,
                        capture_output=True,
                        text=True,
                        timeout=30,
                        env={**os.environ, 'NO_COLOR': '1'},
                    )
                    record(case, mode, engine, phase, d, cmd, before, authored, {'stdout': run.stdout, 'stderr': run.stderr, 'exit': run.returncode})

    indexed = {(r['case'], r['engine'], r['phase']): r for r in report['observations']}
    comparable = ('normalized_stdout', 'exit', 'changed', 'build_info', 'outputs')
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

        unformatted_ts18000 = 'error TS18000: Circularity detected while resolving configuration: {0}'
        for row in report['observations']:
            if row['engine'] == 'native':
                continue
            case, engine, phase = (row[k] for k in ('case', 'engine', 'phase'))
            label = '/'.join((case, engine, phase))
            native = indexed[case, 'native', phase]
            ctrl = controls.get(case + '/' + phase, {})
            expected = copy.deepcopy(native)
            if engine == 'classic':
                expected.update(ctrl)
            elif (case, phase) in NATIVE_PANIC_PHASES:
                expected.update(ctrl)
            elif (case, phase) in NATIVE_SELF_REDIRECT_PHASES:
                check(
                    native['outputs'] == {} and all(v.get('roots') == [] for v in native['build_info'].values()),
                    label + ': known native cyclic self-redirect empty roots',
                )
                expected.update(ctrl)
            else:
                if unformatted_ts18000 in expected['normalized_stdout']:
                    classic_stream = ctrl.get('normalized_stdout', '')
                    if 'error TS18000: ' not in classic_stream and '--dry' in row['command']:
                        fallback_phase = phase.replace('-build-dry', '-build').replace('-dry', '-build')
                        classic_stream = controls.get(case + '/' + fallback_phase, {}).get('normalized_stdout', '')
                    classic_ts18000 = [ln for ln in classic_stream.splitlines() if ln.startswith('error TS18000: ')]
                    check(
                        len(classic_ts18000) == 1 and ' -> ' in classic_ts18000[0] and '{0}' not in classic_ts18000[0],
                        label + ': SDK control owns full TS18000 cycle trace',
                    )
                    if classic_ts18000:
                        expected['normalized_stdout'] = expected['normalized_stdout'].replace(unformatted_ts18000, classic_ts18000[0])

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
                    if row['mode'] == 'project':
                        for bi_name, bi_raw in row['info'].items():
                            if bi_name in row['changed'] and bi_name not in expected['changed'] and bi_raw.get('errors') is True:
                                expected['changed'] = sorted([*expected['changed'], bi_name])

                for n, info in list(expected['build_info'].items()):
                    if info.get('schema') == 'nonincremental':
                        actual = row['build_info'].get(n, {})
                        check(row['info'].get(n, {}).get('homeIncremental') is False, label + ': nonincremental ownership ' + n)
                        proj_dir = n.split('/')[0] if '/' in n and not n.startswith('dist/') else ''
                        expected_roots = sorted(
                            rel for rel in row['authored_before']
                            if rel.endswith('.ts') and not rel.endswith('.d.ts')
                            and (rel.startswith(proj_dir + '/') if proj_dir else '/' not in rel)
                        )
                        check(
                            actual.get('roots') == expected_roots and actual.get('check_pending') == info.get('check_pending'),
                            label + ': retained nonincremental roots/validation ' + n,
                        )
                        expected['build_info'][n] = actual
                    else:
                        native_raw = native['info'].get(n, {})
                        native_prog = native_raw.get('program', native_raw)
                        home_raw = row['info'].get(n, {})
                        if native_prog.get('options', {}).get('noEmit'):
                            info['signature_present'] = {k: False for k in info.get('signature_present', {})}
                        elif (native_prog.get('errors') is True or (args.watch and home_raw.get('errors') is True and n not in native['changed'])) and info.get('semantic_pending') == []:
                            actual = row['build_info'].get(n, {})
                            home_opts = home_raw.get('options', {})
                            check(home_raw.get('errors') is True, label + ': own-config error flag ' + n)
                            allowed_pending = set(info.get('roots', [])) | {k for k in row['outputs'] if k.endswith('.d.ts')}
                            check(
                                set(actual.get('semantic_pending', [])) <= allowed_pending,
                                label + ': conservative semantic_pending subset ' + n,
                            )
                            info['semantic_pending'] = actual.get('semantic_pending', [])
                            if args.watch and info.get('pending') == []:
                                check(
                                    set(actual.get('pending', [])) <= set(info.get('roots', [])),
                                    label + ': conservative watch pending subset ' + n,
                                )
                                info['pending'] = actual.get('pending', [])
                            proj_dir = n.split('/')[0] if '/' in n and not n.startswith('dist/') else ''
                            wants_dts = bool(home_opts.get('declaration') or home_opts.get('composite'))
                            for r_src in list(info.get('signature_present', {})):
                                dts_rel = (f'{proj_dir}/dist/' if proj_dir else 'dist/') + Path(r_src).with_suffix('.d.ts').name
                                dts_alt = str(Path(r_src).with_suffix('.d.ts'))
                                dts_exists = wants_dts and (dts_rel in row['outputs'] or dts_alt in row['outputs'])
                                info['signature_present'][r_src] = dts_exists
                            if native_prog.get('options', {}).get('composite'):
                                info['missing_emit_signatures'] = sorted(
                                    r_src for r_src, present in info.get('signature_present', {}).items() if not present
                                )

            for key in ('normalized_stdout', 'exit', 'outputs', 'changed', 'build_info'):
                check(row.get(key) == expected.get(key), label + ': ' + key)

    report['passed'] = not report['failures']
    (root / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps({'passed': report['passed'], 'observations': len(report['observations']), 'failures': report['failures']}, indent=2))
    raise SystemExit(0 if report['passed'] else 1)


if __name__ == '__main__':
    main()
